import CEnet
import Foundation

/// The control stream: ENet on UDP 47999, every message AES-GCM sealed with the session's rikey (Gen7 / Sunshine V2).
/// ENet is single-threaded, so everything — service, sends, disconnects — happens on one thread.
final class ControlServer: @unchecked Sendable {
    static let port: UInt16 = 47999

    struct Session {
        let cipher: ControlCipher
        let connectData: UInt32
        let clientIP: String
        let matchByIP: Bool
    }

    enum MessageType {
        static let ping: UInt16 = 0x0200
        static let lossStats: UInt16 = 0x0201
        static let inputData: UInt16 = 0x0206
        static let invalidateRefs: UInt16 = 0x0301
        static let requestIDR: UInt16 = 0x0302
        static let startB: UInt16 = 0x0307
        static let termination: UInt16 = 0x0109
        static let rumble: UInt16 = 0x010B
        static let setMotionEvent: UInt16 = 0x5501   // Sunshine extension
    }

    var onConnected: (@Sendable () -> Void)?
    var onMessage: (@Sendable (UInt16, Data) -> Void)?
    var onDisconnected: (@Sendable (_ timedOut: Bool) -> Void)?

    private var host: UnsafeMutablePointer<ENetHost>?
    private var thread: Thread?
    private let lock = NSLock()
    private var session: Session?
    private var peer: UnsafeMutablePointer<ENetPeer>?
    private var sendSeq: UInt32 = 0
    private var outbox: [Data] = []
    private var disconnectAt: Date?
    private var lastActivity = Date()
    private var running = false
    private var dropPeer: UnsafeMutablePointer<ENetPeer>?

