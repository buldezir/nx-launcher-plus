import AppKit
import SwiftUI

// MARK: - Game

/// A game's settings: its cloud saves choice and its launch options (dm/launcher.json), saved where nxnative reads
/// them (`launcher.<VAR>` in its domain) on top of the shared defaults. A MacNativeGames game: its language, and the
/// main rows of its own settings panel (key 1), written to the files that panel keeps.
@MainActor
final class GameSettingsPage: BigSettingsPage {
    let game: Game
    let settings: [GameSetting]
    private let store: GameSettingsStore
    private let defaults: GameDefaults
    private(set) var saved: [String: String] = [:]
    private(set) var showAdvanced = false

    init(game: Game, defaults: GameDefaults) {
        self.game = game
        self.defaults = defaults
        settings = GameSetting.load(for: game)
        store = GameSettingsStore(game: game)
        reload()
        showAdvanced = settings.contains { !$0.basic && saved[$0.env] != nil }
    }

    var title: String { game.name }
    var subtitle: String { "Settings" }
    var icon: NSImage { GameIcons.icon(for: game) }

    var rows: [BigRow] {
        var r: [BigRow] = [cloudRow, BigRow(id: "saves", section: "Saves", title: "Saves",
                                            detail: "Where this game's saves are, nxnative's and MacNativeGames', on this Mac and in iCloud, and copies between them.",
                                            action: { [game] in NotificationCenter.default.post(name: .showGameSaves, object: game.id) })]
        r += settings.filter { $0.basic || showAdvanced }.map(settingRow)
        if settings.contains(where: { !$0.basic }) {
            r.append(BigSettingsModel.toggle("advanced", section: "More", title: "Advanced settings", on: showAdvanced) { [unowned self] in
                showAdvanced = $0
            })
        }
        if game.mng != nil, settings.contains(where: { if case .file = $0.storage { true } else { false } }) {
            r.append(BigRow(id: "panel", section: "More", title: "In the game: Settings (key 1)",
                            detail: "These are the game's own settings, also in its settings panel (key 1, or L3 + R3 on a controller), which has more. A change made here applies from the game's next start."))
        }
        if !saved.isEmpty {
            r.append(BigRow(id: "useDefaults", section: "More", title: "Use defaults for every setting",
                            detail: "Removes this game's own choices: everything follows Settings › Game Defaults.",
                            action: { [unowned self] in store.resetAll(settings); defaults.applyFollowed(to: game); reload() }))
        }
        return r
    }

    func current(_ s: GameSetting) -> String { saved[s.env] ?? defaults.inherited(s) }

    func enabled(_ s: GameSetting) -> Bool {
        guard let needs = s.needs, let other = settings.first(where: { $0.env == needs.env }) else { return true }
        return current(other) == needs.value
    }

    private var cloudRow: BigRow {
        let choice = defaults.cloudChoice(for: game)
        return BigSettingsModel.choice(
            "cloud", section: "Saves", title: "Cloud saves", detail: cloudStatus,
            options: [(GameDefaults.CloudChoice.shared, "Default (\(defaults.cloudEnabled ? "On" : "Off"))"),
                      (.on, "On"), (.off, "Off")],
            current: choice, marked: choice != .shared,
            reset: choice == .shared ? nil : { [unowned self] in defaults.setCloudChoice(.shared, for: game) }
        ) { [unowned self] in defaults.setCloudChoice($0, for: game) }
    }

    private var cloudStatus: String {
        if let fixed = game.mng?.fixedSaveFolder {
            return "This build keeps its save in \(PathDisplay.display(fixed.path)), set in the app by NX2Apple, and does not sync it. Saves copies it to iCloud and back."
        }
        switch defaults.cloudMode(for: game) {
        case .on(let folder):
            let file = GameDefaults.cloudSaveFile(folder: folder, game: game)
            let date = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
            var when = date.map { "Cloud save from \($0.formatted(date: .abbreviated, time: .shortened))." } ?? "No save in the cloud yet."
            if game.mng != nil, date != nil, file.hasSuffix(".dmsync") { when += " The next start moves this save from the nxnative build." }
            if date != nil, CloudSaveDownloader.isInCloudOnly(URL(fileURLWithPath: file)) { when += " Downloading from iCloud…" }
            return "Synced through \(PathDisplay.display(folder)). \(when)"
        case .off: return "Saves stay on this Mac."
        case .untouched:
            return GameDefaults.gameCloudFolder(game).map { "The game's own setting syncs through \(PathDisplay.display($0))." }
                ?? "Saves stay on this Mac."
        }
    }

