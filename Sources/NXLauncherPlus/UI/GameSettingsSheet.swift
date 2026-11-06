import SwiftUI

/// The game's own launch options (dm/launcher.json), saved where nxnative reads them.
struct GameSettingsSheet: View {
    let game: Game
    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: String] = [:]
    @State private var showAdvanced = false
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

            if settings.isEmpty {
                ContentUnavailableView("No Launch Options", systemImage: "slider.horizontal.3",
                                       description: Text("This build has no dm/launcher.json."))
                    .frame(minHeight: 160)
            } else {
                Form {
                    ForEach(sections, id: \.0) { section, items in
                        Section(section) {
                            ForEach(items) { s in row(s) }
                        }
                    }
                }
                .formStyle(.grouped)
            }

            HStack {
                Toggle("Show advanced", isOn: $showAdvanced).toggleStyle(.checkbox)
                Spacer()
                Button("Reset to Defaults") {
                    store.resetAll(settings); load()
                }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 460, height: 560)
        .onAppear(perform: load)
    }

    private func load() {
        values = Dictionary(uniqueKeysWithValues: settings.map { ($0.env, store.value(for: $0)) })
        if !showAdvanced { showAdvanced = settings.contains { !$0.basic && store.savedValue(for: $0.env) != nil } }
    }

    private func binding(_ s: GameSetting) -> Binding<String> {
        Binding(get: { values[s.env] ?? s.defaultValue }, set: { v in values[s.env] = v; store.set(v, for: s) })
    }

    private func enabled(_ s: GameSetting) -> Bool {
        guard let needs = s.needs else { return true }
        return (values[needs.env] ?? "") == needs.value
    }

    @ViewBuilder private func row(_ s: GameSetting) -> some View {
        Group {
            switch s.kind {
            case .choice(let options):
                Picker(s.label, selection: binding(s)) {
                    ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
                }
            case .toggle(let on, let off):
                Toggle(s.label, isOn: Binding(get: { binding(s).wrappedValue == on }, set: { binding(s).wrappedValue = $0 ? on : off }))
            case .range(let lo, let hi, let step):
                let b = binding(s)
                LabeledContent(s.label) {
                    HStack {
                        Slider(value: Binding(get: { Double(b.wrappedValue) ?? lo },
                                              set: { b.wrappedValue = Self.format($0, step: step) }), in: lo...hi, step: step)
                        Text(b.wrappedValue).monospacedDigit().frame(width: 36, alignment: .trailing)
                    }
                }
            }
        }
        .disabled(!enabled(s))
        .help(s.note)
    }

    private static func format(_ v: Double, step: Double) -> String {
        let decimals = step >= 1 ? 0 : step >= 0.1 ? 1 : 2
        return String(format: "%.\(decimals)f", v)
    }
}
