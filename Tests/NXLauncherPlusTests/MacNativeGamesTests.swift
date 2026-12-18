import CryptoKit
import Foundation
import Testing
@testable import NXLauncherPlus

/// Every test's MacNativeGames data lives here, never in the player's Application Support.
private let testRoot: URL = {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("nxl-mng-root")
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    MacNativeGame.rootOverride = root
    return root
}()

private func temp(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("nxl-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A throwaway MacNativeGames app as NX2Apple builds it: one executable, `Resources/totk`, MNGWorkFolder naming the title.
private func makeMacNativeGame(titleID: String = "0100000000000A01", in library: URL? = nil,
                               file: String = "The Legend of Zelda - Test Game", reads names: [String] = []) throws -> Game {
    _ = testRoot
    let library = try library ?? temp("mng-lib")
    let app = library.appendingPathComponent("\(file).app")
    let exe = "Test\(UUID().uuidString.prefix(8))"
    let fm = FileManager.default
    try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    try fm.createDirectory(at: app.appendingPathComponent("Contents/Resources/totk"), withIntermediateDirectories: true)
    let plist: [String: Any] = ["CFBundleIdentifier": "org.macnativegames.\(exe.lowercased())", "CFBundleExecutable": exe,
                                "CFBundleName": "Test Game", "CFBundleDisplayName": "Test Game",
                                "MNGWorkFolder": library.appendingPathComponent("\(titleID)_build").path]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: app.appendingPathComponent("Contents/Info.plist"))
    let binary = app.appendingPathComponent("Contents/MacOS/\(exe)")
    // the names a real build's executable holds as C strings (MacNativeBuildScan); none: a build that cannot be read
    try Data(("#!/bin/sh\n\0" + names.map { $0 + "\0" }.joined()).utf8).write(to: binary)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    return try #require(Game(bundleURL: app))
}

/// Writes a save.dmsync the way nxnative's ss_pack does, from `files` (path under save/ → contents, mtime).
private func writeDMSync(_ files: [(path: String, data: Data, mtime: Int64)], to url: URL, title: String) throws {
    var body = Data(), sha = SHA256()
    var entries: UInt32 = 0
    func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    var folders = Set<String>()
    for f in files.sorted(by: { $0.path < $1.path }) {
        let parts = f.path.split(separator: "/")
        for i in 1..<parts.count where !folders.contains(parts[..<i].joined(separator: "/")) {
            let dir = "save/" + parts[..<i].joined(separator: "/")
            folders.insert(parts[..<i].joined(separator: "/"))
            var h = Data([1, 0]) + le(UInt16(dir.utf8.count)) + le(UInt16(0)) + le(UInt16(0)) + le(UInt64(0)) + le(Int64(0))
            sha.update(data: h.prefix(16)); sha.update(data: Data(dir.utf8))
            h += Data(dir.utf8); body += h; entries += 1
        }
        let path = "save/" + f.path
        var h = Data([2, 0]) + le(UInt16(path.utf8.count)) + le(UInt16(0)) + le(UInt16(0)) + le(UInt64(f.data.count)) + le(f.mtime)
        sha.update(data: h.prefix(16)); sha.update(data: Data(path.utf8)); sha.update(data: f.data)
        h += Data(path.utf8) + f.data; body += h; entries += 1
    }
    let hash = sha.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    var header = Data("DMSYNC1\n".utf8) + le(UInt32(1)) + le(entries) + Data(hash.utf8)
    header += le(files.map(\.mtime).max() ?? 0)
    header += Data(title.utf8) + Data(count: 24 - title.utf8.count) + Data("Mac16,8".utf8) + Data(count: 64 - 7)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try (header + body + Data("DMSYNCE\n".utf8)).write(to: url)
}

private let oldSave: [(path: String, data: Data, mtime: Int64)] = [
    ("option.sav", Data("options".utf8), 1_795_000_000),
    ("slot_00/progress.sav", Data(repeating: 7, count: 4096), 1_795_147_703),
    ("storage/CacheStorageKey.dat", Data("key".utf8), 1_795_126_590),
]

@Test func macNativeGameIsRecognized() throws {
    let game = try makeMacNativeGame(titleID: "0100F2C0115B6000")
    let mng = try #require(game.mng)
    #expect(game.id == "0100F2C0115B6000")
    #expect(game.name == "The Legend of Zelda: Test Game")     // NX2Apple's full title, not the build's short one
    #expect(mng.totkRuntime && mng.cloudName == "Test Game")
    #expect(game.saveFolder == mng.profile.appendingPathComponent("save"))
    #expect(GameSetting.load(for: game).contains { $0.env == "DM_LANG" && $0.launchVariable == "TOTK_LANG" })
}

@Test func usersAreReadAsTheRuntimeNamesThem() throws {
    let profile = try temp("profile")
    #expect(MacNativeGame.userInForce(profile: profile) == nil)
    // account.uid: struct { uint64_t lo, hi } → the save area's name, high half first
    var raw = Data(); withUnsafeBytes(of: UInt64(0x0000_0000_0000_0002).littleEndian) { raw += $0 }
    withUnsafeBytes(of: UInt64(0xabcd_0000_0000_0001).littleEndian) { raw += $0 }
    try raw.write(to: profile.appendingPathComponent("account.uid"))
    #expect(MacNativeGame.userInForce(profile: profile) == "abcd0000000000010000000000000002")
    try "11111111111111111111111111111111\tLocal\n*22222222222222222222222222222222\tSasha\n"
        .write(to: profile.appendingPathComponent("users.txt"), atomically: true, encoding: .utf8)
    #expect(MacNativeGame.userInForce(profile: profile) == "22222222222222222222222222222222")
}

@Test func packedSaveUnpacksWithItsDates() throws {
    let dir = try temp("dmsync")
    let file = dir.appendingPathComponent("0100000000000A01/save.dmsync")
    try writeDMSync(oldSave, to: file, title: "0100000000000A01")
    let unpacked = try DMSync.unpack(file)
    defer { try? FileManager.default.removeItem(at: unpacked.folder.deletingLastPathComponent()) }
    #expect(unpacked.files == 3 && unpacked.saved == 1_795_147_703 && unpacked.title == "0100000000000A01")
    let progress = unpacked.folder.appendingPathComponent("slot_00/progress.sav")
    #expect(try Data(contentsOf: progress) == Data(repeating: 7, count: 4096))
    let date = try FileManager.default.attributesOfItem(atPath: progress.path)[.modificationDate] as? Date
    #expect(date?.timeIntervalSince1970 == 1_795_147_703)

    // a damaged file is refused whole
    var bytes = try Data(contentsOf: file)
    bytes[bytes.count - 20] ^= 0xff
    try bytes.write(to: file)
    #expect(throws: (any Error).self) { try DMSync.unpack(file) }
}

@Test func saveHashLeavesOutStorageAndConflictCopies() throws {
    let dir = try temp("hash")
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("slot_00"), withIntermediateDirectories: true)
    try Data("a".utf8).write(to: dir.appendingPathComponent("slot_00/progress.sav"))
    let before = SaveFolder.hash(dir)
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("storage"), withIntermediateDirectories: true)
    try Data("k".utf8).write(to: dir.appendingPathComponent("storage/CacheStorageKey.dat"))
    try Data("x".utf8).write(to: dir.appendingPathComponent("slot_00/progress 2.sav"))
    try Data("p".utf8).write(to: dir.appendingPathComponent("sync.plist"))
    #expect(SaveFolder.hash(dir) == before)
    #expect(SaveFolder.files(dir) == ["slot_00/progress.sav", "storage/CacheStorageKey.dat"])
    // what cloud_save.m hashes: the path and its NUL, the length as a 64-bit number, the contents
    var sha = SHA256()
    sha.update(data: Data("slot_00/progress.sav".utf8) + [0]); sha.update(data: Data([1, 0, 0, 0, 0, 0, 0, 0])); sha.update(data: Data("a".utf8))
    #expect(before == sha.finalize().map { String(format: "%02x", $0) }.joined())
}

