import Foundation

/// A dual-stack UDP socket for one media stream: learns the client's address from its PINGs
/// (16-char session payload + BE32 seq, or legacy "PING" matched by IP) and sends to it.
final class UDPEndpoint: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var peer: sockaddr_storage?
    private var peerLen: socklen_t = 0
    private var pingPayload: [UInt8]?
    private var legacyIP: String?
    private var thread: Thread?
    private var running = true
    var onPeer: (@Sendable () -> Void)?

    init(port: UInt16, trafficClass: Int32) throws {
        self.port = port
        fd = socket(AF_INET6, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw StreamError("socket() failed") }
        var off: Int32 = 0, on: Int32 = 1
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var buf: Int32 = 4 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
        var tc = trafficClass
        setsockopt(fd, IPPROTO_IPV6, IPV6_TCLASS, &tc, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_IP, IP_TOS, &tc, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in6()
        a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        a.sin6_family = sa_family_t(AF_INET6)
        a.sin6_port = port.bigEndian
        a.sin6_addr = in6addr_any
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        guard r == 0 else { Darwin.close(fd); throw StreamError("UDP port \(port) is in use") }
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let t = Thread { [weak self] in self?.receiveLoop() }
        t.name = "udp.\(port)"
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
    }

    private var closed = false

    deinit { if !closed { Darwin.close(fd) } }

    func shutdown() {
        lock.withLock { running = false }
        while thread?.isFinished == false { usleep(5000) }
        if !closed { closed = true; Darwin.close(fd) }
    }

    /// Starts expecting the pings of a new session.
    func expect(pingPayload: String, legacyIP: String) {
        lock.withLock {
            self.pingPayload = Array(pingPayload.utf8)
            self.legacyIP = legacyIP
            peer = nil
        }
    }

    func reset() { lock.withLock { peer = nil; pingPayload = nil } }

    var hasPeer: Bool { lock.withLock { peer != nil } }

    @discardableResult
    func send(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard var p = lock.withLock({ peer }) else { return false }
        let len = lock.withLock { peerLen }
        let n = withUnsafePointer(to: &p) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes.baseAddress, bytes.count, 0, $0, len) } }
        if n < 0 && errno == ENOBUFS { usleep(200); return false }
        return n == bytes.count
    }

    private func receiveLoop() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while lock.withLock({ running }) {
            var from = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &from) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buf, buf.count, 0, $0, &len) }
            }
            guard n > 0 else { continue }
            let (expected, ip) = lock.withLock { (pingPayload, legacyIP) }
            var ok = false
            if let expected, n >= 20, Array(buf[0..<16]) == expected { ok = true }
            else if n == 4, buf[0] == 0x50, buf[1] == 0x49, buf[2] == 0x4E, buf[3] == 0x47, let ip, Self.host(from) == ip { ok = true }
            guard ok else { continue }
            let isNew = lock.withLock { () -> Bool in
                let changed = peer == nil
                peer = from; peerLen = len
                return changed
            }
            if isNew {
                log.info("UDP \(self.port): client at \(Self.host(from), privacy: .public)")
                onPeer?()
            }
        }
    }

    static func host(_ ss: sockaddr_storage) -> String {
        var s = ss
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        _ = withUnsafePointer(to: &s) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getnameinfo($0, socklen_t($0.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        } }
        let r = String(cString: host)
        return r.hasPrefix("::ffff:") ? String(r.dropFirst(7)) : r
    }
}
