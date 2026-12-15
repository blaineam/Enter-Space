//
//  MediaIndexStore.swift
//  EnterSpaceShared
//
//  SQLite-backed persistent media index (Phase A of
//  docs/PHOTOS-AND-THEATER-PLAN.md), encrypted at rest.
//
//  ENCRYPTION CHOICE (documented per the Phase A plan): this store rides on
//  `EncryptedSQLiteStore` — the same envelope-encryption primitive every
//  other long-running cache uses (offline pins/mirrors, watch sync,
//  bandwidth, Doppel). A per-store random DEK encrypts sensitive columns
//  with AES-GCM; the DEK is wrapped in the `meta` table under a stable
//  KEK held via the StableLocalDBKEK triple-tier pattern (Keychain +
//  app-group defaults + iCloud KVS), so opening never hinges on the
//  rolling RC password and a password roll re-wraps in O(1).
//
//  What is encrypted vs. clear, and why:
//    - ENCRYPTED: item paths (`path_enc`), GPS coordinates (`gps_enc`),
//      camera model (`camera_enc`), source folder paths, face labels,
//      scan cursors. These reveal where the user's files live and where
//      the user has been — the highest-value plaintext in the file.
//    - CLEAR (SQLite needs them for range/equality scans, same discipline
//      as EncryptedSQLiteStore's header spells out): sizes, timestamps,
//      kinds, favorite flags, perceptual hashes, and the FTS5 index text
//      (filename stem + album titles + scene labels). FTS over ciphertext
//      is not a thing; the searchable text is deliberately limited to
//      display names — never full paths — and the DB file itself
//      additionally gets completeUntilFirstUserAuthentication protection
//      on iOS/tvOS. Item ids are SHA-256 of remote|path, so the primary
//      key leaks nothing.
//
//  One DB per device; never synced as a file (each device rebuilds from
//  the same remotes). User state that must roam (ratings/favorites/albums)
//  syncs via CloudKit in Phase B+ — the columns here are the local cache.
//

#if !FILE_PROVIDER_EXTENSION

import Foundation
import SQLite3
import CryptoKit

// MARK: - Ingestion-facing records

/// What the scanner writes per file during the cheap metadata pass.
public nonisolated struct MediaIndexIngestRecord: Sendable {
    public var item: MediaIndexItem
    public var sourceID: String
    public var mtime: Date?
    public var camera: String?
    public var contentHash: String?
    /// True once the ranged-read EXIF/moov pass has run for this content.
    public var exifDone: Bool

    public init(
        item: MediaIndexItem,
        sourceID: String,
        mtime: Date? = nil,
        camera: String? = nil,
        contentHash: String? = nil,
        exifDone: Bool = false
    ) {
        self.item = item
        self.sourceID = sourceID
        self.mtime = mtime
        self.camera = camera
        self.contentHash = contentHash
        self.exifDone = exifDone
    }
}

/// Size/mtime snapshot for one already-indexed item — the per-source cursor
/// the scanner diffs a fresh listing against.
public nonisolated struct MediaIndexCursorEntry: Sendable, Equatable {
    public var size: Int64
    public var mtime: Date?
    public var exifDone: Bool

    public init(size: Int64, mtime: Date?, exifDone: Bool) {
        self.size = size
        self.mtime = mtime
        self.exifDone = exifDone
    }
}

/// Partial update applied by the sidecar / EXIF / analysis passes.
/// nil fields are left untouched.
public nonisolated struct MediaIndexMetadataPatch: Sendable {
    public var captureDate: Date?
    public var latitude: Double?
    public var longitude: Double?
    public var width: Int?
    public var height: Int?
    public var duration: Double?
    public var camera: String?
    public var favorite: Bool?
    public var kind: MediaIndexItem.Kind?
    public var perceptualHash: UInt64?
    public var exifDone: Bool?

    public init(
        captureDate: Date? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        width: Int? = nil,
        height: Int? = nil,
        duration: Double? = nil,
        camera: String? = nil,
        favorite: Bool? = nil,
        kind: MediaIndexItem.Kind? = nil,
        perceptualHash: UInt64? = nil,
        exifDone: Bool? = nil
    ) {
        self.captureDate = captureDate
        self.latitude = latitude
        self.longitude = longitude
        self.width = width
        self.height = height
        self.duration = duration
        self.camera = camera
        self.favorite = favorite
        self.kind = kind
        self.perceptualHash = perceptualHash
        self.exifDone = exifDone
    }

    public var isEmpty: Bool {
        captureDate == nil && latitude == nil && longitude == nil
            && width == nil && height == nil && duration == nil
            && camera == nil && favorite == nil && kind == nil
            && perceptualHash == nil && exifDone == nil
    }
}

public nonisolated enum MediaIndexError: Error, LocalizedError {
    case statementFailed(String)
    case encryptFailed
    /// The stable DB KEK could not be *confidently* resolved right now — the
    /// Keychain was locked/denied/errored AND no app-group or iCloud copy was
    /// available — so we deliberately declined to mint a fresh KEK (which would
    /// orphan the existing encrypted DB). RECOVERABLE: a later launch with the
    /// device unlocked can resolve the real key and open the same DB intact.
    case keyUnavailable
    /// The app is heading into suspension. Thrown by the SCAN's write paths at a
    /// transaction boundary so no App Group SQLite lock is held when iOS suspends
    /// the process (0xdead10cc). Not a failure: the scan stamps its state only at
    /// the very end and every write is an idempotent upsert, so the next scan
    /// (staleness-driven, on foreground) simply redoes the unfinished part.
    case suspended

    public var errorDescription: String? {
        switch self {
        case .suspended: return "The app is going to the background."
        case .statementFailed(let s): return "Media index statement failed: \(s)"
        case .encryptFailed: return "Media index column encryption failed."
        case .keyUnavailable:
            return NSLocalizedString(
                "The photo index key isn't available yet (device may be locked). The existing index was preserved; it will open on a later launch.",
                tableName: "Localizable",
                bundle: .main,
                value: "The photo index key isn't available yet (device may be locked). The existing index was preserved; it will open on a later launch.",
                comment: ""
            )
        }
    }
}

/// What one `MediaIndexStore.mergeSlice` pass did.
public nonisolated struct MediaIndexSliceMergeOutcome: Sendable {
    /// Items inserted or updated.
    public let changed: Int
    /// False when the pass stopped early because the app is suspending. The
    /// rows merged so far are committed, the rest are not, and the manifest's
    /// generation was not adopted, so the caller must not record the manifest
    /// as merged: the next pull has to run it again.
    public let complete: Bool
}

/// What the store already holds for one item, read once before a merge so a
/// row the manifest would not change costs no SQL at all.
nonisolated struct MediaIndexMergeBaseline {
    var remote: String
    var kind: String
    var size: Int64
    var mtime: Double?
    var captureTS: Double?
    var width: Int64?
    var height: Int64?
    var duration: Double?
    var gpsEnc: Data?
    var hasGPS: Bool
    var cameraEnc: Data?
    var favorite: Bool
    var phash: Int64?
    var contentHash: String?
    var exifDone: Bool
}

// MARK: - Store

