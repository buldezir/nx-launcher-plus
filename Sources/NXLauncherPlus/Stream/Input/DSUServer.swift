import Foundation

/// A DSU (cemuhook protocol 1001) server on 127.0.0.1: one controller, slot 0, for MacNativeGames builds, which read a
/// DSU pad's buttons, sticks and motion (`TOTK_DSU`, macnativegames `docs/controls.md` "DSU / Cemuhook input on Mac").
/// The game registers for slot 0 and re-registers while it runs; the server sends the pad to every game registered in
/// the last few seconds, at once when it changes and every 10 ms besides (a game releases a pad it has not heard from in
/// 500 ms).
final class DSUServer: @unchecked Sendable {
    /// Byte 36 (d-pad, Options, sticks, Share) and byte 37 (face buttons by position, shoulders, triggers).
    struct Pad: Equatable {
        var buttons1: UInt8 = 0, buttons2: UInt8 = 0, home: UInt8 = 0, touchClick: UInt8 = 0
        var lx: UInt8 = 128, ly: UInt8 = 128, rx: UInt8 = 128, ry: UInt8 = 128
        var leftTrigger: UInt8 = 0, rightTrigger: UInt8 = 0
    }

    /// The DSU frame as MacNativeGames decodes it (shared/runtime/dsu_protocol.h): acceleration in G, rotation in degrees
    /// per second as pitch, yaw, roll.
    struct Motion: Equatable {
        var acc = SIMD3<Float>(0, 0, -1)
        var gyro = SIMD3<Float>(repeating: 0)   // pitch, yaw, roll
    }

    let port: UInt16
    /// A stream's server always has its controller. A local one (LocalControllers) has one only while a pad is
    /// attached: otherwise it sends nothing, and the game lets go of its DSU pad and keeps its own controllers.
    let alwaysConnected: Bool
    private var hasPad = false
    private let fd: Int32
    private let lock = NSLock()
    private var pad = Pad()
    private var motion: Motion?
    private var motionStamp: UInt64 = 0         // µs since start; 0 while there is no motion
    private var sequence: UInt32 = 0
    private var clients: [UInt64: (addr: sockaddr_in, seen: Date)] = [:]
    private let start = DispatchTime.now()
    private let queue = DispatchQueue(label: "dsu", qos: .userInteractive)
    private var reader: DispatchSourceRead?
    private var timer: DispatchSourceTimer?

