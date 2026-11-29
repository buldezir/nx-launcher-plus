import CoreGraphics
import Foundation

/// Client input, decoded from the control stream.
enum RemoteInput: Sendable {
    case key(vk: UInt16, down: Bool, modifiers: UInt8)
    case text(String)
    case mouseMove(dx: Int, dy: Int)
    case mouseAbsolute(x: Int, y: Int, width: Int, height: Int)
    case mouseButton(button: Int, down: Bool)          // 1 left, 2 middle, 3 right, 4 x1, 5 x2
    case scroll(vertical: Int, horizontal: Int)         // in WHEEL_DELTA (120) units
    case gamepad(GamepadState)
    case gamepadArrival(ControllerInfo)
    /// A controller's motion sensor, as Moonlight sends it (SDL's frame: x right, y up out of the face, z toward the
    /// player): accelerometer in m/s² with gravity included, gyro in degrees per second.
    case motion(index: Int, sensor: MotionSensor, x: Float, y: Float, z: Float)
    case touch(id: UInt32, phase: TouchPhase, x: Float, y: Float)   // x, y normalized 0…1, origin top left
    /// A controller's battery (nil: it has none, or tells nothing).
    case battery(index: Int, ControllerBattery?)
}

enum MotionSensor: UInt8, Sendable { case accelerometer = 1, gyro = 2 }

enum TouchPhase: Sendable { case down, move, up, cancel, cancelAll, hover }

/// What the client says about one of its controllers (Sunshine "controller arrival", 0x55000004).
struct ControllerInfo: Sendable, Equatable, Identifiable {
    enum Kind: UInt8, Sendable { case unknown = 0, xbox = 1, playStation = 2, nintendo = 3, steam = 4 }
    struct Capabilities: OptionSet, Sendable, Equatable {
        let rawValue: UInt16
        static let analogTriggers = Capabilities(rawValue: 0x01), rumble = Capabilities(rawValue: 0x02)
        static let triggerRumble = Capabilities(rawValue: 0x04), touchpad = Capabilities(rawValue: 0x08)
        static let accelerometer = Capabilities(rawValue: 0x10), gyro = Capabilities(rawValue: 0x20)
        static let battery = Capabilities(rawValue: 0x40), rgbLED = Capabilities(rawValue: 0x80)
        static let dualTouchpad = Capabilities(rawValue: 0x100)
    }

    let index: Int
    var kind: Kind
    var capabilities: Capabilities
    var supportedButtons: UInt32
    var battery: ControllerBattery? = nil
    var id: Int { index }

    /// A pad the client never announced (older clients send only its state).
    static func unannounced(_ index: Int) -> ControllerInfo { ControllerInfo(index: index, kind: .unknown, capabilities: [], supportedButtons: 0) }

    var kindName: String {
        switch kind {
        case .unknown: return "Controller"
        case .xbox: return "Xbox controller"
        case .playStation: return "PlayStation controller"
        case .nintendo: return "Nintendo controller"
        case .steam: return "Steam Controller"
        }
    }

    var featureSummary: String {
        var f: [String] = []
        if capabilities.contains(.gyro) { f.append("gyro") }
        if capabilities.contains(.touchpad) { f.append(capabilities.contains(.dualTouchpad) ? "2 touchpads" : "touchpad") }
        if capabilities.contains(.rumble) { f.append("rumble") }
        if supportedButtons & (MLButton.paddle1 | MLButton.paddle2 | MLButton.paddle3 | MLButton.paddle4) != 0 { f.append("paddles") }
        return f.joined(separator: ", ")
    }
}

/// How the face buttons of Xbox / PlayStation pads reach the Switch game. Clients always report face buttons by
/// position (south = A_FLAG), so a Nintendo pad is mapped by position either way, which matches its labels.
enum FaceButtonLayout: String, CaseIterable, Sendable {
    case position   // south → Switch B, east → A (what the Switch's own layout feels like; nxnative's default for Mac pads)
    case label      // Xbox A → Switch A, B → B, X → X, Y → Y
}

struct GamepadState: Sendable, Equatable {
    var index: Int
    var activeMask: Int
    var buttons: UInt32
    var leftTrigger: UInt8, rightTrigger: UInt8
    var lx: Int16, ly: Int16, rx: Int16, ry: Int16
}

