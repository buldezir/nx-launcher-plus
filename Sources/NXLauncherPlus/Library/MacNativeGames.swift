import AppKit
import CryptoKit
import Foundation

/// A game built with MacNativeGames (github.com/ly05010419/MacNativeGames, through NX2Apple's "MacNativeGames" engine).
///
/// The app's one executable is launcher and game. Everything it keeps is under
/// `~/Library/Application Support/MacNativeGames/<executable>` (build_app.py names the executable after that folder,
/// game_version.h GAME_FOLDER): the settings panel's one-word files beside `controls.txt`, and the profile with the
/// users and their saves (`profile/save/<user id>`). Games built from the Tears of the Kingdom runtime (Tears of the
/// Kingdom, Breath of the Wild, Donkey Kong Bananza, Pokopia: `Contents/Resources/totk`) read `TOTK_*` variables.
struct MacNativeGame: Hashable, Sendable {
    let bundleID: String
    let executable: String
    let titleID: String?
    /// The game's folder in a save sync folder (game_version.h GAME_NAME): `<folder>/<cloudName>/Users/<id>/Saves/current`.
    let cloudName: String
    /// Built from the Tears of the Kingdom runtime: `TOTK_LANG`, the settings files and the save sync below apply.
    let totkRuntime: Bool
    /// Where the game keeps its shader contribution list (Info.plist MNGContributionFolder, the project folder it was
    /// built from).
    let contributionFolder: String?
    /// The folder NX2Apple built the app in (Info.plist MNGWorkFolder, `<library>/<TITLE ID>_build`), which keeps the
    /// game's resolution overlays.
    let workFolder: String?
    /// Where the game keeps its save instead of its profile: NX2Apple's shared-save builds (Info.plist MNGSharedSave) set
    /// `DM_SAVE` in the app's LSEnvironment, `<NX2Apple folder>/save/<TITLE ID>`. The game then plays as one fixed user
    /// and does not sync (its log: "external DM_SAVE mode", "[cloud-save] off: save path does not identify a user").
    let fixedSaveFolder: URL?
    /// The app's executable: launcher, runtime and settings panel in one (the game's code is in Resources/totk).
    let executableURL: URL

    static let launcherBundleID = "org.macnativegames.launcher"   // the MNG Launcher app itself, not a game