    private func settingRow(_ s: GameSetting) -> BigRow {
        let own = saved[s.env] != nil
        var detail: [String] = s.note.isEmpty ? [] : [s.note]
        if !enabled(s), let needs = s.needs, let other = settings.first(where: { $0.env == needs.env }) {
            detail.append("Needs \(other.label): \(SettingControl.label(other, needs.value)).")
        } else if own {
            if saved[s.env] == MacNativeGame.autoResolution, let last = store.fileValue(s) {
                detail.append("Last start: \(SettingControl.label(s, last)).")
            }
            detail.append("This game's own choice. Default: \(SettingControl.label(s, defaults.inherited(s))).")
        } else if defaults.followedValue(s) != nil {
            detail.append("From Game Defaults.")
        }
        var row = SettingRows.row(s, id: s.env, section: s.section, value: current(s), allowGameDefault: false) { [unowned self] v in
            if let v { set(s, v) }
        }
        row.detail = detail.joined(separator: " ")
        row.marked = own
        row.enabled = enabled(s)
        row.reset = own ? { [unowned self] in store.clear(s); defaults.applyFollowed(to: game); reload() } : nil
        return row
    }

    private func set(_ s: GameSetting, _ v: String) {
        let inherited = defaults.inherited(s)
        if case .file = s.storage {
            // a settings file says every choice; the shared default it follows stays the launcher's to keep
            if let shared = defaults.followedValue(s), s.same(v, shared) {
                store.clear(s); store.follow(s, wanted: shared); saved[s.env] = nil
            } else {
                store.set(v, for: s, inherited: inherited); saved[s.env] = v
            }
            return
        }
        store.set(v, for: s, inherited: inherited)
        saved[s.env] = s.same(v, inherited) ? nil : v
    }

    private func reload() {
        saved = Dictionary(uniqueKeysWithValues: settings.compactMap { s in store.savedValue(for: s).map { (s.env, $0) } })
    }
}

/// Rows for a launch option: its options, its switch, or its slider stepped one step at a time. With
/// `allowGameDefault`, "Game default" (nil) comes first.
@MainActor
enum SettingRows {
    static func row(_ s: GameSetting, id: String, section: String, value: String?, allowGameDefault: Bool,
                    set: @escaping (String?) -> Void) -> BigRow {
        var options: [(String?, String)] = allowGameDefault ? [(nil, "Game default")] : []
        switch s.kind {
        case .choice(let list):
            options += list.map { (Optional($0.value), $0.label) }
        case .toggle(let on, let off):
            options += [(Optional(off), "Off"), (Optional(on), "On")]
        case .range(let lo, let hi, let st):
            return BigRow(id: id, section: section, title: s.label, value: value ?? "Game default", detail: s.note,
                          step: { d, wrap in
                              let x = value.flatMap(Double.init)
                              var y = (x ?? Double(s.defaultValue) ?? lo) + (x == nil ? 0 : Double(d) * st)
                              if y > hi + 1e-9 { if wrap { set(allowGameDefault ? nil : SettingControl.format(lo, step: st)); return }; y = hi }
                              if y < lo - 1e-9 { if allowGameDefault { set(nil); return }; y = lo }
                              set(SettingControl.format(y, step: st))
                          })
        }
        let current = options.firstIndex { $0.0 == value }.map { options[$0].0 } ?? (allowGameDefault ? nil : options.first?.0 ?? nil)
        return BigSettingsModel.choice(id, section: section, title: s.label, detail: s.note, options: options, current: current, set: set)
    }
}

// MARK: - App

