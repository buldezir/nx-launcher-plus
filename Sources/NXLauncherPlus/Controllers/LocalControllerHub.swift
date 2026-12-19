import Foundation

/// A controller read through SDL or Flydigi's vendor protocol rather than macOS's GameController framework.
struct LocalPad: Identifiable, Equatable, Sendable {
    let id: UInt64
    var name: String
    var kind: ControllerInfo.Kind
    var motion: Bool
    /// GameController reads it too (SDL also reads the pads macOS supports), so games read it themselves: it only
    /// drives the launcher and the exit combo.
    var systemVisible = false
    /// Why it gives no input, for Settings (Flydigi's third-party access is off, the controller is off).
    var problem: String?
    var battery: ControllerBattery?
}

/// One controller's buttons and axes in Moonlight's XInput layout: face buttons by position (south = A), sticks
/// ±32767 with y up, triggers 0-255.
struct LocalPadState: Equatable, Sendable {
    var buttons: UInt32 = 0
    var leftTrigger: UInt8 = 0, rightTrigger: UInt8 = 0
    var lx: Int16 = 0, ly: Int16 = 0, rx: Int16 = 0, ry: Int16 = 0

    func gamepad(index: Int, activeMask: Int) -> GamepadState {
        GamepadState(index: index, activeMask: activeMask, buttons: buttons, leftTrigger: leftTrigger, rightTrigger: rightTrigger,
                     lx: lx, ly: ly, rx: rx, ry: ry)
    }
}

/// Where SDL and Flydigi controllers go. They become the same input a streaming client's controllers are
/// (`RemoteInput`), so the existing sinks take them: the launcher's menu actions, and the local game in front (NXRemote
/// for nxnative, DSU for MacNativeGames). It also watches for the exit combo. Pads get player slots in the order they
/// connect. A game gets only the pads macOS does not show it, so no pad reaches a game twice. Sources call in from
/// their own threads.
final class LocalControllerHub: @unchecked Sendable {
    private let lock = NSLock()
    private var pads: [UInt64: LocalPad] = [:]
    private var order: [UInt64] = []
    private var slot: [UInt64: Int] = [:]          // launcher index, every pad
    private var gameSlot: [UInt64: Int] = [:]      // game player, pads the game cannot see itself
    private var states: [UInt64: LocalPadState] = [:]
    private var motionAt: [UInt64: UInt64] = [:]
    private var launcher: InputSink?
    private var game: InputSink?
    private var gameKey: String?
    private var trigger = OverlayTrigger.holdGuide
    private var triggerSince: UInt64?
    private var guideHeld = false

    /// Set before any source starts.
    var onPadsChanged: (@Sendable ([LocalPad]) -> Void)?
    /// The in-game menu's trigger went down (or was held long enough) on one of these pads.
    var onTrigger: (@Sendable () -> Void)?
    /// Guide went down on one of these pads (whatever the trigger is).
    var onGuide: (@Sendable () -> Void)?

    /// Motion goes to the game at most this often (a Vader 5 Pro reports at ~480 Hz).
    private static let motionInterval: UInt64 = 4_000_000

    // MARK: sources

    /// A pad arrives, or says something new about itself (its name, battery, or a problem). A game player is held only
    /// while the pad gives input: one switched off, asleep or locked lets its player go, and takes the lowest free one when
    /// it gives input again. So a controller that went away and came back (a Flydigi dongle connects anew when its
    /// controller wakes) is player 1 again, not player 2 behind a player 1 nobody holds.
    func connect(_ pad: LocalPad) {
        let (sink, events, list, note) = lock.withLock { () -> (InputSink?, [RemoteInput], [LocalPad], String?) in
            let isNew = pads[pad.id] == nil
            pads[pad.id] = pad
            var events: [RemoteInput] = []
            var note: String?
            if isNew {
                order.append(pad.id)
                slot[pad.id] = Self.free(slot)
            }
            if !pad.systemVisible {
                if pad.problem == nil, gameSlot[pad.id] == nil {
                    let g = Self.free(gameSlot)
                    gameSlot[pad.id] = g
                    note = "\(pad.name) is game player \(g + 1)"
                } else if pad.problem != nil, let g = gameSlot.removeValue(forKey: pad.id) {
                    states[pad.id] = nil
                    events.append(.gamepad(LocalPadState().gamepad(index: g, activeMask: Self.mask(gameSlot))))   // nothing stays pressed
                    note = "\(pad.name) lets game player \(g + 1) go (\(pad.problem ?? ""))"
                }
            }
            if let g = gameSlot[pad.id] { events.append(.gamepadArrival(Self.info(pad, index: g))) }
            return (game, events, padList(), note)
        }
        if let note { log.info("controllers: \(note, privacy: .public)") }
        if let sink { events.forEach(sink.handle) }
        onPadsChanged?(list)
    }

