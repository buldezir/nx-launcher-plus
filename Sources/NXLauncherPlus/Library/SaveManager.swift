import Foundation

// MARK: - Places

/// One place a game's save can be. Every place holds the same files (option.sav, slot_00/…, as the game writes them);
/// only where they are and how they are kept differs:
/// - nxnative on this Mac: `<library>/save/<TITLE ID>`, one per library folder (each copy of the game has its own);
/// - nxnative's synced save: `<cloud folder>/<TITLE ID>/save.dmsync`, packed (DMSync);
/// - a MacNativeGames build's save area in its profile, `<profile>/save/<user>`, or the folder its app names (DM_SAVE);
/// - MacNativeGames' synced save: `<cloud folder>/<game name>/Users/<user>/Saves/current` with its sync.plist;
/// - backups: NX Launcher+'s, of a save a copy replaced, and nxnative's own (`<TITLE ID>-backups/<date> <why>/save`).
struct SaveSpot: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case nxnative(library: URL)
        case nxnativeCloud(folder: String)
        /// No user yet: the game has not made its profile; a copy makes one (the game adopts a save area it finds).
        case macNative(profile: URL, user: String?)
        case macNativeFixed(folder: URL)
        /// No user yet: nothing synced for this game; a copy here makes one.
        case macNativeCloud(folder: String, game: String, user: String?)
        /// `<folder>/save` or `<folder>/save.dmsync` (a packed save kept as it was).
        case backup(folder: URL, nxnative: Bool)
    }

    let kind: Kind
    let titleID: String

    var id: String {
        switch kind {
        case .nxnative(let library): "nxnative:\(library.path)"
        case .nxnativeCloud(let folder): "nxnative-cloud:\(folder)"
        case .macNative(let profile, _): "mng:\(profile.path)"
        case .macNativeFixed(let folder): "mng-fixed:\(folder.path)"
        case .macNativeCloud(let folder, let game, _): "mng-cloud:\(folder)/\(game)"
        case .backup(let folder, _): "backup:\(folder.path)"
        }
    }

    /// The save's folder, or its packed file; nil for a MacNativeGames place without a user yet.
    var location: URL? {
        switch kind {
        case .nxnative(let library): library.appendingPathComponent("save/\(titleID)")
        case .nxnativeCloud(let folder): URL(fileURLWithPath: GameDefaults.dmsyncFile(folder: folder, titleID: titleID))
        case .macNative(let profile, let user): user.map { profile.appendingPathComponent("save/\($0)") }
        case .macNativeFixed(let folder): folder
        case .macNativeCloud(let folder, let game, let user):
            user.map { SaveSpot.syncedUsers(folder: folder, game: game).appendingPathComponent("\($0)/Saves/current") }
        case .backup(let folder, _):
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("save.dmsync").path)
                ? folder.appendingPathComponent("save.dmsync") : folder.appendingPathComponent("save")
        }
    }

    var isBackup: Bool { if case .backup = kind { true } else { false } }
    var isCloud: Bool {
        switch kind { case .nxnativeCloud, .macNativeCloud: true; default: false }
    }
    /// Packed: nxnative's save.dmsync, in the cloud folder or a backup of it.
    var isPacked: Bool { location?.pathExtension == "dmsync" }
    var user: String? {
        switch kind { case .macNative(_, let u), .macNativeCloud(_, _, let u): u; default: nil }
    }

    nonisolated static func syncedUsers(folder: String, game: String) -> URL {
        URL(fileURLWithPath: folder).appendingPathComponent(game).appendingPathComponent("Users")
    }
}

/// What a page needs to find a game's saves.
struct SaveContext: Sendable {
    var titleID: String
    /// Every copy of the game in the library folders (one engine or both).
    var builds: [Game]
    /// The library folders that are there now.
    var libraries: [URL]
    /// Where synced saves are: the folder the game syncs through, else NX Launcher+'s cloud folder (whose old saves are
    /// there also while a game does not sync).
    var cloudFolder: String?
    /// The folder the game's builds sync through now; nil while they do not.
    var syncFolder: String?
    /// NX Launcher+'s backups (SaveBackups.root); nil: none listed.
    var backups: URL?
}

