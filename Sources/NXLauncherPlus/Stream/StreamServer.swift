import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Observation

/// User-facing stream settings (persisted).
@Observable
@MainActor
final class StreamConfig {
    var hostName: String { didSet { save() } }
    var preferHEVC: Bool { didSet { save() } }
    var maxBitrateKbps: Int { didSet { save() } }
    var fullscreenGames: Bool { didSet { save() } }
    /// Games the stream starts play on a virtual display of their own, not on the Mac's screen.
    var virtualDisplay: Bool { didSet { save() } }
    var offerDesktop: Bool { didSet { save() } }
    var offerLauncher: Bool { didSet { save() } }
    var faceButtons: FaceButtonLayout { didSet { save() } }

    init() {
        let d = UserDefaults.standard
        hostName = d.string(forKey: "stream.hostName") ?? (Host.current().localizedName ?? "Mac")
        preferHEVC = d.object(forKey: "stream.preferHEVC") as? Bool ?? true
        maxBitrateKbps = d.object(forKey: "stream.maxBitrateKbps") as? Int ?? 80_000
        fullscreenGames = d.object(forKey: "stream.fullscreenGames") as? Bool ?? true
        virtualDisplay = d.object(forKey: "stream.virtualDisplay") as? Bool ?? true
        offerDesktop = d.object(forKey: "stream.offerDesktop") as? Bool ?? true
        offerLauncher = d.object(forKey: "stream.offerLauncher") as? Bool ?? true
        faceButtons = d.string(forKey: "stream.faceButtons").flatMap(FaceButtonLayout.init(rawValue:)) ?? .position
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(hostName, forKey: "stream.hostName")
        d.set(preferHEVC, forKey: "stream.preferHEVC")
        d.set(maxBitrateKbps, forKey: "stream.maxBitrateKbps")
        d.set(fullscreenGames, forKey: "stream.fullscreenGames")
        d.set(virtualDisplay, forKey: "stream.virtualDisplay")
        d.set(offerDesktop, forKey: "stream.offerDesktop")
        d.set(offerLauncher, forKey: "stream.offerLauncher")
        d.set(faceButtons.rawValue, forKey: "stream.faceButtons")
    }
}

struct PairedClient: Identifiable, Codable, Hashable, Sendable {
    var id: String { fingerprint }
    let fingerprint: String     // SHA-256 of the client certificate (DER), hex
    var name: String
    let certPEM: String
    let pairedAt: Date
}

struct PairingRequest: Identifiable, Sendable {
    let id = UUID()
    let clientName: String
    let address: String
}

enum StreamPermission: CaseIterable, Hashable {
    case screenRecording, accessibility

    var title: String {
        switch self {
        case .screenRecording: return "Screen & System Audio Recording"
        case .accessibility: return "Accessibility"
        }
    }

    var why: String {
        switch self {
        case .screenRecording: return "Needed to capture the game's picture and sound."
        case .accessibility: return "Needed for keyboard and mouse when streaming the desktop, and to put MacNativeGames games on the stream display."
        }
    }

    var isGranted: Bool {
        switch self {
        case .screenRecording: return CGPreflightScreenCaptureAccess()
        case .accessibility: return AXIsProcessTrusted()
        }
    }
}

/// Persisted list of paired client certificates.
final class PairedClientStore: @unchecked Sendable {
    private let url = ServerIdentity.folder.appendingPathComponent("paired-clients.json")
    private let lock = NSLock()
    private var clients: [PairedClient]

    init() {
        clients = (try? JSONDecoder().decode([PairedClient].self, from: Data(contentsOf: url))) ?? []
    }

    var all: [PairedClient] { lock.withLock { clients } }

    func isPaired(fingerprint: String) -> Bool { lock.withLock { clients.contains { $0.fingerprint == fingerprint } } }

    func add(_ c: PairedClient) {
        lock.withLock {
            clients.removeAll { $0.fingerprint == c.fingerprint }
            clients.append(c)
            persist()
        }
    }

    func remove(fingerprint: String) {
        lock.withLock { clients.removeAll { $0.fingerprint == fingerprint }; persist() }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(clients) { try? data.write(to: url, options: .atomic) }
    }
}
