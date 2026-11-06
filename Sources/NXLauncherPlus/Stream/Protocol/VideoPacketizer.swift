import CNanors
import Foundation

/// Moonlight video over RTP: 8-byte frame header + Annex B, cut into packetSize-16 shards, up to 4 FEC blocks of
/// Reed-Solomon parity per frame, 16-byte RTP + 16-byte NV headers on every datagram, paced onto the wire.
final class VideoPacketizer: @unchecked Sendable {
    let endpoint: UDPEndpoint
    let packetSize: Int
    let fecPercent: Int
    let minParity: Int
    private var frameIndex: UInt32 = 0
    private var seq: UInt32 = 0
    private var rsCache: [Int: OpaquePointer] = [:]
    private let start = DispatchTime.now().uptimeNanoseconds
    private var nextFrameDeadline: UInt64 = 0
    private let lock = NSLock()
    private static let rsInit: Void = { reed_solomon_init() }()

    init(endpoint: UDPEndpoint, packetSize: Int, fecPercent: Int = 20, minParity: Int) {
        _ = Self.rsInit
        self.endpoint = endpoint
        self.packetSize = max(256, min(packetSize, 1500))
        self.fecPercent = fecPercent
        self.minParity = min(max(minParity, 0), 4)
    }

    deinit { for (_, rs) in rsCache { reed_solomon_release(UnsafeMutablePointer(rs)) } }

    /// Returns false when nothing could be sent (no client address yet).
    @discardableResult
    func send(frame: Data, keyframe: Bool, captureTime: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard endpoint.hasPeer else { return false }
        frameIndex &+= 1
        let C = packetSize - 16
        let wire = packetSize + 16

        // 8-byte Sunshine short frame header
        var blob = Data(capacity: frame.count + 8)
        var info = mach_timebase_info_data_t(); mach_timebase_info(&info)
        let latencyNs = (mach_absolute_time() &- captureTime) * UInt64(info.numer) / UInt64(info.denom)
        blob.append(0x01)
        blob.appendLE(UInt16(min(latencyNs / 100_000, 0xFFFF)))
        blob.append(keyframe ? 2 : 1)
        let rem = (frame.count + 8) % C
        blob.appendLE(UInt16(rem == 0 ? C : rem))
        blob.appendLE(UInt16(0))
        blob.append(frame)

        let n = (blob.count + C - 1) / C
        var pct = fecPercent
        var maxD = 255 * 100 / (100 + pct)
        var blocks = (n + maxD - 1) / maxD
        if blocks > 4 {
            pct = 0; maxD = 1023
            blocks = min(4, (n + maxD - 1) / maxD)
            if n > 4 * maxD { log.error("frame too large (\(n) packets), dropped"); return true }
        }
        let per = (n + blocks - 1) / blocks
        blocks = (n + per - 1) / per

        let ts = UInt32(truncatingIfNeeded: (DispatchTime.now().uptimeNanoseconds - start) * 9 / 100_000)
        let packetsPerMs = max(1.0, 1e9 * 0.8 / 1000 / 8 / Double(wire))
        let now = DispatchTime.now().uptimeNanoseconds
        let frameStart = max(now, nextFrameDeadline)
        var sentThisFrame = 0

        blob.withUnsafeBytes { src in
            for b in 0..<blocks {
                let first = b * per, last = min(n, first + per)
                let D = last - first
                var P = 0, bpct = pct
                if pct > 0 {
                    // the client recomputes P as (D * pct + 99) / 100: Sunshine's adjustment keeps that exact
                    P = (D * pct + 99) / 100
                    if P < minParity { P = minParity; bpct = 100 * P / D }
                    if bpct > 255 { bpct = 255; P = (D * bpct + 99) / 100 }
                }
                let total = D + P
                let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: total * wire, alignment: 16)
                defer { buf.deallocate() }
                buf.initializeMemory(as: UInt8.self, repeating: 0)
                let baseSeq = seq
                let blockFlags = UInt8((b << 4) | ((blocks - 1) << 6))
                for k in 0..<D {
                    let pkt = buf.baseAddress! + k * wire
                    let pseq = baseSeq &+ UInt32(k)
                    pkt.storeBytes(of: (pseq << 8).littleEndian, toByteOffset: 16, as: UInt32.self)
                    var flags: UInt8 = 0x01
                    if k == 0 { flags |= 0x04 }
                    if k == D - 1 { flags |= 0x02 }
                    pkt.storeBytes(of: flags, toByteOffset: 24, as: UInt8.self)
                    pkt.storeBytes(of: UInt8(0x10), toByteOffset: 26, as: UInt8.self)
                    let off = (first + k) * C
                    let len = min(C, src.count - off)
                    (pkt + 32).copyMemory(from: src.baseAddress! + off, byteCount: len)
                }
                if P > 0, let rs = codec(D, P) {
                    var shards = (0..<total).map { Optional(buf.baseAddress!.assumingMemoryBound(to: UInt8.self) + $0 * wire) }
                    _ = shards.withUnsafeMutableBufferPointer { reed_solomon_encode(UnsafeMutablePointer(rs), $0.baseAddress, Int32(total), Int32(wire)) }
                }
                for x in 0..<total {
                    let pkt = buf.baseAddress! + x * wire
                    pkt.storeBytes(of: UInt8(0x90), toByteOffset: 0, as: UInt8.self)
                    pkt.storeBytes(of: UInt8(0), toByteOffset: 1, as: UInt8.self)
                    pkt.storeBytes(of: UInt16(truncatingIfNeeded: baseSeq &+ UInt32(x)).bigEndian, toByteOffset: 2, as: UInt16.self)
                    pkt.storeBytes(of: ts.bigEndian, toByteOffset: 4, as: UInt32.self)
                    pkt.storeBytes(of: UInt32(0), toByteOffset: 8, as: UInt32.self)
                    pkt.storeBytes(of: UInt32(0), toByteOffset: 12, as: UInt32.self)
                    pkt.storeBytes(of: frameIndex.littleEndian, toByteOffset: 20, as: UInt32.self)
                    pkt.storeBytes(of: blockFlags, toByteOffset: 27, as: UInt8.self)
                    let fec = UInt32(x) << 12 | UInt32(D) << 22 | UInt32(bpct) << 4
                    pkt.storeBytes(of: fec.littleEndian, toByteOffset: 28, as: UInt32.self)
                }
                seq &+= UInt32(total)

                // pacing: never faster than ~80% of gigabit, so Wi-Fi APs don't drop IDR bursts
                for x in 0..<total {
                    if x % 16 == 0 {
                        let due = frameStart + UInt64(Double(sentThisFrame) / packetsPerMs * 1_000_000)
                        let t = DispatchTime.now().uptimeNanoseconds
                        if due > t + 50_000 { usleep(UInt32((due - t) / 1000)) }
                    }
                    var tries = 0
                    while !endpoint.send(UnsafeRawBufferPointer(start: buf.baseAddress! + x * wire, count: wire)) && tries < 3 { tries += 1 }
                    sentThisFrame += 1
                }
            }
        }
        nextFrameDeadline = frameStart + UInt64(Double(sentThisFrame) / packetsPerMs * 1_000_000)
        return true
    }

    private func codec(_ d: Int, _ p: Int) -> OpaquePointer? {
        let key = d << 8 | p
        if let rs = rsCache[key] { return rs }
        guard let rs = reed_solomon_new(Int32(d), Int32(p)) else { return nil }
        let op = OpaquePointer(rs)
        rsCache[key] = op
        return op
    }
}

