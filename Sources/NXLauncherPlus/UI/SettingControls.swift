import SwiftUI

/// How a folder reads to the player: "iCloud Drive › nx2apple", "~/Saves".
@MainActor
enum PathDisplay {
    static func display(_ path: String) -> String {
        let drive = GameDefaults.iCloudDrive.path
        if path.hasPrefix(drive) { return "iCloud Drive" + path.dropFirst(drive.count).replacingOccurrences(of: "/", with: " › ") }
        // another drive: its name first ("ExtraStorage › NX2AppleGames")
        if path.hasPrefix("/Volumes/") { return path.dropFirst("/Volumes/".count).split(separator: "/").joined(separator: " › ") }
        return (path as NSString).abbreviatingWithTildeInPath
    }
}

/// One launch option's control: a picker, a switch or a slider.
struct SettingControl: View {
    let setting: GameSetting
    @Binding var value: String

    var body: some View {
        switch setting.kind {
        case .choice(let options):
            Picker(setting.label, selection: $value) {
                ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
            }
        case .toggle(let on, let off):
            Toggle(setting.label, isOn: Binding(get: { value == on }, set: { value = $0 ? on : off }))
        case .range(let lo, let hi, let step):
            LabeledContent(setting.label) {
                HStack {
                    Slider(value: Binding(get: { Double(value) ?? lo }, set: { value = Self.format($0, step: step) }),
                           in: lo...hi, step: step)
                    Text(value).monospacedDigit().frame(width: 36, alignment: .trailing)
                }
            }
        }
    }

    static func format(_ v: Double, step: Double) -> String {
        let decimals = step >= 1 ? 0 : step >= 0.1 ? 1 : 2
        return String(format: "%.\(decimals)f", v)
    }

    /// How a value reads to the player ("Fullscreen", "On", "1.5").
    static func label(_ s: GameSetting, _ v: String) -> String {
        switch s.kind {
        case .choice(let options): return options.first { $0.value == v }?.label ?? v
        case .toggle(let on, _): return v == on ? "On" : "Off"
        case .range: return v
        }
    }
}
