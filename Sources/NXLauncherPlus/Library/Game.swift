import AppKit
import Foundation

/// One game built by NX2Apple / nxnative for the Mac: `<TitleID>.app` with `nxnative` (its settings launcher),
/// `dmhost` (the game host) and `Contents/Resources/dm/launcher.json` (its launch options).
struct Game: Identifiable, Hashable, Sendable {
    let id: String              // title ID, e.g. 0100A00019DE0000
    let name: String
    let version: String
    let bundleURL: URL
    let bundleID: String
    let category: String?

    var launcherURL: URL { bundleURL.appendingPathComponent("Contents/MacOS/nxnative") }
    var hostURL: URL { bundleURL.appendingPathComponent("Contents/MacOS/dmhost") }
    var settingsSchemaURL: URL { bundleURL.appendingPathComponent("Contents/Resources/dm/launcher.json") }
    var iconURL: URL { bundleURL.appendingPathComponent("Contents/Resources/AppIcon.icns") }

    /// Where nxnative keeps saves and logs for a game living in an NX2Apple library folder.
    func saveFolder(library: URL) -> URL { library.appendingPathComponent("save/\(id)") }
    func logFile(library: URL) -> URL { library.appendingPathComponent("log/\(id).log") }

    var genre: String? {
        guard let category, category.hasPrefix("public.app-category.") else { return nil }
        let raw = category.dropFirst("public.app-category.".count)
        return raw.replacingOccurrences(of: "-games", with: "").replacingOccurrences(of: "games", with: "game")
            .replacingOccurrences(of: "-", with: " ").capitalized
    }

    init?(bundleURL: URL) {
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let titleID = plist["DMTitleID"] as? String,
              FileManager.default.isExecutableFile(atPath: bundleURL.appendingPathComponent("Contents/MacOS/nxnative").path)
        else { return nil }
        self.id = titleID.uppercased()
        self.name = (plist["CFBundleDisplayName"] as? String) ?? (plist["CFBundleName"] as? String) ?? titleID
        self.version = (plist["CFBundleShortVersionString"] as? String) ?? ""
        self.bundleURL = bundleURL
        self.bundleID = (plist["CFBundleIdentifier"] as? String) ?? "org.nxnative.\(titleID.lowercased())"
        self.category = plist["LSApplicationCategoryType"] as? String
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
