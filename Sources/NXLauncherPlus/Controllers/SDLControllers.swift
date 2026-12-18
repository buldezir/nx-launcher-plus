import CSDL3
import Foundation
import GameController
import IOKit.hid

/// Reads every controller through SDL3, which knows many more than macOS does (its HIDAPI drivers, Flydigi's included,
/// plus GameController's own pads), and passes them to the hub. SDL runs on the main thread, polled by a timer: often
/// while a controller is open, rarely otherwise (just enough to notice one connecting).
@MainActor
final class SDLControllers {
    private let hub: LocalControllerHub
    private var timer: DispatchSourceTimer?
    private var interval: DispatchTimeInterval?
    private var open: [SDL_JoystickID: Pad] = [:]
    private var pads: [SDL_JoystickID: LocalPad] = [:]
    private var nextBattery = Date.distantPast

    private struct Pad {
        let pad: OpaquePointer
        let id: UInt64
        let motion: Bool
    }

    init(hub: LocalControllerHub) throws {
        self.hub = hub
        SDL_SetHint("SDL_JOYSTICK_ALLOW_BACKGROUND_EVENTS", "1")   // a game is in front while we read for it
        SDL_SetHint("SDL_NO_SIGNAL_HANDLERS", "1")
        guard SDL_Init(SDL_InitFlags(SDL_INIT_GAMEPAD)) else {
            throw StreamError("SDL did not start: \(String(cString: SDL_GetError()))")
        }
        let v = SDL_GetVersion()
        log.info("SDL \(v / 1_000_000).\(v / 1000 % 1000).\(v % 1000) reads controllers")
        poll()
    }

    func stop() {
        timer?.cancel(); timer = nil
        for (_, p) in open { SDL_CloseGamepad(p.pad); hub.disconnect(p.id) }
        open.removeAll()
        SDL_QuitSubSystem(SDL_InitFlags(SDL_INIT_GAMEPAD))
        SDL_Quit()
    }

    /// A game's rumble for controller `id`: its strong (low frequency) and weak (high frequency) motor, 0...1. SDL stops it
    /// after a second unless it is said again (the game's NXRemote repeats a held one).
    func rumble(_ id: UInt64, strong: Float, weak: Float) {
        guard let p = open.values.first(where: { $0.id == id }) else { return }
        func level(_ x: Float) -> UInt16 { x.isFinite ? UInt16(clamping: Int((min(1, max(0, x)) * 65535).rounded())) : 0 }
        _ = SDL_RumbleGamepad(p.pad, level(strong), level(weak), 1000)
    }

    private func poll() {
        var e = SDL_Event()
        while SDL_PollEvent(&e) {
            switch e.type {
            case SDL_EVENT_GAMEPAD_ADDED.rawValue: add(e.gdevice.which)
            case SDL_EVENT_GAMEPAD_REMOVED.rawValue: remove(e.gdevice.which)
            default: break
            }
        }
        for p in open.values { read(p) }
        if Date() >= nextBattery {   // SDL keeps it current; it changes slowly
            nextBattery = Date().addingTimeInterval(10)
            for which in open.keys { readBattery(which) }
        }
        schedule(open.isEmpty ? .milliseconds(100) : .milliseconds(8))
    }