/// Live check of the hash against a folder the game synced: NXL_MNG_SYNCED=<.../Saves/current> swift test --filter savedHash
@Test(.enabled(if: ProcessInfo.processInfo.environment["NXL_MNG_SYNCED"] != nil))
func savedHashMatchesTheGames() throws {
    let current = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["NXL_MNG_SYNCED"]))
    let meta = try #require(MacNativeSaves.syncMeta(current))
    #expect(SaveFolder.hash(current) == meta.hash)
}

@Test func newProfileTakesTheSyncFoldersUser() throws {
    let game = try makeMacNativeGame()
    let mng = try #require(game.mng)
    let sync = try temp("sync")
    let other = "0123456789abcdef0123456789abcdef", newest = "fedcba9876543210fedcba9876543210"
    for (id, time) in [(other, 100.0), (newest, 200.0)] {
        let current = sync.appendingPathComponent("\(mng.cloudName)/Users/\(id)/Saves/current")
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["uid": id, "gen": 3, "time": time, "hash": String(repeating: "a", count: 64)],
                                           format: .xml, options: 0).write(to: current.appendingPathComponent("sync.plist"))
    }
    defer { try? FileManager.default.removeItem(at: mng.dataFolder) }
    let note = MacNativeSaves.prepare(game: game, sync: true, cloud: sync.path, libraries: [game.libraryFolder])
    #expect(note?.contains(newest) == true)
    #expect(FileManager.default.fileExists(atPath: mng.profile.appendingPathComponent("save/\(newest)").path))
    #expect(MacNativeGame.userInForce(profile: mng.profile) == newest)
    // nothing more to do at the next start
    #expect(MacNativeSaves.prepare(game: game, sync: true, cloud: sync.path, libraries: [game.libraryFolder]) == nil)
}

