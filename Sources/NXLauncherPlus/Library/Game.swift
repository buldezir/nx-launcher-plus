import AppKit
import Foundation

/// One game built for the Mac by NX2Apple, with one of two engines:
/// - **nxnative**: `<TitleID>.app` with `nxnative` (its settings launcher), `dmhost` (the game host) and
///   `Contents/Resources/dm/launcher.json` (its launch options).
/// - **macnativegames** (github.com/ly05010419/MacNativeGames): one executable that is both launcher and game, settings
///   in one-word files under `~/Library/Application Support/MacNativeGames/<folder>` and saves in that folder's profile.
struct Game: Identifiable, Hashable, Sendable {
    let id: String              // title ID, e.g. 0100A00019DE0000
    let name: String
    let version: String
    let bundleURL: URL
    let bundleID: String
    let category: String?
    let engine: Engine

    enum Engine: Hashable, Sendable {
        case nxnative
        case macNativeGames(MacNativeGame)

        /// The label on the game's tile.
        var title: String {
            switch self {
            case .nxnative: "nxnative"
            case .macNativeGames: "MacNativeGames"
            }
        }
    }

    var mng: MacNativeGame? { if case .macNativeGames(let m) = engine { m } else { nil } }

    var launcherURL: URL { bundleURL.appendingPathComponent("Contents/MacOS/nxnative") }
    var hostURL: URL { bundleURL.appendingPathComponent("Contents/MacOS/dmhost") }
    var settingsSchemaURL: URL { bundleURL.appendingPathComponent("Contents/Resources/dm/launcher.json") }
    var iconURL: URL { bundleURL.appendingPathComponent("Contents/Resources/AppIcon.icns") }

    /// The library folder the app is in. Each folder has its own nxnative saves and logs: a copy of a game in another
    /// folder has its own.
    var libraryFolder: URL { bundleURL.deletingLastPathComponent() }
    /// Where the game keeps its saves: nxnative's in its library folder, macnativegames' in its profile (one area per
    /// user), or in the folder its app names (DM_SAVE).
    var saveFolder: URL {
        guard let mng else { return libraryFolder.appendingPathComponent("save/\(id)") }
        return mng.fixedSaveFolder ?? mng.profile.appendingPathComponent("save")
    }
    /// The game's log (a macnativegames game writes one only with its debug log on).
    var logFile: URL { mng?.logFile ?? libraryFolder.appendingPathComponent("log/\(id).log") }

    var genre: String? {
        guard let category, category.hasPrefix("public.app-category.") else { return nil }
        let raw = category.dropFirst("public.app-category.".count)
        return raw.replacingOccurrences(of: "-games", with: "").replacingOccurrences(of: "games", with: "game")
            .replacingOccurrences(of: "-", with: " ").capitalized
    }

    init?(bundleURL: URL) {
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        let fm = FileManager.default
        let displayName = (plist["CFBundleDisplayName"] as? String) ?? (plist["CFBundleName"] as? String)
        self.version = (plist["CFBundleShortVersionString"] as? String) ?? ""
        self.bundleURL = bundleURL
        self.category = plist["LSApplicationCategoryType"] as? String
        if let titleID = plist["DMTitleID"] as? String,
           fm.isExecutableFile(atPath: bundleURL.appendingPathComponent("Contents/MacOS/nxnative").path) {
            self.id = titleID.uppercased()
            self.name = displayName ?? titleID
            self.bundleID = (plist["CFBundleIdentifier"] as? String) ?? "org.nxnative.\(titleID.lowercased())"
            self.engine = .nxnative
        } else if let mng = MacNativeGame(bundleURL: bundleURL, plist: plist) {
            self.bundleID = mng.bundleID
            self.id = mng.titleID ?? mng.bundleID
            // NX2Apple names the app after the full title ("The Legend of Zelda - Tears of the Kingdom.app") while the
            // build calls it "Tears of the Kingdom": the full title keeps the library's names alike
            let file = bundleURL.deletingPathExtension().lastPathComponent.replacingOccurrences(of: " - ", with: ": ")
            let short = displayName ?? file
            self.name = file.lowercased().hasSuffix(short.lowercased()) ? file : short
            self.engine = .macNativeGames(mng)
        } else {
            return nil
        }
    }
}

/// Icons are loaded once and shared (the .icns files are large).
@MainActor
enum GameIcons {
    private static var cache: [String: NSImage] = [:]

    static func icon(for game: Game) -> NSImage {
        if let cached = cache[game.id] { return cached }
        let image = NSImage(contentsOf: game.iconURL) ?? NSWorkspace.shared.icon(forFile: game.bundleURL.path)
        cache[game.id] = image
        return image
    }

    /// PNG box art for Moonlight's /appasset (Moonlight shows it at roughly 2:3; we hand it the square icon).
    static func png(for game: Game, size: CGFloat = 512) -> Data? {
        let image = icon(for: game)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}
