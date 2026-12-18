import AppKit
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

/// The in-game menu: the controller trigger (Settings › In-Game Menu) opens it over the game in front, full screen games
/// included. It is a non-activating panel: activating NX Launcher+ over another app's full-screen Space is refused (or
/// shows the Space of NX Launcher+'s own windows), while a non-activating panel joins the game's Space and takes the
/// keyboard, and the game's window gives up key status. SDL / Flydigi pads stop reaching the game meanwhile; Resume
/// gives the game its focus back. It offers Resume, a screenshot of the game's window, the controllers with their
/// batteries and the A/B X/Y swap, the library (the game keeps running) and Quit.
@Observable
@MainActor
final class GameOverlay {
    enum Row: CaseIterable { case resume, screenshot, swap, library, quit }

    private(set) var game: Game?
    private(set) var focus: Row = .resume
    /// Quit was pressed once: a second press quits.
    private(set) var confirmingQuit = false
    /// What the last action did ("Screenshot saved …"), or why it could not.
    private(set) var note: String?
    var isShown: Bool { game != nil }

    @ObservationIgnored private let runner: GameRunner
    @ObservationIgnored let controllers: LocalControllers
    @ObservationIgnored private let navigator: GamepadNavigator
    @ObservationIgnored private let showLibrary: () -> Void
    /// The library again once a quit game is gone (AppModel.returnToLibrary).
    @ObservationIgnored private let returnToLibrary: @MainActor () -> Void
    @ObservationIgnored private var panel: OverlayPanel?
    @ObservationIgnored private var host: NSRunningApplication?

    init(runner: GameRunner, controllers: LocalControllers, navigator: GamepadNavigator, showLibrary: @escaping () -> Void,
         returnToLibrary: @escaping @MainActor () -> Void) {
        self.runner = runner
        self.controllers = controllers
        self.navigator = navigator
        self.showLibrary = showLibrary
        self.returnToLibrary = returnToLibrary
    }

    func show(_ game: Game, host: NSRunningApplication) {
        self.game = game
        self.host = host
        focus = .resume
        confirmingQuit = false
        note = nil
        controllers.refreshSystemPads()
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.setFrame(Self.screen(of: host.processIdentifier).frame, display: true)
        // over the game, on its Space (a full screen game's too), with the keyboard; the controllers come here
        navigator.overlayHandler = { [weak self] in self?.handle($0) }
        controllers.menuOpen = true
        panel.orderFrontRegardless()
        panel.makeKey()
        log.info("in-game menu over \(game.name, privacy: .public)")
    }

    /// Back to the game.
    func resume() {
        let host = self.host
        close()
        host?.activate()
    }

    func handle(_ action: GamepadNavigator.Action) {
        let rows = Row.allCases
        let i = rows.firstIndex(of: focus) ?? 0
        switch action {
        case .up: move(to: rows[max(0, i - 1)])
        case .down: move(to: rows[min(rows.count - 1, i + 1)])
        case .left, .right: if focus == .swap { run(.swap) }
        case .confirm: run(focus)
        case .back: if confirmingQuit { confirmingQuit = false } else { resume() }
        // Start and Back are the trigger's own buttons (Back + Start): they must not close what they opened
        case .menu, .view, .secondary, .tertiary, .previousPage, .nextPage: break
        }
    }

    func run(_ row: Row) {
        focus = row
        switch row {
        case .resume: resume()
        case .screenshot: Task { await screenshot() }
        case .swap:
            controllers.swapFaceButtons.toggle()
            note = "A/B and X/Y \(controllers.swapFaceButtons ? "swapped" : "by position"): controllers read through SDL or Flydigi follow at once, the others from the game's next start."
        case .library:
            showLibrary()   // while the menu has the keyboard: macOS lets the app bring its window up
            close()
        case .quit:
            guard confirmingQuit, let game else { confirmingQuit = true; return }
            log.info("in-game menu: quitting \(game.name, privacy: .public)")
            runner.stop(game, then: returnToLibrary)
            showLibrary()   // at once, while the menu has the keyboard; again once the game is gone
            close()
        }
    }