    func start() throws {
        enet_initialize()
        var addr = ENetAddress()
        var sin6 = sockaddr_in6()
        sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sin6.sin6_family = sa_family_t(AF_INET6)
        sin6.sin6_addr = in6addr_any
        sin6.sin6_port = Self.port.bigEndian
        withUnsafePointer(to: &sin6) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = enet_address_set_address(&addr, UnsafeMutablePointer(mutating: $0), socklen_t(MemoryLayout<sockaddr_in6>.size)) }
        }
        guard let h = enet_host_create(AF_INET6, &addr, 16, 0, 0, 0) else { throw StreamError("cannot open the control port \(Self.port)") }
        enet_socket_set_option(h.pointee.socket, ENET_SOCKOPT_QOS, 1)
        host = h
        running = true
        let t = Thread { [weak self] in self?.loop() }
        t.name = "control.enet"
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
    }

    func stop() {
        lock.withLock { running = false }
        while thread?.isFinished == false { usleep(5000) }
        thread = nil
        if let h = host { enet_host_destroy(h) }
        host = nil
    }

    /// The next connecting client must present `connectData` (or come from `clientIP` for clients without session IDs).
    func expect(_ s: Session) {
        lock.withLock {
            session = s
            sendSeq = 0
            outbox.removeAll()
            disconnectAt = nil
            if let p = peer { dropPeer = p; peer = nil }   // disconnected on the ENet thread
        }
    }

    func send(type: UInt16, payload: Data) {
        lock.withLock {
            guard let s = session else { return }
            var plain = Data(capacity: 4 + payload.count)
            plain.appendLE(type)
            plain.appendLE(UInt16(payload.count))
            plain.append(payload)
            if let sealed = s.cipher.seal(plain, seq: sendSeq) { outbox.append(sealed); sendSeq &+= 1 }
        }
    }

    /// Tells the client the stream is over (graceful), then disconnects shortly after.
    func terminate() {
        var reason = Data(); reason.appendBE(UInt32(0x8003_0023))
        send(type: MessageType.termination, payload: reason)
        lock.withLock { disconnectAt = Date().addingTimeInterval(0.4) }
    }

    func rumble(controller: UInt16, low: UInt16, high: UInt16) {
        var p = Data()
        p.appendLE(UInt32(0x00C0_FFEE)); p.appendLE(controller); p.appendLE(low); p.appendLE(high)
        send(type: MessageType.rumble, payload: p)
    }

    /// Asks the client for a controller's motion sensor (1 accelerometer, 2 gyro) at `rate` Hz; 0 stops it.
    func setMotionEvent(controller: UInt16, sensor: UInt8, rate: UInt16) {
        var p = Data()
        p.appendLE(controller); p.appendLE(rate); p.append(sensor)
        send(type: MessageType.setMotionEvent, payload: p)
    }

    private func loop() {
        var event = ENetEvent()
        while lock.withLock({ running }) {
            guard let h = host else { break }
            flushOutbox()
            let r = enet_host_service(h, &event, 5)
            if r > 0 { handle(event) }
            checkTimers()
        }
        lock.withLock { if let p = peer { enet_peer_disconnect_now(p, 0) }; peer = nil }
        if let h = host { enet_host_flush(h) }
    }

    private func flushOutbox() {
        if let old = lock.withLock({ () -> UnsafeMutablePointer<ENetPeer>? in defer { dropPeer = nil }; return dropPeer }) {
            enet_peer_disconnect_now(old, 0)
        }
        let (p, msgs) = lock.withLock { () -> (UnsafeMutablePointer<ENetPeer>?, [Data]) in
            let m = outbox; outbox.removeAll(); return (peer, m)
        }
        guard let p, !msgs.isEmpty else { return }
        for m in msgs {
            m.withUnsafeBytes { raw in
                if let pkt = enet_packet_create(raw.baseAddress, m.count, ENET_PACKET_FLAG_RELIABLE.rawValue) {
                    if enet_peer_send(p, 0, pkt) < 0 { enet_packet_destroy(pkt) }
                }
            }
        }
        if let h = host { enet_host_flush(h) }
    }

    private func checkTimers() {
        let (due, idle, p) = lock.withLock { (disconnectAt.map { Date() >= $0 } ?? false, Date().timeIntervalSince(lastActivity) > 10, peer) }
        if due, let p {
            enet_peer_disconnect_now(p, 0)
            lock.withLock { peer = nil; disconnectAt = nil; session = nil }
            onDisconnected?(false)
        } else if idle, p != nil {
            log.error("control stream: client silent for 10 s, ending the stream")
            enet_peer_disconnect_now(p!, 0)
            lock.withLock { peer = nil; session = nil }
            onDisconnected?(true)
        }
    }

    private func handle(_ e: ENetEvent) {
        switch e.type {
        case ENET_EVENT_TYPE_CONNECT:
            let ip = Self.ip(of: e.peer)
            let accept = lock.withLock { () -> Bool in
                guard let s = session, peer == nil else { return false }
                return s.matchByIP ? (s.clientIP == ip) : (e.data == s.connectData)
            }
            if accept {
                lock.withLock { peer = e.peer; lastActivity = Date() }
                log.info("control stream connected from \(ip, privacy: .public)")
                onConnected?()
            } else {
                log.error("control stream: rejected unknown peer \(ip, privacy: .public)")
                enet_peer_disconnect_now(e.peer, 0)
            }
        case ENET_EVENT_TYPE_RECEIVE:
            defer { enet_packet_destroy(e.packet) }
            let (mine, cipher) = lock.withLock { (e.peer == peer, session?.cipher) }
            guard mine, let cipher, let pkt = e.packet else { return }
            lock.withLock { lastActivity = Date() }
            let data = Data(bytes: pkt.pointee.data, count: pkt.pointee.dataLength)
            guard let plain = cipher.open(data), plain.count >= 4 else {
                log.error("control stream: undecryptable packet dropped")
                return
            }
            let type: UInt16 = plain.le(0)
            onMessage?(type, Data(plain.dropFirst(4)))
        case ENET_EVENT_TYPE_DISCONNECT:
            let mine = lock.withLock { () -> Bool in
                guard e.peer == peer else { return false }
                peer = nil; return true
            }
            if mine {
                log.info("control stream: client disconnected")
                onDisconnected?(false)
            }
        default:
            break
        }
    }

    private static func ip(of peer: UnsafeMutablePointer<ENetPeer>?) -> String {
        guard let peer else { return "" }
        var addr = peer.pointee.address
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let len = addr.addressLength
        _ = withUnsafePointer(to: &addr.address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getnameinfo($0, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) }
        }
        let s = String(cString: host)
        return s.hasPrefix("::ffff:") ? String(s.dropFirst(7)) : s
    }
}
