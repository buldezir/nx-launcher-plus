import Foundation
import Security

/// GameStream HTTP(S): serverinfo, PIN pairing, applist/appasset, launch/resume/cancel. Answers the way Sunshine does
/// (appversion 7.1.431.-1), so Moonlight and Nightjar treat this host as a plain Sunshine host.
final class NvHTTP: @unchecked Sendable {
    static let appVersion = "7.1.431.-1"
    static let gfeVersion = "3.23.0.74"
    static let httpPort: UInt16 = 47989
    static let httpsPort: UInt16 = 47984
    static let rtspPort: UInt16 = 48010

    unowned let core: StreamCore
    private var http: HTTPServer?
    private var https: HTTPServer?
    private let lock = NSLock()
    private var pairing: [String: PairingSession] = [:]

    init(core: StreamCore) { self.core = core }

    func start(bonjourName: String) throws {
        let h = HTTPServer(port: Self.httpPort, tlsIdentity: nil, bonjourName: bonjourName) { [unowned self] in await self.handle($0) }
        let s = HTTPServer(port: Self.httpsPort, tlsIdentity: core.identity.identity) { [unowned self] in await self.handle($0) }
        try h.start(); try s.start()
        http = h; https = s
    }

    func stop() {
        http?.stop(); https?.stop()
        http = nil; https = nil
        lock.withLock { for (_, s) in pairing { s.cancel() }; pairing.removeAll() }
    }

    // MARK: routing

