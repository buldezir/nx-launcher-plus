import Foundation

/// An nxnative game's rumble, back from NXRemote inside it (`NXL_RUMBLE_SOCK`, nxremote.h `nxr_rumble`): for each player
/// the launcher's pads drive, two motors, 0...1, with the game's Rumble strength and cutoff applied. NXRemote says a held
/// rumble again every 200 ms, and silence when the game loses focus.
final class GameRumbleReceiver: @unchecked Sendable {
    let path: String
    private let fd: Int32
    private let source: DispatchSourceRead

    /// Listens on `path`; `handler` gets player, strong, weak on a queue of its own.
    init?(path: String, handler: @escaping @Sendable (Int, Float, Float) -> Void) {
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: a.sun_path) else { close(fd); return nil }
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: bytes + [0]) }
        unlink(path)
        let bound = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard bound == 0 else { close(fd); return nil }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        self.fd = fd
        self.path = path
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "rumble", qos: .userInteractive))
        source.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 64)
            while true {
                let n = recv(fd, &buf, buf.count, 0)
                guard n > 0 else { return }
                if let r = Self.decode(Array(buf.prefix(n))) { handler(r.player, r.strong, r.weak) }
            }
        }
        source.setCancelHandler { close(fd); unlink(path) }
        source.resume()
    }

    func stop() { source.cancel() }

    /// `nxr_rumble`: the header (magic "NXR1", type 6, player, count) and two floats, native byte order.
    static func decode(_ b: [UInt8]) -> (player: Int, strong: Float, weak: Float)? {
        guard b.count >= 16 else { return nil }
        func u32(_ i: Int) -> UInt32 { UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24 }
        guard u32(0) == 0x3152_584E, b[4] == 6, b[5] < 8 else { return nil }
        let strong = Float(bitPattern: u32(8)), weak = Float(bitPattern: u32(12))
        guard strong.isFinite, weak.isFinite else { return nil }
        return (Int(b[5]), min(1, max(0, strong)), min(1, max(0, weak)))
    }
}
