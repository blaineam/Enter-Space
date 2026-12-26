//
//  RemoteIndexCache.swift
//  EnterSpaceShared
//
//  Durable, cross-device cache for per-source index slices — the replacement
//  for the abandoned CloudKit sync path. Generic core (`RemoteSliceCache`)
//  plus a thin Photos/Media-Index wrapper (`RemoteIndexCache`).
//
//  WHAT / WHY
//  ----------
//  Each linked source ("remote:path") gets a hidden `.enterspace/` folder
//  ON that remote holding a serialized slice of the index PLUS thumbnails.
//  A Mac scans a source once and PUBLISHES the slice; an iPhone, iPad, or
//  Apple TV then PULLS it and renders the timeline instantly with NO rescan
//  and NO thumbnail regeneration. tvOS is a pure viewer — it never scans, so
//  this pull path is the ONLY way it fills its grid; that is why this service
//  must compile into the tvOS target.
//
//  ON-REMOTE LAYOUT v2 (per source, per namespace, PLAINTEXT):
//      <remote>:<sourcePath>/.enterspace/<namespace>/
//          manifest.json         plain JSON slice (caller-defined body)
//          manifest.meta         plain {schemaVersion, generation} probe so a
//                                device can skip an unchanged manifest.
//          thumbs/<stableID>@g<N>.jpg
//                                plain JPEG, keyed by item id + the render
//                                generation salt (RemoteThumbnailMirror.
//                                thumbGeneration) so render-bug artifacts
//                                can be orphaned wholesale by a bump
//
//  WHY PLAINTEXT (v2 — deliberate): the cache only contains data DERIVED from
//  media that already sits plaintext on that same remote, so separately
//  encrypting it buys nothing. If the user stores media on an rclone crypt
//  remote, the cache rides the crypt encryption automatically. v1 (`.enc`
//  AES-GCM payloads at the `.enterspace/` root) shipped to a single device
//  and is simply ignored + opportunistically deleted on publish — no
//  migration, no v1 read path.
//
//  The LOCAL mirror of pulled thumbnails stays ENCRYPTED at rest
//  (RemoteThumbnailMirror) — the app's design standard for on-device caches
//  is E2EE at rest, which is a separate concern from the remote copy. That is
//  the only remaining consumer of MediaIndexStore.remoteCacheKey().
//
//  DISCIPLINE: all network I/O runs on a low-QoS background actor, is
//  debounced per source, cancellable, and skips work when the source's
//  generation is unchanged. Absence of the namespace folder on pull is a
//  graceful no-op. A per-remote preference (default ON) disables the whole
//  path. On publish, stale thumbnails (ids no longer in the manifest) are
//  garbage-collected best-effort.
//
//  GENERIC BY DESIGN: `RemoteSliceCache` knows nothing about Photos — the
//  manifest body is opaque `Data`, callers encode/decode their own Codable,
//  and the `namespace` scopes the on-remote folder ("media-index" today,
//  "theater" next). Theater adopts it by constructing its own instance; see
//  the wrapper below for the pattern.
//

#if !FILE_PROVIDER_EXTENSION

import Foundation
import CryptoKit
import os

// MARK: - Manifest DTOs (the Photos/Media-Index slice body)

/// One item's full serialized state — content fields + roaming user state +
/// album membership + scene labels — everything a fresh device needs to
/// browse without touching the remote's actual media.
public nonisolated struct RemoteCacheItem: Codable, Sendable {
    public var id: String
    public var remote: String
    public var path: String
    public var kind: String
    public var size: Int64
    public var mtime: Double?
    public var captureTS: Double?
    public var width: Int?
    public var height: Int?
    public var duration: Double?
    public var latitude: Double?
    public var longitude: Double?
    public var camera: String?
    public var favorite: Bool
    public var phash: Int64?
    public var contentHash: String?
    public var exifDone: Bool
    public var rating: Int?
    public var albums: [RemoteCacheAlbumRef]
    public var sceneLabels: [RemoteCacheSceneLabel]

    public init(
        id: String, remote: String, path: String, kind: String, size: Int64,
        mtime: Double?, captureTS: Double?, width: Int?, height: Int?, duration: Double?,
        latitude: Double?, longitude: Double?, camera: String?, favorite: Bool,
        phash: Int64?, contentHash: String?, exifDone: Bool, rating: Int?,
        albums: [RemoteCacheAlbumRef], sceneLabels: [RemoteCacheSceneLabel]
    ) {
        self.id = id; self.remote = remote; self.path = path; self.kind = kind
        self.size = size; self.mtime = mtime; self.captureTS = captureTS
        self.width = width; self.height = height; self.duration = duration
        self.latitude = latitude; self.longitude = longitude; self.camera = camera
        self.favorite = favorite; self.phash = phash; self.contentHash = contentHash
        self.exifDone = exifDone; self.rating = rating
        self.albums = albums; self.sceneLabels = sceneLabels
    }
}

public nonisolated struct RemoteCacheAlbumRef: Codable, Sendable {
    public var title: String
    public var origin: String
    public init(title: String, origin: String) { self.title = title; self.origin = origin }
}

public nonisolated struct RemoteCacheSceneLabel: Codable, Sendable {
    public var label: String
    public var confidence: Double?
    public init(label: String, confidence: Double?) { self.label = label; self.confidence = confidence }
}

/// Versioned, generation-stamped container. `generation` mirrors the source's
/// scan generation so devices skip re-pulling / re-merging an unchanged slice.
/// Schema 2 = the plaintext `.enterspace/media-index/` layout (schema 1 was
/// the short-lived encrypted layout — never read, never written anymore).
public nonisolated struct RemoteCacheManifest: Codable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var sourceID: String
    public var generation: Int64
    public var publishedAt: Date
    public var items: [RemoteCacheItem]

    public init(schemaVersion: Int, sourceID: String, generation: Int64,
                publishedAt: Date, items: [RemoteCacheItem]) {
        self.schemaVersion = schemaVersion
        self.sourceID = sourceID
        self.generation = generation
        self.publishedAt = publishedAt
        self.items = items
    }
}

/// The tiny plaintext `manifest.meta` probe — lets a device decide whether to
/// download the (potentially large) manifest at all. Contains NO user
/// content, only the schema + generation counters.
private nonisolated struct RemoteCacheMeta: Codable, Sendable {
    var schemaVersion: Int
    var generation: Int64
}

// MARK: - Crypto helper (LOCAL mirror only)

/// AES-GCM wrapper over the HKDF-derived cache subkey. Since v2 the REMOTE
/// payloads are plaintext; this survives solely to keep the on-device
/// `RemoteThumbnailMirror` encrypted at rest (the app-wide standard for local
/// caches). Key resolution lives in MediaIndexStore.remoteCacheKey().
public nonisolated struct RemoteCacheCrypto: Sendable {
    private let key: SymmetricKey
    public init(key: SymmetricKey) { self.key = key }

    public func seal(_ plaintext: Data) throws -> Data {
        let box = try AES.GCM.seal(plaintext, using: key)
        guard let combined = box.combined else { throw RemoteIndexCacheError.encryptionFailed }
        return combined
    }

    public func open(_ ciphertext: Data) throws -> Data {
        let box = try AES.GCM.SealedBox(combined: ciphertext)
        return try AES.GCM.open(box, using: key)
    }
}

public nonisolated enum RemoteIndexCacheError: LocalizedError {
    case encryptionFailed
    case decryptionFailed

    public var errorDescription: String? {
        switch self {
        case .encryptionFailed: return "Failed to encrypt the local thumbnail mirror."
        case .decryptionFailed: return "Failed to decrypt the local thumbnail mirror."
        }
    }
}

// MARK: - Transport seam (so tests can inject a fake remote)

