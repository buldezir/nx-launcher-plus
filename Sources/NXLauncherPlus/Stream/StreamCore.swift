import CoreGraphics
import Foundation

/// What the UI side provides to the stream engine.
struct StreamHooks: Sendable {
    var hostName: @Sendable () -> String
    var hevcAllowed: @Sendable () -> Bool
    var bitrateCap: @Sendable () -> Int
    var apps: @Sendable () async -> [StreamApp]
    var boxArt: @Sendable (StreamApp) async -> Data?
    /// Shows the PIN prompt; nil when the operator cancels.
    var requestPIN: @Sendable (_ device: String, _ address: String, _ session: PairingSession) async -> (pin: String, name: String)?
    /// Starts (or reuses) the app and returns what to capture and where input goes.
    var startApp: @Sendable (StreamApp, LaunchParams) async throws -> (CaptureTarget, InputSink)
    var quitApp: @Sendable (StreamApp) async -> Void
    /// Capture lost its window (a game started from the streamed launcher quit): where to go instead, or nil to end.
    var captureLost: @Sendable () async -> (CaptureTarget, InputSink)?
    var changed: @Sendable (StreamEvent) -> Void
}

enum StreamEvent: Sendable {
    case paired(PairedClient), pairingFailed(String), unpaired(String)
    case appStarted(String), appEnded
    case streaming(app: String, client: String, params: StreamParams), streamEnded
    case controllers([ControllerInfo])
    case error(String)
}

/// The GameStream host engine: HTTP(S) + pairing, RTSP, ENet control, UDP media. One client stream at a time.
final class StreamCore: @unchecked Sendable {
    let identity: ServerIdentity
    let paired = PairedClientStore()
    let hooks: StreamHooks
    private var nvhttp: NvHTTP?
    private var rtsp: RTSPServer?
    private let control = ControlServer()
    private var videoUDP: UDPEndpoint?
    private var audioUDP: UDPEndpoint?

    private let lock = NSLock()
    private var _currentApp: StreamApp?
    private var sink: InputSink?
    private var target: CaptureTarget?
    private var launch: LaunchParams?
    private var media: MediaSession?
    private var clientName = ""
    private var controllers: [Int: ControllerInfo] = [:]
    private var motionSeen = Set<Int>()
    private var motionLogged: [String: (count: Int, at: Date)] = [:]
    private let sessionID = String(format: "%08X", UInt32.random(in: 1...UInt32.max))

    var hostName: String { hooks.hostName() }
    var hevcAllowed: Bool { hooks.hevcAllowed() }
    var currentApp: StreamApp? { lock.withLock { _currentApp } }

    init(identity: ServerIdentity, hooks: StreamHooks) {
        self.identity = identity
        self.hooks = hooks
    }

    func start() throws {
        let v = try UDPEndpoint(port: 47998, trafficClass: 0xA0)
        let a = try UDPEndpoint(port: 48000, trafficClass: 0xB8)
        videoUDP = v; audioUDP = a
        v.onPeer = { [weak self] in self?.lock.withLock { self?.media }?.clientReady() }
        control.onMessage = { [weak self] t, p in self?.controlMessage(t, p) }
        control.onDisconnected = { [weak self] _ in self?.endStream(terminate: false) }
        try control.start()
        let r = RTSPServer { [unowned self] in self.rtspRequest($0) }
        try r.start()
        rtsp = r
        let h = NvHTTP(core: self)
        try h.start(bonjourName: hostName)
        nvhttp = h
        log.info("stream host up: \(self.hostName, privacy: .public) \(NetInfo.ipv4Addresses().joined(separator: ", "), privacy: .public)")
    }

    func stop() {
        endStream(terminate: true)
        nvhttp?.stop(); nvhttp = nil
        rtsp?.stop(); rtsp = nil
        usleep(300_000)   // let the termination message out
        control.stop()
        videoUDP?.shutdown(); audioUDP?.shutdown()
        videoUDP = nil; audioUDP = nil
    }

    // MARK: called by NvHTTP

    func apps() async -> [StreamApp] { await hooks.apps() }

    func boxArt(appID: Int32) async -> Data? {
        guard let app = await apps().first(where: { $0.id == appID }) else { return nil }
        return await hooks.boxArt(app)
    }

    func requestPIN(deviceName: String, address: String, session: PairingSession) async -> (pin: String, name: String)? {
        await hooks.requestPIN(deviceName, address, session)
    }

