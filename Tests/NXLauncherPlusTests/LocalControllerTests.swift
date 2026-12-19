import Foundation
import Testing
@testable import NXLauncherPlus

/// A Vader 5 Pro input report as captured (FLYDIGI_VENDOR_HID.md §7): lying flat, nothing pressed.
private let restingReport: [UInt8] = [
    0x5A, 0xA5, 0xEF, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x03, 0, 0xEE, 0xFF, 0, 0, 0xFF, 0x0F, 0x70, 0, 0,
]

@Test func flydigiRestingReport() throws {
    let d = try #require(Flydigi.packet(restingReport))
    let input = try #require(Flydigi.input(d))
    #expect(input.state == LocalPadState())
    // lying face up: gravity along SDL's y (out of the face), as Moonlight sends it
    #expect(abs(input.accel.y - 9.8) < 0.05)
    #expect(abs(input.accel.x) < 0.1 && abs(input.accel.z) < 0.01)
    #expect(abs(input.gyro.y - 3 * 2000 / 32767) < 0.001)
}

@Test func flydigiButtonsAndSticks() throws {
    var r = restingReport
    r[11] = 0x10 | 0x01 | 0x40          // A, D-pad up, Back
    r[12] = 0x02 | 0x04                 // Start, LB
    r[13] = 0x04 | 0x20                 // M1, M4
    r[14] = 0x08                        // Guide
    r[3] = 0xFF; r[4] = 0x7F            // left stick full right
    r[5] = 0x00; r[6] = 0x80            // left stick full down (−32768, clamped)
    r[15] = 200
    let d = try #require(Flydigi.packet(r))
    let input = try #require(Flydigi.input(d))
    let s = input.state
    #expect(s.buttons == MLButton.a | MLButton.up | MLButton.back | MLButton.play | MLButton.lb
        | MLButton.paddle1 | MLButton.paddle4 | MLButton.special)
    #expect(s.lx == 32767 && s.ly == -32767)
    #expect(s.leftTrigger == 200 && s.rightTrigger == 0)
}

@Test func flydigiPacketStripsReportID() throws {
    let d = try #require(Flydigi.packet([0x00] + restingReport))
    #expect(d.count == 32 && d[2] == 0xEF)
    #expect(Flydigi.packet([0x12, 0x34] + restingReport) == nil)
}

/// Records what a sink is given.
private final class Recorder: InputSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _inputs: [RemoteInput] = []
    private(set) var resets = 0
    var inputs: [RemoteInput] { lock.withLock { _inputs } }
    var pads: [GamepadState] { inputs.compactMap { if case .gamepad(let s) = $0 { s } else { nil } } }
    func handle(_ input: RemoteInput) { lock.withLock { _inputs.append(input) } }
    func reset() { lock.withLock { resets += 1 } }
}

@Test func hubGivesGamesOnlyPadsMacOSDoesNotRead() {
    let hub = LocalControllerHub()
    let launcher = Recorder(), game = Recorder()
    hub.setLauncher(launcher)
    hub.setGame(game, key: "g")
    hub.connect(LocalPad(id: 1, name: "DualSense", kind: .playStation, motion: false, systemVisible: true))
    hub.connect(LocalPad(id: 2, name: "Flydigi Vader 5 Pro", kind: .xbox, motion: true))
    hub.state(1, LocalPadState(buttons: MLButton.a))
    hub.state(2, LocalPadState(buttons: MLButton.b))
    hub.state(2, LocalPadState(buttons: MLButton.b))   // unchanged: not sent again
    hub.motion(2, accel: SIMD3(0, 9.8, 0), gyro: .zero)
    hub.motion(1, accel: SIMD3(0, 9.8, 0), gyro: .zero)

    // the launcher has both, in connection order
    #expect(launcher.pads.map(\.index) == [0, 1])
    #expect(launcher.pads.last?.activeMask == 0b11)
    // the game has only the Flydigi, as player 1, with its motion
    #expect(game.pads.map(\.index) == [0])
    #expect(game.pads.first?.buttons == MLButton.b)
    #expect(game.pads.first?.activeMask == 0b1)
    let motion = game.inputs.filter { if case .motion = $0 { true } else { false } }
    #expect(motion.count == 2)
    #expect(game.inputs.contains { if case .gamepadArrival(let i) = $0 { i.index == 0 && i.kind == .xbox && i.capabilities.contains(.gyro) } else { false } })
}