/// Every place a game's save is, or could go: where one of its builds keeps it, and where a save of it already is.
struct SavePlaces: Sendable {
    var spots: [SaveSpot]
    /// The places a build plays from.
    var played: Set<String>
    /// A place a build plays from → the synced save it syncs with (its cloud saves are on).
    var syncedTo: [String: String]

    func spot(_ id: String) -> SaveSpot? { spots.first { $0.id == id } }

    nonisolated static func discover(_ c: SaveContext) -> SavePlaces {
        let fm = FileManager.default
        let id = c.titleID
        var spots: [SaveSpot] = [], played = Set<String>(), synced: [String: String] = [:]
        func add(_ s: SaveSpot) -> Bool {
            guard !spots.contains(where: { $0.id == s.id }) else { return false }
            spots.append(s); return true
        }
        let syncing = c.syncFolder != nil && c.syncFolder == c.cloudFolder
        let nx = c.builds.filter { $0.mng == nil }
        // profile builds first: one sharing its profile with a DM_SAVE build plays from it
        let mngs = c.builds.compactMap(\.mng).sorted { ($0.fixedSaveFolder == nil ? 0 : 1) < ($1.fixedSaveFolder == nil ? 0 : 1) }

        // nxnative: each library folder with a copy of it or a save of it; the cloud folder's packed save
        let nxCloud = c.cloudFolder.map { SaveSpot(kind: .nxnativeCloud(folder: $0), titleID: id) }
        for library in c.libraries {
            let built = nx.contains { $0.libraryFolder.standardizedFileURL == library.standardizedFileURL }
            guard built || !SaveFolder.files(library.appendingPathComponent("save/\(id)")).isEmpty else { continue }
            let spot = SaveSpot(kind: .nxnative(library: library), titleID: id)
            guard add(spot), built else { continue }
            played.insert(spot.id)
            if syncing, let nxCloud { synced[spot.id] = nxCloud.id }
        }
        if let nxCloud, let file = nxCloud.location,
           !nx.isEmpty || fm.fileExists(atPath: file.path) || fm.fileExists(atPath: Self.placeholder(file).path) {
            _ = add(nxCloud)
        }

        // MacNativeGames: the profile's area of the user it plays as, or its DM_SAVE folder; its synced save
        let users = c.cloudFolder.flatMap { folder in mngs.first.map { SaveSpot.syncedUsers(folder: folder, game: $0.cloudName) } }
        var profileSpot: SaveSpot?
        for m in mngs {
            if let fixed = m.fixedSaveFolder {
                let spot = SaveSpot(kind: .macNativeFixed(folder: fixed), titleID: id)
                if add(spot) { played.insert(spot.id) }
                // an earlier build of it played in the profile: that save is a place too, while it has one
                if let user = MacNativeGame.userInForce(profile: m.profile),
                   !SaveFolder.files(m.profile.appendingPathComponent("save/\(user)")).isEmpty {
                    _ = add(SaveSpot(kind: .macNative(profile: m.profile, user: user), titleID: id))
                }
            } else {
                let user = MacNativeGame.userInForce(profile: m.profile) ?? users.flatMap(MacNativeSaves.newestSyncedUser)
                let spot = SaveSpot(kind: .macNative(profile: m.profile, user: user), titleID: id)
                if add(spot) { played.insert(spot.id); profileSpot = profileSpot ?? spot }
            }
        }
        if let folder = c.cloudFolder, let m = mngs.first, let users {
            let user = profileSpot?.user ?? MacNativeSaves.newestSyncedUser(in: users) ?? Self.anyUser(in: users)
            let current = user.map { users.appendingPathComponent("\($0)/Saves/current") }
            let syncsHere = mngs.contains(where: \.syncsSaves)
            if syncsHere || current.map({ fm.fileExists(atPath: $0.path) }) == true {
                let spot = SaveSpot(kind: .macNativeCloud(folder: folder, game: m.cloudName, user: user), titleID: id)
                if add(spot), syncing, syncsHere, let local = profileSpot { synced[local.id] = spot.id }
            }
        }

        // backups, newest first
        var backups: [(date: String, spot: SaveSpot)] = []
        if let root = c.backups?.appendingPathComponent(id) {
            for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where !name.hasPrefix(".") {
                let folder = root.appendingPathComponent(name)
                let spot = SaveSpot(kind: .backup(folder: folder, nxnative: false), titleID: id)
                if let l = spot.location, fm.fileExists(atPath: l.path) { backups.append((name, spot)) }
            }
        }
        for library in c.libraries {
            let root = library.appendingPathComponent("save/\(id)-backups")
            for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where !name.hasPrefix(".") {
                let folder = root.appendingPathComponent(name)
                guard fm.fileExists(atPath: folder.appendingPathComponent("save").path) else { continue }
                backups.append((name, SaveSpot(kind: .backup(folder: folder, nxnative: true), titleID: id)))
            }
        }
        for b in backups.sorted(by: { $0.date > $1.date }) { _ = add(b.spot) }
        return SavePlaces(spots: spots, played: played, syncedTo: synced)
    }

