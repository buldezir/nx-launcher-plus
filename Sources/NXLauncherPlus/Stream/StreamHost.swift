import AppKit
import ApplicationServices
import Foundation
import Observation
import SwiftUI

/// Thread-safe copy of the stream settings for the engine's network threads.
final class SharedStreamSettings: @unchecked Sendable {
    private let lock = NSLock()
    private var _hostName = "Mac", _hevc = true, _cap = 80_000, _fullscreen = true, _desktop = true, _launcher = true
    private var _faceButtons = FaceButtonLayout.position
    var faceButtons: FaceButtonLayout { lock.withLock { _faceButtons } }
    var hostName: String { lock.withLock { _hostName } }
    var hevc: Bool { lock.withLock { _hevc } }
    var bitrateCap: Int { lock.withLock { _cap } }
    var fullscreen: Bool { lock.withLock { _fullscreen } }
    var offerDesktop: Bool { lock.withLock { _desktop } }
    var offerLauncher: Bool { lock.withLock { _launcher } }
    func update(hostName: String, hevc: Bool, cap: Int, fullscreen: Bool, desktop: Bool, launcher: Bool, faceButtons: FaceButtonLayout) {
        lock.withLock {
            _hostName = hostName; _hevc = hevc; _cap = cap; _fullscreen = fullscreen; _desktop = desktop; _launcher = launcher
            _faceButtons = faceButtons
        }
    }
}

/// The LAN streaming host as the UI sees it.
@Observable
@MainActor
final class StreamServer {
    let config = StreamConfig()
    private(set) var enabled: Bool
    private(set) var statusText = "Off"
    private(set) var isStreaming = false
    private(set) var addresses: [String] = []
    private(set) var pairedClients: [PairedClient] = []
    private(set) var pairingRequest: PairingRequest?
    private(set) var lastError: String?
    private(set) var permissionsMissing: [StreamPermission] = []
    private(set) var controllers: [ControllerInfo] = []
    /// The client streams the launcher app ("NX Launcher+"): games started in it switch the stream to themselves.
    private(set) var launcherActive = false
    /// The game the streamed launcher started, and whether the stream shows it (else the launcher).
    private(set) var launcherGame: Game?
    private(set) var launcherInGame = false
    var launcherStreaming: Bool { launcherActive && isStreaming }
    var hostName: String { config.hostName }

    /// Set by the app: the big-screen view's input, and a way to open the library window when it was closed.
    @ObservationIgnored var navigator: GamepadNavigator?
    @ObservationIgnored var exitCombos: ExitCombos?
    @ObservationIgnored var openLibrary: (() -> Void)?
    @ObservationIgnored private var pendingLaunch: String?
    @ObservationIgnored private var savedLibraryFrame: NSRect?
    @ObservationIgnored private var savedLibraryStyle: NSWindow.StyleMask?

    @ObservationIgnored let library: GameLibrary
    /// Its face-button choice applies to streamed games too.
    @ObservationIgnored let localControllers: LocalControllers
    @ObservationIgnored let runner: GameRunner
    @ObservationIgnored private var core: StreamCore?
    @ObservationIgnored private let shared = SharedStreamSettings()
    @ObservationIgnored private var pinContinuation: CheckedContinuation<(pin: String, name: String)?, Never>?
    @ObservationIgnored private var pairingPanel: NSPanel?
    @ObservationIgnored private var permissionTimer: Timer?
    @ObservationIgnored private var runningApp: String?
    /// The displays streamed games play on, and the DSU server MacNativeGames games read the controller from.
    @ObservationIgnored private let displays = StreamDisplays()
    @ObservationIgnored private var dsuServer: DSUServer?
    /// The client's picture, from the last launch or resume: a stream display is made this size.
    @ObservationIgnored private var clientMode = StreamDisplays.Mode(width: 1920, height: 1080, refresh: 60)

