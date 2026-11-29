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
                               file: String = "The Legend of Zelda - Test Game") throws -> Game {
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
    try Data("#!/bin/sh\n".utf8).write(to: binary)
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
    #expect(game.saveFolder(library: URL(fileURLWithPath: "/x")) == mng.profile.appendingPathComponent("save"))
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
    let note = MacNativeSaves.prepare(game: game, sync: true, cloud: sync.path, library: game.bundleURL.deletingLastPathComponent())
    #expect(note?.contains(newest) == true)
    #expect(FileManager.default.fileExists(atPath: mng.profile.appendingPathComponent("save/\(newest)").path))
    #expect(MacNativeGame.userInForce(profile: mng.profile) == newest)
    // nothing more to do at the next start
    #expect(MacNativeSaves.prepare(game: game, sync: true, cloud: sync.path, library: game.bundleURL.deletingLastPathComponent()) == nil)
}

@Test func oldCloudSaveMovesToTheSyncFolder() throws {
    let game = try makeMacNativeGame(titleID: "0100000000000A02")
    let mng = try #require(game.mng)
    let sync = try temp("sync")
    try writeDMSync(oldSave, to: sync.appendingPathComponent("0100000000000A02/save.dmsync"), title: "0100000000000A02")
    defer { try? FileManager.default.removeItem(at: mng.dataFolder) }

    let note = MacNativeSaves.prepare(game: game, sync: true, cloud: sync.path, library: game.bundleURL.deletingLastPathComponent())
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
    #expect(MacNativeSaves.prepare(game: game, sync: true, cloud: sync.path, library: game.bundleURL.deletingLastPathComponent()) == nil)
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

    _ = MacNativeSaves.prepare(game: game, sync: true, cloud: sync.path, library: game.bundleURL.deletingLastPathComponent())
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

    let note = MacNativeSaves.prepare(game: game, sync: false, cloud: nil, library: library)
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
    store.set("off", for: frame, inherited: frame.defaultValue)                // the default: no file
    #expect(!FileManager.default.fileExists(atPath: file.path))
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

    let note = MacNativeSaves.prepare(game: game, sync: false, cloud: cloud.path, library: game.bundleURL.deletingLastPathComponent())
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
        let note = MacNativeSaves.prepare(game: game, sync: sync, cloud: cloud, library: game.bundleURL.deletingLastPathComponent())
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