/// The minimal rclone surface the cache needs. Production is backed by
/// `DirectRcloneInterface.shared`; tests supply an in-memory fake.
public nonisolated protocol RemoteIndexTransport: Sendable {
    /// Upload local file bytes to `remote:remotePath` (parent dirs implied).
    func upload(localPath: String, remote: String, remotePath: String) async throws
    /// Download `remote:remotePath` to `localPath`. Throw on absence.
    func download(remote: String, remotePath: String, localPath: String) async throws
    /// Names of the plain FILES directly inside `remote:remotePath`
    /// (non-recursive, directories excluded). Throw when listing fails —
    /// callers treat that as "skip GC", never as "everything is stale".
    func listFileNames(remote: String, remotePath: String) async throws -> [String]
    /// Delete the single file at `remote:remotePath`.
    func deleteFile(remote: String, remotePath: String) async throws
    #if os(tvOS)
    /// Names of everything, folders included, directly inside
    /// `remote:remotePath`. Throw when the list may not be complete: the
    /// Apple TV takes a missing name as proof that nothing is published.
    func listEntryNames(remote: String, remotePath: String) async throws -> [String]
    #endif
}

/// Production transport over the in-process rclone RPC.
public nonisolated struct RcloneRemoteIndexTransport: RemoteIndexTransport {
    public init() {}

    public func upload(localPath: String, remote: String, remotePath: String) async throws {
        try await DirectRcloneInterface.shared.uploadFile(
            localPath: localPath, remote: remote, remotePath: remotePath)
    }

    public func download(remote: String, remotePath: String, localPath: String) async throws {
        try await DirectRcloneInterface.shared.downloadFile(
            remote: remote, remotePath: remotePath, localPath: localPath)
    }

    public func listFileNames(remote: String, remotePath: String) async throws -> [String] {
        try await list(remote: remote, remotePath: remotePath, foldersToo: false)
    }

    #if os(tvOS)
    public func listEntryNames(remote: String, remotePath: String) async throws -> [String] {
        let names = try await list(remote: remote, remotePath: remotePath, foldersToo: true)
        // The listing stops at this many, so a full page proves nothing.
        guard names.count < 10_000 else { throw CocoaError(.fileReadTooLarge) }
        return names
    }
    #endif

    private func list(remote: String, remotePath: String, foldersToo: Bool) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            // listFiles is a completion-based MainActor API (tvOS builds with
            // default MainActor isolation) — hop over, resume off its callback.
            Task { @MainActor in
                DirectRcloneInterface.shared.listFiles(remote: remote, path: remotePath) { result in
                    switch result {
                    case .success(let files):
                        continuation.resume(returning: files.filter { foldersToo || !$0.isDirectory }.map(\.name))
                    case .failure(let error):
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    public func deleteFile(remote: String, remotePath: String) async throws {
        try await DirectRcloneInterface.shared.delete(
            remote: remote, path: remotePath, isDirectory: false)
    }
}

// MARK: - Preferences

public nonisolated enum RemoteIndexCachePreferences {
    /// Global default toggle (app-group so every target + extension agrees).
    /// Default ON — publish + pull run unless the user opts a remote out.
    private static let globalKey = "remoteIndexCacheEnabled"
    /// Per-remote override, keyed by remote name; absent → falls back to global.
    private static func remoteKey(_ remote: String) -> String {
        "remoteIndexCacheEnabled.\(remote)"
    }

    /// App-group defaults resolved locally (nonisolated) — the shared
    /// `UserDefaults.appGroup` static is main-actor-isolated on the tvOS
    /// default-MainActor target, but the service reads prefs from its own
    /// background actor, so we open the suite directly here.
    private static var defaults: UserDefaults {
        UserDefaults(suiteName: ESAppGroup.id) ?? .standard
    }

    public static var globalEnabled: Bool {
        get {
            let d = defaults
            if d.object(forKey: globalKey) == nil { return true } // default ON
            return d.bool(forKey: globalKey)
        }
        set { defaults.set(newValue, forKey: globalKey) }
    }

    /// Effective enablement for a specific remote (per-remote override wins).
    public static func isEnabled(remote: String) -> Bool {
        let d = defaults
        let key = remoteKey(remote)
        if d.object(forKey: key) != nil { return d.bool(forKey: key) }
        return globalEnabled
    }

    public static func setEnabled(_ enabled: Bool, remote: String) {
        defaults.set(enabled, forKey: remoteKey(remote))
    }

    public static func clearOverride(remote: String) {
        defaults.removeObject(forKey: remoteKey(remote))
    }
}

// MARK: - Publish mode

/// How much work a publish does. `.full` (the completion publish) uploads
/// manifest + meta + thumbnails and runs remote GC. `.light` (the mid-scan
/// heartbeat publish) uploads ONLY manifest + meta so shelves/timelines grow
/// on peer devices while a scan is still running — thumbnails, GC, and the
/// legacy-artifact sweep all wait for the final `.full` publish.
public nonisolated enum RemoteCachePublishMode: Sendable {
    case full
    case light
}

// MARK: - Scan heartbeat gate

/// Decides when a running scan should push a partial slice: fire when the
/// item count grew by `itemThreshold` OR `interval` elapsed with ANY growth —
/// whichever comes first — but never more often than `floor` seconds apart
/// (the floor sits above `RemoteSliceCache`'s 4s debounce, so a pending
/// debounced publish always drains before the next heartbeat re-arms it).
/// Value type — each scan pass owns a fresh instance.
public nonisolated struct RemoteCacheHeartbeat: Sendable {
    private let itemThreshold: Int
    private let interval: TimeInterval
    private let floor: TimeInterval
    private var lastCount: Int
    private var lastFire: Date

    public init(itemThreshold: Int,
                interval: TimeInterval = 60,
                floor: TimeInterval = 5,
                baselineCount: Int = 0) {
        self.itemThreshold = max(1, itemThreshold)
        self.interval = interval
        self.floor = floor
        self.lastCount = baselineCount
        self.lastFire = Date()
    }

    /// True (and advances the gate) when a partial publish is due for the
    /// current `count`. Never fires when the count didn't grow.
    public mutating func shouldPublish(count: Int, now: Date = Date()) -> Bool {
        guard count > lastCount else { return false }
        let elapsed = now.timeIntervalSince(lastFire)
        guard elapsed >= floor else { return false }
        guard count - lastCount >= itemThreshold || elapsed >= interval else { return false }
        lastCount = count
        lastFire = now
        return true
    }
}

// MARK: - iCloud KVS poke channel

/// Tiny cross-device "something new was published" signal. One roamed KVS key
/// PER NAMESPACE (`enter-space-cache-poke.media-index`, `…poke.theater`)
/// holding a JSON dict of sourceKey → last-published generation. The
/// publishing device bumps its sources' entries after every successful
/// publish (partial heartbeats included, coalesced by `RemoteSliceCache`);
/// peers observe `didChangeExternallyNotification` and re-`pull` the changed
/// sources so shelves/timelines grow WHILE a scan runs elsewhere.
///
/// Pokes are idempotent hints — no adopted-generation marker (unlike
/// MediaSourceRoaming): a spurious or replayed poke just triggers a pull
/// whose `manifest.meta` generation gate makes it a cheap no-op. Source keys
/// are deterministic across devices (Photos: SHA of remote+path; Theater:
/// remote+US+path), so the dict merges naturally. Same screenshot-mode guard
/// as every other roamed key so demo runs never touch the user's real KVS.
@MainActor
public enum RemoteCachePoke {
    private static let keyPrefix = "enter-space-cache-poke."

    public static func key(namespace: String) -> String { keyPrefix + namespace }

    /// Merge `generations` into the namespace's poke dict and sync. Called by
    /// `RemoteSliceCache` after successful publishes (already coalesced).
    public static func record(namespace: String, generations: [String: Int64]) {
        if EnterSpaceScreenshotMode.isActive { return }
        guard !generations.isEmpty else { return }
        // Read-modify-write: an empty read would drop every other source's
        // generation. A skipped poke only delays a peer's pull until the next one.
        if ICloudKVSGate.shouldAvoidOnThisThread { return }
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        var dict = decode(kvs.data(forKey: key(namespace: namespace)))
        for (sourceKey, generation) in generations { dict[sourceKey] = generation }
        guard let data = try? JSONEncoder().encode(dict) else { return }
        kvs.set(data, forKey: key(namespace: namespace))
        kvs.synchronize()
    }

    /// The namespace's current poke dict (sourceKey → generation).
    public static func generations(namespace: String) -> [String: Int64] {
        decode(NSUbiquitousKeyValueStore.gatedDefault.data(forKey: key(namespace: namespace)))
    }

    /// Namespaces whose poke key changed in an iCloud KVS
    /// `didChangeExternallyNotification` — consumers filter on this so
    /// unrelated KVS traffic is ignored (mirrors MediaSourceRoaming).
    public static func changedNamespaces(in notification: Notification) -> Set<String> {
        guard let keys = notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] else {
            return []
        }
        return Set(keys.compactMap {
            $0.hasPrefix(keyPrefix) ? String($0.dropFirst(keyPrefix.count)) : nil
        })
    }

    private static func decode(_ data: Data?) -> [String: Int64] {
        guard let data,
              let dict = try? JSONDecoder().decode([String: Int64].self, from: data) else { return [:] }
        return dict
    }
}

/// Per-consumer diff tracker over a namespace's poke dict: `changedSourceKeys`
/// returns only the sources whose poked generation moved since the last call,
/// so an observer pulls just what changed (the first call after launch counts
/// everything as changed — the pull's generation probe keeps that cheap).
@MainActor
public final class RemoteCachePokeTracker {
    private let namespace: String
    private var seen: [String: Int64] = [:]

    public init(namespace: String) {
        self.namespace = namespace
    }

    public func changedSourceKeys() -> Set<String> {
        var changed: Set<String> = []
        for (sourceKey, generation) in RemoteCachePoke.generations(namespace: namespace)
        where seen[sourceKey] != generation {
            changed.insert(sourceKey)
            seen[sourceKey] = generation
        }
        return changed
    }
}

// MARK: - Thumbnail source seam

/// Supplies JPEG bytes for an item id when publishing (platform code renders
/// them via RemoteThumbnailLoader / DiskThumbnailCache, which are iOS/macOS
/// only). Returning nil skips that item's thumbnail — the pull still works,
/// the viewer just falls back to on-the-fly generation for that one.
public nonisolated protocol RemoteThumbnailSource: Sendable {
    func thumbnailJPEG(itemID: String, remote: String, path: String) async -> Data?
}

// MARK: - Local thumbnail mirror (shared, all platforms — ENCRYPTED at rest)

/// Encrypted-at-rest disk mirror of pulled thumbnails, in the app-group cache
/// (tvOS: the app's own Caches) so the grid/viewer reads them without touching
/// the network again. Same discipline as ArtworkCache: sealed ".enc" files,
/// atomic writes, undecryptable files self-heal by deletion. NOTE: the remote
/// copies are plaintext (v2); this at-rest encryption is a device-local
/// standard, deliberately kept.
public actor RemoteThumbnailMirror {
    private let directory: URL
    private let crypto: RemoteCacheCrypto
    private let memory = NSCache<NSString, NSData>()
    /// Once-per-instance legacy sweep guard (see `sweepStaleGenerationsIfNeeded`).
    private var sweptStaleGenerations = false

    /// Render-pipeline generation, baked into every cached thumbnail's NAME —
    /// local mirror entries (`<id>@g<N>.jpg.enc`) AND remote thumbs
    /// (`RemoteSliceCache.thumbFileName`, `<id>@g<N>.jpg`). Bump it whenever
    /// the thumbnail RENDER path fixes a corruption bug so every previously
    /// cached artifact becomes a MISS and regenerates instead of persisting.
    ///
    /// Generation 2: the hand-rolled EXIF orientation transform rotated the
    /// 90° family the wrong way (orientation 6 = every portrait phone photo
    /// → sideways media everywhere). Rendering moved to
    /// `CIImage.oriented(forExifOrientation:)`, but the sideways JPEGs
    /// live on in this mirror and in every remote `.enterspace/<ns>/thumbs/`
    /// cache — the name salt orphans them all at once. Unsalted legacy local
    /// entries are swept on first access; unsalted remote thumbs are ignored
    /// by pulls (name mismatch) and deleted by the existing publish GC
    /// (its expected-name set only contains salted names).
    // g3: g2 thumbs generated before the RAF/ARW self-oriented-preview fix
    // could be DOUBLE-rotated (blob's own EXIF orientation + host bake) and
    // were published to remotes — orphan them everywhere and regenerate.
    // g4: g3 grid thumbs of Canon CR3 (R5/R6…) portrait shots were generated
    // sideways — the CMT1 orientation box wasn't read. Orphan and regenerate.
    public static let thumbGeneration = 4

    public init(directory: URL? = nil, crypto: RemoteCacheCrypto) {
        self.directory = directory ?? Self.defaultDirectory()
        self.crypto = crypto
        memory.totalCostLimit = 48 * 1024 * 1024
    }

    static func defaultDirectory() -> URL {
        #if os(tvOS)
        return TVStorage.url(.photoThumbs)
        #else
        let base: URL
        if let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id) {
            base = group.appendingPathComponent("Library/Caches", isDirectory: true)
        } else {
            base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
        }
        return base.appendingPathComponent("MediaIndexRemoteThumbs", isDirectory: true)
        #endif
    }

    /// Entry file name — SALTED with `thumbGeneration` so a render-pipeline
    /// fix instantly invalidates every stale artifact by name.
    static func entryName(_ stableID: String) -> String {
        "\(stableID)@g\(thumbGeneration).jpg.enc"
    }

    private func fileURL(_ stableID: String) -> URL {
        directory.appendingPathComponent(Self.entryName(stableID))
    }

    /// One-shot per instance: delete sealed entries from OLDER render
    /// generations (incl. the original unsalted `<id>.jpg.enc` names). They
    /// can never be read again — every lookup uses the salted current-
    /// generation name — so without this sweep the pre-fix sideways thumbs
    /// would sit on disk forever (the mirror has no LRU).
    ///
    /// DETACHED + BATCHED, never inline: the g2→g3 bump left tens of
    /// thousands of stale files, and the original synchronous delete loop
    /// ran inside this actor on the FIRST thumbnail read — every subsequent
    /// read queued behind minutes of file deletion on Apple TV storage (the
    /// "screen hasn't changed for 2 minutes" freeze). Reads never need the
    /// sweep (stale names are misses by construction), so it runs off-actor
    /// at utility priority, yielding between batches.
    private func sweepStaleGenerationsIfNeeded() {
        guard !sweptStaleGenerations else { return }
        sweptStaleGenerations = true
        let dir = directory
        let currentSuffix = "@g\(Self.thumbGeneration).jpg.enc"
        Task.detached(priority: .utility) {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
            var deleted = 0
            for name in names where name.hasSuffix(".jpg.enc") && !name.hasSuffix(currentSuffix) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
                deleted += 1
                if deleted % 200 == 0 { await Task.yield() }
            }
        }
    }

    /// Store plaintext JPEG bytes (sealed for at-rest safety).
    public func store(jpeg: Data, stableID: String) {
        sweepStaleGenerationsIfNeeded()
        guard let sealed = try? crypto.seal(jpeg) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? sealed.write(to: fileURL(stableID), options: .atomic)
        memory.setObject(jpeg as NSData, forKey: stableID as NSString, cost: jpeg.count)
    }

    /// Decrypted JPEG bytes for an item, or nil on miss.
    public func jpeg(stableID: String) -> Data? {
        sweepStaleGenerationsIfNeeded()
        if let cached = memory.object(forKey: stableID as NSString) { return cached as Data }
        let url = fileURL(stableID)
        guard let sealed = try? Data(contentsOf: url) else { return nil }
        guard let plain = try? crypto.open(sealed) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        memory.setObject(plain as NSData, forKey: stableID as NSString, cost: plain.count)
        return plain
    }

    public func has(stableID: String) -> Bool {
        sweepStaleGenerationsIfNeeded()
        return FileManager.default.fileExists(atPath: fileURL(stableID).path)
    }

    public func purgeAll() {
        memory.removeAllObjects()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Delete the DEFAULT mirror's sealed files for specific item ids —
    /// no key needed (the files are simply removed, never read). Used by the
    /// store's excluded-path repair: purged junk rows can never be queried
    /// again, so their mirrored thumbs are dead weight the mirror (which has
    /// no LRU) would otherwise keep forever. Any live mirror instance's
    /// in-memory cache may briefly retain a purged JPEG; harmless — nothing
    /// asks for a deleted item's id again.
    public nonisolated static func removeDefaultMirrorEntries(ids: [String]) {
        let directory = defaultDirectory()
        for id in ids {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(entryName(id)))
            // Pre-salt legacy name, in case the sweep hasn't run yet.
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(id + ".jpg.enc"))
        }
    }
}

