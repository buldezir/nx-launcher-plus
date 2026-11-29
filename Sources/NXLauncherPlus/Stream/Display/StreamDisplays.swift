import AppKit
import CVirtualDisplay

/// Virtual displays for streamed games: a game plays on a display of its own, so the Mac's screen and the apps on it
/// stay as they are, and the display has the client's size, so the game fills the client's screen.
///
/// The game display sits diagonally off the main display's bottom-right corner, where the pointer rarely goes. A Mac
/// with no monitor has only macOS's stand-in display, and macOS removes the stand-in as soon as any other display
/// appears: the desktop would move onto the game's display. There a desktop display of the stand-in's size is made
/// first, and the desktop moves onto it as it was.
///
/// The displays are made once and kept while the app runs. A destroyed display can stay online (with Screen Sharing
/// connected, 2026-11-25), and macOS then refuses another with its identity ("no displayID available"): the next of a
/// few serials is tried, so the app owns its display and can size it for each client. Only when none can be made is a
/// stuck display of ours used as it is.
///
/// The Dock moves to the display the pointer pushes against at the bottom, and once sat on a stuck stream display (the
/// only display for a moment, on a Mac without a monitor). It is brought back to the main display when found there.
@MainActor
final class StreamDisplays {
    struct Mode: Equatable { var width: Int, height: Int, refresh: Int }

    private var desktop: CGVirtualDisplay?
    private var game: CGVirtualDisplay?
    private var mode: Mode?
    /// A game display of ours macOS kept online without its owner: used as it is, in its own size.
    private var leftover: CGDirectDisplayID?

    /// The game display, while there is one.
    var gameDisplayID: CGDirectDisplayID? { game?.displayID ?? leftover }

    nonisolated private static let vendor: UInt32 = 0x4E58, product: UInt32 = 0x4C50
    /// serial 3 first: test builds that played games full screen left empty full-screen Spaces with serial 2, and macOS
    /// brings a display's Spaces back with it
    nonisolated private static let gameSerials: [UInt32] = [3, 4, 5, 6, 7]

    /// The game display in `mode` (made, or changed to that mode).
    func gameDisplay(_ mode: Mode) async throws -> CGDirectDisplayID {
        if let game {
            if self.mode != mode {
                guard game.apply(Self.settings(mode)) else { throw StreamError("The stream display cannot be set to \(mode.width)×\(mode.height)") }
                self.mode = mode
                log.info("stream display \(game.displayID): \(mode.width)x\(mode.height) @ \(mode.refresh) Hz")
                try await Self.waitUntilSized(game.displayID, mode)
            }
            return game.displayID
        }
        if desktop == nil, Self.onlyStandIn() {
            let size = CGDisplayBounds(CGMainDisplayID()).size
            let refresh = Int(CGDisplayCopyDisplayMode(CGMainDisplayID())?.refreshRate ?? 60)
            let d = try Self.make(name: "NX Launcher+ Desktop", serial: 1,
                                  Mode(width: Int(size.width), height: Int(size.height), refresh: refresh > 0 ? refresh : 60))
            desktop = d
            try await Self.waitUntilOnline(d.displayID)
            log.info("no monitor: desktop display \(d.displayID) in place of the stand-in (\(Int(size.width))x\(Int(size.height)))")
        }
        var made: CGVirtualDisplay?
        for serial in Self.gameSerials {
            if let d = try? Self.make(name: "NX Launcher+ Stream", serial: serial, mode) { made = d; break }
            log.error("stream display: macOS refused serial \(serial) (a stuck display of ours has it?)")
        }
        guard let g = made else {
            guard let id = Self.onlineGameDisplay() else { throw StreamError("macOS did not make the stream display") }
            leftover = id
            log.error("stream display: macOS made none; using the stuck one, \(id) \(String(describing: CGDisplayBounds(id)), privacy: .public)")
            return id
        }
        leftover = nil
        game = g
        self.mode = mode
        try await Self.waitUntilOnline(g.displayID)
        Self.park(g.displayID)
        log.info("stream display \(g.displayID): \(mode.width)x\(mode.height) @ \(mode.refresh) Hz, at \(String(describing: CGDisplayBounds(g.displayID)), privacy: .public)")
        return g.displayID
    }

    /// Removes the game display (and the desktop display, which then gives the desktop back to the stand-in). A game
    /// still on the display moves to the main display, in a Space of its own behind the desktop.
    func release() {
        guard game != nil || desktop != nil else { return }
        log.info("stream displays removed")
        game = nil
        mode = nil
        desktop = nil
        leftover = nil
    }

