import Foundation
import Observation

/// Settings shared by every game: launch options that apply to a game unless it has its own saved choice, and cloud saves.
///
/// Launch options go into the environment when NX Launcher+ starts a game. nxnative takes a variable that is already set
/// over the game's saved choices (dm/mac/launcher.c), so a shared value is passed only for a setting the game has no
/// saved choice for, and only when that game's launcher.json offers the value.
///
/// Cloud saves use nxnative's own save sync: the folder goes into `cloudSaves.folder` in the game's preferences domain
/// (what NX2Apple's settings window writes, so a start from Finder syncs too) and into `DM_SAVE_SYNC` at launch. The
/// save is `<folder>/<TITLE ID>/save.dmsync`, the same file the NX2Apple iPhone app syncs.
///
/// A MacNativeGames game syncs through the same folder with its own save sync: `TOTK_CLOUD_SAVE_FOLDER` at launch (and
/// in `org.macnativegames.save-sync`, its Save Sync menu's choice, while any such game syncs), its saves in
/// `<folder>/<game name>/Users/<user>/Saves/current`. MacNativeSaves moves the old `save.dmsync` there.
@Observable
@MainActor
final class GameDefaults {
    // MARK: Launch options

    /// ENV → value. A missing key means each game's own default.
    private(set) var values: [String: String] {
        didSet {
            UserDefaults.standard.set(values, forKey: Keys.launch)
            for g in games() where g.mng != nil { applyFollowed(to: g) }
        }
    }

    func value(_ env: String) -> String? { values[env] }

    func set(_ value: String?, for env: String) { values[env] = value }

    func resetLaunchOptions() { values = [:] }

    /// Only a game's basic settings (frame rate, render scale, console mode, language, display mode, rumble) are shared.
    /// The advanced ones are tuned and tested per game (present snapshots, the encode thread, …): one value for every
    /// game overrode those choices, and Tears of the Kingdom with Breath of the Wild's present snapshots and the encode
    /// thread on fell from 60 to 20 fps. A shared value saved for one of them earlier is ignored. A MacNativeGames game's
    /// language (DM_LANG's codes, passed as TOTK_LANG) and display mode follow the shared ones, and so do the settings
    /// files that say the same as a shared setting (GameSetting.follows: frame rate, rumble, console mode), written by
    /// NX Launcher+ while the game has no choice of its own (applyFollowed).
    static func shares(_ s: GameSetting) -> Bool { s.basic && s.launchVariable != nil }

    /// Starts games with present snapshots off even when their tested default turns them on. Profiles turn them on
    /// after tests on an iPhone (Breath of the Wild: 60 fps there, 30 without), but on a Mac in fullscreen the frame
    /// step then reads frames costing a fifth of a vsync as late and holds the game at 20 fps; with them off it held 60.
    /// A game's own choice still wins, so a game that needs them can have them back in its Settings.
    var snapshotsOff: Bool {
        didSet { UserDefaults.standard.set(snapshotsOff, forKey: Keys.snapshotsOff) }
    }

    static let snapshotsEnv = "DM_PRESENT_SNAP"
    static let snapshotsNote = "Some games come with present snapshots on, tested on an iPhone. On a Mac in fullscreen they can hold a game at 20–30 fps (Breath of the Wild), so games start with them off. A game's own Settings can turn them back on."

    /// A value this launcher passes in place of the game's tested default, whatever the shared values say.
    func fix(_ s: GameSetting) -> String? {
        guard snapshotsOff, s.env == Self.snapshotsEnv, !s.same(s.defaultValue, "0"), s.accepts("0") else { return nil }
        return "0"
    }

    /// What a game's setting is when it has no saved choice of its own: the shared value if the game takes it, else
    /// this launcher's fix, else the game's tested default.
    func inherited(_ s: GameSetting) -> String {
        if Self.shares(s), let v = values[s.env], s.accepts(v) { return v }
        if let v = followedValue(s) { return v }
        return fix(s) ?? s.defaultValue
    }