    /// The game's data folder, profile and log (games/totk/app/launcher.m).
    var dataFolder: URL { Self.root.appendingPathComponent(executable) }
    var profile: URL { dataFolder.appendingPathComponent("profile") }
    /// Whether the game's own save sync can run: not with a fixed save folder.
    var syncsSaves: Bool { totkRuntime && fixedSaveFolder == nil }
    var logFile: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/MacNativeGames/\(executable.lowercased()).log")
    }
    static var root: URL {
        rootOverride ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support/MacNativeGames")
    }
    /// Tests keep their profiles away from the player's.
    nonisolated(unsafe) static var rootOverride: URL?

    init?(bundleURL: URL, plist: [String: Any]) {
        let id = plist["CFBundleIdentifier"] as? String ?? ""
        guard (id.hasPrefix("org.macnativegames.") || plist["MNGSourceRepo"] != nil), id != Self.launcherBundleID,
              let exe = plist["CFBundleExecutable"] as? String, !exe.isEmpty,
              FileManager.default.isExecutableFile(atPath: bundleURL.appendingPathComponent("Contents/MacOS/\(exe)").path)
        else { return nil }
        bundleID = id.isEmpty ? "org.macnativegames.\(exe.lowercased())" : id
        executable = exe
        executableURL = bundleURL.appendingPathComponent("Contents/MacOS/\(exe)")
        totkRuntime = FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent("Contents/Resources/totk").path)
        titleID = Self.titleID(plist: plist, executable: exe)
        contributionFolder = plist["MNGContributionFolder"] as? String
        workFolder = plist["MNGWorkFolder"] as? String
        let dmSave = (plist["LSEnvironment"] as? [String: Any])?["DM_SAVE"] as? String
        fixedSaveFolder = dmSave.flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
        cloudName = Self.cloudNames[exe] ?? (plist["CFBundleName"] as? String) ?? exe
    }

    /// The app has no title ID of its own. NX2Apple builds it in `<library>/<TITLE ID>_build` (Info.plist MNGWorkFolder);
    /// the games of this runtime NX2Apple built with nxnative before are known by name.
    private static func titleID(plist: [String: Any], executable: String) -> String? {
        for key in ["MNGTitleID", "MNGWorkFolder"] {
            guard let value = plist[key] as? String else { continue }
            let last = (value as NSString).lastPathComponent
            let id = last.hasSuffix("_build") ? String(last.dropLast("_build".count)) : last
            if id.count == 16, id.allSatisfy(\.isHexDigit) { return id.uppercased() }
        }
        return knownTitleIDs[executable]
    }

    private static let knownTitleIDs = ["TOTK": "0100F2C0115B6000", "BotW": "01007EF00011E000"]
    /// game_version.h GAME_NAME per GAME_FOLDER (Pokopia's has no accent, unlike its app name).
    private static let cloudNames = ["TOTK": "Tears of the Kingdom", "BotW": "Breath of the Wild",
                                     "Bananza": "Donkey Kong Bananza", "Pokopia": "Pokemon Pokopia"]

    // MARK: Environment

    static let languageEnv = "TOTK_LANG"
    /// Not the game's: GameRunner takes it out of the environment and puts the window in full screen itself.
    static let fullScreenEnv = "NXL_FULLSCREEN"
    /// Not the game's: GameRunner takes it out and passes `TOTK_ASPECT` (the display's shape, a fixed ratio, or none).
    static let aspectEnv = "NXL_ASPECT"
    static let autoAspect = "auto", gameAspect = "game"
    /// Builds that take `TOTK_ASPECT`: Tears of the Kingdom's camera patch, and the builds whose settings panel has an
    /// aspect ratio of its own (graphics-aspect.txt, which `TOTK_ASPECT` overrides: Ocarina of Time, Donkey Kong Bananza).
    var hasAspectSetting: Bool {
        guard totkRuntime else { return false }
        if executable == "TOTK" || titleID == Self.knownTitleIDs["TOTK"] { return true }
        return reads("graphics-aspect.txt") && buildNames.contains("TOTK_ASPECT")
    }
    static let cloudFolderEnv = "TOTK_CLOUD_SAVE_FOLDER"   // the sync folder; the game uses <folder>/<cloudName>
    static let cloudDirEnv = "TOTK_CLOUD_SAVE_DIR"         // "0": no sync this start
    /// Where the game's own Save Sync menu keeps the folder (runtime.h RUNTIME_SAVE_SYNC_DEFAULTS), for every game.
    static let syncDefaultsSuite = "org.macnativegames.save-sync"
    static let syncDefaultsKey = "TOTK_CLOUD_SAVE_FOLDER"

    // MARK: Settings

    /// What the launcher offers for this game: the language (its build no longer has a choice of its own: it follows
    /// the Mac's, and `TOTK_LANG`), and the settings panel's (key 1) main rows, written to the same files. Only the files
    /// this build reads: each game's panel has its own rows (Ocarina of Time's resolution is its canvas, Donkey Kong
    /// Bananza's a render size; HDR is Tears of the Kingdom's). A few follow nxnative's shared defaults while the game
    /// has no choice of its own (GameSetting.follows: frame rate, rumble, console mode).
    func settings() -> [GameSetting] {
        guard totkRuntime else { return [] }
        let file = { (name: String) in GameSetting.Storage.file(name, shared: false) }
        var list = [
            GameSetting(env: "DM_LANG", kind: .choice([(Self.systemLanguage, "Mac's language")] + Self.languages),
                        section: "Game", label: "Game language",
                        note: "The game follows the Mac's language unless one is chosen here.",
                        defaultValue: Self.systemLanguage, basic: true, needs: nil, storage: .launch(Self.languageEnv)),
            // nxnative's Display mode (shared through Settings › Defaults); the build has no setting of its own, so
            // NX Launcher+ puts its window in full screen once it shows (GameRunner, through Accessibility)
            GameSetting(env: "DM_FULLSCREEN", kind: .choice([("0", "Window"), ("1", "Fullscreen")]),
                        section: "Display", label: "Display mode",
                        note: "Full screen needs Accessibility for NX Launcher+. Not for a game started from a stream.",
                        defaultValue: "0", basic: true, needs: nil, storage: .launch(Self.fullScreenEnv)),
        ]
        let auto: (value: String, label: String) = (Self.autoResolution, "Auto (fits the display)")
        if reads("graphics-canvas.txt") {
            // Ocarina of Time: the canvas and the 3D picture together (games/oot settings_game.h settings_oot_output_row)
            list.append(GameSetting(env: "graphics-canvas.txt", kind: .choice([auto,
                ("0", "720p (from 480p)"), ("1", "720p (native)"), ("2", "1080p (from 720p)"), ("3", "1080p (native)"),
                ("4", "2K (from 1080p)"), ("5", "2K (2560×1440 native)"), ("6", "4K (from 2K)"), ("7", "4K (3840×2160 native)"),
            ]), section: "Display", label: "Resolution",
               note: "The picture and the window's size. Not while the game's own \"Resolution follows the window\" is on. \(Self.autoResolutionNote)",
               defaultValue: "1", basic: true, needs: nil, storage: file("graphics-canvas.txt")))
        } else if reads("graphics-output-size.txt") {
            // Donkey Kong Bananza: the size the game draws at, any width×height (its panel's Custom); 1080p without one
            var sizes: [(value: String, label: String)] = [auto, ("1280x720", "720p"), ("1920x1080", "1080p"),
                                                           ("2560x1440", "2K (2560×1440)"), ("3840x2160", "4K (3840×2160)")]
            if let own = MacNativeSettingFiles.read(settingsFile("graphics-output-size.txt", shared: false)),
               !sizes.contains(where: { $0.value == own }), Self.isSize(own) {
                sizes.append((own, own.replacingOccurrences(of: "x", with: "×")))
            }
            list.append(GameSetting(env: "graphics-output-size.txt", kind: .choice(sizes), section: "Display",
                                    label: "Resolution",
                                    note: "The size the game draws at. Its settings panel (key 1) takes any other size too. \(Self.autoResolutionNote)",
                                    defaultValue: "1920x1080", basic: true, needs: nil, storage: file("graphics-output-size.txt")))
        } else if executable == "TOTK" || executable == "BotW" {
            list.append(GameSetting(env: "graphics-output.txt", kind: .choice([auto,
                ("4", "720p"), ("9", "720p + MetalFX upscaling"), ("0", "1080p"), ("1", "1080p + MetalFX upscaling"),
                ("2", "2K (2560×1440)"), ("3", "2K + MetalFX upscaling"), ("5", "Native 4K (3840×2160)"),
                ("10", "4K + MetalFX to 5K"),
            ]), section: "Display", label: "Resolution",
               note: "A resolution this build does not have keeps 1080p. \(Self.autoResolutionNote)", defaultValue: "0",
               basic: true, needs: nil, storage: file("graphics-output.txt")))
        }
        if reads("graphics-profile.txt") {
            // Ocarina of Time tells the game it is docked or handheld (games/oot settings_game.h settings_oot_profile_row)
            list.append(GameSetting(env: "graphics-profile.txt", kind: .choice([("0", "Docked"), ("1", "Handheld (faster)")]),
                                    section: "Display", label: "Quality profile",
                                    note: "Handheld draws less vegetation and runs faster.",
                                    defaultValue: "1", basic: true, needs: nil, storage: file("graphics-profile.txt"),
                                    follows: .init(env: "DM_OPMODE", values: ["1": "0", "0": "1"])))
        }
        if hasAspectSetting {
            // the build reads TOTK_ASPECT at start; its panel offers these four. "Auto" is NX Launcher+'s: the one
            // closest to the display the game opens on (GameRunner), so moving to a TV of another shape follows it
            list.append(GameSetting(env: "TOTK_ASPECT", kind: .choice([
                (Self.autoAspect, "Auto (closest to the display)"), ("16:9", "16:9"), ("16:10", "16:10"), ("21:9", "21:9"),
                ("32:9", "32:9"), (Self.gameAspect, "The game's own choice"),
            ]), section: "Display", label: "Aspect ratio",
               note: "Auto picks the one closest to the display the game starts on (a streaming client's picture when streamed). The game's own choice is the one its settings panel saved.",
               defaultValue: Self.autoAspect, basic: true, needs: nil, storage: .launch(Self.aspectEnv)))
        }
        list += [
            GameSetting(env: "graphics-frame.txt", kind: .choice([
                ("off", "Off"), ("lock-30", "30 fps"), ("lock-40", "40 fps"), ("lock-60", "60 fps"), ("lock-72", "72 fps"),
                ("lock-90", "90 fps"), ("lock-120", "120 fps"), ("interp-1", "30+30 interpolated"),
                ("interp-2", "40+40 interpolated"), ("interp-3", "50+50 interpolated"), ("interp-5", "60+60 interpolated"),
                ("interp-4", "Unlimited, interpolated"),
            ]), section: "Display", label: "Frame lock",
               note: "A fixed frame rate, or MetalFX frame interpolation (a frame made between each two).",
               defaultValue: frameDefault, basic: true, needs: nil, storage: file("graphics-frame.txt"),
               follows: .init(env: "DM_FPS_TARGET", values: ["30": "lock-30", "60": "lock-60"])),
            GameSetting(env: "graphics-overlay.txt", kind: .choice([
                ("0", "Off"), ("4", "Bare FPS"), ("2", "FPS + playtime"), ("1", "All"), ("3", "FPS and frame debug info"),
            ]), section: "Display", label: "Overlay", note: "The FPS graph is a switch of its own, below.", defaultValue: "1",
               basic: true, needs: nil, storage: file("graphics-overlay.txt")),
            // its own switch in every build (hud_box.h: the graph shows whatever the overlay, Off and Bare FPS too)
            GameSetting(env: "fps-graph.txt", kind: .toggle(on: "on", off: "off"), section: "Display", label: "FPS graph",
                        note: "Shown with every overlay, Off and Bare FPS too. One switch for every MacNativeGames game.",
                        defaultValue: "on", basic: true, needs: nil, storage: .file("fps-graph.txt", shared: true)),
            GameSetting(env: "hdr.txt", kind: .choice([("off", "Off"), ("on", "On"), ("auto", "Auto (HDR screens)")]),
                        section: "Display", label: "HDR", note: "", defaultValue: "off",
                        basic: false, needs: nil, storage: file("hdr.txt")),
            GameSetting(env: "controller-type.txt", kind: .choice([
                ("auto", "Auto"), ("xbox", "Xbox"), ("playstation", "PlayStation"), ("switch", "Switch"),
            ]), section: "Controls", label: "Controller type",
               note: "Xbox and PlayStation map the face buttons by position, Switch by label.", defaultValue: "auto",
               basic: true, needs: nil, storage: file("controller-type.txt")),
            GameSetting(env: "rumble.txt", kind: .toggle(on: "on", off: "off"), section: "Controls", label: "Rumble",
                        note: "", defaultValue: "on", basic: true, needs: nil, storage: file("rumble.txt"),
                        follows: .init(env: "DM_RUMBLE", values: ["1": "on", "0": "off"])),
            GameSetting(env: "rumble-gain.txt", kind: .choice([("0.5", "0.5×"), ("1", "1×"), ("2", "2×"), ("3", "3×"), ("4", "4×")]),
                        section: "Controls", label: "Rumble strength", note: "", defaultValue: "1", basic: false,
                        needs: ("rumble.txt", "on"), storage: file("rumble-gain.txt")),
            GameSetting(env: "gyro.txt", kind: .toggle(on: "on", off: "off"), section: "Controls", label: "Gyro aiming",
                        note: "", defaultValue: "on", basic: true, needs: nil, storage: file("gyro.txt")),
            GameSetting(env: "mouse.txt", kind: .toggle(on: "on", off: "off"), section: "Controls", label: "Mouse",
                        note: "The mouse turns the camera.", defaultValue: "off", basic: false, needs: nil,
                        storage: file("mouse.txt")),
            GameSetting(env: "controller-background.txt", kind: .toggle(on: "on", off: "off"), section: "Controls",
                        label: "Controller input in background",
                        note: "The game takes the controller while another app is in front.", defaultValue: "off",
                        basic: false, needs: nil, storage: file("controller-background.txt")),
        ]
        return list.filter { s in
            if case .file(let name, _) = s.storage { return reads(name) }
            return true
        }
    }

    /// The frame mode with no graphics-frame.txt: Ocarina of Time (the one build with a canvas) starts locked at 30
    /// (games/oot settings_game.h settings_restore_begin), the others unlocked.
    private var frameDefault: String { reads("graphics-canvas.txt") ? "lock-30" : "off" }

    // MARK: Auto resolution

    /// The resolution choice NX Launcher+ makes at each start (GameSettingsStore.applyAutoResolution): kept in its own
    /// defaults, the file the game reads gets the size that fits.
    static let autoResolution = "auto"
    static let resolutionFiles: Set<String> = ["graphics-output.txt", "graphics-canvas.txt", "graphics-output-size.txt"]
    static let autoResolutionNote = "Auto: at each start from NX Launcher+, the display's own height up to 1440 lines, and on a taller display 1440 lines upscaled with MetalFX where the game can. A start from Finder keeps the last one."

    /// Auto resolution's word for settings file `file`, for a picture `height` pixels tall (the display the game opens
    /// on, or a stream client's) that the game draws `ratio` wide (Donkey Kong Bananza's size is the whole picture;
    /// the others draw a 16:9 canvas and widen it themselves). Up to 1440 lines the display's height, from 2000 lines
    /// on 1440 upscaled: Tears of the Kingdom's 2K + MetalFX (to 4K), Ocarina of Time's 4K from 2K, Donkey Kong
    /// Bananza 1440 lines (its MetalFX fills the window by default, graphics-mfx-target.txt).
    static func fittingResolution(_ file: String, height: Int, ratio: Double) -> String? {
        let step = height >= 2000 ? 3 : height >= 1440 ? 2 : height >= 1080 ? 1 : 0
        switch file {
        case "graphics-output.txt": return ["4", "0", "2", "3"][step]          // 720p, 1080p, 2K, 2K + MetalFX
        case "graphics-canvas.txt": return ["1", "3", "5", "6"][step]          // native 720p, 1080p, 2K; 4K from 2K
        case "graphics-output-size.txt":
            let h = [720, 1080, 1440, 1440][step]
            let w = min(16384, Int((Double(h) * max(0.5, min(ratio, 8)) / 2).rounded()) * 2)
            return "\(w)x\(h)"
        default: return nil
        }
    }

    /// How wide the game draws, for a start passed `TOTK_ASPECT` `passed` (nil: none): that ratio, else its panel's
    /// (graphics-aspect.txt), else 16:9.
    func drawRatio(passed: String?) -> Double {
        if let passed, let r = Self.aspectChoices.first(where: { $0.name == passed })?.ratio { return r }
        if let word = MacNativeSettingFiles.read(settingsFile("graphics-aspect.txt", shared: false)),
           let r = Double(word), r >= 0.5, r <= 8 { return r }
        return 16.0 / 9
    }

    /// `<width>x<height>`, as graphics-output-size.txt keeps it.
    static func isSize(_ s: String) -> Bool {
        let parts = s.split(separator: "x", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCII) && Int($0).map { $0 > 0 && $0 <= 16384 } == true }
    }

    // MARK: What the build reads

    /// The settings files and variables the build's executable names (MacNativeBuildScan).
    var buildNames: Set<String> { MacNativeBuildScan.names(in: executableURL) }

    /// Whether the build reads settings file `name`. A build whose executable names no settings file (it could not be
    /// read) is taken to read the ones the launcher offered every build before it looked.
    func reads(_ name: String) -> Bool {
        let names = buildNames
        guard names.contains(where: { $0.hasSuffix(".txt") }) else { return Self.everyBuildReads.contains(name) }
        return names.contains(name)
    }

    static let everyBuildReads: Set<String> = [
        "graphics-output.txt", "graphics-frame.txt", "graphics-overlay.txt", "fps-graph.txt", "hdr.txt", "controller-type.txt",
        "rumble.txt", "rumble-gain.txt", "gyro.txt", "mouse.txt", "controller-background.txt", "dsu.txt",
    ]

    static let systemLanguage = "system"
    /// The Switch language codes TOTK_LANG takes (runtime/game_language.h), as nxnative's DM_LANG lists them.
    static let languages: [(value: String, label: String)] = [
        ("en-US", "American English"), ("en-GB", "British English"), ("ja", "Japanese"), ("fr", "French"), ("de", "German"),
        ("es-419", "Latin American Spanish"), ("es", "Spanish"), ("it", "Italian"), ("nl", "Dutch"),
        ("fr-CA", "Canadian French"), ("ru", "Russian"), ("ko", "Korean"), ("zh-Hant", "Traditional Chinese"),
        ("zh-Hans", "Simplified Chinese"), ("pt-BR", "Brazilian Portuguese"),
    ]

    /// A settings file: beside `controls.txt`, or (shared) in the folder above, which every game of the runtime reads.
    func settingsFile(_ name: String, shared: Bool) -> URL {
        (shared ? Self.root : dataFolder).appendingPathComponent(name)
    }

    // MARK: Users

    /// The user the game's next start plays as (runtime/account.c): the one `users.txt` marks (else its first), else the
    /// old single identity `account.uid`, else a save area already there. nil: a profile the game has not made yet.
    static func userInForce(profile: URL) -> String? {
        if let text = try? String(contentsOf: profile.appendingPathComponent("users.txt"), encoding: .utf8) {
            var first: String?
            for line in text.split(whereSeparator: \.isNewline) {
                var s = Substring(line)
                let marked = s.hasPrefix("*")
                if marked { s = s.dropFirst() }
                guard let tab = s.firstIndex(of: "\t") else { continue }
                let id = s[..<tab].lowercased()
                guard isUserID(id) else { continue }
                if marked { return id }
                if first == nil { first = id }
            }
            if let first { return first }
        }
        if let data = try? Data(contentsOf: profile.appendingPathComponent("account.uid")), data.count == 16 {
            // struct { uint64_t lo, hi; } as written on this Mac; named high half first (fs_host.c)
            let lo = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self) }
            let hi = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self) }
            if lo != 0 || hi != 0 { return String(format: "%016llx%016llx", UInt64(littleEndian: hi), UInt64(littleEndian: lo)) }
        }
        let areas = (try? FileManager.default.contentsOfDirectory(atPath: profile.appendingPathComponent("save").path)) ?? []
        return areas.map { $0.lowercased() }.filter(isUserID).sorted().first
    }

    static func isUserID<S: StringProtocol>(_ s: S) -> Bool {
        s.count == 32 && s.allSatisfy { $0.isHexDigit && !$0.isUppercase } && s.contains { $0 != "0" }
    }

    static func newUserID() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        repeat { _ = SecRandomCopyBytes(kSecRandomDefault, 16, &bytes) } while bytes.allSatisfy { $0 == 0 }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// The settings panel's one-word files: the word and a newline, written whole; no file is the game's default.
