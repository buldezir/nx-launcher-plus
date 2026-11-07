import Foundation
import Testing
@testable import NXLauncherPlus

/// Input packet as moonlight-common-c sends it: BE32 size, LE32 magic, body.
private func packet(magic: UInt32, _ body: Data) -> Data {
    var d = Data(); d.appendBE(UInt32(4 + body.count)); d.appendLE(magic); d.append(body); return d
}

private func arrival(index: UInt8, type: UInt8, caps: UInt16, buttons: UInt32) -> Data {
    var b = Data([index, type]); b.appendLE(caps); b.appendLE(buttons)
    return packet(magic: 0x5500_0004, b)
}

private func pad(index: Int16, mask: UInt16, buttons: UInt32) -> Data {
    var b = Data()
    b.appendLE(UInt16(0x1A)); b.appendLE(index); b.appendLE(mask); b.appendLE(UInt16(0x14))
    b.appendLE(UInt16(buttons & 0xFFFF)); b.append(contentsOf: [0, 0])
    for _ in 0..<4 { b.appendLE(Int16(0)) }
    b.appendLE(UInt16(0x9C)); b.appendLE(UInt16(buttons >> 16)); b.appendLE(UInt16(0x55))
    return packet(magic: 0x0C, b)
}

@Test func parsesControllerArrival() throws {
    let caps: UInt16 = 0x01 | 0x02 | 0x08 | 0x10 | 0x20
    guard case .gamepadArrival(let info)? = InputParser.parse(arrival(index: 1, type: 2, caps: caps, buttons: 0x10_FFFF)) else {
        Issue.record("not an arrival"); return
    }
    #expect(info.index == 1)
    #expect(info.kind == .playStation)
    #expect(info.capabilities.contains(.gyro) && info.capabilities.contains(.touchpad))
    #expect(info.supportedButtons == 0x10_FFFF)
    #expect(info.featureSummary == "gyro, touchpad, rumble")
}

/// A stand-in for NXRemote in the game: receives what the sink sends.
private final class Bridge {
    let path = NSTemporaryDirectory() + "nxl-test-\(UUID().uuidString.prefix(8)).sock"
    let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
    init() {
        var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &a.sun_path) { $0.copyBytes(from: Array(path.utf8) + [0]) }
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        var tv = timeval(tv_sec: 1, tv_usec: 0); setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }
    deinit { close(fd); unlink(path) }
    /// The next motion message for `player`: acceleration and rotation.
    func nextMotion(player: UInt8) -> (acc: [Float], rot: [Float])? {
        var buf = [UInt8](repeating: 0, count: 256)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            guard n > 0 else { return nil }
            guard n == 32, buf[4] == 5, buf[5] == player else { continue }
            return buf.withUnsafeBytes { p in
                ((0..<3).map { p.load(fromByteOffset: 8 + $0 * 4, as: Float.self) },
                 (0..<3).map { p.load(fromByteOffset: 20 + $0 * 4, as: Float.self) })
            }
        }
    }
    /// Buttons of the next pad message for `player`.
    func nextButtons(player: UInt8) -> UInt64? {
        var buf = [UInt8](repeating: 0, count: 256)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            guard n > 0 else { return nil }
            guard n == 40, buf[4] == 1, buf[5] == player else { continue }
            return buf.withUnsafeBytes { $0.load(fromByteOffset: 16, as: UInt64.self) }
        }
    }
}

private func mapped(kind: UInt8?, layout: FaceButtonLayout, press: UInt32) -> UInt64? {
    let bridge = Bridge()
    let sink = GameInputSink(socketPath: bridge.path, faceButtons: layout)
    if let kind, let a = InputParser.parse(arrival(index: 0, type: kind, caps: 0, buttons: 0xFFFF)) { sink.handle(a) }
    sink.handle(InputParser.parse(pad(index: 0, mask: 1, buttons: press))!)
    return bridge.nextButtons(player: 0)
}

@Test func faceButtonsFollowLayoutAndControllerType() {
    let south = MLButton.a, west = MLButton.x
    // by position: south → Switch B whatever the pad
    #expect(mapped(kind: 1, layout: .position, press: south) == NpadButton.b)
    // by label: Xbox A → Switch A, Xbox X → Switch X
    #expect(mapped(kind: 1, layout: .label, press: south) == NpadButton.a)
    #expect(mapped(kind: 2, layout: .label, press: west) == NpadButton.x)
    // Nintendo pads stay positional (their south button is labelled B) even with the label layout
    #expect(mapped(kind: 3, layout: .label, press: south) == NpadButton.b)
    #expect(mapped(kind: 3, layout: .label, press: west) == NpadButton.y)
    // a pad the client never announced follows the setting
    #expect(mapped(kind: nil, layout: .label, press: south) == NpadButton.a)
}

private func motionPacket(index: UInt8, sensor: UInt8, _ x: Float, _ y: Float, _ z: Float) -> Data {
    var b = Data([index, sensor, 0, 0])
    for v in [x, y, z] { b.appendLE(v.bitPattern) }
    return packet(magic: 0x5500_0006, b)
}

private func near(_ a: [Float], _ b: [Float]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) < 1e-4 } }

@Test func controllerMotionReachesTheGameInApplesFrame() throws {
    guard case .motion(let i, let sensor, let x, let y, let z)? = InputParser.parse(motionPacket(index: 1, sensor: 2, 1, 2, 3)) else {
        Issue.record("not a motion packet"); return
    }
    #expect(i == 1 && sensor == .gyro && x == 1 && y == 2 && z == 3)

    let bridge = Bridge()
    let sink = GameInputSink(socketPath: bridge.path)
    // lying flat, face up: SDL reads +1 G along y (out of the face); Apple's gravity points along -z
    sink.handle(InputParser.parse(motionPacket(index: 1, sensor: 1, 0, 9.80665, 0))!)
    let flat = try #require(bridge.nextMotion(player: 1))
    #expect(near(flat.acc, [0, 0, -1]) && near(flat.rot, [0, 0, 0]))
    // turning left (counterclockwise seen from above) at 90°/s: SDL's +y, Apple's +z, in rad/s; the last
    // acceleration stays
    sink.handle(InputParser.parse(motionPacket(index: 1, sensor: 2, 0, 90, 0))!)
    let yaw = try #require(bridge.nextMotion(player: 1))
    #expect(near(yaw.acc, [0, 0, -1]) && near(yaw.rot, [0, 0, .pi / 2]))
    // tipping the top away from the player (pitch about x) keeps its sign; rolling about SDL's z (toward the player)
    // is about Apple's -y
    sink.handle(InputParser.parse(motionPacket(index: 1, sensor: 2, 180, 0, 90))!)
    let tilt = try #require(bridge.nextMotion(player: 1))
    #expect(near(tilt.rot, [.pi, -.pi / 2, 0]))
}