    /// Binds the first free port from 26760 (the protocol's usual one) on 127.0.0.1.
    init(alwaysConnected: Bool = true) throws {
        self.alwaysConnected = alwaysConnected
        let sock = socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { throw StreamError("DSU: no socket") }
        var bound: UInt16?
        for p in UInt16(26760)...26769 {
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = p.bigEndian
            a.sin_addr.s_addr = inet_addr("127.0.0.1")
            let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            if r == 0 { bound = p; break }
        }
        guard let bound else { close(sock); throw StreamError("DSU: ports 26760-26769 are taken") }
        fd = sock
        port = bound
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let r = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        r.setEventHandler { [weak self] in self?.receive() }
        r.resume()
        reader = r
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(10))
        t.setEventHandler { [weak self] in self?.broadcast() }
        t.resume()
        timer = t
        log.info("DSU server on 127.0.0.1:\(bound)")
    }

    deinit {
        timer?.cancel(); reader?.cancel()
        close(fd)
    }

    var endpoint: String { "127.0.0.1:\(port)" }

    func update(_ p: Pad) {
        let changed = lock.withLock { () -> Bool in defer { pad = p; hasPad = true }; return pad != p || !hasPad }
        if changed { queue.async { [weak self] in self?.broadcast() } }
    }

    /// A new motion sample; nil when the controller has none (the game keeps its own motion then).
    func update(_ m: Motion?) {
        lock.withLock {
            motion = m
            motionStamp = m == nil ? 0 : max(motionStamp + 1, (DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1000)
        }
        queue.async { [weak self] in self?.broadcast() }
    }

    /// Nothing held, sticks centered, no motion.
    func clear() {
        lock.withLock { pad = Pad(); motion = nil; motionStamp = 0; hasPad = false }
        queue.async { [weak self] in self?.broadcast() }
    }

    // MARK: network

    private func receive() {
        var buf = [UInt8](repeating: 0, count: 512)
        while true {
            var from = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) } }
            guard n > 0 else { return }
            // a registration for pad data ("DSUC", 0x100002), for slot 0 or every slot
            guard n >= 22, buf[0] == 0x44, buf[1] == 0x53, buf[2] == 0x55, buf[3] == 0x43,
                  Self.u32(buf, 16) == 0x100002, buf[20] == 0 || buf[21] == 0 else { continue }
            let key = UInt64(from.sin_addr.s_addr) << 16 | UInt64(from.sin_port)
            let isNew = lock.withLock { () -> Bool in
                defer { clients[key] = (from, Date()) }
                return clients[key] == nil
            }
            if isNew { log.info("DSU: a game registered from port \(UInt16(bigEndian: from.sin_port))") }
        }
    }

    private func broadcast() {
        let (targets, packet) = lock.withLock { () -> ([sockaddr_in], [UInt8]) in
            let now = Date()
            clients = clients.filter { now.timeIntervalSince($0.value.seen) < 5 }
            guard !clients.isEmpty, alwaysConnected || hasPad else { return ([], []) }
            sequence &+= 1
            return (clients.values.map(\.addr), Self.packet(pad: pad, motion: motion, stamp: motionStamp, sequence: sequence))
        }
        for var a in targets {
            _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, packet, packet.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            } }
        }
    }

    // MARK: protocol

    /// A pad data message (0x100002) for slot 0: 100 bytes, CRC-32 over the packet with the CRC field zeroed.
    static func packet(pad: Pad, motion: Motion?, stamp: UInt64, sequence: UInt32) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 100)
        p[0] = 0x44; p[1] = 0x53; p[2] = 0x55; p[3] = 0x53            // "DSUS"
        put16(&p, 4, 1001); put16(&p, 6, 84)                          // protocol, length after the header
        put32(&p, 12, 0x4E58_4C50)                                    // server id
        put32(&p, 16, 0x100002)
        p[20] = 0; p[21] = 2; p[22] = 2; p[23] = 2                    // slot 0, connected, full gyro, Bluetooth
        p[24] = 0x4E; p[25] = 0x58; p[26] = 0x4C; p[29] = 1           // MAC
        p[30] = 0x05                                                   // battery full
        p[31] = 1                                                      // active
        put32(&p, 32, sequence)
        p[36] = pad.buttons1; p[37] = pad.buttons2; p[38] = pad.home; p[39] = pad.touchClick
        p[40] = pad.lx; p[41] = pad.ly; p[42] = pad.rx; p[43] = pad.ry
        p[54] = pad.rightTrigger; p[55] = pad.leftTrigger              // analog R2, L2
        if let m = motion {
            put32(&p, 68, UInt32(stamp & 0xFFFF_FFFF)); put32(&p, 72, UInt32(stamp >> 32))
            for i in 0..<3 {
                put32(&p, 76 + 4 * i, m.acc[i].bitPattern)
                put32(&p, 88 + 4 * i, m.gyro[i].bitPattern)
            }
        }
        put32(&p, 8, crc32(p))
        return p
    }

    /// CRC-32 (IEEE, as zlib's).
    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            c ^= UInt32(b)
            for _ in 0..<8 { c = (c >> 1) ^ ((0 &- (c & 1)) & 0xEDB8_8320) }
        }
        return ~c
    }

    private static func put16(_ p: inout [UInt8], _ o: Int, _ v: UInt16) { p[o] = UInt8(v & 0xFF); p[o + 1] = UInt8(v >> 8) }
    private static func put32(_ p: inout [UInt8], _ o: Int, _ v: UInt32) { for i in 0..<4 { p[o + i] = UInt8((v >> (8 * UInt32(i))) & 0xFF) } }
    private static func u32(_ p: [UInt8], _ o: Int) -> UInt32 { UInt32(p[o]) | UInt32(p[o + 1]) << 8 | UInt32(p[o + 2]) << 16 | UInt32(p[o + 3]) << 24 }
}

/// A streamed MacNativeGames game's controller: the client's first controller goes to the game's DSU pad. The game reads
/// a DSU pad's face buttons by position (the right one is Switch A) whatever its own controller settings say, so the
/// stream's face-button setting is applied here: by label, Xbox A goes to the right button and is Switch A, as in the
/// nxnative path (GameInputSink). Nintendo controllers are always by position. Keyboard and mouse go
/// to `keyboardMouse` when there is one (a game on the Mac's own screen, in front), else nowhere: a game on the stream
/// display never has the keyboard, and system-wide keys would land in whatever app is in front.
final class DSUInputSink: InputSink, @unchecked Sendable {
    private let server: DSUServer
    private let keyboardMouse: InputSink?
    private let layout: FaceButtonLayout
    private let lock = NSLock()
    private var player: Int?
    private var acc: SIMD3<Float>?, rot: SIMD3<Float>?
    private var kinds: [Int: ControllerInfo.Kind] = [:]

