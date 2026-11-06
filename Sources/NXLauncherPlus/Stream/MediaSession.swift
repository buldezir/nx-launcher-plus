import CoreMedia
import CoreVideo
import Foundation

/// One running stream: capture → VideoToolbox / Opus → packetizers → client. Lives from RTSP ANNOUNCE until the
/// client leaves or the app ends.
final class MediaSession: @unchecked Sendable {
    let params: StreamParams
    let launch: LaunchParams
    private let capture: CaptureSource
    private var video: VideoEncoder?
    private var audio: AudioEncoder?
    private let videoOut: VideoPacketizer
    private let audioOut: AudioPacketizer
    private var target: CaptureTarget
    private let sendQueue = DispatchQueue(label: "video.send", qos: .userInteractive)
    private let lock = NSLock()
    private var pendingFrames = 0
    private var waitingForKeyframe = true
    private let router: FrameRouter
    private var repeatTimer: DispatchSourceTimer?
    private(set) var framesSent = 0
    var onFailure: (@Sendable (Error) -> Void)?

    static let fecPercent = 20

    init(params: StreamParams, launch: LaunchParams, target: CaptureTarget, videoEndpoint: UDPEndpoint, audioEndpoint: UDPEndpoint, bitrateCapKbps: Int) throws {
        self.params = params
        self.launch = launch
        self.target = target
        videoOut = VideoPacketizer(endpoint: videoEndpoint, packetSize: params.packetSize, fecPercent: Self.fecPercent, minParity: params.minFecPackets)
        audioOut = AudioPacketizer(endpoint: audioEndpoint, packetDuration: params.audioPacketDuration, key: launch.rikey,
                                   rikeyid: launch.rikeyid, encrypt: params.audioEncrypted)
        let router = FrameRouter()
        self.router = router
        capture = CaptureSource(onVideo: { pb, pts in router.push(pb, pts: pts) },
                                onAudio: { sb in router.audio?.encode(sb) })
        let bitrate = params.encoderBitrate(fecPercent: Self.fecPercent, cap: bitrateCapKbps)
        let out = videoOut
        let video = try VideoEncoder(codec: params.codec, width: params.width, height: params.height, fps: params.fps, bitrateKbps: bitrate) { [weak self] frame in
            self?.enqueue(frame, out: out)
        }
        let audioPacketizer = audioOut
        let audio = try AudioEncoder(frameSize: 48 * params.audioPacketDuration, bitrate: 96_000) { pkt in audioPacketizer.send(opus: pkt) }
        router.video = video
        router.audio = audio
        self.video = video
        self.audio = audio
        capture.onStop = { [weak self] err in if let err { self?.onFailure?(err) } }
        log.info("stream \(params.width)x\(params.height)@\(params.fps) \(params.codec == .hevc ? "HEVC" : "H.264", privacy: .public) \(bitrate) kbps, packet \(params.packetSize), audio \(params.audioPacketDuration) ms enc=\(params.audioEncrypted)")
    }

    func start() async throws {
        try await capture.start(target: target, width: params.width, height: params.height, fps: params.fps)
        // keep the picture flowing while the content is static (desktop): repeat the last frame at ≥ fps/2
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
        let interval = max(1.0 / Double(max(params.fps / 2, 10)), 0.016)
        t.schedule(deadline: .now() + interval, repeating: interval)
        t.setEventHandler { [router] in router.repeatIfIdle(after: interval) }
        t.resume()
        repeatTimer = t
    }

    func stop() async {
        repeatTimer?.cancel(); repeatTimer = nil
        await capture.stop()
        video?.invalidate()
        router.clear()
        lock.withLock { video = nil; audio = nil }
    }

    func requestKeyframe() { video?.requestKeyframe() }

    /// Capture stopped (its window went away): capture `new` instead, keeping the encoder and the client.
    func restartCapture(_ new: CaptureTarget) async throws {
        try await capture.start(target: new, width: params.width, height: params.height, fps: params.fps)
        lock.withLock { target = new }
        video?.requestKeyframe()
    }

    /// Switches the picture (and app audio) to another target without restarting the stream.
    func retarget(_ new: CaptureTarget) async throws {
        guard lock.withLock({ target != new }) else { return }
        try await capture.retarget(new)
        lock.withLock { target = new }
        video?.requestKeyframe()
    }

    func clientReady() {
        lock.withLock { waitingForKeyframe = true }
        video?.requestKeyframe()
    }

    private func enqueue(_ f: VideoEncoder.Frame, out: VideoPacketizer) {
        let drop = lock.withLock { () -> Bool in
            if waitingForKeyframe && !f.isKeyframe { return true }
            if pendingFrames > 3 && !f.isKeyframe { waitingForKeyframe = true; return true }   // network can't keep up
            waitingForKeyframe = false
            pendingFrames += 1
            return false
        }
        if drop { video?.requestKeyframe(); return }
        sendQueue.async { [weak self] in
            let sent = out.send(frame: f.data, keyframe: f.isKeyframe, captureTime: f.captureTime)
            guard let self else { return }
            self.lock.withLock {
                self.pendingFrames -= 1
                if sent { self.framesSent += 1 } else { self.waitingForKeyframe = true }
            }
        }
    }
}

/// Hands captured frames to the encoders and remembers the newest picture: ScreenCaptureKit only delivers frames
/// when something changes, so a static screen is re-encoded at a low rate to keep the client's decoder fed.
final class FrameRouter: @unchecked Sendable {
    private let lock = NSLock()
    weak var video: VideoEncoder?
    var audio: AudioEncoder?
    private var last: CVPixelBuffer?
    private var lastPTS = CMTime.zero
    private var lastAt: UInt64 = 0

    func push(_ pb: CVPixelBuffer, pts: CMTime) {
        lock.withLock { last = pb; lastPTS = pts; lastAt = DispatchTime.now().uptimeNanoseconds }
        video?.encode(pb, pts: pts)
    }

    func repeatIfIdle(after interval: Double) {
        let item = lock.withLock { () -> (CVPixelBuffer, CMTime)? in
            let now = DispatchTime.now().uptimeNanoseconds
            guard let last, now > lastAt, Double(now - lastAt) / 1e9 >= interval else { return nil }
            let pts = CMTimeAdd(lastPTS, CMTime(value: CMTimeValue(now - lastAt), timescale: 1_000_000_000))
            lastPTS = pts; lastAt = now
            return (last, pts)
        }
        if let (pb, pts) = item { video?.encode(pb, pts: pts) }
    }

    func clear() { lock.withLock { last = nil; audio = nil } }
}
