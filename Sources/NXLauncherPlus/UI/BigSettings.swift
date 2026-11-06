import SwiftUI

/// A game's settings in the big-screen view, made for a controller: ↑↓ pick a row, ←→ change it, A cycles or
/// switches, Y goes back to the default, B closes. Same storage as before: the game's saved choices
/// (`launcher.<VAR>` in its domain) on top of the shared defaults, and its cloud saves choice.
@Observable
@MainActor
final class BigSettingsModel {
    typealias Action = GamepadNavigator.Action

    enum Row: Identifiable, Equatable {
        case cloud, setting(GameSetting), advanced, useDefaults
        var id: String {
            switch self {
            case .cloud: "cloud"
            case .setting(let s): s.env
            case .advanced: "advanced"
            case .useDefaults: "useDefaults"
            }
        }
    }

    let game: Game
    let settings: [GameSetting]
    private let store: GameSettingsStore
    private let defaults: GameDefaults
    private(set) var saved: [String: String] = [:]
    private(set) var cloud: GameDefaults.CloudChoice
    private(set) var showAdvanced: Bool
    var focus = 0
    @ObservationIgnored var onClose: () -> Void = {}

    init(game: Game, defaults: GameDefaults) {
        self.game = game
        self.defaults = defaults
        settings = GameSetting.load(for: game)
        store = GameSettingsStore(game: game)
        cloud = defaults.cloudChoice(for: game)
        showAdvanced = false
        reload()
        showAdvanced = settings.contains { !$0.basic && saved[$0.env] != nil }
    }

    var rows: [Row] {
        var r: [Row] = [.cloud]
        r += settings.filter { $0.basic || showAdvanced }.map(Row.setting)
        if settings.contains(where: { !$0.basic }) { r.append(.advanced) }
        if !saved.isEmpty { r.append(.useDefaults) }
        return r
    }

    var focusedRow: Row? { rows.indices.contains(focus) ? rows[focus] : nil }

    // MARK: values

    func current(_ s: GameSetting) -> String { saved[s.env] ?? defaults.inherited(s) }

    func isOwnChoice(_ s: GameSetting) -> Bool { saved[s.env] != nil }

    func enabled(_ s: GameSetting) -> Bool {
        guard let needs = s.needs, let other = settings.first(where: { $0.env == needs.env }) else { return true }
        return current(other) == needs.value
    }

    func valueText(_ row: Row) -> String {
        switch row {
        case .cloud:
            switch cloud {
            case .shared: "Default (\(defaults.cloudEnabled ? "On" : "Off"))"
            case .on: "On"
            case .off: "Off"
            }
        case .setting(let s): SettingControl.label(s, current(s))
        case .advanced: showAdvanced ? "Shown" : "Hidden"
        case .useDefaults: ""
        }
    }

    func title(_ row: Row) -> String {
        switch row {
        case .cloud: "Cloud saves"
        case .setting(let s): s.label
        case .advanced: "Advanced settings"
        case .useDefaults: "Use defaults for every setting"
        }
    }

    func detail(_ row: Row) -> String {
        switch row {
        case .cloud: return cloudStatus
        case .setting(let s):
            var parts: [String] = []
            if !s.note.isEmpty { parts.append(s.note) }
            if !enabled(s), let needs = s.needs, let other = settings.first(where: { $0.env == needs.env }) {
                parts.append("Needs \(other.label): \(SettingControl.label(other, needs.value)).")
            } else if isOwnChoice(s) {
                parts.append("This game's own choice. Default: \(SettingControl.label(s, defaults.inherited(s))).")
            }
            return parts.joined(separator: " ")
        case .advanced: return ""
        case .useDefaults: return "Removes this game's own choices: everything follows Settings › Defaults."
        }
    }

    private var cloudStatus: String {
        switch defaults.cloudMode(for: game) {
        case .on(let folder):
            let file = GameDefaults.cloudSaveFile(folder: folder, game: game)
            let date = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
            let when = date.map { "Cloud save from \($0.formatted(date: .abbreviated, time: .shortened))." } ?? "No save in the cloud yet."
            return "Synced through \(PathDisplay.display(folder)). \(when)"
        case .off: return "Saves stay on this Mac."
        case .untouched:
            return GameDefaults.gameCloudFolder(game).map { "The game's own setting syncs through \(PathDisplay.display($0))." }
                ?? "Saves stay on this Mac."
        }
    }