    private static func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &n) == .success else { return [] }
        return Array(ids[0..<Int(n)])
    }

    /// A game display with our identity that macOS has online, though no object of ours owns it.
    private static func onlineGameDisplay() -> CGDirectDisplayID? {
        onlineDisplays().first(where: isStreamDisplay)
    }

    /// One of our stream (game) displays, ours now or left over: not a display to show the library or a game on locally.
    /// The desktop display that stands in for a missing monitor is not one.
    nonisolated static func isStreamDisplay(_ id: CGDirectDisplayID) -> Bool {
        CGDisplayVendorNumber(id) == vendor && CGDisplayModelNumber(id) == product && gameSerials.contains(CGDisplaySerialNumber(id))
    }

    // MARK: the Dock

    /// Brings the Dock back to the main display when it sits on a display of ours (the game display, or one macOS kept
    /// after the app let it go): the pointer is pushed against the main display's bottom edge, as a person moving the
    /// Dock would, then put back where it was. A Dock on a real monitor stays where the user put it.
    func keepDockHome() async {
        guard let dock = Self.dockFrame(), !CGDisplayBounds(CGMainDisplayID()).intersects(dock),
              Self.onlineDisplays().contains(where: { CGDisplayVendorNumber($0) == Self.vendor && CGDisplayBounds($0).intersects(dock) })
        else { return }
        let main = CGDisplayBounds(CGMainDisplayID())
        let saved = CGEvent(source: nil)?.location ?? CGPoint(x: main.midX, y: main.midY)
        let source = CGEventSource(stateID: .hidSystemState)
        let edge = CGPoint(x: main.midX, y: main.maxY - 1)
        CGWarpMouseCursorPosition(edge)
        for _ in 0..<40 {
            let e = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: edge, mouseButton: .left)
            e?.setIntegerValueField(.mouseEventDeltaY, value: 6)
            e?.post(tap: .cghidEventTap)
            try? await Task.sleep(for: .milliseconds(25))
            if let now = Self.dockFrame(), main.intersects(now) { break }
        }
        try? await Task.sleep(for: .milliseconds(300))
        CGWarpMouseCursorPosition(saved)
        let home = Self.dockFrame().map { main.intersects($0) } ?? false
        log.info("the Dock was on the stream display: \(home ? "back on the main display" : "still there", privacy: .public)")
    }

    /// The Dock's own window, which covers the display it is on.
    private static func dockFrame() -> CGRect? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list where (w[kCGWindowOwnerName as String] as? String) == "Dock" && (w[kCGWindowLayer as String] as? Int) == 20 {
            if let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b) { return r }
        }
        return nil
    }

    // MARK: making

    private static func make(name: String, serial: UInt32, _ mode: Mode) throws -> CGVirtualDisplay {
        let d = CGVirtualDisplayDescriptor()
        d.setDispatchQueue(DispatchQueue.main)
        d.name = name
        d.maxPixelsWide = 7680
        d.maxPixelsHigh = 4320
        d.sizeInMillimeters = CGSize(width: 600, height: 340)   // ~27": macOS picks no HiDPI scaling for it
        d.vendorID = vendor     // "NX"
        d.productID = product   // "LP"
        d.serialNum = serial    // the same each time, so macOS keeps the display's arrangement
        d.terminationHandler = { _, _ in log.info("virtual display \(name, privacy: .public) ended") }
        guard let display = CGVirtualDisplay(descriptor: d), display.apply(settings(mode)) else {
            throw StreamError("macOS did not make the stream display")
        }
        return display
    }

    private static func settings(_ mode: Mode) -> CGVirtualDisplaySettings {
        let s = CGVirtualDisplaySettings()
        s.hiDPI = 0
        s.modes = [CGVirtualDisplayMode(width: UInt32(mode.width), height: UInt32(mode.height), refreshRate: Double(mode.refresh))]
        return s
    }

    /// Off the main display's bottom-right corner, touching it at that corner only.
    private static func park(_ id: CGDirectDisplayID) {
        let main = CGDisplayBounds(CGMainDisplayID())
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
        CGConfigureDisplayOrigin(cfg, id, Int32(main.maxX), Int32(main.maxY))
        if CGCompleteDisplayConfiguration(cfg, .forSession) != .success { log.error("stream display \(id) could not be moved aside") }
    }

    // MARK: state

    /// The only display is macOS's stand-in for a missing monitor ("unkn" / "virt").
    static func onlyStandIn() -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        var n: UInt32 = 0
        guard CGGetOnlineDisplayList(8, &ids, &n) == .success, n == 1 else { return false }
        return isStandIn(vendor: CGDisplayVendorNumber(ids[0]), model: CGDisplayModelNumber(ids[0]))
    }

    nonisolated static func isStandIn(vendor: UInt32, model: UInt32) -> Bool { vendor == 0x756E_6B6E && model == 0x7669_7274 }

    private static func waitUntilOnline(_ id: CGDirectDisplayID) async throws {
        for _ in 0..<40 {
            if CGDisplayIsActive(id) != 0 && CGDisplayBounds(id).width > 0 { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw StreamError("The stream display did not come up")
    }

    private static func waitUntilSized(_ id: CGDirectDisplayID, _ mode: Mode) async throws {
        for _ in 0..<40 {
            let b = CGDisplayBounds(id)
            if Int(b.width) == mode.width && Int(b.height) == mode.height { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
