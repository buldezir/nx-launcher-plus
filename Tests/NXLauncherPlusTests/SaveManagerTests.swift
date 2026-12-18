import Foundation
import Testing
@testable import NXLauncherPlus

/// Every test's MacNativeGames profiles and NX Launcher+ backups live in temporary folders, never the player's.
private let roots: Void = {
    let tmp = FileManager.default.temporaryDirectory
    MacNativeGame.rootOverride = tmp.appendingPathComponent("nxl-mng-root")
    SaveBackups.rootOverride = tmp.appendingPathComponent("nxl-save-backups-\(UUID().uuidString)")
}()

private func temp(_ name: String) throws -> URL {
    _ = roots
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("nxl-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ files: [String: String], to folder: URL, date: Date = Date(timeIntervalSince1970: 1_795_000_000)) throws {
    let fm = FileManager.default
    for (rel, text) in files {
        let url = folder.appendingPathComponent(rel)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
}

private func read(_ folder: URL) -> [String: String] {
    Dictionary(uniqueKeysWithValues: SaveFolder.files(folder).map {
        ($0, (try? String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8)) ?? "")
    })
}

private func app(_ library: URL, _ file: String, plist: [String: Any], executable: String) throws -> Game {
    let app = library.appendingPathComponent("\(file).app")
    let fm = FileManager.default
    try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    try fm.createDirectory(at: app.appendingPathComponent("Contents/Resources/totk"), withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: app.appendingPathComponent("Contents/Info.plist"))
    let binary = app.appendingPathComponent("Contents/MacOS/\(executable)")
    try Data("#!/bin/sh\n".utf8).write(to: binary)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    return try #require(Game(bundleURL: app))
}

private func nxnativeGame(_ id: String, in library: URL) throws -> Game {
    try app(library, "Test Game nxnative", plist: ["DMTitleID": id, "CFBundleIdentifier": "org.nxnative.\(id.lowercased())",
                                                   "CFBundleName": "Test Game"], executable: "nxnative")
}

/// A MacNativeGames build; `fixed`: its DM_SAVE folder, as NX2Apple's shared-save builds have.
private func macNativeGame(_ id: String, in library: URL, fixed: URL? = nil) throws -> Game {
    let exe = "Test\(UUID().uuidString.prefix(8))"
    var plist: [String: Any] = ["CFBundleIdentifier": "org.macnativegames.\(exe.lowercased())", "CFBundleExecutable": exe,
                                "CFBundleName": "Save Test \(exe)", "MNGWorkFolder": library.appendingPathComponent("\(id)_build").path]
    if let fixed { plist["LSEnvironment"] = ["DM_SAVE": fixed.path]; plist["MNGSharedSave"] = true }
    return try app(library, "Test Game MNG", plist: plist, executable: exe)
}

private let save1 = ["option.sav": "options 1", "slot_00/progress.sav": "progress 1", "slot_00/caption.sav": "caption 1"]
private let save2 = ["option.sav": "options 2", "slot_00/progress.sav": "progress 2", "slot_01/progress.sav": "slot 1"]

// MARK: -

@Test func dmSaveBuildKeepsItsSaveInItsOwnFolder() throws {
    let library = try temp("lib")
    let fixed = library.appendingPathComponent("NX2Apple/save/0100000000005A01")
    let game = try macNativeGame("0100000000005A01", in: library, fixed: fixed)
    #expect(game.mng?.fixedSaveFolder == fixed)
    #expect(game.mng?.syncsSaves == false)
    #expect(game.saveFolder == fixed)
}

@Test func aPackedSaveUnpacksAsItWasPacked() throws {
    let folder = try temp("pack")
    try write(save1, to: folder)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("empty"), withIntermediateDirectories: true)
    try write([".DS_Store": "finder", "option 2.sav": "conflict copy"], to: folder)
    let packed = try DMSync.pack(folder, title: "0100000000005A02", device: "Mac16,8")
    let file = folder.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).dmsync")
    try packed.data.write(to: file)
    let unpacked = try DMSync.unpack(file)   // checks the hash, the title and the end
    defer { try? FileManager.default.removeItem(at: unpacked.folder.deletingLastPathComponent()) }
    #expect(unpacked.title == "0100000000005A02")
    #expect(unpacked.saved == 1_795_000_000)
    #expect(read(unpacked.folder) == save1)
    #expect(FileManager.default.fileExists(atPath: unpacked.folder.appendingPathComponent("empty").path))
    #expect(packed.hash.count == 32)
}