    private func handle(_ r: HTTPRequest) async -> HTTPResponse {
        let q = Dictionary(r.query.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        var client: PairedClient?
        if r.isTLS {
            // over TLS only paired certificates are served; the rest are told they are not authorized
            guard let fp = r.clientCertFingerprint, let c = core.paired.all.first(where: { $0.fingerprint == fp }) else {
                return .xml("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<root status_code=\"401\" query=\"\(xmlEscape(r.path))\" status_message=\"The client is not authorized. Certificate verification failed.\"/>")
            }
            client = c
        }
        log.debug("\(r.isTLS ? "https" : "http", privacy: .public) \(r.path, privacy: .public) from \(r.remoteAddress, privacy: .public)")
        switch r.path {
        case "/serverinfo": return serverInfo(r, q, paired: client != nil)
        case "/pair": return await pair(r, q)
        case "/unpair": return unpair(r, q, client: client)
        case "/applist" where client != nil: return await appList()
        case "/appasset" where client != nil: return await appAsset(q)
        case "/launch" where client != nil: return await launch(r, q, client: client!)
        case "/resume" where client != nil: return await resume(r, q, client: client!)
        case "/cancel" where client != nil:
            await core.cancelApp()
            return .xml(xmlRoot(200, "<cancel>1</cancel>"))
        default:
            return HTTPResponse(status: 404, body: Data(xmlRoot(404).utf8))
        }
    }

    // MARK: serverinfo

    private func serverInfo(_ r: HTTPRequest, _ q: [String: String], paired: Bool) -> HTTPResponse {
        let local = r.localAddress.contains(":") || r.localAddress.isEmpty ? "127.0.0.1" : r.localAddress
        let current = core.currentApp
        var b = ""
        b += xmlTag("hostname", core.hostName)
        b += xmlTag("appversion", Self.appVersion)
        b += xmlTag("GfeVersion", Self.gfeVersion)
        b += xmlTag("uniqueid", core.identity.uniqueID)
        b += xmlTag("HttpsPort", Self.httpsPort)
        b += xmlTag("ExternalPort", Self.httpPort)
        b += xmlTag("MaxLumaPixelsHEVC", core.hevcAllowed ? 1_869_449_984 : 0)
        b += xmlTag("mac", r.isTLS ? (NetInfo.macAddress(forIP: local) ?? "00:00:00:00:00:00") : "00:00:00:00:00:00")
        b += xmlTag("LocalIP", local)
        b += xmlTag("ServerCodecModeSupport", core.hevcAllowed ? 0x101 : 0x1)
        b += xmlTag("PairStatus", (r.isTLS && paired) ? 1 : 0)
        b += xmlTag("currentgame", current?.id ?? 0)
        b += xmlTag("currentgameuuid", current?.uuid ?? "")
        b += xmlTag("state", current == nil ? "SUNSHINE_SERVER_FREE" : "SUNSHINE_SERVER_BUSY")
        return .xml(xmlRoot(200, b))
    }

    // MARK: apps

    private func appList() async -> HTTPResponse {
        var b = ""
        for app in await core.apps() {
            b += "<App>" + xmlTag("IsHdrSupported", 0) + xmlTag("AppTitle", app.title) + xmlTag("ID", app.id) + xmlTag("UUID", app.uuid) + "</App>"
        }
        return .xml(xmlRoot(200, b))
    }

    private func appAsset(_ q: [String: String]) async -> HTTPResponse {
        let id = Int32(q["appid"] ?? "") ?? 0
        if let png = await core.boxArt(appID: id) { return HTTPResponse(contentType: "image/png", body: png) }
        return HTTPResponse(status: 404, body: Data(xmlRoot(404).utf8))
    }

    // MARK: launch / resume

    private func parseLaunch(_ r: HTTPRequest, _ q: [String: String]) -> LaunchParams? {
        guard let keyHex = q["rikey"], let key = Data(hex: keyHex), key.count == 16,
              let idStr = q["rikeyid"], let rid = Int64(idStr) else { return nil }
        let mode = (q["mode"] ?? "").split(separator: "x").map { Double($0) ?? 0 }
        let w = mode.count > 0 ? Int(mode[0]) : 1920, h = mode.count > 1 ? Int(mode[1]) : 1080
        let fps = mode.count > 2 ? Int(mode[2].rounded()) : 60
        return LaunchParams(rikey: key, rikeyid: UInt32(truncatingIfNeeded: rid), width: w > 0 ? w : 1920, height: h > 0 ? h : 1080,
                            fps: fps > 0 ? fps : 60, surroundInfo: Int(q["surroundaudioinfo"] ?? "") ?? 196_610,
                            playLocalAudio: q["localaudioplaymode"] == "1",
                            pingPayload: StreamCrypto.random(8).hex,
                            connectData: UInt32.random(in: 1...UInt32(Int32.max)),
                            clientAddress: r.remoteAddress)
    }

    private func sessionURL(_ r: HTTPRequest) -> String {
        let local = r.localAddress
        let host = local.contains(":") ? "[\(local)]" : local
        return "rtsp://\(host):\(Self.rtspPort)"
    }

    private func launch(_ r: HTTPRequest, _ q: [String: String], client: PairedClient) async -> HTTPResponse {
        guard q["appid"] != nil, q["localaudioplaymode"] != nil, let params = parseLaunch(r, q) else {
            return .xml(xmlRoot(400, message: "Missing a required launch parameter", "<resume>0</resume>"))
        }
        let appID = Int32(q["appid"] ?? "") ?? 0
        if core.currentApp != nil && core.currentApp?.id != appID {
            return .xml(xmlRoot(400, message: "An app is already running on this host", "<resume>0</resume>"))
        }
        guard let app = await core.apps().first(where: { $0.id == appID || $0.uuid == q["appuuid"] }) else {
            return .xml(xmlRoot(404, message: "Failed to start the specified application", "<gamesession>0</gamesession>"))
        }
        do {
            try await core.launch(app: app, params: params, client: client)
        } catch {
            return .xml(xmlRoot(503, message: "\(error.localizedDescription)", "<gamesession>0</gamesession>"))
        }
        return .xml(xmlRoot(200, xmlTag("sessionUrl0", sessionURL(r)) + xmlTag("gamesession", 1)))
    }

    private func resume(_ r: HTTPRequest, _ q: [String: String], client: PairedClient) async -> HTTPResponse {
        guard core.currentApp != nil else { return .xml(xmlRoot(503, message: "No running app to resume", "<resume>0</resume>")) }
        guard let params = parseLaunch(r, q) else {
            return .xml(xmlRoot(400, message: "Missing a required resume parameter", "<resume>0</resume>"))
        }
        do { try await core.resume(params: params, client: client) } catch {
            return .xml(xmlRoot(503, message: "\(error.localizedDescription)", "<resume>0</resume>"))
        }
        return .xml(xmlRoot(200, xmlTag("sessionUrl0", sessionURL(r)) + xmlTag("resume", 1)))
    }

    // MARK: pairing

    private func unpair(_ r: HTTPRequest, _ q: [String: String], client: PairedClient?) -> HTTPResponse {
        if r.isTLS, let client {
            core.unpair(fingerprint: client.fingerprint)
        } else if let id = q["uniqueid"] {
            lock.withLock { pairing.removeValue(forKey: id)?.cancel() }
        }
        return .xml(xmlRoot(200))
    }

    private func pairFail(_ id: String?, _ msg: String) -> HTTPResponse {
        if let id { lock.withLock { pairing.removeValue(forKey: id)?.cancel() } }
        log.error("pairing failed: \(msg, privacy: .public)")
        return .xml(xmlRoot(400, message: msg, "<paired>0</paired>"))
    }

    private func pair(_ r: HTTPRequest, _ q: [String: String]) async -> HTTPResponse {
        guard let uid = q["uniqueid"] else { return .xml(xmlRoot(400, message: "Missing uniqueid parameter")) }

        if q["phrase"] == "pairchallenge" {
            return .xml(xmlRoot(200, "<paired>1</paired>"))   // only paired certificates reach here over TLS
        }

        if q["phrase"] == "getservercert" {
            guard let saltHex = q["salt"], saltHex.count >= 32, let salt = Data(hex: String(saltHex.prefix(32))),
                  let certHex = q["clientcert"], let pemData = Data(hex: certHex),
                  let pem = String(data: pemData, encoding: .utf8), let der = PEM.der(from: pem),
                  let sig = DER.certificateSignature(der) else { return pairFail(uid, "Invalid pairing request") }
            let session = PairingSession(uniqueID: uid, deviceName: q["devicename"] ?? "Moonlight", clientPEM: pem, clientDER: der,
                                         clientCertSignature: sig, salt: salt)
            lock.withLock {
                pairing.removeValue(forKey: uid)?.cancel()
                pairing[uid] = session
            }
            guard let entry = await core.requestPIN(deviceName: session.deviceName, address: r.remoteAddress, session: session) else {
                lock.withLock { if pairing[uid] === session { pairing[uid] = nil } }
                return .xml(xmlRoot(400, message: "Pairing request cancelled by operator", "<paired>0</paired>"))
            }
            session.friendlyName = entry.name
            session.key = StreamCrypto.sha256(salt, Data(entry.pin.utf8)).prefix(16)
            session.phase = .serverCert
            return .xml(xmlRoot(200, "<paired>1</paired>" + xmlTag("plaincert", Data(core.identity.certPEM.utf8).hexUpper)))
        }

        guard let session = lock.withLock({ pairing[uid] }), let key = session.key else {
            return .xml(xmlRoot(400, message: "Invalid uniqueid", "<paired>0</paired>"))
        }

        if let hex = q["clientchallenge"] {
            guard session.phase == .serverCert else { return pairFail(uid, "Out of order call to clientchallenge") }
            guard let enc = Data(hex: hex), let challenge = StreamCrypto.aesECB(enc, key: key, encrypt: false) else {
                return pairFail(uid, "Invalid client challenge")
            }
            session.serverSecret = StreamCrypto.random(16)
            session.serverChallenge = StreamCrypto.random(16)
            let hash = StreamCrypto.sha256(challenge.prefix(16), core.identity.certSignature, session.serverSecret)
            guard let resp = StreamCrypto.aesECB(hash + session.serverChallenge, key: key, encrypt: true) else { return pairFail(uid, "crypto") }
            session.phase = .clientChallenge
            return .xml(xmlRoot(200, "<paired>1</paired>" + xmlTag("challengeresponse", resp.hexUpper)))
        }

        if let hex = q["serverchallengeresp"] {
            guard session.phase == .clientChallenge else { return pairFail(uid, "Out of order call to serverchallengeresp") }
            guard let enc = Data(hex: hex), let hash = StreamCrypto.aesECB(enc, key: key, encrypt: false),
                  let sig = core.identity.sign(session.serverSecret) else { return pairFail(uid, "Invalid server challenge response") }
            session.clientHash = hash.prefix(32)
            session.phase = .serverChallengeResp
            return .xml(xmlRoot(200, xmlTag("pairingsecret", (session.serverSecret + sig).hexUpper) + "<paired>1</paired>"))
        }

        if let hex = q["clientpairingsecret"] {
            guard session.phase == .serverChallengeResp else { return pairFail(uid, "Out of order call to clientpairingsecret") }
            guard let data = Data(hex: hex), data.count > 16 else { return pairFail(uid, "Client pairing secret too short") }
            let secret = data.prefix(16), signature = data.dropFirst(16)
            let expect = StreamCrypto.sha256(session.serverChallenge, session.clientCertSignature, Data(secret))
            let ok = expect == session.clientHash && Self.verify(der: session.clientDER, data: Data(secret), signature: Data(signature))
            lock.withLock { pairing[uid] = nil }
            if ok {
                core.addPaired(name: session.friendlyName ?? session.deviceName, pem: session.clientPEM, der: session.clientDER)
            } else {
                log.error("pairing with \(session.deviceName, privacy: .public) failed: wrong PIN or bad signature")
                core.pairingFailed(deviceName: session.deviceName)
            }
            return .xml(xmlRoot(200, "<paired>\(ok ? 1 : 0)</paired>"))
        }

        return pairFail(uid, "Invalid pairing request")
    }

    private static func verify(der: Data, data: Data, signature: Data) -> Bool {
        guard let cert = SecCertificateCreateWithData(nil, der as CFData), let key = SecCertificateCopyKey(cert) else { return false }
        for alg in [SecKeyAlgorithm.rsaSignatureMessagePKCS1v15SHA256, .ecdsaSignatureMessageX962SHA256] where SecKeyIsAlgorithmSupported(key, .verify, alg) {
            if SecKeyVerifySignature(key, alg, data as CFData, signature as CFData, nil) { return true }
        }
        return false
    }
}

final class PairingSession: @unchecked Sendable {
    enum Phase { case none, serverCert, clientChallenge, serverChallengeResp }
    let uniqueID: String
    let deviceName: String
    let clientPEM: String
    let clientDER: Data
    let clientCertSignature: Data
    let salt: Data
    var friendlyName: String?
    var key: Data?
    var phase = Phase.none
    var serverSecret = Data(), serverChallenge = Data(), clientHash = Data()
    var onCancel: (() -> Void)?

    init(uniqueID: String, deviceName: String, clientPEM: String, clientDER: Data, clientCertSignature: Data, salt: Data) {
        self.uniqueID = uniqueID; self.deviceName = deviceName; self.clientPEM = clientPEM
        self.clientDER = clientDER; self.clientCertSignature = clientCertSignature; self.salt = salt
    }

    func cancel() { onCancel?(); onCancel = nil }
}
