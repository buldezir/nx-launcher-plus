import AppKit
import Foundation
import GameController
import Observation

/// What reads the Mac's own controllers.
enum ControllerBackend: String, CaseIterable, Sendable {
    /// macOS's GameController framework only.
    case system
    /// GameController, plus Flydigi controllers through their vendor protocol (Vader 5 Pro, Apex 6).
    case systemFlydigi
    /// SDL3 reads every controller, including Flydigi's and many more HID pads macOS does not know.
    case sdl

    var title: String {
        switch self {
        case .system: "macOS"
        case .systemFlydigi: "macOS + Flydigi"
        case .sdl: "SDL"
        }
    }

    var detail: String {
        switch self {
        case .system: "Only the controllers macOS supports (Xbox, PlayStation, Switch, MFi)."
        case .systemFlydigi: "Also Flydigi controllers (Vader 5 Pro, Apex 6), read through Flydigi's own protocol with gyro and back paddles."
        case .sdl: "SDL reads every controller, including Flydigi's and many other pads macOS does not support."
        }
    }
}

/// The Mac's controllers that macOS's GameController framework does not give us: read through Flydigi's vendor
/// protocol or SDL (Settings › Controllers). They drive the launcher like any controller, quit the game in front with
/// the exit combo, and reach the game in front: nxnative games through NXRemote (injected at launch), MacNativeGames
/// through a DSU server of their own. Games started from a stream get the client's controllers instead.
@Observable
@MainActor
final class LocalControllers {
    var backend: ControllerBackend {
        didSet {
            guard backend != oldValue else { return }
            UserDefaults.standard.set(backend.rawValue, forKey: "controllers.backend")
            apply()
        }
    }
    /// Games get Xbox and PlayStation controllers' face buttons by label (the button marked A is Switch A), not by
    /// position (the bottom one is Switch B, as on a Switch). Every way a controller reaches a game follows it: a
    /// stream's controllers, SDL / Flydigi pads, a MacNativeGames game's own controllers (`TOTK_FACE_BUTTONS`) and an
    /// nxnative game's (NXRemote swaps them in its process). Nintendo controllers keep their labels either way.
    var swapFaceButtons: Bool {
        didSet { UserDefaults.standard.set(swapFaceButtons, forKey: "controllers.swapFaceButtons") }
    }
    var faceButtons: FaceButtonLayout { swapFaceButtons ? .label : .position }
    /// MacNativeGames games opened from Finder or the Dock get these controllers too, while NX Launcher+ runs: their own
    /// DSU setting points at its DSU server (MacNativeBridgeFiles), which is up from the start, and the pads go to such
    /// a game while it is in front. A start from NX Launcher+ gets them either way.
    var bridgeOutside: Bool {
        didSet {
            guard bridgeOutside != oldValue else { return }
            UserDefaults.standard.set(bridgeOutside, forKey: "controllers.bridgeOutside")
            applyBridge()
        }
    }
    /// The library's games, for their DSU settings (set by the app).
    @ObservationIgnored var games: () -> [Game] = { [] }
    private(set) var pads: [LocalPad] = []
    /// The in-game menu is open: the game gets none of these pads meanwhile (the menu does).
    var menuOpen = false {
        didSet { if menuOpen != oldValue { routeToGame() } }
    }
    /// The pads GameController reads (not while SDL reads everything), for their batteries in the UI.
    private(set) var systemPads: [LocalPad] = []
    /// Every controller connected to the Mac, GameController's first.
    var connected: [LocalPad] { systemPads + pads }
    /// SDL could not start.
    private(set) var problem: String?

    @ObservationIgnored let hub = LocalControllerHub()
    @ObservationIgnored private var flydigi: FlydigiControllers?
    @ObservationIgnored private var sdl: SDLControllers?
    @ObservationIgnored private weak var navigator: GamepadNavigator?
    @ObservationIgnored private weak var runner: GameRunner?
    @ObservationIgnored private var dsu: DSUServer?
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var started = false
    @ObservationIgnored private var batteryTimer: Timer?
    /// The game that gets these pads through NXRemote, whose rumble they play; another one (or none) stops it.
    @ObservationIgnored private var rumbleGame: String? {
        didSet { if rumbleGame != oldValue { stopRumble() } }
    }
    @ObservationIgnored private var rumbling: Set<UInt64> = []

