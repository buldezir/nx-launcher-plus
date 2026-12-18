import AppKit
import ApplicationServices
import SwiftUI

@main
struct NXLauncherPlusApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("NX Launcher+", id: "library") {
            LibraryView()
                .environment(model)
                .environment(model.library)
                .environment(model.runner)
                .environment(model.server)
                .environment(model.defaults)
                .environment(model.history)
                .environment(model.gamepad)
                .environment(model.exits)
                .environment(model.controllers)
        }
        .defaultSize(width: 1280, height: 760)
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.enabled)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appSettings) { SettingsCommand() }
            CommandMenu("Library") {
                Button("Reload") { model.library.reload() }.keyboardShortcut("r")
                Button("Add Folder…") { model.addLibraryFolders() }.keyboardShortcut("o")
                Menu("Show Folder in Finder") {
                    ForEach(model.library.folders, id: \.self) { folder in
                        Button(PathDisplay.display(folder.path)) { NSWorkspace.shared.open(folder) }
                            .disabled(!model.library.isAvailable(folder))
                    }
                }
                .disabled(model.library.folders.isEmpty)
            }
        }

        Settings {
            SettingsView()
                .environment(model)
                .environment(model.library)
                .environment(model.server)
                .environment(model.defaults)
                .environment(model.exits)
        }

        MenuBarExtra(isInserted: Binding(get: { model.server.enabled }, set: { _ in })) {
            StreamMenu()
                .environment(model)
                .environment(model.server)
                .environment(model.runner)
        } label: {
            Image(systemName: model.server.isStreaming ? "dot.radiowaves.left.and.right" : "gamecontroller")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.start() }
    }

    // Closing the library keeps the stream server running in the menu bar
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        MainActor.assumeIsolated { !AppModel.shared.server.enabled }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.server.stop(); AppModel.shared.controllers.stop() }
    }
}

@Observable
@MainActor
final class AppModel {
    static let shared = AppModel()

    let library = GameLibrary()
    let defaults = GameDefaults()
    let history = PlayHistory()
    let gamepad = GamepadNavigator()
    let exits = ExitCombos()
    let controllers = LocalControllers()
    let overlay: GameOverlay
    let cloudDownloader: CloudSaveDownloader
    @ObservationIgnored private let hotKey = GlobalHotKey()
    let runner: GameRunner
    let server: StreamServer

    private init() {
        cloudDownloader = CloudSaveDownloader(defaults: defaults)
        runner = GameRunner(defaults: defaults, history: history)
        server = StreamServer(library: library, runner: runner, controllers: controllers)
        server.navigator = gamepad
        server.exitCombos = exits
        overlay = GameOverlay(runner: runner, controllers: controllers, navigator: gamepad, showLibrary: { AppModel.shared.showLibrary() },
                              returnToLibrary: { AppModel.shared.returnToLibrary() })
        defaults.attach { [library] in library.games }
        controllers.games = { [library] in library.games }
        library.onChange = { [defaults, controllers] _ in defaults.applyAll(); controllers.keepBridgeFiles() }
        gamepad.onTrigger = { [unowned self] in toggleOverlay() }
        gamepad.onGuide = { [unowned self] in guidePressed() }
        hotKey.onPress = { [unowned self] in exitFrontGame(from: "keyboard") }
        runner.localBridge = { [unowned self] macNative in controllers.launchBridge(macNative: macNative) }
        runner.faceButtons = { [unowned self] in controllers.faceButtons }
        runner.onRumble = { [unowned self] game, player, strong, weak in controllers.gameRumble(game, player: player, strong: strong, weak: weak) }
        runner.preferredDisplay = { LauncherDisplay.preferredDisplay }
        runner.libraryFolders = { [library] in library.folders.filter { library.isAvailable($0) } }
        observeExitCombos()
    }

    // MARK: in-game menu and exit shortcut

    /// The controller trigger: opens the in-game menu over the game in front, or closes it again. Not for a game on the
    /// stream display (its player is the client), nor while the library is in front.
    func toggleOverlay() {
        if overlay.isShown { overlay.resume(); return }
        guard let front = NSWorkspace.shared.frontmostApplication,
              let game = library.games.first(where: { runner.hostApp(for: $0)?.processIdentifier == front.processIdentifier }),
              runner.sessions[game.id]?.screen == nil
        else { return }
        overlay.show(game, host: front)
    }

    /// Guide with no game running brings the library to the front, from wherever the Mac is (the pads are watched in
    /// the background). While a game runs Guide is the game's, or the in-game menu's trigger.
    func guidePressed() {
        guard !library.games.contains(where: { runner.isRunning($0) }), !server.isStreaming else { return }
        log.info("Guide with no game running: showing the library")
        showLibrary()
    }

