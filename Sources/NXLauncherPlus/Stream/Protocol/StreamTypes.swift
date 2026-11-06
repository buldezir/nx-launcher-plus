import Foundation

/// An entry of the Moonlight app list.
struct StreamApp: Sendable, Identifiable, Equatable {
    enum Kind: Sendable, Equatable { case desktop, launcher, game(Game) }
    let id: Int32
    let title: String
    let kind: Kind
    let uuid: String

    static let desktopID: Int32 = 881_448_767
    static let launcherID: Int32 = 881_448_768

    /// The big-screen launcher itself: pick and start games from the client, the stream follows.
    /// Moonlight sorts apps by lowercased name (code units), so the leading space puts it first; Nightjar keeps the host's
    /// order, which lists it first anyway.
    static func launcher() -> StreamApp {
        StreamApp(id: launcherID, title: " NX Launcher+", kind: .launcher, uuid: "5E0B6F2A-2D7C-4C59-9C1E-6B1A4E8D2F31")
    }

    static func desktop() -> StreamApp {
        StreamApp(id: desktopID, title: "Desktop", kind: .desktop, uuid: "8CB5C136-DA67-4F99-B4A1-F9CD35005CF4")
    }

    static func game(_ g: Game) -> StreamApp {
        // stable positive int32 from the title ID (FNV-1a), kept clear of Nightjar's reserved tile range
        var h: UInt32 = 2_166_136_261
        for b in g.id.utf8 { h = (h ^ UInt32(b)) &* 16_777_619 }
        var id = Int32(bitPattern: h & 0x7FFF_FFFF)
        if id < 1000 || (2_147_483_500...2_147_483_620).contains(id) { id = 1000 + id % 1_000_000 }
        let d = [UInt8](StreamCrypto.sha256(Data("nxlauncherplus:\(g.id)".utf8)).prefix(16))
        let uuid = UUID(uuid: (d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7], d[8], d[9], d[10], d[11], d[12], d[13], d[14], d[15]))
        return StreamApp(id: id, title: g.name, kind: .game(g), uuid: uuid.uuidString)
    }
}

/// What /launch or /resume hands to RTSP: keys and the client's requested mode.
struct LaunchParams: Sendable {
    let rikey: Data
    let rikeyid: UInt32
    let width: Int, height: Int, fps: Int
    let surroundInfo: Int
    let playLocalAudio: Bool
    let pingPayload: String      // 16 chars
    let connectData: UInt32
    let clientAddress: String
    let created = Date()
}

/// Settings negotiated in RTSP ANNOUNCE.
struct StreamParams: Sendable {
    var width = 1920, height = 1080, fps = 60
    var packetSize = 1024
    var bitrateKbps = 20_000
    var configuredBitrateKbps = 0
    var codec: VideoEncoder.Codec = .h264
    var minFecPackets = 0
    var audioChannels = 2
    var audioPacketDuration = 5
    var audioEncrypted = false
    var encryptionEnabled = 0
    var mlFeatureFlags = 0
    var hdr = false

    /// Encoder bitrate: the client's ceiling, minus FEC and audio overhead (as Sunshine does), capped by the host setting.
    func encoderBitrate(fecPercent: Int, cap: Int) -> Int {
        var br = configuredBitrateKbps > 0 ? configuredBitrateKbps : bitrateKbps
        br = br * (100 - fecPercent) / 100
        br -= min(96 * audioChannels / 2, br / 5)
        br -= min(500, br / 10)
        return max(1000, min(br, cap))
    }
}

func xmlEscape(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
}

func xmlRoot(_ status: Int = 200, message: String? = nil, _ body: String = "") -> String {
    let msg = message.map { " status_message=\"\(xmlEscape($0))\"" } ?? ""
    return "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<root status_code=\"\(status)\"\(msg)>\(body)</root>"
}

func xmlTag(_ name: String, _ value: Any) -> String { "<\(name)>\(xmlEscape("\(value)"))</\(name)>" }