    private func move(to row: Row) {
        if row != focus { confirmingQuit = false }
        focus = row
    }

    private func close() {
        navigator.overlayHandler = nil
        controllers.menuOpen = false
        panel?.orderOut(nil)
        game = nil
        host = nil
    }

    // MARK: screenshot

    private func screenshot() async {
        guard let game, let pid = host?.processIdentifier else { return }
        note = "Taking a screenshot…"
        do {
            let url = try await Self.screenshot(pid: pid, name: game.name)
            note = "Screenshot saved: Pictures › NX Launcher+ › \(url.lastPathComponent)"
            log.info("screenshot of \(game.name, privacy: .public): \(url.path, privacy: .public)")
        } catch {
            note = error.localizedDescription
        }
    }

    /// The game's window alone (not this menu over it), at its pixel size, as a PNG in ~/Pictures/NX Launcher+.
    static func screenshot(pid: pid_t, name: String) async throws -> URL {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw StreamError("Allow Screen Recording for NX Launcher+ (System Settings › Privacy & Security) to take screenshots.")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard let window = content.windows
            .filter({ $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 200 })
            .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
        else { throw StreamError("The game's window was not found.") }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        config.width = Int(window.frame.width * scale)
        config.height = Int(window.frame.height * scale)
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)

        let folder = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("NX Launcher+")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = Date().formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) at \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
                                               timeZone: .current, calendar: .current))
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        let url = folder.appendingPathComponent("\(safe) \(stamp).png")
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw StreamError("The screenshot could not be written.")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw StreamError("The screenshot could not be written.") }
        return url
    }

    // MARK: window

    private func makePanel() -> OverlayPanel {
        let p = OverlayPanel(contentRect: NSScreen.main?.frame ?? .zero, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        p.level = .screenSaver
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.onAction = { [weak self] in self?.handle($0) }
        p.contentView = NSHostingView(rootView: GameOverlayView(overlay: self))
        return p
    }

    /// The display the game's window is on (else the main one).
    private static func screen(of pid: pid_t) -> NSScreen {
        // the window that shows; else wherever it is (on a Space that does not show)
        if let frame = GameWindowPlacement.windowFrame(pid, onScreenOnly: true) ?? GameWindowPlacement.windowFrame(pid) {
            let mid = CGPoint(x: frame.midX, y: frame.midY)
            if let s = NSScreen.screens.first(where: { $0.displayID.map { CGDisplayBounds($0).contains(mid) } ?? false }) { return s }
        }
        return NSScreen.main ?? NSScreen.screens[0]
    }
}

/// A borderless panel that takes the keyboard: arrows, Return and Escape work the menu as the controller does.
final class OverlayPanel: NSPanel {
    var onAction: ((GamepadNavigator.Action) -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) {
        let action: GamepadNavigator.Action? = switch event.keyCode {
        case 126: .up
        case 125: .down
        case 123: .left
        case 124: .right
        case 36, 76, 49: .confirm   // Return, Enter, Space
        case 53, 51: .back          // Escape, Delete
        default: nil
        }
        if let action { onAction?(action) } else { super.keyDown(with: event) }
    }
}

private struct GameOverlayView: View {
    let overlay: GameOverlay
    @State private var hovered: GameOverlay.Row?

