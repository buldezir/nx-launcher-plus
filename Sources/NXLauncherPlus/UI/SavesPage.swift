import AppKit
import SwiftUI

extension Notification.Name {
    /// Opens a game's Saves on the big screen (object: the game's ID), e.g. from its settings.
    static let showGameSaves = Notification.Name("nxl.showGameSaves")
}

/// A game's saves on the big screen: every place one of its builds keeps a save (nxnative's and MacNativeGames', on
/// this Mac and in iCloud) and the backups, with what each holds and which hold the same save. A on a place shows it
/// and where it can be copied; a copy keeps what it replaces in Backups first.
@MainActor
@Observable
final class GameSavesPage: BigSettingsPage {
    let game: Game
    @ObservationIgnored private let library: GameLibrary
    @ObservationIgnored private let runner: GameRunner
    @ObservationIgnored private let defaults: GameDefaults

    private enum Screen: Equatable {
        case list
        case place(String)
        case confirm(from: String, to: String)
    }

    private var screen = Screen.list
    private var places: SavePlaces?
    private var infos: [String: SaveInfo] = [:]
    private var builds: [Game] = []
    private var busy: String?
    private var result: (done: Bool, text: String)?
    @ObservationIgnored private var focusRequest: String?

    init(game: Game, library: GameLibrary, runner: GameRunner, defaults: GameDefaults) {
        self.game = game
        self.library = library
        self.runner = runner
        self.defaults = defaults
        scan()
    }

    var title: String { game.name }
    var subtitle: String {
        switch screen {
        case .list: "Saves"
        case .place(let id): "Saves › \(name(id))"
        case .confirm: "Saves › Copy"
        }
    }
    var icon: NSImage { GameIcons.icon(for: game) }
    var backTitle: String { screen == .list ? "Done" : "Back" }
    var note: String {
        guard case .confirm(let from, let to) = screen, let places, let s = places.spot(from), let t = places.spot(to) else { return "" }
        return blocker(from: s, to: t) ?? effect(of: s, on: t, places)
    }

    func back() -> Bool {
        switch screen {
        case .list: return false
        case .place(let id): screen = .list; focusRequest = id
        case .confirm(let from, let to): screen = .place(from); focusRequest = "to.\(to)"
        }
        return true
    }

    func takeFocus() -> String? { defer { focusRequest = nil }; return focusRequest }

    // MARK: Looking

    private func context() -> SaveContext {
        builds = [game] + (library.otherCopies[game.id] ?? []).compactMap { Game(bundleURL: $0) }
        let sync: String? = switch defaults.cloudMode(for: game) {
        case .on(let folder): folder
        case .off: nil
        case .untouched: GameDefaults.gameCloudFolder(game)
        }
        return SaveContext(titleID: game.id, builds: builds, libraries: library.folders.filter { library.isAvailable($0) },
                           cloudFolder: sync ?? (defaults.cloudFolder.isEmpty ? nil : defaults.cloudFolder),
                           syncFolder: sync, backups: SaveBackups.root)
    }

    /// Finds the places, then what each holds: at once where the files are here, then once iCloud has brought the
    /// rest (it may take a while for a save another device wrote).
    private func scan() {
        let c = context()
        Task {
            let found = await Task.detached(priority: .userInitiated) { () -> (SavePlaces, [String: SaveInfo]) in
                let p = SavePlaces.discover(c)
                return (p, Dictionary(uniqueKeysWithValues: p.spots.map { ($0.id, SaveStore.info($0, wait: 0)) }))
            }.value
            places = found.0
            infos = found.1
            let waiting = found.0.spots.filter { infos[$0.id]?.problem == .downloading }
            guard !waiting.isEmpty else { return }
            let more = await Task.detached(priority: .utility) {
                Dictionary(uniqueKeysWithValues: waiting.map { ($0.id, SaveStore.info($0, wait: 30)) })
            }.value
            infos.merge(more) { _, new in new }
        }
    }

