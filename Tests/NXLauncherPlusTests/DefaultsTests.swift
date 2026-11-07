import Foundation
import Testing
@testable import NXLauncherPlus

/// A throwaway `<TitleID>.app` with an Info.plist, an executable nxnative and a launcher.json.
private func makeGame(id: String, settings: [[String: Any]]) throws -> Game {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("nxl-tests-\(UUID().uuidString)")
    let app = root.appendingPathComponent("\(id).app")
    let fm = FileManager.default
    try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    try fm.createDirectory(at: app.appendingPathComponent("Contents/Resources/dm"), withIntermediateDirectories: true)
    let plist: [String: Any] = ["DMTitleID": id, "CFBundleIdentifier": "test.nxlauncherplus.\(UUID().uuidString.lowercased())",
                                "CFBundleName": "Test \(id)"]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: app.appendingPathComponent("Contents/Info.plist"))
    let exe = app.appendingPathComponent("Contents/MacOS/nxnative")
    try Data("#!/bin/sh\n".utf8).write(to: exe)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
    try JSONSerialization.data(withJSONObject: ["schema": 1, "settings": settings])
        .write(to: app.appendingPathComponent("Contents/Resources/dm/launcher.json"))
    return try #require(Game(bundleURL: app))
}

private let fullscreen: [String: Any] = ["env": "DM_FULLSCREEN", "kind": "choice", "default": "0", "level": "basic",
                                         "options": [["0", "Window"], ["1", "Fullscreen"]]]
private let hud: [String: Any] = ["env": "DM_METAL_HUD", "kind": "toggle", "default": "0", "on": "1", "off": "0"]
private let gain: [String: Any] = ["env": "DM_RUMBLE_GAIN", "kind": "range", "default": "1.0", "level": "basic",
                                   "min": 0.0, "max": 3.0, "step": 0.1]

@Test func settingAcceptsOnlyWhatTheGameOffers() throws {
    let f = try #require(GameSetting(json: fullscreen)), g = try #require(GameSetting(json: gain))
    #expect(f.accepts("1") && !f.accepts("2"))
    #expect(g.accepts("2.5") && !g.accepts("3.5") && !g.accepts("x"))
    #expect(g.same("1", "1.0") && !f.same("1", "1.0"))
}

@MainActor
@Test func catalogMergesChoiceOptions() throws {
    var lang: [String: Any] = ["env": "DM_LANG", "kind": "choice", "default": "en-US", "level": "basic",
                               "options": [["en-US", "English"]]]
    let a = try makeGame(id: "0100000000000001", settings: [lang, hud])
    lang["options"] = [["en-US", "English"], ["ja", "Japanese"]]
    let b = try makeGame(id: "0100000000000002", settings: [lang])
    let catalog = GameDefaults.catalog([a, b])
    #expect(catalog.map(\.env) == ["DM_LANG"])          // advanced options are not shared
    guard case .choice(let options) = catalog[0].kind else { Issue.record("not a choice"); return }
    #expect(options.map(\.value) == ["en-US", "ja"])
}

@MainActor
@Test func sharedDefaultsYieldToTheGamesOwnChoice() throws {
    let game = try makeGame(id: "0100000000000003", settings: [fullscreen, hud, gain])
    let defaults = GameDefaults()
    defaults.resetLaunchOptions()
    defer { defaults.resetLaunchOptions(); UserDefaults.standard.removePersistentDomain(forName: game.bundleID) }
    defaults.set("1", for: "DM_FULLSCREEN")
    defaults.set("1", for: "DM_METAL_HUD")            // advanced: tuned per game, never shared
    defaults.set("9", for: "DM_RUMBLE_GAIN")          // out of this game's range: not passed
    #expect(defaults.launchEnvironment(for: game) == ["DM_FULLSCREEN": "1"])
    #expect(defaults.inherited(try #require(GameSetting(json: hud))) == "0")
    defaults.set("2.5", for: "DM_RUMBLE_GAIN")
    #expect(defaults.launchEnvironment(for: game) == ["DM_FULLSCREEN": "1", "DM_RUMBLE_GAIN": "2.5"])

    // the game's own choice equal to its tested default still wins over the shared value
    let store = GameSettingsStore(game: game)
    let f = try #require(GameSetting(json: fullscreen))
    store.set("0", for: f, inherited: defaults.inherited(f))
    #expect(store.savedValue(for: "DM_FULLSCREEN") == "0")
    #expect(defaults.launchEnvironment(for: game) == ["DM_RUMBLE_GAIN": "2.5"])
    // choosing the inherited value again goes back to following the defaults
    store.set("1", for: f, inherited: defaults.inherited(f))
    #expect(store.savedValue(for: "DM_FULLSCREEN") == nil)
}