    init(library: GameLibrary, runner: GameRunner, controllers: LocalControllers) {
        self.library = library
        self.runner = runner
        self.localControllers = controllers
        enabled = UserDefaults.standard.bool(forKey: "stream.enabled")
        syncSettings()
        observeConfig()
        refreshPermissions()
        runner.onExit = { [weak self] game in
            guard let self else { return }
            if self.launcherActive, self.launcherGame?.id == game.id {
                self.launcherGame = nil
                if self.launcherInGame { self.returnToLauncher() }
                return
            }
            guard let core = self.core, case .game(let g)? = core.currentApp?.kind, g.id == game.id else { return }
            core.appExited()
        }
    }

    // MARK: lifecycle

    func setEnabled(_ on: Bool) {
        enabled = on
        UserDefaults.standard.set(on, forKey: "stream.enabled")
        if on { start() } else { stop() }
    }

    func start() {
        guard core == nil else { return }
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        do {
            let identity = try ServerIdentity.loadOrCreate()
            let c = StreamCore(identity: identity, hooks: makeHooks())
            try c.start()
            core = c
            pairedClients = c.paired.all
            addresses = NetInfo.ipv4Addresses()
            lastError = nil
            statusText = "Ready"
        } catch {
            lastError = error.localizedDescription
            statusText = "Not running"
            core?.stop(); core = nil
        }
        refreshPermissions()
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPermissions(); self?.addresses = NetInfo.ipv4Addresses() }
        }
    }

    func stop() {
        cancelPairing()
        let c = core
        core = nil
        c?.stop()
        permissionTimer?.invalidate(); permissionTimer = nil
        isStreaming = false
        statusText = "Off"
    }

    func endSession() { core?.endStreamFromHost() }

    // MARK: pairing

    func submitPIN(_ pin: String) {
        let name = pairingRequest?.clientName ?? "Moonlight"
        pinContinuation?.resume(returning: (pin, name))
        pinContinuation = nil
        closePairingPanel()
    }

    func cancelPairing() {
        pinContinuation?.resume(returning: nil)
        pinContinuation = nil
        closePairingPanel()
    }

    func unpair(_ c: PairedClient) {
        core?.unpair(fingerprint: c.fingerprint)
        pairedClients.removeAll { $0.id == c.id }
    }

    private func askPIN(device: String, address: String) async -> (pin: String, name: String)? {
        // automated tests only: answer the PIN prompt from the environment
        if let pin = ProcessInfo.processInfo.environment["NXL_TEST_PIN"] { return (pin, device) }
        pinContinuation?.resume(returning: nil)   // one prompt at a time; a newer request replaces an older one
        let result = await withCheckedContinuation { (cont: CheckedContinuation<(pin: String, name: String)?, Never>) in
            pinContinuation = cont
            pairingRequest = PairingRequest(clientName: device, address: address)
            showPairingPanel()
            let req = pairingRequest?.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [weak self] in
                if self?.pairingRequest?.id == req { self?.cancelPairing() }
            }
        }
        return result
    }

    private func showPairingPanel() {
        guard let req = pairingRequest else { return }
        let panel = pairingPanel ?? NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 280),
                                            styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        panel.title = "Pair Device"
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.contentViewController = NSHostingController(rootView: PairingSheet(request: req).environment(self))
        panel.center()
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        pairingPanel = panel
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.pinContinuation != nil { self?.cancelPairing() } }
        }
    }

    private func closePairingPanel() {
        pairingRequest = nil
        if let p = pairingPanel { NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: p); p.orderOut(nil) }
    }

    // MARK: permissions

    func openPrivacySettings(_ p: StreamPermission) {
        switch p {
        case .screenRecording:
            CGRequestScreenCaptureAccess()
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        case .accessibility:
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }

    private func refreshPermissions() {
        let missing = StreamPermission.allCases.filter { !$0.isGranted }
        if missing != permissionsMissing { permissionsMissing = missing }
    }

    // MARK: engine hooks

    private func observeConfig() {
        withObservationTracking {
            _ = (config.hostName, config.preferHEVC, config.maxBitrateKbps, config.fullscreenGames, config.offerDesktop,
                 config.offerLauncher, localControllers.swapFaceButtons, config.virtualDisplay)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let renamed = self.shared.hostName != self.config.hostName
                self.syncSettings()
                self.observeConfig()
                if !self.config.virtualDisplay { self.releaseDisplaysIfUnused() }
                if renamed, self.core != nil, !self.isStreaming { self.stop(); self.start() }   // re-advertise under the new name
            }
        }
    }

    private func syncSettings() {
        shared.update(hostName: config.hostName, hevc: config.preferHEVC, cap: config.maxBitrateKbps,
                      fullscreen: config.fullscreenGames, desktop: config.offerDesktop, launcher: config.offerLauncher,
                      faceButtons: localControllers.faceButtons)
    }

    private func makeHooks() -> StreamHooks {
        let shared = self.shared
        return StreamHooks(
            hostName: { shared.hostName },
            hevcAllowed: { shared.hevc },
            bitrateCap: { shared.bitrateCap },
            apps: { [weak self] in
                await MainActor.run {
                    var apps = shared.offerLauncher ? [StreamApp.launcher()] : []
                    apps += (self?.library.games ?? []).map(StreamApp.game)
                    if shared.offerDesktop { apps.append(.desktop()) }
                    return apps
                }
            },
            boxArt: { app in await MainActor.run { BoxArt.png(for: app) } },
            requestPIN: { [weak self] device, address, _ in
                guard let self else { return nil }
                return await self.askPIN(device: device, address: address)
            },
            startApp: { [weak self] app, params in
                guard let self else { throw StreamError("shutting down") }
                return try await self.startApp(app, params: params, fullscreen: shared.fullscreen, faceButtons: shared.faceButtons)
            },
            quitApp: { [weak self] app in
                await MainActor.run {
                    switch app.kind {
                    case .game(let g): self?.runner.stop(g)
                    case .launcher:
                        // quitting the launcher app from the client (Nightjar's close, Moonlight's Quit) quits its game too
                        if let game = self?.launcherGame, self?.runner.isRunning(game) == true { self?.runner.stop(game) }
                        self?.endLauncherSession()
                    case .desktop: break
                    }
                }
            },
            captureLost: { [weak self] in
                await self?.recoverCapture()
            },
            changed: { [weak self] event in
                Task { @MainActor in self?.handle(event) }
            }
        )
    }

    private func startApp(_ app: StreamApp, params: LaunchParams, fullscreen: Bool, faceButtons: FaceButtonLayout) async throws -> (CaptureTarget, InputSink) {
        if params.width > 0, params.height > 0 {
            clientMode = StreamDisplays.Mode(width: params.width, height: params.height, refresh: max(60, params.fps))
        }
        switch app.kind {
        case .desktop:
            if !AXIsProcessTrusted() { lastError = "Allow Accessibility for keyboard and mouse on the desktop." }
            let display = CGMainDisplayID()
            return (.display(display), DesktopInputSink(display: display))
        case .launcher:
            launcherActive = true
            let window = try await showLauncherWindow(aspect: Double(params.width) / Double(max(params.height, 1)))
            // resuming while a game started from the launcher runs: back into that game
            if launcherInGame, let game = launcherGame, runner.isRunning(game) {
                let (t, s) = try await startGame(game, fullscreen: fullscreen, faceButtons: faceButtons)
                return (t, gameSink(s, game: game, home: true))
            }
            launcherInGame = false
            return (.windowID(window), launcherSink())
        case .game(let game):
            let (t, s) = try await startGame(game, fullscreen: fullscreen, faceButtons: faceButtons)
            return (t, gameSink(s, game: game, home: false))
        }
    }

    // MARK: streamed launcher

    /// Starts `game` from the streamed launcher and switches the stream to it (or back into it, when it runs already).
    func playFromLauncher(_ game: Game) {
        guard launcherActive, let core, pendingLaunch != game.id else { return }   // already on its way
        pendingLaunch = game.id
        Task { @MainActor in
            defer { pendingLaunch = nil }
            do {
                let (t, s) = try await startGame(game, fullscreen: shared.fullscreen, faceButtons: shared.faceButtons)
                launcherGame = game
                launcherInGame = true
                await core.switchTarget(t, sink: gameSink(s, game: game, home: true))
                log.info("launcher stream: playing \(game.name, privacy: .public)")
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    /// End Stream on the streamed launcher: the client disconnects and the session ends; a game keeps running.
    func endLauncherStream() {
        guard launcherActive else { return }
        log.info("launcher stream: ended from the launcher")
        core?.appExited()
    }

    /// The stream shows the launcher again; the game keeps running (Resume picks it up).
    func returnToLauncher() {
        guard launcherActive, let core, let w = libraryWindow() else { return }
        launcherInGame = false
        w.orderFrontRegardless()
        NSApp.activate()
        let sink = launcherSink()
        Task { await core.switchTarget(.windowID(CGWindowID(w.windowNumber)), sink: sink) }
        log.info("launcher stream: back to the launcher")
    }

    /// The streamed game's window went away: the stream goes back to the launcher.
    /// The captured window went away. A game going full screen (or changing mode) replaces its window: while the game
    /// runs, follow it to the new one. A game that quit falls back to the launcher (launcher streams) or ends the stream.
    private func recoverCapture() async -> (CaptureTarget, InputSink)? {
        let game: Game?
        if launcherActive { game = launcherInGame ? launcherGame : nil }
        else if case .game(let g)? = core?.currentApp?.kind { game = g }
        else { game = nil }
        if let game, runner.isRunning(game) {
            do {
                let (t, s) = try await startGame(game, fullscreen: shared.fullscreen, faceButtons: shared.faceButtons)
                log.info("capture follows \(game.name, privacy: .public) to its new window")
                return (t, gameSink(s, game: game, home: launcherActive))
            } catch {
                log.info("\(game.name, privacy: .public) is gone: \(error.localizedDescription, privacy: .public)")
            }
        }
        return launcherFallback()
    }

    private func launcherFallback() -> (CaptureTarget, InputSink)? {
        guard launcherActive, let w = libraryWindow() else { return nil }
        launcherInGame = false
        w.orderFrontRegardless()
        NSApp.activate()
        return (.windowID(CGWindowID(w.windowNumber)), launcherSink())
    }

    private func endLauncherSession() {
        guard launcherActive else { return }
        launcherActive = false
        launcherGame = nil
        launcherInGame = false
        navigator?.remoteKind = nil
        if let w = libraryWindow() {
            if let style = savedLibraryStyle { w.styleMask = style }
            if let frame = savedLibraryFrame, !w.styleMask.contains(.fullScreen) { w.setFrame(frame, display: true) }
        }
        savedLibraryFrame = nil
        savedLibraryStyle = nil
    }

    private func launcherSink() -> InputSink {
        LauncherInputSink { [weak self] action, pressed in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.navigator?.remote(action, pressed: pressed) } }
        }
    }

    /// A streamed game's input with the exit combo (quits the game) and, in a launcher stream, Home (back to the launcher).
    private func gameSink(_ inner: InputSink, game: Game, home: Bool) -> InputSink {
        let exit = exitCombos?.snapshot ?? ExitComboSnapshot(trigger: .holdGuide, keyboard: .optionEscape)
        let onExit: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    log.info("exit combo from the client: quitting \(game.name, privacy: .public)")
                    self?.runner.stop(game)
                }
            }
        }
        var onHome: (@Sendable () -> Void)?
        if home {
            onHome = { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.returnToLauncher() } }
            }
        }
        return GameStreamSink(inner: inner, exit: exit, onExit: onExit, onHome: onHome)
    }

    private func libraryWindow() -> NSWindow? { LibraryWindow.find() }

    /// Brings the library window up, shaped like the client's screen unless it is in full screen. Returns its window ID.
    private func showLauncherWindow(aspect: Double) async throws -> CGWindowID {
        if libraryWindow() == nil {
            openLibrary?()
            for _ in 0..<30 where libraryWindow() == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        guard let w = libraryWindow() else { throw StreamError("The launcher window could not be opened") }
        if w.isMiniaturized { w.deminiaturize(nil) }
        if !w.styleMask.contains(.fullScreen), let screen = w.screen ?? NSScreen.main, aspect > 0.5 {
            if savedLibraryFrame == nil { savedLibraryFrame = w.frame }
            // no title bar while streamed: the client would see the window buttons and macOS's "shared" indicator
            if savedLibraryStyle == nil { savedLibraryStyle = w.styleMask }
            w.styleMask.remove(.titled)
            let area = screen.visibleFrame
            var size = NSSize(width: area.height * 0.92 * aspect, height: area.height * 0.92)
            if size.width > area.width * 0.96 { size = NSSize(width: area.width * 0.96, height: area.width * 0.96 / aspect) }
            w.setFrame(NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height),
                       display: true)
        }
        w.orderFrontRegardless()
        NSApp.activate()
        return CGWindowID(w.windowNumber)
    }

    // MARK: games

    /// Starts the game for the stream (or finds it running) and says what to capture and where input goes. A game the
    /// stream starts plays on the stream display when that is on: nxnative opens there (`DM_SCREEN`), a MacNativeGames
    /// window is moved there, and either fills it as a plain window. A game started outside the stream stays where it
    /// is, on the Mac's screen.
    private func startGame(_ game: Game, fullscreen: Bool, faceButtons: FaceButtonLayout) async throws -> (CaptureTarget, InputSink) {
        var session = runner.sessions[game.id]
        let mng = game.mng != nil
        if session == nil && runner.hostApp(for: game) == nil {
            let screen = await streamDisplay(for: game)
            session = try runner.launch(game, stream: .init(fullscreen: fullscreen, screen: screen, dsu: mng ? dsuEndpoint() : nil,
                                                            clientHeight: clientMode.height, clientWidth: clientMode.width))
        } else if session?.screen != nil {
            _ = await streamDisplay(for: game)   // the client's size may differ from the last stream's
        }
        // dmhost comes a moment after nxnative; a new build's first start waits for macOS to verify it
        let host = try await runner.waitUntilOnScreen(game)
        let pid = host.processIdentifier
        var target = CaptureTarget.window(pid: pid)
        if let screen = session?.screen, displays.gameDisplayID == screen {
            await displays.keepDockHome()   // before placing: a game fits itself above the Dock
            do {
                try await GameWindowPlacement.fill(pid: pid, display: screen)
                target = .screen(screen, pid: pid, titleBar: GameWindowPlacement.titleBar)
            } catch {
                log.error("\(game.name, privacy: .public): \(error.localizedDescription, privacy: .public); capturing its window")
                lastError = "\(game.name) could not be fitted to the stream display: \(error.localizedDescription)"
            }
        }
        if case .window = target {
            // a MacNativeGames game stays in the background (its controller works only while its window never had the
            // keyboard); raised, since a covered window stops drawing
            if mng { GameWindowPlacement.raise(pid: pid) } else { host.activate() }
        }
        let bridge = GameRunner.remoteSocketPath(for: game)
        if let sock = session?.remoteSocket ?? runner.sessions[game.id]?.remoteSocket ?? (GameInputSink.isAlive(bridge) ? bridge : nil) {
            return (target, GameInputSink(socketPath: sock, faceButtons: faceButtons))
        }
        if let endpoint = session?.dsu, let dsu = dsuServer, dsu.endpoint == endpoint {
            // the game never has the keyboard: system-wide keys would reach the Mac's front app
            return (target, DSUInputSink(server: dsu, keyboardMouse: nil, faceButtons: faceButtons))
        }
        // started outside the launcher (or a MacNativeGames game, which has no input bridge): drive it like a desktop app
        lastError = "\(game.name) was started outside NX Launcher+: controllers need it started from the stream."
        return (target, DesktopInputSink(display: CGMainDisplayID()))
    }

    /// The stream display for a game the stream starts, sized so the game fills the client's picture: the game's window
    /// fills the space below the menu bar, and its content (below the title bar) has the client's size. Not full screen:
    /// a full-screen Space still on the display when it goes away is kept by macOS and comes back with the display,
    /// covering it. Nil (the game opens on the Mac's screen) when the setting is off or the display cannot be had.
    private func streamDisplay(for game: Game) async -> CGDirectDisplayID? {
        guard config.virtualDisplay else { return nil }
        guard AXIsProcessTrusted() else {
            lastError = "Allow Accessibility so \(game.name) can play on the stream display; it opens on the Mac's screen."
            return nil
        }
        var mode = clientMode
        (mode.width, mode.height) = GameWindowPlacement.displaySize(forContent: mode.width, mode.height)
        do {
            return try await displays.gameDisplay(mode)
        } catch {
            log.error("no stream display: \(error.localizedDescription, privacy: .public)")
            lastError = "\(game.name) opens on the Mac's screen: \(error.localizedDescription)"
            return nil
        }
    }

    private func dsuEndpoint() -> String? {
        if dsuServer == nil {
            do { dsuServer = try DSUServer() } catch {
                log.error("DSU server: \(error.localizedDescription, privacy: .public)")
                lastError = "Controllers cannot reach MacNativeGames games: \(error.localizedDescription)"
            }
        }
        return dsuServer?.endpoint
    }

    /// The stream display stays while the app runs (see StreamDisplays); it goes when the setting is turned off and no
    /// game plays on it, a few seconds later, when macOS is done with its windows there.
    private func releaseDisplaysIfUnused() {
        guard displays.gameDisplayID != nil, !runner.sessions.values.contains(where: { $0.screen != nil }) else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard !config.virtualDisplay, !runner.sessions.values.contains(where: { $0.screen != nil }) else { return }
            displays.release()
        }
    }

    private func handle(_ e: StreamEvent) {
        switch e {
        case .paired(let c):
            pairedClients = core?.paired.all ?? pairedClients
            lastError = nil
            statusText = "Paired \(c.name)"
        case .pairingFailed(let name):
            lastError = "Pairing with \(name) failed: wrong PIN?"
        case .unpaired:
            pairedClients = core?.paired.all ?? []
        case .appStarted(let raw):
            let title = raw.trimmingCharacters(in: .whitespaces)
            runningApp = title
            if !isStreaming { statusText = "\(title) ready to stream" }
        case .appEnded:
            endLauncherSession()
            runningApp = nil
            isStreaming = false
            statusText = "Ready"
        case .streaming(let raw, let client, let p):
            let app = raw.trimmingCharacters(in: .whitespaces)
            isStreaming = true
            lastError = nil
            statusText = "Streaming \(app) to \(client) · \(p.width)×\(p.height)@\(p.fps) \(p.codec == .hevc ? "HEVC" : "H.264")"
        case .streamEnded:
            isStreaming = false
            statusText = runningApp.map { "\($0) running · stream paused" } ?? "Ready"
        case .controllers(let list):
            controllers = list
            if launcherActive { navigator?.remoteKind = list.first?.kind }
        case .error(let msg):
            lastError = msg
        }
    }
}

/// 600×800 box art for Moonlight's app grid.
@MainActor
enum BoxArt {
    static func png(for app: StreamApp) -> Data? {
        let size = NSSize(width: 600, height: 800)
        let icon: NSImage
        switch app.kind {
        case .game(let g): icon = GameIcons.icon(for: g)
        case .launcher: icon = NSApp.applicationIconImage
        case .desktop: icon = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 300, weight: .regular).applying(.init(paletteColors: [.white]))) ?? NSImage()
        }
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGradient(starting: NSColor(white: 0.16, alpha: 1), ending: NSColor(white: 0.05, alpha: 1))?.draw(in: NSRect(origin: .zero, size: size), angle: -90)
        let side: CGFloat = 480
        icon.draw(in: NSRect(x: (size.width - side) / 2, y: 230, width: side, height: side))
        let para = NSMutableParagraphStyle(); para.alignment = .center; para.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 44, weight: .semibold), .foregroundColor: NSColor.white, .paragraphStyle: para]
        (app.title.trimmingCharacters(in: .whitespaces) as NSString).draw(with: NSRect(x: 30, y: 70, width: size.width - 60, height: 130), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}
