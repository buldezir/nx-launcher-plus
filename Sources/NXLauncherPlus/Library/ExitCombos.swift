import AppKit
import Carbon.HIToolbox
import Foundation
import Observation

/// What on a controller opens the in-game menu (GameOverlay) over the game in front. In a stream, whose client cannot
/// see that menu, it brings the launcher back (a launcher stream) or quits the game (a game streamed by itself).
enum OverlayTrigger: String, CaseIterable, Sendable {
    case off, tapGuide, holdGuide, backStart, shouldersBackStart

    var title: String {
        switch self {
        case .off: "Off"
        case .tapGuide: "Guide / Home"
        case .holdGuide: "Hold Guide / Home"
        case .backStart: "Back + Start"
        case .shouldersBackStart: "L + R + Back + Start"
        }
    }

    /// Moonlight button flags that must all be down.
    var moonlightMask: UInt32 {
        switch self {
        case .off: 0
        case .tapGuide, .holdGuide: MLButton.special
        case .backStart: MLButton.back | MLButton.play
        case .shouldersBackStart: MLButton.lb | MLButton.rb | MLButton.back | MLButton.play
        }
    }

    /// How long it is held before it counts (0: as it goes down). A held combo does not fire by accident.
    var holdSeconds: Double { self == .tapGuide ? 0 : 0.5 }

    var usesGuide: Bool { self == .tapGuide || self == .holdGuide }

    /// The exit combo it replaces ("exit.controller"), for a player who had chosen one.
    static func migrating(exitCombo: String?) -> OverlayTrigger? {
        switch exitCombo {
        case "off": .off
        case "backStart": .backStart
        case "shouldersBackStart": .shouldersBackStart
        case "home": .tapGuide
        default: nil
        }
    }
}

/// The keyboard shortcut that quits the game being played.
enum KeyboardExitCombo: String, CaseIterable, Sendable {
    case off, optionEscape, shiftCommandEscape, controlOptionQ

    var title: String {
        switch self {
        case .off: "Off"
        case .optionEscape: "⌥⎋ Option-Escape"
        case .shiftCommandEscape: "⇧⌘⎋ Shift-Command-Escape"
        case .controlOptionQ: "⌃⌥Q Control-Option-Q"
        }
    }

    /// Carbon hot key (local play): virtual key code and modifier flags.
    var carbon: (key: UInt32, modifiers: UInt32)? {
        switch self {
        case .off: nil
        case .optionEscape: (UInt32(kVK_Escape), UInt32(optionKey))
        case .shiftCommandEscape: (UInt32(kVK_Escape), UInt32(shiftKey | cmdKey))
        case .controlOptionQ: (UInt32(kVK_ANSI_Q), UInt32(controlKey | optionKey))
        }
    }

    /// Moonlight key event (stream input): Windows virtual key and modifier flags (shift 1, ctrl 2, alt 4, meta 8).
    var moonlight: (vk: UInt16, modifiers: UInt8)? {
        switch self {
        case .off: nil
        case .optionEscape: (0x1B, 0x04)
        case .shiftCommandEscape: (0x1B, 0x01 | 0x08)
        case .controlOptionQ: (0x51, 0x02 | 0x04)
        }
    }
}

/// What a stream's input sink needs to know, copied when the game's stream starts.
struct ExitComboSnapshot: Sendable {
    var trigger: OverlayTrigger
    var keyboard: KeyboardExitCombo
}

/// The in-game menu's controller trigger and the keyboard shortcut that quits a game (Settings), persisted.
@Observable
@MainActor
final class ExitCombos {
    var trigger: OverlayTrigger {
        didSet { UserDefaults.standard.set(trigger.rawValue, forKey: "overlay.trigger") }
    }
    var keyboard: KeyboardExitCombo {
        didSet { UserDefaults.standard.set(keyboard.rawValue, forKey: "exit.keyboard") }
    }

    init() {
        let d = UserDefaults.standard
        trigger = d.string(forKey: "overlay.trigger").flatMap(OverlayTrigger.init(rawValue:))
            ?? OverlayTrigger.migrating(exitCombo: d.string(forKey: "exit.controller")) ?? .holdGuide
        keyboard = d.string(forKey: "exit.keyboard").flatMap(KeyboardExitCombo.init(rawValue:)) ?? .optionEscape
    }

    var snapshot: ExitComboSnapshot { ExitComboSnapshot(trigger: trigger, keyboard: keyboard) }

    static let triggerNote = "Opens a menu over the game: resume, screenshot, controllers and their batteries, the A/B X/Y swap, the library, quit. Held ones take half a second. Back is −, View or Share; Start is +, Menu or Options. On a stream it brings the launcher back (or quits a game streamed by itself). A tap of Guide may also reach the game or macOS (System Settings › Game Controllers)."
}

/// A system-wide shortcut through Carbon's hot keys: works while a game is in front, with no Accessibility or Input
/// Monitoring permission. Registered only while a game runs, so the combo is free for other apps otherwise.
@MainActor
final class GlobalHotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var registered: (UInt32, UInt32)?
    var onPress: (() -> Void)?

    private static weak var current: GlobalHotKey?

    func set(_ combo: (key: UInt32, modifiers: UInt32)?) {
        if let combo, let r = registered, r == (combo.key, combo.modifiers) { return }
        unregister()
        guard let combo else { return }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { GlobalHotKey.current?.onPress?() } }
                return noErr
            }, 1, &spec, nil, &handler)
        }
        let id = EventHotKeyID(signature: OSType(0x4E58_4C50), id: 1)   // "NXLP"
        if RegisterEventHotKey(combo.key, combo.modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr {
            registered = (combo.key, combo.modifiers)
            GlobalHotKey.current = self
        }
    }

    private func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        registered = nil
    }
}