// MARK: - Generic slice payload

/// One publishable slice, produced by the domain layer (Photos today, Theater
/// next): an opaque pre-encoded manifest body + the generation stamp the
/// service uses to skip no-op publishes + the thumbnails the slice references.
public nonisolated struct RemoteCacheSlice: Sendable {
    /// The source's scan generation — publishes with an unchanged generation
    /// are skipped.
    public var generation: Int64
    /// True when the slice carries no items; an empty slice never satisfies
    /// the "already published this generation" skip (so a later real slice
    /// with the same generation still ships).
    public var isEmpty: Bool
    /// Caller-encoded manifest body, uploaded verbatim as `manifest.json`.
    public var body: Data
    /// Thumbnails referenced by the slice. Drives both publish (render +
    /// upload missing ones) and GC (anything on the remote NOT in this set is
    /// stale and gets deleted best-effort).
    public var thumbs: [RemoteCacheThumbRef]

    public init(generation: Int64, isEmpty: Bool, body: Data, thumbs: [RemoteCacheThumbRef]) {
        self.generation = generation
        self.isEmpty = isEmpty
        self.body = body
        self.thumbs = thumbs
    }
}

/// Identifies one thumbnail to publish: the stable item id (also the remote
/// file name, `thumbs/<id>.jpg`) plus where the original media lives so the
/// platform `RemoteThumbnailSource` can render it.
public nonisolated struct RemoteCacheThumbRef: Sendable {
    public var id: String
    public var remote: String
    public var path: String
    public init(id: String, remote: String, path: String) {
        self.id = id; self.remote = remote; self.path = path
    }
}