    private nonisolated static func anyUser(in users: URL) -> String? {
        ((try? FileManager.default.contentsOfDirectory(atPath: users.path)) ?? []).map { $0.lowercased() }
            .filter(MacNativeGame.isUserID).sorted().first
    }

    /// iCloud Drive's old-style stand-in for a file that is only in the cloud: `.<name>.icloud`.
    nonisolated static func placeholder(_ file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent("." + file.lastPathComponent + ".icloud")
    }
}

// MARK: - Reading

/// What a place holds.
struct SaveInfo: Sendable, Equatable {
    var files = 0
    var bytes: Int64 = 0
    /// Its newest progress file's date (`storage/` is rewritten while nobody plays).
    var saved: Date?
    /// The game's progress hash (cloud_save.m save_hash): two places with the same one hold the same save.
    var hash: String?
    var problem: Problem?

    enum Problem: Sendable, Equatable {
        case downloading
        case unreadable(String)
    }

    var isEmpty: Bool { files == 0 }
    var hasSave: Bool { files > 0 && problem == nil }
}

/// A save copied out of its place into a temporary folder, as plain files.
struct StagedSave {
    let folder: URL
    let root: URL
    func remove() { try? FileManager.default.removeItem(at: root) }
}

enum SaveStore {
    /// What `spot` holds. `wait`: how long iCloud may take to bring a synced save in.
    nonisolated static func info(_ spot: SaveSpot, wait: TimeInterval) -> SaveInfo {
        guard let url = spot.location else { return SaveInfo() }
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) || fm.fileExists(atPath: SavePlaces.placeholder(url).path) else { return SaveInfo() }
        if !spot.isCloud && !spot.isPacked { return measure(url) }
        do {
            let staged = try stage(spot, wait: wait)
            defer { staged.remove() }
            return measure(staged.folder)
        } catch SaveError.downloading {
            return SaveInfo(problem: .downloading)
        } catch {
            return SaveInfo(problem: .unreadable(error.localizedDescription))
        }
    }

    nonisolated static func measure(_ folder: URL) -> SaveInfo {
        let files = SaveFolder.files(folder)
        guard !files.isEmpty else { return SaveInfo() }
        var info = SaveInfo(files: files.count)
        var newestAny: Date?
        for rel in files {
            guard let a = try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(rel).path) else { continue }
            info.bytes += (a[.size] as? NSNumber)?.int64Value ?? 0
            guard let d = a[.modificationDate] as? Date else { continue }
            newestAny = max(newestAny ?? d, d)
            if !rel.hasPrefix("storage/") { info.saved = max(info.saved ?? d, d) }
        }
        info.saved = info.saved ?? newestAny
        info.hash = SaveFolder.hash(folder)
        return info
    }

    /// Copies what `spot` holds into a new temporary folder: a packed save unpacked, a synced one once it is all here
    /// (its files hash to its sync.plist's), without Finder's and iCloud's own files.
    nonisolated static func stage(_ spot: SaveSpot, wait: TimeInterval) throws -> StagedSave {
        guard let url = spot.location else { throw SaveError.empty }
        let fm = FileManager.default
        if spot.isCloud { try ensureDownloaded(url, wait: wait) }
        if spot.isPacked {
            guard fm.fileExists(atPath: url.path) else { throw SaveError.empty }
            let unpacked = try DMSync.unpack(url)
            return StagedSave(folder: unpacked.folder, root: unpacked.folder.deletingLastPathComponent())
        }
        guard fm.fileExists(atPath: url.path) else { throw SaveError.empty }
        let root = fm.temporaryDirectory.appendingPathComponent("nxl-save-\(UUID().uuidString)")
        let staged = StagedSave(folder: root.appendingPathComponent("save"), root: root)
        do {
            if case .macNativeCloud = spot.kind {
                var coordination: NSError?, failure: Error?
                NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordination) { url in
                    do { try copyTree(url, to: staged.folder) } catch { failure = error }
                }
                if let e = failure ?? coordination { throw e }
                if let meta = MacNativeSaves.syncMeta(url), SaveFolder.hash(staged.folder) != meta.hash {
                    throw SaveError.downloading   // its files are still on their way (or from two devices at once)
                }
            } else {
                try copyTree(url, to: staged.folder)
            }
        } catch {
            staged.remove()
            throw error
        }
        return staged
    }

    /// Copies a save folder's folders and files, dates kept, without .DS_Store, a sync.plist, iCloud's stand-ins and
    /// conflict copies.
    nonisolated static func copyTree(_ source: URL, to dest: URL, top: Bool = true) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        for name in try fm.contentsOfDirectory(atPath: source.path) {
            if name == ".DS_Store" || (name.hasPrefix(".") && name.hasSuffix(".icloud")) || SaveFolder.conflictCopy(name) { continue }
            if top && name == "sync.plist" { continue }
            let from = source.appendingPathComponent(name), to = dest.appendingPathComponent(name)
            let type = (try fm.attributesOfItem(atPath: from.path))[.type] as? FileAttributeType
            if type == .typeDirectory { try copyTree(from, to: to, top: false) }
            else if type == .typeRegular { try fm.copyItem(at: from, to: to) }
        }
    }

    /// Asks iCloud Drive for every file of `url` that is only in the cloud, and waits for them.
    nonisolated static func ensureDownloaded(_ url: URL, wait: TimeInterval) throws {
        let fm = FileManager.default
        func pending() -> [URL] {
            var isDir: ObjCBool = false
            if !fm.fileExists(atPath: url.path, isDirectory: &isDir) {
                return fm.fileExists(atPath: SavePlaces.placeholder(url).path) ? [url] : []
            }
            guard isDir.boolValue else { return CloudSaveDownloader.isInCloudOnly(url) ? [url] : [] }
            var out: [URL] = []
            let items = fm.enumerator(at: url, includingPropertiesForKeys: [.ubiquitousItemDownloadingStatusKey])
            while let item = items?.nextObject() as? URL {
                let name = item.lastPathComponent
                if name.hasPrefix(".") && name.hasSuffix(".icloud") {
                    out.append(item.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst().dropLast(".icloud".count))))
                } else if CloudSaveDownloader.isInCloudOnly(item) {
                    out.append(item)
                }
            }
            return out
        }
        var missing = pending()
        guard !missing.isEmpty else { return }
        for item in missing { try? fm.startDownloadingUbiquitousItem(at: item) }
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            missing = pending()
            if missing.isEmpty { return }
        }
        throw SaveError.downloading
    }
}

