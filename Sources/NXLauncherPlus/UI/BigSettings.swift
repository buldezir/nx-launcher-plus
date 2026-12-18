import AppKit
import SwiftUI

/// One line of a big-screen settings page. ←→ step it (`step(delta, wrap: false)`), A cycles it
/// (`step(1, wrap: true)`) or runs `action`, Y runs `reset`.
@MainActor
struct BigRow: Identifiable {
    let id: String
    var section: String
    var title: String
    var value = ""
    var detail = ""
    var marked = false          // a choice of its own (shown as a dot)
    var enabled = true
    var step: ((Int, Bool) -> Void)?
    var action: (() -> Void)?
    var reset: (() -> Void)?
    var isAction: Bool { step == nil }
}

/// What a big-screen settings page shows: a header and its rows, rebuilt on every change.
@MainActor
protocol BigSettingsPage: AnyObject {
    var title: String { get }
    var subtitle: String { get }
    var icon: NSImage { get }
    var rows: [BigRow] { get }
    /// B / esc: a page with screens of its own steps back one (true), else the page closes.
    func back() -> Bool
    /// The row to focus after a change took the page to another screen, once.
    func takeFocus() -> String?
    /// What B / esc says.
    var backTitle: String { get }
    /// A line under the header, always shown (a row's detail shows only while it has the focus).
    var note: String { get }
}

extension BigSettingsPage {
    func back() -> Bool { false }
    func takeFocus() -> String? { nil }
    var backTitle: String { "Done" }
    var note: String { "" }
}

/// Focus and input for a page: ↑↓ pick a row, ←→ change it, A cycles or runs it, Y back to the default, B/Menu close.
@Observable
@MainActor
final class BigSettingsModel {
    typealias Action = GamepadNavigator.Action
    let page: any BigSettingsPage
    var focusID: String?
    /// Bumped after every change, so rows that read plain values (preferences, the window) refresh too.
    private(set) var revision = 0
    @ObservationIgnored var onClose: () -> Void = {}

    init(page: any BigSettingsPage) {
        self.page = page
        focusID = page.rows.first?.id
    }

    var rows: [BigRow] { _ = revision; return page.rows }
    var focus: Int { rows.firstIndex { $0.id == focusID } ?? 0 }
    var focusedRow: BigRow? { let r = rows; return r.indices.contains(focus) ? r[focus] : nil }

    func handle(_ action: Action) {
        let r = rows
        guard !r.isEmpty else { if action == .back || action == .menu { onClose() }; return }
        let i = focus
        switch action {
        case .up: focusID = r[max(0, i - 1)].id
        case .down: focusID = r[min(r.count - 1, i + 1)].id
        case .previousPage: focusID = r[max(0, i - 5)].id
        case .nextPage: focusID = r[min(r.count - 1, i + 5)].id
        case .left: change(r[i], -1)
        case .right: change(r[i], 1)
        case .confirm: activate(r[i])
        case .tertiary: if let reset = r[i].reset { reset(); changed() }
        case .back: if page.back() { changed() } else { onClose() }
        case .menu: onClose()
        default: break
        }
    }

    func activate(_ row: BigRow) {
        focusID = row.id
        guard row.enabled else { return }
        if let step = row.step { step(1, true) } else { row.action?() }
        changed()
    }

    func change(_ row: BigRow, _ delta: Int) {
        focusID = row.id
        guard row.enabled, let step = row.step else { return }
        step(delta, false)
        changed()
    }

    private func changed() {
        revision &+= 1
        if let id = page.takeFocus() { focusID = id; return }
        // the focused row may have gone (advanced rows hidden): stay near it
        if !rows.contains(where: { $0.id == focusID }) { focusID = rows.last?.id }
    }

    /// Steps an index through `count` options: clamped for ←→, wrapping for A.
    static func step(_ i: Int, _ d: Int, count: Int, wrap: Bool) -> Int {
        guard count > 0 else { return i }
        return wrap ? ((i + d) % count + count) % count : min(max(i + d, 0), count - 1)
    }

    /// A row that picks one of `options` (value, label); `set` gets the chosen value.
    static func choice<T: Equatable>(_ id: String, section: String, title: String, detail: String = "",
                                     options: [(T, String)], current: T, enabled: Bool = true, marked: Bool = false,
                                     reset: (() -> Void)? = nil, set: @escaping (T) -> Void) -> BigRow {
        let i = options.firstIndex { $0.0 == current } ?? 0
        return BigRow(id: id, section: section, title: title, value: options.indices.contains(i) ? options[i].1 : "",
                      detail: detail, marked: marked, enabled: enabled,
                      step: { d, wrap in
                          let j = step(i, d, count: options.count, wrap: wrap)
                          if j != i { set(options[j].0) }
                      },
                      reset: reset)
    }