enum MacNativeSettingFiles {
    static func read(_ url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return text.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
    }

    static func write(_ word: String, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try Data((word + "\n").utf8).write(to: url, options: .atomic) } catch {
            log.error("cannot write \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    static func remove(_ url: URL) { try? FileManager.default.removeItem(at: url) }
}

/// The names a build's executable holds as C strings of their own: the settings files its runtime and panel read
/// (`hdr.txt`, `graphics-canvas.txt`, …) and its variables (`TOTK_*`, `DM_*`). Builds differ: each game's panel has its
/// rows, and an older build lacks a newer one's. A few MB, read once per build (again when the app changes).
enum MacNativeBuildScan {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: (stamp: String, names: Set<String>)] = [:]

    static func names(in executable: URL) -> Set<String> {
        let attributes = try? FileManager.default.attributesOfItem(atPath: executable.path)
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let stamp = "\(attributes?[.size] as? Int ?? -1)/\(modified)"
        if let hit = lock.withLock({ cache[executable.path] }), hit.stamp == stamp { return hit.names }
        let names = (try? Data(contentsOf: executable, options: .alwaysMapped)).map(scan) ?? []
        lock.withLock { cache[executable.path] = (stamp, names) }
        return names
    }

    /// Every NUL-separated run of 3 to 64 name characters (letters, digits, `_ - .`) that is a settings file or a
    /// variable.
    static func scan(_ data: Data) -> Set<String> {
        var out = Set<String>()
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var start = 0, plain = true
            for i in 0..<bytes.count {
                let b = bytes[i]
                if b == 0 {
                    let length = i - start
                    if plain, length >= 3, length <= 64 {
                        let s = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<i]), as: UTF8.self)
                        if s.hasSuffix(".txt") || s.hasPrefix("TOTK_") || s.hasPrefix("DM_") { out.insert(s) }
                    }
                    start = i + 1; plain = true
                } else if plain {
                    let name = (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39)
                        || b == 0x5F || b == 0x2D || b == 0x2E
                    if !name { plain = false }
                }
            }
        }
        return out
    }
}

