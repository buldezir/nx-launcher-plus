import Foundation
import GameController
import Observation

/// Turns local game controllers into menu actions for the home screen: D-pad and left stick move (with key-repeat),
/// face buttons act. GameController only delivers input while this app is frontmost, so a running game keeps its pads.
@Observable
@MainActor
final class GamepadNavigator {
    enum Action { case left, right, up, down, confirm, back, secondary, tertiary, previousPage, nextPage, menu }

    enum Style { case none, xbox, playStation, nintendo, generic }

    /// The connected controller's family, for button hints (none: show keyboard hints).
    private(set) var style: Style = .none
    @ObservationIgnored var onAction: ((Action) -> Void)?

    @ObservationIgnored private var repeatTimer: Timer?
    @ObservationIgnored private var heldDirection: Action?
    @ObservationIgnored private var stickDirection: Action?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated { if let c = n.object as? GCController { self?.attach(c) }; self?.refreshStyle() }
        })
        observers.append(nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.release(); self?.refreshStyle() }
        })
        GCController.controllers().forEach(attach)
        refreshStyle()
    }

    /// SF Symbol for a face button on the current controller (a.circle, xmark.circle, …).
    func symbol(_ action: Action) -> String? {
        guard let pad = GCController.current?.extendedGamepad ?? GCController.controllers().first?.extendedGamepad else { return nil }
        let button: GCControllerButtonInput? = switch action {
        case .confirm: pad.buttonA
        case .back: pad.buttonB
        case .secondary: pad.buttonX
        case .tertiary: pad.buttonY
        case .menu: pad.buttonMenu
        case .previousPage: pad.leftShoulder
        case .nextPage: pad.rightShoulder
        default: nil
        }
        return button?.sfSymbolsName
    }

    private func refreshStyle() {
        guard let c = GCController.current ?? GCController.controllers().first, c.extendedGamepad != nil else { style = .none; return }
        let category = c.productCategory.lowercased()
        style = c.extendedGamepad is GCXboxGamepad ? .xbox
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
        bind(pad.leftShoulder, .previousPage)
        bind(pad.rightShoulder, .nextPage)
        bindDirection(pad.dpad.left, .left); bindDirection(pad.dpad.right, .right)
        bindDirection(pad.dpad.up, .up); bindDirection(pad.dpad.down, .down)
        pad.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in
            MainActor.assumeIsolated { self?.stick(x: x, y: y) }
        }
    }

    private func bind(_ button: GCControllerButtonInput, _ action: Action) {
        button.pressedChangedHandler = { [weak self] _, _, pressed in
            MainActor.assumeIsolated { if pressed { self?.onAction?(action) } }
        }
    }

    private func bindDirection(_ button: GCControllerButtonInput, _ action: Action) {
        button.pressedChangedHandler = { [weak self] _, _, pressed in
            MainActor.assumeIsolated { pressed ? self?.hold(action) : self?.letGo(action) }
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
        onAction?(action)
        repeatTimer?.invalidate()
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.38, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.heldDirection == action else { return }
                self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.11, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.heldDirection == action else { return }
                        self.onAction?(action)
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