    func disconnect(_ id: UInt64) {
        let (deliveries, list) = lock.withLock { () -> ([(InputSink, RemoteInput)], [LocalPad]) in
            guard pads.removeValue(forKey: id) != nil else { return ([], padList()) }
            order.removeAll { $0 == id }
            states[id] = nil; motionAt[id] = nil
            var out: [(InputSink, RemoteInput)] = []
            // a last, empty state: whatever it held is let go
            if let s = slot.removeValue(forKey: id), let launcher {
                out.append((launcher, .gamepad(LocalPadState().gamepad(index: s, activeMask: Self.mask(slot)))))
            }
            if let g = gameSlot.removeValue(forKey: id) {
                if let game { out.append((game, .gamepad(LocalPadState().gamepad(index: g, activeMask: Self.mask(gameSlot))))) }
                log.info("controllers: game player \(g + 1) is free (its controller went away)")
            }
            return (out, padList())
        }
        for (sink, input) in deliveries { sink.handle(input) }
        onPadsChanged?(list)
        checkTrigger()
    }

    func state(_ id: UInt64, _ s: LocalPadState) {
        let deliveries = lock.withLock { () -> [(InputSink, RemoteInput)]? in
            guard pads[id] != nil, states[id] != s else { return nil }
            states[id] = s
            var out: [(InputSink, RemoteInput)] = []
            if let i = slot[id], let launcher { out.append((launcher, .gamepad(s.gamepad(index: i, activeMask: Self.mask(slot))))) }
            if let g = gameSlot[id], let game { out.append((game, .gamepad(s.gamepad(index: g, activeMask: Self.mask(gameSlot))))) }
            return out
        }
        guard let deliveries else { return }
        for (sink, input) in deliveries { sink.handle(input) }
        checkTrigger()
    }

    /// Motion in SDL's frame, as Moonlight sends it: acceleration in m/s² (gravity included, (0, 9.8, 0) lying face up),
    /// rotation in degrees per second.
    func motion(_ id: UInt64, accel: SIMD3<Float>, gyro: SIMD3<Float>) {
        let target = lock.withLock { () -> (InputSink, Int)? in
            guard let g = gameSlot[id], let game else { return nil }
            let now = DispatchTime.now().uptimeNanoseconds
            if let last = motionAt[id], now - last < Self.motionInterval { return nil }
            motionAt[id] = now
            return (game, g)
        }
        guard let (sink, index) = target else { return }
        sink.handle(.motion(index: index, sensor: .accelerometer, x: accel.x, y: accel.y, z: accel.z))
        sink.handle(.motion(index: index, sensor: .gyro, x: gyro.x, y: gyro.y, z: gyro.z))
    }

    // MARK: consumers

    func setLauncher(_ sink: InputSink?) {
        let old = lock.withLock { () -> InputSink? in defer { launcher = sink }; return launcher }
        old?.reset()
    }

    /// The game in front that takes these pads (`key` names it, so the same game keeps its sink), or nil.
    func setGame(_ sink: InputSink?, key: String?) {
        let (old, replay) = lock.withLock { () -> (InputSink?, [RemoteInput])? in
            guard key != gameKey else { return nil }
            let old = game
            game = sink; gameKey = key
            var replay: [RemoteInput] = []
            for id in order {
                guard let g = gameSlot[id], let pad = pads[id] else { continue }
                replay.append(.gamepadArrival(Self.info(pad, index: g)))
                if let s = states[id] { replay.append(.gamepad(s.gamepad(index: g, activeMask: Self.mask(gameSlot)))) }
            }
            return (old, replay)
        } ?? (nil, [])
        old?.reset()
        if let sink { replay.forEach(sink.handle) }
    }

    func setTrigger(_ t: OverlayTrigger) {
        lock.withLock { trigger = t; triggerSince = nil }
    }

    var currentPads: [LocalPad] { lock.withLock { padList() } }

    // MARK: helpers

    /// Down on any of these pads (held for the trigger's `holdSeconds`): fires `onTrigger` once per press.
    private func checkTrigger() {
        let guide = lock.withLock { () -> Bool in
            let held = states.values.contains { $0.buttons & MLButton.special != 0 }
            defer { guideHeld = held }
            return held && !guideHeld
        }
        if guide { onGuide?() }
        let fire = lock.withLock { () -> (token: UInt64, hold: Double)? in
            let mask = trigger.moonlightMask
            let held = mask != 0 && states.values.contains { $0.buttons & mask == mask }
            if !held { triggerSince = nil; return nil }
            if triggerSince != nil { return nil }
            let now = DispatchTime.now().uptimeNanoseconds
            triggerSince = now
            return (now, trigger.holdSeconds)
        }
        guard let fire else { return }
        guard fire.hold > 0 else { onTrigger?(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + fire.hold) { [weak self] in
            guard let self, self.lock.withLock({ self.triggerSince == fire.token }) else { return }
            self.onTrigger?()
        }
    }

    private func padList() -> [LocalPad] { order.compactMap { pads[$0] } }

    private static func free(_ used: [UInt64: Int]) -> Int {
        let taken = Set(used.values)
        return (0...).first { !taken.contains($0) }!
    }

    /// The controller playing game player `player` (a game's rumble goes back to it).
    func pad(forGamePlayer player: Int) -> UInt64? { lock.withLock { gameSlot.first { $0.value == player }?.key } }

    private static func mask(_ slots: [UInt64: Int]) -> Int { slots.values.reduce(0) { $0 | (1 << $1) } }

    private static func info(_ pad: LocalPad, index: Int) -> ControllerInfo {
        ControllerInfo(index: index, kind: pad.kind, capabilities: pad.motion ? [.gyro, .accelerometer] : [], supportedButtons: 0)
    }
}