/// The game's own DSU setting, the settings panel's DSU rows (`dsu.txt` on, `dsu-server.txt`, `dsu-slot.txt`:
/// games/*/runtime/dsu_client.h), pointed at NX Launcher+'s DSU server, so a start from Finder or the Dock gets the
/// controllers NX Launcher+ reads too. A start from NX Launcher+ passes `TOTK_DSU`, which goes over these. NX Launcher+
/// remembers the server it wrote (`controllers.bridge.<bundle id>`): a DSU setting the player made in the game stays.
enum MacNativeBridgeFiles {
    static let names = ["dsu.txt", "dsu-server.txt", "dsu-slot.txt"]

    static func key(_ mng: MacNativeGame) -> String { "controllers.bridge.\(mng.bundleID)" }

    static func current(_ mng: MacNativeGame) -> [String?] {
        names.map { MacNativeSettingFiles.read(mng.settingsFile($0, shared: false)) }
    }

    /// Whether a start of the game reads its pad from the DSU server at `endpoint`.
    static func points(_ mng: MacNativeGame, at endpoint: String) -> Bool {
        let now = current(mng)
        return now[0] == "on" && now[1] == endpoint && (now[2] ?? "0") == "0"
    }

    /// Points the game at `endpoint`, or (nil) takes away the setting NX Launcher+ wrote.
    static func keep(_ mng: MacNativeGame, endpoint: String?, defaults: UserDefaults = .standard) {
        let record = defaults.string(forKey: key(mng))
        let now = current(mng)
        let ours = record != nil && now == ["on", record, "0"]
        if let endpoint {
            let wanted: [String?] = ["on", endpoint, "0"]
            if now == wanted {
                // already so: still NX Launcher+'s if it wrote it, else the player's (set in the game alike), kept
                if record != nil, record != endpoint { defaults.set(endpoint, forKey: key(mng)) }
            } else if ours || now.allSatisfy({ $0 == nil }) {
                for (name, word) in zip(names, wanted) { MacNativeSettingFiles.write(word!, to: mng.settingsFile(name, shared: false)) }
                defaults.set(endpoint, forKey: key(mng))
            } else if record != nil {
                defaults.removeObject(forKey: key(mng))   // changed in the game since: the player's own now
            }
        } else if ours {
            for name in names { MacNativeSettingFiles.remove(mng.settingsFile(name, shared: false)) }
            defaults.removeObject(forKey: key(mng))
        }
    }
}

// MARK: - Saves