/// Moonlight / XInput controller button flags (Limelight.h)
enum MLButton {
    static let up: UInt32 = 0x0001, down: UInt32 = 0x0002, left: UInt32 = 0x0004, right: UInt32 = 0x0008
    static let play: UInt32 = 0x0010, back: UInt32 = 0x0020, lsClick: UInt32 = 0x0040, rsClick: UInt32 = 0x0080
    static let lb: UInt32 = 0x0100, rb: UInt32 = 0x0200, special: UInt32 = 0x0400
    static let a: UInt32 = 0x1000, b: UInt32 = 0x2000, x: UInt32 = 0x4000, y: UInt32 = 0x8000
    static let paddle1: UInt32 = 0x010000, paddle2: UInt32 = 0x020000, paddle3: UInt32 = 0x040000, paddle4: UInt32 = 0x080000
    static let touchpad: UInt32 = 0x100000, misc: UInt32 = 0x200000
}

/// nn::hid::NpadButton bits, as nxnative's dm_input.h
enum NpadButton {
    static let a: UInt64 = 1 << 0, b: UInt64 = 1 << 1, x: UInt64 = 1 << 2, y: UInt64 = 1 << 3
    static let ls: UInt64 = 1 << 4, rs: UInt64 = 1 << 5, l: UInt64 = 1 << 6, r: UInt64 = 1 << 7
    static let zl: UInt64 = 1 << 8, zr: UInt64 = 1 << 9, plus: UInt64 = 1 << 10, minus: UInt64 = 1 << 11
    static let left: UInt64 = 1 << 12, up: UInt64 = 1 << 13, right: UInt64 = 1 << 14, down: UInt64 = 1 << 15
}

/// Where client input goes for the current session.
protocol InputSink: AnyObject, Sendable {
    func handle(_ input: RemoteInput)
    func reset()
}

// MARK: - Game (nxnative dmhost through NXRemote)

/// Feeds a streamed game: controllers go to the Switch players (positional face buttons, as nxnative maps
/// physical pads), the keyboard is player 1 with nxnative's default key map, mouse and touches are the touchscreen.
final class GameInputSink: InputSink, @unchecked Sendable {
    private let fd: Int32
    private var addr = sockaddr_un()
    private let lock = NSLock()
    private var pads: [Int: GamepadState] = [:]
    private var keyButtons: UInt64 = 0
    private var keyAxes = (lx: Int32(0), ly: Int32(0), rx: Int32(0), ry: Int32(0))
    private var keysDown = Set<UInt16>()
    private var cursor = (x: Float(0.5), y: Float(0.5))
    private var mouseDown = false
    private var touches: [UInt32: (Float, Float)] = [:]
    private var kinds: [Int: ControllerInfo.Kind] = [:]
    private var motion: [Int: (acc: SIMD3<Float>, rot: SIMD3<Float>)] = [:]
    private let layout: FaceButtonLayout

    init(socketPath: String, faceButtons: FaceButtonLayout = .position) {
        layout = faceButtons
        fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            let bytes = Array(socketPath.utf8.prefix(raw.count - 1))
            raw.copyBytes(from: bytes + [0])
        }
        var buf: Int32 = 256 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { close(fd) }

