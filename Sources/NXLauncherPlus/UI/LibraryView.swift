import AppKit
import SwiftUI

/// The big-screen home: the focused game's art fills the background, its title and actions sit above a shelf of large
/// tiles. Works from the couch with a controller (D-pad/stick, A, B, X, Y, shoulders), the keyboard or the mouse.
struct LibraryView: View {
    @Environment(AppModel.self) private var model
    @Environment(GameLibrary.self) private var library
    @Environment(GameRunner.self) private var runner
    @Environment(PlayHistory.self) private var history
    @Environment(GameDefaults.self) private var defaults
    @Environment(GamepadNavigator.self) private var gamepad

    enum Zone: Equatable { case shelf, actions, topBar }

    @State private var focusedID: Game.ID?
    @State private var zone: Zone = .shelf
    @State private var actionIndex = 0
    @State private var topIndex = 0
    @State private var settingsModel: BigSettingsModel?
    @State private var isFullScreen = false
    /// Bumped when displays come and go or the window changes display: the "Move to" button follows.
    @State private var displaysChanged = 0
    @FocusState private var keyboardFocus: Bool
    @AppStorage("ui.startFullScreen") private var startFullScreen = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettingsWindow
    @Environment(StreamServer.self) private var server

    private var games: [Game] { history.ordered(library.games) }
    private var focused: Game? { games.first { $0.id == focusedID } ?? games.first }