    // MARK: Rows

    var rows: [BigRow] {
        guard let places else {
            return [BigRow(id: "looking", section: "Saves", title: "Looking for \(game.name)'s saves…", enabled: false)]
        }
        switch screen {
        case .list: return listRows(places)
        case .place(let id): return places.spot(id).map { placeRows($0, places) } ?? listRows(places)
        case .confirm(let from, let to):
            guard let s = places.spot(from), let t = places.spot(to) else { return listRows(places) }
            return confirmRows(s, t, places)
        }
    }

    private func listRows(_ places: SavePlaces) -> [BigRow] {
        var r: [BigRow] = []
        if let busy {
            r.append(BigRow(id: "busy", section: "Saves", title: busy, value: "Copying…", enabled: false))
        } else if let result {
            r.append(BigRow(id: "result", section: "Saves", title: result.done ? "Copied" : "Not copied",
                            value: result.done ? "Done" : "", detail: result.text, marked: !result.done))
        }
        for s in places.spots where !s.isBackup {
            r.append(BigRow(id: s.id, section: "Where the saves are", title: name(s), value: value(s), detail: about(s, places),
                            marked: places.played.contains(s.id), action: { [unowned self] in open(s) }))
        }
        if places.spots.allSatisfy(\.isBackup) {
            r.append(BigRow(id: "none", section: "Where the saves are", title: "No place for saves",
                            detail: "Neither engine's build of \(game.name) is in a library folder that is there now, and no save of it was found.",
                            enabled: false))
        }
        for s in places.spots where s.isBackup {
            r.append(BigRow(id: s.id, section: "Backups", title: name(s), value: value(s), detail: about(s, places),
                            action: { [unowned self] in open(s) }))
        }
        return r
    }

    private func placeRows(_ s: SaveSpot, _ places: SavePlaces) -> [BigRow] {
        let info = infos[s.id]
        var r = [BigRow(id: "about", section: name(s), title: info?.saved.map { "Saved \(Self.when($0))" } ?? status(info),
                        value: info.map(Self.size) ?? "", detail: about(s, places), enabled: info?.hasSave == true)]
        for t in places.spots where !t.isBackup && t.id != s.id {
            let why = blocker(from: s, to: t)
            r.append(BigRow(id: "to.\(t.id)", section: "Copy this save to", title: name(t), value: value(t),
                            detail: why ?? effect(of: s, on: t, places), enabled: why == nil,
                            action: { [unowned self] in
                                screen = .confirm(from: s.id, to: t.id); focusRequest = "cancel"
                            }))
        }
        if let url = s.location ?? s.parentFolder {
            r.append(BigRow(id: "finder", section: "More", title: "Show in Finder", detail: PathDisplay.display(url.path),
                            action: { Self.reveal(url) }))
        }
        return r
    }

    private func confirmRows(_ s: SaveSpot, _ t: SaveSpot, _ places: SavePlaces) -> [BigRow] {
        let replaces = infos[t.id]?.isEmpty == false || infos[t.id]?.problem != nil
        let why = blocker(from: s, to: t)
        return [
            BigRow(id: "copy", section: "\(name(s)) → \(name(t))",
                   title: replaces ? "Replace the save in \(name(t))" : "Copy to \(name(t))",
                   detail: why ?? effect(of: s, on: t, places), enabled: why == nil,
                   action: { [unowned self] in copy(s, to: t, places) }),
            BigRow(id: "cancel", section: "\(name(s)) → \(name(t))", title: "Cancel",
                   action: { [unowned self] in screen = .place(s.id); focusRequest = "to.\(t.id)" }),
        ]
    }

    private func open(_ s: SaveSpot) {
        screen = .place(s.id)
        result = nil
        focusRequest = places?.spots.first { !$0.isBackup && $0.id != s.id && blocker(from: s, to: $0) == nil }.map { "to.\($0.id)" }
            ?? "about"
    }

    // MARK: Copying