@Test func oldCloudSaveMovesToTheSyncFolder() throws {
    let game = try makeMacNativeGame(titleID: "0100000000000A02")
    let mng = try #require(game.mng)
    let sync = try temp("sync")
    try writeDMSync(oldSave, to: sync.appendingPathComponent("0100000000000A02/save.dmsync"), title: "0100000000000A02")
    defer { try? FileManager.default.removeItem(at: mng.dataFolder) }

    let note = MacNativeSaves.prepare(game: game, sync: true, cloud: sync.path, libraries: [game.libraryFolder])
    #expect(note?.hasPrefix("moved") == true)
    let user = try #require(MacNativeGame.userInForce(profile: mng.profile))
    let current = sync.appendingPathComponent("\(mng.cloudName)/Users/\(user)/Saves/current")
    let meta = try #require(MacNativeSaves.syncMeta(current))
    #expect(meta.user == user && meta.generation == 1 && meta.time == 1_795_147_703)
    #expect(meta.hash == SaveFolder.hash(current))
    // the save area holds the same save, recorded as in step with the folder
    let area = mng.profile.appendingPathComponent("save/\(user)")
    #expect(SaveFolder.hash(area) == meta.hash && SaveFolder.files(area).count == 3)
    let state = try #require(NSDictionary(contentsOf: mng.profile.appendingPathComponent("cloud-sync/\(user).plist")))
    #expect(state["hash"] as? String == meta.hash && (state["gen"] as? NSNumber)?.intValue == 1)
    #expect(MacNativeSaves.syncedSave(folder: sync.path, game: mng) == current.appendingPathComponent("sync.plist"))
    // a save already in the folder is never replaced
    #expect(MacNativeSaves.prepare(game: game, sync: true, cloud: sync.path, libraries: [game.libraryFolder]) == nil)
}

@Test func playedProfileKeepsItsSaveAndTheFolderGetsTheOldOne() throws {
    let game = try makeMacNativeGame(titleID: "0100000000000A03")
    let mng = try #require(game.mng)
    let sync = try temp("sync")
    try writeDMSync(oldSave, to: sync.appendingPathComponent("0100000000000A03/save.dmsync"), title: "0100000000000A03")
    let user = "33333333333333333333333333333333"
    let area = mng.profile.appendingPathComponent("save/\(user)")
    try FileManager.default.createDirectory(at: area, withIntermediateDirectories: true)
    try Data("played here".utf8).write(to: area.appendingPathComponent("option.sav"))
    try "*\(user)\tLocal\n".write(to: mng.profile.appendingPathComponent("users.txt"), atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: mng.dataFolder) }

    _ = MacNativeSaves.prepare(game: game, sync: true, cloud: sync.path, libraries: [game.libraryFolder])
    #expect(try Data(contentsOf: area.appendingPathComponent("option.sav")) == Data("played here".utf8))
    #expect(MacNativeSaves.syncMeta(sync.appendingPathComponent("\(mng.cloudName)/Users/\(user)/Saves/current")) != nil)
    #expect(!FileManager.default.fileExists(atPath: mng.profile.appendingPathComponent("cloud-sync").path))   // the game compares
}

@Test func withoutSyncTheOldMacSaveIsCopied() throws {
    let library = try temp("mng-lib")
    let game = try makeMacNativeGame(titleID: "0100000000000A04", in: library)
    let mng = try #require(game.mng)
    let old = library.appendingPathComponent("save/0100000000000A04/slot_00")
    try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
    try Data("old".utf8).write(to: old.appendingPathComponent("progress.sav"))
    defer { try? FileManager.default.removeItem(at: mng.dataFolder) }

    let note = MacNativeSaves.prepare(game: game, sync: false, cloud: nil, libraries: [library])
    #expect(note?.hasPrefix("copied") == true)
    let user = try #require(MacNativeGame.userInForce(profile: mng.profile))
    #expect(try Data(contentsOf: mng.profile.appendingPathComponent("save/\(user)/slot_00/progress.sav")) == Data("old".utf8))
}

@MainActor
@Test func languageReachesTheGameAsTotkLang() throws {
    let game = try makeMacNativeGame()
    let defaults = GameDefaults()
    let saved = defaults.value("DM_LANG")
    let store = GameSettingsStore(game: game)
    let lang = try #require(GameSetting.load(for: game).first { $0.env == "DM_LANG" })
    let savedMode = defaults.value("DM_FULLSCREEN")
    defer { defaults.set(saved, for: "DM_LANG"); defaults.set(savedMode, for: "DM_FULLSCREEN"); store.clear(lang) }
    defaults.set(nil, for: "DM_FULLSCREEN")

    defaults.set(nil, for: "DM_LANG")
    #expect(defaults.launchEnvironment(for: game).isEmpty)                    // the Mac's language
    defaults.set("ru", for: "DM_LANG")
    #expect(defaults.launchEnvironment(for: game) == ["TOTK_LANG": "ru"])     // the shared language
    store.set("ja", for: lang, inherited: defaults.inherited(lang))
    #expect(defaults.launchEnvironment(for: game) == ["TOTK_LANG": "ja"])     // its own wins
    store.set(MacNativeGame.systemLanguage, for: lang, inherited: defaults.inherited(lang))
    #expect(defaults.launchEnvironment(for: game).isEmpty)                    // its own "Mac's language" too
    #expect(GameDefaults.catalog([game]).contains { $0.env == "DM_LANG" })
    #expect(!GameDefaults.catalog([game]).contains { $0.env == "rumble.txt" })   // its settings files stay its own
}