    /// A MacNativeGames settings file's word for the shared value it follows (nil: none set, or none it has).
    func followedValue(_ s: GameSetting) -> String? {
        guard let f = s.follows, let shared = values[f.env], let v = f.values[shared], s.accepts(v) else { return nil }
        return v
    }

    /// Writes the shared values into a MacNativeGames game's settings files that follow them, where the game has no
    /// choice of its own: it reads only its files, also when started from Finder.
    func applyFollowed(to game: Game) {
        guard let mng = game.mng, mng.totkRuntime else { return }
        let store = GameSettingsStore(game: game)
        for s in GameSetting.load(for: game) where s.follows != nil { store.follow(s, wanted: followedValue(s)) }
    }

    /// Whether any shared value is in use.
    func hasValues(in catalog: [GameSetting]) -> Bool { catalog.contains { values[$0.env] != nil } }

    /// The shared values and fixes a launch passes for `game` (settings without a saved choice of their own), and the
    /// choices only a launch passes (a MacNativeGames game's language; its default, the Mac's, passes nothing).
    func launchEnvironment(for game: Game) -> [String: String] {
        let store = GameSettingsStore(game: game)
        var env: [String: String] = [:]
        for s in GameSetting.load(for: game) {
            guard let variable = s.launchVariable else { continue }
            let own = store.savedValue(for: s)
            if case .launch = s.storage {
                let v = own ?? inherited(s)
                if !s.same(v, s.defaultValue) { env[variable] = v }
            } else if own == nil {
                if Self.shares(s), let v = values[s.env], s.accepts(v) { env[variable] = v }
                else if let v = fix(s) { env[variable] = v }
            }
        }
        return env
    }

    /// Every shared setting the library's games offer, once per variable, in first-seen order; a choice lists every
    /// game's options.
    static func catalog(_ games: [Game]) -> [GameSetting] {
        var order: [String] = []
        var merged: [String: GameSetting] = [:]
        for game in games {
            for s in GameSetting.load(for: game) {
                if let have = merged[s.env] { merged[s.env] = have.merging(s) }
                else { order.append(s.env); merged[s.env] = s }
            }
        }
        return order.compactMap { merged[$0] }.filter(shares)
    }

    // MARK: Cloud saves

    enum CloudChoice: String, CaseIterable { case shared, on, off }

    enum CloudMode: Equatable {
        case on(String)      // synced through this folder
        case off             // turned off for this game here
        case untouched       // nothing chosen here: whatever the game itself has
    }

    var cloudEnabled: Bool {
        didSet {
            if cloudEnabled { ensureCloudFolder() }
            UserDefaults.standard.set(cloudEnabled, forKey: Keys.cloudEnabled)
            cloudChanged(wasOn: oldValue, oldFolder: cloudFolder)
        }
    }

    var cloudFolder: String {
        didSet { UserDefaults.standard.set(cloudFolder, forKey: Keys.cloudFolder); cloudChanged(wasOn: cloudEnabled, oldFolder: oldValue) }
    }

    /// Title ID → on/off for games that do not follow the shared switch.
    private(set) var cloudOverrides: [String: Bool] {
        didSet { UserDefaults.standard.set(cloudOverrides, forKey: Keys.cloudOverrides) }
    }

    @ObservationIgnored private var games: () -> [Game] = { [] }

    init(games: @escaping () -> [Game] = { [] }) {
        let d = UserDefaults.standard
        values = (d.dictionary(forKey: Keys.launch) as? [String: String]) ?? [:]
        snapshotsOff = d.object(forKey: Keys.snapshotsOff) as? Bool ?? true
        cloudEnabled = d.bool(forKey: Keys.cloudEnabled)
        // empty until cloud saves are first turned on: looking into iCloud Drive asks the player for access
        cloudFolder = d.string(forKey: Keys.cloudFolder) ?? ""
        cloudOverrides = (d.dictionary(forKey: Keys.cloudOverrides) as? [String: Bool]) ?? [:]
        self.games = games
    }

    func attach(games: @escaping () -> [Game]) { self.games = games }

    func cloudChoice(for game: Game) -> CloudChoice {
        switch cloudOverrides[game.id] { case true?: .on; case false?: .off; case nil: .shared }
    }

