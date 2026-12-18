import AppKit
import CoreServices
import Foundation
import Observation

/// The NX2Apple library folders (default `~/NX2Apple`, each marked by `.nx2apple-library`): every game app in them.
/// A folder on a drive that is not connected shows no games until the drive comes back. A game in more than one folder
/// (a copy on an external drive) shows once, the copy `pick` chooses.
@Observable
@MainActor
final class GameLibrary {
    private(set) var games: [Game] = []
    /// In order of preference: of two copies of one version, the one in the earlier folder is played.
    private(set) var folders: [URL] {
        didSet {
            UserDefaults.standard.set(folders.map(\.path), forKey: Self.foldersKey)
            watch(); reload()
        }
    }
    /// Games found in each folder (by path) at the last scan, copies not shown included; no entry for a folder that is
    /// not there (its drive not connected).
    private(set) var counts: [String: Int] = [:]
    /// Per title, the copies not shown: another folder's, or an older version.
    private(set) var otherCopies: [String: [URL]] = [:]

    /// Called after a rescan found a different set of games.
    @ObservationIgnored var onChange: (([Game]) -> Void)?
    @ObservationIgnored private var stream: FSEventStreamRef?
    /// The folders' real paths, as FSEvents names them.
    @ObservationIgnored private var roots: [String] = []
    @ObservationIgnored private var pending: DispatchWorkItem?

    static let defaultFolder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("NX2Apple", isDirectory: true)
    private static let foldersKey = "libraryFolders"
    private static let legacyFolderKey = "libraryFolder"   // the one folder before there could be more

    init() {
        let d = UserDefaults.standard
        let paths = d.stringArray(forKey: Self.foldersKey) ?? [d.string(forKey: Self.legacyFolderKey) ?? Self.defaultFolder.path]
        folders = paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        // a drive connected or ejected: its folders' games come and go
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.watch(); self?.reload() }
            }
        }
        watch()
        reload()
    }

    func game(id: String) -> Game? { games.first { $0.id == id.uppercased() } }

    /// Adds folders after the ones there (a folder already in the list stays where it is).
    func add(_ urls: [URL]) {
        var list = folders
        for url in urls where !list.contains(where: { Self.same($0, url) }) {
            list.append(URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: true))
        }
        if list != folders { folders = list }
    }

    func remove(_ url: URL) { folders.removeAll { Self.same($0, url) } }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        folders.move(fromOffsets: source, toOffset: destination)
    }

    /// Whether the folder is there now (an external drive's only while connected).
    func isAvailable(_ folder: URL) -> Bool { counts[folder.path] != nil }

    func reload() {
        let fm = FileManager.default
        var scans: [[Game]] = []
        var counts: [String: Int] = [:]
        for folder in folders {
            var isFolder: ObjCBool = false
            guard fm.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else { continue }
            let items = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            let found = items.filter { $0.pathExtension == "app" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                .compactMap(Game.init(bundleURL:))
            counts[folder.path] = found.count
            scans.append(found)
        }
        let (picked, others) = Self.pick(scans)
        let sorted = picked.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if counts != self.counts { self.counts = counts }
        if others != otherCopies { otherCopies = others }
        if sorted != games { games = sorted; onChange?(sorted) }
    }

    /// One game per title from the folders' scans (in folder order): the newest version, and of copies of one version
    /// the first found, the earlier folder's. The copies left out, per title.
    nonisolated static func pick(_ scans: [[Game]]) -> (games: [Game], others: [String: [URL]]) {
        var best: [String: Game] = [:], order: [String] = [], others: [String: [URL]] = [:]
        for game in scans.joined() {
            guard let shown = best[game.id] else { best[game.id] = game; order.append(game.id); continue }
            if game.version.compare(shown.version, options: .numeric) == .orderedDescending {
                best[game.id] = game
                others[game.id, default: []].append(shown.bundleURL)
            } else {
                others[game.id, default: []].append(game.bundleURL)
            }
        }
        return (order.compactMap { best[$0] }, others)
    }

    private static func same(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Whether a change FSEvents reports in `path` (a folder) can change the games: a library folder's own entries, an
    /// app's `Contents` (its Info.plist) or `Contents/MacOS` (a copy sets the executable bit last, after everything
    /// else is there). Not saves, logs or a game's resources, which change while it plays.
    nonisolated static func affectsGames(_ path: String, roots: [String]) -> Bool {
        let p = path.hasSuffix("/") ? path : path + "/"
        for root in roots {
            let base = root.hasSuffix("/") ? root : root + "/"
            guard p.hasPrefix(base) else { continue }
            let rest = p.dropFirst(base.count).split(separator: "/")
            guard let app = rest.first else { return true }
            guard app.hasSuffix(".app") else { return false }
            return rest.count == 1 || (rest[1] == "Contents" && (rest.count == 2 || (rest.count == 3 && rest[2] == "MacOS")))
        }
        return false
    }

    /// Watches every folder and the apps in it through FSEvents (it sees a folder that is not there yet, and changes
    /// inside an app, unlike a watch on the folder itself).
    private func watch() {
        if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }
        stream = nil
        roots = folders.map { folder in
            guard let real = realpath(folder.path, nil) else { return folder.path }   // its drive not connected
            defer { free(real) }
            return String(cString: real)
        }
        guard !roots.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let changed = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let rescan = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged
                                                 | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
            let any = (0..<count).contains { flags[$0] & rescan != 0 }
            MainActor.assumeIsolated {
                let library = Unmanaged<GameLibrary>.fromOpaque(info).takeUnretainedValue()
                if any || changed.contains(where: { GameLibrary.affectsGames($0, roots: library.roots) }) { library.reloadSoon() }
            }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        guard let s = FSEventStreamCreate(nil, callback, &context, roots as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags) else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    /// A build or a copy writes many files: settle before rescanning.
    private func reloadSoon() {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.reload() } }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
    }
}