/// The build always opens in a window: nxnative's shared Display mode reaches the launcher (not the game), which puts
/// the window in full screen.
@MainActor @Test func displayModeFollowsTheSharedDefault() throws {
    let game = try makeMacNativeGame()
    let defaults = GameDefaults()
    let saved = (defaults.value("DM_FULLSCREEN"), defaults.value("DM_LANG"))
    let store = GameSettingsStore(game: game)
    let mode = try #require(GameSetting.load(for: game).first { $0.env == "DM_FULLSCREEN" })
    defer { defaults.set(saved.0, for: "DM_FULLSCREEN"); defaults.set(saved.1, for: "DM_LANG"); store.clear(mode) }
    defaults.set(nil, for: "DM_LANG")

    defaults.set(nil, for: "DM_FULLSCREEN")
    #expect(defaults.launchEnvironment(for: game).isEmpty)                                   // a window
    defaults.set("1", for: "DM_FULLSCREEN")
    #expect(defaults.launchEnvironment(for: game) == [MacNativeGame.fullScreenEnv: "1"])     // the shared full screen
    store.set("0", for: mode, inherited: defaults.inherited(mode))
    #expect(defaults.launchEnvironment(for: game).isEmpty)                                   // its own window wins
    #expect(GameDefaults.catalog([game]).contains { $0.env == "DM_FULLSCREEN" })
}

