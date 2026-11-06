import CoreMedia
import Foundation
import VideoToolbox

/// VideoToolbox H.264 / HEVC in low-latency mode. Every output is one Annex B access unit; IDR frames carry their
/// parameter sets (VPS/SPS/PPS) in-band, as Moonlight expects. No B-frames; key frames only when asked for.
final class VideoEncoder: @unchecked Sendable {
    enum Codec: Sendable { case h264, hevc }

    struct Frame: Sendable {
        let data: Data
        let isKeyframe: Bool
        let pts: CMTime
        let captureTime: UInt64   // mach_absolute_time at capture, for latency stats
    }

    let codec: Codec
    let width: Int, height: Int, fps: Int
    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var forceIDR = true
    private let output: @Sendable (Frame) -> Void
    private var bitrateKbps: Int

    init(codec: Codec, width: Int, height: Int, fps: Int, bitrateKbps: Int, output: @escaping @Sendable (Frame) -> Void) throws {
        self.codec = codec; self.width = width; self.height = height; self.fps = fps
        self.bitrateKbps = bitrateKbps; self.output = output
        let spec: [String: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl as String: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true,
        ]
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                            encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                                            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard st == noErr, let s else { throw StreamError("cannot create the \(codec) encoder (\(st))") }
        session = s
        func set(_ k: CFString, _ v: Any) { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
        set(kVTCompressionPropertyKey_ProfileLevel, codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, fps * 60 * 10)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 600)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrateKbps * 1000)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue!)
        if codec == .h264 { set(kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC) }
        // one frame's worth of data rate headroom keeps frames from bursting far over the network's budget
        let bytesPerSecond = bitrateKbps * 1000 / 8
        set(kVTCompressionPropertyKey_DataRateLimits, [bytesPerSecond * 3 / 2, 1] as CFArray)
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    deinit { invalidate() }

    func invalidate() {
        lock.lock(); defer { lock.unlock() }
        if let s = session { VTCompressionSessionInvalidate(s) }
        session = nil
    }

    func requestKeyframe() { lock.lock(); forceIDR = true; lock.unlock() }

    func setBitrate(kbps: Int) {
        lock.lock(); defer { lock.unlock() }
        guard let s = session, kbps != bitrateKbps else { return }
        bitrateKbps = kbps
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: (kbps * 1000) as CFNumber)
    }

    func encode(_ pb: CVPixelBuffer, pts: CMTime) {
        lock.lock()
        guard let s = session else { lock.unlock(); return }
        let idr = forceIDR; forceIDR = false
        lock.unlock()
        let captured = mach_absolute_time()
        let props: CFDictionary? = idr ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let st = VTCompressionSessionEncodeFrame(s, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
                                                 frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sb in
            guard let self, status == noErr, let sb else { return }
            self.emit(sb, captured: captured)
        }
        if st != noErr { lock.lock(); forceIDR = true; lock.unlock() }
    }

    private func emit(_ sb: CMSampleBuffer, captured: UInt64) {
        guard let block = sb.dataBuffer, let fmt = sb.formatDescription else { return }
        var keyframe = true
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = atts.first?[kCMSampleAttachmentKey_NotSync] as? Bool { keyframe = !notSync }

        var out = Data()
        out.reserveCapacity(block.dataLength + 256)
        let startCode: [UInt8] = [0, 0, 0, 1]
        if keyframe {
            var count = 0, nalHeaderLen: Int32 = 0
            if codec == .hevc {
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalHeaderLen)
            } else {
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalHeaderLen)
            }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?, size = 0
                let st = codec == .hevc
                    ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if st == noErr, let ptr { out.append(contentsOf: startCode); out.append(ptr, count: size) }
            }
        }
        // AVCC/HVCC length-prefixed NAL units → Annex B
        var total = 0
        var raw: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total, dataPointerOut: &raw) == noErr, let raw else { return }
        raw.withMemoryRebound(to: UInt8.self, capacity: total) { p in
            var off = 0
            while off + 4 <= total {
                let len = Int(UInt32(p[off]) << 24 | UInt32(p[off + 1]) << 16 | UInt32(p[off + 2]) << 8 | UInt32(p[off + 3]))
                off += 4
                guard len > 0, off + len <= total else { break }
                out.append(contentsOf: startCode)
                out.append(p + off, count: len)
                off += len
            }
        }
        output(Frame(data: out, isKeyframe: keyframe, pts: sb.presentationTimeStamp, captureTime: captured))
    }
}