    var body: some View {
        GeometryReader { geo in
            let s = min(max(min(geo.size.width / 1600, geo.size.height / 900), 0.62), 1.6)
            ZStack {
                Backdrop(game: focused, size: geo.size)
                VStack(alignment: .leading, spacing: 0) {
                    TopBar(scale: s, items: topItems, focus: zone == .topBar ? topIndex : nil) { i in
                        zone = .topBar; topIndex = i; topItems[i].run()
                    }
                    if games.isEmpty {
                        emptyState(s)
                    } else if let game = focused {
                        Spacer(minLength: 12 * s)
                        hero(game, s)
                            .padding(.horizontal, 64 * s)
                        Spacer(minLength: 24 * s)
                        shelf(s)
                        HintBar(scale: s, hints: hints(for: game)) { handle($0) }
                    }
                }
                if let settingsModel {
                    BigSettingsOverlay(model: settingsModel, scale: s)
                }
            }
            .animation(.easeOut(duration: 0.18), value: settingsModel == nil)
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .frame(minWidth: 900, minHeight: 560)
        .background(Color.black)
        .preferredColorScheme(.dark)
        .focusable()
        .focused($keyboardFocus)
        .focusEffectDisabled()
        .onKeyPress(phases: .down, action: key)
        .onAppear {
            keyboardFocus = true
            if focusedID == nil { focusedID = games.first?.id }
            gamepad.onAction = { handle($0) }
            model.openLibrary = { [openWindow] in openWindow(id: "library") }
            if startFullScreen { enterFullScreen() }
        }
        .onChange(of: library.games) { _, _ in
            if focused == nil || !games.contains(where: { $0.id == focusedID }) { focusedID = games.first?.id }
        }
        .navigationTitle("NX Launcher+")
        .onReceive(NotificationCenter.default.publisher(for: .showBigSettings)) { _ in
            if settingsModel == nil { openAppSettings() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showGameSaves)) { n in
            if let game = library.games.first(where: { $0.id == n.object as? String }) { openSaves(game) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { n in
            if (n.object as? NSWindow) == LibraryWindow.find() { isFullScreen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { n in
            if (n.object as? NSWindow) == LibraryWindow.find() { isFullScreen = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            displaysChanged += 1
            topIndex = min(topIndex, max(0, topItems.count - 1))
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { n in
            if (n.object as? NSWindow) == LibraryWindow.find() { displaysChanged += 1 }
        }
    }

    // MARK: Hero

    private struct HeroAction: Identifiable {
        let id: String
        let title: String
        let symbol: String
        var prominent = false
        let run: () -> Void
    }

    private func actions(for game: Game) -> [HeroAction] {
        let running = runner.isRunning(game)
        let starting = runner.starting[game.id] != nil
        var list = [starting
            ? HeroAction(id: "play", title: "Starting…", symbol: "hourglass", prominent: true) {}
            : HeroAction(id: "play", title: running ? "Resume" : "Play", symbol: running ? "arrow.up.forward.app.fill" : "play.fill",
                         prominent: true) { play(game) }]
        if running { list.append(HeroAction(id: "quit", title: "Quit Game", symbol: "stop.fill") { runner.stop(game) }) }
        list.append(HeroAction(id: "settings", title: "Settings", symbol: "slider.horizontal.3") { openSettings(game) })
        list.append(HeroAction(id: "saves", title: "Saves", symbol: "externaldrive.fill") { openSaves(game) })
        return list
    }

    @ViewBuilder private func hero(_ game: Game, _ s: CGFloat) -> some View {
        let running = runner.isRunning(game)
        let starting = runner.starting[game.id] != nil
        VStack(alignment: .leading, spacing: 18 * s) {
            if starting {
                HStack(spacing: 8 * s) {
                    ProgressView().controlSize(.small).tint(.yellow)
                    Text(runner.verifying ? "Verifying" : "Starting")
                }
                .font(.system(size: 15 * s, weight: .bold)).foregroundStyle(.yellow)
                .padding(.horizontal, 12 * s).padding(.vertical, 6 * s)
                .background(.yellow.opacity(0.16), in: Capsule())
            } else if running {
                Label("Running", systemImage: "circle.fill")
                    .font(.system(size: 15 * s, weight: .bold)).foregroundStyle(.green)
                    .labelStyle(.titleAndIcon).imageScale(.small)
                    .padding(.horizontal, 12 * s).padding(.vertical, 6 * s)
                    .background(.green.opacity(0.16), in: Capsule())
            }
            Text(game.name)
                .font(.system(size: 64 * s, weight: .heavy))
                .lineLimit(2).minimumScaleFactor(0.6)
                .shadow(color: .black.opacity(0.5), radius: 12, y: 2)
                .frame(maxWidth: 900 * s, alignment: .leading)
                .contentTransition(.opacity)
            metadata(game, s)
            if starting {
                Text(runner.verifying
                     ? "macOS is verifying \(game.name) before its first start. This can take a minute; the game comes to the front when it is ready."
                     : "Starting \(game.name)… it comes to the front when it is ready.")
                    .font(.system(size: 17 * s, weight: .medium)).foregroundStyle(.white.opacity(0.8))
                    .frame(maxWidth: 820 * s, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 14 * s) {
                ForEach(Array(actions(for: game).enumerated()), id: \.element.id) { i, a in
                    HeroButton(title: a.title, symbol: a.symbol, prominent: a.prominent && zone == .shelf, scale: s,
                               focused: zone == .actions && actionIndex == i) {
                        zone = .actions; actionIndex = i; a.run()
                    }
                }
            }
            .padding(.top, 6 * s)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeOut(duration: 0.2), value: game.id)
    }

    @ViewBuilder private func metadata(_ game: Game, _ s: CGFloat) -> some View {
        let items: [(String, String)] = [
            game.genre.map { ("tag.fill", $0) },
            history.lastPlayed[game.id].map { ("clock.fill", "Played " + $0.formatted(.relative(presentation: .named))) },
            history.playtimeText(game).map { ("hourglass", $0) },
            cloudItem(game),
            game.version.isEmpty ? nil : ("number", "v\(game.version)"),
            library.folders.count > 1 ? ("folder.fill", PathDisplay.display(game.libraryFolder.path)) : nil,
        ].compactMap { $0 }
        HStack(spacing: 22 * s) {
            ForEach(items, id: \.1) { icon, text in
                Label(text, systemImage: icon)
            }
        }
        .font(.system(size: 18 * s, weight: .medium))
        .foregroundStyle(.white.opacity(0.75))
        .labelStyle(.titleAndIcon)
    }

    /// The game's save in the cloud folder, when it syncs and one is there.
    private func cloudSave(_ game: Game) -> (path: String, date: Date?, inCloud: Bool)? {
        guard case .on(let folder) = defaults.cloudMode(for: game) else { return nil }
        let path = GameDefaults.cloudSaveFile(folder: folder, game: game)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        return (path, date, CloudSaveDownloader.isInCloudOnly(URL(fileURLWithPath: path)))
    }

    /// "Cloud save · Nov 6, 01:39" (or "downloading"), "Cloud saves" when it syncs but nothing is there yet.
    private func cloudItem(_ game: Game) -> (String, String)? {
        guard case .on = defaults.cloudMode(for: game), game.mng?.fixedSaveFolder == nil else { return nil }
        guard let save = cloudSave(game) else { return ("icloud", "Cloud saves") }
        if save.inCloud { return ("icloud.and.arrow.down", "Cloud save · downloading") }
        let when = save.date.map { " · " + $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
        return ("icloud.fill", "Cloud save" + when)
    }

    /// The top bar's buttons: End Stream while a client streams the launcher, and Settings.
    private var topItems: [TopItem] {
        var list: [TopItem] = []
        if server.launcherStreaming {
            list.append(TopItem(id: "endStream", title: "End Stream", symbol: "xmark.circle.fill", destructive: true) {
                server.endLauncherStream()
            })
        }
        _ = displaysChanged
        if !server.launcherStreaming, let next = LauncherDisplay.next {
            list.append(TopItem(id: "display", title: "Move to \(LauncherDisplay.name(next))", symbol: "display.2") {
                Task { await LauncherDisplay.moveLibrary(to: next); displaysChanged += 1 }
            })
        }
        list.append(TopItem(id: "settings", title: nil, symbol: "gearshape.fill") { openAppSettings() })
        return list
    }

    // MARK: Shelf

    @ViewBuilder private func shelf(_ s: CGFloat) -> some View {
        let tile = 220 * s
        VStack(alignment: .leading, spacing: 14 * s) {
            Text("Library").font(.system(size: 22 * s, weight: .bold)).foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 64 * s)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 22 * s) {
                        ForEach(games) { game in
                            GameTile(game: game, size: tile, focused: zone == .shelf && game.id == focused?.id,
                                     current: game.id == focused?.id, running: runner.isRunning(game))
                                .id(game.id)
                                .onTapGesture(count: 2) { focus(game); play(game) }
                                .onTapGesture { focus(game) }
                                .contextMenu { menu(for: game) }
                        }
                    }
                    .padding(.horizontal, 64 * s)
                    .padding(.vertical, 22 * s)   // room for the focused tile's scale and glow
                }
                .scrollClipDisabled()
                .onChange(of: focusedID) { _, id in
                    withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(id, anchor: UnitPoint(x: 0.25, y: 0.5)) }
                }
                // starting a game moves it to the front (recently played first): follow it there
                .onChange(of: games.map(\.id)) { _, _ in
                    withAnimation(.snappy(duration: 0.35)) { proxy.scrollTo(focusedID, anchor: UnitPoint(x: 0.25, y: 0.5)) }
                }
            }
            .frame(height: tile + 44 * s)
        }
        .padding(.bottom, 10 * s)
    }

    @ViewBuilder private func menu(for game: Game) -> some View {
        if runner.isRunning(game) {
            Button("Bring to Front") { runner.activate(game) }
            Button("Quit Game") { runner.stop(game) }
        } else {
            Button("Play") { play(game) }
        }
        Button("Settings…") { openSettings(game) }
        Divider()
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([game.bundleURL]) }
        if let others = library.otherCopies[game.id], !others.isEmpty {
            Menu("Other Copies") {
                ForEach(others, id: \.self) { url in
                    Button(PathDisplay.display(url.path)) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
            }
        }
        Button("Saves…") { openSaves(game) }
        Button("Open Saves Folder") { NSWorkspace.shared.open(game.saveFolder) }
            .disabled(!FileManager.default.fileExists(atPath: game.saveFolder.path))
        Button("Open Log") { NSWorkspace.shared.open(game.logFile) }
            .disabled(!FileManager.default.fileExists(atPath: game.logFile.path))
        Divider()
        Button("Copy Title ID") {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(game.id, forType: .string)
        }
    }

    // MARK: Empty

    @ViewBuilder private func emptyState(_ s: CGFloat) -> some View {
        VStack(spacing: 20 * s) {
            Spacer()
            Image(systemName: "gamecontroller").font(.system(size: 72 * s, weight: .light)).foregroundStyle(.white.opacity(0.6))
            Text("No Games").font(.system(size: 44 * s, weight: .heavy))
            Text(emptyNote)
                .font(.system(size: 18 * s)).foregroundStyle(.white.opacity(0.7)).multilineTextAlignment(.center)
            HeroButton(title: "Add Folder", symbol: "folder.fill.badge.plus", prominent: true, scale: s, focused: true) { model.addLibraryFolders() }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var emptyNote: String {
        let folders = library.folders
        guard !folders.isEmpty else { return "No library folder.\nAdd the folder NX2Apple builds Mac games into." }
        let missing = folders.filter { !library.isAvailable($0) }
        let names = folders.map { PathDisplay.display($0.path) }.formatted(.list(type: .or))
        let note = missing.isEmpty ? "" : "\n" + missing.map { PathDisplay.display($0.path) }.formatted(.list(type: .and))
            + (missing.count == 1 ? " is not there: is its drive connected?" : " are not there: are their drives connected?")
        return "Nothing built for the Mac in \(names).\(note)\nBuild a game with NX2Apple for “This Mac”, or add its library folder."
    }

    // MARK: Input

    private func hints(for game: Game) -> [HintBar.Hint] {
        let running = runner.isRunning(game)
        var list: [HintBar.Hint] = []
        if zone == .actions || zone == .topBar {
            list.append(.init(action: .confirm, key: "return", title: "Select"))
            list.append(.init(action: .back, key: "esc", title: "Back"))
        } else {
            if runner.starting[game.id] == nil {
                list.append(.init(action: .confirm, key: "return", title: running ? "Resume" : "Play"))
            }
            list.append(.init(action: .secondary, key: "⌘I", title: "Game Settings"))
            if running { list.append(.init(action: .tertiary, key: "⌘⌫", title: "Quit Game")) }
        }
        list.append(.init(action: .menu, key: "⌘,", title: "Settings"))
        if !server.launcherStreaming {   // the client is full screen already; the Mac window follows its shape
            list.append(.init(action: .view, key: "⌃⌘F", title: isFullScreen ? "Exit Full Screen" : "Full Screen"))
        }
        return list
    }

    private func handle(_ action: GamepadNavigator.Action) {
        if let settingsModel {
            withAnimation(.snappy(duration: 0.15)) { settingsModel.handle(action) }
            return
        }
        guard let game = focused else { if action == .confirm { model.addLibraryFolders() }; return }
        switch (zone, action) {
        case (.shelf, .left): move(-1)
        case (.shelf, .right): move(1)
        case (.shelf, .previousPage): move(-4)
        case (.shelf, .nextPage): move(4)
        case (.shelf, .up): withAnimation(.snappy(duration: 0.15)) { zone = .actions; actionIndex = 0 }
        case (.shelf, .confirm): play(game)
        case (.shelf, .secondary): openSettings(game)
        case (.shelf, .tertiary): if runner.isRunning(game) { runner.stop(game) }
        case (.actions, .left): withAnimation(.snappy(duration: 0.15)) { actionIndex = max(0, actionIndex - 1) }
        case (.actions, .right):
            withAnimation(.snappy(duration: 0.15)) { actionIndex = min(actions(for: game).count - 1, actionIndex + 1) }
        case (.actions, .down), (.actions, .back): withAnimation(.snappy(duration: 0.15)) { zone = .shelf }
        case (.actions, .up): withAnimation(.snappy(duration: 0.15)) { zone = .topBar; topIndex = 0 }
        case (.topBar, .left): withAnimation(.snappy(duration: 0.15)) { topIndex = max(0, topIndex - 1) }
        case (.topBar, .right): withAnimation(.snappy(duration: 0.15)) { topIndex = min(topItems.count - 1, topIndex + 1) }
        case (.topBar, .down), (.topBar, .back): withAnimation(.snappy(duration: 0.15)) { zone = .actions; actionIndex = 0 }
        case (.topBar, .confirm): if topItems.indices.contains(topIndex) { topItems[topIndex].run() }
        case (.actions, .confirm):
            let list = actions(for: game)
            if list.indices.contains(actionIndex) { list[actionIndex].run() }
        case (_, .menu): openAppSettings()
        case (_, .view): if !server.launcherStreaming { toggleFullScreen() }
        default: break
        }
    }

    private func key(_ press: KeyPress) -> KeyPress.Result {
        let cmd = press.modifiers.contains(.command)
        switch press.key {
        case .leftArrow: handle(.left)
        case .rightArrow: handle(.right)
        case .upArrow: handle(.up)
        case .downArrow: handle(.down)
        case .return, .space: handle(.confirm)
        case .escape: handle(.back)
        case .delete: if settingsModel != nil || cmd { handle(.tertiary) }
        case .pageUp: handle(.previousPage)
        case .pageDown: handle(.nextPage)
        case .home: if let g = games.first { focus(g) }
        case .end: if let g = games.last { focus(g) }
        default:
            // ⌃⌘F: macOS 26 moved the menu's Enter Full Screen to fn-F, so the familiar shortcut is handled here
            if cmd, press.modifiers.contains(.control), press.key.character == "f" || press.characters == "\u{06}" {
                handle(.view); return .handled
            }
            if cmd, press.characters == "i" { handle(.secondary); return .handled }
            // type a letter to jump to the next game starting with it
            guard !cmd, let c = press.characters.first, c.isLetter || c.isNumber else { return .ignored }
            jump(to: c)
        }
        return .handled
    }

    private func move(_ delta: Int) {
        guard !games.isEmpty else { return }
        let i = games.firstIndex { $0.id == focused?.id } ?? 0
        let j = min(max(i + delta, 0), games.count - 1)
        if j != i { withAnimation(.snappy(duration: 0.18)) { focusedID = games[j].id } }
    }

    private func focus(_ game: Game) {
        keyboardFocus = true
        withAnimation(.snappy(duration: 0.18)) { focusedID = game.id; zone = .shelf }
    }

    private func jump(to c: Character) {
        let start = (games.firstIndex { $0.id == focused?.id } ?? -1) + 1
        let order = Array(games[start...]) + Array(games[..<start])
        if let g = order.first(where: { $0.name.lowercased().hasPrefix(String(c).lowercased()) }) { focus(g) }
    }

    private func play(_ game: Game) { model.play(game) }

    private func openSettings(_ game: Game) {
        present(BigSettingsModel(page: GameSettingsPage(game: game, defaults: defaults)))
    }

    /// Where the game's saves are, and copies between them.
    private func openSaves(_ game: Game) {
        present(BigSettingsModel(page: GameSavesPage(game: game, library: library, runner: runner, defaults: defaults)))
    }

    /// NX Launcher+'s settings on the big screen (Menu/Start, the gear, ⌘, while the library is in front).
    private func openAppSettings() {
        present(BigSettingsModel(page: AppSettingsPage(model: model, openSettingsWindow: { [openSettingsWindow] in
            openSettingsWindow()
        })))
    }

    private func present(_ m: BigSettingsModel) {
        m.onClose = { withAnimation(.easeOut(duration: 0.18)) { settingsModel = nil }; keyboardFocus = true }
        withAnimation(.easeOut(duration: 0.18)) { settingsModel = m }
        keyboardFocus = true
    }

    private func toggleFullScreen() { LibraryWindow.find()?.toggleFullScreen(nil) }

    private func enterFullScreen() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if let w = LibraryWindow.find(), !w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
        }
    }
}

// MARK: - Pieces

/// The focused game's art: a dim, blurred wash over the whole screen and a sharp copy fading in from the right.
private struct Backdrop: View {
    let game: Game?
    let size: CGSize

    var body: some View {
        ZStack {
            Color.black
            if let game {
                let art = Image(nsImage: GameIcons.icon(for: game)).resizable().interpolation(.high)
                ZStack {
                    art.aspectRatio(contentMode: .fill)
                        .frame(width: size.width, height: size.height)
                        .blur(radius: 80).saturation(1.4).opacity(0.5)
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        art.aspectRatio(1, contentMode: .fill)
                            .frame(width: min(size.height * 0.95, size.width * 0.62), height: size.height * 0.95)
                            .clipped()
                            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(0.9), location: 0.45),
                                                         .init(color: .black, location: 1)], startPoint: .leading, endPoint: .trailing))
                            .mask(LinearGradient(colors: [.black, .black, .clear], startPoint: .top, endPoint: .bottom))
                            .opacity(0.85)
                    }
                    .frame(width: size.width, height: size.height, alignment: .top)
                }
                .id(game.id)
                .transition(.opacity)
            }
            // keep text legible: darker on the left and at the bottom
            LinearGradient(colors: [.black.opacity(0.85), .black.opacity(0.35), .clear], startPoint: .leading, endPoint: .trailing)
            LinearGradient(colors: [.clear, .black.opacity(0.4), .black.opacity(0.9)], startPoint: .center, endPoint: .bottom)
            LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.16))
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .animation(.easeInOut(duration: 0.35), value: game?.id)
        .allowsHitTesting(false)
    }
}