@Test func settingsFilesAreTheGames() throws {
    let game = try makeMacNativeGame()
    let mng = try #require(game.mng)
    defer { try? FileManager.default.removeItem(at: mng.dataFolder) }
    let store = GameSettingsStore(game: game)
    let frame = try #require(GameSetting.load(for: game).first { $0.env == "graphics-frame.txt" })
    store.set("lock-60", for: frame, inherited: frame.defaultValue)
    let file = mng.dataFolder.appendingPathComponent("graphics-frame.txt")
    #expect(try String(contentsOf: file, encoding: .utf8) == "lock-60\n")
    #expect(store.savedValue(for: frame) == "lock-60")
    // the launcher's default is said too: with no file the game takes its own, which can be another
    store.set("off", for: frame, inherited: frame.defaultValue)
    #expect(try String(contentsOf: file, encoding: .utf8) == "off\n")
    store.clear(frame)                                                         // reset: the game's own default
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

/// The settings offered are the files the build reads: Ocarina of Time's canvas, quality profile and aspect ratio, and
/// no HDR; Donkey Kong Bananza's render size (with the one set in its panel) and aspect ratio; Ocarina of Time starts
/// locked at 30 with no frame mode.
@Test func settingsAreTheOnesTheBuildReads() throws {
    let common = ["graphics-frame.txt", "graphics-overlay.txt", "fps-graph.txt", "controller-type.txt", "rumble.txt",
                  "rumble-gain.txt", "gyro.txt", "mouse.txt", "controller-background.txt", "dsu.txt", "graphics-aspect.txt",
                  "TOTK_ASPECT", "graphics-output.txt"]
    let oot = try makeMacNativeGame(titleID: "0400486024DEC000", reads: common + ["graphics-canvas.txt", "graphics-profile.txt"])
    let ootEnvs = GameSetting.load(for: oot).map(\.env)
    #expect(ootEnvs.contains("graphics-canvas.txt") && ootEnvs.contains("graphics-profile.txt"))
    #expect(ootEnvs.contains("TOTK_ASPECT"))
    #expect(!ootEnvs.contains("hdr.txt") && !ootEnvs.contains("graphics-output.txt") && !ootEnvs.contains("graphics-output-size.txt"))
    #expect(GameSetting.load(for: oot).first { $0.env == "graphics-frame.txt" }?.defaultValue == "lock-30")

    let dkb = try makeMacNativeGame(titleID: "040074A01BF12000", reads: common + ["graphics-output-size.txt"])
    let mng = try #require(dkb.mng)
    defer { try? FileManager.default.removeItem(at: mng.dataFolder) }
    MacNativeSettingFiles.write("3360x1440", to: mng.settingsFile("graphics-output-size.txt", shared: false))
    let size = try #require(GameSetting.load(for: dkb).first { $0.env == "graphics-output-size.txt" })
    #expect(size.defaultValue == "1920x1080")
    #expect(size.accepts("3360x1440") && size.accepts("3840x2160"))
    #expect(GameSetting.load(for: dkb).first { $0.env == "graphics-frame.txt" }?.defaultValue == "off")
    #expect(GameSetting.load(for: dkb).map(\.env).contains("TOTK_ASPECT"))
    #expect(!GameSetting.load(for: dkb).map(\.env).contains("hdr.txt"))

    // an executable with no settings file names in it (could not be read): the classic rows, HDR included
    let unknown = try makeMacNativeGame()
    #expect(GameSetting.load(for: unknown).map(\.env).contains("hdr.txt"))
    #expect(!GameSetting.load(for: unknown).map(\.env).contains("TOTK_ASPECT"))
}

/// Auto resolution is NX Launcher+'s: kept in its own defaults, it writes the size that fits the picture to the
/// game's file before each start: the display's height up to 1440 lines, 1440 upscaled above that.
@Test func autoResolutionFitsThePicture() throws {
    // Tears of the Kingdom's modes, Ocarina of Time's canvases, Donkey Kong Bananza's sizes at the shape it draws
    #expect(MacNativeGame.fittingResolution("graphics-output.txt", height: 1080, ratio: 16.0 / 9) == "0")
    #expect(MacNativeGame.fittingResolution("graphics-output.txt", height: 1440, ratio: 16.0 / 9) == "2")
    #expect(MacNativeGame.fittingResolution("graphics-output.txt", height: 3240, ratio: 21.0 / 9) == "3")
    #expect(MacNativeGame.fittingResolution("graphics-canvas.txt", height: 800, ratio: 16.0 / 9) == "1")
    #expect(MacNativeGame.fittingResolution("graphics-canvas.txt", height: 2160, ratio: 16.0 / 9) == "6")
    #expect(MacNativeGame.fittingResolution("graphics-output-size.txt", height: 3240, ratio: 21.0 / 9) == "3360x1440")
    #expect(MacNativeGame.fittingResolution("graphics-output-size.txt", height: 1080, ratio: 16.0 / 9) == "1920x1080")
    #expect(MacNativeGame.fittingResolution("graphics-output-size.txt", height: 1600, ratio: 1.6) == "2304x1440")

    let game = try makeMacNativeGame(reads: ["graphics-output-size.txt", "graphics-aspect.txt", "TOTK_ASPECT"])
    let mng = try #require(game.mng)
    let store = GameSettingsStore(game: game)
    let size = try #require(GameSetting.load(for: game).first { $0.env == "graphics-output-size.txt" })
    defer { store.clear(size); try? FileManager.default.removeItem(at: mng.dataFolder) }
    let file = mng.settingsFile("graphics-output-size.txt", shared: false)
    #expect(size.accepts(MacNativeGame.autoResolution))
    #expect(store.applyAutoResolution(height: 2160, ratio: 16.0 / 9).isEmpty)       // not chosen: nothing written
    #expect(!FileManager.default.fileExists(atPath: file.path))

    store.set(MacNativeGame.autoResolution, for: size, inherited: size.defaultValue)
    #expect(store.savedValue(for: size) == MacNativeGame.autoResolution)
    #expect(!FileManager.default.fileExists(atPath: file.path))                    // written at the start
    MacNativeSettingFiles.write("2.3333333", to: mng.settingsFile("graphics-aspect.txt", shared: false))
    #expect(abs(mng.drawRatio(passed: nil) - 2.3333333) < 1e-6)                      // the panel's aspect ratio
    #expect(mng.drawRatio(passed: "16:10") == 1.6)                                   // the one passed wins
    store.applyAutoResolution(height: 3240, ratio: mng.drawRatio(passed: "21:9"))
    #expect(MacNativeSettingFiles.read(file) == "3360x1440")
    #expect(store.savedValue(for: size) == MacNativeGame.autoResolution)            // still Auto

    store.set("1920x1080", for: size, inherited: size.defaultValue)                  // a size of its own again
    #expect(store.savedValue(for: size) == "1920x1080")
    store.applyAutoResolution(height: 3240, ratio: 21.0 / 9)
    #expect(MacNativeSettingFiles.read(file) == "1920x1080")
}

@Test func buildScanFindsWholeNames() {
    let data = Data("x\0hdr.txt\0%s/notes.txt\0TOTK_DSU\0graphics-canvas.txt\0prefix hdr2.txt\0DM_SAVE\0ok".utf8)
    #expect(MacNativeBuildScan.scan(data) == ["hdr.txt", "TOTK_DSU", "graphics-canvas.txt", "DM_SAVE"])
}

/// nxnative's shared frame rate, rumble and console mode reach a MacNativeGames game through its own files while it
/// has no choice of its own; a change made in the game's panel is its own from then on.
@MainActor @Test func sharedDefaultsReachTheGamesFiles() throws {
    let game = try makeMacNativeGame(reads: ["graphics-frame.txt", "rumble.txt", "graphics-canvas.txt", "graphics-profile.txt"])
    let mng = try #require(game.mng)
    let defaults = GameDefaults(games: { [game] })
    let saved = ["DM_FPS_TARGET", "DM_RUMBLE", "DM_OPMODE"].map { ($0, defaults.value($0)) }
    let store = GameSettingsStore(game: game)
    let settings = GameSetting.load(for: game)
    let frame = try #require(settings.first { $0.env == "graphics-frame.txt" })
    let profile = try #require(settings.first { $0.env == "graphics-profile.txt" })
    defer {
        for (env, v) in saved { defaults.set(v, for: env) }
        settings.forEach(store.clear)
        try? FileManager.default.removeItem(at: mng.dataFolder)
    }
    let frameFile = mng.settingsFile("graphics-frame.txt", shared: false)
    for (env, _) in saved { defaults.set(nil, for: env) }
    #expect(!FileManager.default.fileExists(atPath: frameFile.path))
    #expect(defaults.inherited(frame) == "lock-30")                        // the game's own default

    defaults.set("60", for: "DM_FPS_TARGET")
    #expect(MacNativeSettingFiles.read(frameFile) == "lock-60")              // written for the game
    #expect(store.savedValue(for: frame) == nil)                            // but no choice of its own
    #expect(defaults.inherited(frame) == "lock-60")
    defaults.set("1", for: "DM_OPMODE")
    #expect(MacNativeSettingFiles.read(mng.settingsFile("graphics-profile.txt", shared: false)) == "0")   // docked
    #expect(store.savedValue(for: profile) == nil)
    defaults.set("30", for: "DM_FPS_TARGET")
    #expect(MacNativeSettingFiles.read(frameFile) == "lock-30")              // follows
    defaults.set(nil, for: "DM_FPS_TARGET")
    #expect(!FileManager.default.fileExists(atPath: frameFile.path))         // back to the game's own default

    defaults.set("60", for: "DM_FPS_TARGET")
    MacNativeSettingFiles.write("interp-5", to: frameFile)                    // the game's panel
    defaults.set("30", for: "DM_FPS_TARGET")
    #expect(MacNativeSettingFiles.read(frameFile) == "interp-5")             // its own now, kept
    #expect(store.savedValue(for: frame) == "interp-5")
}

/// Games opened elsewhere read NX Launcher+'s DSU server from their own DSU setting: written where there is none (or
/// where NX Launcher+ wrote it), never over the player's, and taken away again only where NX Launcher+ wrote it.
@Test func bridgeFilesPointGamesAtTheLauncher() throws {
    let suite = "test.nxlauncherplus.\(UUID().uuidString)"
    let d = try #require(UserDefaults(suiteName: suite))
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let game = try makeMacNativeGame()
    let mng = try #require(game.mng)
    defer { try? FileManager.default.removeItem(at: mng.dataFolder) }
    func files() -> [String?] { MacNativeBridgeFiles.current(mng) }

    MacNativeBridgeFiles.keep(mng, endpoint: "127.0.0.1:26760", defaults: d)
    #expect(files() == ["on", "127.0.0.1:26760", "0"])
    #expect(MacNativeBridgeFiles.points(mng, at: "127.0.0.1:26760"))
    MacNativeBridgeFiles.keep(mng, endpoint: "127.0.0.1:26761", defaults: d)   // the server moved: follows
    #expect(files() == ["on", "127.0.0.1:26761", "0"])
    MacNativeBridgeFiles.keep(mng, endpoint: nil, defaults: d)                 // turned off: taken away
    #expect(files() == [nil, nil, nil])

    // the player's own DSU server, set in the game: kept either way
    let own: [String] = ["on", "192.168.1.5:26760", "1"]
    for (name, word) in zip(MacNativeBridgeFiles.names, own) { MacNativeSettingFiles.write(word, to: mng.settingsFile(name, shared: false)) }
    MacNativeBridgeFiles.keep(mng, endpoint: "127.0.0.1:26760", defaults: d)
    #expect(files() == own)
    MacNativeBridgeFiles.keep(mng, endpoint: nil, defaults: d)
    #expect(files() == own)
}

@MainActor
@Test func cloudSavesUseTheGamesSaveSync() throws {
    let game = try makeMacNativeGame()
    let folder = try temp("cloud").path
    let suite = "test.nxlauncherplus.\(UUID().uuidString)"
    let defaults = GameDefaults(games: { [game] })
    defaults.macNativeSuite = suite
    let saved = (defaults.cloudEnabled, defaults.cloudFolder)
    defer {
        defaults.setCloudChoice(.shared, for: game)
        defaults.cloudEnabled = saved.0; defaults.cloudFolder = saved.1
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }
    defaults.cloudEnabled = false
    defaults.cloudFolder = folder
    #expect(defaults.cloudEnvironment(for: game).isEmpty)
    defaults.cloudEnabled = true
    #expect(defaults.cloudEnvironment(for: game) == ["TOTK_CLOUD_SAVE_FOLDER": folder])
    #expect(GameDefaults.gameCloudFolder(game, macNativeSuite: suite) == folder)
    defaults.setCloudChoice(.off, for: game)
    #expect(defaults.cloudEnvironment(for: game) == ["TOTK_CLOUD_SAVE_DIR": "0"])
    #expect(GameDefaults.gameCloudFolder(game, macNativeSuite: suite) == nil)
}

/// Live check of a real nxnative save against the same save synced by the game:
/// NXL_DMSYNC=<save.dmsync> NXL_MNG_SYNCED=<.../Saves/current> swift test --filter packedSaveIsTheSynced
@Test(.enabled(if: ProcessInfo.processInfo.environment["NXL_DMSYNC"] != nil && ProcessInfo.processInfo.environment["NXL_MNG_SYNCED"] != nil))
func packedSaveIsTheSyncedOne() throws {
    let env = ProcessInfo.processInfo.environment
    let unpacked = try DMSync.unpack(URL(fileURLWithPath: try #require(env["NXL_DMSYNC"])))
    defer { try? FileManager.default.removeItem(at: unpacked.folder.deletingLastPathComponent()) }
    let synced = try #require(env["NXL_MNG_SYNCED"])
    let meta = try #require(MacNativeSaves.syncMeta(URL(fileURLWithPath: synced)))
    print("unpacked \(unpacked.files) files of \(unpacked.title), saved \(Date(timeIntervalSince1970: TimeInterval(unpacked.saved)))")
    #expect(SaveFolder.hash(unpacked.folder) == meta.hash)
}

@Test func withoutSyncANewProfileGetsTheCloudUsersSave() throws {
    let game = try makeMacNativeGame(titleID: "0100000000000A05")
    let mng = try #require(game.mng)
    let cloud = try temp("cloud")
    let id = "abcdefabcdefabcdefabcdefabcdef01"
    let current = cloud.appendingPathComponent("\(mng.cloudName)/Users/\(id)/Saves/current")
    try FileManager.default.createDirectory(at: current.appendingPathComponent("slot_00"), withIntermediateDirectories: true)
    try Data("newest".utf8).write(to: current.appendingPathComponent("slot_00/progress.sav"))
    try Data("x".utf8).write(to: current.appendingPathComponent("slot_00/progress 2.sav"))   // an iCloud conflict copy
    try PropertyListSerialization.data(fromPropertyList: ["uid": id, "gen": 7, "time": 1.0, "hash": SaveFolder.hash(current)],
                                       format: .xml, options: 0).write(to: current.appendingPathComponent("sync.plist"))
    // an older nxnative save in the same folder loses to it
    try writeDMSync(oldSave, to: cloud.appendingPathComponent("0100000000000A05/save.dmsync"), title: "0100000000000A05")
    defer { try? FileManager.default.removeItem(at: mng.dataFolder) }

    let note = MacNativeSaves.prepare(game: game, sync: false, cloud: cloud.path, libraries: [game.libraryFolder])
    #expect(note?.contains("generation 7") == true)
    #expect(MacNativeGame.userInForce(profile: mng.profile) == id)
    let area = mng.profile.appendingPathComponent("save/\(id)")
    #expect(SaveFolder.files(area) == ["slot_00/progress.sav"])
    #expect(!FileManager.default.fileExists(atPath: area.appendingPathComponent("sync.plist").path))
}

/// Dry run on a copy of a real cloud folder (its TOTK app in NXL_REAL_APP): NXL_REAL_CLOUD=<copy> swift test --filter realCloud
@Test(.enabled(if: ProcessInfo.processInfo.environment["NXL_REAL_CLOUD"] != nil))
func realCloudFolderDryRun() throws {
    let env = ProcessInfo.processInfo.environment
    _ = testRoot
    let app = try #require(env["NXL_REAL_APP"])
    let game = try #require(Game(bundleURL: URL(fileURLWithPath: app)))
    let mng = try #require(game.mng)
    let cloud = try #require(env["NXL_REAL_CLOUD"])
    print("game \(game.name) [\(game.id)] data \(mng.dataFolder.path) cloud name \(mng.cloudName)")
    for sync in [true, false] {
        try? FileManager.default.removeItem(at: mng.dataFolder)
        let note = MacNativeSaves.prepare(game: game, sync: sync, cloud: cloud, libraries: [game.libraryFolder])
        let user = MacNativeGame.userInForce(profile: mng.profile) ?? "-"
        let area = mng.profile.appendingPathComponent("save/\(user)")
        print("sync=\(sync): \(note ?? "nothing to do") · user \(user) · \(SaveFolder.files(area).count) files, hash \(SaveFolder.hash(area).prefix(12))")
        print("  cloud marker: \(GameDefaults.cloudSaveFile(folder: cloud, game: game))")
    }
    try? FileManager.default.removeItem(at: mng.dataFolder)
}

@Test func shaderQuestionIsAnsweredOnceWhereTheGameReadsIt() throws {
    _ = testRoot
    let projects = try temp("mng-project")
    let folder = projects.appendingPathComponent("shader-list-contribution")
    func game(_ exe: String, folder: String?) throws -> MacNativeGame {
        let app = try temp("mng-app").appendingPathComponent("\(exe).app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        let binary = app.appendingPathComponent("Contents/MacOS/\(exe)")
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        var plist: [String: Any] = ["CFBundleIdentifier": "org.macnativegames.\(exe.lowercased())", "CFBundleExecutable": exe]
        if let folder { plist["MNGContributionFolder"] = folder }
        return try #require(MacNativeGame(bundleURL: app, plist: plist))
    }
    let totk = try game("TOTK", folder: folder.path)
    #expect(totk.shaderChoiceFile == folder.appendingPathComponent(".shader-list-contribution.txt.upload"))
    #expect(totk.declineShaderContributionIfUnasked())
    #expect(try String(contentsOf: folder.appendingPathComponent(".shader-list-contribution.txt.upload"), encoding: .utf8) == "off\n")
    // an answer given stays, "auto" too
    try "auto\n".write(to: folder.appendingPathComponent(".shader-list-contribution-oot.txt.upload"), atomically: true, encoding: .utf8)
    #expect(!(try game("OcarinaOfTime", folder: folder.path)).declineShaderContributionIfUnasked())
    #expect(try String(contentsOf: folder.appendingPathComponent(".shader-list-contribution-oot.txt.upload"), encoding: .utf8) == "auto\n")
    // without the project folder the list is in the game's data folder; a game whose list name is unknown is left alone
    let gone = try game("Bananza", folder: "/nonexistent-\(UUID().uuidString)/shader-list-contribution")
    #expect(gone.shaderChoiceFile == gone.dataFolder.appendingPathComponent(".shader-list-contribution.txt.upload"))
    #expect(try game("Unknown", folder: folder.path).shaderChoiceFile == nil)
}

@Test func streamCanvasIsTheClosestBuiltOne() throws {
    _ = testRoot
    let work = try temp("mng-work")
    let out = work.appendingPathComponent("totk/extracted/v143/romfs-patches-out")
    for name in ["2560x1440-scene-2560x1440", "3840x2160-scene-3840x2160", "3840x2160-scene-1920x1080", "1920x1080-scene-2560x1440"] {
        try FileManager.default.createDirectory(at: out.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    let app = try temp("mng-app").appendingPathComponent("TOTK.app")
    try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/Resources/totk"), withIntermediateDirectories: true)
    try Data("#!/bin/sh\n".utf8).write(to: app.appendingPathComponent("Contents/MacOS/TOTK"))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.appendingPathComponent("Contents/MacOS/TOTK").path)
    let game = try #require(MacNativeGame(bundleURL: app, plist: ["CFBundleIdentifier": "org.macnativegames.totk",
                                                                  "CFBundleExecutable": "TOTK", "MNGWorkFolder": work.path]))
    #expect(game.builtCanvases.map(\.height) == [1080, 1440, 2160])   // only canvas-sized scenes count
    #expect(game.streamCanvas(forClientHeight: 720)! == (1920, 1080))
    #expect(game.streamCanvas(forClientHeight: 1080)! == (1920, 1080))
    #expect(game.streamCanvas(forClientHeight: 1200)! == (2560, 1440))
    #expect(game.streamCanvas(forClientHeight: 1440)! == (2560, 1440))
    #expect(game.streamCanvas(forClientHeight: 2880)! == (3840, 2160))
    // no overlays: the game keeps its own choice
    let bare = try #require(MacNativeGame(bundleURL: app, plist: ["CFBundleIdentifier": "org.macnativegames.totk",
                                                                  "CFBundleExecutable": "TOTK", "MNGWorkFolder": try temp("empty").path]))
    #expect(bare.streamCanvas(forClientHeight: 1440) == nil)
}

