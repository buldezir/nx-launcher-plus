import Foundation
import IOKit.hid

/// Flydigi's "V2" vendor protocol (vendor 0x37D7: Vader 5 Pro, Apex 6 and their dongles). The controller speaks it on a
/// HID interface with usage page 0xFFA0, which macOS's GameController framework never sees as a controller. The
/// protocol comes from SDL's driver (src/joystick/hidapi/SDL_hidapi_flydigi.c). Packets are 32 bytes with no report ID:
/// `5A A5 <cmd> …`.
///
/// The controller streams its input (0xEF) only to an app that acquired it (0x1C), and only while "Allow third-party
/// apps to take over mappings" is on in Flydigi Space Station (status 0x10, byte 9). While an app holds it, its XInput
/// interface goes quiet.
enum Flydigi {
    static let vendorID = 0x37D7
    static let usagePage = 0xFFA0

    static let cmdInfo: UInt8 = 0x01
    static let cmdArch: UInt8 = 0x07
    static let cmdStatus: UInt8 = 0x10
    static let cmdStatusChanged: UInt8 = 0x11
    static let cmdAcquire: UInt8 = 0x1C
    /// Rumble: `12 06 <strong> <weak> <left trigger> <right trigger>`, each 0-255 (SDL_hidapi_flydigi.c SendRumbleV2).
    static let cmdHaptic: UInt8 = 0x12
    static let cmdInput: UInt8 = 0xEF

    static func modelName(_ id: Int) -> String? {
        switch id {
        case 19: "Apex 2"
        case 24, 26, 29: "Apex 3"
        case 84: "Apex 4"
        case 128, 129, 133, 134: "Apex 5"
        case 149, 150, 152: "Apex 6"
        case 20, 21, 23: "Vader 2"
        case 22: "Vader 2 Pro"
        case 28: "Vader 3"
        case 80, 81: "Vader 3 Pro"
        case 85, 91, 105: "Vader 4 Pro"
        case 130: "Vader 5 Pro"
        default: nil
        }
    }

    /// A report as the device sent it: the packet from its `5A A5` magic (a leading report ID is dropped), or nil.
    static func packet(_ raw: [UInt8]) -> [UInt8]? {
        var d = raw
        if let first = d.first, first != 0x5A { d.removeFirst() }
        guard d.count >= 31, d[0] == 0x5A, d[1] == 0xA5 else { return nil }
        return d.count >= 32 ? Array(d.prefix(32)) : d + [UInt8](repeating: 0, count: 32 - d.count)
    }

    /// A 0xEF input report: buttons in Moonlight's layout, and motion in SDL's frame (m/s², degrees per second), scaled
    /// as SDL scales the Vader 5 Pro (gyro ±2000 °/s, 4096 = 1 g).
    static func input(_ d: [UInt8]) -> (state: LocalPadState, accel: SIMD3<Float>, gyro: SIMD3<Float>)? {
        guard d.count >= 29, d[2] == cmdInput else { return nil }
        func s16(_ i: Int) -> Int16 { Int16(bitPattern: UInt16(d[i]) | UInt16(d[i + 1]) << 8) }
        func bit(_ byte: Int, _ mask: UInt8, _ flag: UInt32) -> UInt32 { d[byte] & mask != 0 ? flag : 0 }
        var s = LocalPadState()
        s.buttons = bit(11, 0x01, MLButton.up) | bit(11, 0x02, MLButton.right) | bit(11, 0x04, MLButton.down)
            | bit(11, 0x08, MLButton.left) | bit(11, 0x10, MLButton.a) | bit(11, 0x20, MLButton.b)
            | bit(11, 0x40, MLButton.back) | bit(11, 0x80, MLButton.x)
            | bit(12, 0x01, MLButton.y) | bit(12, 0x02, MLButton.play) | bit(12, 0x04, MLButton.lb) | bit(12, 0x08, MLButton.rb)
            | bit(12, 0x40, MLButton.lsClick) | bit(12, 0x80, MLButton.rsClick)
            // M1-M4 back paddles; C, Z, LM and RM have no Moonlight button (Space Station can map them to others)
            | bit(13, 0x04, MLButton.paddle1) | bit(13, 0x08, MLButton.paddle2)
            | bit(13, 0x10, MLButton.paddle3) | bit(13, 0x20, MLButton.paddle4)
            | bit(14, 0x01, MLButton.misc) | bit(14, 0x08, MLButton.special)
        // sticks are up-positive already, as XInput's
        s.lx = max(-32767, s16(3)); s.ly = max(-32767, s16(5)); s.rx = max(-32767, s16(7)); s.ry = max(-32767, s16(9))
        s.leftTrigger = d[15]; s.rightTrigger = d[16]
        let g: Float = 2000 / 32767, a: Float = 9.80665 / 4096
        let gyro = SIMD3(Float(s16(17)), Float(s16(21)), -Float(s16(19))) * g
        let accel = SIMD3(Float(s16(23)), Float(s16(27)), -Float(s16(25))) * a
        return (s, accel, gyro)
    }
}