private struct GameTile: View {
    let game: Game
    let size: CGFloat
    let focused: Bool
    let current: Bool
    let running: Bool
    @State private var hover = false

    var body: some View {
        let corner = size * 0.075
        Image(nsImage: GameIcons.icon(for: game))
            .resizable().interpolation(.high)
            .aspectRatio(1, contentMode: .fill)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay(alignment: .topLeading) {
                if running {
                    Circle().fill(.green).frame(width: size * 0.07, height: size * 0.07)
                        .overlay(Circle().stroke(.black.opacity(0.5), lineWidth: 2))
                        .padding(size * 0.05)
                }
            }
            .overlay(alignment: .bottomLeading) {
                Text(game.engine.title)
                    .font(.system(size: max(9, size * 0.05), weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                    .padding(.horizontal, size * 0.035).padding(.vertical, size * 0.014)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(size * 0.045)
            }
            .overlay {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .strokeBorder(.white, lineWidth: focused ? max(3, size * 0.018) : 0)
            }
            .shadow(color: focused ? .white.opacity(0.35) : .black.opacity(0.5), radius: focused ? size * 0.09 : 8, y: focused ? 0 : 4)
            .scaleEffect(focused ? 1.1 : hover ? 1.04 : 1)
            .opacity(current || hover ? 1 : 0.72)
            .zIndex(focused ? 1 : 0)
            .animation(.snappy(duration: 0.18), value: focused)
            .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover = h } }
            .help(game.name)
            .accessibilityLabel(game.name)
    }
}