    init() {
        let d = UserDefaults.standard
        backend = d.string(forKey: "controllers.backend").flatMap(ControllerBackend.init(rawValue:)) ?? .systemFlydigi
        // it was the stream's "Xbox / PlayStation face buttons" choice before it applied everywhere
        swapFaceButtons = d.object(forKey: "controllers.swapFaceButtons") as? Bool ?? (d.string(forKey: "stream.faceButtons") == "label")
        bridgeOutside = d.object(forKey: "controllers.bridgeOutside") as? Bool ?? true
        hub.onPadsChanged = { [weak self] list in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.padsChanged(list) } }
        }
    }

    func start(navigator: GamepadNavigator, runner: GameRunner, onTrigger: @escaping @MainActor () -> Void,
               onGuide: @escaping @MainActor () -> Void) {
        self.navigator = navigator
        self.runner = runner
        hub.onTrigger = { DispatchQueue.main.async { MainActor.assumeIsolated { onTrigger() } } }
        hub.onGuide = { DispatchQueue.main.async { MainActor.assumeIsolated { onGuide() } } }
        // menu actions only while the launcher is in front, as for GameController pads
        hub.setLauncher(LauncherInputSink { [weak navigator] action, pressed in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let navigator, !pressed || navigator.listening else { return }
                    navigator.remote(action, pressed: pressed)
                }
            }
        })
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.routeToGame() }
        })
        for name in [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshSystemPads() }
            })
        }
        // GameController's battery changes without a notification; a minute apart is plenty
        batteryTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSystemPads() }
        }
        started = true
        observeSessions()
        apply()
    }

    /// The app quits: Flydigi controllers are let go, so their XInput side works again.
    func stop() {
        stopRumble()
        flydigi?.stop(); flydigi = nil
        sdl?.stop(); sdl = nil
    }

    /// For a game started on the Mac (not from a stream): whether to load NXRemote into an nxnative game, and the DSU
    /// server a MacNativeGames game reads these controllers from. Nil with GameController alone.
    func launchBridge(macNative: Bool) -> (nxRemote: Bool, dsu: String?)? {
        guard backend != .system else { return nil }
        guard macNative else { return (true, nil) }
        return ensureDSU().map { (false, $0.endpoint) }
    }

    /// The DSU server MacNativeGames games started on the Mac read these controllers from: made when first needed, or
    /// at once when games opened elsewhere get them too.
    @discardableResult
    private func ensureDSU() -> DSUServer? {
        if dsu == nil {
            do { dsu = try DSUServer(alwaysConnected: false) } catch {
                log.error("local DSU server: \(error.localizedDescription, privacy: .public)")
            }
        }
        return dsu
    }

    /// Points every MacNativeGames game's own DSU setting at this server while games opened elsewhere get these
    /// controllers, and takes the setting away again when they do not (only where NX Launcher+ wrote it). The app calls
    /// it when the library changes.
    func keepBridgeFiles() {
        guard started else { return }
        let endpoint = backend != .system && bridgeOutside ? dsu?.endpoint : nil
        for game in games() {
            guard let mng = game.mng, mng.totkRuntime, mng.reads("dsu.txt") else { continue }
            MacNativeBridgeFiles.keep(mng, endpoint: endpoint)
        }
    }

    func setTrigger(_ t: OverlayTrigger) { hub.setTrigger(t) }

    /// An nxnative game's rumble for its player `player` (GameRunner, from NXRemote): the pad playing it plays it, while
    /// that game is the one getting these pads.
    func gameRumble(_ game: Game, player: Int, strong: Float, weak: Float) {
        guard rumbleGame == game.id, let id = hub.pad(forGamePlayer: player) else { return }
        if strong > 0 || weak > 0 { rumbling.insert(id) } else { rumbling.remove(id) }
        flydigi?.rumble(id, strong: strong, weak: weak)
        sdl?.rumble(id, strong: strong, weak: weak)
    }

    private func stopRumble() {
        for id in rumbling {
            flydigi?.rumble(id, strong: 0, weak: 0)
            sdl?.rumble(id, strong: 0, weak: 0)
        }
        rumbling.removeAll()
    }

    // MARK: -

    private func apply() {
        guard started else { return }
        flydigi?.stop(); flydigi = nil
        sdl?.stop(); sdl = nil
        problem = nil
        // with SDL, GameController's pads come through SDL too: the navigator lets go of them first
        navigator?.usesGameController = backend != .sdl
        switch backend {
        case .system: break
        case .systemFlydigi: flydigi = FlydigiControllers(hub: hub)
        case .sdl:
            do { sdl = try SDLControllers(hub: hub) } catch {
                problem = error.localizedDescription
                log.error("\(error.localizedDescription, privacy: .public)")
                navigator?.usesGameController = true
            }
        }
        refreshSystemPads()
        applyBridge()
        log.info("controllers: \(self.backend.title, privacy: .public)")
    }

    private func applyBridge() {
        guard started else { return }
        if backend != .system, bridgeOutside { ensureDSU() }
        keepBridgeFiles()
        routeToGame()
        if bridgeOutside, backend != .system, let dsu {
            log.info("games opened elsewhere read these controllers from \(dsu.endpoint, privacy: .public)")
        }
    }

    /// GameController's pads and their batteries, read again (the in-game menu shows them).
    func refreshSystemPads() {
        let list: [LocalPad] = backend == .sdl ? [] : GCController.controllers().filter { $0.extendedGamepad != nil }.map { c in
            let category = c.productCategory.lowercased()
            let kind: ControllerInfo.Kind = c.extendedGamepad is GCXboxGamepad ? .xbox
                : c.extendedGamepad is GCDualSenseGamepad || c.extendedGamepad is GCDualShockGamepad ? .playStation
                : category.contains("switch") || category.contains("joy-con") || category.contains("nintendo") ? .nintendo : .unknown
            return LocalPad(id: UInt64(UInt(bitPattern: ObjectIdentifier(c).hashValue)), name: c.vendorName ?? c.productCategory,
                            kind: kind, motion: c.motion != nil, systemVisible: true, battery: ControllerBattery.gameController(c.battery))
        }
        if list != systemPads { systemPads = list }
    }

    private func padsChanged(_ list: [LocalPad]) {
        pads = list
        navigator?.extraKind = list.first { $0.problem == nil }?.kind
        // App Nap would slow the reading down while a game is in front
        if !list.isEmpty, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                             reason: "Reading controllers")
        } else if list.isEmpty, let a = activity {
            ProcessInfo.processInfo.endActivity(a)
            activity = nil
        }
    }

    private func observeSessions() {
        withObservationTracking {
            _ = (runner?.sessions, swapFaceButtons)
        } onChange: { [weak self] in
            Task { @MainActor in self?.routeToGame(); self?.observeSessions() }
        }
        routeToGame()
    }

    /// The game in front gets the pads, if it was started on the Mac with an input bridge.
    private func routeToGame() {
        guard let runner, !menuOpen else { hub.setGame(nil, key: nil); rumbleGame = nil; return }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let layout = faceButtons
        for s in runner.sessions.values where !s.streamed {
            guard let host = runner.hostApp(for: s.game), host.processIdentifier == front else { continue }
            if let sock = s.remoteSocket {
                hub.setGame(GameInputSink(socketPath: sock, faceButtons: layout), key: "nx:\(sock):\(layout)")
                rumbleGame = s.rumble != nil ? s.game.id : nil
                return
            }
            rumbleGame = nil
            if let endpoint = s.dsu, let dsu, dsu.endpoint == endpoint {
                hub.setGame(DSUInputSink(server: dsu, keyboardMouse: nil, faceButtons: layout), key: "dsu:\(endpoint):\(layout)")
                return
            }
        }
        // a MacNativeGames game opened elsewhere, whose own DSU setting reads this server
        if backend != .system, bridgeOutside, let dsu, let app = NSWorkspace.shared.frontmostApplication,
           let mng = games().lazy.compactMap(\.mng).first(where: {
               $0.bundleID == app.bundleIdentifier && app.executableURL?.lastPathComponent == $0.executable
           }),
           !runner.sessions.values.contains(where: { $0.game.bundleID == mng.bundleID }),
           MacNativeBridgeFiles.points(mng, at: dsu.endpoint) {
            hub.setGame(DSUInputSink(server: dsu, keyboardMouse: nil, faceButtons: layout), key: "dsu:\(dsu.endpoint):\(layout)")
            rumbleGame = nil
            return
        }
        hub.setGame(nil, key: nil)
        rumbleGame = nil
    }
}