    func addPaired(name: String, pem: String, der: Data) {
        let c = PairedClient(fingerprint: StreamCrypto.sha256(der).hex, name: name, certPEM: pem, pairedAt: Date())
        paired.add(c)
        log.info("paired \(name, privacy: .public)")
        hooks.changed(.paired(c))
    }

    func pairingFailed(deviceName: String) { hooks.changed(.pairingFailed(deviceName)) }

    func unpair(fingerprint: String) {
        paired.remove(fingerprint: fingerprint)
        hooks.changed(.unpaired(fingerprint))
    }

    func launch(app: StreamApp, params: LaunchParams, client: PairedClient) async throws {
        if currentApp?.id != app.id {
            let (t, s) = try await hooks.startApp(app, params)
            lock.withLock { _currentApp = app; target = t; sink = s }
            hooks.changed(.appStarted(app.title))
        }
        prepare(params, client: client)
    }

    func resume(params: LaunchParams, client: PairedClient) async throws {
        guard let app = currentApp else { throw StreamError("No running app to resume") }
        // a game may have been restarted meanwhile: refresh where to capture
        let (t, s) = try await hooks.startApp(app, params)
        lock.withLock { target = t; sink = s }
        prepare(params, client: client)
    }

    /// Within the running app's session, show another target and send input elsewhere (the launcher starting a game,
    /// or returning to the launcher). A stream in progress switches its picture in place.
    func switchTarget(_ t: CaptureTarget, sink s: InputSink) async {
        let (old, m) = lock.withLock { () -> (InputSink?, MediaSession?) in
            let old = sink
            target = t; sink = s
            return (old, media)
        }
        old?.reset()
        guard let m else { return }
        do { try await m.retarget(t) } catch {
            log.error("switching the stream failed: \(error.localizedDescription, privacy: .public)")
            hooks.changed(.error("Switching the stream failed: \(error.localizedDescription)"))
        }
    }

    /// /cancel: end the stream and quit the app.
    func cancelApp() async {
        guard let app = currentApp else { return }
        log.info("client quit \(app.title, privacy: .public)")
        endStream(terminate: true)
        lock.withLock { sink?.reset(); _currentApp = nil; sink = nil; target = nil }
        await hooks.quitApp(app)
        hooks.changed(.appEnded)
    }

    /// The app went away on its own (game quit).
    func appExited() {
        guard currentApp != nil else { return }
        endStream(terminate: true)
        lock.withLock { _currentApp = nil; sink = nil; target = nil }
        hooks.changed(.appEnded)
    }

    /// Operator ended the stream from the Mac (the app keeps running).
    func endStreamFromHost() { endStream(terminate: true) }

    private func prepare(_ params: LaunchParams, client: PairedClient) {
        endStream(terminate: true)
        lock.withLock { launch = params; clientName = client.name }
        videoUDP?.expect(pingPayload: params.pingPayload, legacyIP: params.clientAddress)
        audioUDP?.expect(pingPayload: params.pingPayload, legacyIP: params.clientAddress)
        control.expect(.init(cipher: ControlCipher(rikey: params.rikey), connectData: params.connectData,
                             clientIP: params.clientAddress, matchByIP: false))
    }

    private func endStream(terminate: Bool) {
        let m = lock.withLock { () -> MediaSession? in let m = media; media = nil; return m }
        guard let m else { return }
        if terminate { control.terminate() }
        lock.withLock { sink }?.reset()
        lock.withLock { controllers.removeAll(); motionSeen.removeAll(); motionLogged.removeAll() }
        hooks.changed(.controllers([]))
        videoUDP?.reset(); audioUDP?.reset()
        Task { await m.stop() }
        log.info("stream ended (\(m.framesSent) frames)")
        hooks.changed(.streamEnded)
    }

    // MARK: control stream

    private func controlMessage(_ type: UInt16, _ payload: Data) {
        switch type {
        case ControlServer.MessageType.requestIDR, ControlServer.MessageType.invalidateRefs:
            lock.withLock { media }?.requestKeyframe()
        case ControlServer.MessageType.inputData:
            guard let input = InputParser.parse(payload) else { return }
            trackControllers(input)
            lock.withLock { sink }?.handle(input)
        default:
            break
        }
    }