#if os(tvOS)
// MARK: - What an Apple TV may publish

/// An Apple TV often holds only part of a library, so it replaces a published
/// manifest only when it can show that nothing would be lost.
nonisolated enum TVManifestGuard {
    nonisolated enum Existing {
        /// Positively verified: the remote answered and holds no manifest.
        case absent
        case manifest(Data)
        /// Could not be listed or read.
        case unknown
    }

    /// What a manifest holds: its items, and what is known about each one.
    nonisolated struct Contents {
        nonisolated struct Playlist {
            var modified: Double
            var isDeleted: Bool
            var trackKeys: Set<String>
        }
        var schema: Int
        /// Items, a show's episode files, a playlist's songs and an item's albums.
        var ids: Set<String> = []
        /// One bit per field an item has a value for.
        var fields: [String: UInt32] = [:]
        var playlists: [String: Playlist] = [:]
    }

    /// The item list of a manifest and the fields that count as content in it.
    /// A flag counts only when it is true.
    private nonisolated struct ItemList {
        var name: String
        var key: String
        var prefix = ""
        var values: [String] = []
        var flags: [String] = []
    }

    private static func lists(namespace: String) -> [ItemList]? {
        switch namespace {
        case "media-index":
            return [ItemList(name: "items", key: "id",
                         values: ["captureTS", "latitude", "longitude", "camera", "rating", "width",
                                  "height", "duration", "phash", "contentHash", "sceneLabels"],
                         flags: ["favorite", "exifDone"])]
        case "theater":
            return [ItemList(name: "entries", key: "id",
                         values: ["tmdbID", "posterPath", "backdropPath", "matchPinnedAt", "genreIDs",
                                  "duration", "width", "height"])]
        case "music":
            return [ItemList(name: "tracks", key: "path", prefix: "t:",
                         values: ["artist", "album", "albumArtist", "genre", "trackNumber", "discNumber",
                                  "year", "duration", "artworkLength"],
                         flags: ["isCompilation"]),
                    ItemList(name: "playlists", key: "id", prefix: "p:")]
        default:
            return nil
        }
    }

    private static func hasValue(_ value: Any?) -> Bool {
        switch value {
        case nil, is NSNull: return false
        case let text as String: return !text.isEmpty
        case let list as [Any]: return !list.isEmpty
        default: return true
        }
    }

    /// The contents of a manifest body, or nil when it cannot be read in full.
    static func contents(of body: Data, namespace: String) -> Contents? {
        guard let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              let schema = root["schemaVersion"] as? Int,
              let lists = lists(namespace: namespace) else { return nil }
        var result = Contents(schema: schema)
        let separator = "\u{1F}"
        for list in lists {
            guard let items = root[list.name] as? [[String: Any]] else { return nil }
            for item in items {
                guard let id = item[list.key] as? String else { return nil }
                let itemKey = list.prefix + id
                result.ids.insert(itemKey)

                var mask: UInt32 = 0
                for (bit, field) in list.values.enumerated() where hasValue(item[field]) {
                    mask |= 1 << bit
                }
                for (bit, flag) in list.flags.enumerated() where item[flag] as? Bool == true {
                    mask |= 1 << (list.values.count + bit)
                }
                if mask != 0 { result.fields[itemKey, default: 0] |= mask }

                for file in item["episodeFiles"] as? [[String: Any]] ?? [] {
                    guard let remote = file["remote"] as? String,
                          let path = file["fullPath"] as? String else { return nil }
                    var parts = [itemKey, remote, path]
                    // One file split into episodes is several items.
                    if let start = file["segmentStart"] as? Double {
                        parts.append("@\(Int(start.rounded()))")
                    }
                    result.ids.insert(parts.joined(separator: separator))
                }
                for album in item["albums"] as? [[String: Any]] ?? [] {
                    guard let title = album["title"] as? String else { return nil }
                    let origin = album["origin"] as? String ?? ""
                    result.ids.insert([itemKey, "album", origin, title].joined(separator: separator))
                }
                if list.name == "playlists" {
                    guard let tracks = item["tracks"] as? [String],
                          let modified = item["modified"] as? Double else { return nil }
                    let keys = Set(tracks.map { itemKey + separator + $0 })
                    result.ids.formUnion(keys)
                    result.playlists[itemKey] = Contents.Playlist(
                        modified: modified, isDeleted: item["isDeleted"] as? Bool == true,
                        trackKeys: keys)
                }
            }
        }
        return result
    }

    static func mayPublish(_ body: Data, over existing: Existing,
                           namespace: String, schemaVersion: Int) -> Bool {
        // An empty manifest has nothing to share and stops peers scanning.
        guard let new = contents(of: body, namespace: namespace), !new.ids.isEmpty else { return false }
        switch existing {
        case .absent:
            return true
        case .unknown:
            return false
        case .manifest(let data):
            guard let old = contents(of: data, namespace: namespace),
                  old.schema <= schemaVersion else { return false }
            var missing = old.ids.subtracting(new.ids)
            for (key, before) in old.playlists {
                guard let after = new.playlists[key], after.isDeleted != before.isDeleted else { continue }
                // Deleting, or bringing back, takes a newer change.
                guard after.modified > before.modified else { return false }
                if after.isDeleted { missing.subtract(before.trackKeys) }
            }
            return missing.isEmpty && old.fields.allSatisfy { key, mask in
                (new.fields[key] ?? 0) & mask == mask
            }
        }
    }
}
#endif

// MARK: - Generic service