enum SaveError: LocalizedError, Equatable {
    case empty
    case downloading
    case running
    case same
    case other(String)

    var errorDescription: String? {
        switch self {
        case .empty: "There is no save there to copy."
        case .downloading: "iCloud is still downloading it: try again in a moment."
        case .running: "The game is running: quit it first."
        case .same: "Both already hold the same save."
        case .other(let s): s
        }
    }
}

// MARK: - Writing

/// NX Launcher+'s backups: `~/Library/Application Support/NXLauncherPlus/Save Backups/<TITLE ID>/<date> <place>/`,
/// each with the save (`save/`, or a packed `save.dmsync` as it was) and `about.plist` (where it was, its date).
enum SaveBackups {
    /// The newest ones of each game stay.
    static let kept = 10

    nonisolated static var root: URL {
        rootOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NXLauncherPlus/Save Backups")
    }
    /// Tests keep their backups away from the player's.
    nonisolated(unsafe) static var rootOverride: URL?

    nonisolated static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f
    }()

    /// The date in a backup folder's name (NX Launcher+'s and nxnative's start alike).
    nonisolated static func date(of folder: URL) -> Date? {
        stamp.date(from: String(folder.lastPathComponent.prefix(19)))
    }

    /// What `about.plist` says: the place the save was in.
    nonisolated static func about(_ folder: URL) -> (place: String?, saved: Date?) {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("about.plist")),
              let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return (nil, nil) }
        return (d["place"] as? String, d["saved"] as? Date)
    }

    /// Keeps what `spot` holds now. A packed save is kept as its file.
    nonisolated static func keep(_ spot: SaveSpot, place: String, info: SaveInfo, at date: Date) throws -> URL {
        let fm = FileManager.default
        let folder = root.appendingPathComponent(spot.titleID)
            .appendingPathComponent("\(stamp.string(from: date)) \(place.replacingOccurrences(of: "/", with: "-"))")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            if spot.isPacked, let file = spot.location {
                if spot.isCloud { try SaveStore.ensureDownloaded(file, wait: 60) }
                try fm.copyItem(at: file, to: folder.appendingPathComponent("save.dmsync"))
            } else {
                let staged = try SaveStore.stage(spot, wait: 60)
                defer { staged.remove() }
                try fm.moveItem(at: staged.folder, to: folder.appendingPathComponent("save"))
            }
            var about: [String: Any] = ["place": place, "made": date]
            if let saved = info.saved { about["saved"] = saved }
            if let path = spot.location?.path { about["path"] = path }
            try PropertyListSerialization.data(fromPropertyList: about, format: .xml, options: 0)
                .write(to: folder.appendingPathComponent("about.plist"), options: .atomic)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
        prune(spot.titleID)
        return folder
    }

    nonisolated static func prune(_ titleID: String) {
        let fm = FileManager.default
        let dir = root.appendingPathComponent(titleID)
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted(by: >)
        for name in names.dropFirst(kept) { try? fm.removeItem(at: dir.appendingPathComponent(name)) }
    }
}

