import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// What a stream shows: one game's window (by the host process), one specific window, a whole display, or a game alone
/// on a stream display.
enum CaptureTarget: Sendable, Equatable {
    case window(pid: pid_t)
    case windowID(CGWindowID)
    case display(CGDirectDisplayID)
    /// The display showing only the game's windows, cut to its window less its title bar (`titleBar` points).
    case screen(CGDirectDisplayID, pid: pid_t, titleBar: CGFloat)
}

/// ScreenCaptureKit capture of a window or display, scaled to the client's size, with that app's audio.
final class CaptureSource: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    typealias VideoHandler = @Sendable (CVPixelBuffer, CMTime) -> Void
    typealias AudioHandler = @Sendable (CMSampleBuffer) -> Void

    private var stream: SCStream?
    private var config: SCStreamConfiguration?
    private let lock = NSLock()
    /// The captured window and the state its filter was made for (nil while capturing a display).
    private var watched: (id: CGWindowID, state: WindowState)?
    private var target: CaptureTarget?
    /// What a configuration shows when it is not cut to a part of the display.
    private static let wholeSource = SCStreamConfiguration().sourceRect

    struct WindowState: Equatable { var frame: CGRect; var onScreen: Bool }
    private var watcher: Task<Void, Never>?
    private let videoQueue = DispatchQueue(label: "capture.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "capture.audio", qos: .userInteractive)
    private let onVideo: VideoHandler
    private let onAudio: AudioHandler
    var onStop: (@Sendable (Error?) -> Void)?

    init(onVideo: @escaping VideoHandler, onAudio: @escaping AudioHandler) {
        self.onVideo = onVideo
        self.onAudio = onAudio
    }

    /// Waits up to `timeout` for the target (a game window appears a moment after its process starts).
    func start(target: CaptureTarget, width: Int, height: Int, fps: Int, timeout: TimeInterval = 20) async throws {
        let (filter, window) = try await Self.filter(for: target, timeout: timeout)
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(fps, 1)))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.colorSpaceName = CGColorSpace.itur_709
        cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        cfg.scalesToFit = true
        cfg.preservesAspectRatio = true
        cfg.backgroundColor = .black
        cfg.showsCursor = Self.showsCursor(target)
        cfg.sourceRect = Self.sourceRect(target, window: window?.frame) ?? Self.wholeSource
        cfg.queueDepth = 4
        cfg.capturesAudio = true
        cfg.sampleRate = 48000
        cfg.channelCount = 2
        cfg.excludesCurrentProcessAudio = true
        cfg.captureResolution = .best

        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try await s.startCapture()
        stream = s
        config = cfg
        watch(window, for: target)
    }

    /// Shows another window or display in the running stream (same size, encoder and client).
    func retarget(_ target: CaptureTarget, timeout: TimeInterval = 20) async throws {
        let (filter, window) = try await Self.filter(for: target, timeout: timeout)
        try await stream?.updateContentFilter(filter)
        let source = Self.sourceRect(target, window: window?.frame) ?? Self.wholeSource
        if let cfg = config, cfg.showsCursor != Self.showsCursor(target) || cfg.sourceRect != source {
            cfg.showsCursor = Self.showsCursor(target)
            cfg.sourceRect = source
            try await stream?.updateConfiguration(cfg)
        }
        watch(window, for: target)
    }

    /// The part of a stream display a `.screen` target shows, in the display's points (origin top left): the game's
    /// window on it, less the title bar of a window that does not fill the display. Nil: the whole content.
    static func sourceRect(_ target: CaptureTarget, window: CGRect?) -> CGRect? {
        guard case .screen(let id, _, let titleBar) = target, let window else { return nil }
        return sourceRect(window: window, display: CGDisplayBounds(id), titleBar: titleBar)
    }

    static func sourceRect(window: CGRect, display: CGRect, titleBar: CGFloat) -> CGRect? {
        var r = window.intersection(display)
        guard !r.isNull, r.width > 1, r.height > 1 else { return nil }
        let fills = abs(r.width - display.width) < 1 && abs(r.height - display.height) < 1
        if titleBar > 0, !fills, r.height > titleBar {
            r.origin.y += titleBar
            r.size.height -= titleBar
        }
        return r.offsetBy(dx: -display.minX, dy: -display.minY)
    }

    /// The desktop shows the pointer, which the client's mouse moves. Games and the launcher draw their own (or none), and
    /// the Mac's arrow would sit on top of their picture.
    static func showsCursor(_ target: CaptureTarget) -> Bool {
        if case .display = target { return true }
        return false
    }

    /// A game's window changes size after the filter is made (it opens as a window, then goes full screen), and the
    /// filter has to change with it (`gameFilter`). So the window's size is checked a few times a second, and a new
    /// filter is made when it changes.
    private func watch(_ window: SCWindow?, for target: CaptureTarget) {
        watcher?.cancel()
        lock.withLock {
            self.target = target
            watched = window.map { ($0.windowID, WindowState(frame: $0.frame, onScreen: $0.isOnScreen)) }
        }
        guard window != nil else { watcher = nil; return }
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, !Task.isCancelled else { return }
                await self.refreshIfResized()
            }
        }
    }

    private func refreshIfResized() async {
        guard let (id, was) = lock.withLock({ watched }), let target = lock.withLock({ self.target }) else { return }
        // a game on a stream display that replaced its window: the filter takes the new one
        if case .screen = target, Self.windowState(id) == nil {
            guard let (filter, w) = try? await Self.filter(for: target, timeout: 2) else { return }
            do {
                try await stream?.updateContentFilter(filter)
                if let cfg = config {
                    cfg.sourceRect = Self.sourceRect(target, window: w?.frame) ?? Self.wholeSource
                    try await stream?.updateConfiguration(cfg)
                }
                lock.withLock { watched = w.map { ($0.windowID, WindowState(frame: $0.frame, onScreen: $0.isOnScreen)) } }
                log.info("capture: followed the game to window \(w?.windowID ?? 0) on the stream display")
            } catch {
                log.error("capture: cannot follow the game's new window: \(error.localizedDescription, privacy: .public)")
            }
            return
        }
        guard let now = Self.windowState(id), now != was else { return }
        // on a stream display the filter stays (the display with the game's windows): only the part shown follows
        if case .screen = target {
            guard let cfg = config, let source = Self.sourceRect(target, window: now.frame) else { return }
            do {
                if cfg.sourceRect != source {
                    cfg.sourceRect = source
                    try await stream?.updateConfiguration(cfg)
                }
                lock.withLock { if watched?.id == id { watched = (id, now) } }
                log.info("capture: stream display shows \(String(describing: source), privacy: .public)")
            } catch {
                log.error("capture: cannot follow the window: \(error.localizedDescription, privacy: .public)")
            }
            return
        }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false),
              let w = content.windows.first(where: { $0.windowID == id }) else { return }
        // the window may still be moving (a full-screen transition): wait until the window server agrees
        guard WindowState(frame: w.frame, onScreen: w.isOnScreen) == now else { return }
        do {
            try await stream?.updateContentFilter(Self.gameFilter(w, content))
            lock.withLock { if watched?.id == id { watched = (id, now) } }
            log.info("capture: window \(Int(now.frame.width))x\(Int(now.frame.height)) \(now.onScreen ? "on screen" : "hidden", privacy: .public) (was \(Int(was.frame.width))x\(Int(was.frame.height)) \(was.onScreen ? "on screen" : "hidden", privacy: .public))")
        } catch {
            log.error("capture: cannot follow the window: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// A game's window, or, while it fills a display it is shown on (full screen, in front), that display showing only
    /// the game's windows. A window filter on a full-screen game window comes out about 5% too small, pushed to the
    /// bottom left with black bands on top and right (macOS 26, Breath of the Wild at 1920×1080: the same with
    /// scalesToFit off), while the display shows it whole. A display shows nothing of a game whose full-screen Space is
    /// not the current one, so the window filter stays for that case.
    private static func gameFilter(_ w: SCWindow, _ content: SCShareableContent) -> SCContentFilter {
        func same(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1 && abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1
        }
        if w.isOnScreen, let app = w.owningApplication, let d = content.displays.first(where: { same($0.frame, w.frame) }) {
            log.info("capture: full-screen window \(w.windowID) through display \(d.displayID)")
            return SCContentFilter(display: d, including: [app], exceptingWindows: [])
        }
        log.info("capture: window \(w.windowID) \(Int(w.frame.width))x\(Int(w.frame.height)) \(w.isOnScreen ? "on screen" : "hidden", privacy: .public)")
        return SCContentFilter(desktopIndependentWindow: w)
    }

    /// A window's current frame and visibility from the window server (cheap, unlike SCShareableContent).
    private static func windowState(_ id: CGWindowID) -> WindowState? {
        guard let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
        return WindowState(frame: rect, onScreen: (info[kCGWindowIsOnscreen as String] as? Bool) ?? false)
    }

    private static func filter(for target: CaptureTarget, timeout: TimeInterval) async throws -> (SCContentFilter, SCWindow?) {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            // a specific window may sit on another Space (the launcher in full screen): look beyond the visible ones
            var onScreenOnly = true
            if case .windowID = target { onScreenOnly = false }
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: onScreenOnly)
            switch target {
            case .window(let pid):
                if let w = gameWindow(pid, content) { return (gameFilter(w, content), w) }
            case .screen(let id, let pid, _):
                let bounds = CGDisplayBounds(id)
                if let d = content.displays.first(where: { $0.displayID == id }),
                   let app = content.applications.first(where: { $0.processID == pid }),
                   let w = gameWindow(pid, content, on: bounds) {
                    log.info("capture: \(app.applicationName, privacy: .public) on stream display \(id), window \(w.windowID) \(String(describing: w.frame), privacy: .public)")
                    // all the game's windows, its dialogs too; the cut leaves the title bar and the menu bar out
                    return (SCContentFilter(display: d, including: [app], exceptingWindows: []), w)
                }
            case .windowID(let id):
                if let w = content.windows.first(where: { $0.windowID == id }) { return (SCContentFilter(desktopIndependentWindow: w), w) }
            case .display(let id):
                if let d = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first {
                    let me = content.applications.filter { $0.processID == getpid() }
                    return (SCContentFilter(display: d, excludingApplications: me, exceptingWindows: []), nil)
                }
            }
            if Date() > deadline { throw StreamError("nothing to capture: the window did not appear") }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// The game's largest normal window (on `display`, when given).
    private static func gameWindow(_ pid: pid_t, _ content: SCShareableContent, on display: CGRect? = nil) -> SCWindow? {
        content.windows.filter { w in
            w.owningApplication?.processID == pid && w.windowLayer == 0 && w.frame.width > 200 && w.frame.height > 150
                && (display.map { w.frame.intersects($0) } ?? true)
        }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    func stop() async {
        watcher?.cancel(); watcher = nil
        guard let s = stream else { return }
        stream = nil
        config = nil
        try? await s.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            guard sb.isValid,
                  let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let statusRaw = attachments.first?[.status] as? Int,
                  SCFrameStatus(rawValue: statusRaw) == .complete,
                  let pb = sb.imageBuffer else { return }
            onVideo(pb, sb.presentationTimeStamp)
        case .audio:
            onAudio(sb)
        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStop?(error)
    }
}
