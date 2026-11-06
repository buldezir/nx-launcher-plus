import AudioToolbox
import CoreMedia
import Foundation

/// 48 kHz stereo → Opus packets of `frameSize` samples (240 = 5 ms, Moonlight's default), with AudioToolbox's encoder.
/// Accepts ScreenCaptureKit's float (planar or interleaved) sample buffers and re-chunks them.
final class AudioEncoder: @unchecked Sendable {
    let frameSize: Int
    let channels = 2
    private var converter: AudioConverterRef?
    private var pending: [Int16] = []   // interleaved
    private let output: @Sendable (Data) -> Void
    private var outBuf = [UInt8](repeating: 0, count: 4000)

    init(frameSize: Int, bitrate: Int, output: @escaping @Sendable (Data) -> Void) throws {
        self.frameSize = frameSize
        self.output = output
        var inF = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
                                              mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                              mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2,
                                              mBitsPerChannel: 16, mReserved: 0)
        var outF = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
                                               mFramesPerPacket: UInt32(frameSize), mBytesPerFrame: 0, mChannelsPerFrame: 2,
                                               mBitsPerChannel: 0, mReserved: 0)
        var conv: AudioConverterRef?
        let st = AudioConverterNew(&inF, &outF, &conv)
        guard st == noErr, let conv else { throw StreamError("cannot create the Opus encoder (\(st))") }
        var br = UInt32(bitrate)
        AudioConverterSetProperty(conv, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &br)
        converter = conv
    }

    deinit { if let c = converter { AudioConverterDispose(c) } }

    func encode(_ sb: CMSampleBuffer) {
        guard let fmt = sb.formatDescription, let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) else { return }
        let asbd = asbdPtr.pointee
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0 else { return }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let ch = Int(asbd.mChannelsPerFrame)
        guard isFloat, ch >= 1 else { return }

        var listSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: &listSize, bufferListOut: nil, bufferListSize: 0,
                                                                blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        let abl = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: 16)
        defer { abl.deallocate() }
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil,
                                                                      bufferListOut: abl.assumingMemoryBound(to: AudioBufferList.self),
                                                                      bufferListSize: listSize, blockBufferAllocator: nil,
                                                                      blockBufferMemoryAllocator: nil,
                                                                      flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                                                                      blockBufferOut: &block) == noErr else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(abl.assumingMemoryBound(to: AudioBufferList.self))
        @inline(__always) func s16(_ f: Float) -> Int16 { Int16(max(-1, min(1, f)) * 32767) }
        pending.reserveCapacity(pending.count + frames * 2)
        if nonInterleaved {
            guard let l = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            let r = (buffers.count > 1 ? buffers[1].mData : buffers[0].mData)!.assumingMemoryBound(to: Float.self)
            for i in 0..<frames { pending.append(s16(l[i])); pending.append(s16(r[i])) }
        } else {
            guard let p = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            for i in 0..<frames {
                pending.append(s16(p[i * ch]))
                pending.append(s16(p[i * ch + (ch > 1 ? 1 : 0)]))
            }
        }
        drain()
    }

    private func drain() {
        let need = frameSize * channels
        while pending.count >= need {
            let chunk = Array(pending[0..<need])
            pending.removeFirst(need)
            if let pkt = encodeOne(chunk) { output(pkt) }
        }
        // never fall far behind real time
        if pending.count > need * 20 { pending.removeFirst(pending.count - need * 2) }
    }

    /// Input for one AudioConverter call; heap memory so the pointer handed to the converter stays valid
    private final class Feed {
        let ptr: UnsafeMutablePointer<Int16>; let count: Int; var consumed = false
        init(_ s: [Int16]) {
            count = s.count
            ptr = .allocate(capacity: s.count)
            s.withUnsafeBufferPointer { ptr.initialize(from: $0.baseAddress!, count: s.count) }
        }
        deinit { ptr.deallocate() }
    }

    private func encodeOne(_ samples: [Int16]) -> Data? {
        guard let conv = converter else { return nil }
        let feed = Feed(samples)
        var packets: UInt32 = 1
        var desc = AudioStreamPacketDescription()
        let st: OSStatus = outBuf.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            return withUnsafeMutablePointer(to: &list) { listPtr in
                AudioConverterFillComplexBuffer(conv, { _, ioPackets, ioData, _, user in
                    let feed = Unmanaged<Feed>.fromOpaque(user!).takeUnretainedValue()
                    if feed.consumed { ioPackets.pointee = 0; return 1 }   // no more for this call
                    feed.consumed = true
                    ioPackets.pointee = UInt32(feed.count / 2)
                    ioData.pointee.mNumberBuffers = 1
                    ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(feed.ptr)
                    ioData.pointee.mBuffers.mDataByteSize = UInt32(feed.count * 2)
                    ioData.pointee.mBuffers.mNumberChannels = 2
                    return noErr
                }, Unmanaged.passUnretained(feed).toOpaque(), &packets, listPtr, &desc)
            }
        }
        // status 1 is our own "no more input" marker after a full packet was produced
        guard (st == noErr || st == 1), packets > 0, desc.mDataByteSize > 0 else { return nil }
        return Data(outBuf[Int(desc.mStartOffset)..<Int(desc.mStartOffset) + Int(desc.mDataByteSize)])
    }
}