    var body: some View {
        GeometryReader { geo in
            let s = max(0.75, min(geo.size.height / 1080, 2))
            ZStack {
                Color.black.opacity(0.6).ignoresSafeArea()
                    .onTapGesture { overlay.resume() }
                if let game = overlay.game {
                    card(game, s: s)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .preferredColorScheme(.dark)
    }

    private func card(_ game: Game, s: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 18 * s) {
            HStack(spacing: 16 * s) {
                Image(nsImage: GameIcons.icon(for: game)).resizable().frame(width: 64 * s, height: 64 * s)
                VStack(alignment: .leading, spacing: 4 * s) {
                    Text(game.name).font(.system(size: 26 * s, weight: .bold)).lineLimit(1)
                    Text("NX Launcher+").font(.system(size: 15 * s, weight: .semibold)).foregroundStyle(.white.opacity(0.55))
                }
            }
            VStack(spacing: 6 * s) {
                ForEach(GameOverlay.Row.allCases, id: \.self) { row in rowView(row, s: s) }
            }
            controllerList(s: s)
            if let note = overlay.note {
                Text(note).font(.system(size: 14 * s)).foregroundStyle(.white.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("A select · B back to the game · ↑↓ move")
                .font(.system(size: 13 * s, weight: .medium)).foregroundStyle(.white.opacity(0.4))
        }
        .padding(28 * s)
        .frame(width: 560 * s)
        .background(RoundedRectangle(cornerRadius: 22 * s).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 22 * s).strokeBorder(.white.opacity(0.12)))
        .foregroundStyle(.white)
    }

    private func rowView(_ row: GameOverlay.Row, s: CGFloat) -> some View {
        let focused = overlay.focus == row
        return Button { overlay.run(row) } label: {
            HStack(spacing: 14 * s) {
                Image(systemName: symbol(row)).font(.system(size: 20 * s, weight: .semibold)).frame(width: 28 * s)
                Text(title(row)).font(.system(size: 20 * s, weight: .semibold))
                Spacer()
                if row == .swap {
                    Text(overlay.controllers.swapFaceButtons ? "On" : "Off")
                        .font(.system(size: 17 * s, weight: .semibold)).foregroundStyle(.white.opacity(0.7))
                }
            }
            .padding(.horizontal, 16 * s).padding(.vertical, 12 * s)
            .background(RoundedRectangle(cornerRadius: 12 * s)
                .fill(focused ? Color.white.opacity(0.22) : hovered == row ? Color.white.opacity(0.1) : .clear))
            .foregroundStyle(row == .quit && overlay.confirmingQuit ? Color.orange : .white)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? row : (hovered == row ? nil : hovered) }
    }

    @ViewBuilder
    private func controllerList(s: CGFloat) -> some View {
        let pads = overlay.controllers.connected
        if !pads.isEmpty {
            VStack(alignment: .leading, spacing: 6 * s) {
                Text("Controllers").font(.system(size: 14 * s, weight: .bold)).foregroundStyle(.white.opacity(0.5))
                ForEach(pads) { pad in
                    HStack(spacing: 10 * s) {
                        Image(systemName: "gamecontroller.fill").foregroundStyle(.white.opacity(0.5))
                        Text(pad.name).lineLimit(1)
                        Spacer()
                        if let b = pad.battery {
                            Label(b.text, systemImage: b.symbol).foregroundStyle(b.isLow ? Color.orange : .white.opacity(0.7))
                        } else if pad.problem != nil {
                            Text("No input").foregroundStyle(.orange)
                        }
                    }
                    .font(.system(size: 15 * s, weight: .medium))
                }
            }
            .padding(.horizontal, 4 * s)
        }
    }

    private func title(_ row: GameOverlay.Row) -> String {
        switch row {
        case .resume: "Resume"
        case .screenshot: "Screenshot"
        case .swap: "Swap A/B and X/Y"
        case .library: "Library (game keeps running)"
        case .quit: overlay.confirmingQuit ? "Press A again to quit" : "Quit game"
        }
    }

    private func symbol(_ row: GameOverlay.Row) -> String {
        switch row {
        case .resume: "play.fill"
        case .screenshot: "camera.fill"
        case .swap: "arrow.left.arrow.right"
        case .library: "square.grid.2x2.fill"
        case .quit: "xmark.circle.fill"
        }
    }
}
