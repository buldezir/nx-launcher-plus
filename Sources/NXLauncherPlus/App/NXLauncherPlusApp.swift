import AppKit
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
        }
        .defaultSize(width: 1280, height: 760)
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.enabled)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Library") {
                Button("Reload") { model.library.reload() }.keyboardShortcut("r")
                Button("Choose Folder…") { model.chooseLibraryFolder() }.keyboardShortcut("o")
                Button("Show Folder in Finder") { NSWorkspace.shared.open(model.library.folder) }
            }
        }

        Settings {
            SettingsView()
                .environment(model)
                .environment(model.library)
                .environment(model.server)
                .environment(model.defaults)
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
        MainActor.assumeIsolated { AppModel.shared.server.stop() }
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
    let runner: GameRunner
    let server: StreamServer

    private init() {
        runner = GameRunner(defaults: defaults, history: history)
        server = StreamServer(library: library, runner: runner)
        server.navigator = gamepad
        defaults.attach { [library] in library.games }
        library.onChange = { [defaults] _ in defaults.applyAll() }
    }

    func start() {
        defaults.applyAll()
        if server.enabled { server.start() }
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

    func chooseLibraryFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = library.folder
        panel.prompt = "Use Folder"
        panel.message = "Choose the folder NX2Apple builds Mac games into."
        if panel.runModal() == .OK, let url = panel.url { library.folder = url }
    }
}
