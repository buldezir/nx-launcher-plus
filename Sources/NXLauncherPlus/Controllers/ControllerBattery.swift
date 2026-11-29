import Foundation
import GameController

/// A controller's battery, as far as it says: GameController's battery, Flydigi's info reply, SDL's power info, or a
/// streaming client's battery event.
struct ControllerBattery: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case discharging
        case charging
        case full
        /// On power, not charging.
        case pluggedIn
    }

    /// 0-100, when the controller tells.
    var percent: Int?
    var state: State

    init(percent: Int?, state: State) {
        self.percent = percent.map { min(100, max(0, $0)) }
        self.state = state
    }

    /// "80%", "60% · charging", "Full".
    var text: String {
        switch state {
        case .full: "Full"
        case .charging: percent.map { "\($0)% · charging" } ?? "Charging"
        case .pluggedIn: percent.map { "\($0)% · plugged in" } ?? "Plugged in"
        case .discharging: percent.map { "\($0)%" } ?? "On battery"
        }
    }

    /// What fits next to the icon in the launcher: the percentage, if any.
    var shortText: String { state == .full ? "100%" : percent.map { "\($0)%" } ?? "" }

    var symbol: String {
        switch state {
        case .charging, .pluggedIn: return "battery.100percent.bolt"
        case .full: return "battery.100percent"
        case .discharging:
            guard let p = percent else { return "battery.50percent" }
            return p >= 88 ? "battery.100percent" : p >= 63 ? "battery.75percent" : p >= 38 ? "battery.50percent"
                : p >= 13 ? "battery.25percent" : "battery.0percent"
        }
    }

    /// On battery with a fifth or less left.
    var isLow: Bool { state == .discharging && (percent ?? 100) <= 20 }

    /// Moonlight's battery event (LI_BATTERY_STATE_*, percentage 0xFF when unknown). Nil when the controller has no
    /// battery or tells nothing.
    static func moonlight(state: UInt8, percent: UInt8) -> ControllerBattery? {
        let p = percent == 0xFF ? nil : Int(percent)
        switch state {
        case 0x02: return ControllerBattery(percent: p, state: .discharging)
        case 0x03: return ControllerBattery(percent: p, state: .charging)
        case 0x04: return ControllerBattery(percent: p, state: .pluggedIn)
        case 0x05: return ControllerBattery(percent: p ?? 100, state: .full)
        case 0x00: return p.map { ControllerBattery(percent: $0, state: .discharging) }   // state unknown, level known
        default: return nil   // 0x01: no battery
        }
    }

    /// Flydigi's info reply, byte 11: the state in the high nibble (0 on battery, 1 charging, 2 full), the level in the
    /// low one, in fifths (tenths on the Apex 6).
    static func flydigi(_ byte: UInt8, model: Int?) -> ControllerBattery? {
        let level = Int(byte & 0x0F)
        let percent = level * ([149, 150, 152].contains(model ?? 0) ? 10 : 20)
        switch byte >> 4 {
        case 0: return ControllerBattery(percent: percent, state: .discharging)
        case 1: return ControllerBattery(percent: percent, state: .charging)
        case 2: return ControllerBattery(percent: 100, state: .full)
        default: return nil
        }
    }

    /// GameController's battery. A wired pad without one says "unknown" at level 0: nil then.
    static func gameController(_ b: GCDeviceBattery?) -> ControllerBattery? {
        guard let b else { return nil }
        let percent = Int((b.batteryLevel * 100).rounded())
        switch b.batteryState {
        case .discharging: return ControllerBattery(percent: percent, state: .discharging)
        case .charging: return ControllerBattery(percent: percent, state: .charging)
        case .full: return ControllerBattery(percent: 100, state: .full)
        default: return percent > 0 ? ControllerBattery(percent: percent, state: .discharging) : nil
        }
    }
}
