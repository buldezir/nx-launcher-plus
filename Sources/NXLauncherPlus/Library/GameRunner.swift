import AppKit
import ApplicationServices
import Foundation
import Observation
import os

let log = Logger(subsystem: "nxlauncherplus", category: "app")

/// Starts games through their own `nxnative` (with `--no-launcher`, so the saved choices apply without its settings
/// window), with the shared defaults and cloud saves in the environment, and tracks them until they exit. A streamed launch also injects NXRemote into the game host so remote
/// controllers reach it, and keeps the game focused while another app is in front.
///
/// A MacNativeGames game is opened as an app (as `open --env TOTK_LANG=ru <app>` would), after its save from the
/// nxnative build is moved where it now keeps saves (MacNativeSaves). Its process is the game itself. A streamed one
/// reads the client's controller from the stream host's DSU server.
///
/// A game streamed on a stream display (`StreamOptions.screen`) is left in the background: the Mac's own apps keep the
/// keyboard and the front, and the game takes remote input anyway (NXRemote, DSU).
@Observable
@MainActor
final class GameRunner {
    struct Session: Identifiable {
        let game: Game
        let process: Process?       // nxnative's launcher
        var pid: pid_t?             // a MacNativeGames game, once it runs
        let remoteSocket: String?
        /// The stream display the game plays on.
        var screen: CGDirectDisplayID? = nil
        /// The DSU server it reads a controller from (MacNativeGames): the stream host's, or LocalControllers'.
        var dsu: String? = nil
        /// Started from a stream: its input comes from the client.
        var streamed = false
        /// An nxnative game played on the Mac: its rumble for the launcher's pads, back from NXRemote.
        var rumble: GameRumbleReceiver? = nil
        let started = Date()
        let token = UUID()
        var id: String { game.id }
    }

    struct StreamOptions {
        var fullscreen: Bool = false
        /// The stream display to play on: nxnative opens there, a MacNativeGames window is moved there.
        var screen: CGDirectDisplayID? = nil
        /// The DSU server ("host:port") a MacNativeGames game reads its controller from.
        var dsu: String? = nil
        /// The client's picture height: a MacNativeGames game starts at the built canvas closest to it.
        var clientHeight: Int? = nil
        /// The client's picture width: with the height, the shape an "Auto" aspect ratio takes.
        var clientWidth: Int? = nil
    }

    private(set) var sessions: [String: Session] = [:]
    /// Games started but not on screen yet (title ID → when): nxnative is up, the game window is not.
    private(set) var starting: [String: Date] = [:]
    /// macOS shows its first-launch "Verifying…" window while a game starts.
    private(set) var verifying = false
    @ObservationIgnored var onExit: ((Game) -> Void)?
    /// An nxnative game's rumble for a player the launcher's pads drive (player, strong, weak; LocalControllers plays it).
    @ObservationIgnored var onRumble: ((Game, Int, Float, Float) -> Void)?
    /// Set by the app (LocalControllers): the input bridges a game started on the Mac gets, for controllers that
    /// macOS does not show it (SDL, Flydigi). The argument says whether it is a MacNativeGames game.
    @ObservationIgnored var localBridge: ((Bool) -> (nxRemote: Bool, dsu: String?)?)?
    /// Set by the app: how games get Xbox and PlayStation controllers' face buttons (LocalControllers.swapFaceButtons).
    @ObservationIgnored var faceButtons: () -> FaceButtonLayout = { .position }
    /// Set by the app: the display a game played on the Mac opens on (the library's, with more than one display).
    @ObservationIgnored var preferredDisplay: (() -> CGDirectDisplayID?)?
    /// Set by the app: the library folders that are there now (a game's old saves may be in any of them).
    @ObservationIgnored var libraryFolders: () -> [URL] = { [] }
    @ObservationIgnored private let defaults: GameDefaults
    @ObservationIgnored private let history: PlayHistory