private struct HeroButton: View {
    let title: String
    let symbol: String
    let prominent: Bool
    let scale: CGFloat
    let focused: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 20 * scale, weight: .bold))
                .padding(.horizontal, (prominent ? 34 : 24) * scale)
                .padding(.vertical, 14 * scale)
                .foregroundStyle(prominent || focused ? Color.black : Color.white)
                .background(Capsule().fill(prominent || focused ? Color.white : Color.white.opacity(hover ? 0.22 : 0.14)))
                .shadow(color: focused ? .white.opacity(0.45) : .clear, radius: 14 * scale)
                .scaleEffect(focused ? 1.06 : 1)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.snappy(duration: 0.15), value: focused)
    }
}

/// A button of the top bar: things about the whole app or session, not the selected game.
struct TopItem: Identifiable {
    let id: String
    let title: String?          // nil: icon only
    let symbol: String
    var destructive = false
    let run: () -> Void
}

private struct TopBar: View {
    let scale: CGFloat
    let items: [TopItem]
    let focus: Int?
    let tap: (Int) -> Void
    @Environment(StreamServer.self) private var server
    @State private var streamOpen = false

    var body: some View {
        HStack(spacing: 18 * scale) {
            Text("NX Launcher+").font(.system(size: 18 * scale, weight: .heavy)).foregroundStyle(.white.opacity(0.9))
            Spacer()
            Button { streamOpen.toggle() } label: {
                Label(streamText, systemImage: streamSymbol)
                    .font(.system(size: 15 * scale, weight: .semibold))
                    .foregroundStyle(server.isStreaming ? Color(red: 0.4, green: 0.95, blue: 0.5) : server.enabled ? .white : .white.opacity(0.7))
                    .padding(.horizontal, 12 * scale).padding(.vertical, 7 * scale)
                    .background(Color.black.opacity(0.6), in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("LAN streaming (Moonlight / Nightjar)")
            .popover(isPresented: $streamOpen, arrowEdge: .bottom) {
                StreamPanel().environment(server).frame(width: 300).padding(14)
            }
            ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                let focused = focus == i
                Button { tap(i) } label: {
                    Group {
                        if let title = item.title {
                            Label(title, systemImage: item.symbol)
                                .font(.system(size: 15 * scale, weight: .bold))
                                .padding(.horizontal, 14 * scale).padding(.vertical, 7 * scale)
                        } else {
                            Image(systemName: item.symbol).font(.system(size: 17 * scale)).padding(7 * scale)
                        }
                    }
                    .foregroundStyle(focused ? Color.black : .white)
                    .background(Capsule().fill(focused ? Color.white
                                               : item.destructive ? Color(red: 0.86, green: 0.18, blue: 0.16) : Color.black.opacity(0.6)))
                    .overlay(Capsule().strokeBorder(.white.opacity(focused ? 0 : 0.18), lineWidth: 1))
                    .shadow(color: focused ? .white.opacity(0.45) : .clear, radius: 12 * scale)
                    .scaleEffect(focused ? 1.08 : 1)
                }
                .buttonStyle(.plain)
                .help(item.title ?? "Settings")
                .animation(.snappy(duration: 0.15), value: focused)
            }
            TimelineView(.periodic(from: .now, by: 15)) { ctx in
                Text(ctx.date.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 20 * scale, weight: .semibold)).monospacedDigit()
            }
        }
        .padding(.leading, server.launcherActive ? 40 * scale : 84)   // clear of the window buttons (none while streamed)
        .padding(.trailing, 40 * scale)
        .padding(.top, 14)
        .frame(height: 56 * max(scale, 0.9))
    }

