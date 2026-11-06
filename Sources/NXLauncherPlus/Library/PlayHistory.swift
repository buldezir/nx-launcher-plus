import Foundation
import Observation

/// When each game was last started from NX Launcher+ and how long it ran, for the home screen's order and details.
@Observable
@MainActor
final class PlayHistory {
    private(set) var lastPlayed: [String: Date] {
        didSet { UserDefaults.standard.set(lastPlayed, forKey: "history.lastPlayed") }
    }
    private(set) var playtime: [String: TimeInterval] {
        didSet { UserDefaults.standard.set(playtime, forKey: "history.playtime") }
    }

    init() {
        lastPlayed = (UserDefaults.standard.dictionary(forKey: "history.lastPlayed") as? [String: Date]) ?? [:]
        playtime = (UserDefaults.standard.dictionary(forKey: "history.playtime") as? [String: TimeInterval]) ?? [:]
    }

    func started(_ game: Game, at date: Date = Date()) { lastPlayed[game.id] = date }

    func ended(_ game: Game, after seconds: TimeInterval) {
        guard seconds > 0 else { return }
        playtime[game.id, default: 0] += seconds
    }

    /// Recently played first, then the rest by name.
    func ordered(_ games: [Game]) -> [Game] {
        games.sorted { a, b in
            switch (lastPlayed[a.id], lastPlayed[b.id]) {
            case let (x?, y?): return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        }
    }

    /// "12 h", "45 min", nil under a minute.
    func playtimeText(_ game: Game) -> String? {
        guard let t = playtime[game.id], t >= 60 else { return nil }
        return t >= 3600 ? String(format: t >= 36_000 ? "%.0f h" : "%.1f h", t / 3600) : "\(Int(t / 60)) min"
    }
}