/// Finds Flydigi controllers (their vendor HID interface), acquires them and passes their input to the hub. Everything
/// runs on a thread of its own, with its own run loop: the controller reports at ~480 Hz.
final class FlydigiControllers: @unchecked Sendable {
    private let hub: LocalControllerHub
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var manager: IOHIDManager?
    private var devices: [UInt64: FlydigiDevice] = [:]
    private var timer: Timer?

    init(hub: LocalControllerHub) {
        self.hub = hub
        let ready = DispatchSemaphore(value: 0)
        let t = Thread { [unowned self] in self.run(ready) }
        t.name = "Flydigi"
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
        ready.wait()
    }

    /// Lets go of the controllers (so their XInput side works again) and stops the thread.
    func stop() {
        guard let runLoop else { return }
        let done = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { [self] in
            timer?.invalidate()
            for d in devices.values { d.close(release: true) }
            for id in devices.keys { hub.disconnect(id) }
            devices.removeAll()
            if let manager {
                IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
                IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            }
            manager = nil
            CFRunLoopStop(CFRunLoopGetCurrent())
            done.signal()
        }
        CFRunLoopWakeUp(runLoop)
        _ = done.wait(timeout: .now() + 1)
        self.runLoop = nil
    }

    /// A game's rumble for controller `id`: its strong (left, low) and weak (right, high) motor, 0...1.
    func rumble(_ id: UInt64, strong: Float, weak: Float) {
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { [self] in devices[id]?.rumble(strong, weak) }
        CFRunLoopWakeUp(runLoop)
    }

    private func run(_ ready: DispatchSemaphore) {
        runLoop = CFRunLoopGetCurrent()
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, [kIOHIDVendorIDKey: Flydigi.vendorID, kIOHIDPrimaryUsagePageKey: Flydigi.usagePage] as CFDictionary)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(m, { ctx, _, _, device in
            Unmanaged<FlydigiControllers>.fromOpaque(ctx!).takeUnretainedValue().added(device)
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(m, { ctx, _, _, device in
            Unmanaged<FlydigiControllers>.fromOpaque(ctx!).takeUnretainedValue().removed(device)
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        // no seizing: Flydigi's own software may be talking to it too. The vendor page needs no Input Monitoring.
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        if r != kIOReturnSuccess { log.error("Flydigi: HID manager did not open (0x\(String(UInt32(bitPattern: r), radix: 16), privacy: .public))") }
        manager = m
        let t = Timer(timeInterval: 0.5, repeats: true) { [unowned self] _ in devices.values.forEach { $0.tick() } }
        RunLoop.current.add(t, forMode: .default)
        timer = t
        ready.signal()
        CFRunLoopRun()
    }

    private func added(_ device: IOHIDDevice) {
        let d = FlydigiDevice(device: device, hub: hub)
        guard devices[d.id] == nil else { return }
        devices[d.id] = d
        log.info("Flydigi: \(d.pad.name, privacy: .public) found")
        d.open()
    }

    private func removed(_ device: IOHIDDevice) {
        // the device itself, not its registry ID looked up again on a device that is going away
        guard let id = devices.first(where: { CFEqual($0.value.device, device) })?.key ?? devices.keys.first(where: { $0 == FlydigiDevice.registryID(device) }),
              let d = devices.removeValue(forKey: id) else {
            log.error("Flydigi: a controller went away that was not known (\(FlydigiDevice.registryID(device)))")
            return
        }
        d.close(release: false)
        hub.disconnect(id)
        log.info("Flydigi: \(d.pad.name, privacy: .public) gone")
    }
}

/// One Flydigi controller (or dongle). Lives on FlydigiControllers' thread.
private final class FlydigiDevice {
    let id: UInt64
    let device: IOHIDDevice
    private(set) var pad: LocalPad
    private let hub: LocalControllerHub
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private var newArchitecture = false
    private var allowed: Bool?
    private var model: Int?
    private var lastInput = Date.distantPast
    private var opened = Date()
    private var nextHeartbeat = Date.distantPast
    private var nextReacquire = Date.distantPast
    private var nextStatus = Date.distantPast
    private var motors: (strong: UInt8, weak: UInt8) = (0, 0)
    private var motorsAt = Date.distantPast

    static let lockedNote = "Locked: turn on “Allow third-party apps to take over mappings” in Flydigi Space Station."
    static let silentNote = "No input: is the controller on?"

    static func registryID(_ device: IOHIDDevice) -> UInt64 {
        var entry: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(device), &entry)
        return entry
    }

    init(device: IOHIDDevice, hub: LocalControllerHub) {
        self.device = device
        self.hub = hub
        id = Self.registryID(device)
        let product = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String ?? "Flydigi controller"
        pad = LocalPad(id: id, name: product, kind: .xbox, motion: true)
    }

    deinit { buffer.deallocate() }

    func open() {
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, { ctx, _, _, _, _, report, length in
            let me = Unmanaged<FlydigiDevice>.fromOpaque(ctx!).takeUnretainedValue()
            me.handle(Array(UnsafeBufferPointer(start: report, count: length)))
        }, Unmanaged.passUnretained(self).toOpaque())
        opened = Date()
        hub.connect(pad)
        send([Flydigi.cmdArch, 0, 0])
        send([Flydigi.cmdInfo, 2, 0])
        send([Flydigi.cmdStatus])
        tick()
    }

    func close(release: Bool) {
        if motors != (0, 0) { motors = (0, 0); sendMotors() }
        if release { acquire(false) }
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, nil, nil)
    }