    // MARK: input

    func handle(_ action: Action) {
        let count = rows.count
        switch action {
        case .up: focus = max(0, focus - 1)
        case .down: focus = min(count - 1, focus + 1)
        case .previousPage: focus = max(0, focus - 5)
        case .nextPage: focus = min(count - 1, focus + 5)
        case .left: change(-1, wrap: false)
        case .right: change(1, wrap: false)
        case .confirm: activate()
        case .tertiary: resetFocused()
        case .back: onClose()
        default: break
        }
    }

    func activate(_ row: Row? = nil) {
        if let row, let i = rows.firstIndex(of: row) { focus = i }
        if case .useDefaults? = focusedRow {
            store.resetAll(settings)
            reload()
            focus = min(focus, rows.count - 1)
        } else {
            change(1, wrap: true)
        }
    }

    /// Steps the focused row's value: the next or previous option, the other side of a switch, one step of a slider.
    func change(_ delta: Int, wrap: Bool, row: Row? = nil) {
        if let row, let i = rows.firstIndex(of: row) { focus = i }
        guard let row = focusedRow else { return }
        switch row {
        case .cloud:
            let all = GameDefaults.CloudChoice.allCases
            let i = all.firstIndex(of: cloud) ?? 0
            let j = step(i, delta, count: all.count, wrap: wrap)
            guard j != i else { return }
            cloud = all[j]
            defaults.setCloudChoice(cloud, for: game)
        case .setting(let s):
            guard enabled(s) else { return }
            let v = current(s)
            var next: String?
            switch s.kind {
            case .choice(let options):
                let i = options.firstIndex { $0.value == v } ?? 0
                let j = step(i, delta, count: options.count, wrap: wrap)
                if j != i { next = options[j].value }
            case .toggle(let on, let off):
                if wrap { next = v == on ? off : on } else { next = delta > 0 ? on : off }
            case .range(let lo, let hi, let st):
                let x = Double(v) ?? lo
                var y = x + Double(delta) * st
                if y > hi + 1e-9 { y = wrap ? lo : hi }
                if y < lo - 1e-9 { y = wrap ? hi : lo }
                next = SettingControl.format(y, step: st)
            }
            guard let next, !s.same(next, v) else { return }
            set(s, next)
        case .advanced:
            let id = row.id
            showAdvanced.toggle()
            focus = rows.firstIndex { $0.id == id } ?? focus
        case .useDefaults:
            break
        }
    }

    func resetFocused() {
        guard case .setting(let s)? = focusedRow, isOwnChoice(s) else { return }
        store.clear(s)
        reload()
    }

    private func set(_ s: GameSetting, _ v: String) {
        let inherited = defaults.inherited(s)
        store.set(v, for: s, inherited: inherited)
        saved[s.env] = s.same(v, inherited) ? nil : v
    }

    private func step(_ i: Int, _ d: Int, count: Int, wrap: Bool) -> Int {
        guard count > 0 else { return i }
        return wrap ? ((i + d) % count + count) % count : min(max(i + d, 0), count - 1)
    }

    private func reload() {
        saved = Dictionary(uniqueKeysWithValues: settings.compactMap { s in store.savedValue(for: s.env).map { (s.env, $0) } })
    }
}

struct BigSettingsOverlay: View {
    @Bindable var model: BigSettingsModel
    let scale: CGFloat