/// Moves a game's save from its nxnative build into its MacNativeGames build, before the new build's first start.
///
/// nxnative kept one save per game: `<library>/save/<TITLE ID>` on the Mac and, synced, the packed
/// `<folder>/<TITLE ID>/save.dmsync`. The new build keeps one save area per user in its profile,
/// `<profile>/save/<user id>`, and syncs it as files: `<folder>/<game name>/Users/<user id>/Saves/current` with a
/// `sync.plist` (generation, device, time, hash: games/totk/runtime/cloud_save.m). The cloud folder is the source of truth:
/// - a new profile takes the user whose save is newest in the cloud folder, so every device plays as the same user (an
///   empty save area of that id is enough: the game adopts it as its user "Local", and a start that syncs brings the
///   folder's save in; one that does not gets a copy of it here);
/// - a user with nothing in the sync folder gets the old `save.dmsync` there, as generation 1, and in its own save area
///   too when that is empty, so the start finds the two in step;
/// - without sync, an empty save area gets the cloud folder's save (the new one, else the old `save.dmsync`), else the
///   old Mac one.
/// A save already there, on either side, is never replaced: the game's own sync decides between them.
/// A build with a fixed save folder (DM_SAVE) does not sync: an empty one gets the newest save of any other place.
enum MacNativeSaves {
    /// `sync`: whether the game syncs through the cloud folder at this start. `cloud`: the launcher's cloud saves folder
    /// (also when sync is off for this game: the old `save.dmsync` files are there). `libraries`: the library folders,
    /// the game's own first (each keeps its own nxnative saves). Returns what it did, for the log.
    nonisolated static func prepare(game: Game, sync: Bool, cloud: String?, libraries: [URL]) -> String? {
        guard let mng = game.mng, mng.totkRuntime else { return nil }
        if let fixed = mng.fixedSaveFolder { return fill(fixed, game: game, cloud: cloud, libraries: libraries) }
        let fm = FileManager.default
        let profile = mng.profile
        let user = MacNativeGame.userInForce(profile: profile)
        let users = cloud.map { URL(fileURLWithPath: $0).appendingPathComponent(mng.cloudName).appendingPathComponent("Users") }
        if let users { waitForDownload(users, seconds: 15) }

        let adopted = user == nil ? users.flatMap(newestSyncedUser) : nil
        let id = user ?? adopted ?? MacNativeGame.newUserID()
        let area = profile.appendingPathComponent("save/\(id)")
        do { try fm.createDirectory(at: area, withIntermediateDirectories: true) }
        catch { return "cannot prepare the profile: \(error.localizedDescription)" }
        if adopted != nil && sync { return "new profile takes the cloud folder's user \(id)" }   // the game brings its save in
        let areaEmpty = SaveFolder.files(area).isEmpty
        let current = users?.appendingPathComponent("\(id)/Saves/current")

        let legacyPacked: URL? = mng.titleID.flatMap { titleID in
            cloud.map { URL(fileURLWithPath: GameDefaults.dmsyncFile(folder: $0, titleID: titleID)) }
        }.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil }
        // the newest nxnative save of the library folders (the game's own folder's when they are as new)
        let legacyLocal: URL? = mng.titleID.flatMap { id in
            libraries.map { $0.appendingPathComponent("save/\(id)") }
                .map { ($0, SaveStore.measure($0)) }.filter { !$0.1.isEmpty }
                .max { ($0.1.saved ?? .distantPast) < ($1.1.saved ?? .distantPast) }?.0
        }

        if sync, let current {
            if fm.fileExists(atPath: current.path) { return nil }   // the game syncs it from here
            if let packed = legacyPacked {
                waitForDownload(packed.deletingLastPathComponent(), seconds: 30)
                do {
                    let unpacked = try DMSync.unpack(packed)
                    defer { try? fm.removeItem(at: unpacked.folder.deletingLastPathComponent()) }
                    let hash = SaveFolder.hash(unpacked.folder)
                    try SaveFolder.upload(unpacked.folder, to: current, user: id, hash: hash, time: Double(unpacked.saved))
                    if areaEmpty { try SaveFolder.fill(area, from: unpacked.folder, profile: profile, user: id, hash: hash) }
                    return "moved \(packed.path) to \(current.path)\(areaEmpty ? " and \(area.path)" : "")"
                } catch {
                    return "could not move \(packed.path): \(error.localizedDescription)"
                }
            }
            // nothing in the cloud from before: the Mac's old save, which the game uploads at its first save
            if areaEmpty, let old = legacyLocal {
                do { try SaveFolder.copyContents(of: old, into: area); return "copied \(old.path) to \(area.path)" }
                catch { return "could not copy \(old.path): \(error.localizedDescription)" }
            }
            return nil
        }

        guard areaEmpty else { return nil }
        if let current, let meta = syncMeta(current), meta.user == id {
            do {
                try SaveFolder.download(current, into: area, hash: meta.hash)
                return "copied \(current.path) (generation \(meta.generation)) to \(area.path)"
            } catch { return "could not copy \(current.path): \(error.localizedDescription)" }
        }
        if let packed = legacyPacked {
            waitForDownload(packed.deletingLastPathComponent(), seconds: 30)
            do {
                let unpacked = try DMSync.unpack(packed)
                defer { try? fm.removeItem(at: unpacked.folder.deletingLastPathComponent()) }
                try SaveFolder.copyContents(of: unpacked.folder, into: area)
                return "copied \(packed.path) to \(area.path)"
            } catch { return "could not unpack \(packed.path): \(error.localizedDescription)" }
        }
        if let old = legacyLocal {
            do { try SaveFolder.copyContents(of: old, into: area); return "copied \(old.path) to \(area.path)" }
            catch { return "could not copy \(old.path): \(error.localizedDescription)" }
        }
        return nil
    }

    /// A build that keeps its save in a fixed folder (DM_SAVE), before its first start: the newest save of the game's
    /// other places (nxnative's in the library folders and the cloud folder, the MacNativeGames profile and synced save
    /// of an earlier build) goes there. One already there stays.
    nonisolated static func fill(_ fixed: URL, game: Game, cloud: String?, libraries: [URL]) -> String? {
        guard SaveFolder.files(fixed).isEmpty else { return nil }
        let places = SavePlaces.discover(SaveContext(titleID: game.id, builds: [game], libraries: libraries,
                                                     cloudFolder: cloud, syncFolder: nil, backups: nil))
        var best: (spot: SaveSpot, saved: Date)?
        for spot in places.spots where !spot.isBackup && spot.location?.standardizedFileURL != fixed.standardizedFileURL {
            let info = SaveStore.info(spot, wait: 15)
            guard info.hasSave, let saved = info.saved else { continue }
            if best == nil || saved > best!.saved { best = (spot, saved) }
        }
        guard let best, let from = best.spot.location else { return nil }
        do {
            let staged = try SaveStore.stage(best.spot, wait: 30)
            defer { staged.remove() }
            try SaveCopier.replaceFolder(fixed, with: staged.folder)
            return "copied \(from.path) (saved \(best.saved)) to \(fixed.path), where this build keeps its save"
        } catch {
            return "could not copy \(from.path) to \(fixed.path): \(error.localizedDescription)"
        }
    }

    /// The user whose save in the sync folder is newest (a complete sync.plist naming that user).
    nonisolated static func newestSyncedUser(in users: URL) -> String? {
        var best: (id: String, time: Double)?
        for name in (try? FileManager.default.contentsOfDirectory(atPath: users.path)) ?? [] {
            let id = name.lowercased()
            guard MacNativeGame.isUserID(id), let meta = syncMeta(users.appendingPathComponent("\(name)/Saves/current")),
                  meta.user == id else { continue }
            if best == nil || meta.time > best!.time { best = (id, meta.time) }
        }
        return best?.id
    }

    /// The newest save in the sync folder for this game's user (or any user, before the first start): its sync.plist.
    nonisolated static func syncedSave(folder: String, game: MacNativeGame) -> URL? {
        let users = URL(fileURLWithPath: folder).appendingPathComponent(game.cloudName).appendingPathComponent("Users")
        let id = MacNativeGame.userInForce(profile: game.profile) ?? newestSyncedUser(in: users)
        guard let id else { return nil }
        let plist = users.appendingPathComponent("\(id)/Saves/current/sync.plist")
        return FileManager.default.fileExists(atPath: plist.path) ? plist : nil
    }

    struct SyncMeta { let user: String; let generation: Int64; let time: Double; let hash: String }

    nonisolated static func syncMeta(_ current: URL) -> SyncMeta? {
        guard let data = try? Data(contentsOf: current.appendingPathComponent("sync.plist")),
              let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let user = d["uid"] as? String, let gen = (d["gen"] as? NSNumber)?.int64Value, gen >= 1,
              let hash = d["hash"] as? String, hash.count == 64 else { return nil }
        return SyncMeta(user: user, generation: gen, time: (d["time"] as? NSNumber)?.doubleValue ?? 0, hash: hash)
    }

    /// Asks iCloud Drive for a folder that may be only in the cloud, and waits a moment for its files.
    nonisolated static func waitForDownload(_ folder: URL, seconds: Double) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path) else { return }
        try? fm.startDownloadingUbiquitousItem(at: folder)
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            var pending = false
            let items = fm.enumerator(at: folder, includingPropertiesForKeys: [.ubiquitousItemDownloadingStatusKey])
            while let url = items?.nextObject() as? URL {
                guard url.lastPathComponent == "sync.plist" || url.pathExtension == "dmsync" else { continue }
                if CloudSaveDownloader.isInCloudOnly(url) { pending = true; try? fm.startDownloadingUbiquitousItem(at: url) }
            }
            if !pending { return }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
    }
}

