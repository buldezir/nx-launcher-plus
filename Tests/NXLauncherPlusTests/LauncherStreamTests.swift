import Foundation
import Testing
@testable import NXLauncherPlus

private final class Recorder: @unchecked Sendable {
    let lock = NSLock()
    var events: [(GamepadNavigator.Action, Bool)] = []
    func add(_ a: GamepadNavigator.Action, _ p: Bool) { lock.withLock { events.append((a, p)) } }
    var list: [String] { lock.withLock { events.map { "\($0.0)\($0.1 ? "+" : "-")" } } }
}

private func pad(_ buttons: UInt32 = 0, lx: Int16 = 0, ly: Int16 = 0) -> RemoteInput {
    .gamepad(GamepadState(index: 0, activeMask: 1, buttons: buttons, leftTrigger: 0, rightTrigger: 0, lx: lx, ly: ly, rx: 0, ry: 0))
}

@Test func launcherSinkTurnsPadsIntoMenuActions() {
    let r = Recorder()
    let sink = LauncherInputSink { r.add($0, $1) }
    sink.handle(pad(MLButton.a))
    sink.handle(pad(MLButton.a))                 // held: no second press
    sink.handle(pad())
    sink.handle(pad(MLButton.right))
    sink.handle(pad())
    sink.handle(pad(lx: 30_000))                 // stick right
    sink.handle(pad(lx: 14_000))                 // still past the release threshold
    sink.handle(pad(lx: 2_000))
    sink.handle(pad(ly: 30_000))                 // stick up (XInput: positive is up)
    sink.handle(pad(MLButton.b))                 // stick back to center, B pressed
    #expect(r.list == ["confirm+", "confirm-", "right+", "right-", "right+", "right-", "up+", "up-", "back+"])
}

@Test func launcherSinkIgnoresClientKeyRepeat() {
    let r = Recorder()
    let sink = LauncherInputSink { r.add($0, $1) }
    sink.handle(.key(vk: 0x28, down: true, modifiers: 0))
    sink.handle(.key(vk: 0x28, down: true, modifiers: 0))
    sink.handle(.key(vk: 0x28, down: false, modifiers: 0))
    sink.handle(.key(vk: 0x0D, down: true, modifiers: 0))
    sink.handle(.key(vk: 0x41, down: true, modifiers: 0))   // A key: nothing
    sink.handle(.key(vk: 0x25, down: true, modifiers: 0))
    sink.reset()                                             // releases the held left arrow
    #expect(r.list == ["down+", "down-", "confirm+", "left+", "left-"])
}

private final class Capture: InputSink, @unchecked Sendable {
    let lock = NSLock()
    var inputs: [RemoteInput] = []
    var resets = 0
    func handle(_ input: RemoteInput) { lock.withLock { inputs.append(input) } }
    func reset() { lock.withLock { resets += 1 } }
}

@Test func homeButtonLeavesTheGame() {
    let inner = Capture()
    let homes = Recorder()
    let sink = LauncherGameSink(inner: inner) { homes.add(.menu, true) }
    sink.handle(pad(MLButton.a))
    sink.handle(pad(MLButton.special))                      // Guide: back to the launcher, not sent to the game
    sink.handle(pad(MLButton.special))                      // still held: once
    sink.handle(pad())
    sink.handle(pad(MLButton.back | MLButton.play))         // Back+Start works too
    sink.handle(pad(MLButton.back))                         // Back alone reaches the game
    #expect(homes.list.count == 2)
    #expect(inner.resets == 2)
    let sent = inner.inputs.compactMap { if case .gamepad(let s) = $0 { return s.buttons }; return nil }
    #expect(sent == [MLButton.a, 0, 0, MLButton.back])   // a held Guide sends the game a neutral pad
}

@MainActor
@Test func bigSettingsStepThroughValues() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("nxl-big-\(UUID().uuidString)")
    let app = root.appendingPathComponent("0100000000000009.app")
    try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Resources/dm"), withIntermediateDirectories: true)
    let bundleID = "test.nxlauncherplus.big\(UUID().uuidString.lowercased())"
    try PropertyListSerialization.data(fromPropertyList: ["DMTitleID": "0100000000000009", "CFBundleIdentifier": bundleID], format: .xml, options: 0)
        .write(to: app.appendingPathComponent("Contents/Info.plist"))
    let exe = app.appendingPathComponent("Contents/MacOS/nxnative")
    try Data("#!/bin/sh\n".utf8).write(to: exe)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
    let settings: [[String: Any]] = [
        ["env": "DM_FULLSCREEN", "kind": "choice", "default": "0", "level": "basic", "options": [["0", "Window"], ["1", "Fullscreen"]]],
        ["env": "DM_RUMBLE_GAIN", "kind": "range", "default": "1.0", "level": "basic", "min": 0.0, "max": 1.2, "step": 0.1],
        ["env": "DM_METAL_HUD", "kind": "toggle", "default": "0", "on": "1", "off": "0"],
    ]
    try JSONSerialization.data(withJSONObject: ["schema": 1, "settings": settings])
        .write(to: app.appendingPathComponent("Contents/Resources/dm/launcher.json"))
    let game = try #require(Game(bundleURL: app))
    defer { UserDefaults.standard.removePersistentDomain(forName: bundleID) }

    let defaults = GameDefaults()
    let m = BigSettingsModel(game: game, defaults: defaults)
    #expect(m.rows.map(\.id) == ["cloud", "DM_FULLSCREEN", "DM_RUMBLE_GAIN", "advanced"])
    m.handle(.down)                     // Display mode
    m.handle(.right)
    #expect(m.valueText(m.rows[1]) == "Fullscreen")
    m.handle(.right)                    // already last: stays
    #expect(m.current(try #require(GameSetting(json: settings[0]))) == "1")
    m.handle(.down)                     // rumble gain 1.0 → 1.1 → 1.2 (max)
    m.handle(.right); m.handle(.right); m.handle(.right)
    #expect(m.valueText(m.rows[2]) == "1.2")
    #expect(m.rows.last?.id == "useDefaults")
    m.handle(.tertiary)                 // Y: this row back to its default
    #expect(m.valueText(m.rows[2]) == "1.0")
    m.handle(.down); m.handle(.confirm) // show advanced: the HUD row appears, focus stays on "Advanced settings"
    #expect(m.rows.map(\.id).contains("DM_METAL_HUD"))
    #expect(m.focusedRow?.id == "advanced")
    m.focus = m.rows.count - 1          // "Use defaults for every setting"
    m.handle(.confirm)
    #expect(UserDefaults(suiteName: bundleID)?.object(forKey: "launcher.DM_FULLSCREEN") == nil)
}
