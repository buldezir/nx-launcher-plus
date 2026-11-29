import AppKit
import Foundation
import GameController
import Observation

/// Turns local game controllers into menu actions for the home screen: D-pad and left stick move (with key-repeat),
/// face buttons act, only while this app is in front. Controllers are also watched in the background for the exit
/// combo (held for a second) that quits the game being played; the game still gets every input. Controllers read
/// through SDL or Flydigi's protocol (LocalControllers) come in through `remote(_:pressed:)`, as a streaming client's do.
@Observable
@MainActor
final class GamepadNavigator {
    enum Action { case left, right, up, down, confirm, back, secondary, tertiary, previousPage, nextPage, menu, view }

    enum Style { case none, xbox, playStation, nintendo, generic }

    /// The connected controller's family, for button hints (none: show keyboard hints).
    var style: Style {
        switch remoteKind {
        case .xbox?: .xbox
        case .playStation?: .playStation
        case .nintendo?: .nintendo
        case .steam?, .unknown?: .generic
        case nil:
            switch (localStyle, extraKind) {
            case (.none, .xbox?): .xbox
            case (.none, .playStation?): .playStation
            case (.none, .nintendo?): .nintendo
            case (.none, .steam?), (.none, .unknown?): .generic
            default: localStyle
            }
        }
    }
    private(set) var localStyle: Style = .none
    /// The first controller read through SDL or Flydigi's protocol: its glyphs show when GameController has none.
    var extraKind: ControllerInfo.Kind?
    /// Off while SDL reads the controllers, GameController's included: they would act twice.
    var usesGameController = true {
        didSet {
            guard usesGameController != oldValue else { return }
            GCController.controllers().forEach(usesGameController ? attach : detach)
            release()
            refreshStyle()
        }
    }
    /// The streaming client's controller while the stream shows the launcher: its glyphs win over local pads.
    var remoteKind: ControllerInfo.Kind?
    @ObservationIgnored var onAction: ((Action) -> Void)?
    /// While the in-game menu is open, its actions go there instead of to the library.
    @ObservationIgnored var overlayHandler: ((Action) -> Void)?
    /// What opens the in-game menu, and what to do then (also while a game is in front: pads are watched in the
    /// background; the game still gets every input).
    @ObservationIgnored var trigger: OverlayTrigger = .holdGuide
    @ObservationIgnored var onTrigger: (() -> Void)?
    /// Guide / Home went down, in front or not (whatever the trigger is).
    @ObservationIgnored var onGuide: (() -> Void)?
    @ObservationIgnored private var comboTimer: Timer?
    @ObservationIgnored private var triggerDown = false

