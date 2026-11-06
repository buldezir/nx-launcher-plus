import Foundation

/// Client input while the stream shows the big-screen launcher: controllers and arrow/Return/Esc keys become menu
/// actions (the same ones local controllers produce). Face buttons arrive by position: south confirms, east goes back.
final class LauncherInputSink: InputSink, @unchecked Sendable {
    typealias Action = GamepadNavigator.Action
    /// (action, pressed); directions also report their release so a held direction repeats.
    private let deliver: @Sendable (Action, Bool) -> Void
    private let lock = NSLock()
    private var buttons: [Int: UInt32] = [:]
    private var held: Set<Action> = []

    private static let stickOn: Int32 = 18_000, stickOff: Int32 = 11_500
    /// Virtual bits for the left stick's directions, above Moonlight's flags.
    private static let stickUp: UInt32 = 1 << 28, stickDown: UInt32 = 1 << 29, stickLeft: UInt32 = 1 << 30, stickRight: UInt32 = 1 << 31

    private static let map: [(UInt32, Action)] = [
        (MLButton.up | stickUp, .up), (MLButton.down | stickDown, .down),
        (MLButton.left | stickLeft, .left), (MLButton.right | stickRight, .right),
        (MLButton.a, .confirm), (MLButton.b, .back), (MLButton.x, .secondary), (MLButton.y, .tertiary),
        (MLButton.lb, .previousPage), (MLButton.rb, .nextPage),
    ]

    init(deliver: @escaping @Sendable (Action, Bool) -> Void) { self.deliver = deliver }

    func handle(_ input: RemoteInput) {
        switch input {
        case .gamepad(let s):
            let events = lock.withLock { () -> [(Action, Bool)] in
                let before = buttons[s.index] ?? 0
                var now = s.buttons & ~(Self.stickUp | Self.stickDown | Self.stickLeft | Self.stickRight)
                now |= Self.stickBits(lx: Int32(s.lx), ly: Int32(s.ly), held: before)
                buttons[s.index] = now
                return transitions(before: before, now: now)
            }
            events.forEach { deliver($0.0, $0.1) }
        case .key(let vk, let down, _):
            let action: Action? = switch vk {
            case 0x25: .left
            case 0x26: .up
            case 0x27: .right
            case 0x28: .down
            case 0x0D, 0x20: .confirm
            case 0x1B, 0x08: .back
            case 0x21: .previousPage   // page up
            case 0x22: .nextPage
            default: nil
            }
            guard let action else { return }
            let pass = lock.withLock { () -> Bool in
                if down { return held.insert(action).inserted }       // ignore the client's key auto-repeat: we repeat ourselves
                return held.remove(action) != nil
            }
            if pass { deliver(action, down) }
        default:
            break   // mouse and touch: not used by the big-screen view yet
        }
    }

    func reset() {
        let released = lock.withLock { () -> [Action] in
            let directions: Set<Action> = [.up, .down, .left, .right]
            var out = Array(held.intersection(directions))
            for (_, bits) in buttons { out += transitions(before: bits, now: 0).filter { !$0.1 }.map(\.0) }
            buttons.removeAll(); held.removeAll()
            return out
        }
        released.forEach { deliver($0, false) }
    }

    private func transitions(before: UInt32, now: UInt32) -> [(Action, Bool)] {
        var out: [(Action, Bool)] = []
        for (mask, action) in Self.map {
            let was = before & mask != 0, is_ = now & mask != 0
            if was != is_ { out.append((action, is_)) }
        }
        return out
    }

    /// Left stick as four virtual buttons, with hysteresis; y is up-positive (XInput).
    private static func stickBits(lx: Int32, ly: Int32, held: UInt32) -> UInt32 {
        func keep(_ bit: UInt32, _ v: Int32) -> Bool { held & bit != 0 && v > stickOff }
        if keep(stickRight, lx) { return stickRight }
        if keep(stickLeft, -lx) { return stickLeft }
        if keep(stickUp, ly) { return stickUp }
        if keep(stickDown, -ly) { return stickDown }
        if abs(lx) >= abs(ly) {
            if lx > stickOn { return stickRight }
            if lx < -stickOn { return stickLeft }
        } else {
            if ly > stickOn { return stickUp }
            if ly < -stickOn { return stickDown }
        }
        return 0
    }
}

/// A game started from the streamed launcher: input goes to the game, except the Home/Guide button (or Back+Start
/// together), which brings the launcher back while the game keeps running.
final class LauncherGameSink: InputSink, @unchecked Sendable {
    private let inner: InputSink
    private let onHome: @Sendable () -> Void
    private let lock = NSLock()
    private var fired = false

    init(inner: InputSink, onHome: @escaping @Sendable () -> Void) {
        self.inner = inner
        self.onHome = onHome
    }

    func handle(_ input: RemoteInput) {
        guard case .gamepad(var s) = input else { inner.handle(input); return }
        let combo = s.buttons & MLButton.special != 0 || s.buttons & (MLButton.back | MLButton.play) == (MLButton.back | MLButton.play)
        let fire = lock.withLock { () -> Bool in
            defer { fired = combo }
            return combo && !fired
        }
        if fire {
            inner.reset()
            onHome()
            return
        }
        s.buttons &= ~MLButton.special
        inner.handle(.gamepad(s))
    }

    func reset() { inner.reset() }
}