extension LocalPad {
    /// Settings' value column: the battery when it tells, else whether it gives input.
    var statusValue: String {
        if problem != nil { return "No input" }
        return battery.map { "Battery \($0.text)" } ?? "Connected"
    }

    /// What it does, for Settings.
    var summary: String {
        if let problem { return problem }
        if systemVisible { return "Drives the launcher; games read it through macOS." }
        return motion ? "Drives the launcher and the game in front, gyro included." : "Drives the launcher and the game in front."
    }
}

extension LocalControllers {
    static let bridgeNote = "MacNativeGames games opened from Finder or the Dock get these controllers too while NX Launcher+ runs: their own DSU setting points at it. A DSU setting you made in a game yourself stays."

    static let swapNote = "On: Xbox and PlayStation controllers press the Switch button their label names (A is A). Off: buttons keep the Switch's places (the bottom one is B). Nintendo controllers match their labels either way. Applies from a game's next start; a MacNativeGames game follows it while its own controller type is Auto."

    /// Settings' note under the choice: what it reads, and why SDL is not running.
    var backendNote: String {
        var note = backend.detail
        if backend != .system {
            note += " Games started here get them as player 1 onward (games started from a stream get the client's controllers)."
        }
        if let problem { note += " \(problem)" }
        return note
    }
}