enum SaveCopier {
    /// Copies the save in `source` to `target`, keeping what `target` held in the backups first. A place a build syncs
    /// (its cloud saves on) gets the save in its synced place too, recorded as in step there, so the game neither asks
    /// nor sends an older one back; a synced place alone is taken by every device at its next start.
    /// `names`: each place's name, for the backups and the note. Returns what it did.
    nonisolated static func copy(from source: SaveSpot, to target: SaveSpot, places: SavePlaces, names: [String: String],
                                 now: Date = Date()) throws -> String {
        guard !target.isBackup else { throw SaveError.other("A backup is not replaced.") }
        let fm = FileManager.default
        let staged = try SaveStore.stage(source, wait: 60)
        defer { staged.remove() }
        guard !SaveFolder.files(staged.folder).isEmpty else { throw SaveError.empty }
        let hash = SaveFolder.hash(staged.folder)

        var targets = [target]
        if let id = places.syncedTo[target.id], let synced = places.spot(id) { targets.append(synced) }
        let user = targets.lazy.compactMap(\.user).first ?? MacNativeGame.newUserID()

        // keep what is there; nothing is replaced unless all of it is kept
        var kept: [String] = []
        let infos = targets.map { SaveStore.info($0, wait: 60) }
        if infos.count == 1, infos[0].hash == hash, infos[0].hasSave { throw SaveError.same }
        for (t, info) in zip(targets, infos) {
            if info.problem == .downloading { throw SaveError.other("\(names[t.id] ?? "Its place") is still downloading from iCloud: nothing was replaced. Try again in a moment.") }
            if info.isEmpty && info.problem == nil { continue }   // nothing there (a damaged packed save is kept as it is)
            do {
                _ = try SaveBackups.keep(t, place: names[t.id] ?? t.id, info: info, at: now)
                kept.append(names[t.id] ?? t.id)
            } catch {
                throw SaveError.other("Could not keep the save in \(names[t.id] ?? t.id) (\(error.localizedDescription)): nothing was replaced.")
            }
        }

        var packedHash: String?, generation: Int64?
        for t in targets {
            switch t.kind {
            case .nxnative(let library):
                try replaceFolder(library.appendingPathComponent("save/\(t.titleID)"), with: staged.folder)
            case .macNative(let profile, _):
                try replaceFolder(profile.appendingPathComponent("save/\(user)"), with: staged.folder)
            case .macNativeFixed(let folder):
                try replaceFolder(folder, with: staged.folder)
            case .nxnativeCloud(let folder):
                let file = URL(fileURLWithPath: GameDefaults.dmsyncFile(folder: folder, titleID: t.titleID))
                let packed = try DMSync.pack(staged.folder, title: t.titleID, device: DMSync.thisDevice)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                var coordination: NSError?, failure: Error?
                NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: file, options: .forReplacing, error: &coordination) { url in
                    do { try packed.data.write(to: url, options: .atomic) } catch { failure = error }
                }
                if let e = failure ?? coordination { throw e }
                packedHash = packed.hash
            case .macNativeCloud(let folder, let game, _):
                let current = SaveSpot.syncedUsers(folder: folder, game: game).appendingPathComponent("\(user)/Saves/current")
                let gen = (lastGeneration(current) ?? 0) + 1
                try SaveFolder.publish(staged.folder, to: current, user: user, generation: gen, hash: hash,
                                       time: now.timeIntervalSince1970)
                generation = gen
            case .backup:
                break
            }
        }