    /// Why a copy cannot be made now, or nil.
    private func blocker(from s: SaveSpot, to t: SaveSpot) -> String? {
        if busy != nil { return "A copy is still being made." }
        if running { return "Quit \(game.name) first: it keeps its save open while it runs." }
        guard let si = infos[s.id], let ti = infos[t.id] else { return "Still looking at what each place holds." }
        switch si.problem {
        case .downloading?: return "iCloud is still downloading this save. Try again in a moment."
        case .unreadable(let e)?: return "This save cannot be read: \(e)"
        case nil: break
        }
        if si.isEmpty { return "There is no save here to copy." }
        if ti.problem == .downloading { return "iCloud is still downloading the save there. Try again in a moment." }
        if ti.hash == si.hash && places?.syncedTo[t.id] == nil { return "It already holds this save." }
        return nil
    }

    private var running: Bool {
        _ = runner.appsChanged
        return builds.contains { runner.isRunning($0) } || runner.starting[game.id] != nil
    }

    /// What a copy from `s` to `t` does.
    private func effect(of s: SaveSpot, on t: SaveSpot, _ places: SavePlaces) -> String {
        var parts: [String] = []
        let ti = infos[t.id]
        if let saved = ti?.saved, ti?.hasSave == true {
            parts.append("Replaces its save from \(Self.when(saved)), which is kept in Backups first.")
        } else if case .unreadable? = ti?.problem {
            parts.append("Replaces what is there, which cannot be read; it is kept in Backups first.")
        } else {
            parts.append("It has no save yet.")
        }
        if let synced = places.syncedTo[t.id] {
            parts.append("\(game.name) syncs through \(name(synced)), so the save goes there too: every device gets it.")
        } else if t.isCloud {
            parts.append(places.syncedTo.values.contains(t.id)
                ? "Builds that sync through it, here and on other devices, take this save at their next start."
                : "No build here syncs through it now.")
        }
        if let i = infos[s.id], let saved = i.saved {
            parts.insert("The save from \(Self.when(saved)) (\(Self.size(i))).", at: 0)
        }
        return parts.joined(separator: " ")
    }

    private func copy(_ s: SaveSpot, to t: SaveSpot, _ places: SavePlaces) {
        guard blocker(from: s, to: t) == nil else { return }
        let names = Dictionary(uniqueKeysWithValues: places.spots.map { ($0.id, name($0)) })
        busy = "Copying \(name(s)) to \(name(t))"
        result = nil
        screen = .list
        focusRequest = "busy"
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                Result { try SaveCopier.copy(from: s, to: t, places: places, names: names) }
            }.value
            busy = nil
            switch outcome {
            case .success(let note):
                result = (true, note)
                log.info("\(self.game.name, privacy: .public) saves: \(note, privacy: .public)")
            case .failure(let error):
                result = (false, error.localizedDescription)
                log.error("\(self.game.name, privacy: .public) saves: copying \(s.id, privacy: .public) to \(t.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
            scan()
        }
    }

    // MARK: Words

    private func name(_ id: String) -> String { places?.spot(id).map(name) ?? id }

    private func name(_ s: SaveSpot) -> String {
        let nxFolders = places?.spots.filter { if case .nxnative = $0.kind { true } else { false } }.count ?? 0
        switch s.kind {
        case .nxnative(let library):
            return nxFolders > 1 ? "nxnative · \(PathDisplay.display(library.path))" : "nxnative · This Mac"
        case .nxnativeCloud(let folder):
            return "nxnative · \(Self.cloudName(folder))"
        case .macNative:
            // a DM_SAVE build plays elsewhere: this is an earlier build's
            return builds.contains { $0.mng?.fixedSaveFolder != nil } && !builds.contains { $0.mng?.syncsSaves == true }
                ? "MacNativeGames · Profile" : "MacNativeGames · This Mac"
        case .macNativeFixed:
            return "MacNativeGames · This Mac"
        case .macNativeCloud(let folder, _, _):
            return "MacNativeGames · \(Self.cloudName(folder))"
        case .backup(let folder, let nxnative):
            let made = SaveBackups.date(of: folder).map(Self.when) ?? folder.lastPathComponent
            return nxnative ? "nxnative's backup · \(made)" : "Backup · \(made)"
        }
    }