    private var streamText: String {
        server.isStreaming ? "Streaming" : server.enabled ? "Streaming ready" : "Streaming off"
    }

    private var streamSymbol: String {
        server.isStreaming ? "dot.radiowaves.left.and.right"
            : server.enabled ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash"
    }
}

extension Notification.Name {
    /// ⌘, while the library is in front: its big-screen settings instead of the Settings window.
    static let showBigSettings = Notification.Name("nxl.showBigSettings")
}

/// ⌘,: the big-screen settings when the library window is in front, else the regular Settings window.
struct SettingsCommand: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Settings…") {
            if let w = LibraryWindow.find(), NSApp.keyWindow === w {
                NotificationCenter.default.post(name: .showBigSettings, object: nil)
            } else {
                openSettings()
            }
        }
        .keyboardShortcut(",")
        Button("Settings Window…") { openSettings() }
            .keyboardShortcut(",", modifiers: [.command, .option])
    }
}

/// The library window (the SwiftUI `Window(id: "library")` scene), for full screen and stream capture.
@MainActor
enum LibraryWindow {
    static func find() -> NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("library") == true }
            ?? NSApp.windows.first { $0.title == "NX Launcher+" && $0.canBecomeMain }
    }
}

/// Button hints along the bottom: the connected controller's glyphs, else keyboard keys. Each hint is also a button.
struct HintBar: View {
    struct Hint: Hashable {
        let action: GamepadNavigator.Action
        let key: String
        let title: String
    }

