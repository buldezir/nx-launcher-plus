import AppKit
import Foundation
import Observation
import os

let log = Logger(subsystem: "nxlauncherplus", category: "app")

/// Starts games through their own `nxnative` (with `--no-launcher`, so the saved choices apply without its settings
/// window), with the shared defaults and cloud saves in the environment, and tracks them until they exit. A streamed launch also injects NXRemote into the game host so remote
/// controllers reach it, and keeps the game focused while another app is in front.
@Observable
@MainActor
final class GameRunner {
    struct Session: Identifiable {
        let game: Game
        let process: Process
        let remoteSocket: String?
        let started = Date()
        var id: String { game.id }
        var streamed: Bool { remoteSocket != nil }
    }

    struct StreamOptions {
        var fullscreen: Bool = false
    }

    private(set) var sessions: [String: Session] = [:]
    /// Games started but not on screen yet (title ID → when): nxnative is up, the game window is not.
    private(set) var starting: [String: Date] = [:]
    /// macOS shows its first-launch "Verifying…" window while a game starts.
    private(set) var verifying = false
    @ObservationIgnored var onExit: ((Game) -> Void)?
    @ObservationIgnored private let defaults: GameDefaults
    @ObservationIgnored private let history: PlayHistory

    /// Bumped when any app launches or quits, so views asking `isRunning` refresh for games started elsewhere too.
    private(set) var appsChanged = 0
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init(defaults: GameDefaults, history: PlayHistory) {
        self.defaults = defaults; self.history = history
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appsChanged &+= 1 }
            })
        }
    }

    func isRunning(_ game: Game) -> Bool {
        _ = appsChanged
        return sessions[game.id] != nil || hostApp(for: game) != nil
    }

    @discardableResult
    func launch(_ game: Game, stream: StreamOptions? = nil) throws -> Session {
        if let existing = sessions[game.id] { activate(game); return existing }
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
        if let stream {
            let path = Self.remoteSocketPath(for: game)
            socketPath = path
            env["NXL_REMOTE_SOCK"] = path
            env["DM_FOCUS_KEEP"] = "1"
            if stream.fullscreen { env["DM_FULLSCREEN"] = "1" }
            if let dylib = Self.remoteLibraryURL { env["DYLD_INSERT_LIBRARIES"] = dylib.path }
            else { log.error("libNXRemote.dylib not found: remote controllers will not reach the game") }
        }
        p.environment = env
        p.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.ended(game) }
        }
        try p.run()
        let s = Session(game: game, process: p, remoteSocket: socketPath)
        sessions[game.id] = s
        history.started(game)
        watchStart(game)
        log.info("started \(game.name, privacy: .public) (\(game.id, privacy: .public)) streamed=\(stream != nil)")
        return s
    }

    func stop(_ game: Game) {
        if let host = hostApp(for: game) {
            host.terminate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                if let host = self?.hostApp(for: game), !host.isTerminated { host.forceTerminate() }
            }
        } else if let s = sessions[game.id], s.process.isRunning {
            s.process.terminate()
        }
    }

    func activate(_ game: Game) {
        hostApp(for: game)?.activate()
    }

    /// The running game host (dmhost shares the game's bundle identifier).
    func hostApp(for game: Game) -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: game.bundleID).first {
            $0.executableURL?.lastPathComponent == "dmhost" && !$0.isTerminated
        }
    }

    // MARK: starting

    /// Follows a start until the game's window shows (then brings the game to the front) or nxnative gives up. The first
    /// start of a new build can take a while: macOS verifies the app before it runs.
    private func watchStart(_ game: Game) {
        starting[game.id] = Date()
        Task { @MainActor in
            defer { starting[game.id] = nil; if starting.isEmpty { verifying = false } }
            while sessions[game.id] != nil {
                if let host = hostApp(for: game), Self.hasWindow(pid: host.processIdentifier) {
                    host.activate()
                    return
                }
                let v = Self.verificationShown()
                if v != verifying { verifying = v }
                try? await Task.sleep(for: .milliseconds(300))
            }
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
        log.info("\(game.name, privacy: .public) exited (\(s.process.terminationStatus))")
        onExit?(game)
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