/// A save folder as the MacNativeGames runtime sees it (games/totk/runtime/cloud_save.m).
enum SaveFolder {
    /// Its regular files, sorted, without Finder / iCloud bookkeeping, sync.plist and iCloud's conflict copies.
    nonisolated static func files(_ dir: URL, progressOnly: Bool = false) -> [String] {
        var out: [String] = []
        guard let en = FileManager.default.enumerator(atPath: dir.path) else { return [] }
        while let rel = en.nextObject() as? String {
            let name = (rel as NSString).lastPathComponent
            if name == ".DS_Store" || rel == "sync.plist" || (name.hasPrefix(".") && name.hasSuffix(".icloud")) || conflictCopy(name) { continue }
            if progressOnly && rel.hasPrefix("storage/") { continue }
            if (en.fileAttributes?[.type] as? FileAttributeType) == .typeRegular { out.append(rel) }
        }
        return out.sorted { ($0 as NSString).compare($1) == .orderedAscending }
    }

    /// What says where the game is: `storage/` is rewritten while nobody plays, so it is left out of the hash.
    nonisolated static func progressFiles(_ dir: URL) -> [String] { files(dir, progressOnly: true) }

    /// "progress 2.sav": iCloud's copy of a file two devices wrote at once.
    nonisolated static func conflictCopy(_ name: String) -> Bool {
        let base = (name as NSString).deletingPathExtension
        guard let space = base.lastIndex(of: " ") else { return false }
        let tail = base[base.index(after: space)...]
        return !tail.isEmpty && tail.allSatisfy(\.isASCII) && tail.allSatisfy(\.isNumber)
    }

    /// cloud_save.m save_hash: SHA-256 over each progress file's path (with its NUL), its length (UInt64) and contents.
    nonisolated static func hash(_ dir: URL) -> String {
        var sha = SHA256()
        for rel in progressFiles(dir) {
            let data = (try? Data(contentsOf: dir.appendingPathComponent(rel), options: .mappedIfSafe)) ?? Data()
            sha.update(data: Data(rel.utf8) + [0])
            withUnsafeBytes(of: UInt64(data.count).littleEndian) { sha.update(bufferPointer: $0) }
            sha.update(data: data)
        }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Copies a save into the sync folder as `user`'s generation 1, under the writer's coordination (iCloud Drive's
    /// included), through a sibling folder, so the game never sees half of it. Fails when a save is there meanwhile.
    nonisolated static func upload(_ save: URL, to current: URL, user: String, hash: String, time: Double) throws {
        try publish(save, to: current, user: user, generation: 1, hash: hash, time: time, replacing: false)
    }

    /// Puts a save in the sync folder as `user`'s generation `generation`, whole or not at all: under the writer's
    /// coordination, through a sibling folder that takes the place of the one there. A device that synced an older
    /// generation takes this one at its next start. `replacing: false` fails when a save is there meanwhile.
    nonisolated static func publish(_ save: URL, to current: URL, user: String, generation: Int64, hash: String,
                                    time: Double, replacing: Bool = true) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: current.deletingLastPathComponent(), withIntermediateDirectories: true)
        var coordination: NSError?, failure: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: current, options: .forReplacing, error: &coordination) { url in
            do {
                let exists = fm.fileExists(atPath: url.path)
                guard replacing || !exists else { throw MigrationError("a save arrived in the sync folder meanwhile") }
                let parent = url.deletingLastPathComponent()
                let incoming = parent.appendingPathComponent("current.incoming-\(UUID().uuidString)")
                do {
                    try fm.copyItem(at: save, to: incoming)
                    let meta: [String: Any] = ["uid": user, "gen": generation, "device": ProcessInfo.processInfo.hostName,
                                               "time": time, "hash": hash]
                    try PropertyListSerialization.data(fromPropertyList: meta, format: .xml, options: 0)
                        .write(to: incoming.appendingPathComponent("sync.plist"), options: .atomic)
                    if exists {
                        let outgoing = parent.appendingPathComponent("current.outgoing-\(UUID().uuidString)")
                        try fm.moveItem(at: url, to: outgoing)
                        do { try fm.moveItem(at: incoming, to: url) } catch { try? fm.moveItem(at: outgoing, to: url); throw error }
                        try? fm.removeItem(at: outgoing)
                    } else {
                        try fm.moveItem(at: incoming, to: url)
                    }
                } catch { try? fm.removeItem(at: incoming); throw error }
            } catch { failure = error }
        }
        if let e = failure ?? coordination { throw e }
    }

    /// Puts the same save in the user's empty save area and records it as synced (`<profile>/cloud-sync/<user>.plist`),
    /// so the first start finds the two in step instead of comparing them.
    nonisolated static func fill(_ area: URL, from save: URL, profile: URL, user: String, hash: String) throws {
        try copyContents(of: save, into: area)
        try recordSynced(profile: profile, user: user, generation: 1, hash: hash)
    }

    /// Records the user's save area as in step with the sync folder's generation `generation` (cloud_save.m's state).
    nonisolated static func recordSynced(profile: URL, user: String, generation: Int64, hash: String) throws {
        let states = profile.appendingPathComponent("cloud-sync")
        try FileManager.default.createDirectory(at: states, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["gen": generation, "hash": hash], format: .xml, options: 0)
            .write(to: states.appendingPathComponent("\(user).plist"), options: .atomic)
    }

    /// Copies the sync folder's save of a user into its empty save area, under a coordinated read, once it is whole
    /// (its files hash to its sync.plist's): no sync.plist and no conflict copies come along.
    nonisolated static func download(_ current: URL, into area: URL, hash: String) throws {
        let fm = FileManager.default
        var coordination: NSError?, failure: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: current, options: [], error: &coordination) { url in
            do {
                guard SaveFolder.hash(url) == hash else { throw MigrationError("the sync folder's save is still syncing") }
                for rel in files(url) {
                    let to = area.appendingPathComponent(rel)
                    try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }
                    try fm.copyItem(at: url.appendingPathComponent(rel), to: to)
                }
            } catch { failure = error }
        }
        if let e = failure ?? coordination { throw e }
    }

    /// Copies what `source` holds into `dest` (dates kept: the newest file's is the save's age when two are compared).
    nonisolated static func copyContents(of source: URL, into dest: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        for name in try fm.contentsOfDirectory(atPath: source.path) where name != ".DS_Store" {
            let to = dest.appendingPathComponent(name)
            if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }
            try fm.copyItem(at: source.appendingPathComponent(name), to: to)
        }
    }
}

