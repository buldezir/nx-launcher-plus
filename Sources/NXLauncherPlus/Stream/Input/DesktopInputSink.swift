import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Desktop streaming: keyboard and mouse become system events (needs Accessibility). Controllers have no
/// system-wide path on macOS without a virtual HID driver, so they are ignored here; games get them directly.
final class DesktopInputSink: InputSink, @unchecked Sendable {
    private let display: CGDirectDisplayID
    private let source = CGEventSource(stateID: .hidSystemState)
    private var buttonsDown = Set<Int>()
    private var flags: CGEventFlags = []
    private let lock = NSRecursiveLock()

    init(display: CGDirectDisplayID) { self.display = display }

    func handle(_ input: RemoteInput) {
        lock.lock(); defer { lock.unlock() }
        switch input {
        case .key(let vk, let down, _):
            guard let code = Self.keyMap[vk] else { return }
            updateFlags(vk: vk, down: down)
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        case .text(let s):
            for ch in s.utf16 {
                var c = ch
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                    e?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &c)
                    e?.post(tap: .cghidEventTap)
                }
            }
        case .mouseMove(let dx, let dy):
            let p = clamp(current().applying(.init(translationX: CGFloat(dx), y: CGFloat(dy))))
            postMove(to: p, dx: dx, dy: dy)
        case .mouseAbsolute(let x, let y, let w, let h):
            guard w > 0, h > 0 else { return }
            let b = CGDisplayBounds(display)
            let p = CGPoint(x: b.minX + CGFloat(x) / CGFloat(w) * b.width, y: b.minY + CGFloat(y) / CGFloat(h) * b.height)
            postMove(to: clamp(p), dx: 0, dy: 0)
        case .mouseButton(let button, let down):
            if down { buttonsDown.insert(button) } else { buttonsDown.remove(button) }
            let p = current()
            let (type, btn): (CGEventType, CGMouseButton) = switch button {
            case 1: (down ? .leftMouseDown : .leftMouseUp, .left)
            case 3: (down ? .rightMouseDown : .rightMouseUp, .right)
            default: (down ? .otherMouseDown : .otherMouseUp, CGMouseButton(rawValue: UInt32(max(button - 1, 2)))!)
            }
            let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: btn)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        case .scroll(let v, let h):
            let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                            wheel1: Int32(v / 4), wheel2: Int32(h / 4), wheel3: 0)
            e?.post(tap: .cghidEventTap)
        case .touch(_, let phase, let x, let y):
            let b = CGDisplayBounds(display)
            let p = CGPoint(x: b.minX + CGFloat(x) * b.width, y: b.minY + CGFloat(y) * b.height)
            switch phase {
            case .down: handle(.mouseAbsolute(x: Int(p.x - b.minX), y: Int(p.y - b.minY), width: Int(b.width), height: Int(b.height)))
                        handle(.mouseButton(button: 1, down: true))
            case .move, .hover: postMove(to: p, dx: 0, dy: 0)
            case .up, .cancel, .cancelAll: if buttonsDown.contains(1) { handle(.mouseButton(button: 1, down: false)) }
            }
        case .gamepad, .gamepadArrival, .motion, .battery:
            break
        }
    }

    func reset() {
        lock.lock(); let held = buttonsDown; lock.unlock()
        for b in held { handle(.mouseButton(button: b, down: false)) }
        lock.lock(); flags = []; lock.unlock()
    }

    private func current() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private func clamp(_ p: CGPoint) -> CGPoint {
        let b = CGDisplayBounds(display)
        return CGPoint(x: min(max(p.x, b.minX), b.maxX - 1), y: min(max(p.y, b.minY), b.maxY - 1))
    }

    private func postMove(to p: CGPoint, dx: Int, dy: Int) {
        let type: CGEventType = buttonsDown.contains(1) ? .leftMouseDragged : buttonsDown.contains(3) ? .rightMouseDragged : .mouseMoved
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
        e?.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
        e?.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
        e?.flags = flags
        e?.post(tap: .cghidEventTap)
    }

    private func updateFlags(vk: UInt16, down: Bool) {
        let f: CGEventFlags? = switch vk {
        case 0x10, 0xA0, 0xA1: .maskShift
        case 0x11, 0xA2, 0xA3: .maskControl
        case 0x12, 0xA4, 0xA5: .maskAlternate
        case 0x5B, 0x5C: .maskCommand
        default: nil
        }
        if let f { if down { flags.insert(f) } else { flags.remove(f) } }
    }

    /// Windows virtual-key code → macOS virtual key code
    static let keyMap: [UInt16: CGKeyCode] = {
        var m: [UInt16: CGKeyCode] = [:]
        let letters: [(Character, Int)] = [("A", kVK_ANSI_A), ("B", kVK_ANSI_B), ("C", kVK_ANSI_C), ("D", kVK_ANSI_D), ("E", kVK_ANSI_E),
            ("F", kVK_ANSI_F), ("G", kVK_ANSI_G), ("H", kVK_ANSI_H), ("I", kVK_ANSI_I), ("J", kVK_ANSI_J), ("K", kVK_ANSI_K),
            ("L", kVK_ANSI_L), ("M", kVK_ANSI_M), ("N", kVK_ANSI_N), ("O", kVK_ANSI_O), ("P", kVK_ANSI_P), ("Q", kVK_ANSI_Q),
            ("R", kVK_ANSI_R), ("S", kVK_ANSI_S), ("T", kVK_ANSI_T), ("U", kVK_ANSI_U), ("V", kVK_ANSI_V), ("W", kVK_ANSI_W),
            ("X", kVK_ANSI_X), ("Y", kVK_ANSI_Y), ("Z", kVK_ANSI_Z)]
        for (c, k) in letters { m[UInt16(c.asciiValue!)] = CGKeyCode(k) }
        let digits = [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        for (i, k) in digits.enumerated() { m[UInt16(0x30 + i)] = CGKeyCode(k) }
        let pad = [kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4, kVK_ANSI_Keypad5,
                   kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9]
        for (i, k) in pad.enumerated() { m[UInt16(0x60 + i)] = CGKeyCode(k) }
        let fkeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
                     kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
        for (i, k) in fkeys.enumerated() { m[UInt16(0x70 + i)] = CGKeyCode(k) }
        let other: [UInt16: Int] = [
            0x08: kVK_Delete, 0x09: kVK_Tab, 0x0D: kVK_Return, 0x10: kVK_Shift, 0x11: kVK_Control, 0x12: kVK_Option,
            0x14: kVK_CapsLock, 0x1B: kVK_Escape, 0x20: kVK_Space, 0x21: kVK_PageUp, 0x22: kVK_PageDown, 0x23: kVK_End,
            0x24: kVK_Home, 0x25: kVK_LeftArrow, 0x26: kVK_UpArrow, 0x27: kVK_RightArrow, 0x28: kVK_DownArrow,
            0x2D: kVK_Help, 0x2E: kVK_ForwardDelete, 0x5B: kVK_Command, 0x5C: kVK_RightCommand,
            0x6A: kVK_ANSI_KeypadMultiply, 0x6B: kVK_ANSI_KeypadPlus, 0x6D: kVK_ANSI_KeypadMinus, 0x6E: kVK_ANSI_KeypadDecimal,
            0x6F: kVK_ANSI_KeypadDivide, 0xA0: kVK_Shift, 0xA1: kVK_RightShift, 0xA2: kVK_Control, 0xA3: kVK_RightControl,
            0xA4: kVK_Option, 0xA5: kVK_RightOption, 0xBA: kVK_ANSI_Semicolon, 0xBB: kVK_ANSI_Equal, 0xBC: kVK_ANSI_Comma,
            0xBD: kVK_ANSI_Minus, 0xBE: kVK_ANSI_Period, 0xBF: kVK_ANSI_Slash, 0xC0: kVK_ANSI_Grave, 0xDB: kVK_ANSI_LeftBracket,
            0xDC: kVK_ANSI_Backslash, 0xDD: kVK_ANSI_RightBracket, 0xDE: kVK_ANSI_Quote, 0xE2: kVK_ISO_Section,
            0xAD: kVK_Mute, 0xAE: kVK_VolumeDown, 0xAF: kVK_VolumeUp,
        ]
        for (vk, k) in other { m[vk] = CGKeyCode(k) }
        return m
    }()
}
