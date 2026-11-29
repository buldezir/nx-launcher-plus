import AppKit

/// Which display the library is on, and moving it to another one (a TV, say) from the controller. Games started from
/// the library open on its display (`GameRunner.preferredDisplay`). The stream's own virtual display is never offered.
@MainActor
enum LauncherDisplay {
    /// The displays a person can look at: all but the stream's game display.
    static var screens: [NSScreen] {
        NSScreen.screens.filter { s in s.displayID.map { !StreamDisplays.isStreamDisplay($0) } ?? false }
    }

    /// The library window's display, while the window shows.
    static var current: NSScreen? {
        guard let w = LibraryWindow.find(), w.isVisible, !w.isMiniaturized else { return nil }
        return w.screen
    }

    /// Where "Move to…" takes the library: the display after its own, round the list. Nil with a single display.
    static var next: NSScreen? {
        let list = screens
        guard list.count > 1 else { return nil }
        let i = list.firstIndex { $0.displayID == current?.displayID } ?? -1
        return list[(i + 1) % list.count]
    }

    /// The display games start on: the library's, when there is more than one to choose from (with one, games open
    /// where they always do).
    static var preferredDisplay: CGDirectDisplayID? {
        guard screens.count > 1, let id = current?.displayID, !StreamDisplays.isStreamDisplay(id) else { return nil }
        return id
    }

    /// A display's name as macOS shows it ("LG TV", "Built-in Retina Display").
    static func name(_ screen: NSScreen) -> String { screen.localizedName }

    /// Moves the library window to `screen`, at the same place relative to the display's visible area; a library in full
    /// screen leaves it, moves, and goes full screen again there.
    static func moveLibrary(to screen: NSScreen) async {
        guard let w = LibraryWindow.find() else { return }
        let wasFullScreen = w.styleMask.contains(.fullScreen)
        if wasFullScreen {
            w.toggleFullScreen(nil)
            for _ in 0..<40 where w.styleMask.contains(.fullScreen) { try? await Task.sleep(for: .milliseconds(50)) }
            try? await Task.sleep(for: .milliseconds(150))   // the exit animation ends a moment after the style changes
        }
        let from = (w.screen ?? NSScreen.screens[0]).visibleFrame
        let to = screen.visibleFrame
        let f = w.frame
        let width = min(to.width, f.width * to.width / from.width)
        let height = min(to.height, f.height * to.height / from.height)
        let x = to.minX + (f.minX - from.minX) / from.width * to.width
        let y = to.minY + (f.minY - from.minY) / from.height * to.height
        let frame = NSRect(x: min(max(x, to.minX), to.maxX - width), y: min(max(y, to.minY), to.maxY - height),
                           width: width, height: height)
        w.setFrame(frame, display: true, animate: false)
        w.makeKeyAndOrderFront(nil)
        log.info("library moved to \(screen.localizedName, privacy: .public)")
        if wasFullScreen {
            try? await Task.sleep(for: .milliseconds(100))
            if !w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
        }
    }
}