    let scale: CGFloat
    let hints: [Hint]
    var inset: CGFloat = 64
    var onTap: ((GamepadNavigator.Action) -> Void)?
    @Environment(GamepadNavigator.self) private var gamepad
    @Environment(LocalControllers.self) private var controllers
    @Environment(StreamServer.self) private var server
    @State private var hovered: GamepadNavigator.Action?

    var body: some View {
        HStack(spacing: 26 * scale) {
            if gamepad.style != .none {
                Label("Controller", systemImage: "gamecontroller.fill").foregroundStyle(.white.opacity(0.5))
                ForEach(Array(batteries.enumerated()), id: \.offset) { _, entry in
                    Label(entry.battery.shortText, systemImage: entry.battery.symbol)
                        .foregroundStyle(entry.battery.isLow ? Color.orange : .white.opacity(0.5))
                        .help("\(entry.name): battery \(entry.battery.text)")
                }
            }
            Spacer()
            ForEach(hints, id: \.self) { h in
                Button { onTap?(h.action) } label: {
                    HStack(spacing: 8 * scale) {
                        if gamepad.style != .none, let symbol = gamepad.symbol(h.action) {
                            Image(systemName: symbol).font(.system(size: 22 * scale))
                        } else {
                            Text(h.key).font(.system(size: 13 * scale, weight: .bold)).monospaced()
                                .padding(.horizontal, 7 * scale).padding(.vertical, 3 * scale)
                                .background(RoundedRectangle(cornerRadius: 5 * scale).strokeBorder(.white.opacity(0.5)))
                        }
                        Text(h.title)
                    }
                    .padding(.horizontal, 10 * scale).padding(.vertical, 5 * scale)
                    .background(Capsule().fill(.white.opacity(hovered == h.action ? 0.16 : 0)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(onTap == nil)
                .onHover { hovered = $0 ? h.action : (hovered == h.action ? nil : hovered) }
            }
        }
        .font(.system(size: 16 * scale, weight: .semibold))
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, inset * scale)
        .padding(.vertical, 16 * scale)
        .background(.black.opacity(0.35))
    }

    /// The batteries of the controllers driving the launcher: a streaming client's while it streams the launcher, else
    /// the Mac's own.
    private var batteries: [(name: String, battery: ControllerBattery)] {
        if gamepad.remoteKind != nil {
            return server.controllers.compactMap { c in c.battery.map { ("Player \(c.index + 1)", $0) } }
        }
        return controllers.connected.compactMap { p in p.battery.map { (p.name, $0) } }
    }
}
