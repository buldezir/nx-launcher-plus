import Foundation

/// Decodes one input packet (payload of control message 0x0206): BE32 size, LE32 magic, then a body whose
/// fields are big- or little-endian depending on the packet (moonlight-common-c Input.h).
enum InputParser {
    static func parse(_ d: Data) -> RemoteInput? {
        guard d.count >= 8 else { return nil }
        let size = Int(d.be(0, UInt32.self))
        guard size >= 4, size + 4 <= d.count else { return nil }
        let magic: UInt32 = d.le(4)
        func byte(_ o: Int) -> UInt8 { d[d.startIndex + o] }
        func need(_ n: Int) -> Bool { d.count >= n }

        switch magic {
        case 0x03, 0x04:
            guard need(12) else { return nil }
            let vk = d.le(9, UInt16.self) & 0xFF
            return .key(vk: vk, down: magic == 0x03, modifiers: byte(11))
        case 0x17:
            let n = min(size - 4, d.count - 8)
            guard n > 0, let s = String(data: d.subdata(in: (d.startIndex + 8)..<(d.startIndex + 8 + n)), encoding: .utf8) else { return nil }
            return .text(s)
        case 0x05:
            guard need(18) else { return nil }
            let x = Int(Int16(bitPattern: d.be(8))), y = Int(Int16(bitPattern: d.be(10)))
            let w = Int(Int16(bitPattern: d.be(14))) + 1, h = Int(Int16(bitPattern: d.be(16))) + 1
            return .mouseAbsolute(x: x, y: y, width: w, height: h)
        case 0x07:
            guard need(12) else { return nil }
            return .mouseMove(dx: Int(Int16(bitPattern: d.be(8))), dy: Int(Int16(bitPattern: d.be(10))))
        case 0x08, 0x09:
            guard need(9) else { return nil }
            return .mouseButton(button: Int(byte(8)), down: magic == 0x08)
        case 0x0A:
            guard need(10) else { return nil }
            return .scroll(vertical: Int(Int16(bitPattern: d.be(8))), horizontal: 0)
        case 0x5500_0001:
            guard need(10) else { return nil }
            return .scroll(vertical: 0, horizontal: Int(Int16(bitPattern: d.be(8))))
        case 0x0C:
            guard need(34) else { return nil }
            let buttons = UInt32(d.le(16, UInt16.self)) | UInt32(d.le(30, UInt16.self)) << 16
            return .gamepad(GamepadState(index: Int(Int16(bitPattern: d.le(10))), activeMask: Int(d.le(12, UInt16.self)),
                                         buttons: buttons, leftTrigger: byte(18), rightTrigger: byte(19),
                                         lx: Int16(bitPattern: d.le(20)), ly: Int16(bitPattern: d.le(22)),
                                         rx: Int16(bitPattern: d.le(24)), ry: Int16(bitPattern: d.le(26))))
        case 0x5500_0004:
            guard need(16) else { return nil }
            return .gamepadArrival(ControllerInfo(index: Int(byte(8)), kind: ControllerInfo.Kind(rawValue: byte(9)) ?? .unknown,
                                                  capabilities: .init(rawValue: d.le(10)), supportedButtons: d.le(12)))
        case 0x5500_0006:   // controller motion: u8 controller, u8 sensor, 2 zero bytes, x y z little-endian floats
            guard need(24), let sensor = MotionSensor(rawValue: byte(9)) else { return nil }
            return .motion(index: Int(byte(8)), sensor: sensor, x: d.leFloat(12), y: d.leFloat(16), z: d.leFloat(20))
        case 0x5500_0007:   // controller battery: u8 controller, u8 state (LI_BATTERY_STATE_*), u8 percent (0xFF unknown)
            guard need(11) else { return nil }
            return .battery(index: Int(byte(8)), ControllerBattery.moonlight(state: byte(9), percent: byte(10)))
        case 0x5500_0002, 0x5500_0003:   // touch, pen (treated as a finger)
            guard need(24) else { return nil }
            let phase: TouchPhase
            switch byte(8) {
            case 1: phase = .down
            case 2: phase = .up
            case 3: phase = .move
            case 4: phase = .cancel
            case 7: phase = .cancelAll
            default: phase = .hover
            }
            if magic == 0x5500_0003 {
                return .touch(id: 0xFFFF, phase: phase, x: d.leFloat(12), y: d.leFloat(16))
            }
            return .touch(id: d.le(12), phase: phase, x: d.leFloat(16), y: d.leFloat(20))
        default:
            return nil
        }
    }
}