@Test func hubReplaysToANewGameAndLetsGoOnDisconnect() {
    let hub = LocalControllerHub()
    hub.connect(LocalPad(id: 7, name: "Pad", kind: .nintendo, motion: false))
    hub.state(7, LocalPadState(buttons: MLButton.x, lx: 1000))
    let first = Recorder()
    hub.setGame(first, key: "a")
    // a game coming to the front gets the pad's kind and what it holds at once
    #expect(first.inputs.count == 2)
    #expect(first.pads.first?.buttons == MLButton.x)
    hub.setGame(Recorder(), key: "a")   // same game: kept
    #expect(first.resets == 0)
    let second = Recorder()
    hub.setGame(second, key: "b")
    #expect(first.resets == 1)
    hub.disconnect(7)
    #expect(second.pads.last == LocalPadState().gamepad(index: 0, activeMask: 0))
    #expect(hub.currentPads.isEmpty)
}

@Test func hubFreesSlotsForTheNextPad() {
    let hub = LocalControllerHub()
    let game = Recorder()
    hub.setGame(game, key: "g")
    hub.connect(LocalPad(id: 1, name: "A", kind: .xbox, motion: false))
    hub.connect(LocalPad(id: 2, name: "B", kind: .xbox, motion: false))
    hub.disconnect(1)
    hub.connect(LocalPad(id: 3, name: "C", kind: .xbox, motion: false))
    hub.state(3, LocalPadState(buttons: MLButton.a))
    #expect(game.pads.last?.index == 0)
    #expect(game.pads.last?.activeMask == 0b11)
}

/// A game player is held only while the pad gives input: a Flydigi that went quiet (its dongle reconnects when the
/// controller wakes, as a new device) does not keep player 1 from the one that took its place, and a pad coming back
/// takes the lowest free player.
@Test func hubPlayersAreForPadsThatGiveInput() {
    let hub = LocalControllerHub()
    let game = Recorder()
    hub.setGame(game, key: "g")
    var old = LocalPad(id: 1, name: "Flydigi Vader 5 Pro", kind: .xbox, motion: true)
    hub.connect(old)
    #expect(hub.pad(forGamePlayer: 0) == 1)
    old.problem = "No input: is the controller on?"
    hub.connect(old)                                                      // went quiet: player 1 is free
    #expect(hub.pad(forGamePlayer: 0) == nil)
    #expect(game.pads.last?.index == 0 && game.pads.last?.buttons == 0)   // nothing stays pressed
    hub.connect(LocalPad(id: 2, name: "Flydigi Vader 5 Pro", kind: .xbox, motion: true))   // the same controller, connected anew
    #expect(hub.pad(forGamePlayer: 0) == 2)
    hub.state(2, LocalPadState(buttons: MLButton.a))
    #expect(game.pads.last?.index == 0)
    old.problem = nil
    hub.connect(old)                                                      // the first gives input again: the next free player
    #expect(hub.pad(forGamePlayer: 1) == 1)
    hub.state(1, LocalPadState(buttons: MLButton.b))
    hub.state(1, LocalPadState(buttons: MLButton.b))
    old.problem = "Locked"
    hub.connect(old)
    hub.state(1, LocalPadState())                                         // a quiet pad's state does not reach the game
    #expect(game.pads.last?.index == 1 && game.pads.last?.buttons == 0)
    #expect(hub.pad(forGamePlayer: 1) == nil)
}

@Test func hubMenuTrigger() async throws {
    let hub = LocalControllerHub()
    let fired = Recorder()
    hub.onTrigger = { fired.handle(.text("menu")) }
    hub.setTrigger(.backStart)
    hub.connect(LocalPad(id: 1, name: "Pad", kind: .xbox, motion: false))
    hub.state(1, LocalPadState(buttons: MLButton.back | MLButton.play))
    try await Task.sleep(for: .seconds(OverlayTrigger.backStart.holdSeconds + 0.3))
    #expect(fired.inputs.count == 1)
    // let go early: nothing
    hub.state(1, LocalPadState())
    hub.state(1, LocalPadState(buttons: MLButton.back | MLButton.play))
    hub.state(1, LocalPadState(buttons: MLButton.back))
    try await Task.sleep(for: .seconds(OverlayTrigger.backStart.holdSeconds + 0.3))
    #expect(fired.inputs.count == 1)
    // a tap of Guide: at once, once per press
    hub.setTrigger(.tapGuide)
    hub.state(1, LocalPadState(buttons: MLButton.special))
    hub.state(1, LocalPadState(buttons: MLButton.special, lx: 900))
    #expect(fired.inputs.count == 2)
    hub.state(1, LocalPadState())
    hub.state(1, LocalPadState(buttons: MLButton.special))
    #expect(fired.inputs.count == 3)
}