    private static func cloudName(_ folder: String) -> String {
        folder.hasPrefix(GameDefaults.iCloudDrive.path) ? "iCloud" : "Sync Folder"
    }

    private func value(_ s: SaveSpot) -> String {
        guard let i = infos[s.id] else { return "…" }
        if let saved = i.saved, i.hasSave { return Self.when(saved) }
        return status(i)
    }

    private func status(_ i: SaveInfo?) -> String {
        switch i?.problem {
        case .downloading?: "Downloading…"
        case .unreadable?: "Cannot be read"
        case nil: i == nil ? "…" : "No save"
        }
    }

    /// A place's line: what it holds, where it is, the places with the same save, who plays it.
    private func about(_ s: SaveSpot, _ places: SavePlaces) -> String {
        var parts: [String] = []
        let i = infos[s.id]
        if let i, i.hasSave { parts.append("\(i.files) files, \(Self.size(i)).") }
        if case .unreadable(let e)? = i?.problem { parts.append("It cannot be read: \(e)") }
        if let hash = i?.hash, i?.hasSave == true {
            let same = places.spots.filter { $0.id != s.id && infos[$0.id]?.hash == hash && infos[$0.id]?.hasSave == true }
            if !same.isEmpty { parts.append("Same save as \(same.map(name).formatted(.list(type: .and))).") }
        }
        switch s.kind {
        case .nxnative:
            if places.played.contains(s.id) { parts.append("The nxnative build in this folder plays it.") }
            else { parts.append("No nxnative build of the game is in this folder now.") }
        case .macNative:
            parts.append(places.played.contains(s.id) ? "The MacNativeGames build plays it."
                         : "An earlier MacNativeGames build played it; this one keeps its save elsewhere.")
        case .macNativeFixed:
            parts.append("The MacNativeGames build plays it: NX2Apple set this folder in the app, and the game does not sync it.")
        case .nxnativeCloud, .macNativeCloud:
            if places.syncedTo.values.contains(s.id) { parts.append("Cloud saves are on: the build here syncs through it.") }
            else if case .macNativeCloud = s.kind, builds.contains(where: { $0.mng?.fixedSaveFolder != nil }) {
                parts.append("The MacNativeGames build here does not sync: it keeps its save on this Mac.")
            } else { parts.append("No build here syncs through it now.") }
        case .backup(let folder, let nxnative):
            if nxnative {
                let why = String(folder.lastPathComponent.dropFirst(19)).trimmingCharacters(in: .whitespaces)
                parts.append("nxnative kept this save\(why.isEmpty ? "" : " (\(why))") in \(PathDisplay.display(folder.deletingLastPathComponent().path)).")
            } else {
                let about = SaveBackups.about(folder)
                parts.append("What \(about.place ?? "a place") held before a copy replaced it.")
            }
        }
        if let path = s.location?.path { parts.append(PathDisplay.display(path)) }
        return parts.joined(separator: " ")
    }

    private static func when(_ d: Date) -> String { d.formatted(date: .abbreviated, time: .shortened) }
    private static func size(_ i: SaveInfo) -> String { ByteCountFormatter.string(fromByteCount: i.bytes, countStyle: .file) }

    private static func reveal(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        else { NSWorkspace.shared.open(url.deletingLastPathComponent()) }
    }
}

private extension SaveSpot {
    /// Where a place without a user yet would be made.
    var parentFolder: URL? {
        switch kind {
        case .macNative(let profile, _): profile
        case .macNativeCloud(let folder, let game, _): SaveSpot.syncedUsers(folder: folder, game: game)
        default: nil
        }
    }
}