    var body: some View {
        let s = scale
        ZStack {
            Rectangle().fill(.black.opacity(0.55)).background(.ultraThinMaterial)
                .onTapGesture { model.onClose() }
            VStack(alignment: .leading, spacing: 0) {
                header(s)
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 8 * s) {
                            ForEach(Array(model.rows.enumerated()), id: \.element.id) { i, row in
                                if let title = sectionTitle(at: i) {
                                    Text(title).font(.system(size: 17 * s, weight: .bold)).foregroundStyle(.white.opacity(0.55))
                                        .padding(.top, 14 * s).padding(.leading, 6 * s)
                                }
                                RowView(model: model, row: row, focused: i == model.focus, scale: s)
                                    .id(row.id)
                            }
                        }
                        .padding(.vertical, 12 * s)
                    }
                    .onChange(of: model.focus) { _, i in
                        guard model.rows.indices.contains(i) else { return }
                        withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(model.rows[i].id, anchor: .center) }
                    }
                }
                HintBar(scale: s, hints: hints, inset: 20) { model.handle($0) }.clipShape(RoundedRectangle(cornerRadius: 12 * s))
            }
            .padding(28 * s)
            .frame(width: min(980 * s, 1400), alignment: .leading)
            .frame(maxHeight: .infinity)
            .padding(.vertical, 40 * s)
        }
        .transition(.opacity)
    }

    private var hints: [HintBar.Hint] {
        var h: [HintBar.Hint] = [.init(action: .confirm, key: "return", title: "Change")]
        if case .setting(let st)? = model.focusedRow, model.isOwnChoice(st) {
            h.append(.init(action: .tertiary, key: "⌫", title: "Use Default"))
        }
        h.append(.init(action: .back, key: "esc", title: "Done"))
        return h
    }

    /// A section heading before the first row of each section (Cloud saves sit under "Saves").
    private func sectionTitle(at i: Int) -> String? {
        func section(_ r: BigSettingsModel.Row) -> String? {
            switch r {
            case .cloud: "Saves"
            case .setting(let s): s.section
            case .advanced, .useDefaults: "More"
            }
        }
        let rows = model.rows
        let mine = section(rows[i])
        return i == 0 || section(rows[i - 1]) != mine ? mine : nil
    }

    @ViewBuilder private func header(_ s: CGFloat) -> some View {
        HStack(spacing: 18 * s) {
            Image(nsImage: GameIcons.icon(for: model.game)).resizable().interpolation(.high)
                .frame(width: 72 * s, height: 72 * s)
                .clipShape(RoundedRectangle(cornerRadius: 12 * s, style: .continuous))
            VStack(alignment: .leading, spacing: 4 * s) {
                Text(model.game.name).font(.system(size: 30 * s, weight: .heavy)).lineLimit(1)
                Text("Settings").font(.system(size: 17 * s, weight: .semibold)).foregroundStyle(.white.opacity(0.6))
            }
            Spacer()
        }
        .padding(.bottom, 10 * s)
    }
}

private struct RowView: View {
    let model: BigSettingsModel
    let row: BigSettingsModel.Row
    let focused: Bool
    let scale: CGFloat

    var body: some View {
        let s = scale
        let disabled: Bool = { if case .setting(let st) = row { return !model.enabled(st) }; return false }()
        let own: Bool = { if case .setting(let st) = row { return model.isOwnChoice(st) }; return false }()
        let fg: Color = focused ? .black : .white
        VStack(alignment: .leading, spacing: 6 * s) {
            HStack(spacing: 12 * s) {
                if own { Circle().fill(focused ? Color.accentColor : .orange).frame(width: 8 * s, height: 8 * s) }
                Text(model.title(row)).font(.system(size: 21 * s, weight: .semibold))
                Spacer(minLength: 12 * s)
                if case .useDefaults = row {
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 18 * s, weight: .bold))
                } else {
                    HStack(spacing: 14 * s) {
                        chevron("chevron.left", -1, s)
                        Text(model.valueText(row)).font(.system(size: 20 * s, weight: .bold)).monospacedDigit()
                            .frame(minWidth: 120 * s, alignment: .center)
                        chevron("chevron.right", 1, s)
                    }
                }
            }
            let detail = model.detail(row)
            if focused && !detail.isEmpty {
                Text(detail).font(.system(size: 15 * s, weight: .medium)).foregroundStyle(fg.opacity(0.65))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(fg.opacity(disabled ? 0.4 : 1))
        .padding(.horizontal, 22 * s).padding(.vertical, 16 * s)
        .background(RoundedRectangle(cornerRadius: 14 * s, style: .continuous).fill(focused ? Color.white : .white.opacity(0.07)))
        .shadow(color: focused ? .white.opacity(0.25) : .clear, radius: 14 * s)
        .contentShape(Rectangle())
        .onTapGesture { model.activate(row) }
        .animation(.snappy(duration: 0.15), value: focused)
    }

    private func chevron(_ name: String, _ delta: Int, _ s: CGFloat) -> some View {
        Image(systemName: name).font(.system(size: 16 * s, weight: .bold)).opacity(focused ? 0.8 : 0.3)
            .contentShape(Rectangle().inset(by: -8 * s))
            .onTapGesture { model.change(delta, wrap: false, row: row) }
    }
}