    /// Bumped when any app launches or quits, so views asking `isRunning` refresh for games started elsewhere too.
    private(set) var appsChanged = 0
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init(defaults: GameDefaults, history: PlayHistory) {
        self.defaults = defaults; self.history = history
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                let quit = note.name == NSWorkspace.didTerminateApplicationNotification
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.appsChanged &+= 1
                    if quit, let pid, let s = self.sessions.values.first(where: { $0.pid == pid }) { self.ended(s.game) }
                    if quit, let pid, let then = self.whenGone.removeValue(forKey: pid) { then() }
                }
            })
        }
    }

    func isRunning(_ game: Game) -> Bool {
        _ = appsChanged
        return sessions[game.id] != nil || hostApp(for: game) != nil
    }

    @discardableResult
    func launch(_ game: Game, stream: StreamOptions? = nil) throws -> Session {
        if let existing = sessions[game.id] {
            if existing.screen == nil { activate(game) }
            return existing
        }
        // played on the Mac with more than one display: on the library's
        let display = stream == nil ? preferredDisplay?() : nil
        if game.mng != nil { return launchMacNative(game, stream: stream, display: display) }
        let p = Process()
        p.executableURL = game.launcherURL
        p.arguments = ["--no-launcher"]
        p.currentDirectoryURL = game.bundleURL.deletingLastPathComponent()
        var env = ProcessInfo.processInfo.environment
        env["DM_LAUNCHER"] = "0"
        // shared defaults for settings the game has no saved choice for, and cloud saves (environment wins in nxnative)
        env.merge(defaults.launchEnvironment(for: game)) { _, new in new }
        env.merge(defaults.cloudEnvironment(for: game)) { _, new in new }
        if case .on(let folder) = defaults.cloudMode(for: game) {   // fetch the cloud's save now, if iCloud left it there
            DispatchQueue.global(qos: .userInitiated).async { CloudSaveDownloader.download(folder: folder, game: game) }
        }
        defaults.apply(to: game)
        var socketPath: String?
        var rumble: GameRumbleReceiver?
        if let stream {
            let path = Self.remoteSocketPath(for: game)
            socketPath = path
            env["NXL_REMOTE_SOCK"] = path
            env["DM_FOCUS_KEEP"] = "1"
            if let screen = stream.screen {
                env["DM_SCREEN"] = "\(screen)"   // dmhost opens its window on that display, as a plain window (placed later)
                env["DM_FULLSCREEN"] = "0"
            } else if stream.fullscreen {
                env["DM_FULLSCREEN"] = "1"
            }
            if let dylib = Self.remoteLibraryURL { env["DYLD_INSERT_LIBRARIES"] = dylib.path }
            else { log.error("libNXRemote.dylib not found: remote controllers will not reach the game") }
        } else if let display {
            env["DM_SCREEN"] = "\(display)"   // dmhost opens its window there (moved there later if it does not)
        }
        if stream == nil, localBridge?(false)?.nxRemote == true, let dylib = Self.remoteLibraryURL {
            // played on the Mac: NXRemote takes the controllers read through SDL or Flydigi's protocol
            let path = Self.remoteSocketPath(for: game)
            socketPath = path
            env["NXL_REMOTE_SOCK"] = path
            env["DYLD_INSERT_LIBRARIES"] = dylib.path
            // and gives their rumble back (nxnative's haptics sink), for the pad playing each player
            rumble = GameRumbleReceiver(path: path + ".rumble") { [weak self] player, strong, weak in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.onRumble?(game, player, strong, weak) } }
            }
            if let rumble { env["NXL_RUMBLE_SOCK"] = rumble.path } else { log.error("rumble socket did not open: no rumble") }
        }
        // the Mac's own Xbox / PlayStation controllers by label: dmhost has no setting for it, NXRemote swaps them
        if faceButtons() == .label {
            if let dylib = Self.remoteLibraryURL {
                env["NXL_SWAP_FACE"] = "1"
                env["DYLD_INSERT_LIBRARIES"] = dylib.path
            } else {
                log.error("libNXRemote.dylib not found: the Mac's controllers keep Switch positions")
            }
        }
        p.environment = env
        p.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.ended(game) }
        }
        do { try p.run() } catch { rumble?.stop(); throw error }
        var s = Session(game: game, process: p, remoteSocket: socketPath, screen: stream?.screen, streamed: stream != nil)
        s.rumble = rumble
        sessions[game.id] = s
        history.started(game)
        watchStart(game, background: stream?.screen != nil, display: display)
        log.info("started \(game.name, privacy: .public) (\(game.id, privacy: .public)) streamed=\(stream != nil)")
        return s
    }

    /// Opens a MacNativeGames game with the shared defaults, its language and cloud saves in the environment, once its
    /// old saves are where it reads them. A streamed one gets the client's controller from the DSU server and opens in
    /// the background, taking controller input there (`TOTK_ASSUME_FOCUS`: it holds only while the window never becomes
    /// key, so the app must not be activated).
    private func launchMacNative(_ game: Game, stream: StreamOptions?, display: CGDirectDisplayID?) -> Session {
        var env = defaults.launchEnvironment(for: game)
        env.merge(defaults.cloudEnvironment(for: game)) { _, new in new }
        // its own controllers by label, while its controller type is Auto (the DSU pad gets the layout from its sink)
        if faceButtons() == .label { env["TOTK_FACE_BUTTONS"] = "label" }
        // a stream's controller, or on the Mac the controllers read through SDL or Flydigi's protocol
        let dsu = stream.map(\.dsu) ?? localBridge?(true)?.dsu
        if let dsu {
            env["TOTK_DSU"] = dsu
            env["TOTK_DSU_SLOT"] = "0"
        }
        // the game's resolution follows the client for this launch; the player's saved choice stays for playing on the Mac
        if let height = stream?.clientHeight, let mng = game.mng, let canvas = mng.streamCanvas(forClientHeight: height) {
            env["TOTK_OUTPUT_RES"] = "\(canvas.width)x\(canvas.height)"
        }
        let background = stream != nil
        if background { env["TOTK_ASSUME_FOCUS"] = "1" }
        let fullScreen = env.removeValue(forKey: MacNativeGame.fullScreenEnv) == "1" && !background
        let aspect = env.removeValue(forKey: MacNativeGame.aspectEnv) ?? MacNativeGame.autoAspect
        // the display it opens on (the library's, else the main one)
        let screen = NSScreen.screens.first { $0.displayID == display } ?? NSScreen.screens.first
        if game.mng?.hasAspectSetting == true {
            switch aspect {
            case MacNativeGame.gameAspect: break   // the game's panel's
            case MacNativeGame.autoAspect:
                // the client's picture; on the Mac the display's
                let shape = if let stream, let w = stream.clientWidth, let h = stream.clientHeight {
                    MacNativeGame.aspect(width: Double(w), height: Double(h))
                } else {
                    screen.flatMap(MacNativeGame.aspect(of:))
                }
                if let shape {
                    env["TOTK_ASPECT"] = shape
                    log.info("\(game.name, privacy: .public): aspect ratio \(shape, privacy: .public), closest to its display")
                }
            default: env["TOTK_ASPECT"] = aspect
            }
        }
        // Auto resolution: what fits the client's picture, or on the Mac the display's pixels (below a notch)
        if let mng = game.mng {
            let height = stream?.clientHeight ?? screen.map { Int((($0.frame.height - $0.safeAreaInsets.top) * $0.backingScaleFactor).rounded()) }
            if let height {
                for (s, v) in GameSettingsStore(game: game).applyAutoResolution(height: height, ratio: mng.drawRatio(passed: env["TOTK_ASPECT"])) {
                    log.info("\(game.name, privacy: .public): resolution \(s.env, privacy: .public) = \(v, privacy: .public), fits a \(height)-line picture")
                }
            }
        }
        // automated tests only: a profile copy and no cloud sync, and the user's saves left alone
        let test = Self.testGameEnvironment
        env.merge(test) { _, new in new }
        defaults.apply(to: game)
        let sync: Bool, cloud: String?
        if case .on(let folder) = defaults.cloudMode(for: game) { sync = true; cloud = folder }
        else { sync = false; cloud = defaults.cloudFolder.isEmpty ? nil : defaults.cloudFolder }
        let libraries = [game.libraryFolder] + libraryFolders().filter { $0.standardizedFileURL != game.libraryFolder.standardizedFileURL }
        let session = Session(game: game, process: nil, remoteSocket: nil, screen: stream?.screen, dsu: dsu, streamed: stream != nil)
        sessions[game.id] = session
        history.started(game)
        watchStart(game, background: background, fullScreen: fullScreen, display: display)
        log.info("starting \(game.name, privacy: .public) (\(game.id, privacy: .public)) with \(env.keys.sorted().joined(separator: " "), privacy: .public)")
        Task { @MainActor in
            if let mng = game.mng { await Task.detached { mng.declineShaderContributionIfUnasked() }.value }
            let note = test.isEmpty ? await Task.detached(priority: .userInitiated) {
                MacNativeSaves.prepare(game: game, sync: sync, cloud: cloud, libraries: libraries)
            }.value : "test environment, saves left alone"
            if let note { log.info("\(game.name, privacy: .public) saves: \(note, privacy: .public)") }
            guard sessions[game.id]?.token == session.token else { return }   // stopped meanwhile
            let config = NSWorkspace.OpenConfiguration()
            config.environment = env
            config.activates = !background
            do {
                let app = try await NSWorkspace.shared.openApplication(at: game.bundleURL, configuration: config)
                guard sessions[game.id]?.token == session.token else { return }
                sessions[game.id]?.pid = app.processIdentifier
                if app.isTerminated { ended(game) }
            } catch {
                log.error("\(game.name, privacy: .public) did not start: \(error.localizedDescription, privacy: .public)")
                if sessions[game.id]?.token == session.token { ended(game) }
            }
        }
        return session
    }

    /// Quits a game; `then` runs once its process is gone (the in-game menu and the exit shortcut bring the library back
    /// then: before, macOS still had the game's full-screen Space to leave, and it went to another app's).
    func stop(_ game: Game, then: (@MainActor () -> Void)? = nil) {
        if game.mng != nil, hostApp(for: game) == nil, sessions[game.id]?.pid == nil {
            ended(game)   // still moving saves: it does not start
            then?()
            return
        }
        if let host = hostApp(for: game) {
            if let then { whenGone[host.processIdentifier] = then }
            host.terminate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                if let host = self?.hostApp(for: game), !host.isTerminated { host.forceTerminate() }
            }
        } else if let p = sessions[game.id]?.process, p.isRunning {
            p.terminate()
            if let then { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { then() } } }
        } else {
            then?()
        }
    }

    /// What runs when a game's process quits (stop's `then`), by its process id.
    @ObservationIgnored private var whenGone: [pid_t: @MainActor () -> Void] = [:]

    func activate(_ game: Game) {
        hostApp(for: game)?.activate()
    }

    /// The running game host (dmhost shares the game's bundle identifier); a MacNativeGames game's own process.
    func hostApp(for game: Game) -> NSRunningApplication? {
        let executable = game.mng?.executable ?? "dmhost"
        return NSRunningApplication.runningApplications(withBundleIdentifier: game.bundleID).first {
            $0.executableURL?.lastPathComponent == executable && !$0.isTerminated
        }
    }

    // MARK: starting

    /// Follows a start until the game's window shows (then brings the game to the front) or nxnative gives up. The first
    /// start of a new build can take a while: macOS verifies the app before it runs. A game started in the `background`
    /// stays there: if it put itself in front (dmhost does), the app that was in front gets it back.
    private func watchStart(_ game: Game, background: Bool = false, fullScreen: Bool = false, display: CGDirectDisplayID? = nil) {
        starting[game.id] = Date()
        let front = background ? NSWorkspace.shared.frontmostApplication : nil
        Task { @MainActor in
            defer { starting[game.id] = nil; if starting.isEmpty { verifying = false } }
            while sessions[game.id] != nil {
                if let host = hostApp(for: game), Self.hasWindow(pid: host.processIdentifier) {
                    if !background {
                        host.activate()
                        let pid = host.processIdentifier
                        if display != nil || fullScreen {
                            Task {
                                if let display {
                                    await place(game, pid: pid, on: display)
                                    await bringForward(game, host: host)
                                }
                                if fullScreen { await enterFullScreen(game, pid: pid) }
                            }
                        }
                    }
                    else if let front, front != host { Task { await keepBehind(game, host: host, front: front) } }
                    return
                }
                let v = Self.verificationShown()
                if v != verifying { verifying = v }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    /// Puts a game played on the Mac on the library's display, if it did not open there (MacNativeGames builds open on
    /// the main display; dmhost is told with `DM_SCREEN`). A game already in full screen elsewhere stays there.
    private func place(_ game: Game, pid: pid_t, on display: CGDirectDisplayID) async {
        if GameWindowPlacement.isOn(display, pid: pid) { return }
        let name = NSScreen.screens.first { $0.displayID == display }?.localizedName ?? "display \(display)"
        if await GameWindowPlacement.move(pid: pid, to: display) {
            log.info("\(game.name, privacy: .public) moved to \(name, privacy: .public), the library's display")
        } else {
            log.error("\(game.name, privacy: .public) could not be moved to \(name, privacy: .public): \(AXIsProcessTrusted() ? "the window did not move" : "Accessibility is not allowed", privacy: .public)")
        }
    }

    /// After a move the game can be left behind the library, or on a Space of its display that does not show (behind
    /// the library's full screen): activating it again from the front shows its Space. NX Launcher+ comes forward
    /// first, since macOS lets only the app in front hand activation on.
    private func bringForward(_ game: Game, host: NSRunningApplication) async {
        let pid = host.processIdentifier
        for attempt in 0..<4 {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            if front && GameWindowPlacement.isOnScreen(pid: pid) { return }
            log.info("\(game.name, privacy: .public) not in view after the move (front: \(front), try \(attempt + 1)): activating it again")
            NSApp.comeToFront()
            try? await Task.sleep(for: .milliseconds(150))
            host.activate()
            GameWindowPlacement.raise(pid: pid)
            try? await Task.sleep(for: .milliseconds(500))
        }
        log.error("\(game.name, privacy: .public) is still not in view on its display")
    }

    /// A MacNativeGames game's Display mode: it opens in a window whatever it is told.
    private func enterFullScreen(_ game: Game, pid: pid_t) async {
        if await GameWindowPlacement.enterFullScreen(pid: pid) {
            log.info("\(game.name, privacy: .public) in full screen")
        } else {
            log.error("\(game.name, privacy: .public) stays in a window: \(AXIsProcessTrusted() ? "full screen was not taken" : "Accessibility is not allowed", privacy: .public)")
        }
    }

    /// dmhost puts itself in front as its window shows, and a game may do it again while it starts: for the first
    /// seconds of a game started in the background, the app that was in front gets the front back each time.
    private func keepBehind(_ game: Game, host: NSRunningApplication, front: NSRunningApplication) async {
        var handed = 0
        for _ in 0..<60 where sessions[game.id] != nil && !front.isTerminated {
            if NSWorkspace.shared.frontmostApplication == host {
                Self.bringToFront(front)
                handed += 1
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        if handed > 0 {
            log.info("\(game.name, privacy: .public) came to the front \(handed) time(s) while starting; \(front.localizedName ?? "the app before", privacy: .public) got it back")
        }
    }

    /// From the background, `activate()` is only a request macOS turns down; Accessibility's frontmost is obeyed.
    private static func bringToFront(_ app: NSRunningApplication) {
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        if !AXIsProcessTrusted() || AXUIElementSetAttributeValue(ax, kAXFrontmostAttribute as CFString, kCFBooleanTrue) != .success {
            app.activate()
        }
    }

    /// Waits for the game host and its window (as long as the game is still starting, up to `limit`).
    func waitUntilOnScreen(_ game: Game, limit: TimeInterval = 600) async throws -> NSRunningApplication {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if let host = hostApp(for: game), Self.hasWindow(pid: host.processIdentifier) { return host }
            if sessions[game.id] == nil && hostApp(for: game) == nil { throw StreamError("\(game.name) quit while starting") }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw StreamError("\(game.name) did not start")
    }

    /// A normal window of `pid` that is big enough to be the game's.
    static func hasWindow(pid: pid_t) -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { w in
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: Any] else { return false }
            return (b["Width"] as? Double ?? 0) > 200 && (b["Height"] as? Double ?? 0) > 150
        }
    }

    /// The first-launch check's progress window ("Verifying …") is CoreServicesUIAgent's.
    static func verificationShown() -> Bool {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { ($0[kCGWindowOwnerName as String] as? String) == "CoreServicesUIAgent" }
    }

    private func ended(_ game: Game) {
        guard let s = sessions.removeValue(forKey: game.id) else { return }
        history.ended(game, after: Date().timeIntervalSince(s.started))
        if let sock = s.remoteSocket { unlink(sock) }
        s.rumble?.stop()
        log.info("\(game.name, privacy: .public) exited (\(s.process.map { "\($0.terminationStatus)" } ?? "app", privacy: .public))")
        onExit?(game)
    }

    /// `NXL_TEST_GAME_ENV="K=V;K=V"` (automated tests only, like `NXL_TEST_PIN`): added to a MacNativeGames game's
    /// environment, e.g. `TOTK_PROFILE_DIR` on a copy and `TOTK_CLOUD_SAVE_DIR=0`, so a test never syncs or touches the
    /// player's saves (the save preparation is skipped).
    static var testGameEnvironment: [String: String] {
        guard let raw = ProcessInfo.processInfo.environment["NXL_TEST_GAME_ENV"], !raw.isEmpty else { return [:] }
        var env: [String: String] = [:]
        for pair in raw.split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2, !kv[0].isEmpty { env[kv[0]] = kv[1] }
        }
        return env
    }

    /// Per game and user, so a restarted launcher finds the input bridge of a game it streamed before.
    static func remoteSocketPath(for game: Game) -> String { "/tmp/nxlauncher-\(getuid())-\(game.id).sock" }

    static var remoteLibraryURL: URL? {
        let candidates = [
            Bundle.main.privateFrameworksURL?.appendingPathComponent("libNXRemote.dylib"),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("libNXRemote.dylib"),
        ]
        return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}