    /// Quits the game in front (the keyboard shortcut) and brings the library back.
    func exitFrontGame(from source: String) {
        guard let front = NSWorkspace.shared.frontmostApplication,
              let game = library.games.first(where: { runner.hostApp(for: $0)?.processIdentifier == front.processIdentifier })
        else { return }
        log.info("exit combo (\(source, privacy: .public)): quitting \(game.name, privacy: .public)")
        runner.stop(game, then: { AppModel.shared.returnToLibrary() })
        showLibrary()
    }

    func showLibrary() {
        NSApp.comeToFront()
        if let w = LibraryWindow.find() { w.makeKeyAndOrderFront(nil) } else { openLibrary?() }
    }

    /// After a game quit from here is gone: the library, once more. The game's full-screen Space closing makes macOS
    /// switch to another Space and its app, which took the front from the library shown at the quit. Shown when that
    /// switch is over, and again a second later if something else is still in front.
    func returnToLibrary() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            MainActor.assumeIsolated {
                let model = AppModel.shared
                guard !model.server.isStreaming else { return }
                log.info("game gone: showing the library")
                model.showLibrary()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    MainActor.assumeIsolated {
                        guard NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid() else { return }
                        log.info("library still behind \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "another app", privacy: .public): showing it again")
                        model.showLibrary()
                    }
                }
            }
        }
    }

    /// Keeps the controller combo current and holds the keyboard shortcut only while a game runs.
    private func observeExitCombos() {
        withObservationTracking {
            _ = (exits.trigger, exits.keyboard, runner.appsChanged, runner.sessions.count)
        } onChange: {
            Task { @MainActor in AppModel.shared.applyExitCombos(); AppModel.shared.observeExitCombos() }
        }
        applyExitCombos()
    }

    private func applyExitCombos() {
        gamepad.trigger = exits.trigger
        controllers.setTrigger(exits.trigger)
        let playing = library.games.contains { runner.isRunning($0) }
        hotKey.set(playing ? exits.keyboard.carbon : nil)
    }

    func start() {
        askForAccessibility()
        defaults.applyAll()
        cloudDownloader.start()
        controllers.start(navigator: gamepad, runner: runner,
                          onTrigger: { [unowned self] in toggleOverlay() }, onGuide: { [unowned self] in guidePressed() })
        if server.enabled { server.start() }
    }

    /// Accessibility puts MacNativeGames games in full screen, places streamed games on their display and drives the
    /// desktop stream: macOS asks for it at every start until it is allowed (System Settings › Privacy & Security ›
    /// Accessibility). Not in automated tests (NXL_TEST_PIN), where nobody answers.
    private func askForAccessibility() {
        guard ProcessInfo.processInfo.environment["NXL_TEST_PIN"] == nil, !AXIsProcessTrusted() else { return }
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        log.info("Accessibility not allowed: asked for it")
    }

    /// Set by the library view: opens the library window again after it was closed.
    var openLibrary: (() -> Void)? {
        didSet { server.openLibrary = openLibrary }
    }

    /// Plays (or brings back) a game. While a client streams the launcher, the game starts for that stream instead.
    func play(_ game: Game) {
        if server.launcherStreaming { server.playFromLauncher(game); return }
        if runner.isRunning(game) { runner.activate(game); return }
        do { try runner.launch(game) } catch {
            NSAlert(error: error).runModal()
        }
    }

    func chooseCloudFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = defaults.cloudFolder.isEmpty ? GameDefaults.iCloudDrive
            : URL(fileURLWithPath: defaults.cloudFolder).deletingLastPathComponent()
        panel.prompt = "Use for Cloud Saves"
        panel.message = "Choose the iCloud Drive folder for game saves (the one the NX2Apple iPhone app uses, to share saves with it)."
        if panel.runModal() == .OK, let url = panel.url { defaults.cloudFolder = url.path }
    }

    func addLibraryFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = library.folders.last { library.isAvailable($0) }?.deletingLastPathComponent()
        panel.prompt = "Add Folder"
        panel.message = "Choose a folder NX2Apple builds Mac games into, on this Mac or another drive."
        if panel.runModal() == .OK { library.add(panel.urls) }
    }
}

extension NSApplication {
    /// Brings the app to the front even from the background (a controller button, not a click): macOS's cooperative
    /// `activate()` only works while another app yields, so ask through the app's own Accessibility element, which
    /// any app may set on itself.
    func comeToFront() {
        activate()
        guard !isActive else { return }
        let r = AXUIElementSetAttributeValue(AXUIElementCreateApplication(getpid()), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if r != .success { log.info("coming to the front failed (AX \(r.rawValue))") }
    }
}
