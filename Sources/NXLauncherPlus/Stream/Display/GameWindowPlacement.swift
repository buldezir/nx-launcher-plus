import AppKit
import ApplicationServices

/// Puts a game's window on the stream display through Accessibility, for games that cannot be told where to open
/// (MacNativeGames builds open centred on the main display). The window fills the display below its menu bar as a plain
/// window, and the capture leaves its title bar out (`CaptureTarget.screen`). Full screen is not used: asked for through
/// Accessibility on a window that never had the keyboard, it once left the game in a full-screen Space macOS never
/// showed, out of reach of Accessibility too (Tears of the Kingdom, 2026-11-25).
@MainActor
enum GameWindowPlacement {
    /// A standard window's title bar, as AppKit draws it on this macOS (32 points on macOS 26).
    static var titleBar: CGFloat {
        let content = NSRect(x: 0, y: 0, width: 100, height: 100)
        return NSWindow.frameRect(forContentRect: content, styleMask: [.titled, .closable, .miniaturizable, .resizable]).height - 100
    }

    /// The menu bar at the top of a display (0 when it hides itself), measured on the main one.
    static func menuBar(on display: CGDirectDisplayID? = nil) -> CGFloat {
        let screen = display.flatMap { id in NSScreen.screens.first { $0.displayID == id } } ?? NSScreen.screens.first
        guard let screen else { return 0 }
        return max(0, screen.frame.maxY - screen.visibleFrame.maxY)
    }

    /// The display size whose space below the menu bar holds a window with content of `width`×`height`.
    static func displaySize(forContent width: Int, _ height: Int) -> (width: Int, height: Int) {
        (width, height + Int((menuBar() + titleBar).rounded(.up)))
    }

    /// Moves the game's window onto `display` and has it fill the space below the menu bar. Waits a few seconds for the
    /// window to take it (a game busy starting answers late). A game may keep its own shape (Ocarina of Time fits its
    /// aspect ratio into the display's visible area): the window counts as placed once it is on the display, at the
    /// size it settled on; the capture follows its frame.
    static func fill(pid: pid_t, display: CGDirectDisplayID) async throws {
        guard AXIsProcessTrusted() else { throw StreamError("Allow Accessibility so games can be put on the stream display") }
        let b = CGDisplayBounds(display)
        let top = menuBar(on: display)
        var origin = CGPoint(x: b.minX, y: b.minY + top)
        var size = CGSize(width: b.width, height: b.height - top)
        for _ in 0..<30 {
            if let w = standardWindow(pid) {
                if let v = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
                if let v = AXValueCreate(.cgSize, &size) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v) }
                try await Task.sleep(for: .milliseconds(300))
                if let f = windowFrame(pid), b.contains(CGPoint(x: f.midX, y: f.midY)) {
                    // a game that keeps its shape resizes once more after the move: let it settle
                    try await Task.sleep(for: .milliseconds(300))
                    let settled = windowFrame(pid) ?? f
                    let exact = abs(settled.width - size.width) < 2 && abs(settled.height - size.height) < 2
                    log.info("game window placed on stream display \(display): \(String(describing: settled), privacy: .public)\(exact ? "" : " (the game's own size)", privacy: .public)")
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw StreamError("The game's window could not be moved to the stream display")
    }

    /// Moves the game's window onto `display`, centred in its visible area at its own size (smaller if it does not fit),
    /// for a game played on the Mac on the library's display. Before full screen: a full-screen window cannot be moved.
    /// Tries for a few seconds while the window settles; false without Accessibility or when the game refuses.
    static func move(pid: pid_t, to display: CGDirectDisplayID) async -> Bool {
        guard AXIsProcessTrusted(), let screen = NSScreen.screens.first(where: { $0.displayID == display }),
              let primary = NSScreen.screens.first else { return false }
        let visible = screen.visibleFrame
        for _ in 0..<15 {
            if isOn(display, pid: pid) { return true }
            if let w = standardWindow(pid), let f = windowFrame(pid) {
                var size = CGSize(width: min(f.width, visible.width), height: min(f.height, visible.height))
                // Accessibility counts from the top-left of the main display, AppKit from its bottom-left
                var origin = CGPoint(x: visible.midX - size.width / 2,
                                     y: primary.frame.maxY - visible.midY - size.height / 2)
                if let v = AXValueCreate(.cgPoint, &origin) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v) }
                if size != f.size, let v = AXValueCreate(.cgSize, &size) {
                    AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v)
                }
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return isOn(display, pid: pid)
    }

    /// Brings the game's window in front of the other windows without making the game the active app.
    static func raise(pid: pid_t) {
        guard AXIsProcessTrusted(), let w = standardWindow(pid) else { return }
        AXUIElementPerformAction(w, kAXRaiseAction as CFString)
    }

    /// Puts the game's window in full screen, for MacNativeGames builds, which always open in a window. Only for a
    /// game in front: full screen asked for on a window that never had the keyboard once left the game in a Space
    /// macOS never showed (see above). Tries for a few seconds, while the window settles; false without Accessibility.
    static func enterFullScreen(pid: pid_t) async -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let attribute = "AXFullScreen" as CFString
        for _ in 0..<12 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, let w = standardWindow(pid) {
                var value: CFTypeRef?
                if AXUIElementCopyAttributeValue(w, attribute, &value) == .success, (value as? Bool) == true { return true }
                AXUIElementSetAttributeValue(w, attribute, kCFBooleanTrue)
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    /// Whether the game's window shows: on the current Space of its display, not on one behind another app's full
    /// screen.
    static func isOnScreen(pid: pid_t) -> Bool { windowFrame(pid, onScreenOnly: true) != nil }

    /// Whether the game's window is on `display`.
    static func isOn(_ display: CGDirectDisplayID, pid: pid_t) -> Bool {
        guard let f = windowFrame(pid) else { return false }
        return CGDisplayBounds(display).contains(CGPoint(x: f.midX, y: f.midY))
    }

    private static func standardWindow(_ pid: pid_t) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        return windows.first { w in
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(w, kAXSubroleAttribute as CFString, &role)
            return (role as? String) == (kAXStandardWindowSubrole as String)
        }
    }

    /// The game's largest normal window, from the window server.
    static func windowFrame(_ pid: pid_t, onScreenOnly: Bool = false) -> CGRect? {
        let list = CGWindowListCopyWindowInfo([onScreenOnly ? .optionOnScreenOnly : .optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { w -> CGRect? in
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid, (w[kCGWindowLayer as String] as? Int) == 0,
                  let d = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: d),
                  r.width > 200, r.height > 150 else { return nil }
            return r
        }.max { $0.width * $0.height < $1.width * $1.height }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }
}