    /// Whether a game's NXRemote is listening on `path` (a socket file can outlive its game).
    static func isAlive(_ path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &a.sun_path) { raw in raw.copyBytes(from: Array(path.utf8.prefix(raw.count - 1)) + [0]) }
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0
    }

    func handle(_ input: RemoteInput) {
        lock.lock(); defer { lock.unlock() }
        switch input {
        case .gamepad(let s):
            pads[s.index] = s
            sendPad(player: s.index)
            // controllers the client no longer reports as active: let go of everything they held
            for (i, _) in pads where i != s.index && s.activeMask & (1 << i) == 0 {
                pads[i] = nil; sendPad(player: i)
            }
        case .gamepadArrival(let info):
            kinds[info.index] = info.kind
        case .motion(let index, let sensor, let x, let y, let z):
            guard index >= 0, index < 8 else { break }
            var m = motion[index] ?? (acc: SIMD3(0, 0, -1), rot: .zero)
            switch sensor {
            case .accelerometer: m.acc = Self.appleAcceleration(x, y, z)
            case .gyro: m.rot = Self.appleRotation(x, y, z)
            }
            motion[index] = m
            sendMotion(player: index, m.acc, m.rot)
        case .key(let vk, let down, _):
            if down { keysDown.insert(vk) } else { keysDown.remove(vk) }
            recomputeKeys()
            sendPad(player: 0)
        case .mouseMove(let dx, let dy):
            cursor.x = min(1, max(0, cursor.x + Float(dx) / 1280))
            cursor.y = min(1, max(0, cursor.y + Float(dy) / 720))
            if mouseDown { touches[0] = (cursor.x, cursor.y); sendTouches() }
        case .mouseAbsolute(let x, let y, let w, let h):
            guard w > 0, h > 0 else { break }
            cursor = (min(1, max(0, Float(x) / Float(w))), min(1, max(0, Float(y) / Float(h))))
            if mouseDown { touches[0] = (cursor.x, cursor.y); sendTouches() }
        case .mouseButton(let button, let down):
            guard button == 1 else { break }
            mouseDown = down
            if down { touches[0] = (cursor.x, cursor.y) } else { touches[0] = nil }
            sendTouches()
        case .touch(let id, let phase, let x, let y):
            let key = id &+ 1   // keep 0 for the mouse
            switch phase {
            case .down, .move: touches[key] = (x, y)
            case .up, .cancel: touches[key] = nil
            case .cancelAll: touches.removeAll()
            case .hover: break
            }
            sendTouches()
        case .scroll, .text, .battery:
            break
        }
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        pads.removeAll(); keysDown.removeAll(); touches.removeAll(); mouseDown = false; motion.removeAll()
        keyButtons = 0; keyAxes = (0, 0, 0, 0)
        var h = header(type: 4, player: 0, count: 0)
        _ = withUnsafeBytes(of: &h) { send(Data($0)) }
    }

    // nxnative's default Mac key map: WASD left stick, arrows D-pad (Shift+arrows right stick), J=A K=B U=X I=Y,
    // Q=L E=R, Z=ZL C=ZR, F=LS G=RS, Return=+ Tab=−   (Windows virtual-key codes from the client)
    private func recomputeKeys() {
        var b: UInt64 = 0
        let shift = keysDown.contains(0x10) || keysDown.contains(0xA0) || keysDown.contains(0xA1)
        let map: [UInt16: UInt64] = [0x4A: NpadButton.a, 0x4B: NpadButton.b, 0x55: NpadButton.x, 0x49: NpadButton.y,
                                     0x51: NpadButton.l, 0x45: NpadButton.r, 0x5A: NpadButton.zl, 0x43: NpadButton.zr,
                                     0x46: NpadButton.ls, 0x47: NpadButton.rs, 0x0D: NpadButton.plus, 0x09: NpadButton.minus]
        for k in keysDown { if let m = map[k] { b |= m } }
        let m = Int32(32767)
        var lx: Int32 = 0, ly: Int32 = 0, rx: Int32 = 0, ry: Int32 = 0
        if keysDown.contains(0x41) { lx -= m }; if keysDown.contains(0x44) { lx += m }
        if keysDown.contains(0x57) { ly += m }; if keysDown.contains(0x53) { ly -= m }
        if shift {
            if keysDown.contains(0x25) { rx -= m }; if keysDown.contains(0x27) { rx += m }
            if keysDown.contains(0x26) { ry += m }; if keysDown.contains(0x28) { ry -= m }
        } else {
            if keysDown.contains(0x25) { b |= NpadButton.left }; if keysDown.contains(0x27) { b |= NpadButton.right }
            if keysDown.contains(0x26) { b |= NpadButton.up }; if keysDown.contains(0x28) { b |= NpadButton.down }
        }
        keyButtons = b
        keyAxes = (lx, ly, rx, ry)
    }

    private func npad(_ s: GamepadState) -> UInt64 {
        var b: UInt64 = 0
        let f = s.buttons
        let byPosition = layout == .position || kinds[s.index] == .nintendo
        if byPosition {
            if f & MLButton.a != 0 { b |= NpadButton.b }   // bottom
            if f & MLButton.b != 0 { b |= NpadButton.a }   // right
            if f & MLButton.x != 0 { b |= NpadButton.y }   // left
            if f & MLButton.y != 0 { b |= NpadButton.x }   // top
        } else {
            if f & MLButton.a != 0 { b |= NpadButton.a }
            if f & MLButton.b != 0 { b |= NpadButton.b }
            if f & MLButton.x != 0 { b |= NpadButton.x }
            if f & MLButton.y != 0 { b |= NpadButton.y }
        }
        if f & MLButton.up != 0 { b |= NpadButton.up }
        if f & MLButton.down != 0 { b |= NpadButton.down }
        if f & MLButton.left != 0 { b |= NpadButton.left }
        if f & MLButton.right != 0 { b |= NpadButton.right }
        if f & MLButton.play != 0 { b |= NpadButton.plus }
        if f & MLButton.back != 0 { b |= NpadButton.minus }
        if f & MLButton.lsClick != 0 { b |= NpadButton.ls }
        if f & MLButton.rsClick != 0 { b |= NpadButton.rs }
        if f & MLButton.lb != 0 { b |= NpadButton.l }
        if f & MLButton.rb != 0 { b |= NpadButton.r }
        if s.leftTrigger > 40 { b |= NpadButton.zl }
        if s.rightTrigger > 40 { b |= NpadButton.zr }
        return b
    }

    private func sendPad(player: Int) {
        guard player >= 0, player < 8 else { return }
        var buttons: UInt64 = 0
        var lx: Int32 = 0, ly: Int32 = 0, rx: Int32 = 0, ry: Int32 = 0
        if let s = pads[player] {
            buttons = npad(s)
            lx = clampStick(s.lx); ly = clampStick(s.ly); rx = clampStick(s.rx); ry = clampStick(s.ry)
        }
        if player == 0 {
            buttons |= keyButtons
            if keyAxes.lx != 0 || keyAxes.ly != 0 { lx = keyAxes.lx; ly = keyAxes.ly }
            if keyAxes.rx != 0 || keyAxes.ry != 0 { rx = keyAxes.rx; ry = keyAxes.ry }
        }
        // nxr_pad: header(8) pad(4) buttons(8) lx ly rx ry (4 each) = 40 bytes
        var d = Data(count: 40)
        d.withUnsafeMutableBytes { p in
            var h = header(type: 1, player: UInt8(player), count: 0)
            withUnsafeBytes(of: &h) { p.copyMemory(from: $0) }
            p.storeBytes(of: buttons, toByteOffset: 16, as: UInt64.self)
            p.storeBytes(of: lx, toByteOffset: 24, as: Int32.self)
            p.storeBytes(of: ly, toByteOffset: 28, as: Int32.self)
            p.storeBytes(of: rx, toByteOffset: 32, as: Int32.self)
            p.storeBytes(of: ry, toByteOffset: 36, as: Int32.self)
        }
        send(d)
    }

    private func clampStick(_ v: Int16) -> Int32 { max(-32767, Int32(v)) }

    // nxnative's dm_motion_set takes what GameController reports: Apple's controller frame (x right, y away from the
    // player, z out of the face), acceleration in G pointing the way gravity pulls ((0, 0, -1) lying face up), rotation
    // in rad/s. Moonlight sends SDL's frame (x right, y out of the face, z toward the player), acceleration as the
    // sensor's reaction in m/s² ((0, 9.8, 0) lying face up) and rotation in degrees per second.
    static func appleAcceleration(_ x: Float, _ y: Float, _ z: Float) -> SIMD3<Float> {
        SIMD3(-x, z, -y) / 9.80665
    }

    static func appleRotation(_ x: Float, _ y: Float, _ z: Float) -> SIMD3<Float> {
        SIMD3(x, -z, y) * (.pi / 180)
    }

    private func sendMotion(player: Int, _ acc: SIMD3<Float>, _ rot: SIMD3<Float>) {
        // nxr_motion: header(8) acc[3] rot[3] (f32 each) = 32 bytes
        var d = Data(count: 32)
        d.withUnsafeMutableBytes { p in
            var h = header(type: 5, player: UInt8(player), count: 0)
            withUnsafeBytes(of: &h) { p.copyMemory(from: $0) }
            for i in 0..<3 {
                p.storeBytes(of: acc[i], toByteOffset: 8 + i * 4, as: Float.self)
                p.storeBytes(of: rot[i], toByteOffset: 20 + i * 4, as: Float.self)
            }
        }
        send(d)
    }

    private func sendTouches() {
        // nxr_touch: header(8) + 10 × {u32 id, f32 x, f32 y}
        let pts = touches.sorted { $0.key < $1.key }.prefix(10)
        var d = Data(count: 8 + 10 * 12)
        d.withUnsafeMutableBytes { p in
            var h = header(type: 2, player: 0, count: UInt16(pts.count))
            withUnsafeBytes(of: &h) { p.copyMemory(from: $0) }
            for (i, t) in pts.enumerated() {
                p.storeBytes(of: t.key, toByteOffset: 8 + i * 12, as: UInt32.self)
                p.storeBytes(of: t.value.0, toByteOffset: 12 + i * 12, as: Float.self)
                p.storeBytes(of: t.value.1, toByteOffset: 16 + i * 12, as: Float.self)
            }
        }
        send(d)
    }

    private struct Header { var magic: UInt32; var type: UInt8; var player: UInt8; var count: UInt16 }
    private func header(type: UInt8, player: UInt8, count: UInt16) -> Header {
        Header(magic: 0x3152_584E, type: type, player: player, count: count)
    }

    private func send(_ d: Data) {
        _ = d.withUnsafeBytes { p in
            withUnsafePointer(to: &addr) { a in
                a.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, p.baseAddress, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
        }
    }
}
