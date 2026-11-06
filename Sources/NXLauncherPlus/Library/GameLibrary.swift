import AppKit
import Foundation
import Observation

/// The NX2Apple library folder (default `~/NX2Apple`, marked by `.nx2apple-library`): every `<TitleID>.app` in it.
@Observable
@MainActor
final class GameLibrary {
    private(set) var games: [Game] = []
    var folder: URL {
        didSet {
            UserDefaults.standard.set(folder.path, forKey: "libraryFolder")
            watch(); reload()
        }
    }

    /// Called after a rescan found a different set of games.
    @ObservationIgnored var onChange: (([Game]) -> Void)?
    @ObservationIgnored private var source: DispatchSourceFileSystemObject?
    @ObservationIgnored private var pending: DispatchWorkItem?

    init() {
        let saved = UserDefaults.standard.string(forKey: "libraryFolder")
        folder = URL(fileURLWithPath: saved ?? (NSHomeDirectory() as NSString).appendingPathComponent("NX2Apple"))
        watch()
        reload()
    }

    func game(id: String) -> Game? { games.first { $0.id == id.uppercased() } }

    func reload() {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let found = items.filter { $0.pathExtension == "app" }.compactMap(Game.init(bundleURL:))
        let sorted = found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if sorted != games { games = sorted; onChange?(sorted) }
    }

    private func watch() {
        source?.cancel()
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in
            // a build writes many files; settle before rescanning
            self?.pending?.cancel()
            let item = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.reload() } }
            self?.pending = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }
}
