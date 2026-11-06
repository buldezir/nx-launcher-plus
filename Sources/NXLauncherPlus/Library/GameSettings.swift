import Foundation

/// One launch option from a game's `dm/launcher.json` (nxnative's settings schema, version 1).
struct GameSetting: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case choice([(value: String, label: String)])
        case toggle(on: String, off: String)
        case range(min: Double, max: Double, step: Double)

        static func == (a: Kind, b: Kind) -> Bool { a.hashKey == b.hashKey }
        func hash(into h: inout Hasher) { h.combine(hashKey) }
        private var hashKey: String {
            switch self {
            case .choice(let o): return "c" + o.map { $0.value + "=" + $0.label }.joined(separator: ",")
            case .toggle(let on, let off): return "t\(on)/\(off)"
            case .range(let a, let b, let s): return "r\(a)/\(b)/\(s)"
            }
        }
    }

    let env: String
    let kind: Kind
    let section: String
    let label: String
    let note: String
    let defaultValue: String
    let basic: Bool
    let needs: (env: String, value: String)?

    var id: String { env }

    static func == (a: GameSetting, b: GameSetting) -> Bool { a.env == b.env && a.kind == b.kind && a.defaultValue == b.defaultValue }
    func hash(into h: inout Hasher) { h.combine(env) }

    init(env: String, kind: Kind, section: String, label: String, note: String, defaultValue: String, basic: Bool,
         needs: (env: String, value: String)?) {
        self.env = env; self.kind = kind; self.section = section; self.label = label; self.note = note
        self.defaultValue = defaultValue; self.basic = basic; self.needs = needs
    }

    /// Whether nxnative takes `v` for this setting (an option, the toggle's on/off, a number in range).
    func accepts(_ v: String) -> Bool {
        switch kind {
        case .choice(let options): return options.contains { $0.value == v }
        case .toggle(let on, let off): return v == on || v == off
        case .range(let lo, let hi, _): return Double(v).map { $0 >= lo - 1e-9 && $0 <= hi + 1e-9 } ?? false
        }
    }

    /// Two values that mean the same (ranges compare as numbers: "0" and "0.00").
    func same(_ a: String, _ b: String) -> Bool {
        if case .range = kind, let x = Double(a), let y = Double(b) { return abs(x - y) < 1e-9 }
        return a == b
    }

    /// The same variable from another game: a choice gets that game's extra options.
    func merging(_ other: GameSetting) -> GameSetting {
        guard case .choice(let mine) = kind, case .choice(let theirs) = other.kind else { return self }
        let extra = theirs.filter { t in !mine.contains { $0.value == t.value } }
        guard !extra.isEmpty else { return self }
        return GameSetting(env: env, kind: .choice(mine + extra), section: section, label: label, note: note,
                           defaultValue: defaultValue, basic: basic || other.basic, needs: needs)
    }

    init?(json: [String: Any]) {
        guard let env = json["env"] as? String, let kind = json["kind"] as? String else { return nil }
        self.env = env
        self.section = (json["section"] as? String) ?? "Game"
        self.label = (json["label"] as? String) ?? env
        self.note = (json["note"] as? String) ?? ""
        self.defaultValue = GameSetting.string(json["default"]) ?? ""
        self.basic = (json["level"] as? String) == "basic"
        if let needs = json["needs"] as? String, let eq = needs.firstIndex(of: "=") {
            self.needs = (String(needs[..<eq]), String(needs[needs.index(after: eq)...]))
        } else { self.needs = nil }
        switch kind {
        case "choice":
            let opts = (json["options"] as? [[Any]] ?? []).compactMap { pair -> (String, String)? in
                guard pair.count >= 2, let v = GameSetting.string(pair[0]), let l = pair[1] as? String else { return nil }
                return (v, l)
            }
            self.kind = .choice(opts)
        case "toggle":
            self.kind = .toggle(on: GameSetting.string(json["on"]) ?? "1", off: GameSetting.string(json["off"]) ?? "0")
        case "range":
            self.kind = .range(min: (json["min"] as? Double) ?? 0, max: (json["max"] as? Double) ?? 1, step: (json["step"] as? Double) ?? 0.1)
        default:
            return nil
        }
    }

    private static func string(_ v: Any?) -> String? {
        switch v {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    static func load(for game: Game) -> [GameSetting] {
        guard let data = try? Data(contentsOf: game.settingsSchemaURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["settings"] as? [[String: Any]] else { return [] }
        return list.compactMap(GameSetting.init(json:))
    }
}

/// The saved choices nxnative itself reads at launch: `launcher.<ENV>` strings in the game's own defaults domain
/// (`org.nxnative.<titleid>`). Writing here is the same as changing them in the game's Option-click settings window.
struct GameSettingsStore {
    let game: Game
    private var defaults: UserDefaults? { UserDefaults(suiteName: game.bundleID) }


    func savedValue(for env: String) -> String? {
        switch defaults?.object(forKey: "launcher.\(env)") {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    /// Saves a choice; one equal to `inherited` (what the setting is without a choice: the shared default or the game's
    /// own) removes the key, so the game keeps following the shared defaults.
    func set(_ value: String, for setting: GameSetting, inherited: String) {
        if setting.same(value, inherited) { defaults?.removeObject(forKey: "launcher.\(setting.env)") }
        else { defaults?.set(value, forKey: "launcher.\(setting.env)") }
    }

    func clear(_ setting: GameSetting) { defaults?.removeObject(forKey: "launcher.\(setting.env)") }

    func resetAll(_ settings: [GameSetting]) {
        for s in settings { defaults?.removeObject(forKey: "launcher.\(s.env)") }
    }
}