    /// Every half second, as SDL does it: acquire again with a heartbeat every 30 s; when input stops although access is
    /// allowed, release and acquire again (at most every 2 s); while locked, keep asking for the status so turning access
    /// on in Space Station takes effect at once.
    func tick() {
        let now = Date()
        // a rumble said again while it lasts (the game's NXRemote repeats a held one); one not heard of for a second stops
        if motors != (0, 0) {
            if now.timeIntervalSince(motorsAt) > 1 { motors = (0, 0) }
            sendMotors()
        }
        if now >= nextHeartbeat {
            acquire(true)
            send([Flydigi.cmdInfo, 2, 0])
            send([Flydigi.cmdStatus])
            nextHeartbeat = now.addingTimeInterval(30)
        }
        if allowed == true {
            if now.timeIntervalSince(lastInput) > 1, now >= nextReacquire {
                acquire(false)
                acquire(true)
                nextReacquire = now.addingTimeInterval(2)
            }
        } else if now >= nextStatus {
            send([Flydigi.cmdStatus])
            nextStatus = now.addingTimeInterval(2)
        }
        let streaming = now.timeIntervalSince(lastInput) < 2
        let problem: String? = allowed == false ? Self.lockedNote
            : !streaming && now.timeIntervalSince(opened) > 3 ? Self.silentNote : nil
        if problem != pad.problem {
            pad.problem = problem
            hub.connect(pad)
            if !streaming { hub.state(id, LocalPadState()) }   // a controller switched off lets go of everything
        }
    }

    func rumble(_ strong: Float, _ weak: Float) {
        func level(_ x: Float) -> UInt8 { x.isFinite ? UInt8(clamping: Int((min(1, max(0, x)) * 255).rounded())) : 0 }
        let m = (strong: level(strong), weak: level(weak))
        motorsAt = Date()
        if m != motors { motors = m; sendMotors() }
    }

    private func sendMotors() { send([Flydigi.cmdHaptic, 6, motors.strong, motors.weak, 0, 0]) }

    private func acquire(_ on: Bool) {
        send([Flydigi.cmdAcquire, 23, on ? 1 : 0] + Array("NXLauncherPlus".utf8))
    }

    private func send(_ payload: [UInt8]) {
        var out = [0x5A, 0xA5] + payload
        out += [UInt8](repeating: 0, count: max(0, 32 - out.count))
        let r = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, out, out.count)
        if r != kIOReturnSuccess {
            log.debug("Flydigi: command 0x\(String(payload[0], radix: 16), privacy: .public) failed (0x\(String(UInt32(bitPattern: r), radix: 16), privacy: .public))")
        }
    }

    private func handle(_ raw: [UInt8]) {
        guard let d = Flydigi.packet(raw) else { return }
        switch d[2] {
        case Flydigi.cmdInput:
            guard let input = Flydigi.input(d) else { return }
            let wasSilent = pad.problem != nil
            lastInput = Date()
            if wasSilent { pad.problem = nil; hub.connect(pad) }
            hub.state(id, input.state)
            hub.motion(id, accel: input.accel, gyro: input.gyro)
        case Flydigi.cmdArch:
            newArchitecture = d[3] == 1 && d[4] == 0
        case Flydigi.cmdInfo:
            // asked for with every heartbeat (30 s): the model, and the battery
            model = Int(d[5])
            var p = pad
            if let name = Flydigi.modelName(Int(d[5])) { p.name = "Flydigi \(name)" }
            p.battery = ControllerBattery.flydigi(d[11], model: model)
            if p.battery != pad.battery {
                log.info("Flydigi: \(p.name, privacy: .public) battery \(p.battery?.text ?? "unknown", privacy: .public)")
            }
            if p != pad { pad = p; hub.connect(pad) }
        case Flydigi.cmdStatus:
            let now = d[9] == 1
            if now != allowed {
                log.info("Flydigi: third-party access \(now ? "allowed" : "off", privacy: .public)")
                allowed = now
                if now { acquire(true) }
                tick()
            }
        case Flydigi.cmdStatusChanged:
            send([Flydigi.cmdStatus])
        default:
            break
        }
    }
}
