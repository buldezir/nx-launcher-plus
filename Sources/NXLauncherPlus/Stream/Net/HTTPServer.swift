import CryptoKit
import Foundation
import Network
import Security

struct HTTPRequest: Sendable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data
    let remoteAddress: String
    let localAddress: String
    let isTLS: Bool
    /// SHA-256 (hex) and PEM of the client certificate presented over TLS
    let clientCertFingerprint: String?
    let clientCertDER: Data?
}

struct HTTPResponse: Sendable {
    var status: Int = 200
    var contentType = "application/xml"
    var body: Data

    static func xml(_ s: String, status: Int = 200) -> HTTPResponse { HTTPResponse(status: status, body: Data(s.utf8)) }
    static func notFound() -> HTTPResponse { HTTPResponse(status: 404, contentType: "text/plain", body: Data("Not Found".utf8)) }
}

/// A small HTTP/1.1 server (one request per connection is all GameStream clients need, keep-alive is honoured).
final class HTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "http.server")
    private let port: UInt16
    private let identity: SecIdentity?
    private let handler: Handler
    private let bonjourName: String?

    init(port: UInt16, tlsIdentity: SecIdentity?, bonjourName: String? = nil, handler: @escaping Handler) {
        self.port = port
        self.identity = tlsIdentity
        self.bonjourName = bonjourName
        self.handler = handler
    }

    func start() throws {
        let params: NWParameters
        if let identity {
            let tls = NWProtocolTLS.Options()
            let sec = tls.securityProtocolOptions
            sec_protocol_options_set_local_identity(sec, sec_identity_create(identity)!)
            sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
            sec_protocol_options_set_peer_authentication_required(sec, true)
            // GameStream clients present self-signed certs; pairing decides who is trusted, not a CA
            sec_protocol_options_set_verify_block(sec, { _, _, complete in complete(true) }, queue)
            params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        } else {
            params = .tcp
        }
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        if let bonjourName { l.service = NWListener.Service(name: bonjourName, type: "_nvstream._tcp") }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        l.stateUpdateHandler = { state in
            if case .failed(let e) = state { log.error("HTTP \(self.port) failed: \(e.localizedDescription, privacy: .public)") }
        }
        l.start(queue: queue)
        listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func accept(_ c: NWConnection) {
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c else { return }
            switch state {
            case .ready: self.read(c, buffer: Data())
            case .failed, .cancelled: c.stateUpdateHandler = nil
            default: break
            }
        }
        c.start(queue: queue)
    }

    private func read(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let (req, rest) = self.parse(buf, connection: c) {
                Task {
                    let resp = await self.handler(req)
                    self.send(resp, on: c, keepAlive: (req.headers["connection"]?.lowercased() ?? "") != "close", rest: rest)
                }
                return
            }
            if done || err != nil || buf.count > 1 << 20 { c.cancel(); return }
            self.read(c, buffer: buf)
        }
    }

    private func send(_ r: HTTPResponse, on c: NWConnection, keepAlive: Bool, rest: Data) {
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 500: "Internal Server Error", 503: "Service Unavailable"][r.status] ?? "OK"
        var head = "HTTP/1.1 \(r.status) \(reason)\r\nContent-Type: \(r.contentType)\r\nContent-Length: \(r.body.count)\r\n"
        head += keepAlive ? "Connection: keep-alive\r\n\r\n" : "Connection: close\r\n\r\n"
        var out = Data(head.utf8); out.append(r.body)
        c.send(content: out, completion: .contentProcessed { [weak self] _ in
            if keepAlive { self?.read(c, buffer: rest) } else { c.cancel() }
        })
    }

    private func parse(_ buf: Data, connection c: NWConnection) -> (HTTPRequest, Data)? {
        guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: buf[buf.startIndex..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines {
            guard let colon = l.firstIndex(of: ":") else { continue }
            headers[l[..<colon].lowercased()] = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = end.upperBound
        guard buf.count - (bodyStart - buf.startIndex) >= length else { return nil }
        let body = buf[bodyStart..<(bodyStart + length)]
        let rest = Data(buf[(bodyStart + length)...])

        let target = String(first[1])
        let comps = URLComponents(string: target)
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] { query[item.name] = item.value ?? "" }

        var fp: String?, der: Data?
        if identity != nil, let meta = c.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata {
            sec_protocol_metadata_access_peer_certificate_chain(meta.securityProtocolMetadata) { cert in
                if der == nil {
                    let secCert = sec_certificate_copy_ref(cert).takeRetainedValue()
                    let d = SecCertificateCopyData(secCert) as Data
                    der = d
                    fp = SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
                }
            }
        }
        let req = HTTPRequest(method: String(first[0]), path: comps?.path ?? target, query: query, headers: headers, body: Data(body),
                              remoteAddress: Self.host(c.currentPath?.remoteEndpoint ?? c.endpoint),
                              localAddress: Self.host(c.currentPath?.localEndpoint),
                              isTLS: identity != nil, clientCertFingerprint: fp, clientCertDER: der)
        return (req, rest)
    }

    static func host(_ ep: NWEndpoint?) -> String {
        guard case .hostPort(let h, _)? = ep else { return "" }
        switch h {
        case .ipv4(let a): return "\(a)"
        case .ipv6(let a):
            let s = "\(a)"
            if s.hasPrefix("::ffff:") { return String(s.dropFirst(7)) }
            return s.components(separatedBy: "%").first ?? s
        case .name(let n, _): return n
        @unknown default: return ""
        }
    }
}
