import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// What a stream shows: one game's window (by the host process), one specific window, or a whole display.
enum CaptureTarget: Sendable, Equatable {
    case window(pid: pid_t)
    case windowID(CGWindowID)
    case display(CGDirectDisplayID)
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

    struct WindowState: Equatable { var size: CGSize; var onScreen: Bool }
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
        watch(window)
    }

    /// Shows another window or display in the running stream (same size, encoder and client).
    func retarget(_ target: CaptureTarget, timeout: TimeInterval = 20) async throws {
        let (filter, window) = try await Self.filter(for: target, timeout: timeout)
        try await stream?.updateContentFilter(filter)
        if let cfg = config, cfg.showsCursor != Self.showsCursor(target) {
            cfg.showsCursor = Self.showsCursor(target)
            try await stream?.updateConfiguration(cfg)
        }
        watch(window)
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
    private func watch(_ window: SCWindow?) {
        watcher?.cancel()
        lock.withLock { watched = window.map { ($0.windowID, WindowState(size: $0.frame.size, onScreen: $0.isOnScreen)) } }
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
        guard let (id, was) = lock.withLock({ watched }), let now = Self.windowState(id), now != was else { return }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false),
              let w = content.windows.first(where: { $0.windowID == id }) else { return }
        // the window may still be moving (a full-screen transition): wait until the window server agrees
        guard WindowState(size: w.frame.size, onScreen: w.isOnScreen) == now else { return }
        do {
            try await stream?.updateContentFilter(Self.gameFilter(w, content))
            lock.withLock { if watched?.id == id { watched = (id, now) } }
            log.info("capture: window \(Int(now.size.width))x\(Int(now.size.height)) \(now.onScreen ? "on screen" : "hidden", privacy: .public) (was \(Int(was.size.width))x\(Int(was.size.height)) \(was.onScreen ? "on screen" : "hidden", privacy: .public))")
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

    /// A window's current size and visibility from the window server (cheap, unlike SCShareableContent).
    private static func windowState(_ id: CGWindowID) -> WindowState? {
        guard let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
        return WindowState(size: rect.size, onScreen: (info[kCGWindowIsOnscreen as String] as? Bool) ?? false)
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
                let windows = content.windows.filter {
                    $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.frame.width > 200 && $0.frame.height > 150
                }
                if let w = windows.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
                    return (gameFilter(w, content), w)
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
