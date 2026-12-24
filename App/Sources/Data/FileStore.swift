// Lane: app
// SPDX-License-Identifier: GPL-3.0-or-later
//
// Application Support/Radares (design 5.3): folder creation, completeUntilFirstUserAuthentication on every file and
// read back (protectionVerified), atomic feed replace with .bak, bundled snapshot copy, excluded from backup.
// Also holds the decoded feed in memory (`CurrentFeed`), so every lane reads one RadarStore, and the road sidecar
// (roads.json, design 5.5) beside it: same folder, same protection class, its own bundled snapshot.

import Foundation
import RadaresCore
import Synchronization
import os

public final class FileStore: Sendable {
    public static let shared = FileStore()

    public let folder: URL = AppPaths.folder

    /// The protection class every file here gets: readable after the first unlock, also while locked. Not `.none`:
    /// iOS delivers no location events before the first unlock, so nothing needs the files before it.
    public static let protection = FileProtectionType.completeUntilFirstUserAuthentication

    static let snapshotName = "feed-snapshot"
    static let roadsSnapshotName = "roads-snapshot"

    private let logger = Logger(subsystem: "io.github.geiserx.radares", category: "files")
    private let prepared = Mutex(false)

    private init() {}

    /// Creates the folder with the protection attribute and excludes it from backup (the feed is re-downloadable).
    /// Cheap after the first call; called at launch and before every write.
    public func prepareFolder() {
        guard !prepared.withLock({ $0 }) else { return }
        let fm = FileManager.default
        do {
            if !fm.fileExists(atPath: folder.path) {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: Self.protection])
            } else {
                try fm.setAttributes([.protectionKey: Self.protection], ofItemAtPath: folder.path)
            }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var url = folder
            try url.setResourceValues(values)
            prepared.withLock { $0 = true }
        } catch {
            logger.error("folder: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Atomic replace, previous file kept as feed.geojson.bak. Returns whether the protection attribute read back correctly.
    public func replaceFeed(with data: Data) throws -> Bool {
        prepareFolder()
        let fm = FileManager.default
        let incoming = folder.appending(path: "feed.geojson.new")
        try? fm.removeItem(at: incoming)
        try data.write(to: incoming, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        if fm.fileExists(atPath: AppPaths.feed.path) {
            try? fm.removeItem(at: AppPaths.feedBackup)
            _ = try fm.replaceItemAt(
                AppPaths.feed,
                withItemAt: incoming,
                backupItemName: AppPaths.feedBackup.lastPathComponent,
                options: [.withoutDeletingBackupItem]
            )
        } else {
            try fm.moveItem(at: incoming, to: AppPaths.feed)
        }
        // replaceItemAt may carry the old file's attributes over; set the class explicitly on both, then read it back.
        for url in [AppPaths.feed, AppPaths.feedBackup] where fm.fileExists(atPath: url.path) {
            try? fm.setAttributes([.protectionKey: Self.protection], ofItemAtPath: url.path)
        }
        let ok = verifyProtection()
        AppLog.shared.post(.protectionVerified(ok: ok))
        return ok
    }

    /// Atomic replace of roads.json (no backup: a refused download never gets here, and a radar without geometry runs
    /// the straight-line rules). The same protection class as the feed.
    public func replaceRoads(with data: Data) throws {
        prepareFolder()
        let fm = FileManager.default
        let incoming = folder.appending(path: "roads.json.new")
        try? fm.removeItem(at: incoming)
        try data.write(to: incoming, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        if fm.fileExists(atPath: AppPaths.roads.path) {
            _ = try fm.replaceItemAt(AppPaths.roads, withItemAt: incoming)
        } else {
            try fm.moveItem(at: incoming, to: AppPaths.roads)
        }
        try? fm.setAttributes([.protectionKey: Self.protection], ofItemAtPath: AppPaths.roads.path)
    }

    /// Copies the bundled road snapshot in when no roads.json exists yet. A bundle without one (a build made before the
    /// publisher shipped the sidecar) is fine: every radar then runs the straight-line rules until the first download.
    @discardableResult
    public func copyRoadsSnapshotIfNeeded() -> Bool {
        guard !FileManager.default.fileExists(atPath: AppPaths.roads.path),
              let url = Bundle.main.url(forResource: Self.roadsSnapshotName, withExtension: "json")
        else { return false }
        do {
            try replaceRoads(with: Data(contentsOf: url))
            logger.info("roads snapshot copied")
            return true
        } catch {
            logger.error("roads snapshot copy: \(error.localizedDescription, privacy: .public)")
            AppLog.shared.post(.roadsFailed(error: "snapshot copy: \(error.localizedDescription)"))
            return false
        }
    }

    /// Reads the protection attribute back from the folder and the feed: the one check that proves the store is
    /// readable while the phone is locked (shortcoming C).
    public func verifyProtection() -> Bool {
        let fm = FileManager.default
        let urls = [folder, AppPaths.feed].filter { fm.fileExists(atPath: $0.path) }
        guard !urls.isEmpty else { return false }
        return urls.allSatisfy { url in
            let value = (try? fm.attributesOfItem(atPath: url.path))?[.protectionKey] as? FileProtectionType
            return value == Self.protection
        }
    }

    /// The bundled snapshot's generation time, from the sidecar `feed-snapshot.date` (ISO 8601).
    public var snapshotDate: Date? {
        guard let url = Bundle.main.url(forResource: Self.snapshotName, withExtension: "date"),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        return try? Date(text.trimmingCharacters(in: .whitespacesAndNewlines), strategy: .iso8601)
    }

    /// Copies the bundled snapshot in when no feed exists yet, so the first drive after install works offline.
    /// Returns true when it copied.
    @discardableResult
    public func copySnapshotIfNeeded() -> Bool {
        guard !FileManager.default.fileExists(atPath: AppPaths.feed.path) else { return false }
        guard let url = Bundle.main.url(forResource: Self.snapshotName, withExtension: "geojson") else {
            logger.error("no bundled snapshot")
            AppLog.shared.post(.feedFailed(error: "snapshot missing from the bundle"))
            return false
        }
        do {
            _ = try replaceFeed(with: Data(contentsOf: url))
            logger.info("snapshot copied")
            return true
        } catch {
            logger.error("snapshot copy: \(error.localizedDescription, privacy: .public)")
            AppLog.shared.post(.feedFailed(error: "snapshot copy: \(error.localizedDescription)"))
            return false
        }
    }

    // MARK: feed.meta.json

    public func readMeta() -> FeedMeta {
        guard let data = try? Data(contentsOf: AppPaths.feedMeta),
              let meta = try? JSONDecoder.radares.decode(FeedMeta.self, from: data)
        else { return FeedMeta() }
        return meta
    }

    public func writeMeta(_ meta: FeedMeta) {
        prepareFolder()
        do {
            let data = try JSONEncoder.radares.encode(meta)
            try data.write(to: AppPaths.feedMeta, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            logger.error("meta: \(error.localizedDescription, privacy: .public)")
        }
    }
}

extension JSONEncoder {
    static var radares: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var radares: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// The decoded feed every lane reads: the drive loop builds its `AlertEngine` from `CurrentFeed.shared.current`, the
/// map and the sources screen read it too. Loaded from `feed.geojson` (design 3.3 step 4), swapped in place after a
/// validated download; a drive notices the new `generation` on its next fix.
public final class CurrentFeed: Sendable {
    public static let shared = CurrentFeed()

    /// The feed and the sidecar as one value. `generation` moves with every change of either.
    public struct Snapshot: Sendable {
        public var store: RadarStore?
        public var roads: RoadGeometry?
        public var generation = 0
    }

    private struct State {
        var current = Snapshot()
        var loading: Task<RadarStore?, Never>?
        /// The store stands in for a feed.geojson that could not be read just now: the next caller tries the file again.
        var provisional = false
    }

    private let state = Mutex(State())
    private static let logger = Logger(subsystem: "io.github.geiserx.radares", category: "feed")

    /// The app uses `shared`; a test makes its own.
    init() {}

    public var current: Snapshot { state.withLock { $0.current } }

    /// The store as loaded now; nil before the first load finishes or when there is no feed at all.
    public var store: RadarStore? { current.store }

    /// The road sidecar as loaded now (with the feed, by `loadIfNeeded`); nil without one. A radar with no entry, or no
    /// sidecar at all, runs the straight-line rules.
    public var roads: RoadGeometry? { current.roads }

    /// Copies the bundled snapshot when needed, then decodes the feed off the main thread. Safe to call from anywhere
    /// and any number of times: callers share one load, and a good one is kept. A load that found nothing usable is
    /// forgotten, so the next caller tries again.
    @discardableResult
    public func loadIfNeeded() async -> RadarStore? {
        let task: Task<RadarStore?, Never> = state.withLock { state in
            if let loading = state.loading { return loading }
            let loading = Task.detached(priority: .utility) { () -> RadarStore? in
                Self.load()
                return self.state.withLock { state in
                    if state.current.store == nil || state.provisional { state.loading = nil }
                    return state.current.store
                }
            }
            state.loading = loading
            return loading
        }
        return await task.value
    }

    /// After a validated download: the new radars replace the old ones for every reader, a running drive included.
    public func install(_ store: RadarStore) {
        state.withLock { state in
            state.current.store = store
            state.current.generation += 1
            state.provisional = false
            state.loading = Task { store }
        }
    }

    /// After a validated sidecar download.
    public func install(roads: RoadGeometry) {
        state.withLock { state in
            state.current.roads = roads
            state.current.generation += 1
        }
    }

    /// roads.json from disk, copying the bundled snapshot first when there is none. Never blocks the feed.
    private static func loadRoads() {
        guard shared.roads == nil else { return }
        let files = FileStore.shared
        files.copyRoadsSnapshotIfNeeded()
        guard let data = try? Data(contentsOf: AppPaths.roads) else { return }
        do {
            let roads = try RoadGeometry(data: data)
            shared.state.withLock { state in
                guard state.current.roads == nil else { return }
                state.current.roads = roads
                state.current.generation += 1
            }
            logger.info("roads loaded, \(roads.count) entries")
        } catch {
            AppLog.shared.post(.roadsFailed(error: "decode: \(error.localizedDescription)"))
        }
    }

    /// One place a feed can come from, in the order they are tried.
    enum Source: Sendable, Hashable, CaseIterable {
        case file
        case backup
        case bundle
    }

    /// The first source that decodes to at least one radar, and the errors of the ones before it. A source with no data
    /// (missing, or locked before the first unlock) is passed over without an error.
    static func firstUsable(_ read: (Source) -> Data?) -> (found: (source: Source, store: RadarStore)?, errors: [Source: String]) {
        var errors: [Source: String] = [:]
        for source in Source.allCases {
            guard let data = read(source) else { continue }
            do {
                let store = try RadarStore.load(geojson: data)
                if store.count > 0 { return ((source, store), errors) }
                errors[source] = "no radars in it"
            } catch {
                errors[source] = error.localizedDescription
            }
        }
        return (nil, errors)
    }

    private static func read(_ source: Source) -> Data? {
        let url: URL? = switch source {
        case .file: AppPaths.feed
        case .backup: AppPaths.feedBackup
        case .bundle: Bundle.main.url(forResource: FileStore.snapshotName, withExtension: "geojson")
        }
        return url.flatMap { try? Data(contentsOf: $0) }
    }

    /// Installs what a load found, unless a download that finished first already installed a newer store. `writeMeta` runs
    /// under the same lock: a download installs its store before it writes its own meta, so its meta always lands last.
    func installLoaded(_ store: RadarStore, provisional: Bool, writeMeta: () -> Void) -> Bool {
        state.withLock { state in
            guard state.current.store == nil || state.provisional else { return false }
            state.provisional = provisional
            state.current.store = store
            state.current.generation += 1
            writeMeta()
            return true
        }
    }

    /// The meta to store after a load from `source`; nil when the stored one still describes the feed. After a copy of
    /// the snapshot or a broken file there is no ETag, so the next download gets a body and replaces the file. The age is
    /// the snapshot's only when the snapshot is what was loaded: nobody knows how old a backup is, and without an age
    /// every trigger refreshes.
    static func metaAfterLoad(
        _ stored: FeedMeta, source: Source, store: RadarStore, copied: Bool, fileBroken: Bool, snapshotDate: Date?
    ) -> FeedMeta? {
        guard copied || fileBroken || (stored.featureCount == 0 && source == .file) else { return nil }
        var meta = stored
        if copied || fileBroken {
            let isSnapshot = source == .bundle || (copied && source == .file)
            meta = FeedMeta(fetchedAt: isSnapshot ? snapshotDate : nil)
            if fileBroken { (meta.lastError, meta.consecutiveFailures) = (stored.lastError, stored.consecutiveFailures) }
        }
        meta.featureCount = store.count
        meta.countsByKind = store.countsByKind
        return meta
    }

    /// The feed file, else its backup, else the bundled snapshot: old radars warn, no radars do not.
    private static func load() {
        let files = FileStore.shared
        files.prepareFolder()
        loadRoads()
        let copied = files.copySnapshotIfNeeded()
        let (found, errors) = firstUsable(read)
        for (source, error) in errors {
            logger.error("feed \(String(describing: source), privacy: .public): \(error, privacy: .public)")
            AppLog.shared.post(.feedFailed(error: "decode \(source): \(error)"))
        }
        guard let found else {
            logger.error("no usable feed")
            return
        }
        // The file is broken (it has an error), or only out of reach for now.
        let fileBroken = errors[.file] != nil
        let installed = shared.installLoaded(found.store, provisional: found.source != .file && !fileBroken) {
            let meta = metaAfterLoad(
                files.readMeta(), source: found.source, store: found.store,
                copied: copied, fileBroken: fileBroken, snapshotDate: files.snapshotDate
            )
            if let meta { files.writeMeta(meta) }
        }
        guard installed else { return }
        logger.info("feed loaded from \(String(describing: found.source), privacy: .public), \(found.store.count) radars")
    }
}
