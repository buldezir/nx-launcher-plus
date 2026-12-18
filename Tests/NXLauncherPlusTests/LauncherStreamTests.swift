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

@Test func streamedGameHomeAndMenuTrigger() async throws {
    // a launcher stream: Home and the trigger both bring the launcher back; neither quits
    let inner = Capture()
    let homes = Recorder(), exits = Recorder()
    let sink = GameStreamSink(inner: inner, exit: ExitComboSnapshot(trigger: .backStart, keyboard: .optionEscape),
                              onExit: { exits.add(.back, true) }, onHome: { homes.add(.menu, true) })
    sink.handle(pad(MLButton.a))
    sink.handle(pad(MLButton.special))                      // Home: back to the launcher, not sent to the game
    sink.handle(pad(MLButton.special))                      // still held: once
    sink.handle(pad())
    #expect(homes.list.count == 1)
    sink.handle(pad(MLButton.back | MLButton.play))         // the trigger, let go too early
    try await Task.sleep(for: .milliseconds(200))
    sink.handle(pad())
    try await Task.sleep(for: .milliseconds(500))
    #expect(homes.list.count == 1)
    sink.handle(pad(MLButton.back | MLButton.play))         // held: the launcher (the client cannot see the menu)
    try await Task.sleep(for: .milliseconds(800))
    #expect(homes.list.count == 2 && exits.list.isEmpty)
    let sent = inner.inputs.compactMap { if case .gamepad(let s) = $0 { return s.buttons }; return nil }
    #expect(sent.first == MLButton.a && !sent.contains { $0 & MLButton.special != 0 })

    // a game streamed by itself: the held trigger quits it
    let solo = Capture(), soloExits = Recorder()
    let game = GameStreamSink(inner: solo, exit: ExitComboSnapshot(trigger: .backStart, keyboard: .off), onExit: { soloExits.add(.back, true) })
    game.handle(pad(MLButton.back | MLButton.play))
    try await Task.sleep(for: .milliseconds(800))
    #expect(soloExits.list.count == 1)

    // a tap of Guide as the trigger: at once, and the press does not reach the game
    let tapInner = Capture(), tapHomes = Recorder()
    let tap = GameStreamSink(inner: tapInner, exit: ExitComboSnapshot(trigger: .tapGuide, keyboard: .off),
                             onExit: {}, onHome: { tapHomes.add(.menu, true) })
    tap.handle(pad(MLButton.special))
    #expect(tapHomes.list.count == 1)
    #expect(tapInner.inputs.isEmpty)

    // keyboard: plain Escape reaches the game, Option-Escape quits it
    let kInner = Capture(), kExits = Recorder()
    let keys = GameStreamSink(inner: kInner, exit: ExitComboSnapshot(trigger: .off, keyboard: .optionEscape),
                              onExit: { kExits.add(.back, true) })
    keys.handle(.key(vk: 0x1B, down: true, modifiers: 0))
    keys.handle(.key(vk: 0x1B, down: true, modifiers: 0x04))
    #expect(kInner.inputs.count == 1 && kExits.list.count == 1)
}

@Test func exitComboBecomesTheMenuTrigger() {
    #expect(OverlayTrigger.migrating(exitCombo: "backStart") == .backStart)
    #expect(OverlayTrigger.migrating(exitCombo: "home") == .tapGuide)
    #expect(OverlayTrigger.migrating(exitCombo: "off") == .off)
    #expect(OverlayTrigger.migrating(exitCombo: nil) == nil)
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
    let m = BigSettingsModel(page: GameSettingsPage(game: game, defaults: defaults))
    func value(_ id: String) -> String? { m.rows.first { $0.id == id }?.value }
    #expect(m.rows.map(\.id) == ["cloud", "saves", "DM_FULLSCREEN", "DM_RUMBLE_GAIN", "advanced"])
    m.handle(.down); m.handle(.down)    // past Saves to Display mode
    m.handle(.right)
    #expect(value("DM_FULLSCREEN") == "Fullscreen")
    m.handle(.right)                    // already last: stays
    #expect(value("DM_FULLSCREEN") == "Fullscreen")
    m.handle(.down)                     // rumble gain 1.0 → 1.1 → 1.2 (max)
    m.handle(.right); m.handle(.right); m.handle(.right)
    #expect(value("DM_RUMBLE_GAIN") == "1.2")
    #expect(m.rows.last?.id == "useDefaults")
    m.handle(.tertiary)                 // Y: this row back to its default
    #expect(value("DM_RUMBLE_GAIN") == "1.0")
    m.handle(.down); m.handle(.confirm) // show advanced: the HUD row appears, focus stays on "Advanced settings"
    #expect(m.rows.map(\.id).contains("DM_METAL_HUD"))
    #expect(m.focusedRow?.id == "advanced")
    m.focusID = "useDefaults"           // "Use defaults for every setting"
    m.handle(.confirm)
    #expect(UserDefaults(suiteName: bundleID)?.object(forKey: "launcher.DM_FULLSCREEN") == nil)
    #expect(!m.rows.contains { $0.id == "useDefaults" })
}

@MainActor
@Test func sharedDefaultRowsStartAtGameDefault() throws {
    let s = try #require(GameSetting(json: ["env": "DM_FULLSCREEN", "kind": "choice", "default": "0",
                                            "options": [["0", "Window"], ["1", "Fullscreen"]]]))
    var got: [String?] = []
    let row = SettingRows.row(s, id: "x", section: "", value: nil, allowGameDefault: true) { got.append($0) }
    #expect(row.value == "Game default")
    row.step?(1, false)
    row.step?(-1, false)                // already first: nothing
    #expect(got == ["0"])
    let r = try #require(GameSetting(json: ["env": "DM_RUMBLE_GAIN", "kind": "range", "default": "1.0", "min": 0.0, "max": 3.0, "step": 0.5]))
    var gain: [String?] = []
    SettingRows.row(r, id: "y", section: "", value: nil, allowGameDefault: true) { gain.append($0) }.step?(1, false)
    SettingRows.row(r, id: "y", section: "", value: "0.0", allowGameDefault: true) { gain.append($0) }.step?(-1, false)
    #expect(gain == ["1.0", nil])       // from "Game default" to the game's default; below the minimum back to "Game default"
}

@Test func onlyTheDesktopStreamShowsThePointer() {
    #expect(CaptureSource.showsCursor(.display(1)))
    #expect(!CaptureSource.showsCursor(.window(pid: 1)))
    #expect(!CaptureSource.showsCursor(.windowID(1)))
}
