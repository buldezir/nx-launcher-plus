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
        let filter = try await Self.filter(for: target, timeout: timeout)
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
        cfg.showsCursor = false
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
    }

    /// Shows another window or display in the running stream (same size, encoder and client).
    func retarget(_ target: CaptureTarget, timeout: TimeInterval = 20) async throws {
        let filter = try await Self.filter(for: target, timeout: timeout)
        try await stream?.updateContentFilter(filter)
    }

    private static func filter(for target: CaptureTarget, timeout: TimeInterval) async throws -> SCContentFilter {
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
                    return SCContentFilter(desktopIndependentWindow: w)
                }
            case .windowID(let id):
                if let w = content.windows.first(where: { $0.windowID == id }) { return SCContentFilter(desktopIndependentWindow: w) }
            case .display(let id):
                if let d = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first {
                    let me = content.applications.filter { $0.processID == getpid() }
                    return SCContentFilter(display: d, excludingApplications: me, exceptingWindows: [])
                }
            }
            if Date() > deadline { throw StreamError("nothing to capture: the window did not appear") }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    func stop() async {
        guard let s = stream else { return }
        stream = nil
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