    init(server: DSUServer, keyboardMouse: InputSink?, faceButtons: FaceButtonLayout = .position) {
        self.server = server
        self.keyboardMouse = keyboardMouse
        self.layout = faceButtons
    }

    func handle(_ input: RemoteInput) {
        switch input {
        case .gamepad(let s):
            // the lowest connected controller is the game's; the next one takes over when it goes away
            let first = (0..<16).first { s.activeMask & (1 << $0) != 0 }
            let (mine, byPosition) = lock.withLock { () -> (Bool, Bool) in
                if first != player { player = first; acc = nil; rot = nil }
                return (s.index == first, layout == .position || kinds[s.index] == .nintendo)
            }
            if mine { server.update(Self.pad(s, byPosition: byPosition)) } else if first == nil { server.clear() }
        case .motion(let index, let sensor, let x, let y, let z):
            let m = lock.withLock { () -> DSUServer.Motion? in
                guard index == player else { return nil }
                switch sensor {
                case .accelerometer: acc = GameInputSink.appleAcceleration(x, y, z)
                case .gyro: rot = GameInputSink.appleRotation(x, y, z)
                }
                return Self.motion(acc: acc ?? SIMD3(0, 0, -1), rot: rot ?? .zero)
            }
            if let m { server.update(m) }
        case .gamepadArrival(let info):
            lock.withLock { kinds[info.index] = info.kind }
        case .key, .text, .mouseMove, .mouseAbsolute, .mouseButton, .scroll, .touch:
            keyboardMouse?.handle(input)
        case .battery:
            break
        }
    }

    func reset() {
        lock.withLock { player = nil; acc = nil; rot = nil }
        server.clear()
        keyboardMouse?.reset()
    }

    /// Moonlight's controller (XInput layout, sticks ±32767 with y up) as a DSU pad (DualShock 4 layout, sticks 0-255
    /// with 255 up). DSU face bits are positions: north 0x80, east 0x40, south 0x20, west 0x10.
    static func pad(_ s: GamepadState, byPosition: Bool = true) -> DSUServer.Pad {
        let f = s.buttons
        func bit(_ flag: UInt32, _ v: UInt8) -> UInt8 { f & flag != 0 ? v : 0 }
        func stick(_ v: Int16) -> UInt8 { UInt8(clamping: 128 + Int(v) / 256) }
        var p = DSUServer.Pad()
        p.buttons1 = bit(MLButton.left, 0x80) | bit(MLButton.down, 0x40) | bit(MLButton.right, 0x20) | bit(MLButton.up, 0x10)
            | bit(MLButton.play, 0x08) | bit(MLButton.rsClick, 0x04) | bit(MLButton.lsClick, 0x02) | bit(MLButton.back, 0x01)
        // by position each button keeps its place (Xbox A, at the bottom, is Switch B); by label each goes where the
        // Switch button of its name is (A right, B bottom, X top, Y left)
        let face = byPosition
            ? bit(MLButton.y, 0x80) | bit(MLButton.b, 0x40) | bit(MLButton.a, 0x20) | bit(MLButton.x, 0x10)
            : bit(MLButton.x, 0x80) | bit(MLButton.a, 0x40) | bit(MLButton.b, 0x20) | bit(MLButton.y, 0x10)
        p.buttons2 = face | bit(MLButton.rb, 0x08) | bit(MLButton.lb, 0x04)
            | (s.rightTrigger > 40 ? 0x02 : 0) | (s.leftTrigger > 40 ? 0x01 : 0)
        p.home = bit(MLButton.special, 1)
        p.touchClick = bit(MLButton.touchpad, 1)
        p.lx = stick(s.lx); p.ly = stick(s.ly); p.rx = stick(s.rx); p.ry = stick(s.ry)
        p.leftTrigger = s.leftTrigger; p.rightTrigger = s.rightTrigger
        return p
    }

    /// Apple's controller frame (what GameInputSink makes of the client's sensors) as DSU motion. MacNativeGames turns a
    /// DSU sample into Apple's frame as acc = (x, y, z), rotation = (pitch, -roll, yaw) in rad/s (dsu_decode), so this is
    /// its inverse: the game gets the same motion an Apple controller of its own would give.
    static func motion(acc: SIMD3<Float>, rot: SIMD3<Float>) -> DSUServer.Motion {
        let deg = rot * (180 / .pi)
        return DSUServer.Motion(acc: acc, gyro: SIMD3(deg.x, deg.z, -deg.y))
    }
}