    /// Which controllers the client has, from arrival events (type, features) and the active mask of pad states.
    private func trackControllers(_ input: RemoteInput) {
        let changed = lock.withLock { () -> [ControllerInfo]? in
            let before = controllers
            switch input {
            case .gamepadArrival(var info):
                info.battery = controllers[info.index]?.battery
                controllers[info.index] = info
            case .battery(let index, let battery):
                guard index >= 0, index < 16 else { return nil }
                if controllers[index] == nil { controllers[index] = .unannounced(index) }
                controllers[index]?.battery = battery
            case .gamepad(let s):
                if controllers[s.index] == nil, s.activeMask & (1 << s.index) != 0 { controllers[s.index] = .unannounced(s.index) }
                for i in controllers.keys where s.activeMask & (1 << i) == 0 { controllers[i] = nil }
            default:
                return nil
            }
            return controllers == before ? nil : controllers.values.sorted { $0.index < $1.index }
        }
        if case .gamepadArrival(let info) = input { requestMotion(info) }
        if case .motion(let i, let sensor, let x, let y, let z) = input {
            if lock.withLock({ motionSeen.insert(i).inserted }) { log.info("controller \(i + 1): motion arriving") }
            // the first few raw samples, a second apart: which way gravity points tells how the client lays out its axes
            let key = "\(i)-\(sensor.rawValue)"
            let due = lock.withLock { () -> Bool in
                let l = motionLogged[key] ?? (0, .distantPast)
                guard l.count < 8, Date().timeIntervalSince(l.at) >= 1 else { return false }
                motionLogged[key] = (l.count + 1, Date()); return true
            }
            if due {
                log.info("controller \(i + 1) \(sensor == .gyro ? "gyro °/s" : "accel m/s²", privacy: .public): \(String(format: "%+.2f %+.2f %+.2f", x, y, z), privacy: .public)")
            }
        }
        if let changed {
            for c in changed { log.info("controller \(c.index + 1): \(c.kindName, privacy: .public) \(c.featureSummary, privacy: .public)") }
            hooks.changed(.controllers(changed))
        }
    }

    /// Motion samples a second asked of each sensor: enough for gyro aiming in a game that reads at 60 fps.
    static let motionRate: UInt16 = 120

    /// A controller with motion sensors sends them only when asked. Games read them (gyro aiming, motion puzzles);
    /// the launcher and the desktop ignore them.
    private func requestMotion(_ info: ControllerInfo) {
        let c = UInt16(info.index)
        if info.capabilities.contains(.gyro) || info.capabilities.contains(.accelerometer) {
            log.info("controller \(info.index + 1): asking for motion at \(Self.motionRate) Hz")
        }
        if info.capabilities.contains(.accelerometer) {
            control.setMotionEvent(controller: c, sensor: MotionSensor.accelerometer.rawValue, rate: Self.motionRate)
        }
        if info.capabilities.contains(.gyro) {
            control.setMotionEvent(controller: c, sensor: MotionSensor.gyro.rawValue, rate: Self.motionRate)
        }
    }

    // MARK: RTSP

    private func rtspRequest(_ r: RTSPRequest) -> RTSPResponse {
        guard let launch = lock.withLock({ launch }) else { return RTSPResponse(status: 503, reason: "Service Unavailable") }
        switch r.method {
        case "OPTIONS", "PLAY":
            return RTSPResponse()
        case "DESCRIBE":
            // 1: touch / pen events; 2: controller touchpad events, and with them controller motion (clients send motion
            // only to a host that announces this flag, moonlight-common-c LiSendControllerMotionEvent)
            var body = "a=x-ss-general.featureFlags:3\n"
            body += "a=x-ss-general.encryptionSupported:1\n"      // control stream V2 only (plaintext video)
            body += "a=x-ss-general.encryptionRequested:1\n"
            if hevcAllowed { body += "sprop-parameter-sets=AAAAAU\n" }
            body += "a=fmtp:97 surround-params=21101\n"
            return RTSPResponse(body: body)
        case "SETUP":
            let kind = r.target.split(separator: "=").dropFirst().first?.split(separator: "/").first.map(String.init) ?? ""
            var h: [(String, String)] = [("Session", "\(sessionID);timeout = 90")]
            switch kind {
            case "audio": h += [("Transport", "server_port=48000"), ("X-SS-Ping-Payload", launch.pingPayload)]
            case "video": h += [("Transport", "server_port=47998"), ("X-SS-Ping-Payload", launch.pingPayload)]
            case "control": h += [("Transport", "server_port=\(ControlServer.port)"), ("X-SS-Connect-Data", "\(launch.connectData)")]
            default: return .notFound()
            }
            return RTSPResponse(headers: h)
        case "ANNOUNCE":
            let p = Self.parseSDP(r.body, hevcAllowed: hevcAllowed)
            guard p.width > 0, p.height > 0, p.fps > 0 else { return .bad() }
            startMedia(p, launch: launch)
            return RTSPResponse()
        default:
            return .notFound()
        }
    }