    /// Picks the folder the first time cloud saves are turned on (an existing NX2Apple saves folder, else nxnative's).
    private func ensureCloudFolder() {
        if cloudFolder.isEmpty { cloudFolder = Self.suggestedCloudFolder() }
    }

    func setCloudChoice(_ choice: CloudChoice, for game: Game) {
        if choice == .on { ensureCloudFolder() }
        let before = cloudMode(for: game)
        switch choice {
        case .shared: cloudOverrides[game.id] = nil
        case .on: cloudOverrides[game.id] = true
        case .off: cloudOverrides[game.id] = false
        }
        apply(to: game, previous: before)
    }

    func cloudMode(for game: Game) -> CloudMode {
        switch cloudOverrides[game.id] ?? (cloudEnabled ? true : nil) {
        case true?: cloudFolder.isEmpty ? .untouched : .on(cloudFolder)
        case false?: .off
        case nil: .untouched
        }
    }

    /// `DM_SAVE_SYNC` for a launch: the folder, `0` for off, nothing when this launcher leaves it to the game.
    /// A MacNativeGames game: `TOTK_CLOUD_SAVE_FOLDER`, or `TOTK_CLOUD_SAVE_DIR=0` for off.
    func cloudEnvironment(for game: Game) -> [String: String] {
        if let mng = game.mng {
            guard mng.totkRuntime else { return [:] }
            switch cloudMode(for: game) {
            case .on(let folder): return [MacNativeGame.cloudFolderEnv: folder]
            case .off: return [MacNativeGame.cloudDirEnv: "0"]
            case .untouched: return [:]
            }
        }
        switch cloudMode(for: game) {
        case .on(let folder): return ["DM_SAVE_SYNC": folder]
        case .off: return ["DM_SAVE_SYNC": "0"]
        case .untouched: return [:]
        }
    }

    /// The game's `cloudSaves.folder` preference (nil when it has none); a MacNativeGames game's Save Sync folder.
    static func gameCloudFolder(_ game: Game, macNativeSuite: String = MacNativeGame.syncDefaultsSuite) -> String? {
        let s = game.mng != nil
            ? UserDefaults(suiteName: macNativeSuite)?.string(forKey: MacNativeGame.syncDefaultsKey)
            : UserDefaults(suiteName: game.bundleID)?.string(forKey: Keys.gamePreference)
        return s?.isEmpty == false ? s : nil
    }

    /// Where MacNativeGames games keep their Save Sync folder (a test uses a suite of its own).
    @ObservationIgnored var macNativeSuite = MacNativeGame.syncDefaultsSuite

    /// Writes the game's preference to match this launcher's choice, so a start from Finder or the Dock syncs the same way.
    /// `previous` is what this launcher chose before: a folder it set is removed when its choice becomes "untouched".
    func apply(to game: Game, previous: CloudMode? = nil) {
        if let mng = game.mng {
            if mng.totkRuntime { applyMacNativeSync(including: game, previous: previous); applyFollowed(to: game) }
            return
        }
        guard let prefs = UserDefaults(suiteName: game.bundleID) else { return }
        switch cloudMode(for: game) {
        case .on(let folder):
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            if prefs.string(forKey: Keys.gamePreference) != folder { prefs.set(folder, forKey: Keys.gamePreference) }
        case .off:
            prefs.removeObject(forKey: Keys.gamePreference)
        case .untouched:
            if case .on(let old)? = previous, prefs.string(forKey: Keys.gamePreference) == old {
                prefs.removeObject(forKey: Keys.gamePreference)
            }
        }
    }

    func applyAll() { for g in games() { apply(to: g) } }