    private func schedule(_ every: DispatchTimeInterval) {
        guard every != interval else { return }
        interval = every
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + every, repeating: every, leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.poll() } }
        t.resume()
        timer = t
    }

    private func add(_ which: SDL_JoystickID) {
        guard open[which] == nil, let pad = SDL_OpenGamepad(which) else { return }
        let name = SDL_GetGamepadName(pad).map { String(cString: $0) } ?? "Controller"
        let visible = Self.gameControllerReads(vendor: SDL_GetGamepadVendor(pad), product: SDL_GetGamepadProduct(pad))
        // motion only for pads games cannot read themselves: it is not used otherwise
        var motion = false
        if !visible, SDL_GamepadHasSensor(pad, SDL_SENSOR_GYRO), SDL_GamepadHasSensor(pad, SDL_SENSOR_ACCEL) {
            motion = SDL_SetGamepadSensorEnabled(pad, SDL_SENSOR_GYRO, true) && SDL_SetGamepadSensorEnabled(pad, SDL_SENSOR_ACCEL, true)
        }
        let p = Pad(pad: pad, id: 0x5D1_0000_0000 | UInt64(which), motion: motion)
        open[which] = p
        pads[which] = LocalPad(id: p.id, name: name, kind: Self.kind(SDL_GetGamepadType(pad)), motion: motion, systemVisible: visible,
                               battery: Self.battery(pad))
        hub.connect(pads[which]!)
        log.info("SDL: \(name, privacy: .public) connected\(visible ? " (GameController reads it too)" : "", privacy: .public), battery \(self.pads[which]?.battery?.text ?? "unknown", privacy: .public)")
        read(p)
    }

    private func remove(_ which: SDL_JoystickID) {
        pads[which] = nil
        guard let p = open.removeValue(forKey: which) else { return }
        SDL_CloseGamepad(p.pad)
        hub.disconnect(p.id)
    }

    private func read(_ p: Pad) {
        let pad = p.pad
        func button(_ b: SDL_GamepadButton, _ flag: UInt32) -> UInt32 { SDL_GetGamepadButton(pad, b) ? flag : 0 }
        func axis(_ a: SDL_GamepadAxis) -> Int16 { max(-32767, SDL_GetGamepadAxis(pad, a)) }
        func trigger(_ a: SDL_GamepadAxis) -> UInt8 { UInt8(clamping: Int(SDL_GetGamepadAxis(pad, a)) / 128) }
        var s = LocalPadState()
        // SDL names face buttons by position, as Moonlight does: south is A
        s.buttons = button(SDL_GAMEPAD_BUTTON_SOUTH, MLButton.a) | button(SDL_GAMEPAD_BUTTON_EAST, MLButton.b)
            | button(SDL_GAMEPAD_BUTTON_WEST, MLButton.x) | button(SDL_GAMEPAD_BUTTON_NORTH, MLButton.y)
            | button(SDL_GAMEPAD_BUTTON_BACK, MLButton.back) | button(SDL_GAMEPAD_BUTTON_GUIDE, MLButton.special)
            | button(SDL_GAMEPAD_BUTTON_START, MLButton.play)
            | button(SDL_GAMEPAD_BUTTON_LEFT_STICK, MLButton.lsClick) | button(SDL_GAMEPAD_BUTTON_RIGHT_STICK, MLButton.rsClick)
            | button(SDL_GAMEPAD_BUTTON_LEFT_SHOULDER, MLButton.lb) | button(SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER, MLButton.rb)
            | button(SDL_GAMEPAD_BUTTON_DPAD_UP, MLButton.up) | button(SDL_GAMEPAD_BUTTON_DPAD_DOWN, MLButton.down)
            | button(SDL_GAMEPAD_BUTTON_DPAD_LEFT, MLButton.left) | button(SDL_GAMEPAD_BUTTON_DPAD_RIGHT, MLButton.right)
            | button(SDL_GAMEPAD_BUTTON_MISC1, MLButton.misc) | button(SDL_GAMEPAD_BUTTON_TOUCHPAD, MLButton.touchpad)
            | button(SDL_GAMEPAD_BUTTON_RIGHT_PADDLE1, MLButton.paddle1) | button(SDL_GAMEPAD_BUTTON_LEFT_PADDLE1, MLButton.paddle2)
            | button(SDL_GAMEPAD_BUTTON_RIGHT_PADDLE2, MLButton.paddle3) | button(SDL_GAMEPAD_BUTTON_LEFT_PADDLE2, MLButton.paddle4)
        // SDL's y axes point down; Moonlight's up
        s.lx = axis(SDL_GAMEPAD_AXIS_LEFTX); s.ly = -axis(SDL_GAMEPAD_AXIS_LEFTY)
        s.rx = axis(SDL_GAMEPAD_AXIS_RIGHTX); s.ry = -axis(SDL_GAMEPAD_AXIS_RIGHTY)
        s.leftTrigger = trigger(SDL_GAMEPAD_AXIS_LEFT_TRIGGER); s.rightTrigger = trigger(SDL_GAMEPAD_AXIS_RIGHT_TRIGGER)
        hub.state(p.id, s)
        guard p.motion else { return }
        var accel = [Float](repeating: 0, count: 3), gyro = [Float](repeating: 0, count: 3)
        guard SDL_GetGamepadSensorData(pad, SDL_SENSOR_ACCEL, &accel, 3), SDL_GetGamepadSensorData(pad, SDL_SENSOR_GYRO, &gyro, 3) else { return }
        // SDL: m/s² and rad/s in its frame, the one Moonlight uses (which takes degrees per second)
        hub.motion(p.id, accel: SIMD3(accel[0], accel[1], accel[2]), gyro: SIMD3(gyro[0], gyro[1], gyro[2]) * (180 / .pi))
    }

    private func readBattery(_ which: SDL_JoystickID) {
        guard let p = open[which], var pad = pads[which] else { return }
        let b = Self.battery(p.pad)
        guard b != pad.battery else { return }
        log.info("SDL: \(pad.name, privacy: .public) battery \(b?.text ?? "unknown", privacy: .public)")
        pad.battery = b
        pads[which] = pad
        hub.connect(pad)
    }

    private static func battery(_ pad: OpaquePointer) -> ControllerBattery? {
        var percent: Int32 = -1
        let state = SDL_GetGamepadPowerInfo(pad, &percent)
        let p = percent >= 0 ? Int(percent) : nil
        switch state {
        case SDL_POWERSTATE_ON_BATTERY: return ControllerBattery(percent: p, state: .discharging)
        case SDL_POWERSTATE_CHARGING: return ControllerBattery(percent: p, state: .charging)
        case SDL_POWERSTATE_CHARGED: return ControllerBattery(percent: 100, state: .full)
        default: return nil   // no battery (wired), unknown
        }
    }

    private static func kind(_ t: SDL_GamepadType) -> ControllerInfo.Kind {
        switch t {
        case SDL_GAMEPAD_TYPE_XBOX360, SDL_GAMEPAD_TYPE_XBOXONE: .xbox
        case SDL_GAMEPAD_TYPE_PS3, SDL_GAMEPAD_TYPE_PS4, SDL_GAMEPAD_TYPE_PS5: .playStation
        case SDL_GAMEPAD_TYPE_NINTENDO_SWITCH_PRO, SDL_GAMEPAD_TYPE_NINTENDO_SWITCH_JOYCON_LEFT,
             SDL_GAMEPAD_TYPE_NINTENDO_SWITCH_JOYCON_RIGHT, SDL_GAMEPAD_TYPE_NINTENDO_SWITCH_JOYCON_PAIR: .nintendo
        default: .unknown
        }
    }

    /// Whether macOS's GameController framework reads this controller, so games get it without us. SDL reads those too
    /// (through its MFi driver, or its own driver for the same device). Unknown devices count as read: a pad doubled in a
    /// game is worse than one the game misses.
    static func gameControllerReads(vendor: UInt16, product: UInt16) -> Bool {
        guard vendor != 0 else { return true }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, [kIOHIDVendorIDKey: Int(vendor), kIOHIDProductIDKey: Int(product)] as CFDictionary)
        guard let devices = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice>, !devices.isEmpty else { return true }
        return devices.contains { GCController.supportsHIDDevice($0) }
    }
}
