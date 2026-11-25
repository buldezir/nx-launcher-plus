import Foundation
import Security

/// The host's long-lived RSA-2048 key and self-signed certificate (GameStream pairs against it and TLS on 47984 uses it),
/// plus its unique ID. Generated once with the system's openssl into Application Support.
///
/// The certificate is X.509 v3. The system's LibreSSL made v1 without extensions (until 2026-11-25), and clients on
/// rustls/webpki (Nightjar 6.4) cannot parse v1: they drop the TLS step of pairing ("certificate unknown") and unpair.
/// A v1 certificate is replaced once at start (the old files kept beside it as `*.v1`); paired clients pin the
/// certificate, so they pair again. The unique ID stays, so they still know the host.
final class ServerIdentity: @unchecked Sendable {
    let uniqueID: String
    let certPEM: String
    let certDER: Data
    let certSignature: Data
    let privateKey: SecKey
    let identity: SecIdentity

    static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("NXLauncherPlus", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static let p12Password = "nxlauncherplus"

    static func loadOrCreate() throws -> ServerIdentity {
        let dir = folder
        let keyURL = dir.appendingPathComponent("host-key.pem")
        let certURL = dir.appendingPathComponent("host-cert.pem")
        let p12URL = dir.appendingPathComponent("host.p12")
        let idURL = dir.appendingPathComponent("uniqueid")
        let fm = FileManager.default
        if let pem = try? String(contentsOf: certURL, encoding: .utf8), let der = PEM.der(from: pem), DER.certificateVersion(der) == 1 {
            for url in [keyURL, certURL, p12URL] where fm.fileExists(atPath: url.path) {
                let old = url.deletingPathExtension().appendingPathExtension("v1." + url.pathExtension)
                try? fm.removeItem(at: old)
                try fm.moveItem(at: url, to: old)
            }
            log.info("host certificate was X.509 v1; making a v3 one (paired clients pair again)")
        }
        if !fm.fileExists(atPath: p12URL.path) || !fm.fileExists(atPath: certURL.path) {
            try run("/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "7300",
                                         "-subj", "/CN=Sunshine Gamestream Host",
                                         "-addext", "basicConstraints=critical,CA:FALSE",
                                         "-addext", "keyUsage=critical,digitalSignature,keyEncipherment",
                                         "-addext", "extendedKeyUsage=serverAuth,clientAuth",
                                         "-keyout", keyURL.path, "-out", certURL.path])
            try run("/usr/bin/openssl", ["pkcs12", "-export", "-inkey", keyURL.path, "-in", certURL.path, "-out", p12URL.path,
                                         "-passout", "pass:\(p12Password)", "-name", "NX Launcher+ host"])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p12URL.path)
        }
        var uniqueID = (try? String(contentsOf: idURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if uniqueID.isEmpty {
            uniqueID = UUID().uuidString
            try uniqueID.write(to: idURL, atomically: true, encoding: .utf8)
        }

        let pem = try String(contentsOf: certURL, encoding: .utf8)
        guard let der = PEM.der(from: pem) else { throw StreamError("host certificate unreadable") }
        guard let sig = DER.certificateSignature(der) else { throw StreamError("host certificate signature unreadable") }

        let p12 = try Data(contentsOf: p12URL)
        var items: CFArray?
        let opts: [String: Any] = [kSecImportExportPassphrase as String: p12Password, kSecImportToMemoryOnly as String: true]
        let status = SecPKCS12Import(p12 as CFData, opts as CFDictionary, &items)
        guard status == errSecSuccess, let arr = items as? [[String: Any]], let first = arr.first,
              let idAny = first[kSecImportItemIdentity as String] else {
            throw StreamError("cannot import host identity (\(status))")
        }
        let identity = idAny as! SecIdentity
        var key: SecKey?
        guard SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key else { throw StreamError("host key unreadable") }
        return ServerIdentity(uniqueID: uniqueID, certPEM: pem, certDER: der, certSignature: sig, privateKey: key, identity: identity)
    }

    private init(uniqueID: String, certPEM: String, certDER: Data, certSignature: Data, privateKey: SecKey, identity: SecIdentity) {
        self.uniqueID = uniqueID; self.certPEM = certPEM; self.certDER = certDER
        self.certSignature = certSignature; self.privateKey = privateKey; self.identity = identity
    }

    func sign(_ data: Data) -> Data? {
        SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, data as CFData, nil) as Data?
    }

    private static func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        let err = Pipe(); p.standardError = err
        try p.run(); p.waitUntilExit()
        if p.terminationStatus != 0 {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw StreamError("openssl failed: \(msg.prefix(200))")
        }
    }
}

struct StreamError: Error, CustomStringConvertible, LocalizedError {
    let description: String
    init(_ d: String) { description = d }
    var errorDescription: String? { description }
}

enum PEM {
    static func der(from pem: String) -> Data? {
        let body = pem.components(separatedBy: "\n")
            .filter { !$0.hasPrefix("-----") }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Data(base64Encoded: body, options: .ignoreUnknownCharacters)
    }
}

/// Just enough DER to take a certificate apart: Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue BIT STRING }
enum DER {
    private static func header(_ d: [UInt8], _ i: Int) -> (tag: UInt8, len: Int, body: Int)? {
        guard i + 2 <= d.count else { return nil }
        let tag = d[i]
        var len = Int(d[i + 1]), p = i + 2
        if len & 0x80 != 0 {
            let n = len & 0x7f
            guard n <= 4, p + n <= d.count else { return nil }
            len = 0
            for k in 0..<n { len = (len << 8) | Int(d[p + k]) }
            p += n
        }
        guard p + len <= d.count else { return nil }
        return (tag, len, p)
    }

    /// The X.509 version (1 or 3): v1 leaves out the TBSCertificate's `[0]` version field.
    static func certificateVersion(_ data: Data) -> Int? {
        let d = [UInt8](data)
        guard let cert = header(d, 0), cert.tag == 0x30, let tbs = header(d, cert.body), tbs.tag == 0x30,
              let first = header(d, tbs.body) else { return nil }
        guard first.tag == 0xA0 else { return 1 }
        guard let v = header(d, first.body), v.tag == 0x02, v.len == 1 else { return nil }
        return Int(d[v.body]) + 1
    }

    static func certificateSignature(_ data: Data) -> Data? {
        let d = [UInt8](data)
        guard let cert = header(d, 0), cert.tag == 0x30 else { return nil }
        guard let tbs = header(d, cert.body) else { return nil }
        let algStart = tbs.body + tbs.len
        guard let alg = header(d, algStart) else { return nil }
        let sigStart = alg.body + alg.len
        guard let sig = header(d, sigStart), sig.tag == 0x03, sig.len >= 1 else { return nil }
        return Data(d[(sig.body + 1)..<(sig.body + sig.len)])   // skip the unused-bits byte
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    var hexUpper: String { map { String(format: "%02X", $0) }.joined() }

    init?(hex: String) {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        func v(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 65...70: return c - 55
            case 97...102: return c - 87
            default: return nil
            }
        }
        var i = 0
        while i < chars.count {
            guard let hi = v(chars[i]), let lo = v(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo); i += 2
        }
        self = out
    }
}
