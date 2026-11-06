import AppKit
import SwiftUI

/// Settings → Defaults: cloud saves and launch options for every game. A game's own choice (its Settings sheet) wins.
struct DefaultsSettings: View {
    @Environment(GameDefaults.self) private var defaults
    @Environment(GameLibrary.self) private var library
    @State private var showAdvanced = false

    private var catalog: [GameSetting] { GameDefaults.catalog(library.games) }

    private var sections: [(String, [GameSetting])] {
        var order: [String] = []
        var bySection: [String: [GameSetting]] = [:]
        for s in catalog where s.basic || showAdvanced || defaults.value(s.env) != nil {
            if bySection[s.section] == nil { order.append(s.section) }
            bySection[s.section, default: []].append(s)
        }
        return order.map { ($0, bySection[$0]!) }
    }

    var body: some View {
        @Bindable var defaults = defaults
        Form {
            Section {
                Toggle("Sync saves through iCloud Drive", isOn: $defaults.cloudEnabled)
                LabeledContent("Folder") {
                    HStack {
                        Text(defaults.cloudFolder.isEmpty ? "Chosen when turned on" : GameSettingsSheet.display(defaults.cloudFolder))
                            .foregroundStyle(defaults.cloudFolder.isEmpty ? .secondary : .primary)
                            .lineLimit(1).truncationMode(.middle)
                            .help(defaults.cloudFolder)
                        Button("Change…", action: chooseFolder)
                    }
                }
            } header: {
                Text("Cloud Saves")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Each game's save goes to Folder › <Title ID> › save.dmsync after it saves, and the newest one comes back when the game starts. The NX2Apple iPhone app uses the same file, so pick the folder it uses to share saves with it. A save that gets replaced is kept in the save's -backups folder.")
                    if defaults.cloudEnabled && !GameDefaults.iCloudDriveAvailable {
                        Text("iCloud Drive is off on this Mac: turn it on in System Settings › Apple Account › iCloud.").foregroundStyle(.orange)
                    }
                }
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            if catalog.isEmpty {
                Section("Launch Options") {
                    Text("No games with launch options in the library yet.").foregroundStyle(.secondary)
                }
            }
            ForEach(Array(sections.enumerated()), id: \.element.0) { i, entry in
                Section {
                    ForEach(entry.1) { s in DefaultRow(setting: s) }
                } header: {
                    Text(entry.0)
                } footer: {
                    if i == sections.count - 1 {
                        Text("Applies to every game that has the option and no choice of its own (set in a game's Settings, marked ⟲). Shared defaults apply when games start from NX Launcher+.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Section {
                HStack {
                    Toggle("Show advanced", isOn: $showAdvanced).toggleStyle(.checkbox)
                    Spacer()
                    Button("Reset Launch Options") { defaults.resetLaunchOptions() }
                        .disabled(defaults.values.isEmpty)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = defaults.cloudFolder.isEmpty ? GameDefaults.iCloudDrive
            : URL(fileURLWithPath: defaults.cloudFolder).deletingLastPathComponent()
        panel.prompt = "Use for Cloud Saves"
        panel.message = "Choose the iCloud Drive folder for game saves (the one the NX2Apple iPhone app uses, to share saves with it)."
        if panel.runModal() == .OK, let url = panel.url { defaults.cloudFolder = url.path }
    }
}

/// One shared launch option: "Game default" or a value.
private struct DefaultRow: View {
    let setting: GameSetting
    @Environment(GameDefaults.self) private var defaults

    private static let unset = "\u{0}game-default"

    var body: some View {
        let value = defaults.value(setting.env)
        switch setting.kind {
        case .choice(let options):
            Picker(setting.label, selection: Binding(get: { value ?? Self.unset }, set: { defaults.set($0 == Self.unset ? nil : $0, for: setting.env) })) {
                Text("Game default").tag(Self.unset)
                Divider()
                ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
            }
            .help(setting.note)
        case .toggle(let on, let off):
            Picker(setting.label, selection: Binding(get: { value ?? Self.unset }, set: { defaults.set($0 == Self.unset ? nil : $0, for: setting.env) })) {
                Text("Game default").tag(Self.unset)
                Divider()
                Text("On").tag(on)
                Text("Off").tag(off)
            }
            .help(setting.note)
        case .range(let lo, let hi, let step):
            LabeledContent(setting.label) {
                HStack {
                    Toggle("", isOn: Binding(get: { value != nil }, set: { defaults.set($0 ? setting.defaultValue : nil, for: setting.env) }))
                        .labelsHidden().toggleStyle(.checkbox).help("Set for all games")
                    Slider(value: Binding(get: { Double(value ?? setting.defaultValue) ?? lo },
                                          set: { defaults.set(SettingControl.format($0, step: step), for: setting.env) }),
                           in: lo...hi, step: step)
                        .disabled(value == nil)
                    Text(value ?? "Game").monospacedDigit().foregroundStyle(value == nil ? .secondary : .primary)
                        .frame(width: 40, alignment: .trailing)
                }
            }
            .help(setting.note)
        }
    }
}