/// Tears of the Kingdom's aspect ratio: "Auto" (the default) is NX Launcher+'s, so nothing reaches the game's settings;
/// GameRunner turns it into the display's shape.
@MainActor @Test func aspectRatioIsAutoByDefault() throws {
    let game = try makeMacNativeGame(titleID: "0100F2C0115B6000")
    let defaults = GameDefaults()
    let store = GameSettingsStore(game: game)
    let aspect = try #require(GameSetting.load(for: game).first { $0.env == "TOTK_ASPECT" })
    let saved = (defaults.value("DM_FULLSCREEN"), defaults.value("DM_LANG"), defaults.value("TOTK_ASPECT"))
    defer {
        defaults.set(saved.0, for: "DM_FULLSCREEN"); defaults.set(saved.1, for: "DM_LANG"); defaults.set(saved.2, for: "TOTK_ASPECT")
        store.clear(aspect)
    }
    defaults.set(nil, for: "DM_FULLSCREEN"); defaults.set(nil, for: "DM_LANG"); defaults.set(nil, for: "TOTK_ASPECT")
    #expect(aspect.defaultValue == MacNativeGame.autoAspect)
    #expect(defaults.launchEnvironment(for: game).isEmpty)
    store.set("21:9", for: aspect, inherited: defaults.inherited(aspect))
    #expect(defaults.launchEnvironment(for: game) == [MacNativeGame.aspectEnv: "21:9"])
    // the closest of the game's four: a 3840×1620 monitor, a MacBook below its notch, a TV, a 5:4 screen, a super-wide
    #expect(MacNativeGame.aspect(width: 3840, height: 1620) == "21:9")
    #expect(MacNativeGame.aspect(width: 1512, height: 982 - 32) == "16:10")
    #expect(MacNativeGame.aspect(width: 3840, height: 2160) == "16:9")
    #expect(MacNativeGame.aspect(width: 1280, height: 1024) == "16:10")
    #expect(MacNativeGame.aspect(width: 5120, height: 1440) == "32:9")
    #expect(MacNativeGame.aspect(width: 3440, height: 1440) == "21:9")
    #expect(MacNativeGame.aspect(width: 0, height: 100) == nil)
}

/// Live check (NXL_REAL_SETTINGS=<library folder>), read-only: what the launcher offers for each real build there.
@Test(.enabled(if: ProcessInfo.processInfo.environment["NXL_REAL_SETTINGS"] != nil))
func realBuildSettings() throws {
    let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["NXL_REAL_SETTINGS"]!)
    for name in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() where name.hasSuffix(".app") {
        guard let game = Game(bundleURL: folder.appendingPathComponent(name)), let mng = game.mng, mng.totkRuntime else { continue }
        let rows = GameSetting.load(for: game).map { s -> String in
            let follows = s.follows.map { " ← \($0.env)" } ?? ""
            return "\(s.env) [default \(s.defaultValue)]\(follows)"
        }
        print("== \(name) (aspect: \(mng.hasAspectSetting), dsu: \(mng.reads("dsu.txt")))\n   " + rows.joined(separator: "\n   "))
    }
}