/// The generic publish/pull service — one instance PER NAMESPACE ("media-index"
/// for Photos; Theater constructs its own with namespace "theater"). Actor
/// serialization keeps all network I/O off the main thread at low QoS, and a
/// per-source debounce collapses bursts of publish calls.
///
/// Everything domain-specific stays with the caller: the manifest body is
/// opaque `Data` (encode/decode your own Codable), publish takes a `makeSlice`
/// producer, pull takes an `apply` merger.
public actor RemoteSliceCache {

    private let namespace: String
    private let schemaVersion: Int
    private let transport: RemoteIndexTransport
    private let thumbnailSource: RemoteThumbnailSource?
    private let mirror: RemoteThumbnailMirror

    /// Debounce bookkeeping: a pending scheduled task per source, so rapid
    /// re-scans coalesce into one upload.
    private var pendingPublish: [String: Task<Void, Never>] = [:]
    /// generation we last successfully published per source — skip no-op work.
    private var publishedGeneration: [String: Int64] = [:]
    /// generation the last LIGHT (mid-scan heartbeat) publish shipped per
    /// source. Tracked separately from `publishedGeneration` so the FINAL
    /// `.full` publish of the same content still runs (it owes the thumbnail
    /// upload + GC the light publishes skipped).
    private var lightPublishedGeneration: [String: Int64] = [:]
    /// generation we last merged on pull per source — skip re-merging.
    private var pulledGeneration: [String: Int64] = [:]
    /// Poke coalescing: sourceKey → generation not yet announced to iCloud
    /// KVS, plus the flush bookkeeping (at most one KVS write per
    /// `pokeMinInterval` per namespace — this actor IS per-namespace).
    private var pendingPokes: [String: Int64] = [:]
    private var lastPokeAt = Date.distantPast
    private var pokeFlushTask: Task<Void, Never>?
    /// sources whose legacy v1 `.enc` artifacts we already tried to delete
    /// this run (cleanup is idempotent but not free — once per launch is fine).
    private var legacyCleaned: Set<String> = []

    private static let log = os.Logger(subsystem: "com.blaineam.enterspace", category: "RemoteSliceCache")
    private static let debounceNanos: UInt64 = 4_000_000_000 // 4s coalescing window
    /// Upper bound on remote deletes per publish (thumb GC + legacy cleanup) —
    /// keeps a pathological listing from turning publish into a delete storm.
    private static let maxDeletesPerPublish = 512
    /// Minimum spacing between iCloud KVS poke writes for this namespace —
    /// heartbeat publishes coalesce into one poke per window (KVS has a
    /// 1 MB / 1024-key quota and syncs lazily; spamming it buys nothing).
    private static let pokeMinInterval: TimeInterval = 20

    /// - Parameters:
    ///   - namespace: scopes the on-remote folder — files live under
    ///     `<sourcePath>/.enterspace/<namespace>/`.
    ///   - schemaVersion: the caller's current manifest schema; pulls skip
    ///     manifests stamped with a NEWER schema (published by a newer app).
    ///   - thumbnailSource: platform hook that yields thumbnail JPEGs to
    ///     publish; nil disables thumbnail upload (metadata-only cache).
    ///   - mirror: the encrypted local mirror pulled thumbnails land in.
    public init(
        namespace: String,
        schemaVersion: Int,
        transport: RemoteIndexTransport = RcloneRemoteIndexTransport(),
        thumbnailSource: RemoteThumbnailSource? = nil,
        mirror: RemoteThumbnailMirror
    ) {
        self.namespace = namespace
        self.schemaVersion = schemaVersion
        self.transport = transport
        self.thumbnailSource = thumbnailSource
        self.mirror = mirror
    }

    // MARK: Path helpers

    private static let folder = ".enterspace"

    /// Remote thumb file name for an item id — the ONE builder shared by
    /// publish (upload + exists-skip), GC's expected-name set, and pull
    /// fetches. Salted with `RemoteThumbnailMirror.thumbGeneration`: bumping
    /// the generation orphans every previously published thumb (the
    /// sideways-orientation batch) — pulls simply miss them and the very GC
    /// expected-set below deletes them on the next full publish, because a
    /// stale-generation name can never appear among the expected names.
    static func thumbFileName(_ stableID: String) -> String {
        "\(stableID)@g\(RemoteThumbnailMirror.thumbGeneration).jpg"
    }

    private static let manifestName = "manifest.json"
    private static let metaName = "manifest.meta"
    private static let thumbsDir = "thumbs"
    // Legacy v1 (encrypted) artifact names at the `.enterspace/` ROOT —
    // deleted opportunistically on publish, never read.
    private static let legacyManifestName = "manifest.json.enc"
    private static let legacyMetaName = "manifest.meta"
    private static let legacyThumbSuffix = ".jpg.enc"

    private static func normalized(_ path: String) -> String {
        var p = path
        while p.hasPrefix("/") { p = String(p.dropFirst()) }
        while p.hasSuffix("/") { p = String(p.dropLast()) }
        return p
    }

    /// `<sourcePath>/.enterspace` — v1 lived here; v2 namespaces below it.
    private static func hiddenRoot(sourcePath: String) -> String {
        let base = normalized(sourcePath)
        return base.isEmpty ? folder : "\(base)/\(folder)"
    }

    /// `<sourcePath>/.enterspace/<namespace>` — this instance's file root.
    private func cacheRoot(sourcePath: String) -> String {
        "\(Self.hiddenRoot(sourcePath: sourcePath))/\(namespace)"
    }

    private func scratchDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteIndexCache", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Publish

    /// Debounced publish: build the slice via `makeSlice`, upload the plain
    /// manifest + meta probe + (in `.full` mode) any new thumbnails to
    /// `remote:<path>/.enterspace/<namespace>/`. Collapses bursts (a full
    /// multi-source scan, mid-scan heartbeats) into one upload per source, and
    /// skips entirely when the generation is unchanged since the last publish.
    /// A later schedule replaces a pending one, so the FINAL `.full` publish
    /// at scan completion always supersedes any still-pending heartbeat.
    public func schedulePublish(
        sourceKey: String, remote: String, sourcePath: String,
        mode: RemoteCachePublishMode = .full,
        makeSlice: @escaping @Sendable () async throws -> RemoteCacheSlice
    ) {
        guard RemoteIndexCachePreferences.isEnabled(remote: remote) else { return }
        pendingPublish[sourceKey]?.cancel()
        pendingPublish[sourceKey] = Task(priority: .background) { [weak self] in
            try? await Task.sleep(nanoseconds: Self.debounceNanos)
            if Task.isCancelled { return }
            await self?.publishNow(sourceKey: sourceKey, remote: remote,
                                   sourcePath: sourcePath, mode: mode, makeSlice: makeSlice)
        }
    }

    /// Immediate (non-debounced) publish — used by tests and explicit "sync now".
    public func publishNow(
        sourceKey: String, remote: String, sourcePath: String,
        mode: RemoteCachePublishMode = .full,
        makeSlice: @Sendable () async throws -> RemoteCacheSlice
    ) async {
        guard RemoteIndexCachePreferences.isEnabled(remote: remote) else { return }
        do {
            let slice = try await makeSlice()
            // Skip if we already published this generation and it's non-empty.
            // A light publish also skips its OWN last generation, but a full
            // publish deliberately does NOT consult the light map — it still
            // owes thumbnails + GC for content a heartbeat already shipped.
            if !slice.isEmpty {
                if publishedGeneration[sourceKey] == slice.generation { return }
                if mode == .light, lightPublishedGeneration[sourceKey] == slice.generation { return }
            }

            let scratch = try scratchDir()
            defer { try? FileManager.default.removeItem(at: scratch) }

            #if os(tvOS)
            let existing = await tvExistingManifest(remote: remote, sourcePath: sourcePath,
                                                    scratch: scratch)
            guard TVManifestGuard.mayPublish(slice.body, over: existing, namespace: namespace,
                                             schemaVersion: schemaVersion) else {
                if case .unknown = existing {
                    tvEvidenceLog("[Publish] skipped namespace=\(namespace) existing=unreadable")
                } else {
                    tvEvidenceLog("[Publish] skipped namespace=\(namespace) existing=holds-more")
                }
                return
            }
            #endif

            // 1) Upload the plaintext manifest body.
            let manifestLocal = scratch.appendingPathComponent(Self.manifestName)
            try slice.body.write(to: manifestLocal, options: .atomic)
            let root = cacheRoot(sourcePath: sourcePath)
            try await transport.upload(
                localPath: manifestLocal.path,
                remote: remote,
                remotePath: "\(root)/\(Self.manifestName)")

            // 2) Upload the tiny plaintext meta probe (after the manifest, so
            //    a probe generation always implies the manifest is in place).
            let meta = RemoteCacheMeta(schemaVersion: schemaVersion,
                                       generation: slice.generation)
            let metaLocal = scratch.appendingPathComponent(Self.metaName)
            try JSONEncoder().encode(meta).write(to: metaLocal, options: .atomic)
            try await transport.upload(
                localPath: metaLocal.path,
                remote: remote,
                remotePath: "\(root)/\(Self.metaName)")

            // 3) Thumbnails — best-effort, one at a time, background QoS.
            //    LIGHT (heartbeat) publishes skip these entirely — rendering +
            //    uploading thumbs mid-scan would starve the scan itself; the
            //    final full publish ships them.
            //
            //    WHAT to upload is decided by listing the REMOTE thumbs dir —
            //    the actual source of truth. The local mirror used to be the
            //    proxy ("mirrored ⇒ already uploaded"), but the mirror is now
            //    also fed by the grid's locally generated thumbs and the
            //    proactive backfill pass, neither of which has uploaded
            //    anything — skipping on mirror presence would leave the
            //    published set permanently incomplete. A failed listing
            //    (offline, permissions, or a fresh namespace with no thumbs
            //    dir yet) falls back to the old mirror proxy so a transient
            //    error never triggers a mass re-upload.
            //
            //    WHERE the JPEG comes from is mirror-first: a mirror-sealed
            //    thumb (pulled, grid- or backfill-generated) uploads as-is
            //    with zero regeneration; only true misses hit the (network-
            //    heavy) thumbnailSource render path.
            if mode == .full, let thumbnailSource {
                var remoteExisting: Set<String>?
                do {
                    remoteExisting = Set(try await transport.listFileNames(
                        remote: remote, remotePath: "\(root)/\(Self.thumbsDir)"))
                } catch {
                    remoteExisting = nil
                }
                for thumb in slice.thumbs {
                    if Task.isCancelled { break }
                    if let remoteExisting {
                        if remoteExisting.contains(Self.thumbFileName(thumb.id)) { continue }
                    } else if await mirror.has(stableID: thumb.id) {
                        continue
                    }
                    var fromMirror = true
                    var jpeg = await mirror.jpeg(stableID: thumb.id)
                    if jpeg == nil {
                        fromMirror = false
                        jpeg = await thumbnailSource.thumbnailJPEG(
                            itemID: thumb.id, remote: thumb.remote, path: thumb.path)
                    }
                    guard let jpeg else { continue }
                    do {
                        let thumbLocal = scratch.appendingPathComponent(Self.thumbFileName(thumb.id))
                        try jpeg.write(to: thumbLocal, options: .atomic)
                        try await transport.upload(
                            localPath: thumbLocal.path,
                            remote: remote,
                            remotePath: "\(root)/\(Self.thumbsDir)/\(Self.thumbFileName(thumb.id))")
                        try? FileManager.default.removeItem(at: thumbLocal)
                        if !fromMirror {
                            await mirror.store(jpeg: jpeg, stableID: thumb.id)
                        }
                    } catch {
                        // A single thumbnail failure never fails the publish.
                        Self.log.debug("thumb upload skipped for \(LogRedaction.text(thumb.id), privacy: .public)")
                    }
                }
            }

            switch mode {
            case .full: publishedGeneration[sourceKey] = slice.generation
            case .light: lightPublishedGeneration[sourceKey] = slice.generation
            }
            // The publisher holds this content by definition — seed the pull
            // bookkeeping so its own poke never triggers a self re-download.
            pulledGeneration[sourceKey] = slice.generation
            Self.log.info("published \(LogRedaction.text(self.namespace), privacy: .public) slice gen \(slice.generation) (\(slice.thumbs.count) items, \(LogRedaction.text(mode == .light ? "light" : "full"), privacy: .public)) for \(LogRedaction.text(remote), privacy: .public)")

            // Poke peers through iCloud KVS (coalesced) so they re-pull this
            // source without waiting for a launch/foreground probe.
            queuePoke(sourceKey: sourceKey, generation: slice.generation)

            // 4) Best-effort housekeeping: GC stale thumbnails + purge the
            //    short-lived v1 encrypted artifacts. Never fails the publish.
            //    FULL publishes only — a heartbeat slice is a partial item
            //    set, so GC against it would delete thumbs that are still
            //    live, and the extra remote listing would weigh the scan down.
            // Never from an Apple TV: it deletes nothing on a remote.
            #if !os(tvOS)
            if mode == .full {
                await collectGarbage(sourceKey: sourceKey, remote: remote,
                                     sourcePath: sourcePath, slice: slice)
            }
            #endif
        } catch {
            Self.log.error("publish (\(LogRedaction.text(self.namespace), privacy: .public)) failed for \(LogRedaction.text(remote), privacy: .public): \(LogRedaction.text(String(describing: error)), privacy: .public)")
        }
    }

    #if os(tvOS)
    /// The manifest now on the remote. A failed download alone proves
    /// nothing, so absence is confirmed by listing its folder, or the nearest
    /// parent that can be listed.
    private func tvExistingManifest(remote: String, sourcePath: String,
                                    scratch: URL) async -> TVManifestGuard.Existing {
        let root = cacheRoot(sourcePath: sourcePath)
        let local = scratch.appendingPathComponent("existing-" + Self.manifestName)
        do {
            try await transport.download(
                remote: remote, remotePath: "\(root)/\(Self.manifestName)", localPath: local.path)
            guard let data = try? Data(contentsOf: local) else { return .unknown }
            return .manifest(data)
        } catch {
            let levels = [
                (folder: root, child: Self.manifestName),
                (folder: Self.hiddenRoot(sourcePath: sourcePath), child: namespace),
                (folder: Self.normalized(sourcePath), child: Self.folder),
            ]
            for level in levels {
                guard let names = try? await transport.listEntryNames(
                    remote: remote, remotePath: level.folder) else { continue }
                return names.contains(level.child) ? .unknown : .absent
            }
            return .unknown
        }
    }
    #endif

    // MARK: - Poke coalescing

    /// Record a just-published generation for the poke channel and flush —
    /// immediately when the namespace hasn't poked in `pokeMinInterval`,
    /// otherwise via a single trailing task at the window's end (so a burst
    /// of heartbeat publishes across sources becomes ONE KVS write).
    private func queuePoke(sourceKey: String, generation: Int64) {
        pendingPokes[sourceKey] = generation
        let elapsed = Date().timeIntervalSince(lastPokeAt)
        if elapsed >= Self.pokeMinInterval {
            flushPokes()
        } else if pokeFlushTask == nil {
            let delay = Self.pokeMinInterval - elapsed
            pokeFlushTask = Task(priority: .background) { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
                if Task.isCancelled { return }
                await self?.flushPokesFromTimer()
            }
        }
    }

    private func flushPokesFromTimer() {
        pokeFlushTask = nil
        flushPokes()
    }

    private func flushPokes() {
        pokeFlushTask?.cancel()
        pokeFlushTask = nil
        guard !pendingPokes.isEmpty else { return }
        let batch = pendingPokes
        pendingPokes = [:]
        lastPokeAt = Date()
        let namespace = namespace
        Task(priority: .utility) { @MainActor in
            RemoteCachePoke.record(namespace: namespace, generations: batch)
        }
    }

    /// Delete remote thumbnails whose id is no longer referenced by the just-
    /// published slice, plus (once per launch, per source) the legacy v1
    /// `.enc` files at the `.enterspace/` root. Bounded, best-effort, low QoS:
    /// a failed listing skips GC entirely — absence of information is never
    /// treated as staleness.
    private func collectGarbage(sourceKey: String, remote: String,
                                sourcePath: String, slice: RemoteCacheSlice) async {
        var deleteBudget = Self.maxDeletesPerPublish
        let root = cacheRoot(sourcePath: sourcePath)

        // Stale thumbs in OUR namespace: name not derived from a live id at
        // the CURRENT render generation — covers deleted items AND every
        // pre-salt / older-generation artifact (e.g. the sideways-orientation
        // batch), which by construction never match a current expected name.
        do {
            let expected = Set(slice.thumbs.map { Self.thumbFileName($0.id) })
            let listed = try await transport.listFileNames(
                remote: remote, remotePath: "\(root)/\(Self.thumbsDir)")
            for name in listed where !expected.contains(name) {
                if Task.isCancelled || deleteBudget <= 0 { break }
                deleteBudget -= 1
                try? await transport.deleteFile(
                    remote: remote, remotePath: "\(root)/\(Self.thumbsDir)/\(name)")
            }
        } catch {
            // Listing failed (offline, permissions, no thumbs dir yet) — skip.
            Self.log.debug("thumb GC skipped for \(LogRedaction.text(remote), privacy: .public)")
        }

        // Legacy v1 cleanup (media-index shipped one encrypted generation at
        // the `.enterspace/` root). Cheap, once per launch per source.
        guard !legacyCleaned.contains(sourceKey), deleteBudget > 0 else { return }
        legacyCleaned.insert(sourceKey)
        let hidden = Self.hiddenRoot(sourcePath: sourcePath)
        try? await transport.deleteFile(
            remote: remote, remotePath: "\(hidden)/\(Self.legacyManifestName)")
        try? await transport.deleteFile(
            remote: remote, remotePath: "\(hidden)/\(Self.legacyMetaName)")
        if let legacyThumbs = try? await transport.listFileNames(
            remote: remote, remotePath: "\(hidden)/\(Self.thumbsDir)") {
            for name in legacyThumbs where name.hasSuffix(Self.legacyThumbSuffix) {
                if Task.isCancelled || deleteBudget <= 0 { break }
                deleteBudget -= 1
                try? await transport.deleteFile(
                    remote: remote, remotePath: "\(hidden)/\(Self.thumbsDir)/\(name)")
            }
        }
    }

    // MARK: - Pull

    /// Download the source's manifest (if present) and hand the plaintext body
    /// to `apply` for domain-specific decoding + merging. `apply` returns the
    /// merged item count plus the manifest's generation (used for skip
    /// bookkeeping). Absence of the namespace folder is a graceful no-op —
    /// that also covers remotes that only ever saw the v1 encrypted layout.
    /// Returns the number of items merged (0 when nothing to do). Thumbnails
    /// are NOT pulled eagerly here — call `prefetchThumbnails` (background) or
    /// let the viewer fetch lazily via `thumbnail(stableID:remote:sourcePath:)`.
    @discardableResult
    public func pull(
        sourceKey: String, remote: String, sourcePath: String,
        apply: @Sendable (Data) async throws -> (merged: Int, generation: Int64)
    ) async -> Int {
        guard RemoteIndexCachePreferences.isEnabled(remote: remote) else { return 0 }
        do {
            let root = cacheRoot(sourcePath: sourcePath)
            let scratch = try scratchDir()
            defer { try? FileManager.default.removeItem(at: scratch) }

            // Cheap probe: skip the (large) manifest download when we've already
            // merged this generation. Missing meta → treat as "maybe present"
            // and fall through to the manifest fetch (absence handled below).
            if let meta = try? await downloadMeta(remote: remote, root: root, scratch: scratch) {
                if pulledGeneration[sourceKey] == meta.generation { return 0 }
                if meta.schemaVersion > schemaVersion { return 0 }
            }

            let manifestLocal = scratch.appendingPathComponent(Self.manifestName)
            do {
                try await transport.download(
                    remote: remote,
                    remotePath: "\(root)/\(Self.manifestName)",
                    localPath: manifestLocal.path)
            } catch {
                // No v2 cache yet (fresh source, v1-only remote, or the
                // publishing device hasn't run) → graceful no-op.
                return 0
            }

            guard let body = try? Data(contentsOf: manifestLocal) else { return 0 }
            let (merged, generation) = try await apply(body)
            pulledGeneration[sourceKey] = generation
            Self.log.info("pulled \(LogRedaction.text(self.namespace), privacy: .public) slice gen \(generation), merged \(merged) items for \(LogRedaction.text(remote), privacy: .public)")
            return merged
        } catch let interrupted as RemoteSliceMergeInterrupted {
            // The merge stopped part-way (the app is suspending). What it
            // merged is committed, but the generation is NOT recorded: doing
            // so made every later pull in this process, and on Apple TV every
            // later launch, skip the manifest as "already merged" with the
            // rest of it never applied.
            Self.log.info("pull (\(LogRedaction.text(self.namespace), privacy: .public)) interrupted for \(LogRedaction.text(remote), privacy: .public) after \(interrupted.merged) items; will resume on the next pull")
            return interrupted.merged
        } catch {
            Self.log.error("pull (\(LogRedaction.text(self.namespace), privacy: .public)) failed for \(LogRedaction.text(remote), privacy: .public): \(LogRedaction.text(String(describing: error)), privacy: .public)")
            return 0
        }
    }

    /// The generation last merged for a source in this process, if any.
    public func lastPulledGeneration(sourceKey: String) -> Int64? {
        pulledGeneration[sourceKey]
    }

    /// Tell the cache which generation a source's local rows already hold,
    /// from a record the caller kept across launches. `pull` then skips the
    /// manifest download and merge when the remote is still at that
    /// generation. Never replaces a value learned in this process.
    public func rememberPulledGeneration(_ generation: Int64, sourceKey: String) {
        if pulledGeneration[sourceKey] == nil { pulledGeneration[sourceKey] = generation }
    }

    private func downloadMeta(remote: String, root: String, scratch: URL) async throws -> RemoteCacheMeta {
        let metaLocal = scratch.appendingPathComponent(Self.metaName)
        try await transport.download(
            remote: remote, remotePath: "\(root)/\(Self.metaName)", localPath: metaLocal.path)
        let data = try Data(contentsOf: metaLocal)
        return try JSONDecoder().decode(RemoteCacheMeta.self, from: data)
    }

    // MARK: - Thumbnails (pull side)

    /// Thumbnail JPEG for an item — local (encrypted) mirror first, else pull
    /// the plain thumb from the remote, mirror it, and return. Feeds the
    /// grid/viewer on every platform (this is tvOS's ONLY thumbnail path).
    public func thumbnail(stableID: String, remote: String, sourcePath: String) async -> Data? {
        if let local = await mirror.jpeg(stableID: stableID) { return local }
        do {
            let root = cacheRoot(sourcePath: sourcePath)
            let scratch = try scratchDir()
            defer { try? FileManager.default.removeItem(at: scratch) }
            let local = scratch.appendingPathComponent(Self.thumbFileName(stableID))
            try await transport.download(
                remote: remote,
                remotePath: "\(root)/\(Self.thumbsDir)/\(Self.thumbFileName(stableID))",
                localPath: local.path)
            guard let jpeg = try? Data(contentsOf: local) else { return nil }
            await mirror.store(jpeg: jpeg, stableID: stableID)
            return jpeg
        } catch {
            return nil
        }
    }

    /// Background prefetch of every thumbnail referenced by a pulled source, so
    /// the viewer scrolls without per-cell network. Cancellable; low QoS.
    public func prefetchThumbnails(remote: String, sourcePath: String, ids: [String]) async {
        guard RemoteIndexCachePreferences.isEnabled(remote: remote) else { return }
        for id in ids {
            if Task.isCancelled { return }
            if await mirror.has(stableID: id) { continue }
            _ = await thumbnail(stableID: id, remote: remote, sourcePath: sourcePath)
        }
    }
}

