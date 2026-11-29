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
    private(set) var pads: [LocalPad] = []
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
    @ObservationIgnored private var faceButtons: () -> FaceButtonLayout = { .position }
    @ObservationIgnored private var dsu: DSUServer?
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var started = false
    @ObservationIgnored private var batteryTimer: Timer?

    init() {
        backend = UserDefaults.standard.string(forKey: "controllers.backend").flatMap(ControllerBackend.init(rawValue:)) ?? .systemFlydigi
        hub.onPadsChanged = { [weak self] list in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.padsChanged(list) } }
        }
    }

    func start(navigator: GamepadNavigator, runner: GameRunner, faceButtons: @escaping () -> FaceButtonLayout,
               onExitCombo: @escaping @MainActor () -> Void) {
        self.navigator = navigator
        self.runner = runner
        self.faceButtons = faceButtons
        hub.onExitCombo = { DispatchQueue.main.async { MainActor.assumeIsolated { onExitCombo() } } }
        // menu actions only while the launcher is in front, as for GameController pads
        hub.setLauncher(LauncherInputSink { [weak navigator] action, pressed in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let navigator, !pressed || NSApp.isActive else { return }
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
        flydigi?.stop(); flydigi = nil
        sdl?.stop(); sdl = nil
    }

    /// For a game started on the Mac (not from a stream): whether to load NXRemote into an nxnative game, and the DSU
    /// server a MacNativeGames game reads these controllers from. Nil with GameController alone.
    func launchBridge(macNative: Bool) -> (nxRemote: Bool, dsu: String?)? {
        guard backend != .system else { return nil }
        guard macNative else { return (true, nil) }
        if dsu == nil {
            do { dsu = try DSUServer(alwaysConnected: false) } catch {
                log.error("local DSU server: \(error.localizedDescription, privacy: .public)")
            }
        }
        return dsu.map { (false, $0.endpoint) }
    }

    func setExitCombo(_ c: ControllerExitCombo) { hub.setExitCombo(c) }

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
        log.info("controllers: \(self.backend.title, privacy: .public)")
    }

    private func refreshSystemPads() {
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
            _ = runner?.sessions
        } onChange: { [weak self] in
            Task { @MainActor in self?.routeToGame(); self?.observeSessions() }
        }
        routeToGame()
    }

    /// The game in front gets the pads, if it was started on the Mac with an input bridge.
    private func routeToGame() {
        guard let runner else { return }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let layout = faceButtons()
        for s in runner.sessions.values where !s.streamed {
            guard let host = runner.hostApp(for: s.game), host.processIdentifier == front else { continue }
            if let sock = s.remoteSocket {
                hub.setGame(GameInputSink(socketPath: sock, faceButtons: layout), key: "nx:\(sock):\(layout)")
                return
            }
            if let endpoint = s.dsu, let dsu, dsu.endpoint == endpoint {
                hub.setGame(DSUInputSink(server: dsu, keyboardMouse: nil, faceButtons: layout), key: "dsu:\(endpoint):\(layout)")
                return
            }
        }
        hub.setGame(nil, key: nil)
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
