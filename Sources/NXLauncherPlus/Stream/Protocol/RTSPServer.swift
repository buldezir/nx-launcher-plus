import Foundation
import Network

struct RTSPRequest: Sendable {
    let method: String
    let target: String
    let headers: [String: String]   // lower-cased names
    let body: String
    var cseq: String { headers["cseq"] ?? "0" }
}

struct RTSPResponse: Sendable {
    var status = 200
    var reason = "OK"
    var headers: [(String, String)] = []
    var body = ""

    static func notFound() -> RTSPResponse { RTSPResponse(status: 404, reason: "NOT FOUND") }
    static func bad() -> RTSPResponse { RTSPResponse(status: 400, reason: "BAD REQUEST") }
}

/// RTSP on 48010 the way Moonlight speaks it: one request per TCP connection, the reply ends when the server closes.
final class RTSPServer: @unchecked Sendable {
    typealias Handler = @Sendable (RTSPRequest) -> RTSPResponse
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "rtsp")
    private let handler: Handler

    init(handler: @escaping Handler) { self.handler = handler }

    func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: NvHTTP.rtspPort)!)
        l.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            c.start(queue: self.queue)
            self.read(c, Data())
        }
        l.start(queue: queue)
        listener = l
    }

    func stop() { listener?.cancel(); listener = nil }

    private func read(_ c: NWConnection, _ buf: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            var b = buf
            if let data { b.append(data) }
            if let req = Self.parse(b) {
                let resp = self.handler(req)
                var out = "RTSP/1.0 \(resp.status) \(resp.reason)\r\nCSeq: \(req.cseq)\r\n"
                for (k, v) in resp.headers { out += "\(k): \(v)\r\n" }
                if !resp.body.isEmpty { out += "Content-Length: \(resp.body.utf8.count)\r\n" }
                out += "\r\n" + resp.body
                c.send(content: Data(out.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
                return
            }
            if done || err != nil || b.count > 1 << 20 { c.cancel(); return }
            self.read(c, b)
        }
    }

    private static func parse(_ b: Data) -> RTSPRequest? {
        guard let end = b.range(of: Data("\r\n\r\n".utf8)), let head = String(data: b[..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines {
            guard let colon = l.firstIndex(of: ":") else { continue }
            headers[l[..<colon].lowercased().trimmingCharacters(in: .whitespaces)] = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let len = Int(headers["content-length"] ?? "0") ?? 0
        let bodyData = b[end.upperBound...]
        guard bodyData.count >= len else { return nil }
        let body = String(data: bodyData.prefix(len), encoding: .utf8) ?? ""
        return RTSPRequest(method: String(first[0]), target: String(first[1]), headers: headers, body: body)
    }
}

enum NetInfo {
    /// IPv4 addresses of active, non-loopback interfaces.
    static func ipv4Addresses() -> [String] {
        var out: [String] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(p.pointee.ifa_flags)
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: p.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.append(String(cString: host))
            }
        }
        return out
    }

    /// MAC of the interface that owns `ip` (for Wake-on-LAN in clients).
    static func macAddress(forIP ip: String) -> String? {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
        defer { freeifaddrs(ifap) }
        var ifName: String?
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0,
               String(cString: host) == ip { ifName = String(cString: p.pointee.ifa_name) }
        }
        guard let ifName else { return nil }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_LINK), String(cString: p.pointee.ifa_name) == ifName else { continue }
            return sa.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { dl -> String? in
                let d = dl.pointee
                guard d.sdl_alen == 6 else { return nil }
                return withUnsafeBytes(of: dl.pointee.sdl_data) { raw in
                    let bytes = raw.dropFirst(Int(d.sdl_nlen)).prefix(6)
                    return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
                }
            }
        }
        return nil
    }
}