public actor MediaIndexStore: MediaIndexQuerying {

    private let store: EncryptedSQLiteStore
    private let calendar: Calendar
    private let url: URL

    // MARK: Search-text lookup index
    //
    // `search_fts` is `fts5(item_id UNINDEXED, text)`, so `WHERE item_id = ?`
    // on it is a scan of the whole full-text table. Refreshing one item's
    // search text did exactly that (`DELETE FROM search_fts WHERE item_id =
    // ?`), once per row, which made every bulk write quadratic: an Apple TV
    // spent 384 s and 482 s merging a 35,626-item manifest at 80 to 90 rows a
    // second, almost all of it in that scan.
    //
    // FTS5 keeps the stored column values in an ordinary table,
    // `search_fts_content(id, c0, c1)`, where `id` is the full-text rowid,
    // `c0` is `item_id` and `c1` is `text`. An index on `c0` turns the lookup
    // into a search, and SQLite maintains it for every writer, including
    // older builds that know nothing about it, so there is no second copy of
    // the mapping to drift. It survives FTS 'rebuild', 'optimize' and VACUUM.
    //
    // Created lazily inside a write transaction (the write lock is already
    // held there, so it cannot lose a race for it). If SQLite refuses, the
    // refresh falls back to the old scan: slow, never wrong.
    private nonisolated enum SearchLookup { case unknown, indexed, unavailable }
    private var searchLookup: SearchLookup = .unknown
    private nonisolated static let searchLookupIndexSQL =
        "CREATE INDEX IF NOT EXISTS idx_search_fts_item ON search_fts_content(c0)"
    private nonisolated static let searchLookupSQL =
        "SELECT id, c1 FROM search_fts_content WHERE c0 = ?"

    private func ensureSearchLookupIndex() {
        guard case .unknown = searchLookup else { return }
        switch store.exec(Self.searchLookupIndexSQL) {
        case SQLITE_OK:
            searchLookup = .indexed
        case SQLITE_BUSY, SQLITE_LOCKED:
            break   // try again in the next transaction
        default:
            searchLookup = .unavailable
            fputs("⚠️ MediaIndex: search lookup index unavailable (\(lastError())); search text refresh will scan\n", stderr)
        }
    }

    // MARK: Statement reuse inside one write transaction
    //
    // `run` / `query` prepare and finalize a statement per call. In a bulk
    // write that is the same handful of statements compiled once per row.
    // Inside `writeTransaction` they are prepared once and reset between
    // rows. The cache never outlives the transaction: the connection can be
    // closed while the app suspends and reopened later, and a statement
    // belongs to the connection that prepared it. A transaction pins the
    // connection (see `EncryptedSQLiteStore.withTransaction`).
    private var reusableStatements: [String: OpaquePointer] = [:]
    private var reusingStatements = false

    /// One `BEGIN IMMEDIATE` ... `COMMIT` with statement reuse. Rethrows what
    /// `body` threw, after the COMMIT, like the hand-rolled blocks it replaces.
    private func writeTransaction(_ body: () throws -> Void) throws {
        var thrown: Error?
        store.withTransaction {
            ensureSearchLookupIndex()
            reusingStatements = true
            defer {
                for stmt in reusableStatements.values { sqlite3_finalize(stmt) }
                reusableStatements.removeAll(keepingCapacity: true)
                reusingStatements = false
            }
            do { try body() } catch { thrown = error }
        }
        if let thrown { throw thrown }
    }

    /// Rows per write transaction.
    ///
    /// The ceiling is not throughput, it's LOCK HOLD TIME: `media-index.sqlite`
    /// lives in the App Group, and iOS kills the process (0xdead10cc) if a
    /// write lock on a shared-container file is held when it suspends. Every
    /// bulk write path chunks on this so no single `BEGIN IMMEDIATE` outlives
    /// a user switching away. Big enough that the per-commit fsync is still
    /// amortized across hundreds of rows.
    // nonisolated: read from nonisolated context inside this actor. The tvOS
    // target sets SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, so an unannotated
    // static is implicitly main-actor isolated and unreachable from there.
    // Previously the whole protocol was marked nonisolated, which swept this up
    // as a side effect — and broke the Release build for actors conforming to it.
    nonisolated static let writeChunk = 400

    // MARK: Schema

    // faces / scene_labels are Phase C consumers (see MediaIndexAnalysis.swift)
    // but are part of the v1 schema so analysis can land without a migration.
    private static let schema = """
    CREATE TABLE IF NOT EXISTS items (
        id            TEXT PRIMARY KEY,
        source_id     TEXT NOT NULL,
        remote        TEXT NOT NULL,
        path_enc      BLOB NOT NULL,
        kind          TEXT NOT NULL,
        size          INTEGER NOT NULL,
        mtime         REAL,
        capture_ts    REAL,
        width         INTEGER,
        height        INTEGER,
        duration      REAL,
        gps_enc       BLOB,
        has_gps       INTEGER NOT NULL DEFAULT 0,
        camera_enc    BLOB,
        favorite      INTEGER NOT NULL DEFAULT 0,
        phash         INTEGER,
        feature_print BLOB,
        content_hash  TEXT,
        sca_flags     INTEGER NOT NULL DEFAULT 0,
        exif_done     INTEGER NOT NULL DEFAULT 0,
        generation    INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS idx_items_capture ON items(capture_ts DESC);
    CREATE INDEX IF NOT EXISTS idx_items_source ON items(source_id, generation);
    CREATE INDEX IF NOT EXISTS idx_items_kind ON items(kind);
    CREATE TABLE IF NOT EXISTS albums (
        id         TEXT PRIMARY KEY,
        title      TEXT NOT NULL,
        origin     TEXT NOT NULL,
        created_at REAL NOT NULL
    );
    CREATE TABLE IF NOT EXISTS album_items (
        album_id TEXT NOT NULL,
        item_id  TEXT NOT NULL,
        PRIMARY KEY (album_id, item_id)
    );
    CREATE INDEX IF NOT EXISTS idx_album_items_item ON album_items(item_id);
    CREATE TABLE IF NOT EXISTS ratings (
        item_id    TEXT PRIMARY KEY,
        rating     INTEGER NOT NULL,
        updated_at REAL NOT NULL
    );
    CREATE TABLE IF NOT EXISTS sources (
        id       TEXT PRIMARY KEY,
        remote   TEXT NOT NULL,
        path_enc BLOB NOT NULL,
        added_at REAL NOT NULL
    );
    CREATE TABLE IF NOT EXISTS scan_state (
        source_id  TEXT PRIMARY KEY,
        generation INTEGER NOT NULL,
        last_scan  REAL,
        cursor_enc BLOB
    );
    CREATE TABLE IF NOT EXISTS faces (
        id         TEXT PRIMARY KEY,
        item_id    TEXT NOT NULL,
        embedding  BLOB,
        cluster_id TEXT,
        label_enc  BLOB
    );
    CREATE INDEX IF NOT EXISTS idx_faces_item ON faces(item_id);
    CREATE TABLE IF NOT EXISTS scene_labels (
        item_id    TEXT NOT NULL,
        label      TEXT NOT NULL,
        confidence REAL,
        PRIMARY KEY (item_id, label)
    );
    CREATE VIRTUAL TABLE IF NOT EXISTS search_fts USING fts5(item_id UNINDEXED, text);
    """

    // MARK: Init

    public static var defaultCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Calendar.current.timeZone
        calendar.locale = Calendar.current.locale
        return calendar
    }

    /// - Parameter calendar: drives timeline bucketing + section titles.
    ///   Injectable so tests can pin a timezone; production uses the Gregorian calendar in the
    ///   device time zone: section ids ("year:2024") are identifiers, so a device set to an
    ///   Islamic/Buddhist/Persian calendar must not renumber them.
    public init(
        at url: URL,
        kekSource: EncryptedSQLiteKEKSource,
        calendar: Calendar = MediaIndexStore.defaultCalendar
    ) throws {
        self.store = try EncryptedSQLiteStore(at: url, schema: Self.schema, kekSource: kekSource)
        self.calendar = calendar
        self.url = url
        #if os(iOS) || os(tvOS)
        // The columns are envelope-encrypted; this adds the OS file-level
        // layer on platforms that have it. UntilFirstUserAuthentication (not
        // complete) so charger-time background rescans can run while locked.
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }

    /// Canonical on-device location: app group container so a future
    /// widget/extension consumer can share it; never synced (see header).
    ///
    /// tvOS: only Library/Caches is writable on REAL hardware — the app-group
    /// container ROOT and Application Support are read-only (the simulator is
    /// permissive, which hid this; same rule Logger.swift documents). The
    /// group container's own Library/Caches subdir IS writable, so the DB
    /// lives there on TV. Purgeable is fine: the TV never scans, it re-pulls
    /// everything from the remotes' `.enterspace/media-index/` slices.
    public nonisolated static func defaultURL() -> URL {
        #if os(tvOS)
        let base: URL
        if let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id) {
            base = group.appendingPathComponent("Library/Caches", isDirectory: true)
        } else {
            base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
        }
        let dir = base.appendingPathComponent("MediaIndex", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("media-index.sqlite")
        #else
        let base = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id
        ) ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("MediaIndex", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("media-index.sqlite")
        #endif
    }

    /// Stable KEK for the production store — shared `StableLocalDBKEK.mediaIndex`
    /// purpose (fail-closed minting, triple-tier durability).
    /// @MainActor: the triple-tier lookup touches UserDefaults.appGroup and
    /// ICloudKVSGate, which are main-actor-isolated on default-MainActor
    /// targets (tvOS). Resolve once at setup, then hand the source to init.
    ///
    /// THROWS `MediaIndexError.keyUnavailable` when the stable KEK cannot be
    /// *confidently* resolved. Callers MUST treat that as recoverable and
    /// leave the existing encrypted DB untouched.
    @MainActor
    public static func defaultKEKSource() throws -> EncryptedSQLiteKEKSource {
        guard let source = StableLocalDBKEK.durableKEKSource(for: .mediaIndex) else {
            throw MediaIndexError.keyUnavailable
        }
        return source
    }

    public func close() {
        store.close()
    }

    /// Collapse the WAL into the main file (tests read raw bytes; callers
    /// snapshotting the DB want it too).
    public func checkpoint() {
        store.checkpoint()
    }

    // MARK: - Identity

    /// Deterministic item id — also the only place path+remote appear in a
    /// clear-text-derived indexed column (as a one-way hash).
    public nonisolated static func stableID(remote: String, path: String) -> String {
        let digest = SHA256.hash(data: Data("\(remote)|\(path)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func albumID(title: String, origin: MediaIndexAlbum.Origin) -> String {
        let digest = SHA256.hash(data: Data("album|\(origin.rawValue)|\(title)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Sources

    @discardableResult
    public func addSource(remote: String, path: String) throws -> MediaIndexSource {
        let id = Self.stableID(remote: remote, path: "source|\(path)")
        guard let pathEnc = store.encrypt(Data(path.utf8)) else { throw MediaIndexError.encryptFailed }
        let now = Date()
        try run(
            "INSERT OR IGNORE INTO sources (id, remote, path_enc, added_at) VALUES (?,?,?,?)",
            [.text(id), .text(remote), .blob(pathEnc), .real(now.timeIntervalSince1970)]
        )
        return MediaIndexSource(id: id, remote: remote, path: path, addedAt: now)
    }

    public func sources() throws -> [MediaIndexSource] {
        var out: [MediaIndexSource] = []
        try query("SELECT id, remote, path_enc, added_at FROM sources ORDER BY added_at", []) { stmt in
            let id = Self.text(stmt, 0)
            let remote = Self.text(stmt, 1)
            guard let path = self.decryptText(Self.blob(stmt, 2)) else { return }
            out.append(MediaIndexSource(
                id: id, remote: remote, path: path,
                addedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            ))
        }
        return out
    }

    /// Remove a source and everything indexed from it.
    /// A source's current remote NICKNAME, or nil when the source is gone.
    /// Plaintext by design (only `path_enc` is sealed), so this is a cheap
    /// lookup and usable from SQL joins in the repair pass.
    public func sourceRemote(id: String) throws -> String? {
        var out: String?
        try query("SELECT remote FROM sources WHERE id = ?", [.text(id)]) { stmt in
            out = Self.text(stmt, 0)
        }
        return out
    }

    /// Delete index rows that can no longer belong to any linked folder, and
    /// report how many went.
    ///
    /// Two classes, both created by the remote NAME leaking into item identity
    /// (`stableID` hashes "<remote>|<path>", and a remote name is a local
    /// nickname that peers don't share):
    ///
    ///  1. ORPHANS — `source_id` names a folder that isn't linked any more.
    ///     `removeSource` cascades properly, so these come from a source that
    ///     left the list another way (a roamed list adopting a differently-
    ///     nicknamed copy of the same folder). Nothing ever scans them again,
    ///     so nothing ever cleans them: the generation sweep and its
    ///     replacement are both per-source, and a source that doesn't exist
    ///     doesn't scan.
    ///  2. STALE-REMOTE — the row's `remote` disagrees with its own source's
    ///     current `remote`. These are peer-published rows imported under the
    ///     publisher's nickname (fixed at the source in `importSlice`), or
    ///     leftovers from a rename.
    ///
    /// Safe by construction: it only ever removes rows that no live source
    /// claims. Chunked + yielding, like `purgeExcludedPathItems`.
    @discardableResult
    public func purgeUnclaimedItems() async throws -> Int {
        var doomed: [String] = []
        try query(
            """
            SELECT i.id FROM items i
            LEFT JOIN sources s ON s.id = i.source_id
            WHERE s.id IS NULL OR s.remote <> i.remote
            """, []
        ) { stmt in
            doomed.append(Self.text(stmt, 0))
        }
        guard !doomed.isEmpty else { return 0 }
        let removed = try await deleteItems(ids: doomed)
        // Their scan_state is dead weight too — and leaving it would let a
        // re-added folder inherit a stale cursor.
        try run("DELETE FROM scan_state WHERE source_id NOT IN (SELECT id FROM sources)", [])
        return removed
    }

    public func removeSource(id: String) throws {
        try run("DELETE FROM search_fts WHERE item_id IN (SELECT id FROM items WHERE source_id = ?)", [.text(id)])
        try run("DELETE FROM album_items WHERE item_id IN (SELECT id FROM items WHERE source_id = ?)", [.text(id)])
        try run("DELETE FROM ratings WHERE item_id IN (SELECT id FROM items WHERE source_id = ?)", [.text(id)])
        try run("DELETE FROM scene_labels WHERE item_id IN (SELECT id FROM items WHERE source_id = ?)", [.text(id)])
        try run("DELETE FROM faces WHERE item_id IN (SELECT id FROM items WHERE source_id = ?)", [.text(id)])
        try run("DELETE FROM items WHERE source_id = ?", [.text(id)])
        try run("DELETE FROM scan_state WHERE source_id = ?", [.text(id)])
        try run("DELETE FROM sources WHERE id = ?", [.text(id)])
    }

    // MARK: - Scan state / cursor

    public func scanState(sourceID: String) throws -> (generation: Int64, lastScan: Date?)? {
        var out: (Int64, Date?)?
        try query("SELECT generation, last_scan FROM scan_state WHERE source_id = ?", [.text(sourceID)]) { stmt in
            let gen = sqlite3_column_int64(stmt, 0)
            let last: Date? = sqlite3_column_type(stmt, 1) == SQLITE_NULL
                ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
            out = (gen, last)
        }
        return out
    }

    public func setScanState(sourceID: String, generation: Int64, lastScan: Date, cursorJSON: Data?) throws {
        var enc: Data?
        if let cursorJSON {
            guard let sealed = store.encrypt(cursorJSON) else { throw MediaIndexError.encryptFailed }
            enc = sealed
        }
        try run(
            "INSERT OR REPLACE INTO scan_state (source_id, generation, last_scan, cursor_enc) VALUES (?,?,?,?)",
            [.text(sourceID), .int(generation), .real(lastScan.timeIntervalSince1970),
             enc.map { .blob($0) } ?? .null]
        )
    }

    public func cursorJSON(sourceID: String) throws -> Data? {
        var out: Data?
        try query("SELECT cursor_enc FROM scan_state WHERE source_id = ?", [.text(sourceID)]) { stmt in
            if sqlite3_column_type(stmt, 0) != SQLITE_NULL {
                out = self.store.decrypt(Self.blob(stmt, 0))
            }
        }
        return out
    }

    /// id → (size, mtime, exifDone) for every item of a source. The scanner
    /// diffs a fresh recursive listing against this to find adds/changes.
    /// Ids of `sourceID`'s items whose stored kind is `kind`.
    public func itemIDs(sourceID: String, kind: MediaIndexItem.Kind) throws -> Set<String> {
        var out = Set<String>()
        try query("SELECT id FROM items WHERE source_id = ? AND kind = ?",
                  [.text(sourceID), .text(kind.rawValue)]) { stmt in
            out.insert(Self.text(stmt, 0))
        }
        return out
    }

    public func cursorEntries(sourceID: String) throws -> [String: MediaIndexCursorEntry] {
        var out: [String: MediaIndexCursorEntry] = [:]
        try query("SELECT id, size, mtime, exif_done FROM items WHERE source_id = ?", [.text(sourceID)]) { stmt in
            let mtime: Date? = sqlite3_column_type(stmt, 2) == SQLITE_NULL
                ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
            out[Self.text(stmt, 0)] = MediaIndexCursorEntry(
                size: sqlite3_column_int64(stmt, 1),
                mtime: mtime,
                exifDone: sqlite3_column_int64(stmt, 3) != 0
            )
        }
        return out
    }

    // MARK: - Ingestion writes

    /// Insert or fully refresh items from the cheap listing pass.
    /// Content-derived fields are REPLACED (the file changed); user state
    /// (favorite flag, ratings row, album membership) is preserved.
    /// CHUNKED, not one transaction for the whole array: the caller hands us
    /// however much a listing pass read, and a single `BEGIN IMMEDIATE` over
    /// tens of thousands of rows holds the App Group write lock long enough
    /// that backgrounding mid-call gets the process killed with 0xdead10cc.
    /// Chunking keeps the fsync batching that matters (per chunk, not per row)
    /// while bounding how long any one lock is held. Like the resumable
    /// import it STOPS at a chunk boundary on suspension (throws `.suspended`):
    /// a scan that wrote half of what it read is fine because every write is an
    /// idempotent upsert and scan state is stamped only after everything lands,
    /// so the next scan redoes the rest. (This used to say the opposite and
    /// leaned on the caller's assertion alone; the scan took none, and iOS
    /// killed the app with 0xdead10cc mid-chunk after a long background.)
    /// Stop a SCAN write at a transaction boundary when the app is suspending.
    nonisolated static func bailIfSuspending() throws {
        if AppSuspensionGate.isSuspending { throw MediaIndexError.suspended }
    }

    public func upsert(_ records: [MediaIndexIngestRecord], generation: Int64) throws {
        guard !records.isEmpty else { return }
        var start = 0
        while start < records.count {
            // Between chunks = between COMMIT and the next BEGIN: the one place a
            // stop leaves no lock held. See AppSuspensionGate.
            try Self.bailIfSuspending()
            let end = Swift.min(start + Self.writeChunk, records.count)
            let chunk = records[start..<end]
            start = end
            try writeTransaction {
                for record in chunk {
                    try upsertOne(record, generation: generation)
                }
            }
        }
    }

    private func upsertOne(_ record: MediaIndexIngestRecord, generation: Int64) throws {
        let item = record.item
        guard let pathEnc = store.encrypt(Data(item.path.utf8)) else { throw MediaIndexError.encryptFailed }
        var gpsEnc: Data?
        if let lat = item.latitude, let lon = item.longitude {
            guard let sealed = store.encrypt(Self.gpsBlob(lat: lat, lon: lon)) else {
                throw MediaIndexError.encryptFailed
            }
            gpsEnc = sealed
        }
        var cameraEnc: Data?
        if let camera = record.camera {
            guard let sealed = store.encrypt(Data(camera.utf8)) else { throw MediaIndexError.encryptFailed }
            cameraEnc = sealed
        }

        try run("""
            INSERT INTO items (id, source_id, remote, path_enc, kind, size, mtime, capture_ts,
                               width, height, duration, gps_enc, has_gps, camera_enc,
                               favorite, phash, content_hash, exif_done, generation)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
                source_id = excluded.source_id,
                remote = excluded.remote,
                path_enc = excluded.path_enc,
                kind = excluded.kind,
                size = excluded.size,
                mtime = excluded.mtime,
                capture_ts = excluded.capture_ts,
                width = excluded.width,
                height = excluded.height,
                duration = excluded.duration,
                gps_enc = excluded.gps_enc,
                has_gps = excluded.has_gps,
                camera_enc = excluded.camera_enc,
                phash = excluded.phash,
                feature_print = NULL,
                content_hash = excluded.content_hash,
                exif_done = excluded.exif_done,
                generation = excluded.generation
            """, [
                .text(item.id), .text(record.sourceID), .text(item.remote), .blob(pathEnc),
                .text(item.kind.rawValue), .int(item.size),
                record.mtime.map { .real($0.timeIntervalSince1970) } ?? .null,
                item.captureDate.map { .real($0.timeIntervalSince1970) } ?? .null,
                item.width.map { .int(Int64($0)) } ?? .null,
                item.height.map { .int(Int64($0)) } ?? .null,
                item.duration.map { .real($0) } ?? .null,
                gpsEnc.map { .blob($0) } ?? .null,
                .int(gpsEnc == nil ? 0 : 1),
                cameraEnc.map { .blob($0) } ?? .null,
                .int(item.favorite ? 1 : 0),
                item.perceptualHash.map { .int(Int64(bitPattern: $0)) } ?? .null,
                record.contentHash.map { .text($0) } ?? .null,
                .int(record.exifDone ? 1 : 0),
                .int(generation),
            ])
        try refreshSearchText(itemID: item.id, filename: item.name)
    }

    /// Drop items by id — the scan's removal primitive for files that vanished
    /// from the remote.
    ///
    /// This REPLACED a generation sweep (`touchGeneration` + `pruneItems`):
    /// every scan used to stamp the current generation onto all ~63k unchanged
    /// rows purely so a `generation <` sweep could then find the ones it hadn't
    /// stamped. The scanner already holds both the cursor and the fresh
    /// listing, so it can diff them in memory for free and hand us the exact
    /// ids — the same set the sweep computed, without the 63k UPDATEs.
    ///
    /// It's also strictly more robust: the sweep depended on generation
    /// monotonicity, which `importSlice` can perturb by adopting a peer's
    /// manifest generation into local `scan_state`.
    ///
    /// Same cascade + chunking idiom as `purgeExcludedPathItems`, yielding the
    /// actor between chunks so UI queries interleave.
    @discardableResult
    public func deleteItems(ids: [String]) async throws -> Int {
        guard !ids.isEmpty else { return 0 }
        var deleted = 0
        var index = 0
        while index < ids.count {
            let upper = Swift.min(index + 500, ids.count)
            let chunk = Array(ids[index..<upper])
            index = upper
            var thrown: Error?
            store.withTransaction {
                do {
                    let placeholders = Array(repeating: "?", count: chunk.count)
                        .joined(separator: ",")
                    let binds = chunk.map { SQLValue.text($0) }
                    try run("DELETE FROM search_fts WHERE item_id IN (\(placeholders))", binds)
                    try run("DELETE FROM album_items WHERE item_id IN (\(placeholders))", binds)
                    try run("DELETE FROM ratings WHERE item_id IN (\(placeholders))", binds)
                    try run("DELETE FROM scene_labels WHERE item_id IN (\(placeholders))", binds)
                    try run("DELETE FROM faces WHERE item_id IN (\(placeholders))", binds)
                    try run("DELETE FROM items WHERE id IN (\(placeholders))", binds)
                    deleted += store.changes
                } catch { thrown = error }
            }
            if let thrown { throw thrown }
            await Task.yield()
        }
        return deleted
    }

    /// Total indexed items. The cheap heartbeat the scan-progress pill needs:
    /// the 500ms live poll used to call `sections(zoom:filter:)`, which selects
    /// and sorts EVERY dated row and buckets it in Swift — twice a second, on
    /// the same actor the scan is writing to.
    ///
    /// Invariant partner: `sections(zoom:filter: .all)` appends a "No Date"
    /// bucket for null `capture_ts`, so its section counts sum to exactly this
    /// number. If a filter or exclusion is ever added to `sections`, that
    /// equivalence breaks and `indexedItemCount` starts disagreeing with itself
    /// depending on which refresher last ran — `MediaIndexTests` pins it.
    /// Rows indexed for one source. Zero after the source was just added or
    /// its rows were purged.
    public func itemCount(sourceID: String) throws -> Int {
        var count = 0
        try query("SELECT COUNT(*) FROM items WHERE source_id = ?", [.text(sourceID)]) { stmt in
            count = Int(sqlite3_column_int64(stmt, 0))
        }
        return count
    }

    /// Rows written through the store's connection since it opened. Lets a
    /// test (or a device log line) show that a pass wrote nothing.
    func rowWriteCount() -> Int {
        store.totalChanges
    }

    public func itemCount() throws -> Int {
        var out = 0
        try query("SELECT COUNT(*) \(Self.itemFrom)", []) { stmt in
            out = Int(sqlite3_column_int64(stmt, 0))
        }
        return out
    }

    // MARK: - Excluded-path repair (dot-directory junk rows)

    /// DB paths already repaired this launch. The repair is a full-table
    /// decrypt pass, so every open site fires it AT MOST once per process —
    /// guarded here (not per instance) because several consumers open their
    /// own store over the same file (coordinator + search).
    /// nonisolated(unsafe): all access is serialized by `junkRepairLock`.
    private nonisolated(unsafe) static var junkRepairedDBPaths: Set<String> = []
    // nonisolated for the same reason as the other statics here: the tvOS
    // target sets SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, so an unannotated
    // static is implicitly main-actor isolated and unreachable from the
    // nonisolated paths inside this actor.
    private nonisolated static let junkRepairLock = NSLock()

    /// Delete every indexed item whose (decrypted) path contains a
    /// dot-directory component — `MediaIndexScanner.isExcludedPath` is the
    /// single shared predicate. These rows are pre-exclusion junk: earlier
    /// scans ingested the app's own published `.enterspace/media-index/thumbs/`
    /// JPEGs as photos, and because pulls never delete, a viewer-only device
    /// (Apple TV) keeps them forever even after the scanning device cleans up.
    ///
    /// Paths are encrypted at rest (`path_enc`), so no SQL LIKE is possible —
    /// this iterates id + decrypted path in rowid-paged windows, then
    /// batch-deletes matches with the same cascade `deleteItems` uses
    /// (search_fts / album_items / ratings / scene_labels / faces / items).
    /// The pass YIELDS the actor between pages/chunks (`Task.yield()`) so
    /// UI-facing queries interleave instead of queueing behind a full-table
    /// decrypt — on a viewer-only device (Apple TV, 41k rows) the old single
    /// streaming SELECT held the actor for the whole pass and every timeline
    /// query stalled behind it. Deletes are idempotent, so per-chunk
    /// transactions are safe (a failed launch retries next time).
    /// Returns the purged item ids so callers can clean mirrored thumbnails.
    @discardableResult
    public func purgeExcludedPathItems() async throws -> [String] {
        var junk: [String] = []
        let pageSize = 2_000
        var lastRowid = Int64.min
        while true {
            var rowsInPage = 0
            try query(
                "SELECT rowid, id, path_enc FROM items WHERE rowid > ? ORDER BY rowid LIMIT \(pageSize)",
                [.int(lastRowid)]
            ) { stmt in
                rowsInPage += 1
                lastRowid = sqlite3_column_int64(stmt, 0)
                guard let path = self.decryptText(Self.blob(stmt, 2)) else { return }
                if MediaIndexScanner.isExcludedPath(path) {
                    junk.append(Self.text(stmt, 1))
                }
            }
            if rowsInPage < pageSize { break }
            await Task.yield()
        }
        guard !junk.isEmpty else { return [] }

        var index = 0
        while index < junk.count {
            let upper = Swift.min(index + 500, junk.count)
            let chunk = Array(junk[index..<upper])
            index = upper
            var thrown: Error?
            store.withTransaction {
                do {
                    let placeholders = Array(repeating: "?", count: chunk.count)
                        .joined(separator: ",")
                    let binds = chunk.map { SQLValue.text($0) }
                    try run("DELETE FROM search_fts WHERE item_id IN (\(placeholders))", binds)
                    try run("DELETE FROM album_items WHERE item_id IN (\(placeholders))", binds)
                    try run("DELETE FROM ratings WHERE item_id IN (\(placeholders))", binds)
                    try run("DELETE FROM scene_labels WHERE item_id IN (\(placeholders))", binds)
                    try run("DELETE FROM faces WHERE item_id IN (\(placeholders))", binds)
                    try run("DELETE FROM items WHERE id IN (\(placeholders))", binds)
                } catch { thrown = error }
            }
            if let thrown { throw thrown }
            await Task.yield()
        }
        return junk
    }

    /// Fire-and-forget once-per-launch repair trigger — call from every store
    /// open site. Runs `purgeExcludedPathItems()` at utility priority and then
    /// opportunistically drops the local thumbnail-mirror entries for the
    /// purged ids (the mirror has no LRU; without this the sealed thumbs of
    /// junk rows would sit on disk forever). The REMOTE thumbs GC themselves
    /// on the next full publish because `exportSlice` no longer lists them.
    public nonisolated func scheduleExcludedPathRepair() {
        let dbPath = url.path
        Self.junkRepairLock.lock()
        let alreadyRepaired = !Self.junkRepairedDBPaths.insert(dbPath).inserted
        Self.junkRepairLock.unlock()
        guard !alreadyRepaired else { return }
        Task(priority: .utility) {
            guard let purged = try? await self.purgeExcludedPathItems(),
                  !purged.isEmpty else { return }
            RemoteThumbnailMirror.removeDefaultMirrorEntries(ids: purged)
        }
    }

    /// Apply sidecar / EXIF / analysis results without disturbing other columns.
    public func applyPatch(itemID: String, patch: MediaIndexMetadataPatch) throws {
        try Self.bailIfSuspending()
        guard !patch.isEmpty else { return }
        var sets: [String] = []
        var binds: [SQLValue] = []
        if let capture = patch.captureDate {
            sets.append("capture_ts = ?"); binds.append(.real(capture.timeIntervalSince1970))
        }
        if let lat = patch.latitude, let lon = patch.longitude {
            guard let sealed = store.encrypt(Self.gpsBlob(lat: lat, lon: lon)) else {
                throw MediaIndexError.encryptFailed
            }
            sets.append("gps_enc = ?"); binds.append(.blob(sealed))
            sets.append("has_gps = 1")
        }
        if let width = patch.width { sets.append("width = ?"); binds.append(.int(Int64(width))) }
        if let height = patch.height { sets.append("height = ?"); binds.append(.int(Int64(height))) }
        if let duration = patch.duration { sets.append("duration = ?"); binds.append(.real(duration)) }
        if let camera = patch.camera {
            guard let sealed = store.encrypt(Data(camera.utf8)) else { throw MediaIndexError.encryptFailed }
            sets.append("camera_enc = ?"); binds.append(.blob(sealed))
        }
        if let favorite = patch.favorite { sets.append("favorite = ?"); binds.append(.int(favorite ? 1 : 0)) }
        if let kind = patch.kind {
            if kind == .panorama {
                // `.panorama` must NEVER demote a `.pano360` — a sidecar's
                // definitive GPano promotion lands before the deep EXIF pass,
                // whose aspect-ratio patch would otherwise overwrite it.
                sets.append("kind = CASE WHEN kind = 'pano360' THEN kind ELSE ? END")
            } else {
                sets.append("kind = ?")
            }
            binds.append(.text(kind.rawValue))
        }
        if let phash = patch.perceptualHash { sets.append("phash = ?"); binds.append(.int(Int64(bitPattern: phash))) }
        if let exifDone = patch.exifDone { sets.append("exif_done = ?"); binds.append(.int(exifDone ? 1 : 0)) }
        guard !sets.isEmpty else { return }
        binds.append(.text(itemID))
        try run("UPDATE items SET \(sets.joined(separator: ", ")) WHERE id = ?", binds)
    }

    /// Batch form of `applyPatch` — one transaction and one actor hop for the
    /// whole batch instead of one per item. The deep scan pass applies a patch
    /// per file; at 63k files that was 63k actor hops, each taking the store
    /// away from the UI-facing queries.
    public func applyPatches(_ patches: [(String, MediaIndexMetadataPatch)]) throws {
        try Self.bailIfSuspending()
        guard !patches.isEmpty else { return }
        var thrown: Error?
        store.withTransaction {
            do {
                for (itemID, patch) in patches {
                    try applyPatch(itemID: itemID, patch: patch)
                }
            } catch { thrown = error }
        }
        if let thrown { throw thrown }
    }

    // MARK: - In-place reclassification (deep-rescan complement)

    /// Re-derive `kind = .pano360` for already-indexed items WITHOUT re-listing
    /// or re-reading the remote. HIGH PRECISION: promotes on the definitive
    /// name/dir hint over the stored path (`pano360NameHint` — incl. the
    /// dedicated `.insp`/`.insv`/`.360` container extensions) plus the
    /// dimensions-gated Insta360 export stem (`insta360ExportNameHint`).
    ///
    /// Equirectangular ASPECT RATIO is deliberately NOT used here — ordinary
    /// panoramas hit ~2:1 and were being mislabeled. Items with genuine GPano /
    /// equirectangular projection metadata are already promoted by the deep EXIF
    /// pass (see `MediaIndexScanner.deepPatch`), so the full deep rescan catches
    /// those; this fast path only needs the unambiguous name signal.
    ///
    /// Promotes plain photo/video/screenshot/panorama items — Live keeps its
    /// kind, and RAW is eligible ONLY via the precise Insta360 export rule
    /// (.dng exports), matching the scanner's classification rules (panorama
    /// is eligible because 360 always outranks it). Returns the number of
    /// rows promoted ACROSS BOTH PASSES — after the 360 sweep this chains into
    /// `reclassifyPanorama()`, so the single existing "Rescan" call site
    /// corrects 360s AND panoramas the instant the user triggers it, even
    /// before a full remote re-list completes.
    @discardableResult
    public func reclassifyPano360() throws -> Int {
        struct Row {
            let id: String; let path: String; let kind: String
            let width: Int?; let height: Int?
        }
        var rows: [Row] = []
        // `raw` is included ONLY for the Insta360 export-name rule below
        // (.dng exports) — the generic name hint keeps ignoring RAW, matching
        // the scanner's classification rules.
        try query(
            "SELECT id, path_enc, kind, width, height FROM items WHERE kind IN ('photo','video','screenshot','panorama','raw')",
            []
        ) { stmt in
            guard let path = self.decryptText(Self.blob(stmt, 1)) else { return }
            rows.append(Row(
                id: Self.text(stmt, 0), path: path, kind: Self.text(stmt, 2),
                width: sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 3)),
                height: sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 4))
            ))
        }

        var promotedIDs: [String] = []
        for row in rows {
            // Insta360 EXPORT stem (`IMG_…_00_NNN` / `VID_…_00_NNN`): same
            // dimensions gate as the scanner's deep pass — stills must be
            // 2:1 equirectangular (or unmeasured); videos never have parsed
            // dimensions, so the full name shape alone promotes them.
            let insta360 = MediaIndexScanner.insta360ExportNameHint(path: row.path)
                && (row.width == nil || row.height == nil
                    || MediaIndexScanner.isEquirectangularAspect(width: row.width, height: row.height))
            if row.kind == MediaIndexItem.Kind.raw.rawValue {
                if insta360 { promotedIDs.append(row.id) }
            } else if MediaIndexScanner.pano360NameHint(path: row.path) || insta360 {
                promotedIDs.append(row.id)
            }
        }

        if !promotedIDs.isEmpty {
            var thrown: Error?
            store.withTransaction {
                do {
                    for id in promotedIDs {
                        try run("UPDATE items SET kind = ? WHERE id = ?",
                                [.text(MediaIndexItem.Kind.pano360.rawValue), .text(id)])
                    }
                } catch { thrown = error }
            }
            if let thrown { throw thrown }
        }

        // Panorama pass runs SECOND: the 360 promotions above have already
        // claimed their rows, and the panorama sweep only ever touches
        // `kind = 'photo'` — a `.pano360` can never be demoted.
        let panoramas = try reclassifyPanorama()
        return promotedIDs.count + panoramas
    }

    /// Re-derive `kind = .panorama` for already-indexed PHOTOS without
    /// re-listing or re-reading the remote — the in-place complement to the
    /// scanner's deep-pass promotion, so existing indexed items get corrected
    /// on the next Rescan. Two signals, both from data already in the DB:
    ///
    ///   • stored EXIF pixel sizes with a long side ≥ ~1.9× the short side
    ///     (either orientation — vertical panoramas count), or
    ///   • the token-bounded `pano`/`panorama` name hint over the stored path.
    ///
    /// 360 always wins: only `kind = 'photo'` rows are eligible (never an
    /// existing `.pano360`), and any path the 360 name matcher claims is
    /// skipped here — `reclassifyPano360()` runs first and owns those.
    /// Returns the number of rows promoted.
    @discardableResult
    public func reclassifyPanorama() throws -> Int {
        struct Row {
            let id: String; let path: String; let kind: String
            let width: Int?; let height: Int?; let camera: String?
        }
        var rows: [Row] = []
        try query(
            "SELECT id, path_enc, width, height, camera_enc, kind FROM items WHERE kind IN ('photo','panorama')",
            []
        ) { stmt in
            guard let path = self.decryptText(Self.blob(stmt, 1)) else { return }
            rows.append(Row(
                id: Self.text(stmt, 0),
                path: path,
                kind: Self.text(stmt, 5),
                width: sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 2)),
                height: sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 3)),
                camera: sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : self.decryptText(Self.blob(stmt, 4))
            ))
        }

        // Qualification mirrors the scanner exactly: explicit name tokens are
        // trusted; ASPECT alone additionally requires `aspectPanoramaEligible`
        // (non-PNG + camera EXIF present) — ultrawide SCREENSHOTS hit ~2.4:1
        // and were being promoted before this gate existed.
        func qualifies(_ row: Row) -> Bool {
            guard !MediaIndexScanner.pano360NameHint(path: row.path) else { return false }
            if MediaIndexScanner.panoramaNameHint(path: row.path) { return true }
            return MediaIndexScanner.isPanoramicAspect(width: row.width, height: row.height)
                && MediaIndexScanner.aspectPanoramaEligible(path: row.path, camera: row.camera)
        }

        var promotedIDs: [String] = []
        var demoted: [(id: String, kind: String)] = []
        for row in rows {
            let isPanorama = qualifies(row)
            if row.kind == MediaIndexItem.Kind.photo.rawValue, isPanorama {
                promotedIDs.append(row.id)
            } else if row.kind == MediaIndexItem.Kind.panorama.rawValue, !isPanorama {
                // Repair prior false positives (pre-gate promotions): back to
                // screenshot when the name says so, else plain photo.
                let name = (row.path as NSString).lastPathComponent.lowercased()
                let target = (name.contains("screenshot") || name.contains("screen shot"))
                    ? MediaIndexItem.Kind.screenshot.rawValue
                    : MediaIndexItem.Kind.photo.rawValue
                demoted.append((row.id, target))
            }
        }
        guard !promotedIDs.isEmpty || !demoted.isEmpty else { return 0 }

        var thrown: Error?
        store.withTransaction {
            do {
                for id in promotedIDs {
                    try run("UPDATE items SET kind = ? WHERE id = ?",
                            [.text(MediaIndexItem.Kind.panorama.rawValue), .text(id)])
                }
                for (id, kind) in demoted {
                    try run("UPDATE items SET kind = ? WHERE id = ?", [.text(kind), .text(id)])
                }
            } catch { thrown = error }
        }
        if let thrown { throw thrown }
        return promotedIDs.count + demoted.count
    }

    // MARK: - Timelapse auto-albums

    /// Detect timelapse runs among a source's indexed items and materialize
    /// each as an auto-album (origin `.timelapse`) — see
    /// `MediaIndexTimelapseGrouper` for the (conservative) predicate. All raw
    /// frames are preserved: membership is pure `album_items` rows, the
    /// frames stay in the timeline untouched.
    ///
    /// IDEMPOTENT + STABLE via clear+rebuild: the pass first clears this
    /// source's timelapse-origin membership (and drops emptied albums), then
    /// re-materializes every detected run under its deterministic id
    /// (remote|folder|first-frame id). Rescans therefore UPDATE membership
    /// and the frame-count title instead of duplicating; runs that grew
    /// extend their album; a deep rescan rebuilds cleanly. Runs on in-store
    /// data only — no listing, no ranged reads — so the scanner calls it at
    /// the end of EVERY scan (normal + deep), and the pull path re-derives
    /// after each manifest merge (timelapse albums are deliberately NOT
    /// published in slices; see `exportSlice`).
    ///
    /// Returns the number of timelapse albums materialized.
    @discardableResult
    public func rebuildTimelapseAlbums(
        sourceID: String, minFrames: Int = MediaIndexTimelapseGrouper.defaultMinFrames,
        shouldStop: (@Sendable () -> Bool)? = nil
    ) throws -> Int {
        func stopping() -> Bool { shouldStop?() ?? AppSuspensionGate.isSuspending }

        // 1) Candidate frames: dated stills (photo/raw — a rig shoots JPG or
        //    DNG; screenshots/videos/panoramas are never timelapse frames).
        var frames: [MediaIndexTimelapseGrouper.Frame] = []
        var remote = ""
        try query("""
            SELECT id, path_enc, capture_ts, width, height, camera_enc, remote
            FROM items
            WHERE source_id = ? AND kind IN ('photo','raw') AND capture_ts IS NOT NULL
            """, [.text(sourceID)]) { stmt in
            guard let path = self.decryptText(Self.blob(stmt, 1)) else { return }
            remote = Self.text(stmt, 6)
            var camera: String?
            if sqlite3_column_type(stmt, 5) != SQLITE_NULL {
                camera = self.decryptText(Self.blob(stmt, 5))
            }
            frames.append(MediaIndexTimelapseGrouper.Frame(
                id: Self.text(stmt, 0),
                path: path,
                captureDate: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                width: sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 3)),
                height: sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 4)),
                camera: camera
            ))
        }
        let runs = MediaIndexTimelapseGrouper.detectRuns(frames: frames, minFrames: minFrames)

        // 2) Previous timelapse state for this source (membership diff also
        //    drives the FTS refresh below — removed members must lose the
        //    album title from their searchable text).
        var previousMembers = Set<String>()
        var hadPrevious = false
        try query("""
            SELECT ai.item_id
            FROM album_items ai
            JOIN albums a ON a.id = ai.album_id
            JOIN items i ON i.id = ai.item_id
            WHERE a.origin = ? AND i.source_id = ?
            """, [.text(MediaIndexAlbum.Origin.timelapse.rawValue), .text(sourceID)]) { stmt in
            hadPrevious = true
            previousMembers.insert(Self.text(stmt, 0))
        }
        let newMembers = Set(runs.flatMap { $0.frames.map(\.id) })
        guard hadPrevious || !runs.isEmpty else { return 0 }

        // Don't START the rebuild on the way to the background, and ABANDON one
        // that is under way. Step 3 has to stay ONE transaction — it clears
        // every timelapse album for the source and re-derives them, so a
        // committed half of it is worse than a stale whole — which means it is
        // exactly the kind of long, atomic write that gets the process killed
        // with 0xdead10cc if suspension lands mid-way. Checking only before it
        // began was not enough: 1265 was killed in its insert loop, having
        // started in the foreground. So the loop checks too and ROLLS BACK,
        // which keeps the previous albums whole. Everything here is re-derived
        // from `items` on the next scan or pull, so stopping costs only a delay.
        //
        // This is the frame that was still crashing after the first round of
        // chunking: rebuildTimelapseAlbums runs INSIDE RemoteIndexCache.pull,
        // so it inherits the pull's background assertion — and when that 30s
        // runway expires, something has to actually stop.
        if stopping() {
            fputs("⏸️ MediaIndex: timelapse rebuild skipped — app is suspending\n", stderr)
            return 0
        }

        // 3) Clear + rebuild in one transaction.
        var thrown: Error?
        var interrupted = false
        store.withRollbackableTransaction {
            do {
                let origin = MediaIndexAlbum.Origin.timelapse.rawValue
                try run("""
                    DELETE FROM album_items
                    WHERE album_id IN (SELECT id FROM albums WHERE origin = ?)
                      AND item_id IN (SELECT id FROM items WHERE source_id = ?)
                    """, [.text(origin), .text(sourceID)])
                try run("""
                    DELETE FROM albums WHERE origin = ?
                      AND id NOT IN (SELECT DISTINCT album_id FROM album_items)
                    """, [.text(origin)])
                for detected in runs {
                    if stopping() { interrupted = true; return false }
                    let albumID = MediaIndexTimelapseGrouper.albumID(
                        remote: remote, folder: detected.folder,
                        firstFrameID: detected.frames[0].id)
                    let title = MediaIndexTimelapseGrouper.title(
                        startDate: detected.startDate,
                        frameCount: detected.frames.count,
                        calendar: calendar)
                    // Upsert (not INSERT OR REPLACE): a grown run keeps its
                    // created_at and just refreshes the frame-count title.
                    try run("""
                        INSERT INTO albums (id, title, origin, created_at) VALUES (?,?,?,?)
                        ON CONFLICT(id) DO UPDATE SET title = excluded.title
                        """, [.text(albumID), .text(title), .text(origin),
                              .real(Date().timeIntervalSince1970)])
                    for frame in detected.frames {
                        if stopping() { interrupted = true; return false }
                        try run("INSERT OR IGNORE INTO album_items (album_id, item_id) VALUES (?,?)",
                                [.text(albumID), .text(frame.id)])
                    }
                }
            } catch { thrown = error }
            return true
        }
        if let thrown { throw thrown }
        if interrupted {
            fputs("⏸️ MediaIndex: timelapse rebuild rolled back — app is suspending\n", stderr)
            return 0
        }

        // 4) Album titles are part of members' searchable text — refresh
        //    every item whose membership (or album title) may have changed.
        try refreshSearchText(itemIDs: previousMembers.union(newMembers))
        return runs.count
    }

    // MARK: - User state

    public func setFavorite(itemID: String, favorite: Bool) throws {
        try run("UPDATE items SET favorite = ? WHERE id = ?", [.int(favorite ? 1 : 0), .text(itemID)])
    }

    public func setRating(itemID: String, rating: Int?) throws {
        if let rating {
            try run(
                "INSERT OR REPLACE INTO ratings (item_id, rating, updated_at) VALUES (?,?,?)",
                [.text(itemID), .int(Int64(rating)), .real(Date().timeIntervalSince1970)]
            )
        } else {
            try run("DELETE FROM ratings WHERE item_id = ?", [.text(itemID)])
        }
    }

    // MARK: - Albums

    @discardableResult
    public func ensureAlbum(title: String, origin: MediaIndexAlbum.Origin) throws -> String {
        let id = Self.albumID(title: title, origin: origin)
        try run(
            "INSERT OR IGNORE INTO albums (id, title, origin, created_at) VALUES (?,?,?,?)",
            [.text(id), .text(title), .text(origin.rawValue), .real(Date().timeIntervalSince1970)]
        )
        return id
    }

    public func addToAlbum(albumID: String, itemIDs: [String]) throws {
        guard !itemIDs.isEmpty else { return }
        var thrown: Error?
        store.withTransaction {
            do {
                for itemID in itemIDs {
                    try run(
                        "INSERT OR IGNORE INTO album_items (album_id, item_id) VALUES (?,?)",
                        [.text(albumID), .text(itemID)]
                    )
                }
            } catch { thrown = error }
        }
        if let thrown { throw thrown }
        // Album titles are part of an item's searchable text.
        try refreshSearchText(itemIDs: itemIDs)
    }

    /// Set an item's `.sidecar`-origin album membership to EXACTLY `titles`.
    ///
    /// Replace, not union — and that's the whole point. Membership used to be
    /// applied additively (`addToAlbum`), which meant a removal could never
    /// converge: the user takes a photo out of an album, we rewrite its
    /// sidecar without that album, the next scan re-parses the sidecar... and
    /// the stale row survives, forever, because nothing ever deleted it.
    /// Making the sidecar authoritative for `.sidecar` albums is what lets a
    /// rescan reproduce the user's edit instead of undoing it.
    ///
    /// Only `.sidecar`-origin albums are touched: `.user` albums aren't backed
    /// by a sidecar, and `.timelapse` albums are cleared and rebuilt by
    /// `rebuildTimelapseAlbums` on every scan.
    ///
    /// CALLER CONTRACT: only call this for items whose sidecar was actually
    /// read this pass. An item whose sidecar wasn't re-parsed must never be
    /// passed `[]` — that would read as "no albums" and wipe real membership.
    public func setSidecarAlbums(itemID: String, titles: [String]) throws {
        try Self.bailIfSuspending()
        var thrown: Error?
        store.withTransaction {
            do {
                try run(
                    """
                    DELETE FROM album_items WHERE item_id = ? AND album_id IN (
                        SELECT id FROM albums WHERE origin = ?
                    )
                    """,
                    [.text(itemID), .text(MediaIndexAlbum.Origin.sidecar.rawValue)]
                )
                for title in titles {
                    let albumID = try ensureAlbum(title: title, origin: .sidecar)
                    try run(
                        "INSERT OR IGNORE INTO album_items (album_id, item_id) VALUES (?,?)",
                        [.text(albumID), .text(itemID)]
                    )
                }
                // GC sidecar albums that just lost their last member, so a
                // renamed/removed album doesn't linger as an empty shelf.
                try run(
                    """
                    DELETE FROM albums WHERE origin = ? AND id NOT IN (
                        SELECT DISTINCT album_id FROM album_items
                    )
                    """,
                    [.text(MediaIndexAlbum.Origin.sidecar.rawValue)]
                )
            } catch { thrown = error }
        }
        if let thrown { throw thrown }
        // Album titles are part of an item's searchable text.
        try refreshSearchText(itemID: itemID, filename: nil)
    }

    /// Distinct `.sidecar`-origin album titles that any of `itemIDs` belongs
    /// to — the set a "Remove from …" affordance can offer for a selection.
    public func sidecarAlbumTitles(itemIDs: [String]) throws -> [String] {
        guard !itemIDs.isEmpty else { return [] }
        var titles: Set<String> = []
        var index = 0
        while index < itemIDs.count {
            let upper = Swift.min(index + 500, itemIDs.count)
            let chunk = Array(itemIDs[index..<upper])
            index = upper
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            var binds: [SQLValue] = [.text(MediaIndexAlbum.Origin.sidecar.rawValue)]
            binds.append(contentsOf: chunk.map { SQLValue.text($0) })
            try query(
                """
                SELECT DISTINCT a.title FROM albums a
                JOIN album_items ai ON ai.album_id = a.id
                WHERE a.origin = ? AND ai.item_id IN (\(placeholders))
                """,
                binds
            ) { stmt in
                titles.insert(Self.text(stmt, 0))
            }
        }
        return titles.sorted()
    }

    /// Remove items from one album. (`addToAlbum`'s missing counterpart — the
    /// store had no way to un-file anything.)
    public func removeFromAlbum(albumID: String, itemIDs: [String]) throws {
        guard !itemIDs.isEmpty else { return }
        var thrown: Error?
        store.withTransaction {
            do {
                for itemID in itemIDs {
                    try run(
                        "DELETE FROM album_items WHERE album_id = ? AND item_id = ?",
                        [.text(albumID), .text(itemID)]
                    )
                }
            } catch { thrown = error }
        }
        if let thrown { throw thrown }
        try refreshSearchText(itemIDs: itemIDs)
    }

    /// Delete an album and its membership rows. The items themselves are
    /// untouched — this un-files, it does not delete media.
    public func deleteAlbum(id: String) throws {
        var thrown: Error?
        var affected: [String] = []
        store.withTransaction {
            do {
                try query("SELECT item_id FROM album_items WHERE album_id = ?", [.text(id)]) { stmt in
                    affected.append(Self.text(stmt, 0))
                }
                try run("DELETE FROM album_items WHERE album_id = ?", [.text(id)])
                try run("DELETE FROM albums WHERE id = ?", [.text(id)])
            } catch { thrown = error }
        }
        if let thrown { throw thrown }
        try refreshSearchText(itemIDs: affected)
    }

    // MARK: - Scene labels (written by Phase C analysis)

    public func setSceneLabels(itemID: String, labels: [(label: String, confidence: Double)]) throws {
        try run("DELETE FROM scene_labels WHERE item_id = ?", [.text(itemID)])
        for entry in labels {
            try run(
                "INSERT OR REPLACE INTO scene_labels (item_id, label, confidence) VALUES (?,?,?)",
                [.text(itemID), .text(entry.label), .real(entry.confidence)]
            )
        }
        try refreshSearchText(itemID: itemID, filename: nil)
    }

    // MARK: - Single item

    public func item(id: String) throws -> MediaIndexItem? {
        var out: MediaIndexItem?
        try query(Self.itemSelect + " WHERE i.id = ?", [.text(id)]) { stmt in
            out = self.itemFromRow(stmt)
        }
        return out
    }

    // MARK: - MediaIndexQuerying

    public func sections(zoom: TimelineZoom, filter: MediaFilter) async throws -> [TimelineSection] {
        let (whereSQL, binds) = filterClause(filter)
        // Bucketing runs in Swift with the injected calendar (SQLite's
        // 'localtime' can't be pinned per-connection, and section boundaries
        // must agree exactly with items(inSection:)). One pass over the
        // capture timestamps; ~8 bytes/item, cheap even at 100k items.
        var timestamps: [Double] = []
        try query(
            "SELECT i.capture_ts \(Self.itemFrom) WHERE i.capture_ts IS NOT NULL\(whereSQL) ORDER BY i.capture_ts DESC",
            binds
        ) { stmt in
            timestamps.append(sqlite3_column_double(stmt, 0))
        }

        var sections: [TimelineSection] = []
        var currentKey: String?
        var currentCount = 0
        var currentNewest: Double = 0
        var currentOldest: Double = 0
        func flush() {
            guard let key = currentKey else { return }
            sections.append(TimelineSection(
                id: key,
                title: sectionTitle(forID: key),
                startDate: Date(timeIntervalSince1970: currentOldest),
                endDate: Date(timeIntervalSince1970: currentNewest),
                itemCount: currentCount
            ))
        }
        for ts in timestamps {
            let key = sectionID(zoom: zoom, timestamp: ts)
            if key != currentKey {
                flush()
                currentKey = key
                currentCount = 0
                currentNewest = ts
            }
            currentCount += 1
            currentOldest = ts
        }
        flush()

        var noDateCount = 0
        try query(
            "SELECT COUNT(*) \(Self.itemFrom) WHERE i.capture_ts IS NULL\(whereSQL)",
            binds
        ) { stmt in
            noDateCount = Int(sqlite3_column_int64(stmt, 0))
        }
        if noDateCount > 0 {
            sections.append(TimelineSection(
                id: TimelineSection.noDateID,
                title: Self.noDateTitle,
                startDate: nil,
                endDate: nil,
                itemCount: noDateCount
            ))
        }
        return sections
    }

    public func items(inSection sectionID: TimelineSection.ID, filter: MediaFilter) async throws -> [MediaIndexItem] {
        try sectionItems(sectionID: sectionID, filter: filter, limit: nil)
    }

    /// Cheaper windowed variant for grids that render a capped number of
    /// cells per section (tvOS month grid): the first `limit` items in
    /// display order. SQLite stops the scan at the LIMIT, so only the
    /// returned rows pay the per-row path/GPS decrypt.
    public func items(
        inSection sectionID: TimelineSection.ID, filter: MediaFilter, limit: Int
    ) async throws -> [MediaIndexItem] {
        try sectionItems(sectionID: sectionID, filter: filter, limit: limit)
    }

    /// One page of a section in display order, for grids that keep only the
    /// rows near the focus loaded (tvOS Photos). SQLite skips the OFFSET rows
    /// without decrypting them.
    public func items(
        inSection sectionID: TimelineSection.ID, filter: MediaFilter, limit: Int, offset: Int
    ) async throws -> [MediaIndexItem] {
        try sectionItems(sectionID: sectionID, filter: filter, limit: limit, offset: offset)
    }

    private func sectionItems(
        sectionID: TimelineSection.ID, filter: MediaFilter, limit: Int?, offset: Int? = nil
    ) throws -> [MediaIndexItem] {
        let (whereSQL, binds) = filterClause(filter)
        if sectionID == TimelineSection.noDateID {
            return try fetchItems(
                where: "i.capture_ts IS NULL\(whereSQL)",
                binds: binds,
                order: "i.mtime DESC, i.id",
                limit: limit,
                offset: offset
            )
        }
        guard let range = sectionDateRange(forID: sectionID) else { return [] }
        return try fetchItems(
            where: "i.capture_ts >= ? AND i.capture_ts < ?\(whereSQL)",
            binds: [.real(range.lowerBound.timeIntervalSince1970),
                    .real(range.upperBound.timeIntervalSince1970)] + binds,
            order: "i.capture_ts DESC, i.id",
            limit: limit,
            offset: offset
        )
    }

    public func allGPSItems(filter: MediaFilter) async throws -> [MediaIndexItem] {
        let (whereSQL, binds) = filterClause(filter)
        return try fetchItems(
            where: "i.has_gps = 1\(whereSQL)",
            binds: binds,
            order: "i.capture_ts DESC, i.id"
        )
    }

    // MARK: - Remote index cache (cross-device sync)

    /// AES-GCM key for the LOCAL thumbnail mirror of the `.enterspace/` cache
    /// (RemoteThumbnailMirror), HKDF-derived from the SAME stable
    /// "media-index" KEK that unlocks this DB. The REMOTE `.enterspace/`
    /// payloads are PLAINTEXT since layout v2 — they only contain data derived
    /// from media already stored plaintext on that remote (and ride rclone
    /// crypt automatically when the user encrypts the remote) — so this key
    /// now exists solely to keep the on-device mirror encrypted at rest, the
    /// app-wide standard for local caches. The `info` string namespaces this
    /// subkey so it never equals the DB DEK/KEK or any other subsystem's key.
    /// Returns nil only when the KEK can't be resolved right now (device
    /// locked) — callers no-op and retry later.
    @MainActor
    public static func remoteCacheKey() -> SymmetricKey? {
        guard let stable = StableLocalDBKEK.valueIfAvailable(for: .mediaIndex) else { return nil }
        guard let seed = Data(base64Encoded: stable) ?? stable.data(using: .utf8),
              !seed.isEmpty else { return nil }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: seed),
            info: Data("enter-space-media-index-remote-cache-v1".utf8),
            outputByteCount: 32
        )
    }

    /// AES-GCM key for the OFFLINE MEDIA store (`OfflineMediaStore`) — the
    /// E2EE-at-rest local copies of ORIGINAL media bytes the user explicitly
    /// downloads for offline use. HKDF-derived from the SAME stable
    /// "media-index" KEK as `remoteCacheKey()`, but with a distinct `info`
    /// string so the offline-media subkey never equals the DB DEK/KEK, the
    /// thumbnail-mirror key, or any other subsystem's key. Returns nil only
    /// when the KEK can't be resolved right now (device locked) — callers
    /// no-op and retry later.
    @MainActor
    public static func offlineMediaKey() -> SymmetricKey? {
        guard let stable = StableLocalDBKEK.valueIfAvailable(for: .mediaIndex) else { return nil }
        guard let seed = Data(base64Encoded: stable) ?? stable.data(using: .utf8),
              !seed.isEmpty else { return nil }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: seed),
            info: Data("enter-space-offline-media-v1".utf8),
            outputByteCount: 32
        )
    }

    /// Serialize every row belonging to `sourceID` into a
    /// `RemoteCacheManifest`, ready to be JSON-encoded + uploaded (plaintext)
    /// to the source's `.enterspace/media-index/` folder. Includes content
    /// fields AND roaming user state
    /// (favorite / rating / album membership / scene labels) so a fresh device
    /// pulls a complete, browsable slice with no rescan. `generation` is the
    /// source's current scan generation — pull sites skip re-applying a
    /// manifest whose generation they've already merged.
    public func exportSlice(sourceID: String) throws -> RemoteCacheManifest {
        let scan = try scanState(sourceID: sourceID)
        var rows: [RemoteCacheItem] = []
        try query("""
            SELECT i.id, i.remote, i.path_enc, i.kind, i.size, i.mtime, i.capture_ts,
                   i.width, i.height, i.duration, i.gps_enc, i.camera_enc,
                   i.favorite, i.phash, i.content_hash, i.exif_done, r.rating
            FROM items i LEFT JOIN ratings r ON r.item_id = i.id
            WHERE i.source_id = ?
            ORDER BY i.id
            """, [.text(sourceID)]) { stmt in
            guard let path = self.decryptText(Self.blob(stmt, 2)) else { return }
            // Never publish dot-directory junk (pre-exclusion `.enterspace/`
            // thumbs a not-yet-repaired index may still hold) — exporting it
            // would re-seed the junk on every pulling device.
            guard !MediaIndexScanner.isExcludedPath(path) else { return }
            var lat: Double?
            var lon: Double?
            if sqlite3_column_type(stmt, 10) != SQLITE_NULL,
               let gps = self.store.decrypt(Self.blob(stmt, 10)),
               let coords = Self.gpsFromBlob(gps) {
                lat = coords.lat; lon = coords.lon
            }
            var camera: String?
            if sqlite3_column_type(stmt, 11) != SQLITE_NULL {
                camera = self.store.decrypt(Self.blob(stmt, 11)).flatMap { String(data: $0, encoding: .utf8) }
            }
            rows.append(RemoteCacheItem(
                id: Self.text(stmt, 0),
                remote: Self.text(stmt, 1),
                path: path,
                kind: Self.text(stmt, 3),
                size: sqlite3_column_int64(stmt, 4),
                mtime: sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 5),
                captureTS: sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 6),
                width: sqlite3_column_type(stmt, 7) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 7)),
                height: sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 8)),
                duration: sqlite3_column_type(stmt, 9) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 9),
                latitude: lat, longitude: lon,
                camera: camera,
                favorite: sqlite3_column_int64(stmt, 12) != 0,
                phash: sqlite3_column_type(stmt, 13) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 13),
                contentHash: sqlite3_column_type(stmt, 14) == SQLITE_NULL ? nil : Self.text(stmt, 14),
                exifDone: sqlite3_column_int64(stmt, 15) != 0,
                rating: sqlite3_column_type(stmt, 16) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 16)),
                albums: [],
                sceneLabels: []
            ))
        }

        // Album membership (title + origin) and scene labels per item — folded
        // in so the pulling device reconstructs albums + search text locally.
        let ids = Set(rows.map(\.id))
        var albumsByItem: [String: [RemoteCacheAlbumRef]] = [:]
        // Timelapse auto-albums are DELIBERATELY not published: their ids are
        // deterministic over in-manifest data, so every device (old builds
        // included — they don't know the "timelapse" origin raw value) just
        // re-derives them locally via `rebuildTimelapseAlbums` after a scan
        // or pull. Publishing them by title would duplicate on every
        // frame-count change (the count is part of the title).
        try query("""
            SELECT ai.item_id, a.title, a.origin
            FROM album_items ai JOIN albums a ON a.id = ai.album_id
            WHERE ai.item_id IN (SELECT id FROM items WHERE source_id = ?)
              AND a.origin != 'timelapse'
            """, [.text(sourceID)]) { stmt in
            let itemID = Self.text(stmt, 0)
            guard ids.contains(itemID) else { return }
            albumsByItem[itemID, default: []].append(
                RemoteCacheAlbumRef(title: Self.text(stmt, 1), origin: Self.text(stmt, 2))
            )
        }
        var labelsByItem: [String: [RemoteCacheSceneLabel]] = [:]
        try query("""
            SELECT sl.item_id, sl.label, sl.confidence
            FROM scene_labels sl
            WHERE sl.item_id IN (SELECT id FROM items WHERE source_id = ?)
            """, [.text(sourceID)]) { stmt in
            let itemID = Self.text(stmt, 0)
            guard ids.contains(itemID) else { return }
            labelsByItem[itemID, default: []].append(
                RemoteCacheSceneLabel(
                    label: Self.text(stmt, 1),
                    confidence: sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 2)
                )
            )
        }
        for i in rows.indices {
            rows[i].albums = albumsByItem[rows[i].id] ?? []
            rows[i].sceneLabels = labelsByItem[rows[i].id] ?? []
        }

        return RemoteCacheManifest(
            schemaVersion: RemoteCacheManifest.currentSchemaVersion,
            sourceID: sourceID,
            generation: scan?.generation ?? 0,
            publishedAt: Date(),
            items: rows
        )
    }

    /// Merge a `RemoteCacheManifest` (pulled from a peer device via the
    /// remote) into this store. LWW discipline:
    ///  * Content-derived fields are taken from the row with the newer `mtime`
    ///    (falling back to the incoming row when the item is new locally).
    ///  * Roaming USER STATE (favorite / rating) is merged newest-wins by the
    ///    manifest's `publishedAt` vs. the local scan_state's last_scan — we
    ///    NEVER clobber a locally-newer favorite/rating with an older remote
    ///    value. When the manifest is at least as new, remote user-state wins.
    ///  * Album membership + scene labels are additively re-materialized
    ///    (idempotent; INSERT OR IGNORE), never removed.
    ///
    /// The merge runs in CHUNKED transactions with a `Task.yield()` between
    /// chunks so UI-facing queries interleave — a 41k-item manifest merged in
    /// one transaction held this actor for the whole pass and froze every
    /// timeline query behind it (Apple TV pull-sync). Chunking is additive-safe:
    /// rows are upserts, and the generation baseline is only adopted after the
    /// final chunk commits, so an interrupted import re-pulls cleanly.
    /// Returns the number of items inserted-or-updated.
    @discardableResult
    public func importSlice(_ manifest: RemoteCacheManifest, sourceID: String) async throws -> Int {
        try await mergeSlice(manifest, sourceID: sourceID).changed
    }

    /// `importSlice`, also reporting whether the whole manifest was merged.
    ///
    /// ROWS THE MANIFEST WOULD NOT CHANGE ARE NOT WRITTEN. The store's rows
    /// for the source are read once up front (`mergeBaseline`), and a manifest
    /// row is only handed to SQLite when the merge rules above would actually
    /// change something for it: its content differs, it carries an EXIF field,
    /// favourite, rating, album or scene label we lack, or it has no search
    /// text. Everything else is skipped in memory. A device that already holds
    /// the manifest therefore re-merges it without taking the write lock at
    /// all, and a merge that was interrupted picks up where it stopped instead
    /// of rewriting what it already wrote. The rules themselves are unchanged:
    /// a skipped row is one the old row-by-row upsert would have rewritten
    /// with the values it already had.
    ///
    /// - Parameter shouldStop: test seam for the suspension check; nil reads
    ///   `AppSuspensionGate.isSuspending`.
    public func mergeSlice(
        _ manifest: RemoteCacheManifest, sourceID: String,
        shouldStop: (@Sendable () -> Bool)? = nil
    ) async throws -> MediaIndexSliceMergeOutcome {
        guard manifest.schemaVersion <= RemoteCacheManifest.currentSchemaVersion else {
            return MediaIndexSliceMergeOutcome(changed: 0, complete: true)
        }
        func stopping() -> Bool { shouldStop?() ?? AppSuspensionGate.isSuspending }

        // RE-KEY THE PUBLISHER'S ROWS TO OUR OWN REMOTE NICKNAME.
        //
        // `stableID` embeds the REMOTE NAME, but a remote name is a purely
        // LOCAL nickname for a piece of storage — two devices can (and do)
        // call the same storage different things. Importing a peer's ids
        // verbatim therefore minted a SECOND row for every file: same folder,
        // same bytes, different id, because the publisher's rclone.conf said
        // "PCloud Syncs" where ours says "Fortified".
        //
        // It also self-perpetuated. A scan correctly deleted those rows (they
        // are in the cursor but not in the listing, which yields OUR ids), and
        // the next pull re-imported them — a fight the pull won, so the index
        // sat at a permanent multiple of its true size.
        //
        // The manifest describes files in THIS source's folder, so our
        // source's remote is the authoritative local name for them. Re-keying
        // makes a peer's row collide with our own by id, which is what the
        // whole merge below already knows how to handle: it MERGES instead of
        // duplicating.
        //
        // Note: remote-published thumbnails are named with the PUBLISHER's
        // stableID, so re-keyed items miss the peer's thumbs and regenerate
        // their own. That's a cache miss, not data loss — and strictly better
        // than a doubled index.
        let localRemote = try sourceRemote(id: sourceID)
        let items: [RemoteCacheItem] = manifest.items.map { row in
            guard let localRemote, row.remote != localRemote else { return row }
            var r = row
            r.remote = localRemote
            r.id = Self.stableID(remote: localRemote, path: row.path)
            return r
        }

        // Local baselines for the LWW decision and for skipping rows the
        // manifest would not change.
        var baseline = try mergeBaseline(sourceID: sourceID)
        let localScan = try scanState(sourceID: sourceID)
        let localLastScan = localScan?.lastScan ?? .distantPast
        // Roaming user-state wins for the remote only when the manifest is at
        // least as fresh as our last local scan (older remote never overwrites).
        let remoteUserStateWins = manifest.publishedAt >= localLastScan

        var localRating: [String: Int] = [:]
        try query("""
            SELECT item_id, rating FROM ratings
            WHERE item_id IN (SELECT id FROM items WHERE source_id = ?)
            """, [.text(sourceID)]) { stmt in
            localRating[Self.text(stmt, 0)] = Int(sqlite3_column_int64(stmt, 1))
        }
        // What is already materialized, so the additive album / scene-label
        // merge only issues the INSERTs that would add something.
        var knownAlbums = Set<String>()
        try query("SELECT id FROM albums", []) { stmt in
            knownAlbums.insert(Self.text(stmt, 0))
        }
        var memberships: [String: Set<String>] = [:]
        try query("""
            SELECT item_id, album_id FROM album_items
            WHERE item_id IN (SELECT id FROM items WHERE source_id = ?)
            """, [.text(sourceID)]) { stmt in
            memberships[Self.text(stmt, 0), default: []].insert(Self.text(stmt, 1))
        }
        var labels: [String: Set<String>] = [:]
        try query("""
            SELECT item_id, label FROM scene_labels
            WHERE item_id IN (SELECT id FROM items WHERE source_id = ?)
            """, [.text(sourceID)]) { stmt in
            labels[Self.text(stmt, 0), default: []].insert(Self.text(stmt, 1))
        }
        // Items with no search text: a merge that committed its rows and then
        // died before the full-text pass. They are refreshed even when nothing
        // else about them changed, so skipping unchanged rows cannot strand
        // them unsearchable.
        var missingSearchText = Set<String>()
        try query("""
            SELECT id FROM items
            WHERE source_id = ? AND id NOT IN (SELECT c0 FROM search_fts_content)
            """, [.text(sourceID)]) { stmt in
            missingSearchText.insert(Self.text(stmt, 0))
        }

        // Album ids are a SHA-256 of origin + title; a library has a handful
        // of albums and tens of thousands of references to them.
        var albumIDs: [String: (id: String, origin: MediaIndexAlbum.Origin)] = [:]
        func album(_ ref: RemoteCacheAlbumRef) -> (id: String, origin: MediaIndexAlbum.Origin) {
            let key = ref.origin + "\u{0}" + ref.title
            if let known = albumIDs[key] { return known }
            let origin = MediaIndexAlbum.Origin(rawValue: ref.origin) ?? .user
            let resolved = (id: Self.albumID(title: ref.title, origin: origin), origin: origin)
            albumIDs[key] = resolved
            return resolved
        }
        func lacksAlbumsOrLabels(_ row: RemoteCacheItem) -> Bool {
            if !row.albums.isEmpty {
                let have = memberships[row.id]
                for ref in row.albums {
                    let id = album(ref).id
                    if !knownAlbums.contains(id) || !(have?.contains(id) ?? false) { return true }
                }
            }
            if !row.sceneLabels.isEmpty {
                let have = labels[row.id]
                for label in row.sceneLabels where !(have?.contains(label.label) ?? false) { return true }
            }
            return false
        }
        /// Additive album + scene-label materialization for one row (INSERT OR
        /// IGNORE, never removed). True when it added something.
        func mergeAlbumsAndLabels(_ row: RemoteCacheItem) throws -> Bool {
            var added = false
            for ref in row.albums {
                let resolved = album(ref)
                if !knownAlbums.contains(resolved.id) {
                    try run("INSERT OR IGNORE INTO albums (id, title, origin, created_at) VALUES (?,?,?,?)",
                            [.text(resolved.id), .text(ref.title), .text(resolved.origin.rawValue),
                             .real(Date().timeIntervalSince1970)])
                    knownAlbums.insert(resolved.id)
                }
                if !(memberships[row.id]?.contains(resolved.id) ?? false) {
                    try run("INSERT OR IGNORE INTO album_items (album_id, item_id) VALUES (?,?)",
                            [.text(resolved.id), .text(row.id)])
                    if store.changes > 0 { added = true }
                    memberships[row.id, default: []].insert(resolved.id)
                }
            }
            for label in row.sceneLabels where !(labels[row.id]?.contains(label.label) ?? false) {
                try run("INSERT OR IGNORE INTO scene_labels (item_id, label, confidence) VALUES (?,?,?)",
                        [.text(row.id), .text(label.label),
                         label.confidence.map { .real($0) } ?? .null])
                if store.changes > 0 { added = true }
                labels[row.id, default: []].insert(label.label)
            }
            return added
        }
        /// Favourite and rating to store, honoring LWW: the manifest's when it
        /// is at least as fresh as our last scan, otherwise ours.
        func userState(_ row: RemoteCacheItem, _ local: MediaIndexMergeBaseline?) -> (favorite: Bool, rating: Int?) {
            if remoteUserStateWins { return (row.favorite, row.rating) }
            return (local?.favorite ?? row.favorite, localRating[row.id] ?? row.rating)
        }
        /// Whether merging `row` would write anything. Mirrors, branch for
        /// branch, what the transaction below does with the row.
        func needsWrite(_ row: RemoteCacheItem) -> Bool {
            guard !MediaIndexScanner.isExcludedPath(row.path) else { return false }
            guard let local = baseline[row.id] else { return true }
            if Self.localIsNewer(local, than: row) {
                if remoteUserStateWins {
                    if local.favorite != row.favorite { return true }
                    if let rating = row.rating, localRating[row.id] != rating { return true }
                }
                return lacksAlbumsOrLabels(row)
            }
            let state = userState(row, local)
            if !contentMatches(local, row, favorite: state.favorite) { return true }
            if let rating = state.rating, localRating[row.id] != rating { return true }
            return lacksAlbumsOrLabels(row) || missingSearchText.contains(row.id)
        }

        var changed = 0
        var interrupted = false
        let batchSize = Self.writeChunk
        var batchStart = 0
        while batchStart < items.count {
            let batchEnd = Swift.min(batchStart + batchSize, items.count)
            // Only the rows that need a write reach SQLite. A chunk with none
            // opens no transaction, so it never holds the write lock.
            let batch = items[batchStart..<batchEnd].filter(needsWrite)
            batchStart = batchEnd
            // FTS5 is the expensive half of this loop — a sample of a launch
            // pull put 554 of 896 frames inside fts5NextMethod, under
            // refreshSearchText, inside THIS transaction. Collect the rows here
            // and index them in a second, separate transaction below so the
            // merge commits (and readers see the rows) without waiting on the
            // full-text rebuild.
            var pendingFTS: [(id: String, name: String)] = []
            if !batch.isEmpty {
                try writeTransaction {
                for row in batch {
                    // Suspension can land in the MIDDLE of a chunk, not just at
                    // the boundary below. The boundary check only runs once the
                    // whole 400-row chunk has been written, and a chunk of
                    // encrypt + upsert + FTS refresh can easily outlive the
                    // runway `withAssertion` bought us — which is exactly how
                    // two device logs caught this loop still inside
                    // `BEGIN IMMEDIATE` (sqlite3/pread under refreshSearchText)
                    // when RunningBoard killed us with 0xdead10cc.
                    //
                    // Breaking here bounds the lock hold to the row in flight
                    // plus the COMMIT, instead of the rest of the chunk. It is
                    // as resumable as the boundary bail: every write above is an
                    // idempotent upsert and the generation is not adopted for a
                    // partial import, so the next pull re-merges from the top
                    // (and skips what this pass already wrote).
                    //
                    // `interrupted` makes the bail stick. The boundary check
                    // below re-reads the gate, and if the user came straight
                    // back it would read false, carry on with the next chunk,
                    // and adopt the generation with the rest of this chunk
                    // never merged.
                    if stopping() { interrupted = true; break }
                    let name = (row.path as NSString).lastPathComponent
                    let local = baseline[row.id]
                    // Content LWW: skip when the local copy is strictly newer.
                    if let local, Self.localIsNewer(local, than: row) {
                        // Local content newer — still let remote user-state
                        // apply if it's fresher, then move on.
                        if remoteUserStateWins {
                            if local.favorite != row.favorite {
                                try run("UPDATE items SET favorite = ? WHERE id = ?",
                                        [.int(row.favorite ? 1 : 0), .text(row.id)])
                                baseline[row.id]?.favorite = row.favorite
                            }
                            if let rating = row.rating, localRating[row.id] != rating {
                                try applyRatingRemote(itemID: row.id, rating: rating)
                                localRating[row.id] = rating
                            }
                        }
                        // A new album title is searchable text.
                        if try mergeAlbumsAndLabels(row) { pendingFTS.append((row.id, name)) }
                        continue
                    }

                    // Resolve final user-state honoring LWW.
                    let state = userState(row, local)
                    var wrote = false
                    if local.map({ !contentMatches($0, row, favorite: state.favorite) }) ?? true {
                        let pathEnc = try self.encryptOrThrow(Data(row.path.utf8))
                        var gpsEnc: Data?
                        if let lat = row.latitude, let lon = row.longitude {
                            gpsEnc = try self.encryptOrThrow(Self.gpsBlob(lat: lat, lon: lon))
                        }
                        var cameraEnc: Data?
                        if let camera = row.camera {
                            cameraEnc = try self.encryptOrThrow(Data(camera.utf8))
                        }
                        try run("""
                            INSERT INTO items (id, source_id, remote, path_enc, kind, size, mtime, capture_ts,
                                               width, height, duration, gps_enc, has_gps, camera_enc,
                                               favorite, phash, content_hash, exif_done, generation)
                            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                            ON CONFLICT(id) DO UPDATE SET
                                remote = excluded.remote,
                                path_enc = excluded.path_enc,
                                kind = excluded.kind,
                                size = excluded.size,
                                mtime = excluded.mtime,
                                -- AN IMPORT MUST NEVER DOWNGRADE WHAT WE ALREADY KNOW.
                                --
                                -- These columns are all derived from the deep
                                -- EXIF/moov read, and a peer that hasn't finished its
                                -- own pass publishes them as NULL / exif_done=0. This
                                -- used to be harmless only because the nickname bug
                                -- gave peer rows different ids, so they never
                                -- collided. Re-keying them to the local remote made
                                -- the merge WORK — and instantly turned it
                                -- destructive: the pull overwrote locally-read EXIF
                                -- with the peer's blanks, the scan re-read it, the
                                -- next pull wiped it again. Measured on a real
                                -- library: exif_done falling ~40/sec while a scan
                                -- climbed at ~55/sec. It never converges.
                                --
                                -- COALESCE keeps ours when the peer has nothing, and
                                -- takes the peer's when it read something we didn't —
                                -- so the pool is the UNION of what either device
                                -- learned, which is the entire point of sharing it.
                                capture_ts = COALESCE(excluded.capture_ts, items.capture_ts),
                                width = COALESCE(excluded.width, items.width),
                                height = COALESCE(excluded.height, items.height),
                                duration = COALESCE(excluded.duration, items.duration),
                                gps_enc = COALESCE(excluded.gps_enc, items.gps_enc),
                                has_gps = MAX(items.has_gps, excluded.has_gps),
                                camera_enc = COALESCE(excluded.camera_enc, items.camera_enc),
                                favorite = excluded.favorite,
                                phash = COALESCE(excluded.phash, items.phash),
                                content_hash = COALESCE(excluded.content_hash, items.content_hash),
                                -- Once EITHER device has read the EXIF, it's read.
                                -- Letting a peer's 0 win puts the file back in the
                                -- repair queue forever.
                                exif_done = MAX(items.exif_done, excluded.exif_done)
                            """, [
                                .text(row.id), .text(sourceID), .text(row.remote), .blob(pathEnc),
                                .text(row.kind), .int(row.size),
                                row.mtime.map { .real($0) } ?? .null,
                                row.captureTS.map { .real($0) } ?? .null,
                                row.width.map { .int(Int64($0)) } ?? .null,
                                row.height.map { .int(Int64($0)) } ?? .null,
                                row.duration.map { .real($0) } ?? .null,
                                gpsEnc.map { .blob($0) } ?? .null,
                                .int(gpsEnc == nil ? 0 : 1),
                                cameraEnc.map { .blob($0) } ?? .null,
                                .int(state.favorite ? 1 : 0),
                                row.phash.map { .int($0) } ?? .null,
                                row.contentHash.map { .text($0) } ?? .null,
                                .int(row.exifDone ? 1 : 0),
                                .int(manifest.generation),
                            ])
                        wrote = true
                    }
                    if let rating = state.rating, localRating[row.id] != rating {
                        try applyRatingRemote(itemID: row.id, rating: rating)
                        localRating[row.id] = rating
                        wrote = true
                    }
                    let added = try mergeAlbumsAndLabels(row)
                    if wrote || added || missingSearchText.contains(row.id) {
                        pendingFTS.append((row.id, name))
                    }
                    if wrote || added { changed += 1 }
                }
                }
            }

            // The merge is committed. Yield before the full-text pass so UI
            // queries queued on this actor are served in the gap rather than
            // waiting out the whole chunk — the import saturates the store
            // otherwise, which is what made the Mac feel frozen after launch.
            await Task.yield()

            if !pendingFTS.isEmpty {
                try writeTransaction {
                    for entry in pendingFTS {
                        try refreshSearchText(itemID: entry.id, filename: entry.name)
                    }
                }
                // Deliberately NOT skipped when suspending: the rows are already
                // merged, and dropping their search text here would leave the
                // index out of step with `items` until the next merge notices
                // (`missingSearchText`). The pass is bounded by the chunk, and
                // the boundary check below still runs before the next BEGIN.
                pendingFTS.removeAll(keepingCapacity: true)
            }

            // NEVER hold the write lock into suspension. This is a chunk
            // boundary — the COMMIT above has landed and the next BEGIN hasn't
            // been issued — which is the only safe place to walk away. iOS
            // kills us (RUNNINGBOARD 0xdead10cc) for holding a lock on an App
            // Group file while suspending, and `media-index.sqlite` is in the
            // App Group. See AppSuspensionGate.
            //
            // Bailing is safe because the import is resumable: the generation
            // adoption below is deliberately skipped for a partial import, and
            // the outcome says so, so the next pull merges the remainder.
            if interrupted || stopping() {
                return MediaIndexSliceMergeOutcome(changed: changed, complete: false)
            }
            // Let queued (UI) queries run between chunks.
            await Task.yield()
        }

        // Adopt the manifest generation as our scan baseline when it's
        // ahead, so a subsequent local scan reconciles only deltas. Runs
        // AFTER the last chunk commits — an interrupted import must not
        // mark the generation as merged.
        if manifest.generation > (localScan?.generation ?? 0) {
            try run("""
                INSERT INTO scan_state (source_id, generation, last_scan, cursor_enc)
                VALUES (?,?,?,NULL)
                ON CONFLICT(source_id) DO UPDATE SET generation = excluded.generation
                """, [.text(sourceID), .int(manifest.generation),
                      .real(manifest.publishedAt.timeIntervalSince1970)])
        }
        // A FULL slice (positive generation — partial mid-scan heartbeats carry
        // a synthetic NEGATIVE one) means a peer finished listing this same
        // remote at `publishedAt`. That is as good a freshness proof as a local
        // scan, so credit it to the auto-scan cooldown; otherwise opening the
        // library re-walks the whole remote right after pulling a slice that is
        // newer than anything we could list. Only ever moves last_scan forward,
        // clamped to now (peer clock skew), and never creates a row — a source
        // with no scan_state still gets its first local scan.
        if manifest.generation > 0 {
            let stamp = Swift.min(manifest.publishedAt, Date()).timeIntervalSince1970
            try run("""
                UPDATE scan_state SET last_scan = ?
                WHERE source_id = ? AND (last_scan IS NULL OR last_scan < ?)
                """, [.real(stamp), .text(sourceID), .real(stamp)])
        }
        return MediaIndexSliceMergeOutcome(changed: changed, complete: true)
    }

    /// The store's current row for every item of a source, keyed by id.
    private func mergeBaseline(sourceID: String) throws -> [String: MediaIndexMergeBaseline] {
        var out: [String: MediaIndexMergeBaseline] = [:]
        try query("""
            SELECT id, remote, kind, size, mtime, capture_ts, width, height, duration,
                   gps_enc, has_gps, camera_enc, favorite, phash, content_hash, exif_done
            FROM items WHERE source_id = ?
            """, [.text(sourceID)]) { stmt in
            func isNull(_ column: Int32) -> Bool { sqlite3_column_type(stmt, column) == SQLITE_NULL }
            out[Self.text(stmt, 0)] = MediaIndexMergeBaseline(
                remote: Self.text(stmt, 1),
                kind: Self.text(stmt, 2),
                size: sqlite3_column_int64(stmt, 3),
                mtime: isNull(4) ? nil : sqlite3_column_double(stmt, 4),
                captureTS: isNull(5) ? nil : sqlite3_column_double(stmt, 5),
                width: isNull(6) ? nil : sqlite3_column_int64(stmt, 6),
                height: isNull(7) ? nil : sqlite3_column_int64(stmt, 7),
                duration: isNull(8) ? nil : sqlite3_column_double(stmt, 8),
                gpsEnc: isNull(9) ? nil : Self.blob(stmt, 9),
                hasGPS: sqlite3_column_int64(stmt, 10) != 0,
                cameraEnc: isNull(11) ? nil : Self.blob(stmt, 11),
                favorite: sqlite3_column_int64(stmt, 12) != 0,
                phash: isNull(13) ? nil : sqlite3_column_int64(stmt, 13),
                contentHash: isNull(14) ? nil : Self.text(stmt, 14),
                exifDone: sqlite3_column_int64(stmt, 15) != 0)
        }
        return out
    }

    /// Content LWW: the local copy is strictly newer than the manifest's.
    private nonisolated static func localIsNewer(
        _ local: MediaIndexMergeBaseline, than row: RemoteCacheItem
    ) -> Bool {
        let localM = local.mtime ?? -.greatestFiniteMagnitude
        let remoteM = row.mtime ?? -.greatestFiniteMagnitude
        return localM > remoteM
    }

    /// True when the import upsert would leave the local `items` row exactly
    /// as it is. One clause per column the upsert sets, with the same rule:
    /// plain columns must be equal; the EXIF-derived ones (COALESCE / MAX in
    /// the upsert) only count when the manifest carries a value we lack or
    /// that differs. `path_enc` is not compared: the id is derived from the
    /// remote and the path, so the same id under the same remote is the same
    /// path, and re-sealing it would only change the nonce.
    private func contentMatches(
        _ local: MediaIndexMergeBaseline, _ row: RemoteCacheItem, favorite: Bool
    ) -> Bool {
        guard local.remote == row.remote, local.kind == row.kind, local.size == row.size,
              local.mtime == row.mtime, local.favorite == favorite else { return false }
        if let value = row.captureTS, local.captureTS != value { return false }
        if let value = row.width, local.width != Int64(value) { return false }
        if let value = row.height, local.height != Int64(value) { return false }
        if let value = row.duration, local.duration != value { return false }
        if let value = row.phash, local.phash != value { return false }
        if let value = row.contentHash, local.contentHash != value { return false }
        if row.exifDone && !local.exifDone { return false }
        if let lat = row.latitude, let lon = row.longitude {
            guard local.hasGPS, let sealed = local.gpsEnc, let plain = store.decrypt(sealed),
                  plain == Self.gpsBlob(lat: lat, lon: lon) else { return false }
        }
        if let camera = row.camera {
            guard let sealed = local.cameraEnc, decryptText(sealed) == camera else { return false }
        }
        return true
    }

    private func applyRatingRemote(itemID: String, rating: Int?) throws {
        if let rating {
            try run("INSERT OR REPLACE INTO ratings (item_id, rating, updated_at) VALUES (?,?,?)",
                    [.text(itemID), .int(Int64(rating)), .real(Date().timeIntervalSince1970)])
        }
        // A nil incoming rating never DELETEs a local rating (additive; a real
        // clear roams through the CloudKit user-state channel in Phase B+).
    }

    private func encryptOrThrow(_ plain: Data) throws -> Data {
        guard let sealed = store.encrypt(plain) else { throw MediaIndexError.encryptFailed }
        return sealed
    }

    public func albums() async throws -> [MediaIndexAlbum] {
        var out: [MediaIndexAlbum] = []
        try query("""
            SELECT a.id, a.title, a.origin,
                   (SELECT COUNT(*) FROM album_items ai WHERE ai.album_id = a.id)
            FROM albums a ORDER BY a.title COLLATE NOCASE
            """, []) { stmt in
            out.append(MediaIndexAlbum(
                id: Self.text(stmt, 0),
                title: Self.text(stmt, 1),
                origin: MediaIndexAlbum.Origin(rawValue: Self.text(stmt, 2)) ?? .user,
                itemCount: Int(sqlite3_column_int64(stmt, 3))
            ))
        }
        return out
    }

    public func items(inAlbum albumID: MediaIndexAlbum.ID) async throws -> [MediaIndexItem] {
        try fetchItems(
            where: "i.id IN (SELECT item_id FROM album_items WHERE album_id = ?)",
            binds: [.text(albumID)],
            order: "i.capture_ts DESC, i.id"
        )
    }

    /// Paged, newest-first enumeration of EVERY indexed item (no filter) —
    /// the proactive thumbnail backfill's work-list query. Newest first so
    /// the months the user actually browses win; items without a capture
    /// date sort last (SQLite treats NULL as smaller than any value, so
    /// `DESC` pushes them to the end). Each page pays the per-row path/GPS
    /// decrypt only for its own `limit` rows, keeping a full-library sweep
    /// incremental and interruptible.
    public func allItems(offset: Int, limit: Int) async throws -> [MediaIndexItem] {
        try fetchItems(
            where: "1=1",
            binds: [],
            order: "i.capture_ts DESC, i.id",
            limit: limit,
            offset: offset
        )
    }

    // MARK: - Section id helpers

    private func sectionID(zoom: TimelineZoom, timestamp: Double) -> String {
        let comps = calendar.dateComponents(
            [.year, .month, .day],
            from: Date(timeIntervalSince1970: timestamp)
        )
        let y = comps.year ?? 0
        switch zoom {
        case .year: return "year:\(y)"
        case .month: return String(format: "month:%04d-%02d", y, comps.month ?? 0)
        case .day: return String(format: "day:%04d-%02d-%02d", y, comps.month ?? 0, comps.day ?? 0)
        }
    }

    /// Half-open [start, end) covered by a section id, in the store calendar.
    private func sectionDateRange(forID id: String) -> Range<Date>? {
        let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let fields = parts[1].split(separator: "-").compactMap { Int($0) }
        var comps = DateComponents()
        let step: Calendar.Component
        switch parts[0] {
        case "year" where fields.count == 1:
            comps.year = fields[0]; step = .year
        case "month" where fields.count == 2:
            comps.year = fields[0]; comps.month = fields[1]; step = .month
        case "day" where fields.count == 3:
            comps.year = fields[0]; comps.month = fields[1]; comps.day = fields[2]; step = .day
        default:
            return nil
        }
        guard let start = calendar.date(from: comps),
              let end = calendar.date(byAdding: step, value: 1, to: start) else { return nil }
        return start..<end
    }

    private func sectionTitle(forID id: String) -> String {
        guard let range = sectionDateRange(forID: id) else { return id }
        let zoomName = id.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = calendar.locale ?? .current
        switch zoomName {
        case "year": formatter.setLocalizedDateFormatFromTemplate("yyyy")
        case "month": formatter.setLocalizedDateFormatFromTemplate("MMMM yyyy")
        default: formatter.setLocalizedDateFormatFromTemplate("MMMM d, yyyy")
        }
        return formatter.string(from: range.lowerBound)
    }

    // nonisolated: read from nonisolated context inside this actor. The tvOS
    // target sets SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, so an unannotated
    // static is implicitly main-actor isolated and unreachable from there.
    // Previously the whole protocol was marked nonisolated, which swept this up
    // as a side effect — and broke the Release build for actors conforming to it.
    private nonisolated static let noDateTitle = NSLocalizedString(
        "No Date", comment: "Timeline section for media without a capture date"
    )

    // MARK: - Filter → SQL

    /// Extra AND-clauses for a MediaFilter. Always safe to append to a
    /// WHERE that already has at least one condition.
    private func filterClause(_ filter: MediaFilter) -> (sql: String, binds: [SQLValue]) {
        var sql = ""
        var binds: [SQLValue] = []
        if let kinds = filter.kinds, !kinds.isEmpty {
            let placeholders = Array(repeating: "?", count: kinds.count).joined(separator: ",")
            sql += " AND i.kind IN (\(placeholders))"
            // Sorted for deterministic statements (kinds is a Set).
            binds += kinds.map(\.rawValue).sorted().map { SQLValue.text($0) }
        }
        if filter.favoritesOnly {
            sql += " AND i.favorite = 1"
        }
        if let albumID = filter.albumID {
            sql += " AND i.id IN (SELECT item_id FROM album_items WHERE album_id = ?)"
            binds.append(.text(albumID))
        }
        if let search = filter.searchText, !search.trimmingCharacters(in: .whitespaces).isEmpty {
            sql += " AND i.id IN (SELECT item_id FROM search_fts WHERE search_fts MATCH ?)"
            binds.append(.text(Self.ftsMatchQuery(search)))
        }
        return (sql, binds)
    }

    /// User text → FTS5 MATCH string: each whitespace token becomes a quoted
    /// prefix term ("vaca"* matches "vacation"), AND-combined. Quoting
    /// neutralizes FTS operators/punctuation in user input.
    nonisolated static func ftsMatchQuery(_ raw: String) -> String {
        raw.split(whereSeparator: { $0.isWhitespace })
            .map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"*" }
            .joined(separator: " ")
    }

    // MARK: - Item hydration

    // nonisolated: read from nonisolated context inside this actor. The tvOS
    // target sets SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, so an unannotated
    // static is implicitly main-actor isolated and unreachable from there.
    // Previously the whole protocol was marked nonisolated, which swept this up
    // as a side effect — and broke the Release build for actors conforming to it.
    private nonisolated static let itemFrom = "FROM items i LEFT JOIN ratings r ON r.item_id = i.id"
    // nonisolated for the same reason as the other statics here: the tvOS
    // target sets SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, so an unannotated
    // static is implicitly main-actor isolated and unreachable from the
    // nonisolated paths inside this actor.
    private nonisolated static let itemSelect = """
        SELECT i.id, i.remote, i.path_enc, i.kind, i.size, i.capture_ts,
               i.width, i.height, i.duration, i.gps_enc, i.favorite, i.phash, r.rating
        \(itemFrom)
        """

    private func fetchItems(
        where whereSQL: String, binds: [SQLValue], order: String, limit: Int? = nil, offset: Int? = nil
    ) throws -> [MediaIndexItem] {
        var out: [MediaIndexItem] = []
        let limitSQL = limit.map { " LIMIT \(max(0, $0))" } ?? ""
        // OFFSET is only valid after a LIMIT — ignore it when no limit given.
        let offsetSQL = limit != nil ? (offset.map { " OFFSET \(max(0, $0))" } ?? "") : ""
        try query("\(Self.itemSelect) WHERE \(whereSQL) ORDER BY \(order)\(limitSQL)\(offsetSQL)", binds) { stmt in
            if let item = self.itemFromRow(stmt) { out.append(item) }
        }
        return out
    }

    private func itemFromRow(_ stmt: OpaquePointer?) -> MediaIndexItem? {
        guard let path = decryptText(Self.blob(stmt, 2)) else { return nil }
        var lat: Double?
        var lon: Double?
        if sqlite3_column_type(stmt, 9) != SQLITE_NULL,
           let gps = store.decrypt(Self.blob(stmt, 9)),
           let coords = Self.gpsFromBlob(gps) {
            lat = coords.lat
            lon = coords.lon
        }
        return MediaIndexItem(
            id: Self.text(stmt, 0),
            remote: Self.text(stmt, 1),
            path: path,
            kind: MediaIndexItem.Kind(rawValue: Self.text(stmt, 3)) ?? .photo,
            size: sqlite3_column_int64(stmt, 4),
            captureDate: sqlite3_column_type(stmt, 5) == SQLITE_NULL
                ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)),
            latitude: lat,
            longitude: lon,
            width: sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 6)),
            height: sqlite3_column_type(stmt, 7) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 7)),
            duration: sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 8),
            favorite: sqlite3_column_int64(stmt, 10) != 0,
            rating: sqlite3_column_type(stmt, 12) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 12)),
            perceptualHash: sqlite3_column_type(stmt, 11) == SQLITE_NULL
                ? nil : UInt64(bitPattern: sqlite3_column_int64(stmt, 11))
        )
    }

    // MARK: - FTS maintenance

    /// Searchable text = filename stem (separators normalized) + album
    /// titles + scene labels. NEVER the full path — see the header's
    /// what-is-clear rationale.
    /// Refresh searchable text for many items in CHUNKED transactions. Each
    /// refresh is a DELETE + INSERT on an FTS table, and outside a transaction
    /// SQLite commits (and fsyncs) every one separately — a bulk album edit
    /// then costs thousands of commits, which is enough write amplification to
    /// blow the process's daily disk-write allowance.
    ///
    /// 6.1.8 fixed that by wrapping the WHOLE sequence in one transaction, and
    /// traded one bug for a worse one: a bulk edit then held the App Group
    /// write lock across thousands of items, and backgrounding during it got
    /// the process killed with 0xdead10cc. Per-chunk transactions keep
    /// essentially all of the fsync saving (the cost is per commit, and this is
    /// one commit per `writeChunk` items instead of per item) without ever
    /// holding the lock long enough to be caught by suspension.
    private func refreshSearchText(itemIDs: some Sequence<String>) throws {
        var chunk: [String] = []
        chunk.reserveCapacity(Self.writeChunk)

        func flush() throws {
            guard !chunk.isEmpty else { return }
            let batch = chunk
            chunk.removeAll(keepingCapacity: true)
            try writeTransaction {
                for itemID in batch {
                    try refreshSearchText(itemID: itemID, filename: nil)
                }
            }
        }

        for itemID in itemIDs {
            chunk.append(itemID)
            if chunk.count >= Self.writeChunk {
                try flush()
                // STOP, don't just chunk. Bounding each lock is not enough on
                // its own: with hundreds of chunks back to back the process is
                // still overwhelmingly likely to be inside one when it
                // suspends, which is a 0xdead10cc kill. Measured that the hard
                // way — chunking alone did not stop the kills.
                //
                // Safe to abandon: searchable text is DERIVED. Every caller
                // recomputes the same id set from scratch on the next pass
                // (rebuildTimelapseAlbums re-diffs membership, the album
                // editors re-read their rows), so a bail just means the same
                // work is retried, not lost. Worst case is stale search text
                // for those items until then.
                if AppSuspensionGate.isSuspending { return }
            }
        }
        try flush()
    }

    private func refreshSearchText(itemID: String, filename: String?) throws {
        var name = filename
        if name == nil {
            try query("SELECT path_enc FROM items WHERE id = ?", [.text(itemID)]) { stmt in
                if let path = self.decryptText(Self.blob(stmt, 0)) {
                    name = (path as NSString).lastPathComponent
                }
            }
        }
        guard let name else { return }
        var pieces: [String] = [Self.searchableStem(of: name)]
        try query("""
            SELECT a.title FROM albums a
            JOIN album_items ai ON ai.album_id = a.id WHERE ai.item_id = ?
            """, [.text(itemID)]) { stmt in
            pieces.append(Self.text(stmt, 0))
        }
        try query("SELECT label FROM scene_labels WHERE item_id = ?", [.text(itemID)]) { stmt in
            pieces.append(Self.text(stmt, 0))
        }
        let text = pieces.joined(separator: " ")
        if case .indexed = searchLookup {
            // Find the item's full-text row through the lookup index (see
            // `searchLookup`) instead of scanning the full-text table, and
            // leave it alone when it already says what we would write.
            var rowIDs: [Int64] = []
            var current: String?
            try query(Self.searchLookupSQL, [.text(itemID)]) { stmt in
                rowIDs.append(sqlite3_column_int64(stmt, 0))
                current = Self.text(stmt, 1)
            }
            if rowIDs.count == 1, current == text { return }
            for rowID in rowIDs {
                try run("DELETE FROM search_fts WHERE rowid = ?", [.int(rowID)])
            }
        } else {
            try run("DELETE FROM search_fts WHERE item_id = ?", [.text(itemID)])
        }
        try run(
            "INSERT INTO search_fts (item_id, text) VALUES (?,?)",
            [.text(itemID), .text(text)]
        )
    }

    #if DEBUG
    /// How SQLite resolves the per-item search-text lookup, for a test that
    /// pins it to an index search. Empty until a write transaction has run.
    func searchLookupPlanForTesting() throws -> String {
        guard case .indexed = searchLookup else { return "" }
        var plan: [String] = []
        try query("EXPLAIN QUERY PLAN " + Self.searchLookupSQL, [.text("x")]) { stmt in
            plan.append(Self.text(stmt, 3))
        }
        return plan.joined(separator: "; ")
    }
    #endif

    nonisolated static func searchableStem(of filename: String) -> String {
        let stem = (filename as NSString).deletingPathExtension
        return stem.map { "-_.".contains($0) ? " " : $0 }.reduce(into: "") { $0.append($1) }
    }

    // MARK: - GPS blob codec (two little-endian Float64s)

    private nonisolated static func gpsBlob(lat: Double, lon: Double) -> Data {
        var data = Data(capacity: 16)
        withUnsafeBytes(of: lat.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: lon.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        return data
    }

    private nonisolated static func gpsFromBlob(_ data: Data) -> (lat: Double, lon: Double)? {
        guard data.count == 16 else { return nil }
        let lat = data.withUnsafeBytes { Double(bitPattern: UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self))) }
        let lon = data.withUnsafeBytes { Double(bitPattern: UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self))) }
        return (lat, lon)
    }

    private func decryptText(_ blob: Data) -> String? {
        guard let plain = store.decrypt(blob) else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    // MARK: - SQLite plumbing

    private enum SQLValue {
        case null
        case int(Int64)
        case real(Double)
        case text(String)
        case blob(Data)
    }

    /// A prepared statement for `sql`: the transaction's reusable one when
    /// there is a `writeTransaction` open and it is not mid-iteration,
    /// otherwise a fresh one the caller finalizes.
    private func statement(for sql: String) throws -> (handle: OpaquePointer?, reused: Bool) {
        if reusingStatements, let cached = reusableStatements[sql], sqlite3_stmt_busy(cached) == 0 {
            return (cached, true)
        }
        var stmt: OpaquePointer?
        guard store.prepare(sql, &stmt) == SQLITE_OK else {
            throw MediaIndexError.statementFailed(lastError())
        }
        if reusingStatements, reusableStatements[sql] == nil, let stmt {
            reusableStatements[sql] = stmt
            return (stmt, true)
        }
        return (stmt, false)
    }

    private func release(_ prepared: (handle: OpaquePointer?, reused: Bool)) {
        if prepared.reused {
            sqlite3_reset(prepared.handle)
            sqlite3_clear_bindings(prepared.handle)
        } else {
            sqlite3_finalize(prepared.handle)
        }
    }

    private func run(_ sql: String, _ binds: [SQLValue]) throws {
        let prepared = try statement(for: sql)
        defer { release(prepared) }
        bind(prepared.handle, binds)
        guard sqlite3_step(prepared.handle) == SQLITE_DONE else {
            throw MediaIndexError.statementFailed(lastError())
        }
    }

    private func query(_ sql: String, _ binds: [SQLValue], row: (OpaquePointer?) -> Void) throws {
        let prepared = try statement(for: sql)
        defer { release(prepared) }
        bind(prepared.handle, binds)
        while sqlite3_step(prepared.handle) == SQLITE_ROW {
            row(prepared.handle)
        }
    }

    private func bind(_ stmt: OpaquePointer?, _ binds: [SQLValue]) {
        for (index, value) in binds.enumerated() {
            let column = Int32(index + 1)
            switch value {
            case .null:
                sqlite3_bind_null(stmt, column)
            case .int(let v):
                sqlite3_bind_int64(stmt, column, v)
            case .real(let v):
                sqlite3_bind_double(stmt, column, v)
            case .text(let v):
                sqlite3_bind_text(stmt, column, v, -1, ENC_SQLITE_TRANSIENT)
            case .blob(let v):
                v.withUnsafeBytes { raw in
                    _ = sqlite3_bind_blob(stmt, column, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
                }
            }
        }
    }

    private func lastError() -> String {
        store.lastErrorMessage
    }

    private nonisolated static func text(_ stmt: OpaquePointer?, _ column: Int32) -> String {
        sqlite3_column_text(stmt, column).map { String(cString: $0) } ?? ""
    }

    private nonisolated static func blob(_ stmt: OpaquePointer?, _ column: Int32) -> Data {
        guard let ptr = sqlite3_column_blob(stmt, column) else { return Data() }
        return Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, column)))
    }
}

#endif // !FILE_PROVIDER_EXTENSION