    private func startMedia(_ p: StreamParams, launch: LaunchParams) {
        guard let target = lock.withLock({ target }), let v = videoUDP, let a = audioUDP else { return }
        do {
            let m = try MediaSession(params: p, launch: launch, target: target, videoEndpoint: v, audioEndpoint: a, bitrateCapKbps: hooks.bitrateCap())
            m.onFailure = { [weak self] e in
                guard let self else { return }
                log.error("capture stopped: \(e.localizedDescription, privacy: .public)")
                Task {
                    if let (t, sink) = await self.hooks.captureLost(), self.lock.withLock({ self.media === m }) {
                        let old = self.lock.withLock { () -> InputSink? in let o = self.sink; self.target = t; self.sink = sink; return o }
                        old?.reset()
                        do { try await m.restartCapture(t); log.info("capture moved after its window went away"); return } catch {
                            log.error("capture restart failed: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                    self.hooks.changed(.error("Capture stopped: \(e.localizedDescription)"))
                    self.endStream(terminate: true)
                }
            }
            lock.withLock { media = m }
            let app = currentApp?.title ?? "", client = lock.withLock { clientName }
            Task {
                do {
                    try await m.start()
                    if v.hasPeer { m.clientReady() }
                    self.hooks.changed(.streaming(app: app, client: client, params: p))
                } catch {
                    log.error("capture failed: \(error.localizedDescription, privacy: .public)")
                    self.hooks.changed(.error(error.localizedDescription))
                    self.endStream(terminate: true)
                }
            }
        } catch {
            log.error("stream setup failed: \(error.localizedDescription, privacy: .public)")
            hooks.changed(.error(error.localizedDescription))
        }
    }

    static func parseSDP(_ sdp: String, hevcAllowed: Bool) -> StreamParams {
        var a: [String: String] = [:]
        for line in sdp.components(separatedBy: CharacterSet(charactersIn: "\r\n")) where line.hasPrefix("a=") {
            let body = line.dropFirst(2)
            guard let colon = body.firstIndex(of: ":") else { continue }
            let name = String(body[..<colon])
            if a[name] == nil { a[name] = body[body.index(after: colon)...].trimmingCharacters(in: .whitespaces) }
        }
        func int(_ k: String, _ d: Int) -> Int { a[k].flatMap { Int($0) } ?? d }
        var p = StreamParams()
        p.width = int("x-nv-video[0].clientViewportWd", 0)
        p.height = int("x-nv-video[0].clientViewportHt", 0)
        p.fps = int("x-nv-video[0].maxFPS", 60)
        p.packetSize = int("x-nv-video[0].packetSize", 1024)
        p.bitrateKbps = int("x-nv-vqos[0].bw.maximumBitrateKbps", 20_000)
        p.configuredBitrateKbps = int("x-ml-video.configuredBitrateKbps", 0)
        p.codec = (int("x-nv-vqos[0].bitStreamFormat", 0) == 1 && hevcAllowed) ? .hevc : .h264
        p.minFecPackets = int("x-nv-vqos[0].fec.minRequiredFecPackets", 0)
        p.audioChannels = int("x-nv-audio.surround.numChannels", 2)
        p.audioPacketDuration = int("x-nv-aqos.packetDuration", 5)
        p.encryptionEnabled = int("x-ss-general.encryptionEnabled", 0)
        p.mlFeatureFlags = int("x-ml-general.featureFlags", 0)
        p.audioEncrypted = (int("x-nv-general.featureFlags", 0) & 0x20) != 0 || (p.encryptionEnabled & 0x04) != 0
        p.hdr = int("x-nv-video[0].dynamicRangeMode", 0) == 1
        if ![5, 10, 20].contains(p.audioPacketDuration) { p.audioPacketDuration = 5 }
        // encoders want even dimensions
        p.width &= ~1; p.height &= ~1
        return p
    }
}
