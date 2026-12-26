//
//  TheaterLibraryModel.swift
//  EnterSpaceShared
//
//  Value types for the Theater media-center library (Phase E of
//  docs/PHOTOS-AND-THEATER-PLAN.md): identified movies/episodes, shows,
//  match state awaiting TMDB resolution, and the user-correction
//  ("Fix match…") override store.
//
//  Everything here is platform-neutral Foundation code — it compiles for
//  iOS, macOS, and tvOS with no UI-framework dependencies. Types are
//  explicitly `nonisolated` because the tvOS target builds with
//  SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor.
//

import Foundation

/// What a library entry is once identified.
nonisolated public enum TheaterMediaKind: String, Codable, Sendable {
    case movie
    case episode
}

// MARK: - Match

/// A single library file's identification state: the locally-parsed
/// candidate, the TMDB id it resolved to (if any), how confident the
/// resolver was, and whether the user pinned the match by hand.
nonisolated public struct TheaterMatch: Codable, Equatable, Sendable {

    /// What the filename / .nfo parsing produced.
    public var candidate: MediaNameParser.Candidate

    /// TMDB id of the movie — or, for episodes, of the SHOW. Season and
    /// episode numbers travel in `candidate`; the concrete episode record
    /// is fetched via `TMDBClient.season(showID:seasonNumber:)`.
    public var tmdbID: Int?

    /// 0…1. 1.0 for .nfo-declared ids and user overrides; search-resolved
    /// matches carry the score from `TheaterScanner.matchConfidence`.
    public var confidence: Double

    /// True when the id came from the user's "Fix match…" correction, so
    /// rescans and re-resolves must never clobber it.
    public var userOverride: Bool

    /// A match still waiting on a TMDB search round-trip.
    public var needsResolution: Bool { tmdbID == nil }

    public init(candidate: MediaNameParser.Candidate,
                tmdbID: Int? = nil,
                confidence: Double = 0,
                userOverride: Bool = false) {
        self.candidate = candidate
        self.tmdbID = tmdbID
        self.confidence = confidence
        self.userOverride = userOverride
    }
}

// MARK: - Items & shows

/// One playable file in the Theater library.
nonisolated public struct TheaterItem: Identifiable, Equatable, Sendable {
    public var remote: String
    /// Path relative to the linked source folder root.
    public var path: String
    public var size: Int64
    public var modified: Date?
    public var kind: TheaterMediaKind
    public var match: TheaterMatch
    /// Metadata parsed from a sibling/same-stem .nfo, when one existed.
    public var nfo: NFOMetadata?

    /// Stable identity across rescans — the same key the override store uses.
    public var id: String { TheaterMatchOverrideKey.make(remote: remote, path: path) }

    public init(remote: String, path: String, size: Int64, modified: Date? = nil,
                kind: TheaterMediaKind, match: TheaterMatch, nfo: NFOMetadata? = nil) {
        self.remote = remote
        self.path = path
        self.size = size
        self.modified = modified
        self.kind = kind
        self.match = match
        self.nfo = nfo
    }
}

/// A TV show grouping produced by the scanner: episodes bucketed by show
/// directory (or, for flat layouts, by normalized show title + year).
nonisolated public struct TheaterShow: Equatable, Sendable {
    public var title: String
    public var year: Int?
    /// TMDB id of the show, when a tvshow.nfo declared one (or after resolve).
    public var tmdbID: Int?
    /// Metadata from tvshow.nfo, when one existed in the show directory.
    public var nfo: NFOMetadata?
    /// `TheaterItem.id` keys of this show's episodes, in listing order.
    public var episodeIDs: [String]

    public init(title: String, year: Int? = nil, tmdbID: Int? = nil,
                nfo: NFOMetadata? = nil, episodeIDs: [String] = []) {
        self.title = title
        self.year = year
        self.tmdbID = tmdbID
        self.nfo = nfo
        self.episodeIDs = episodeIDs
    }
}

// MARK: - Override store

/// A user's pinned "Fix match…" correction for one file.
nonisolated public struct TheaterMatchOverride: Codable, Equatable, Sendable {
    public var tmdbID: Int
    public var kind: TheaterMediaKind
    public var pinnedAt: Date

    public init(tmdbID: Int, kind: TheaterMediaKind, pinnedAt: Date = Date()) {
        self.tmdbID = tmdbID
        self.kind = kind
        self.pinnedAt = pinnedAt
    }
}