    /// MacNativeGames games share one Save Sync folder (their menu's choice, read by a start from Finder too): this
    /// launcher's folder while any of them syncs through it here. One this launcher set goes when none does any more.
    private func applyMacNativeSync(including game: Game, previous: CloudMode?) {
        guard let suite = UserDefaults(suiteName: macNativeSuite) else { return }
        var all = games().filter { $0.mng?.totkRuntime == true }
        if !all.contains(where: { $0.id == game.id }) { all.append(game) }
        let wanted = all.lazy.compactMap { g -> String? in if case .on(let f) = self.cloudMode(for: g) { f } else { nil } }.first
        let current = suite.string(forKey: MacNativeGame.syncDefaultsKey)
        if let wanted {
            try? FileManager.default.createDirectory(atPath: wanted, withIntermediateDirectories: true)
            if current != wanted { suite.set(wanted, forKey: MacNativeGame.syncDefaultsKey) }
        } else if let current {
            var mine = [cloudFolder]
            if case .on(let old)? = previous { mine.append(old) }
            if mine.contains(current) { suite.removeObject(forKey: MacNativeGame.syncDefaultsKey) }
        }
    }

    /// The shared switch flipped or the folder moved: every game's preference follows.
    private func cloudChanged(wasOn: Bool, oldFolder: String) {
        guard !oldFolder.isEmpty || !cloudFolder.isEmpty else { return }
        for g in games() {
            let previous: CloudMode? = switch cloudOverrides[g.id] ?? (wasOn ? true : nil) {
            case true?: oldFolder.isEmpty ? nil : .on(oldFolder)
            case false?: .off
            case nil: nil
            }
            apply(to: g, previous: previous)
        }
    }

    // MARK: iCloud Drive

    static var iCloudDrive: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
    }

    static var iCloudDriveAvailable: Bool { FileManager.default.fileExists(atPath: iCloudDrive.path) }

    /// A folder in iCloud Drive that already holds NX2Apple / nxnative saves (the iPhone app's), else nxnative's own
    /// default, iCloud Drive › nxnative Saves.
    static func suggestedCloudFolder() -> String {
        let drive = iCloudDrive
        let known = ["nxnative saves", "nx2apple saves", "nx2apple", "nxnative"]
        let dirs = (try? FileManager.default.contentsOfDirectory(at: drive, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let candidates = dirs.filter { known.contains($0.lastPathComponent.lowercased()) }
            .sorted { known.firstIndex(of: $0.lastPathComponent.lowercased())! < known.firstIndex(of: $1.lastPathComponent.lowercased())! }
        if let withSaves = candidates.first(where: { holdsSaves($0) }) { return withSaves.path }
        return drive.appendingPathComponent("nxnative Saves").path
    }

    private static func holdsSaves(_ folder: URL) -> Bool {
        let subs = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return subs.contains { FileManager.default.fileExists(atPath: folder.appendingPathComponent("\($0)/save.dmsync").path) }
    }

    /// `<folder>/<TITLE ID>/save.dmsync`, or `<folder>/save.dmsync` for a folder that is already the game's own.
    /// A MacNativeGames game: its user's `sync.plist` in the folder, else the nxnative build's `save.dmsync` that its
    /// next start moves there.
    nonisolated static func cloudSaveFile(folder: String, game: Game) -> String {
        if let mng = game.mng {
            if let synced = MacNativeSaves.syncedSave(folder: folder, game: mng) { return synced.path }
            if let id = mng.titleID { return dmsyncFile(folder: folder, titleID: id) }
            return (folder as NSString).appendingPathComponent(mng.cloudName)
        }
        return dmsyncFile(folder: folder, titleID: game.id)
    }

    nonisolated static func dmsyncFile(folder: String, titleID: String) -> String {
        (folder as NSString).lastPathComponent.uppercased() == titleID
            ? folder + "/save.dmsync" : folder + "/" + titleID + "/save.dmsync"
    }

    /// The last `save sync:` line of the game's log, without its prefix (nil when the last session did not sync).
    static func lastSyncMessage(log: URL) -> String? {
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n").reversed() {
            if let r = line.range(of: "save sync: ") {
                return String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private enum Keys {
        static let launch = "defaults.launch"
        static let snapshotsOff = "defaults.snapshotsOff"
        static let cloudEnabled = "cloudSaves.enabled"
        static let cloudFolder = "cloudSaves.folder"
        static let cloudOverrides = "cloudSaves.games"
        static let gamePreference = "cloudSaves.folder"   // in the game's own domain (dm/mac/launcher.c)
    }
}