/// Thrown by a `RemoteSliceCache.pull` `apply` closure whose merge stopped
/// before the whole manifest was applied. `pull` returns `merged` and leaves
/// the manifest's generation unrecorded, so the next pull runs it again.
public nonisolated struct RemoteSliceMergeInterrupted: Error, Sendable {
    public let merged: Int
    public init(merged: Int) { self.merged = merged }
}

// MARK: - Photos/Media-Index wrapper

/// Thin typed facade over `RemoteSliceCache` for the Photos media index —
/// keeps the original call-site API (`schedulePublish(source:)`, `pull(source:)`,
/// `thumbnail(...)`) so PhotosLibraryCoordinator is untouched. Encodes /
/// decodes `RemoteCacheManifest` and bridges to `MediaIndexStore`'s
/// exportSlice / importSlice.
///
/// THEATER ADOPTION PATTERN: construct a `RemoteSliceCache` with
/// `namespace: "theater"`, your own schema version, your own
/// `RemoteThumbnailMirror` (own directory + key), then mirror this wrapper
/// with your own Codable manifest in `makeSlice` / `apply`.
public nonisolated struct RemoteIndexCache: Sendable {

    /// The on-remote namespace for the Photos media index:
    /// `<sourcePath>/.enterspace/media-index/`.
    public static let namespace = "media-index"

    private let store: MediaIndexStore
    private let core: RemoteSliceCache
    private let mirror: RemoteThumbnailMirror

    /// - Parameters:
    ///   - key: the HKDF-derived cache key (from
    ///     `MediaIndexStore.remoteCacheKey()`, resolved on the main actor) —
    ///     used ONLY to encrypt the local thumbnail mirror at rest.
    ///   - thumbnailSource: platform hook that yields thumbnail JPEGs to
    ///     publish; nil disables thumbnail upload (metadata-only cache).
    public init(
        store: MediaIndexStore,
        key: SymmetricKey,
        transport: RemoteIndexTransport = RcloneRemoteIndexTransport(),
        thumbnailSource: RemoteThumbnailSource? = nil,
        mirror: RemoteThumbnailMirror? = nil
    ) {
        self.store = store
        let resolvedMirror = mirror ?? RemoteThumbnailMirror(crypto: RemoteCacheCrypto(key: key))
        self.mirror = resolvedMirror
        self.core = RemoteSliceCache(
            namespace: Self.namespace,
            schemaVersion: RemoteCacheManifest.currentSchemaVersion,
            transport: transport,
            thumbnailSource: thumbnailSource,
            mirror: resolvedMirror
        )
    }

    /// The shared local thumbnail mirror so the grid/viewer can read pulled
    /// thumbnails without re-fetching.
    public var thumbnailMirror: RemoteThumbnailMirror { mirror }

    /// Debounced publish of the source's index slice (see `RemoteSliceCache`).
    public func schedulePublish(source: MediaIndexSource) async {
        let store = store
        await core.schedulePublish(
            sourceKey: source.id, remote: source.remote, sourcePath: source.path,
            makeSlice: { try await Self.makeSlice(store: store, sourceID: source.id) })
    }

    /// Immediate (non-debounced) publish — used by tests and explicit "sync now".
    public func publishNow(source: MediaIndexSource) async {
        let store = store
        await core.publishNow(
            sourceKey: source.id, remote: source.remote, sourcePath: source.path,
            makeSlice: { try await Self.makeSlice(store: store, sourceID: source.id) })
    }

    /// Mid-scan heartbeat publish: ship whatever the store holds for the
    /// source RIGHT NOW as a light (manifest+meta only) slice, so peer
    /// devices' timelines grow while the scan is still running. Partial
    /// slices are additive-safe — `importSlice` never deletes — and carry a
    /// synthetic NEGATIVE generation (see `partialGeneration`) so they can
    /// never be mistaken for (or suppress) the real completion publish.
    public func schedulePublishPartial(source: MediaIndexSource) async {
        let store = store
        await core.schedulePublish(
            sourceKey: source.id, remote: source.remote, sourcePath: source.path,
            mode: .light,
            makeSlice: { try await Self.makePartialSlice(store: store, sourceID: source.id) })
    }

    private static func makeSlice(store: MediaIndexStore, sourceID: String) async throws -> RemoteCacheSlice {
        let manifest = try await store.exportSlice(sourceID: sourceID)
        return try slice(for: manifest)
    }

    private static func makePartialSlice(store: MediaIndexStore, sourceID: String) async throws -> RemoteCacheSlice {
        var manifest = try await store.exportSlice(sourceID: sourceID)
        // Mid-scan the store still reports the PREVIOUS completed scan's
        // generation (the new one lands with setScanState at the end), so a
        // partial slice stamped with it would be skipped as "already
        // published" by us and "already merged" by every peer. Restamp with a
        // count-derived partial generation — the manifest body too, so the
        // pull side's bookkeeping stays consistent with the meta probe.
        manifest.generation = partialGeneration(
            base: manifest.generation, itemCount: manifest.items.count)
        return try slice(for: manifest)
    }

    private static func slice(for manifest: RemoteCacheManifest) throws -> RemoteCacheSlice {
        RemoteCacheSlice(
            generation: manifest.generation,
            isEmpty: manifest.items.isEmpty,
            body: try JSONEncoder().encode(manifest),
            thumbs: manifest.items.map {
                RemoteCacheThumbRef(id: $0.id, remote: $0.remote, path: $0.path)
            })
    }

    /// Synthetic generation for a partial (mid-scan) slice: NEGATIVE — real
    /// scan generations are strictly positive, so a partial stamp can never
    /// collide with one — and derived from (last completed generation, item
    /// count), so each heartbeat that actually grew the index produces a new
    /// value and peers' equality-based skip logic re-pulls it.
    static func partialGeneration(base: Int64, itemCount: Int) -> Int64 {
        -((base &* 1_000_000) &+ Int64(itemCount % 1_000_000) &+ 1)
    }

    /// Pull + merge the source's slice; returns the merged item count.
    @discardableResult
    public func pull(source: MediaIndexSource) async -> Int {
        let store = store
        return await core.pull(
            sourceKey: source.id, remote: source.remote, sourcePath: source.path,
            apply: { body in
                let manifest = try JSONDecoder().decode(RemoteCacheManifest.self, from: body)
                let outcome = try await store.mergeSlice(manifest, sourceID: source.id)
                let merged = outcome.changed
                // Timelapse auto-albums are not published in slices — each
                // device re-derives them from the merged rows (capture
                // dates, dimensions, camera all ride the manifest), so
                // viewer-only devices (Apple TV) get identical albums under
                // identical deterministic ids. Best-effort: an album rebuild
                // hiccup must not fail the pull.
                if merged > 0 {
                    _ = try? await store.rebuildTimelapseAlbums(sourceID: source.id)
                }
                guard outcome.complete else { throw RemoteSliceMergeInterrupted(merged: merged) }
                return (merged: merged, generation: manifest.generation)
            })
    }

    /// `pull`, for a caller that records what it merged across launches.
    /// `knownGeneration` is the generation the local rows for this source
    /// already hold; when the remote is still at it, nothing is downloaded.
    /// Returns the merged count and the generation now held (nil when no
    /// manifest was merged in this process and none was known).
    public func pull(source: MediaIndexSource, knownGeneration: Int64?) async -> (merged: Int, generation: Int64?) {
        if let knownGeneration {
            await core.rememberPulledGeneration(knownGeneration, sourceKey: source.id)
        }
        let merged = await pull(source: source)
        return (merged, await core.lastPulledGeneration(sourceKey: source.id))
    }

    /// Thumbnail JPEG for an item — mirror-first, then remote. See core.
    public func thumbnail(stableID: String, remote: String, sourcePath: String) async -> Data? {
        await core.thumbnail(stableID: stableID, remote: remote, sourcePath: sourcePath)
    }

    /// Background prefetch of pulled thumbnails. See core.
    public func prefetchThumbnails(source: MediaIndexSource, ids: [String]) async {
        await core.prefetchThumbnails(remote: source.remote, sourcePath: source.path, ids: ids)
    }
}

#endif // !FILE_PROVIDER_EXTENSION