@Test func hubGuidePressFiresOncePerPress() {
    let hub = LocalControllerHub()
    let guide = Recorder()
    hub.onGuide = { guide.handle(.text("guide")) }
    hub.setTrigger(.off)   // Guide is reported whatever the trigger
    hub.connect(LocalPad(id: 1, name: "A", kind: .xbox, motion: false))
    hub.connect(LocalPad(id: 2, name: "B", kind: .xbox, motion: false))
    hub.state(1, LocalPadState(buttons: MLButton.special))
    hub.state(1, LocalPadState(buttons: MLButton.special | MLButton.a))
    hub.state(2, LocalPadState(buttons: MLButton.special))   // still held on the first: same press
    #expect(guide.inputs.count == 1)
    hub.state(1, LocalPadState()); hub.state(2, LocalPadState())
    hub.state(2, LocalPadState(buttons: MLButton.special))
    #expect(guide.inputs.count == 2)
}

@Test func localDSUServerSendsOnlyWithAPad() throws {
    let server = try DSUServer(alwaysConnected: false)
    let client = socket(AF_INET, SOCK_DGRAM, 0)
    defer { close(client) }
    var tv = timeval(tv_sec: 0, tv_usec: 300_000); setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var to = sockaddr_in(); to.sin_family = sa_family_t(AF_INET); to.sin_port = server.port.bigEndian; to.sin_addr.s_addr = inet_addr("127.0.0.1")
    // a registration for slot 0's pad data
    var reg = [UInt8](repeating: 0, count: 28)
    reg[0] = 0x44; reg[1] = 0x53; reg[2] = 0x55; reg[3] = 0x43
    reg[16] = 0x02; reg[17] = 0x00; reg[18] = 0x10
    func register() { _ = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(client, reg, reg.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
    func receives() -> Bool {
        var buf = [UInt8](repeating: 0, count: 128)
        return recv(client, &buf, buf.count, 0) == 100
    }
    register()
    #expect(!receives())
    server.update(DSUServer.Pad())
    #expect(receives())
    server.clear()
    while receives() {}   // what was already on its way
    #expect(!receives())
}

@Test func flydigiBattery() {
    // the captured info reply: on battery, level 5 → 100%
    #expect(ControllerBattery.flydigi(0x05, model: 130) == ControllerBattery(percent: 100, state: .discharging))
    #expect(ControllerBattery.flydigi(0x13, model: 130) == ControllerBattery(percent: 60, state: .charging))
    #expect(ControllerBattery.flydigi(0x13, model: 150)?.percent == 30)   // Apex 6 counts tenths
    #expect(ControllerBattery.flydigi(0x20, model: 130)?.state == .full)
    #expect(ControllerBattery.flydigi(0x71, model: 130) == nil)
    #expect(ControllerBattery.flydigi(0x01, model: 130)?.isLow == true)
}

@Test func moonlightBatteryEvent() {
    var b = Data(); b.appendBE(UInt32(8)); b.appendLE(UInt32(0x5500_0007)); b.append(contentsOf: [2, 0x03, 45, 0])
    guard case .battery(let index, let battery)? = InputParser.parse(b) else { Issue.record("not a battery event"); return }
    #expect(index == 2)
    #expect(battery == ControllerBattery(percent: 45, state: .charging))
    #expect(battery?.text == "45% · charging")
    #expect(ControllerBattery.moonlight(state: 0x01, percent: 0xFF) == nil)               // no battery
    #expect(ControllerBattery.moonlight(state: 0x02, percent: 0xFF)?.text == "On battery")
    #expect(ControllerBattery.moonlight(state: 0x05, percent: 0xFF)?.percent == 100)
}

@Test func batterySymbolFollowsLevel() {
    #expect(ControllerBattery(percent: 90, state: .discharging).symbol == "battery.100percent")
    #expect(ControllerBattery(percent: 40, state: .discharging).symbol == "battery.50percent")
    #expect(ControllerBattery(percent: 5, state: .discharging).symbol == "battery.0percent")
    #expect(ControllerBattery(percent: 5, state: .charging).symbol == "battery.100percent.bolt")
    #expect(ControllerBattery(percent: 140, state: .discharging).percent == 100)
}