/// Repacking nxnative's own packed save gives its hash: what this Mac packs, nxnative takes as its own.
/// NXL_DMSYNC=<a save.dmsync> swift test --filter packingAgain
@Test(.enabled(if: ProcessInfo.processInfo.environment["NXL_DMSYNC"] != nil))
func packingAgainGivesNxnativesHash() throws {
    let file = URL(fileURLWithPath: ProcessInfo.processInfo.environment["NXL_DMSYNC"]!)
    let data = try Data(contentsOf: file)
    let theirs = String(decoding: data[16..<48], as: UTF8.self)
    let unpacked = try DMSync.unpack(file)
    defer { try? FileManager.default.removeItem(at: unpacked.folder.deletingLastPathComponent()) }
    let mine = try DMSync.pack(unpacked.folder, title: unpacked.title, device: "Mac16,8")
    #expect(mine.hash == theirs)
}

@Test func everyPlaceOfBothEnginesIsFound() throws {
    let id = "0100000000005A03"
    let home = try temp("home"), drive = try temp("drive"), cloud = try temp("cloud")
    _ = try nxnativeGame(id, in: home)
    let fixed = drive.appendingPathComponent("NX2Apple/save/\(id)")
    let mng = try macNativeGame(id, in: drive, fixed: fixed)
    defer { try? FileManager.default.removeItem(at: mng.mng!.dataFolder) }
    try write(save1, to: home.appendingPathComponent("save/\(id)"))
    try write(save1, to: drive.appendingPathComponent("save/\(id)"))   // an nxnative save left on the drive
    try write(save2, to: home.appendingPathComponent("save/\(id)-backups/2026-11-07 14.21.09 local/save"))
    let builds = [try #require(Game(bundleURL: home.appendingPathComponent("Test Game nxnative.app"))), mng]

    let places = SavePlaces.discover(SaveContext(titleID: id, builds: builds, libraries: [home, drive], cloudFolder: cloud.path,
                                                 syncFolder: cloud.path, backups: SaveBackups.root))
    let kinds = places.spots.map(\.kind)
    #expect(kinds.contains(.nxnative(library: home)))
    #expect(kinds.contains(.nxnative(library: drive)))
    #expect(kinds.contains(.nxnativeCloud(folder: cloud.path)))
    #expect(kinds.contains(.macNativeFixed(folder: fixed)))
    #expect(places.spots.contains { $0.isBackup && $0.location?.lastPathComponent == "save" })
    // the DM_SAVE build does not sync, so no MacNativeGames synced save is offered when there is none
    #expect(!places.spots.contains { if case .macNativeCloud = $0.kind { true } else { false } })
    let homeSpot = SaveSpot(kind: .nxnative(library: home), titleID: id)
    #expect(places.played.contains(homeSpot.id))
    #expect(!places.played.contains(SaveSpot(kind: .nxnative(library: drive), titleID: id).id))
    #expect(places.syncedTo[homeSpot.id] == SaveSpot(kind: .nxnativeCloud(folder: cloud.path), titleID: id).id)
    #expect(SaveStore.info(homeSpot, wait: 0).hash == SaveStore.info(SaveSpot(kind: .nxnative(library: drive), titleID: id), wait: 0).hash)
}

@Test func nxnativeSaveGoesToTheDMSaveBuildAndTheOldOneIsKept() throws {
    let id = "0100000000005A04"
    let library = try temp("lib")
    let fixed = library.appendingPathComponent("NX2Apple/save/\(id)")
    let mng = try macNativeGame(id, in: library, fixed: fixed)
    defer { try? FileManager.default.removeItem(at: mng.mng!.dataFolder) }
    try write(save1, to: library.appendingPathComponent("save/\(id)"))
    try write(save2, to: fixed)
    let places = SavePlaces.discover(SaveContext(titleID: id, builds: [mng], libraries: [library], cloudFolder: nil,
                                                 syncFolder: nil, backups: SaveBackups.root))
    let from = SaveSpot(kind: .nxnative(library: library), titleID: id), to = SaveSpot(kind: .macNativeFixed(folder: fixed), titleID: id)

    let note = try SaveCopier.copy(from: from, to: to, places: places, names: [to.id: "MacNativeGames · This Mac"])
    #expect(note.contains("Backups"))
    #expect(read(fixed) == save1)
    let kept = SavePlaces.discover(SaveContext(titleID: id, builds: [mng], libraries: [library], cloudFolder: nil,
                                               syncFolder: nil, backups: SaveBackups.root)).spots.filter(\.isBackup)
    #expect(kept.count == 1)
    #expect(read(try #require(kept.first?.location)) == save2)
    guard case .backup(let keptFolder, false) = try #require(kept.first).kind else { Issue.record("not NX Launcher+'s backup"); return }
    #expect(SaveBackups.about(keptFolder).place == "MacNativeGames · This Mac")
    // once the same, a copy is refused
    #expect(throws: SaveError.same) { try SaveCopier.copy(from: from, to: to, places: places, names: [:]) }
}

@Test func aSyncedNxnativeBuildGetsTheSaveHereAndInTheCloudInStep() throws {
    let id = "0100000000005A05"
    let library = try temp("lib"), cloud = try temp("cloud")
    let nx = try nxnativeGame(id, in: library)
    let fixed = library.appendingPathComponent("NX2Apple/save/\(id)")
    let mng = try macNativeGame(id, in: library, fixed: fixed)
    defer { try? FileManager.default.removeItem(at: mng.mng!.dataFolder) }
    try write(save2, to: fixed)
    try write(save1, to: library.appendingPathComponent("save/\(id)"))
    let places = SavePlaces.discover(SaveContext(titleID: id, builds: [nx, mng], libraries: [library], cloudFolder: cloud.path,
                                                 syncFolder: cloud.path, backups: SaveBackups.root))
    let to = SaveSpot(kind: .nxnative(library: library), titleID: id)
    _ = try SaveCopier.copy(from: SaveSpot(kind: .macNativeFixed(folder: fixed), titleID: id), to: to, places: places, names: [:])

    #expect(read(library.appendingPathComponent("save/\(id)")) == save2)
    let file = cloud.appendingPathComponent("\(id)/save.dmsync")
    let unpacked = try DMSync.unpack(file)
    defer { try? FileManager.default.removeItem(at: unpacked.folder.deletingLastPathComponent()) }
    #expect(read(unpacked.folder) == save2)
    #expect(unpacked.title == id)
    // nxnative's record of the last sync names the cloud's save: the two are in step, nothing is asked or sent back
    let state = try String(contentsOf: library.appendingPathComponent("save/\(id).sync"), encoding: .utf8)
    let header = try Data(contentsOf: file)
    #expect(state.contains("base\t\(String(decoding: header[16..<48], as: UTF8.self))\n"))
}

@Test func aSaveCopiedToTheCloudIsTheNextGeneration() throws {
    let id = "0100000000005A06"
    let library = try temp("lib"), cloud = try temp("cloud")
    let mng = try macNativeGame(id, in: library)
    let m = try #require(mng.mng)
    defer { try? FileManager.default.removeItem(at: m.dataFolder) }
    let user = MacNativeGame.newUserID()
    try write(save1, to: m.profile.appendingPathComponent("save/\(user)"))
    try "*\(user)\tLocal\n".write(to: m.profile.appendingPathComponent("users.txt"), atomically: true, encoding: .utf8)
    let current = SaveSpot.syncedUsers(folder: cloud.path, game: m.cloudName).appendingPathComponent("\(user)/Saves/current")
    try SaveFolder.publish({ let f = try temp("old"); try write(save2, to: f); return f }(), to: current, user: user,
                           generation: 7, hash: "x", time: 0)
    let places = SavePlaces.discover(SaveContext(titleID: id, builds: [mng], libraries: [library], cloudFolder: cloud.path,
                                                 syncFolder: nil, backups: SaveBackups.root))
    let local = SaveSpot(kind: .macNative(profile: m.profile, user: user), titleID: id)
    let synced = SaveSpot(kind: .macNativeCloud(folder: cloud.path, game: m.cloudName, user: user), titleID: id)
    #expect(places.spots.contains(synced))
    #expect(places.syncedTo.isEmpty)   // sync is off for it

    _ = try SaveCopier.copy(from: local, to: synced, places: places, names: [:])
    let meta = try #require(MacNativeSaves.syncMeta(current))
    #expect(meta.generation == 8)
    #expect(meta.user == user)
    #expect(meta.hash == SaveFolder.hash(m.profile.appendingPathComponent("save/\(user)")))
    #expect(read(current) == save1)
    #expect(!FileManager.default.fileExists(atPath: m.profile.appendingPathComponent("cloud-sync").path))   // only the cloud changed
}

@Test func aSyncedMacNativeBuildRecordsTheCopyAsSynced() throws {
    let id = "0100000000005A07"
    let library = try temp("lib"), cloud = try temp("cloud")
    let mng = try macNativeGame(id, in: library)
    let m = try #require(mng.mng)
    defer { try? FileManager.default.removeItem(at: m.dataFolder) }
    try write(save1, to: library.appendingPathComponent("save/\(id)"))
    let places = SavePlaces.discover(SaveContext(titleID: id, builds: [mng], libraries: [library], cloudFolder: cloud.path,
                                                 syncFolder: cloud.path, backups: SaveBackups.root))
    let local = try #require(places.spots.first { if case .macNative = $0.kind { true } else { false } })
    #expect(local.user == nil)   // no profile yet
    #expect(places.syncedTo[local.id] != nil)

    _ = try SaveCopier.copy(from: SaveSpot(kind: .nxnative(library: library), titleID: id), to: local, places: places, names: [:])
    let user = try #require(MacNativeGame.userInForce(profile: m.profile))   // the game adopts the new save area
    #expect(read(m.profile.appendingPathComponent("save/\(user)")) == save1)
    let current = SaveSpot.syncedUsers(folder: cloud.path, game: m.cloudName).appendingPathComponent("\(user)/Saves/current")
    let meta = try #require(MacNativeSaves.syncMeta(current))
    #expect(meta.generation == 1)
    let state = try #require(NSDictionary(contentsOf: m.profile.appendingPathComponent("cloud-sync/\(user).plist")))
    #expect((state["gen"] as? Int) == 1)
    #expect((state["hash"] as? String) == meta.hash)
}

@Test func aDMSaveBuildStartsWithTheNewestSaveOfAnyLibraryFolder() throws {
    let id = "0100000000005A08"
    let home = try temp("home"), drive = try temp("drive")
    let fixed = home.appendingPathComponent("NX2Apple/save/\(id)")
    let mng = try macNativeGame(id, in: drive, fixed: fixed)
    defer { try? FileManager.default.removeItem(at: mng.mng!.dataFolder) }
    try write(save1, to: drive.appendingPathComponent("save/\(id)"), date: Date(timeIntervalSince1970: 1_790_000_000))
    try write(save2, to: home.appendingPathComponent("save/\(id)"), date: Date(timeIntervalSince1970: 1_795_000_000))
    try FileManager.default.createDirectory(at: fixed, withIntermediateDirectories: true)   // made, empty

    let note = MacNativeSaves.prepare(game: mng, sync: false, cloud: nil, libraries: [drive, home])
    #expect(note?.hasPrefix("copied \(home.appendingPathComponent("save/\(id)").path)") == true)
    #expect(read(fixed) == save2)
    #expect(MacNativeSaves.prepare(game: mng, sync: false, cloud: nil, libraries: [drive, home]) == nil)   // its own stays
    // the profile is left alone: this build does not play from it
    #expect(!FileManager.default.fileExists(atPath: mng.mng!.profile.appendingPathComponent("save").path))
}

/// An nxnative save in step with the cloud packs to the hash its `.sync` names.
/// NXL_NXNATIVE_SAVE=<library>/save/<TITLE ID> swift test --filter inStepSave
@Test(.enabled(if: ProcessInfo.processInfo.environment["NXL_NXNATIVE_SAVE"] != nil))
func inStepSavePacksToItsSyncBase() throws {
    let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["NXL_NXNATIVE_SAVE"]!)
    let state = try String(contentsOf: folder.appendingPathExtension("sync"), encoding: .utf8)
    let packed = try DMSync.pack(folder, title: folder.lastPathComponent, device: "Mac16,8")
    #expect(state.contains("base\t\(packed.hash)"))
}

