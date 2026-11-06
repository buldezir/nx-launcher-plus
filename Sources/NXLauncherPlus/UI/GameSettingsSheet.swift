import SwiftUI

/// The game's own launch options (dm/launcher.json), saved where nxnative reads them, and its cloud saves.
/// A setting without a choice of its own follows the shared defaults (Settings → Defaults).
struct GameSettingsSheet: View {
    let game: Game
    @Environment(\.dismiss) private var dismiss
    @Environment(GameDefaults.self) private var defaults
    @Environment(GameLibrary.self) private var library
    @State private var saved: [String: String] = [:]
    @State private var showAdvanced = false
    @State private var cloud: GameDefaults.CloudChoice = .shared
    private let settings: [GameSetting]
    private let store: GameSettingsStore

    init(game: Game) {
        self.game = game
        self.settings = GameSetting.load(for: game)
        self.store = GameSettingsStore(game: game)
    }

    private var sections: [(String, [GameSetting])] {
        var order: [String] = []
        var bySection: [String: [GameSetting]] = [:]
        for s in settings where s.basic || showAdvanced {
            if bySection[s.section] == nil { order.append(s.section) }
            bySection[s.section, default: []].append(s)
        }
        return order.map { ($0, bySection[$0]!) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: GameIcons.icon(for: game)).resizable().frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(game.name).font(.headline)
                    Text("\(game.id) · \(game.version)").font(.caption).foregroundStyle(.secondary).monospaced()
                }
                Spacer()
            }
            .padding()

            Form {
                cloudSection
                if settings.isEmpty {
                    Section {
                        Text("This build has no launch options (no dm/launcher.json).").foregroundStyle(.secondary)
                    }
                }
                ForEach(sections, id: \.0) { section, items in
                    Section(section) {
                        ForEach(items) { s in row(s) }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Toggle("Show advanced", isOn: $showAdvanced).toggleStyle(.checkbox)
                Spacer()
                Button("Use Defaults") {
                    store.resetAll(settings); load()
                }
                .help("Remove this game's own choices: every setting follows the shared defaults.")
                .disabled(saved.isEmpty)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 480, height: 600)
        .onAppear(perform: load)
    }

    // MARK: Cloud saves

    @ViewBuilder private var cloudSection: some View {
        Section {
            Picker("Cloud saves", selection: Binding(get: { cloud }, set: { cloud = $0; defaults.setCloudChoice($0, for: game) })) {
                Text("Default (\(defaults.cloudEnabled ? "On" : "Off"))").tag(GameDefaults.CloudChoice.shared)
                Text("On").tag(GameDefaults.CloudChoice.on)
                Text("Off").tag(GameDefaults.CloudChoice.off)
            }
        } footer: {
            cloudStatus.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var cloudStatus: some View {
        let _ = cloud   // re-render on change
        switch defaults.cloudMode(for: game) {
        case .on(let folder):
            let file = GameDefaults.cloudSaveFile(folder: folder, game: game)
            let date = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
            VStack(alignment: .leading, spacing: 2) {
                Text("Synced through \(Self.display(folder)).")
                if let date { Text("Cloud save from \(date.formatted(date: .abbreviated, time: .shortened)).") }
                else { Text("No save in the cloud yet; it goes there after the game saves.") }
                if let last = GameDefaults.lastSyncMessage(log: game.logFile(library: library.folder)) {
                    Text("Last session: \(last)").lineLimit(2)
                }
                if !GameDefaults.iCloudDriveAvailable { Text("iCloud Drive is off on this Mac.").foregroundStyle(.orange) }
            }
        case .off:
            Text("Saves stay on this Mac.")
        case .untouched:
            if let folder = GameDefaults.gameCloudFolder(game) {
                Text("The game's own setting syncs through \(Self.display(folder)).")
            } else {
                Text("Saves stay on this Mac.")
            }
        }
    }

    static func display(_ path: String) -> String {
        let drive = GameDefaults.iCloudDrive.path
        if path.hasPrefix(drive) { return "iCloud Drive" + path.dropFirst(drive.count).replacingOccurrences(of: "/", with: " › ") }
        return (path as NSString).abbreviatingWithTildeInPath
    }

    // MARK: Launch options

    private func load() {
        saved = Dictionary(uniqueKeysWithValues: settings.compactMap { s in store.savedValue(for: s.env).map { (s.env, $0) } })
        cloud = defaults.cloudChoice(for: game)
        if !showAdvanced { showAdvanced = settings.contains { !$0.basic && saved[$0.env] != nil } }
    }

    private func current(_ s: GameSetting) -> String { saved[s.env] ?? defaults.inherited(s) }

    private func binding(_ s: GameSetting) -> Binding<String> {
        Binding(get: { current(s) }, set: { v in
            let inherited = defaults.inherited(s)
            store.set(v, for: s, inherited: inherited)
            saved[s.env] = s.same(v, inherited) ? nil : v
        })
    }

    private func enabled(_ s: GameSetting) -> Bool {
        guard let needs = s.needs, let other = settings.first(where: { $0.env == needs.env }) else { return true }
        return current(other) == needs.value
    }

    @ViewBuilder private func row(_ s: GameSetting) -> some View {
        HStack(spacing: 6) {
            SettingControl(setting: s, value: binding(s))
            if saved[s.env] != nil {
                Button {
                    store.clear(s); saved[s.env] = nil
                } label: { Image(systemName: "arrow.uturn.backward.circle.fill") }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .help("This game's own choice. Click to use the default (\(SettingControl.label(s, defaults.inherited(s)))).")
            }
        }
        .disabled(!enabled(s))
        .help(s.note)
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