    static func toggle(_ id: String, section: String, title: String, detail: String = "", on: Bool,
                       set: @escaping (Bool) -> Void) -> BigRow {
        choice(id, section: section, title: title, detail: detail, options: [(false, "Off"), (true, "On")], current: on, set: set)
    }
}

struct BigSettingsOverlay: View {
    @Bindable var model: BigSettingsModel
    let scale: CGFloat

    var body: some View {
        let s = scale
        let rows = model.rows
        ZStack {
            Rectangle().fill(.black.opacity(0.55)).background(.ultraThinMaterial)
                .onTapGesture { model.onClose() }
            VStack(alignment: .leading, spacing: 0) {
                header(s)
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 8 * s) {
                            ForEach(Array(rows.enumerated()), id: \.element.id) { i, row in
                                if i == 0 || rows[i - 1].section != row.section {
                                    Text(row.section).font(.system(size: 17 * s, weight: .bold)).foregroundStyle(.white.opacity(0.55))
                                        .padding(.top, 14 * s).padding(.leading, 6 * s)
                                }
                                RowView(model: model, row: row, focused: i == model.focus, scale: s)
                                    .id(row.id)
                            }
                        }
                        .padding(.vertical, 12 * s)
                    }
                    .onChange(of: model.focusID) { _, id in
                        withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
                HintBar(scale: s, hints: hints, inset: 20) { model.handle($0) }
                    .clipShape(RoundedRectangle(cornerRadius: 12 * s))
            }
            .padding(28 * s)
            .frame(width: min(980 * s, 1400), alignment: .leading)
            .frame(maxHeight: .infinity)
            .padding(.vertical, 40 * s)
        }
        .transition(.opacity)
    }

    private var hints: [HintBar.Hint] {
        let row = model.focusedRow
        var h: [HintBar.Hint] = [.init(action: .confirm, key: "return", title: row?.isAction == true ? "Select" : "Change")]
        if row?.reset != nil { h.append(.init(action: .tertiary, key: "⌫", title: "Use Default")) }
        h.append(.init(action: .back, key: "esc", title: model.page.backTitle))
        return h
    }

    @ViewBuilder private func header(_ s: CGFloat) -> some View {
        HStack(spacing: 18 * s) {
            Image(nsImage: model.page.icon).resizable().interpolation(.high)
                .frame(width: 72 * s, height: 72 * s)
                .clipShape(RoundedRectangle(cornerRadius: 12 * s, style: .continuous))
            VStack(alignment: .leading, spacing: 4 * s) {
                Text(model.page.title).font(.system(size: 30 * s, weight: .heavy)).lineLimit(1)
                Text(model.page.subtitle).font(.system(size: 17 * s, weight: .semibold)).foregroundStyle(.white.opacity(0.6))
                if !model.page.note.isEmpty {
                    Text(model.page.note).font(.system(size: 16 * s, weight: .medium)).foregroundStyle(.white.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true).padding(.top, 6 * s)
                }
            }
            Spacer()
        }
        .padding(.bottom, 10 * s)
    }
}

private struct RowView: View {
    let model: BigSettingsModel
    let row: BigRow
    let focused: Bool
    let scale: CGFloat

    var body: some View {
        let s = scale
        let fg: Color = focused ? .black : .white
        VStack(alignment: .leading, spacing: 6 * s) {
            HStack(spacing: 12 * s) {
                if row.marked { Circle().fill(focused ? Color.accentColor : .orange).frame(width: 8 * s, height: 8 * s) }
                Text(row.title).font(.system(size: 21 * s, weight: .semibold))
                Spacer(minLength: 12 * s)
                if row.isAction {
                    if !row.value.isEmpty {
                        Text(row.value).font(.system(size: 18 * s, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                            .opacity(0.7)
                    }
                    Image(systemName: "chevron.right.circle").font(.system(size: 18 * s, weight: .bold)).opacity(focused ? 0.8 : 0.4)
                } else {
                    HStack(spacing: 14 * s) {
                        chevron("chevron.left", -1, s)
                        Text(row.value).font(.system(size: 20 * s, weight: .bold)).monospacedDigit()
                            .frame(minWidth: 120 * s, alignment: .center)
                        chevron("chevron.right", 1, s)
                    }
                }
            }
            if focused && !row.detail.isEmpty {
                Text(row.detail).font(.system(size: 15 * s, weight: .medium)).foregroundStyle(fg.opacity(0.65))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(fg.opacity(row.enabled ? 1 : 0.4))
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
            .onTapGesture { model.change(row, delta) }
    }
}