/// The Theater layer's handle on the shared app-group suite. Constructed
/// directly (same suite as `SharedData.defaultsGroup`) because SharedData
/// is MainActor-isolated in the tvOS target and Theater code is
/// nonisolated Foundation code.
nonisolated enum TheaterDefaults {
    #if os(tvOS) && DEBUG
    /// Unit tests only: a private suite in place of the app group, so a test
    /// never reads, moves or drops the real Theater values.
    nonisolated(unsafe) static var testGroup: UserDefaults?
    private static let appGroup = UserDefaults(suiteName: ESAppGroup.id)
    static var group: UserDefaults? { testGroup ?? appGroup }
    #else
    static let group = UserDefaults(suiteName: ESAppGroup.id)
    #endif
}

/// Where Theater's growing blobs live (library snapshot, watch records,
/// episode splits, match corrections).
///
/// iOS/macOS: the passed defaults, unchanged. tvOS: files in Caches, because
/// Apple TV caps UserDefaults at about 1 MB and terminates an app that goes
/// over. Small user-made choices may stay in defaults (`keepInDefaultsUpTo`)
/// so a Caches purge cannot lose them.
nonisolated enum TheaterBlobStore {
    static let smallChoiceLimit = 64 * 1024

    #if os(tvOS)
    #if DEBUG
    /// Unit tests only: keep the files in a temp directory.
    nonisolated(unsafe) static var testDirectory: URL?
    #endif

    /// The folder holding every suite's files. `TVUserScope` deletes it when
    /// the Apple TV user changes.
    static var rootURL: URL {
        #if DEBUG
        if let testDirectory { return testDirectory }
        #endif
        return (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("TheaterState", isDirectory: true)
    }

    /// The file behind `key`. Each defaults suite gets its own folder, so a
    /// test suite never reads the app's files.
    static func fileURL(forKey key: String, in defaults: UserDefaults) -> URL {
        var namespace = "shared"
        if defaults !== TheaterDefaults.group {
            let idKey = "theaterBlobNamespace"
            if let id = defaults.string(forKey: idKey) {
                namespace = id
            } else {
                namespace = UUID().uuidString
                defaults.set(namespace, forKey: idKey)
            }
        }
        return rootURL.appendingPathComponent(namespace, isDirectory: true)
            .appendingPathComponent(key + ".json")
    }

    private static func write(_ data: Data, to url: URL, key: String) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            tvEvidenceLog("[TheaterStore] file write failed key=\(key) bytes=\(data.count) "
                + "code=\((error as NSError).code)")
            return false
        }
    }
    #endif

    static func data(forKey key: String, in defaults: UserDefaults?,
                     keepInDefaultsUpTo limit: Int = 0) -> Data? {
        guard let defaults else { return nil }
        #if os(tvOS)
        let url = fileURL(forKey: key, in: defaults)
        let old = defaults.data(forKey: key)
        if let data = try? Data(contentsOf: url) {
            if let old {
                tvEvidenceLog("[TheaterStore] dropping old defaults key=\(key) bytes=\(old.count)")
                defaults.removeObject(forKey: key)
            }
            return data
        }
        guard let old, old.count > limit else { return old }
        tvEvidenceLog("[TheaterStore] moving defaults key=\(key) bytes=\(old.count) to Caches")
        // If the file cannot be written the only copy stays, unless it is near
        // the size at which tvOS ends the app.
        if write(old, to: url, key: key) || old.count > 500_000 {
            defaults.removeObject(forKey: key)
        }
        return old
        #else
        return defaults.data(forKey: key)
        #endif
    }

    @discardableResult
    static func set(_ data: Data, forKey key: String, in defaults: UserDefaults?,
                    keepInDefaultsUpTo limit: Int = 0) -> Bool {
        guard let defaults else { return false }
        #if os(tvOS)
        let url = fileURL(forKey: key, in: defaults)
        if data.count <= limit {
            defaults.set(data, forKey: key)
            try? FileManager.default.removeItem(at: url)
            return true
        }
        guard write(data, to: url, key: key) else { return false }
        defaults.removeObject(forKey: key)
        return true
        #else
        defaults.set(data, forKey: key)
        return true
        #endif
    }

    static func remove(forKey key: String, in defaults: UserDefaults?) {
        guard let defaults else { return }
        #if os(tvOS)
        try? FileManager.default.removeItem(at: fileURL(forKey: key, in: defaults))
        #endif
        defaults.removeObject(forKey: key)
    }
}

/// Builds the storage key for an override: remote + path joined by the
/// ASCII unit separator (0x1F), a byte that cannot appear in remote names
/// and never appears in sane paths, so keys can't collide the way a "/"
/// or ":" joiner could.
nonisolated public enum TheaterMatchOverrideKey {
    public static func make(remote: String, path: String) -> String {
        remote + "\u{1F}" + path
    }
}