/// NX Launcher+'s own settings for the big screen: library, exit combos, cloud saves, game defaults, streaming.
@MainActor
final class AppSettingsPage: BigSettingsPage {
    private let model: AppModel
    private let openSettingsWindow: () -> Void

    init(model: AppModel, openSettingsWindow: @escaping () -> Void) {
        self.model = model
        self.openSettingsWindow = openSettingsWindow
    }

    var title: String { "Settings" }
    var subtitle: String { "NX Launcher+" }
    var icon: NSImage { NSApp.applicationIconImage }

    var rows: [BigRow] { library + exit + controllers + cloud + gameDefaults + streaming + more }

    private var library: [BigRow] {
        let section = "Library"
        let d = UserDefaults.standard
        var r: [BigRow] = []
        let window = LibraryWindow.find()
        if !model.server.launcherStreaming, let window {
            r.append(BigSettingsModel.toggle("fullscreen", section: section, title: "Full screen",
                                             on: window.styleMask.contains(.fullScreen)) { _ in window.toggleFullScreen(nil) })
        }
        r.append(BigSettingsModel.toggle("startFullScreen", section: section, title: "Open in full screen",
                                         on: d.bool(forKey: "ui.startFullScreen")) { d.set($0, forKey: "ui.startFullScreen") })
        let library = model.library
        for folder in library.folders {
            let count = library.counts[folder.path]
            r.append(BigRow(id: "folder.\(folder.path)", section: section, title: PathDisplay.display(folder.path),
                            value: count.map { $0 == 1 ? "1 game" : "\($0) games" } ?? "Not connected",
                            detail: "A game in more than one folder shows once: its newest version, else the one in the folder listed first. Remove or reorder folders in the Settings window."))
        }
        r.append(BigRow(id: "addFolder", section: section, title: "Add library folder",
                        detail: "Another folder NX2Apple builds Mac games into, on this Mac or another drive. Choosing a folder needs the mouse.",
                        action: { [model] in model.addLibraryFolders() }))
        return r
    }

    private var exit: [BigRow] {
        let section = "In-Game Menu"
        let exits = model.exits
        return [
            BigSettingsModel.choice("overlayTrigger", section: section, title: "Open with",
                                    detail: ExitCombos.triggerNote,
                                    options: OverlayTrigger.allCases.map { ($0, $0.title) }, current: exits.trigger) { exits.trigger = $0 },
            BigSettingsModel.choice("exitKeyboard", section: section, title: "Keyboard shortcut to quit",
                                    detail: "Quits the game in front, here or from a streaming client's keyboard.",
                                    options: KeyboardExitCombo.allCases.map { ($0, $0.title) }, current: exits.keyboard) { exits.keyboard = $0 },
        ]
    }

    private var controllers: [BigRow] {
        let section = "Controllers"
        let c = model.controllers
        var r = [BigSettingsModel.choice("controllerBackend", section: section, title: "Read controllers with", detail: c.backendNote,
                                         options: ControllerBackend.allCases.map { ($0, $0.title) }, current: c.backend) { c.backend = $0 },
                 BigSettingsModel.toggle("swapFaceButtons", section: section, title: "Swap A/B and X/Y in games",
                                         detail: LocalControllers.swapNote, on: c.swapFaceButtons) { c.swapFaceButtons = $0 }]
        if c.backend != .system {
            r.append(BigSettingsModel.toggle("bridgeOutside", section: section, title: "Also in games opened elsewhere",
                                             detail: LocalControllers.bridgeNote, on: c.bridgeOutside) { c.bridgeOutside = $0 })
        }
        r += c.connected.map { BigRow(id: "pad.\($0.id)", section: section, title: $0.name, value: $0.statusValue, detail: $0.summary) }
        return r
    }