@MainActor
@Test func cloudSavesWriteTheGamesPreference() throws {
    let game = try makeGame(id: "0100000000000004", settings: [])
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nxl-cloud-\(UUID().uuidString)").path
    let defaults = GameDefaults(games: { [game] })
    let saved = (defaults.cloudEnabled, defaults.cloudFolder)
    defer {
        defaults.setCloudChoice(.shared, for: game)
        defaults.cloudEnabled = saved.0; defaults.cloudFolder = saved.1
        UserDefaults.standard.removePersistentDomain(forName: game.bundleID)
    }
    defaults.cloudEnabled = false
    defaults.cloudFolder = folder
    #expect(defaults.cloudEnvironment(for: game).isEmpty && GameDefaults.gameCloudFolder(game) == nil)

    defaults.cloudEnabled = true
    #expect(GameDefaults.gameCloudFolder(game) == folder)
    #expect(defaults.cloudEnvironment(for: game) == ["DM_SAVE_SYNC": folder])

    defaults.setCloudChoice(.off, for: game)
    #expect(GameDefaults.gameCloudFolder(game) == nil && defaults.cloudEnvironment(for: game) == ["DM_SAVE_SYNC": "0"])

    defaults.setCloudChoice(.shared, for: game)
    defaults.cloudEnabled = false
    #expect(GameDefaults.gameCloudFolder(game) == nil)
    #expect(GameDefaults.cloudSaveFile(folder: folder, game: game) == folder + "/0100000000000004/save.dmsync")
}

@Test func downloaderSkipsFilesOutsideICloud() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nxl-dl-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("0100000000000001"), withIntermediateDirectories: true)
    try Data("x".utf8).write(to: folder.appendingPathComponent("0100000000000001/save.dmsync"))
    #expect(CloudSaveDownloader.downloadAll(in: folder.path) == 0)
    #expect(!CloudSaveDownloader.isInCloudOnly(folder.appendingPathComponent("0100000000000001/save.dmsync")))
}

/// Live check against a real iCloud Drive folder: NXL_ICLOUD_TEST_FOLDER=<folder> swift test --filter downloaderFetches
@Test(.enabled(if: ProcessInfo.processInfo.environment["NXL_ICLOUD_TEST_FOLDER"] != nil))
func downloaderFetchesCloudOnlySaves() async throws {
    let folder = try #require(ProcessInfo.processInfo.environment["NXL_ICLOUD_TEST_FOLDER"])
    let requested = CloudSaveDownloader.downloadAll(in: folder)
    print("requested \(requested) download(s)")
    let saves = try FileManager.default.contentsOfDirectory(atPath: folder).map { URL(fileURLWithPath: folder).appendingPathComponent("\($0)/save.dmsync") }
        .filter { FileManager.default.fileExists(atPath: $0.path) }
    for _ in 0..<120 where saves.contains(where: CloudSaveDownloader.isInCloudOnly) { try await Task.sleep(for: .milliseconds(500)) }
    #expect(!saves.contains(where: CloudSaveDownloader.isInCloudOnly))
}

@MainActor
@Test func presentSnapshotsStartOffUnlessTheGameChoosesThem() throws {
    let snapOn: [String: Any] = ["env": "DM_PRESENT_SNAP", "kind": "toggle", "default": "1", "on": "1", "off": "0"]
    let snapOff: [String: Any] = ["env": "DM_PRESENT_SNAP", "kind": "toggle", "default": "0", "on": "1", "off": "0"]
    let on = try makeGame(id: "0100000000000005", settings: [snapOn])
    let off = try makeGame(id: "0100000000000006", settings: [snapOff])
    let defaults = GameDefaults()
    let saved = defaults.snapshotsOff
    defaults.resetLaunchOptions()
    defer {
        defaults.snapshotsOff = saved; defaults.resetLaunchOptions()
        for g in [on, off] { UserDefaults.standard.removePersistentDomain(forName: g.bundleID) }
    }
    defaults.snapshotsOff = true
    defaults.set("1", for: "DM_PRESENT_SNAP")                 // a shared value from before: ignored
    #expect(defaults.launchEnvironment(for: on) == ["DM_PRESENT_SNAP": "0"])
    #expect(defaults.launchEnvironment(for: off).isEmpty)     // already off: nothing to pass
    let s = try #require(GameSetting(json: snapOn))
    #expect(defaults.inherited(s) == "0")

    // the game's own choice wins
    let store = GameSettingsStore(game: on)
    store.set("1", for: s, inherited: defaults.inherited(s))
    #expect(defaults.launchEnvironment(for: on).isEmpty)
    store.clear(s)

    defaults.snapshotsOff = false
    #expect(defaults.launchEnvironment(for: on).isEmpty)
    #expect(defaults.inherited(s) == "1")
}
