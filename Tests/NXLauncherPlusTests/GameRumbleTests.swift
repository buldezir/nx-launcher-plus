import Foundation
import Testing
@testable import NXLauncherPlus

/// `nxr_rumble` as NXRemote sends it: the header and two floats, native byte order.
private func packet(player: UInt8, strong: Float, weak: Float, type: UInt8 = 6) -> [UInt8] {
    var b = [UInt8]()
    withUnsafeBytes(of: UInt32(0x3152_584E).littleEndian) { b += $0 }
    b += [type, player, 0, 0]
    withUnsafeBytes(of: strong.bitPattern.littleEndian) { b += $0 }
    withUnsafeBytes(of: weak.bitPattern.littleEndian) { b += $0 }
    return b
}

@Test func rumblePacketsDecode() {
    let r = GameRumbleReceiver.decode(packet(player: 1, strong: 0.455, weak: 0.68))
    #expect(r?.player == 1 && r?.strong == 0.455 && r?.weak == 0.68)
    #expect(GameRumbleReceiver.decode(packet(player: 0, strong: 2, weak: -1))!.strong == 1)            // kept to 0...1
    #expect(GameRumbleReceiver.decode(packet(player: 0, strong: 2, weak: -1))!.weak == 0)
    #expect(GameRumbleReceiver.decode(packet(player: 0, strong: .nan, weak: 0)) == nil)
    #expect(GameRumbleReceiver.decode(packet(player: 8, strong: 1, weak: 1)) == nil)                   // players 1-8
    #expect(GameRumbleReceiver.decode(packet(player: 0, strong: 1, weak: 1, type: 1)) == nil)          // a pad, not rumble
    #expect(GameRumbleReceiver.decode(Array(packet(player: 0, strong: 1, weak: 1).prefix(12))) == nil)
}

@Test func rumbleArrivesOnItsSocket() async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("nxl-r-\(UUID().uuidString.prefix(8)).sock").path
    let got = Got()
    let receiver = try #require(GameRumbleReceiver(path: path) { player, strong, weak in got.add((player, strong, weak)) })
    defer { receiver.stop() }
    let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
    defer { close(fd) }
    var a = sockaddr_un()
    a.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
    let bytes = packet(player: 0, strong: 0.5, weak: 0.25)
    let sent = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    #expect(sent == bytes.count)
    for _ in 0..<50 where got.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(got.all.count == 1 && got.all.first?.0 == 0 && got.all.first?.1 == 0.5 && got.all.first?.2 == 0.25)
}

private final class Got: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(Int, Float, Float)] = []
    func add(_ i: (Int, Float, Float)) { lock.withLock { items.append(i) } }
    var all: [(Int, Float, Float)] { lock.withLock { items } }
}
