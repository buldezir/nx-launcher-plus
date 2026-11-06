import CommonCrypto
import CryptoKit
import Foundation

enum StreamCrypto {
    /// AES-128-ECB without padding (GameStream pairing); input must be a multiple of 16 bytes.
    static func aesECB(_ data: Data, key: Data, encrypt: Bool) -> Data? {
        var input = data
        if input.count % 16 != 0 { input.append(Data(count: 16 - input.count % 16)) }
        var out = Data(count: input.count)
        var moved = 0
        let st = out.withUnsafeMutableBytes { o in
            input.withUnsafeBytes { i in
                key.withUnsafeBytes { k in
                    CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            k.baseAddress, key.count, nil, i.baseAddress, input.count, o.baseAddress, input.count, &moved)
                }
            }
        }
        return st == kCCSuccess ? out.prefix(moved) : nil
    }

    /// AES-128-CBC with PKCS#7 padding (audio stream).
    static func aesCBC(_ data: Data, key: Data, iv: Data) -> Data? {
        var out = Data(count: data.count + 16)
        var moved = 0
        let cap = out.count
        let st = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { i in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                k.baseAddress, key.count, v.baseAddress, i.baseAddress, data.count, o.baseAddress, cap, &moved)
                    }
                }
            }
        }
        return st == kCCSuccess ? out.prefix(moved) : nil
    }

    static func sha256(_ parts: Data...) -> Data {
        var h = SHA256()
        for p in parts { h.update(data: p) }
        return Data(h.finalize())
    }

    static func random(_ n: Int) -> Data {
        var d = Data(count: n)
        _ = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
        return d
    }
}

/// AES-128-GCM envelope of the encrypted control stream (V2): nonce = LE32 seq ‖ 00×6 ‖ dir ‖ 'C'.
struct ControlCipher {
    let key: SymmetricKey

    init(rikey: Data) { key = SymmetricKey(data: rikey) }

    private func nonce(seq: UInt32, fromClient: Bool) -> AES.GCM.Nonce {
        var n = [UInt8](repeating: 0, count: 12)
        n[0] = UInt8(seq & 0xff); n[1] = UInt8(seq >> 8 & 0xff); n[2] = UInt8(seq >> 16 & 0xff); n[3] = UInt8(seq >> 24)
        n[10] = fromClient ? UInt8(ascii: "C") : UInt8(ascii: "H")
        n[11] = UInt8(ascii: "C")
        return try! AES.GCM.Nonce(data: n)
    }

    /// Wire: LE16 0x0001 | LE16 len | LE32 seq | tag[16] | ciphertext
    func seal(_ plaintext: Data, seq: UInt32) -> Data? {
        guard let box = try? AES.GCM.seal(plaintext, using: key, nonce: nonce(seq: seq, fromClient: false)) else { return nil }
        var out = Data(capacity: 24 + plaintext.count)
        out.appendLE(UInt16(1))
        out.appendLE(UInt16(4 + 16 + plaintext.count))
        out.appendLE(seq)
        out.append(box.tag)
        out.append(box.ciphertext)
        return out
    }

    func open(_ packet: Data) -> Data? {
        let p = [UInt8](packet)
        guard p.count >= 24, p[0] == 1, p[1] == 0 else { return nil }
        let len = Int(p[2]) | Int(p[3]) << 8
        guard len >= 20, p.count >= len + 4 else { return nil }
        let seq = UInt32(p[4]) | UInt32(p[5]) << 8 | UInt32(p[6]) << 16 | UInt32(p[7]) << 24
        let tag = Data(p[8..<24])
        let ct = Data(p[24..<(len + 4)])
        guard let box = try? AES.GCM.SealedBox(nonce: nonce(seq: seq, fromClient: true), ciphertext: ct, tag: tag) else { return nil }
        return try? AES.GCM.open(box, using: key)
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ v: T) { var x = v.littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
    mutating func appendBE<T: FixedWidthInteger>(_ v: T) { var x = v.bigEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }

    func le<T: FixedWidthInteger>(_ offset: Int, _: T.Type = T.self) -> T {
        var v: T = 0
        for i in 0..<MemoryLayout<T>.size { v |= T(self[startIndex + offset + i]) << (8 * i) }
        return v
    }

    func be<T: FixedWidthInteger>(_ offset: Int, _: T.Type = T.self) -> T {
        var v: T = 0
        let n = MemoryLayout<T>.size
        for i in 0..<n { v |= T(self[startIndex + offset + i]) << (8 * (n - 1 - i)) }
        return v
    }

    func leFloat(_ offset: Int) -> Float { Float(bitPattern: le(offset, UInt32.self)) }
}
