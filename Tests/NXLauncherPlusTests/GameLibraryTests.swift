import Foundation
import Testing
@testable import NXLauncherPlus

/// A throwaway nxnative `<TitleID>.app` in `folder`.
private func makeGame(id: String, version: String, in folder: URL) throws -> Game {
    let app = folder.appendingPathComponent("\(id).app")
    let fm = FileManager.default
    try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    let plist: [String: Any] = ["DMTitleID": id, "CFBundleIdentifier": "test.nxlauncherplus.\(id.lowercased())",
                                "CFBundleName": "Test \(id)", "CFBundleShortVersionString": version]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: app.appendingPathComponent("Contents/Info.plist"))
    let exe = app.appendingPathComponent("Contents/MacOS/nxnative")
    try Data("#!/bin/sh\n".utf8).write(to: exe)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
    return try #require(Game(bundleURL: app))
}

private func folder(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("nxl-lib-\(name)-\(UUID().uuidString)")
}

@Test func aGameInTwoFoldersShowsOnceFromTheFirstFolder() throws {
    let mac = folder("mac"), drive = folder("drive")
    let a1 = try makeGame(id: "0100000000000A01", version: "1.2.0", in: mac)
    let a2 = try makeGame(id: "0100000000000A01", version: "1.2.0", in: drive)
    let b = try makeGame(id: "0100000000000B01", version: "1.0.0", in: drive)
    let (games, others) = GameLibrary.pick([[a1], [a2, b]])
    #expect(games.map(\.bundleURL) == [a1.bundleURL, b.bundleURL])
    #expect(others == ["0100000000000A01": [a2.bundleURL]])
    // the other order: the drive's copy
    #expect(GameLibrary.pick([[a2, b], [a1]]).games.map(\.bundleURL) == [a2.bundleURL, b.bundleURL])
}

@Test func theNewestVersionWinsWhereverItIs() throws {
    let mac = folder("mac"), drive = folder("drive")
    let old = try makeGame(id: "0100000000000A01", version: "1.9.0", in: mac)
    let new = try makeGame(id: "0100000000000A01", version: "1.10.0", in: drive)   // compared as numbers, not text
    let (games, others) = GameLibrary.pick([[old], [new]])
    #expect(games.map(\.bundleURL) == [new.bundleURL])
    #expect(others["0100000000000A01"] == [old.bundleURL])
}

@Test func anNxnativeGameKeepsItsSavesInItsOwnFolder() throws {
    let drive = folder("drive")
    let game = try makeGame(id: "0100000000000A01", version: "1.0.0", in: drive)
    #expect(game.libraryFolder.standardizedFileURL == drive.standardizedFileURL)
    #expect(game.saveFolder.path.hasSuffix("/save/0100000000000A01"))
    #expect(game.saveFolder.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL == drive.standardizedFileURL)
    #expect(game.logFile.lastPathComponent == "0100000000000A01.log")
    #expect(game.engine.title == "nxnative")
}

@Test @MainActor func anotherDriveShowsByItsName() {
    #expect(PathDisplay.display("/Volumes/ExtraStorage/NX2AppleGames") == "ExtraStorage › NX2AppleGames")
}

@Test func onlyChangesThatCanChangeTheGamesRescan() {
    let roots = ["/Volumes/Drive/Games", "/Users/me/NX2Apple"]
    #expect(GameLibrary.affectsGames("/Volumes/Drive/Games/", roots: roots))                         // an app added
    #expect(GameLibrary.affectsGames("/Volumes/Drive/Games/Zelda.app/Contents/MacOS/", roots: roots)) // a copy done
    #expect(GameLibrary.affectsGames("/Users/me/NX2Apple/Zelda.app/Contents", roots: roots))          // its Info.plist
    #expect(!GameLibrary.affectsGames("/Volumes/Drive/Games/save/0100000000000A01/", roots: roots))   // playing
    #expect(!GameLibrary.affectsGames("/Volumes/Drive/Games/log/", roots: roots))
    #expect(!GameLibrary.affectsGames("/Volumes/Drive/Games/Zelda.app/Contents/Resources/pso/", roots: roots))
    #expect(!GameLibrary.affectsGames("/Volumes/Drive/GamesOld/", roots: roots))
}
