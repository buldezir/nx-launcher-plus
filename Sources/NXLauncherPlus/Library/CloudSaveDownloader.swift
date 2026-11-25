import Foundation

/// Keeps the cloud saves folder's saves on this Mac. With "Optimize Mac Storage", iCloud Drive leaves files from other
/// devices in the cloud (placeholders) until something opens them; the engine would then wait for the download at
/// game start. While cloud saves are in use, every `save.dmsync` in the folder (`<folder>/<TITLE ID>/save.dmsync`, or
/// the folder's own) is asked to download: at start, when the folder changes, and on a slow sweep, since iCloud may
/// let a copy go again. Backups (`-backups` folders) are left in the cloud. A MacNativeGames game's saves are folders,
/// `<folder>/<game name>/Users/<user>/Saves/current`: their files are asked for too.
@MainActor
final class CloudSaveDownloader {
    private let defaults: GameDefaults
    private var timer: Timer?
    private var source: DispatchSourceFileSystemObject?
    private var watched: String?

    init(defaults: GameDefaults) { self.defaults = defaults }

    func start() {
        observe()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            MainActor.assumeIsolated { AppModel.shared.cloudDownloader.sweep() }
        }
    }

    /// The folder, while any game syncs through it.
    private var folder: String? {
        let inUse = defaults.cloudEnabled || defaults.cloudOverrides.values.contains(true)
        return inUse && !defaults.cloudFolder.isEmpty ? defaults.cloudFolder : nil
    }

    private func observe() {
        withObservationTracking {
            _ = (defaults.cloudEnabled, defaults.cloudFolder, defaults.cloudOverrides)
        } onChange: {
            Task { @MainActor in AppModel.shared.cloudDownloader.observe() }
        }
        refresh()
    }

    private func refresh() {
        guard let folder else { watch(nil); return }
        watch(folder)
        sweep()
    }

    func sweep() {
        guard let folder else { return }
        Task.detached(priority: .utility) {
            let n = Self.downloadAll(in: folder)
            if n > 0 { log.info("cloud saves: downloading \(n) save(s) from iCloud") }
        }
    }

    /// Asks for one game's save right before it starts (the engine waits for it if it is still on its way).
    nonisolated static func download(folder: String, game: Game) {
        request(URL(fileURLWithPath: GameDefaults.cloudSaveFile(folder: folder, game: game)))
    }

    /// Requests every save in `folder` that is not on this Mac; returns how many.
    nonisolated static func downloadAll(in folder: String) -> Int {
        let root = URL(fileURLWithPath: folder)
        let fm = FileManager.default
        var files = [root.appendingPathComponent("save.dmsync")]
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where !name.hasPrefix(".") && !name.hasSuffix("-backups") {
            files.append(root.appendingPathComponent(name).appendingPathComponent("save.dmsync"))
            let users = root.appendingPathComponent(name).appendingPathComponent("Users")
            for user in (try? fm.contentsOfDirectory(atPath: users.path)) ?? [] where !user.hasPrefix(".") {
                let current = users.appendingPathComponent(user).appendingPathComponent("Saves/current")
                for rel in (fm.subpaths(atPath: current.path) ?? []) where !rel.hasPrefix(".") && !rel.contains("/.") {
                    files.append(current.appendingPathComponent(rel))
                }
            }
        }
        return files.filter(request).count
    }

    /// Starts the download of `file` (or of its old-style `.save.dmsync.icloud` placeholder) unless it is here.
    @discardableResult
    nonisolated static func request(_ file: URL) -> Bool {
        let fm = FileManager.default
        let placeholder = file.deletingLastPathComponent().appendingPathComponent("." + file.lastPathComponent + ".icloud")
        let target: URL
        if fm.fileExists(atPath: file.path) { target = file }
        else if fm.fileExists(atPath: placeholder.path) { target = file }   // the API takes the real name
        else { return false }
        var fresh = target
        fresh.removeAllCachedResourceValues()
        let status = (try? fresh.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus
        guard let status, status != .current else { return false }   // here already, or not an iCloud file
        do { try fm.startDownloadingUbiquitousItem(at: target) } catch {
            log.error("cloud saves: cannot download \(target.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
        return true
    }

    /// Whether `file` is only in the cloud right now.
    nonisolated static func isInCloudOnly(_ file: URL) -> Bool {
        var file = file
        file.removeAllCachedResourceValues()   // URLs cache resource values; the status changes as iCloud works
        let status = (try? file.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus
        return status != nil && status != .current
    }

    /// New game folders or replaced saves: look again.
    private func watch(_ path: String?) {
        guard path != watched else { return }
        source?.cancel(); source = nil; watched = path
        guard let path else { return }
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .link], queue: .main)
        src.setEventHandler { MainActor.assumeIsolated { AppModel.shared.cloudDownloader.sweep() } }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }
}