/// What Saves finds for the player's own games, without changing anything (no backups listed).
/// NXL_REAL_SAVES="<library>:<library>" NXL_CLOUD=<folder> swift test --filter realSaves
@Test(.enabled(if: ProcessInfo.processInfo.environment["NXL_REAL_SAVES"] != nil))
func realSavesDryRun() throws {
    let env = ProcessInfo.processInfo.environment
    MacNativeGame.rootOverride = nil
    let libraries = env["NXL_REAL_SAVES"]!.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
    let games = libraries.flatMap { lib in
        ((try? FileManager.default.contentsOfDirectory(atPath: lib.path)) ?? []).filter { $0.hasSuffix(".app") }
            .compactMap { Game(bundleURL: lib.appendingPathComponent($0)) }
    }
    for id in Set(games.map(\.id)).sorted() {
        let builds = games.filter { $0.id == id }
        let places = SavePlaces.discover(SaveContext(titleID: id, builds: builds, libraries: libraries, cloudFolder: env["NXL_CLOUD"],
                                                     syncFolder: env["NXL_CLOUD"], backups: nil))
        print("== \(builds[0].name) \(id): \(builds.map(\.engine.title))")
        for s in places.spots {
            let i = SaveStore.info(s, wait: 5)
            print("  \(s.id) user=\(s.user ?? "-") played=\(places.played.contains(s.id)) synced→\(places.syncedTo[s.id] ?? "-")")
            print("     files=\(i.files) saved=\(i.saved.map { "\($0)" } ?? "-") hash=\(i.hash?.prefix(10) ?? "-") problem=\(String(describing: i.problem))")
        }
    }
}
