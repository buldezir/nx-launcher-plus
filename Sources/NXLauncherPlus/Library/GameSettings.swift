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

    func value(for setting: GameSetting) -> String {
        savedValue(for: setting.env) ?? setting.defaultValue
    }

    func savedValue(for env: String) -> String? {
        switch defaults?.object(forKey: "launcher.\(env)") {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        default: return nil
        }
    }

    func set(_ value: String, for setting: GameSetting) {
        if value == setting.defaultValue { defaults?.removeObject(forKey: "launcher.\(setting.env)") }
        else { defaults?.set(value, forKey: "launcher.\(setting.env)") }
    }

    func resetAll(_ settings: [GameSetting]) {
        for s in settings { defaults?.removeObject(forKey: "launcher.\(s.env)") }
    }

    func isCustomized(_ settings: [GameSetting]) -> Bool {
        settings.contains { savedValue(for: $0.env) != nil && savedValue(for: $0.env) != $0.defaultValue }
    }
}