/// Persists user match corrections keyed by remote + path.
///
/// Implementations: `InMemoryMatchOverrideStore` (tests / previews),
/// `AppGroupMatchOverrideStore` (local persistence, survives rescans).
/// A CloudKit-synced implementation is Phase F work — see the documented
/// stub `CloudKitMatchOverrideStore` below.
nonisolated public protocol MatchOverrideStore: Sendable {
    /// The pinned override for a file, or nil when the user never corrected it.
    func pinnedOverride(remote: String, path: String) -> TheaterMatchOverride?
    /// Pin (or, with nil, clear) an override for a file.
    func setPinnedOverride(_ pinned: TheaterMatchOverride?, remote: String, path: String)
    /// Every pinned override, keyed by `TheaterMatchOverrideKey`.
    func allOverrides() -> [String: TheaterMatchOverride]
}

/// Volatile store for unit tests and SwiftUI previews.
nonisolated public final class InMemoryMatchOverrideStore: MatchOverrideStore, @unchecked Sendable {
    private var storage: [String: TheaterMatchOverride] = [:]
    private let lock = NSLock()

    public init() {}

    public func pinnedOverride(remote: String, path: String) -> TheaterMatchOverride? {
        lock.lock(); defer { lock.unlock() }
        return storage[TheaterMatchOverrideKey.make(remote: remote, path: path)]
    }

    public func setPinnedOverride(_ pinned: TheaterMatchOverride?, remote: String, path: String) {
        lock.lock(); defer { lock.unlock() }
        storage[TheaterMatchOverrideKey.make(remote: remote, path: path)] = pinned
    }

    public func allOverrides() -> [String: TheaterMatchOverride] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}

/// App-group UserDefaults-backed store: one JSON blob under a single key,
/// read-modify-write under a lock. Small by nature (only files the user
/// hand-corrected), so whole-blob rewrites are fine.
nonisolated public final class AppGroupMatchOverrideStore: MatchOverrideStore, @unchecked Sendable {

    public static let defaultStorageKey = "theaterMatchOverrides"

    private let defaults: UserDefaults
    private let storageKey: String
    private let lock = NSLock()

    /// - Parameters:
    ///   - defaults: injectable for tests; production uses the shared
    ///     app-group suite so extensions see the same corrections.
    ///   - storageKey: injectable so tests never collide with real data.
    public init(defaults: UserDefaults? = nil, storageKey: String = AppGroupMatchOverrideStore.defaultStorageKey) {
        self.defaults = defaults ?? TheaterDefaults.group ?? .standard
        self.storageKey = storageKey
    }

    public func pinnedOverride(remote: String, path: String) -> TheaterMatchOverride? {
        lock.lock(); defer { lock.unlock() }
        return load()[TheaterMatchOverrideKey.make(remote: remote, path: path)]
    }

    public func setPinnedOverride(_ pinned: TheaterMatchOverride?, remote: String, path: String) {
        lock.lock(); defer { lock.unlock() }
        var all = load()
        all[TheaterMatchOverrideKey.make(remote: remote, path: path)] = pinned
        save(all)
    }

    public func allOverrides() -> [String: TheaterMatchOverride] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    private func load() -> [String: TheaterMatchOverride] {
        guard let data = TheaterBlobStore.data(
            forKey: storageKey, in: defaults,
            keepInDefaultsUpTo: TheaterBlobStore.smallChoiceLimit) else { return [:] }
        return (try? JSONDecoder().decode([String: TheaterMatchOverride].self, from: data)) ?? [:]
    }

    private func save(_ all: [String: TheaterMatchOverride]) {
        if all.isEmpty {
            TheaterBlobStore.remove(forKey: storageKey, in: defaults)
        } else if let data = try? JSONEncoder().encode(all) {
            TheaterBlobStore.set(data, forKey: storageKey, in: defaults,
                                 keepInDefaultsUpTo: TheaterBlobStore.smallChoiceLimit)
        }
    }
}

// MARK: - CloudKit store (Phase F stub)

/// PHASE F STUB — synced override store.
///
/// The design doc puts "Theater metadata overrides" in the CloudKit
/// user-state store (private DB, encrypted fields, LWW per field). The
/// planned shape:
///   - record type `TheaterOverride`, recordName = SHA256 of the
///     `TheaterMatchOverrideKey` (so the raw remote/path never appears in
///     record metadata), encrypted fields: tmdbID, kind, pinnedAt.
///   - `pinnedAt` is the LWW clock: newer pin wins on conflict.
///   - local mirror in the app-group store above; CloudKit is the sync
///     layer, never the read path, so the shelf UI stays offline-capable.
/// Deliberately NOT implemented in Phase E — the protocol seam is what
/// the scanner and UI compile against, so Phase F can slot this in
/// without touching either.