        // the two places of a synced build are the same save now: say so where the game looks
        if targets.count == 2 {
            switch target.kind {
            case .nxnative(let library):
                if let packedHash {
                    let state = "# save sync (dm/host/save_sync.h): the save last known to be the same here and in the cloud\nbase\t\(packedHash)\n"
                    try Data(state.utf8).write(to: library.appendingPathComponent("save/\(target.titleID).sync"), options: .atomic)
                }
            case .macNative(let profile, _):
                if let generation { try SaveFolder.recordSynced(profile: profile, user: user, generation: generation, hash: hash) }
            default: break
            }
        }

        let to = targets.map { names[$0.id] ?? $0.id }.formatted(.list(type: .and))
        var note = "Copied \(names[source.id] ?? source.id) to \(to)."
        if !kept.isEmpty { note += " What \(kept.count == 1 ? "it" : "they") held is in Backups." }
        return note
    }

    /// The generation a synced save's sync.plist names (also one still downloading).
    nonisolated static func lastGeneration(_ current: URL) -> Int64? {
        guard let data = try? Data(contentsOf: current.appendingPathComponent("sync.plist")),
              let d = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return (d["gen"] as? NSNumber)?.int64Value
    }

    /// Puts a copy of `save` in place of `dest` in one step: the copy is made beside it first, and the old folder goes
    /// only once the new one is in place.
    nonisolated static func replaceFolder(_ dest: URL, with save: URL) throws {
        let fm = FileManager.default
        let parent = dest.deletingLastPathComponent(), name = dest.lastPathComponent
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let incoming = parent.appendingPathComponent(".\(name).nxl-incoming-\(UUID().uuidString)")
        try fm.copyItem(at: save, to: incoming)
        guard fm.fileExists(atPath: dest.path) else {
            do { try fm.moveItem(at: incoming, to: dest) } catch { try? fm.removeItem(at: incoming); throw error }
            return
        }
        let outgoing = parent.appendingPathComponent(".\(name).nxl-outgoing-\(UUID().uuidString)")
        do { try fm.moveItem(at: dest, to: outgoing) } catch { try? fm.removeItem(at: incoming); throw error }
        do { try fm.moveItem(at: incoming, to: dest) } catch {
            try? fm.moveItem(at: outgoing, to: dest)
            try? fm.removeItem(at: incoming)
            throw error
        }
        try? fm.removeItem(at: outgoing)
    }
}