    @ObservationIgnored private var repeatTimer: Timer?
    @ObservationIgnored private var heldDirection: Action?
    @ObservationIgnored private var stickDirection: Action?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init() {
        GCController.shouldMonitorBackgroundEvents = true
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                if let self, self.usesGameController, let c = n.object as? GCController { self.attach(c) }
                self?.refreshStyle()
            }
        })
        observers.append(nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.release(); self?.refreshStyle() }
        })
        GCController.controllers().forEach(attach)
        refreshStyle()
    }

    /// Input from a streaming client or an SDL / Flydigi controller (LauncherInputSink): directions repeat while held,
    /// like a local pad.
    func remote(_ action: Action, pressed: Bool) {
        switch action {
        case .left, .right, .up, .down: pressed ? hold(action) : letGo(action)
        default: if pressed { deliver(action) }
        }
    }

    /// SF Symbol for a face button on the current controller (a.circle, xmark.circle, …).
    func symbol(_ action: Action) -> String? {
        if let remoteKind { return Self.remoteSymbol(action, kind: remoteKind) }
        guard usesGameController, let pad = GCController.current?.extendedGamepad ?? GCController.controllers().first?.extendedGamepad else {
            return extraKind.flatMap { Self.remoteSymbol(action, kind: $0) }
        }
        let button: GCControllerButtonInput? = switch action {
        case .confirm: pad.buttonA
        case .back: pad.buttonB
        case .secondary: pad.buttonX
        case .tertiary: pad.buttonY
        case .menu: pad.buttonMenu
        case .view: pad.buttonOptions
        case .previousPage: pad.leftShoulder
        case .nextPage: pad.rightShoulder
        default: nil
        }
        return button?.sfSymbolsName
    }

    /// Clients report face buttons by position (south = A), so a Nintendo pad's south button reads "B".
    private static func remoteSymbol(_ action: Action, kind: ControllerInfo.Kind) -> String? {
        switch (kind, action) {
        case (.playStation, .confirm): "xmark.circle"
        case (.playStation, .back): "circle.circle"
        case (.playStation, .secondary): "square.circle"
        case (.playStation, .tertiary): "triangle.circle"
        case (.playStation, .previousPage): "l1.rectangle.roundedbottom"
        case (.playStation, .nextPage): "r1.rectangle.roundedbottom"
        case (.nintendo, .confirm): "b.circle"
        case (.nintendo, .back): "a.circle"
        case (.nintendo, .secondary): "y.circle"
        case (.nintendo, .tertiary): "x.circle"
        case (.nintendo, .previousPage): "l.rectangle.roundedbottom"
        case (.nintendo, .nextPage): "r.rectangle.roundedbottom"
        case (.nintendo, .menu): "plus.circle"
        case (.nintendo, .view): "minus.circle"
        case (.playStation, .menu): "line.3.horizontal.circle"
        case (.playStation, .view): "square.and.arrow.up.circle"
        case (_, .view): "rectangle.on.rectangle.circle"
        case (_, .confirm): "a.circle"
        case (_, .back): "b.circle"
        case (_, .secondary): "x.circle"
        case (_, .tertiary): "y.circle"
        case (_, .previousPage): "lb.rectangle.roundedbottom"
        case (_, .nextPage): "rb.rectangle.roundedbottom"
        case (_, .menu): "line.3.horizontal.circle"
        default: nil
        }
    }

    private func refreshStyle() {
        guard usesGameController, let c = GCController.current ?? GCController.controllers().first, c.extendedGamepad != nil else { localStyle = .none; return }
        let category = c.productCategory.lowercased()
        localStyle = c.extendedGamepad is GCXboxGamepad ? .xbox
            : c.extendedGamepad is GCDualSenseGamepad || c.extendedGamepad is GCDualShockGamepad ? .playStation
            : category.contains("switch") || category.contains("joy-con") || category.contains("nintendo") ? .nintendo
            : .generic
    }

    private func attach(_ controller: GCController) {
        controller.handlerQueue = .main
        guard let pad = controller.extendedGamepad else { return }
        // Physical positions: the bottom face button confirms, the right one goes back, as on most platforms' menus.
        bind(pad.buttonA, .confirm)
        bind(pad.buttonB, .back)
        bind(pad.buttonX, .secondary)
        bind(pad.buttonY, .tertiary)
        bind(pad.buttonMenu, .menu)
        if let options = pad.buttonOptions { bind(options, .view) }
        pad.buttonHome?.pressedChangedHandler = { [weak self] _, _, pressed in
            MainActor.assumeIsolated { if pressed { self?.onGuide?() } }
        }
        bind(pad.leftShoulder, .previousPage)
        bind(pad.rightShoulder, .nextPage)
        bindDirection(pad.dpad.left, .left); bindDirection(pad.dpad.right, .right)
        bindDirection(pad.dpad.up, .up); bindDirection(pad.dpad.down, .down)
        pad.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in
            MainActor.assumeIsolated { if self?.listening == true { self?.stick(x: x, y: y) } }
        }
        pad.valueChangedHandler = { [weak self] gamepad, _ in
            MainActor.assumeIsolated { self?.checkTrigger(gamepad) }
        }
    }

    private func detach(_ controller: GCController) {
        guard let pad = controller.extendedGamepad else { return }
        for b in [pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY, pad.buttonMenu, pad.leftShoulder, pad.rightShoulder,
                  pad.dpad.left, pad.dpad.right, pad.dpad.up, pad.dpad.down] + [pad.buttonOptions].compactMap({ $0 }) {
            b.pressedChangedHandler = nil
        }
        pad.buttonHome?.pressedChangedHandler = nil
        pad.leftThumbstick.valueChangedHandler = nil
        pad.valueChangedHandler = nil
        comboTimer?.invalidate(); comboTimer = nil
    }

    /// Fires `onTrigger` as the trigger goes down, or once it has been held for its `holdSeconds`.
    private func checkTrigger(_ p: GCExtendedGamepad) {
        let backStart = (p.buttonOptions?.isPressed ?? false) && p.buttonMenu.isPressed
        let held = switch trigger {
        case .off: false
        case .tapGuide, .holdGuide: p.buttonHome?.isPressed ?? false
        case .backStart: backStart
        case .shouldersBackStart: backStart && p.leftShoulder.isPressed && p.rightShoulder.isPressed
        }
        if !held { comboTimer?.invalidate(); comboTimer = nil; triggerDown = false; return }
        guard !triggerDown else { return }
        triggerDown = true
        guard trigger.holdSeconds > 0 else { onTrigger?(); return }
        comboTimer = Timer.scheduledTimer(withTimeInterval: trigger.holdSeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.onTrigger?() }
        }
    }

    /// Controllers act on the app while it is in front, or while the in-game menu is open (over a game macOS still
    /// counts as frontmost).
    var listening: Bool { NSApp.isActive || overlayHandler != nil }

    /// The in-game menu while it is open, else the library.
    private func deliver(_ action: Action) {
        if let overlayHandler { overlayHandler(action) } else { onAction?(action) }
    }

    private func bind(_ button: GCControllerButtonInput, _ action: Action) {
        button.pressedChangedHandler = { [weak self] _, _, pressed in
            MainActor.assumeIsolated { if pressed && self?.listening == true { self?.deliver(action) } }
        }
    }

    private func bindDirection(_ button: GCControllerButtonInput, _ action: Action) {
        button.pressedChangedHandler = { [weak self] _, _, pressed in
            MainActor.assumeIsolated {
                if !pressed { self?.letGo(action) } else if self?.listening == true { self?.hold(action) }
            }
        }
    }

    private func stick(x: Float, y: Float) {
        let dir: Action? = abs(x) > abs(y)
            ? (x > 0.55 ? .right : x < -0.55 ? .left : nil)
            : (y > 0.55 ? .up : y < -0.55 ? .down : nil)
        let released = max(abs(x), abs(y)) < 0.35
        if let dir, dir != stickDirection {
            if let old = stickDirection { letGo(old) }
            stickDirection = dir; hold(dir)
        } else if released, let old = stickDirection {
            stickDirection = nil; letGo(old)
        }
    }

    /// First step at once, then repeat after a pause, like a held arrow key.
    private func hold(_ action: Action) {
        heldDirection = action
        deliver(action)
        repeatTimer?.invalidate()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.38, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.heldDirection == action else { return }
                self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.11, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.heldDirection == action else { return }
                        self.deliver(action)
                    }
                }
            }
        }
    }

    private func letGo(_ action: Action) {
        guard heldDirection == action else { return }
        release()
    }

    private func release() {
        heldDirection = nil
        repeatTimer?.invalidate(); repeatTimer = nil
    }
}