    private var cloud: [BigRow] {
        let section = "Cloud Saves"
        let defaults = model.defaults
        return [
            BigSettingsModel.toggle("cloudEnabled", section: section, title: "Sync saves through iCloud Drive",
                                    detail: "Each game's save goes to the folder after it saves; the newest comes back when the game starts. Games can turn it on or off for themselves.",
                                    on: defaults.cloudEnabled) { defaults.cloudEnabled = $0 },
            BigRow(id: "cloudFolder", section: section, title: "Folder",
                   value: defaults.cloudFolder.isEmpty ? "Chosen when turned on" : PathDisplay.display(defaults.cloudFolder),
                   detail: "Pick the folder the NX2Apple iPhone app uses to share saves with it. Choosing a folder needs the mouse.",
                   action: { [model] in model.chooseCloudFolder() }),
        ]
    }

    private var gameDefaults: [BigRow] {
        let section = "Game Defaults"
        let defaults = model.defaults
        let catalog = GameDefaults.catalog(model.library.games)
        var r = catalog.map { s in
            var row = SettingRows.row(s, id: "default." + s.env, section: section, value: defaults.value(s.env), allowGameDefault: true) {
                defaults.set($0, for: s.env)
            }
            row.marked = defaults.value(s.env) != nil
            row.reset = row.marked ? { defaults.set(nil, for: s.env) } : nil
            if row.detail.isEmpty { row.detail = "For every game without a choice of its own." }
            return row
        }
        r.append(BigSettingsModel.toggle("snapshotsOff", section: section, title: "Present snapshots off",
                                         detail: GameDefaults.snapshotsNote, on: defaults.snapshotsOff) { defaults.snapshotsOff = $0 })
        if defaults.hasValues(in: catalog) {
            r.append(BigRow(id: "defaultsReset", section: section, title: "Reset game defaults",
                            detail: "Every game uses its own tested defaults again.", action: { defaults.resetLaunchOptions() }))
        }
        return r
    }

    private var streaming: [BigRow] {
        let section = "Streaming"
        let server = model.server, config = server.config
        var r = [BigSettingsModel.toggle("streamEnabled", section: section, title: "LAN streaming",
                                         detail: "Moonlight and Nightjar on your network can pair with this Mac and play.",
                                         on: server.enabled) { server.setEnabled($0) }]
        guard server.enabled else { return r }
        if server.launcherStreaming {
            r.append(BigRow(id: "endStream", section: section, title: "End stream",
                            detail: "Disconnects the client. A game started from the stream keeps running.",
                            action: { server.endLauncherStream() }))
        }
        r += [
            BigSettingsModel.choice("codec", section: section, title: "Video codec", options: [(true, "HEVC"), (false, "H.264")],
                                    current: config.preferHEVC) { config.preferHEVC = $0 },
            BigSettingsModel.choice("bitrate", section: section, title: "Bitrate cap",
                                    options: [10_000, 20_000, 40_000, 60_000, 80_000, 150_000].map { ($0, "\($0 / 1000) Mbps") },
                                    current: config.maxBitrateKbps) { config.maxBitrateKbps = $0 },
            BigSettingsModel.toggle("virtualDisplay", section: section, title: "Play streamed games on their own display",
                                    detail: "A game started from a stream plays on a virtual display the client's size; the Mac's screen and its apps stay as they are.",
                                    on: config.virtualDisplay) { config.virtualDisplay = $0 },
            BigSettingsModel.toggle("fullscreenGames", section: section, title: "Streamed games in full screen",
                                    on: config.fullscreenGames) { config.fullscreenGames = $0 },
            BigSettingsModel.toggle("offerLauncher", section: section, title: "Offer the launcher as an app",
                                    on: config.offerLauncher) { config.offerLauncher = $0 },
            BigSettingsModel.toggle("offerDesktop", section: section, title: "Offer the desktop as an app",
                                    on: config.offerDesktop) { config.offerDesktop = $0 },
            BigRow(id: "paired", section: section, title: "Paired devices",
                   value: server.pairedClients.isEmpty ? "None" : server.pairedClients.map(\.name).joined(separator: ", "),
                   detail: "Pair from the device: add this Mac in Moonlight or Nightjar and enter the PIN it shows here."),
        ]
        return r
    }

    private var more: [BigRow] {
        [BigRow(id: "window", section: "More", title: "Settings window",
                detail: "All settings in a regular window, for the mouse and keyboard.",
                action: { [openSettingsWindow] in openSettingsWindow() })]
    }
}