/// nxnative's packed save (`save.dmsync`, dm/host/save_sync.c), little-endian:
/// header `DMSYNC1\n`, u32 version (1), u32 entries, 32 hex digits of the hash, i64 saved, char title[24], char device[64];
/// each entry u8 type (1 folder, 2 file), u8 0, u16 path length, u16 guest-name length, u16 0, u64 size, i64 mtime, then
/// the path (`save/...` or `save_device/...`), the guest name and the contents; then `DMSYNCE\n` and the end of the file.
/// The hash: the first 16 bytes of a SHA-256 over each entry's first 16 header bytes, path, guest name and contents.
enum DMSync {
    struct Unpacked { let folder: URL; let saved: Int64; let title: String; let files: Int }

    /// Checks the whole file and unpacks its `save/` part into a new temporary folder (`<tmp>/save`).
    nonisolated static func unpack(_ file: URL) throws -> Unpacked {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("nxl-dmsync-\(UUID().uuidString)")
        let save = root.appendingPathComponent("save")
        do {
            try fm.createDirectory(at: save, withIntermediateDirectories: true)
            var r = Reader(data: data)
            guard try r.bytes(8) == Data("DMSYNC1\n".utf8) else { throw MigrationError("not a packed save") }
            guard try r.u32() == 1 else { throw MigrationError("an unknown packed save version") }
            let count = try r.u32()
            let want = String(decoding: try r.bytes(32), as: UTF8.self)
            let saved = Int64(bitPattern: try r.u64())
            let title = String(decoding: try r.bytes(24).prefix { $0 != 0 }, as: UTF8.self)
            _ = try r.bytes(64)
            var sha = SHA256()
            var files = 0
            for _ in 0..<count {
                let header = try r.bytes(24)
                let type = header[header.startIndex]
                let pathLength = Int(header.u16(at: 2)), guestLength = Int(header.u16(at: 4))
                let size = header.u64(at: 8), mtime = Int64(bitPattern: header.u64(at: 16))
                guard type == 1 || type == 2, pathLength > 0, type == 2 || size == 0 else { throw MigrationError("a damaged entry") }
                let pathData = try r.bytes(pathLength), guest = try r.bytes(guestLength)
                let contents = try r.bytes(Int(size))
                sha.update(data: header.prefix(16)); sha.update(data: pathData); sha.update(data: guest); sha.update(data: contents)
                let path = String(decoding: pathData, as: UTF8.self)
                let parts = path.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count >= 2, parts[0] == "save" || parts[0] == "save_device",
                      !parts.dropFirst().contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
                else { throw MigrationError("a path outside the save") }
                if type == 2 { files += 1 }
                guard parts[0] == "save" else { continue }   // device saves: an external DM_SAVE's, not the user's
                let out = save.appendingPathComponent(parts.dropFirst().joined(separator: "/"))
                if type == 1 { try fm.createDirectory(at: out, withIntermediateDirectories: true); continue }
                try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
                try contents.write(to: out)
                try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(mtime))], ofItemAtPath: out.path)
            }
            guard try r.bytes(8) == Data("DMSYNCE\n".utf8), r.atEnd else { throw MigrationError("a cut-off packed save") }
            let got = files == 0 ? "" : sha.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
            guard got == String(want.prefix(while: { $0 != "\0" })) else { throw MigrationError("a packed save whose contents do not match its hash") }
            guard files > 0 else { throw MigrationError("an empty packed save") }
            return Unpacked(folder: save, saved: saved, title: title, files: files)
        } catch {
            try? fm.removeItem(at: root)
            throw error
        }
    }

    /// Packs a save folder as `title`'s save.dmsync, as nxnative's ss_pack does: every folder and file under `save/`,
    /// depth first in byte order of their names, folders before what they hold; "saved" is its newest file's date.
    /// Finder's and iCloud's own files (dot files, "name 2.sav" conflict copies) and a sync.plist stay out.
    /// Returns the file and its hash (what nxnative's `<TITLE ID>.sync` names as `base` when the two are in step).
    nonisolated static func pack(_ folder: URL, title: String, device: String) throws -> (data: Data, hash: String) {
        let fm = FileManager.default
        var body = Data(), sha = SHA256()
        var count: UInt32 = 0, files = 0
        var saved: Int64 = 0
        func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func add(_ path: String, type: UInt8, contents: Data, mtime: Int64) throws {
            let p = Data(path.utf8)
            guard p.count <= Int(UInt16.max) else { throw MigrationError("a path too long to pack: \(path)") }
            let header = Data([type, 0]) + le(UInt16(p.count)) + le(UInt16(0)) + le(UInt16(0))
                + le(UInt64(contents.count)) + le(mtime)
            sha.update(data: header.prefix(16)); sha.update(data: p); sha.update(data: contents)
            body += header; body += p; body += contents
            count += 1
        }
        func walk(_ dir: URL, _ rel: String) throws {
            let names = try fm.contentsOfDirectory(atPath: dir.path)
                .filter { !$0.hasPrefix(".") && !SaveFolder.conflictCopy($0) && !(rel.isEmpty && $0 == "sync.plist") }
                .sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
            for name in names {
                let url = dir.appendingPathComponent(name)
                let attrs = try fm.attributesOfItem(atPath: url.path)
                let mtime = Int64(((attrs[.modificationDate] as? Date) ?? Date()).timeIntervalSince1970)
                let path = "save/" + (rel.isEmpty ? name : rel + "/" + name)
                switch attrs[.type] as? FileAttributeType {
                case .typeDirectory?:
                    try add(path, type: 1, contents: Data(), mtime: mtime)
                    try walk(url, rel.isEmpty ? name : rel + "/" + name)
                case .typeRegular?:
                    try add(path, type: 2, contents: try Data(contentsOf: url), mtime: mtime)
                    files += 1
                    saved = max(saved, mtime)
                default: continue   // links and the like are not part of a save
                }
            }
        }
        try walk(folder, "")
        guard files > 0 else { throw MigrationError("an empty save") }
        let hash = sha.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
        func fixed(_ s: String, _ n: Int) -> Data { let d = Data(s.utf8.prefix(n - 1)); return d + Data(count: n - d.count) }
        var data = Data("DMSYNC1\n".utf8) + le(UInt32(1)) + le(count) + Data(hash.utf8) + le(saved)
        data += fixed(title, 24) + fixed(device, 64)
        data += body + Data("DMSYNCE\n".utf8)
        return (data, hash)
    }

    /// This Mac's model ("Mac16,8"), which nxnative writes as a packed save's device.
    nonisolated static var thisDevice: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        let s = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return s.isEmpty ? "Mac" : s
    }

    private struct Reader {
        let data: Data
        var offset: Int
        init(data: Data) { self.data = data; offset = data.startIndex }
        var atEnd: Bool { offset == data.endIndex }
        mutating func bytes(_ n: Int) throws -> Data {
            guard n >= 0, data.endIndex - offset >= n else { throw MigrationError("a cut-off packed save") }
            defer { offset += n }
            return data.subdata(in: offset..<offset + n)
        }
        mutating func u32() throws -> UInt32 { try bytes(4).u32(at: 0) }
        mutating func u64() throws -> UInt64 { try bytes(8).u64(at: 0) }
    }
}