/// Opus over RTP (PT 97), AES-128-CBC when the client asked for audio encryption, and Reed-Solomon 4+2 FEC (PT 127).
final class AudioPacketizer: @unchecked Sendable {
    let endpoint: UDPEndpoint
    let packetDuration: UInt32
    private let key: Data
    private let rikeyid: UInt32
    private let encrypt: Bool
    private var seq: UInt16 = 0
    private var timestamp: UInt32 = 0
    private var block: [Data] = []
    private var blockTimestamp: UInt32 = 0
    private let rs: UnsafeMutablePointer<reed_solomon>?
    private let lock = NSLock()

    init(endpoint: UDPEndpoint, packetDuration: Int, key: Data, rikeyid: UInt32, encrypt: Bool) {
        self.endpoint = endpoint
        self.packetDuration = UInt32(packetDuration)
        self.key = key
        self.rikeyid = rikeyid
        self.encrypt = encrypt
        reed_solomon_init()
        rs = reed_solomon_new(4, 2)
        if let rs {
            let matrix: [UInt8] = [0x77, 0x40, 0x38, 0x0E, 0xC7, 0xA7, 0x0D, 0x6C]
            nanors_set_parity_matrix(rs, matrix, matrix.count)
        }
    }

    deinit { if let rs { reed_solomon_release(rs) } }

    func send(opus: Data) {
        lock.lock(); defer { lock.unlock() }
        guard endpoint.hasPeer else { return }
        var payload = opus
        if encrypt {
            var iv = Data(); iv.appendBE(rikeyid &+ UInt32(seq)); iv.append(Data(count: 12))
            guard let ct = StreamCrypto.aesCBC(opus, key: key, iv: iv) else { return }
            payload = ct
        }
        var pkt = Data(capacity: 12 + payload.count)
        pkt.append(0x80); pkt.append(97)
        pkt.appendBE(seq); pkt.appendBE(timestamp); pkt.appendBE(UInt32(0))
        pkt.append(payload)
        pkt.withUnsafeBytes { _ = endpoint.send($0) }

        if seq % 4 == 0 { block.removeAll(keepingCapacity: true); blockTimestamp = timestamp }
        block.append(payload)
        if seq % 4 == 3 { sendFEC(lastSeq: seq) }
        seq &+= 1
        timestamp &+= packetDuration
    }

    private func sendFEC(lastSeq: UInt16) {
        guard let rs, block.count == 4, let len = block.first?.count, block.allSatisfy({ $0.count == len }) else { return }
        let buf = UnsafeMutableRawBufferPointer.allocate(byteCount: 6 * len, alignment: 16)
        defer { buf.deallocate() }
        for (i, d) in block.enumerated() { d.withUnsafeBytes { (buf.baseAddress! + i * len).copyMemory(from: $0.baseAddress!, byteCount: len) } }
        var shards = (0..<6).map { Optional(buf.baseAddress!.assumingMemoryBound(to: UInt8.self) + $0 * len) }
        shards.withUnsafeMutableBufferPointer { _ = reed_solomon_encode(rs, $0.baseAddress, 6, Int32(len)) }
        let base = lastSeq &- 3
        for i in 0..<2 {
            var pkt = Data(capacity: 24 + len)
            pkt.append(0x80); pkt.append(127)
            pkt.appendBE(lastSeq &+ 1 &+ UInt16(i)); pkt.appendBE(UInt32(0)); pkt.appendBE(UInt32(0))
            pkt.append(UInt8(i)); pkt.append(97)
            pkt.appendBE(base); pkt.appendBE(blockTimestamp); pkt.appendBE(UInt32(0))
            pkt.append(Data(bytes: buf.baseAddress! + (4 + i) * len, count: len))
            pkt.withUnsafeBytes { _ = endpoint.send($0) }
        }
    }
}