struct MigrationError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private extension Data {
    func u16(at i: Int) -> UInt16 { withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt16.self)) } }
    func u32(at i: Int) -> UInt32 { withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt32.self)) } }
    func u64(at i: Int) -> UInt64 { withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt64.self)) } }
}

// MARK: - the shader contribution question

extension MacNativeGame {
    /// The contribution list's name per GAME_FOLDER (app/launcher.m contrib_file: Tears of the Kingdom's without a suffix,
    /// Breath of the Wild's -botw, every other game's -<TOTK_GAME_DIR>, game_version.h).
    private static let contributionLists = [
        "TOTK": "shader-list-contribution.txt", "BotW": "shader-list-contribution-botw.txt",
        "Bananza": "shader-list-contribution-dkb.txt", "Pokopia": "shader-list-contribution-pkp.txt",
        "OcarinaOfTime": "shader-list-contribution-oot.txt",
    ]

    /// Where the game keeps its answer to "contribute shaders?" (`auto` or `off`, totk_contrib_upload.h
    /// totk_inbox_choice): `.<list>.upload` beside its contribution list, which is in the contribution folder while that
    /// folder's parent exists, else in the game's data folder. Nil for a game whose list name is not known.
    var shaderChoiceFile: URL? {
        let list: URL
        if let folder = contributionFolder, !folder.isEmpty,
           FileManager.default.fileExists(atPath: (folder as NSString).deletingLastPathComponent) {
            guard let name = Self.contributionLists[executable] else { return nil }
            list = URL(fileURLWithPath: folder).appendingPathComponent(name)
        } else {
            list = dataFolder.appendingPathComponent("shader-list-contribution.txt")
        }
        return list.deletingLastPathComponent().appendingPathComponent(".\(list.lastPathComponent).upload")
    }

    /// The game asks once, before its first start, whether to contribute shaders, in a dialog on the Mac's screen that
    /// holds the game back until someone answers (on a stream, nobody sees it). Answered here as "Don't contribute"
    /// when it has no answer yet; the game's Settings turn contributing on. An answer already given stays.
    @discardableResult
    func declineShaderContributionIfUnasked() -> Bool {
        guard totkRuntime || Self.contributionLists[executable] != nil, let file = shaderChoiceFile else { return false }
        let current = (try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard current != "auto", current != "off" else { return false }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "off\n".write(to: file, atomically: true, encoding: .utf8)
            log.info("\(executable, privacy: .public): shader contribution question answered \"Don't contribute\" (\(file.path, privacy: .public))")
            return true
        } catch {
            log.error("\(executable, privacy: .public): cannot answer the shader question: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}

// MARK: - aspect ratio

extension MacNativeGame {
    /// The ratios the game's settings panel offers.
    static let aspectChoices: [(name: String, ratio: Double)] = [("16:10", 1.6), ("16:9", 16.0 / 9), ("21:9", 21.0 / 9), ("32:9", 32.0 / 9)]

    /// `TOTK_ASPECT` for a picture `width`×`height`: the panel's ratio closest to it (by how much one would stretch to
    /// the other), so an odd display (a MacBook below its notch, 1.59; a 3840×1620 monitor, 2.37) gets a familiar one.
    static func aspect(width: Double, height: Double) -> String? {
        guard width > 0, height > 0 else { return nil }
        let r = width / height
        return aspectChoices.min { abs(Foundation.log($0.ratio / r)) < abs(Foundation.log($1.ratio / r)) }?.name
    }

    /// The shape a game in full screen gets on `screen`: the whole display, less a notch (macOS keeps full-screen
    /// apps below it).
    @MainActor static func aspect(of screen: NSScreen) -> String? {
        aspect(width: screen.frame.width, height: screen.frame.height - screen.safeAreaInsets.top)
    }
}

// MARK: - resolution for a stream

extension MacNativeGame {
    /// The canvas sizes the build carries: 1080p, the game's own, and every `<W>x<H>-scene-<W>x<H>` resolution overlay
    /// build_app.py made (`<work folder>/totk/extracted/<version>/romfs-patches-out`: 2K, and 4K and 5K on a Mac with the
    /// memory for them), which the game needs to start at that canvas (game_patches_v143.c runtime_output_res).
    var builtCanvases: [(width: Int, height: Int)] {
        var sizes: Set<[Int]> = [[1920, 1080]]
        guard let work = workFolder else { return [(1920, 1080)] }
        let fm = FileManager.default
        let extracted = URL(fileURLWithPath: work).appendingPathComponent("totk/extracted")
        for version in (try? fm.contentsOfDirectory(atPath: extracted.path)) ?? [] {
            let out = extracted.appendingPathComponent(version).appendingPathComponent("romfs-patches-out")
            for name in (try? fm.contentsOfDirectory(atPath: out.path)) ?? [] {
                let parts = name.components(separatedBy: "-scene-")
                guard parts.count == 2, parts[0] == parts[1] else { continue }
                let wh = parts[0].split(separator: "x").compactMap { Int($0) }
                if wh.count == 2 { sizes.insert(wh) }
            }
        }
        return sizes.map { ($0[0], $0[1]) }.sorted { $0.height < $1.height }
    }

    /// The canvas for a client `height` pixels tall: the smallest built one at least that tall (a 720p client gets 1080p,
    /// scaled down), else the largest. Nil when the build has no overlays (then the game keeps its own choice).
    func streamCanvas(forClientHeight height: Int) -> (width: Int, height: Int)? {
        let canvases = builtCanvases
        guard totkRuntime, canvases.count > 1 else { return nil }
        return canvases.first { $0.height >= height } ?? canvases.last
    }
}
