//
//  BackupCatalog.swift
//  Enter Space
//
//  Local, encrypted, queryable index of every backup run.
//
//  WHY THIS EXISTS
//  ---------------
//  Time Portal used to answer every question by re-listing the remote, live,
//  recursively, on each open — and threw the result away on the first memory
//  warning. That is slow, offline-hostile, and it made "does my backup contain
//  X?" a network round-trip instead of a lookup. Arq and Time Machine feel
//  trustworthy because they keep a catalog; this is ours.
//
//  The catalog is a CACHE, not the source of truth. The destination is the
//  source of truth. Every query must have a degraded path: a catalog miss
//  means "ask the network", never "the file isn't backed up". This matters
//  most on a fresh machine, where the catalog is empty but the backup is
//  complete — see `rebuild(fromDestination:)`.
//
//  Storage follows the house pattern for durable local DBs (OfflinePin,
//  WatchSyncStore, BandwidthStore): `EncryptedSQLiteStore` with a
//  per-row-encrypted payload, WAL, in the App Group container.
//
//  AT-REST SHAPE
//  -------------
//  Every user-meaningful value (path, size, modTime, hash, contentFs) lives
//  inside the AES-GCM `payload` blob. The clear columns are only what SQLite
//  needs to do equality/range work:
//    - UUIDs (run/sync) — opaque already,
//    - `path_hash` / `parent_hash` — SHA-256 of the tree-relative path, so an
//      attacker with the file can confirm a guessed path but cannot enumerate,
//    - `captured_at` — a timestamp, which the file's mtime leaks anyway.
//  This is exactly the trade EncryptedSQLiteStore's header describes: indexed
//  columns cannot be sealed, so seal everything else and index a digest.
//
//  DIRECTORIES ARE SYNTHESISED
//  ---------------------------
//  Manifests record FILES only — rclone has no meaningful notion of an empty
//  directory at most backends. But a point-in-time listing has to show folders,
//  including folders that only ever contained files that were later deleted. So
//  `record` walks each entry's ancestors and materialises a `dirs` row per
//  level. Without that table, `knownChildPaths` at the tree root would return
//  only the loose files at the root and the whole subtree would be invisible —
//  which is the "Time Portal looks empty" bug wearing a different hat.
//
//  WHY THE CATALOG IS BOUNDED (and how it got to 1.5 GB before it was)
//  -------------------------------------------------------------------
//  Measured on the author's machine, 2026-08: 1,532,973,056 bytes of SQLite
//  plus a 114 MB WAL, for SEVEN runs — 864,640 `entries` rows and 80,892
//  `dirs` rows. That is ~1.7 KB of database per indexed file, for what is
//  fundamentally (path digest, size, mtime, hash). Where it went, per
//  `dbstat`, per entry row:
//
//      entries table            1030 B   (payload 659, clear columns 220,
//                                          page header + slack ~150)
//      idx_entries_sync_parent   215 B
//      idx_entries_path          145 B
//      sqlite_autoindex_entries  132 B   (the PRIMARY KEY)
//      idx_entries_run_parent    132 B
//      idx_entries_snapshot       53 B
//                               ------
//                               1707 B per entry row
//
//  Two facts decide the fix.
//
//  FACT 1: 864,601 of those 864,640 rows are `.live`; THIRTY-NINE are
//  `.versioned`. The live tree is re-photographed in full on every run — the
//  same 400,000 rows, differing only in `run_id` and `captured_at` — while the
//  versioned rows (the actual recovery record) are a rounding error. Growth is
//  therefore O(files x runs) with a constant of 1.7 KB, and the honest floor
//  is O(files): ONE live tree per sync. `enforceRetention` collapses the
//  difference, and it is driven from run recording so the bound is maintained
//  as the catalog grows rather than by a maintenance screen nobody opens.
//
//  FACT 2: 42% of every row was replicated key material — `path_hash` and
//  `parent_hash` were 64-CHARACTER HEX TEXT appearing in the table and in up to
//  three indexes apiece, and `run_id` / `sync_id` were 36-character UUID text
//  doing the same. They are 16-byte BLOBs now; see "CLEAR KEY COLUMNS" below
//  for the encoding, the collision analysis, and the in-place migration that
//  converts an existing catalog without orphaning it.
//
//  The other half of the per-row cost is the sealed payload (see "ENTRY
//  PAYLOAD FORMAT"), which needed no schema change at all.
//
//  Measured on a copy of the author's real 1,938,526,208-byte catalog
//  (1,203,002 entry rows, 119,876 dirs rows, 30 runs), converting the key
//  columns and nothing else:
//
//      entries table              1,050,980,352  ->    831,631,360
//      idx_entries_sync_parent      286,195,712  ->     71,491,584
//      idx_entries_path             199,069,696  ->     67,579,904
//      sqlite_autoindex_entries_1   150,159,360  ->     63,721,472
//      idx_entries_run_parent       149,897,216  ->     57,262,080
//                                 -------------      -------------
//      per entry row                    1,526 B  ->          907 B
//      whole file                1,938,526,208 B  ->  1,142,796,288 B  (-41%)
//
//  The residue is the payload: most rows in that catalog still carry a
//  format-1 payload (~659 B sealed) and convert to format 2 only as they are
//  rewritten. On a catalog whose payloads are all format 2 the per-row figure
//  lands near 400 B.
//
//  WHAT COMPACTION MAY NEVER DO
//  ----------------------------
//  `PointInTimeResolver` exists so that a version which was pruned by
//  retention reports as `Presence.prunedByRetention` — "a version existed here
//  on June 1 and has since been pruned" — rather than as silence.
//  `markPruned` is what writes that tombstone, and it writes it onto a
//  `.versioned` row. So:
//
//      COMPACTION NEVER DELETES A `.versioned` ROW.
//
//  Not when it is old, not when retention already deleted the bytes it points
//  at, not ever. That is not a heuristic with a date threshold in it; it is a
//  structural invariant, which is why it needs no coupling to
//  `BackupVerification.drillInterval` or to a sync's `backupDirRetentionDays`.
//  It costs almost nothing (39 rows out of 864,640) and it is the difference
//  between a catalog that can say "gone" and one that can only say nothing.
//
//  The second invariant, for `UnifiedRecoveryIndex.earliestRunAt` — the
//  "history only goes back to X" line — is that the OLDEST run summary row of
//  a sync is never dropped, and no run row is dropped while any entry still
//  references it.
//
//  CLEAR KEY COLUMNS
//  -----------------
//  `run_id`, `sync_id`, `path_hash`, `parent_hash` and `snapshot_hash` are
//  16-byte BLOBs: a UUID is its own 16 bytes, a path key is the first 16 bytes
//  of the SHA-256 of the tree-relative path. They used to be 36- and
//  64-character strings, replicated into up to three indexes apiece, which is
//  where 42% of the database went.
//
//  WHY 16 BYTES IS ENOUGH FOR THE PATH DIGEST. The digest is a lookup key, and
//  a collision would make two paths share one catalog row. At 128 bits the
//  birthday bound over n paths is ~n^2 / 2^129: the largest sync measured here
//  holds 400,000 paths (P ~ 2e-28), and even at a fanciful 10^9 paths P is
//  ~1.5e-21 — some twenty orders of magnitude below the chance of an
//  undetected bit-flip in the same file, and the same order as the AES-GCM tag
//  forgery probability the payload already stands on. Adversarially it is not a
//  security boundary in either direction: an attacker who could craft two paths
//  sharing a 128-bit prefix (2^64 work) could confuse one row of a LOCAL CACHE
//  whose every miss degrades to a live listing, and second-preimage — the only
//  attack that would let a chosen path collide with an existing one — still
//  costs 2^128.
//
//  WHY IT IS STILL A DIGEST. Truncation does not weaken the privacy property
//  the header describes: the cost of recovering a path is the path's own
//  entropy under a guess-and-confirm attack, which 16 bytes of SHA-256 pins
//  exactly as 32 did. The bytes are binary, contain no substring of the path,
//  and `testPathsAreNotStoredInTheClear` asserts it over db, WAL and shm.
//
//  A catalog written by an older build stores those columns as text. It is
//  converted in place by `migrateKeyColumnsToBlobIfNeeded` — chunked,
//  resumable, off the main thread, and atomic at the swap; until that finishes
//  the catalog keeps reading and writing the legacy shape, so a half-migrated
//  database is never visible to a query. See that method for the strategy.
//

import Foundation
import SQLite3
import CryptoKit

// MARK: - Value types

/// A run, without its (potentially enormous) entry lists.
public nonisolated struct BackupRunSummary: Identifiable, Hashable, Codable {
    public var id: UUID { runID }
    public var runID: UUID
    public var syncID: UUID
    public var syncName: String
    public var startedAt: Date
    public var finishedAt: Date
    public var sourceFs: String
    public var destinationFs: String
    public var backupDirFs: String?
    public var outcome: BackupManifest.Outcome
    public var treeCoverage: BackupManifest.TreeCoverage
    public var stats: BackupManifest.Stats
    /// Count of rows in `versionedEntries` for this run — lets the UI show
    /// "142 versions saved" without loading them.
    public var versionedEntryCount: Int
    public var liveEntryCount: Int
    /// See `BackupManifest.versionedComplete`.
    public var versionedComplete: Bool?

    /// True when this run may have replaced or deleted something without a
    /// record of it. This, and not how much of the destination got listed, is
    /// what decides whether "no saved version" means "unchanged".
    public var mayHaveUnrecordedVersions: Bool {
        guard backupDirFs != nil else { return true }
        if let versionedComplete { return !versionedComplete }
        // Older runs did not record it. Deletions with nothing saved is the
        // one sign they left that the version list never arrived.
        return stats.filesDeleted > 0 && versionedEntryCount == 0
    }

    public init(
        runID: UUID, syncID: UUID, syncName: String,
        startedAt: Date, finishedAt: Date,
        sourceFs: String, destinationFs: String, backupDirFs: String?,
        outcome: BackupManifest.Outcome,
        treeCoverage: BackupManifest.TreeCoverage,
        stats: BackupManifest.Stats,
        versionedEntryCount: Int, liveEntryCount: Int,
        versionedComplete: Bool? = nil
    ) {
        self.runID = runID; self.syncID = syncID; self.syncName = syncName
        self.startedAt = startedAt; self.finishedAt = finishedAt
        self.sourceFs = sourceFs; self.destinationFs = destinationFs
        self.backupDirFs = backupDirFs
        self.outcome = outcome; self.treeCoverage = treeCoverage; self.stats = stats
        self.versionedEntryCount = versionedEntryCount
        self.liveEntryCount = liveEntryCount
        self.versionedComplete = versionedComplete
    }
}

/// One version of one path, as the catalog knows it.
public nonisolated struct CatalogVersion: Identifiable, Hashable, Codable {
    public var id: String { "\(runID.uuidString)|\(kind.rawValue)|\(path)" }

    public var runID: UUID
    public var syncID: UUID
    public var kind: Kind
    /// Path relative to the tree root this entry belongs to
    /// (`destinationFs` for `.live`, `backupDirFs` for `.versioned`).
    public var path: String
    public var size: Int64
    public var modTime: Date
    public var hash: String?
    public var hashKind: String?
    public var presence: BackupManifest.Presence
    /// The fs this version's bytes actually live at, fully qualified and
    /// ready to hand to rclone — `"b2:.previous-versions/Home/2026-06-01/a/b.txt"`.
    /// Precomputed at insert so restore never has to re-derive it by
    /// pattern-matching date-shaped path components.
    public var contentFs: String
    /// When this version was captured. For `.versioned` this is the run that
    /// displaced it — meaning the content was live at the destination for all
    /// times BEFORE this instant.
    public var capturedAt: Date

    public enum Kind: String, Codable, Hashable {
        /// Sitting in the live destination tree.
        case live
        /// Parked in a dated backup dir because a run replaced or deleted it.
        case versioned
    }

    public init(
        runID: UUID, syncID: UUID, kind: Kind, path: String,
        size: Int64, modTime: Date, hash: String?, hashKind: String?,
        presence: BackupManifest.Presence, contentFs: String, capturedAt: Date
    ) {
        self.runID = runID; self.syncID = syncID; self.kind = kind; self.path = path
        self.size = size; self.modTime = modTime
        self.hash = hash; self.hashKind = hashKind
        self.presence = presence; self.contentFs = contentFs; self.capturedAt = capturedAt
    }
}

/// One entry of a directory level as the catalog knows it, across ALL runs.
///
/// `knownChildPaths` returns bare strings because that is all its callers
/// needed; the resolver additionally has to tell a folder from a file before it
/// decides whether to resolve content or recurse, and re-deriving that by
/// probing would cost a query per child. Hence this richer sibling.
public nonisolated struct CatalogChild: Hashable {
    public var path: String
    public var isDirectory: Bool

    public init(path: String, isDirectory: Bool) {
        self.path = path
        self.isDirectory = isDirectory
    }

    public var name: String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }
}

// MARK: - Catalog

/// Thread-safe. Every method is synchronous and cheap enough to call from a
/// background queue; nothing here touches the network.
///
/// nonisolated: this type is its own synchronization domain (NSLock over an
/// `EncryptedSQLiteStore` that is itself FULLMUTEX), and Time Portal calls it
/// from background work. Matters on targets built with
/// SWIFT_DEFAULT_ACTOR_ISOLATION=MainActor (EnterSpaceTV); elsewhere it is a
/// no-op. Same rationale as `EncryptedSQLiteStore` itself.
public nonisolated final class BackupCatalog: @unchecked Sendable {

    // MARK: Schema
    //
    // Each index below names the query it exists for. An index nobody can name
    // a query for is dead weight on every insert, and a query with no index is
    // a full scan of a table that grows by one row per file per run.
    static let schema = """
    CREATE TABLE IF NOT EXISTS runs (
        run_id      BLOB PRIMARY KEY,
        sync_id     BLOB NOT NULL,
        started_at  REAL NOT NULL,
        finished_at REAL NOT NULL,
        payload     BLOB NOT NULL
    );

    -- runs(syncID:limit:), latestRun(syncID:), timelinePoints(syncID:):
    -- "newest N runs for one sync" is every timeline query there is.
    CREATE INDEX IF NOT EXISTS idx_runs_sync_time ON runs(sync_id, finished_at DESC);

    CREATE TABLE IF NOT EXISTS entries (
        run_id        BLOB NOT NULL,
        sync_id       BLOB NOT NULL,
        kind          TEXT NOT NULL,
        path_hash     BLOB NOT NULL,
        parent_hash   BLOB NOT NULL,
        -- NULL, not '', for a `.live` row. The sentinel has to be a value the
        -- partial index below can exclude, and in a BLOB column `''` is a TEXT
        -- and therefore unequal to every blob — `snapshot_hash <> ''` would be
        -- true for all 1.2M live rows. NULL is excluded by construction.
        snapshot_hash BLOB,
        captured_at   REAL NOT NULL,
        pruned_at     REAL NOT NULL DEFAULT 0,
        payload       BLOB NOT NULL,
        PRIMARY KEY (run_id, kind, path_hash)
    );

    -- earliestVersionAfter(syncID:path:date:) — THE overlay primitive, run once
    -- per path per point-in-time listing, so it must be a single index seek:
    -- (sync_id, path_hash) narrows to one file's history, kind picks the
    -- versioned rows, captured_at gives the ordering the LIMIT 1 rides on.
    -- The same index serves versions(syncID:path:) via its two-column prefix.
    CREATE INDEX IF NOT EXISTS idx_entries_path
        ON entries(sync_id, path_hash, kind, captured_at);

    -- children(runID:kind:directoryPath:) — browse one run's tree a level at a
    -- time without materialising the manifest.
    CREATE INDEX IF NOT EXISTS idx_entries_run_parent
        ON entries(run_id, kind, parent_hash);

    -- knownChildPaths / knownChildren(syncID:directoryPath:) — the union of a
    -- directory level across every run, which is what makes deleted files
    -- visible at all. Grouped by path_hash, hence the trailing column.
    CREATE INDEX IF NOT EXISTS idx_entries_sync_parent
        ON entries(sync_id, parent_hash, path_hash);

    -- markPruned(syncID:snapshotFs:prunedAt:) — retention flips a whole dated
    -- snapshot at once, so it selects by the snapshot digest, not by path.
    --
    -- PARTIAL, because `snapshot_hash` is NULL for every `.live` row and live
    -- rows outnumber versioned ones 30,000 to 1. The full index cost 45.7 MB
    -- on the author's catalog to index 39 interesting rows and 1.2M sentinels.
    -- The predicate below is repeated verbatim in `markPruned`'s WHERE clause
    -- — SQLite only uses a partial index when the query's terms imply the
    -- index's, so that repetition is load-bearing, not decorative. (Verified
    -- with EXPLAIN QUERY PLAN against a migrated copy of the real catalog:
    -- SEARCH entries USING INDEX idx_entries_snapshot_live_excluded.)
    CREATE INDEX IF NOT EXISTS idx_entries_snapshot_live_excluded
        ON entries(sync_id, snapshot_hash) WHERE snapshot_hash IS NOT NULL;

    CREATE TABLE IF NOT EXISTS dirs (
        run_id      BLOB NOT NULL,
        sync_id     BLOB NOT NULL,
        kind        TEXT NOT NULL,
        path_hash   BLOB NOT NULL,
        parent_hash BLOB NOT NULL,
        payload     BLOB NOT NULL,
        PRIMARY KEY (run_id, kind, path_hash)
    );

    -- knownChildren(syncID:directoryPath:), directory half.
    CREATE INDEX IF NOT EXISTS idx_dirs_sync_parent
        ON dirs(sync_id, parent_hash, path_hash);
    """

    /// Default on-disk location: App Group container, alongside the other
    /// durable stores. Returns nil only if the App Group is unavailable.
    public static func defaultURL() -> URL? {
        guard let base = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id) else { return nil }
        let folder = base.appendingPathComponent("BackupCatalog", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("BackupCatalog.sqlite")
    }

    /// Process-wide instance used by the app. Nil when the store could not be
    /// opened — callers MUST degrade to live listings rather than failing.
    public static private(set) var shared: BackupCatalog?

    private static let sharedLock = NSLock()

    /// Test seam: install (or clear) the process-wide catalog so a hosted view
    /// that reads `BackupCatalog.shared` sees a fixture instead of the App
    /// Group database.
    public static func installSharedForTesting(_ catalog: BackupCatalog?) {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        shared = catalog
    }

    /// Open (or create) the shared catalog. Safe to call repeatedly.
    ///
    /// Deliberately total: no throw, no crash, no precondition. Every failure
    /// mode here (App Group missing, disk full, DEK unwrappable because the
    /// Keychain is locked) is one the app has to survive by falling back to
    /// live listings, and a recovery subsystem that takes the app down on
    /// launch is worse than no recovery subsystem.
    @discardableResult
    public static func openShared(kekSource: EncryptedSQLiteKEKSource) -> BackupCatalog? {
        sharedLock.lock()
        defer { sharedLock.unlock() }
        if let existing = shared { return existing }
        guard let url = defaultURL() else { return nil }
        guard let catalog = try? BackupCatalog(at: url, kekSource: kekSource) else { return nil }
        shared = catalog
        return catalog
    }

    private let store: EncryptedSQLiteStore
    private let lock = NSLock()

    /// Syncs that recorded a run since the last retention sweep, and when the
    /// last sweep of EVERY sync ran. Guarded by `lock`. In memory only: a new
    /// process starts with `lastFullSweep == nil`, so its first sweep visits
    /// every sync exactly as the unconditional sweep always did.
    private var syncsChangedSinceSweep = Set<UUID>()
    private var lastFullSweep: Date?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    /// Per-run tree roots, so a v2 payload can recompute `contentFs` without
    /// storing it. Keyed by run; see "ENTRY PAYLOAD FORMAT". Guarded by `lock`.
    private var runRoots: [UUID: (live: String, versioned: String)] = [:]
    /// Runs we already failed to find a summary row for, so a damaged database
    /// costs one lookup per run rather than one per entry row.
    private var runRootMisses: Set<UUID> = []

    /// Serialises `reclaimSpace` against itself. A full VACUUM takes the write
    /// lock for the length of a 1.5 GB rewrite; starting a second one behind it
    /// would double an already-unpleasant stall for no benefit.
    private let reclaimLock = NSLock()
    private var reclaimInFlight = false

    /// Serialises `migrateKeyColumnsToBlobIfNeeded` against itself, the same
    /// way `reclaimLock` guards VACUUM. Two migrations racing would fight over
    /// the staging tables.
    private let migrationLock = NSLock()
    private var migrationInFlight = false

    /// How this database stores the clear key columns. Written only by `init`
    /// and by the migration's swap, both under `lock` once the object is
    /// shared; read by every query.
    private var keyEncoding: KeyEncoding = .blob

    public var url: URL { store.url }

    #if DEBUG
    var storeForTesting: EncryptedSQLiteStore? { store }
    #endif

    public init(at url: URL, kekSource: EncryptedSQLiteKEKSource,
                releasesOnSuspension: Bool? = nil) throws {
        self.store = try EncryptedSQLiteStore(at: url, schema: Self.schema, kekSource: kekSource,
                                              releasesOnSuspension: releasesOnSuspension)
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601

        // Retire the non-partial predecessor of `idx_entries_snapshot_live_excluded`.
        // On an existing catalog this frees ~45 MB of index pages immediately
        // (they land on the freelist; `reclaimSpace` hands them back to the
        // filesystem). On a fresh one it is a no-op. Deliberately NOT inside
        // `schema`, which is CREATE-only.
        store.exec("DROP INDEX IF EXISTS idx_entries_snapshot")

        // Which shape THIS file is in. Decided once, before any query runs,
        // because every bind and every read depends on it.
        keyEncoding = detectKeyEncoding()
        if keyEncoding == .hexText { repairLegacySnapshotIndex() }
    }

    /// `schema` declares the snapshot index with the BLOB shape's predicate
    /// (`IS NOT NULL`). On a file that still stores '' as the live sentinel
    /// that predicate excludes nothing, so a catalog old enough to lack the
    /// index entirely would have it created covering all 1.2M live rows — the
    /// 45 MB of dead index the partial predicate exists to avoid — and
    /// `markPruned`, which spells the predicate the legacy way, could not use
    /// it either. Corrected only when it is actually wrong: rebuilding this
    /// index on every open of a large catalog would be its own bug.
    private func repairLegacySnapshotIndex() {
        var stmt: OpaquePointer?
        guard store.prepare("""
            SELECT sql FROM sqlite_master
             WHERE type = 'index' AND name = 'idx_entries_snapshot_live_excluded'
            """, &stmt) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let sql = sqlite3_column_text(stmt, 0) else { return }
        guard String(cString: sql).contains("IS NOT NULL") else { return }
        store.exec("""
            DROP INDEX IF EXISTS idx_entries_snapshot_live_excluded;
            CREATE INDEX idx_entries_snapshot_live_excluded
                ON entries(sync_id, snapshot_hash) WHERE snapshot_hash <> '';
            """)
    }

    // MARK: - Clear key columns

    /// How the clear key columns of this particular file are stored.
    ///
    /// There is exactly one moment a catalog changes encoding — the swap at
    /// the end of `migrateKeyColumnsToBlobIfNeeded` — and it is a single
    /// transaction taken under `lock`, so no query ever sees a mixture.
    enum KeyEncoding: String, Sendable {
        /// Written by builds before the BLOB schema: 36-character UUID strings
        /// and 64-character SHA-256 hex.
        case hexText
        /// 16-byte BLOBs. See "CLEAR KEY COLUMNS" in the file header.
        case blob
    }

    /// `meta` row that records the encoding. Its ABSENCE means `hexText`,
    /// which is the only thing an older build could have written.
    private static let keyEncodingMetaKey = "catalog_key_encoding"

    /// Bytes of a path key: the first 16 of the SHA-256 of the path.
    public static let pathDigestBytes = 16

    /// The 16-byte clear key for a tree-relative path. See the header for the
    /// collision analysis; see `pathDigest` for the normalisation rule, which
    /// is unchanged (hashed byte-for-byte, no Unicode folding).
    public static func pathDigestData(_ path: String) -> Data {
        Data(SHA256.hash(data: Data(path.utf8)).prefix(pathDigestBytes))
    }

    /// A UUID as its own 16 bytes, rather than the 36-character string form
    /// that cost 20 bytes per occurrence in three places per entry row.
    public static func uuidKeyData(_ id: UUID) -> Data {
        withUnsafeBytes(of: id.uuid) { Data($0) }
    }

    private func detectKeyEncoding() -> KeyEncoding {
        if metaString(Self.keyEncodingMetaKey) == KeyEncoding.blob.rawValue { return .blob }

        // No rows anywhere means there is no legacy content to preserve: the
        // file is either brand new or has been compacted empty. Rebuilding it
        // in the current shape costs nothing and removes the one case where
        // "which encoding is this?" would otherwise be unanswerable.
        let empty = scalarCount("SELECT COUNT(*) FROM runs") == 0
            && scalarCount("SELECT COUNT(*) FROM entries") == 0
            && scalarCount("SELECT COUNT(*) FROM dirs") == 0
        guard empty else { return .hexText }

        store.withTransaction {
            _ = execRaw("DROP TABLE IF EXISTS entries")
            _ = execRaw("DROP TABLE IF EXISTS dirs")
            _ = execRaw("DROP TABLE IF EXISTS runs")
            _ = execRaw(Self.schema)
        }
        writeMeta(Self.keyEncodingMetaKey, KeyEncoding.blob.rawValue)
        return .blob
    }

    /// The clear key for a path, in whatever form this file stores.
    /// Caller must already hold `lock` (it reads `keyEncoding`).
    private func bindPathKey(_ stmt: OpaquePointer?, _ index: Int32, path: String) {
        switch keyEncoding {
        case .hexText: sqlite3_bind_text(stmt, index, Self.pathDigest(path), -1, ENC_SQLITE_TRANSIENT)
        case .blob: bindBlob(stmt, index, Self.pathDigestData(path))
        }
    }

    /// Caller must already hold `lock`.
    private func bindUUIDKey(_ stmt: OpaquePointer?, _ index: Int32, _ id: UUID) {
        switch keyEncoding {
        case .hexText: sqlite3_bind_text(stmt, index, id.uuidString, -1, ENC_SQLITE_TRANSIENT)
        case .blob: bindBlob(stmt, index, Self.uuidKeyData(id))
        }
    }

    /// The `snapshot_hash` of a `.versioned` row, or the live sentinel when
    /// `snapshotFs` is nil. Caller must already hold `lock`.
    private func bindSnapshotKey(_ stmt: OpaquePointer?, _ index: Int32, snapshotFs: String?) {
        switch (keyEncoding, snapshotFs) {
        case (.hexText, let fs?): sqlite3_bind_text(stmt, index, Self.pathDigest(fs), -1, ENC_SQLITE_TRANSIENT)
        case (.hexText, nil): sqlite3_bind_text(stmt, index, "", -1, ENC_SQLITE_TRANSIENT)
        case (.blob, let fs?): bindBlob(stmt, index, Self.pathDigestData(fs))
        case (.blob, nil): sqlite3_bind_null(stmt, index)
        }
    }

    /// The term that keeps `markPruned` on the partial index. It has to match
    /// the index's own predicate verbatim, and the two encodings spell "this
    /// row is a versioned row" differently — see the schema.
    /// Caller must already hold `lock`.
    private var versionedRowPredicate: String {
        keyEncoding == .blob ? "snapshot_hash IS NOT NULL" : "snapshot_hash <> ''"
    }

    /// A key column read back out, ready to bind into another statement
    /// without caring which encoding produced it. Used by `markPruned`, which
    /// selects rows and then updates them by primary key.
    private enum KeyValue {
        case text(String)
        case blob(Data)
    }

    private func readKey(_ stmt: OpaquePointer?, column: Int32) -> KeyValue? {
        if sqlite3_column_type(stmt, column) == SQLITE_BLOB {
            guard let data = blobData(stmt, column: column) else { return nil }
            return .blob(data)
        }
        guard let text = sqlite3_column_text(stmt, column) else { return nil }
        return .text(String(cString: text))
    }

    private func bindKey(_ stmt: OpaquePointer?, _ index: Int32, _ value: KeyValue) {
        switch value {
        case .text(let s): sqlite3_bind_text(stmt, index, s, -1, ENC_SQLITE_TRANSIENT)
        case .blob(let d): bindBlob(stmt, index, d)
        }
    }

    /// A UUID column, in either encoding. Deliberately keyed off the value's
    /// storage class rather than off `keyEncoding`, so a read is correct even
    /// if it somehow outlives the swap that changed the shape underneath it.
    private func readUUID(_ stmt: OpaquePointer?, column: Int32) -> UUID? {
        if sqlite3_column_type(stmt, column) == SQLITE_BLOB {
            guard let raw = sqlite3_column_blob(stmt, column),
                  sqlite3_column_bytes(stmt, column) == 16 else { return nil }
            var bytes = UUID().uuid
            withUnsafeMutableBytes(of: &bytes) {
                $0.copyBytes(from: UnsafeRawBufferPointer(start: raw, count: 16))
            }
            return UUID(uuid: bytes)
        }
        guard let text = sqlite3_column_text(stmt, column) else { return nil }
        return UUID(uuidString: String(cString: text))
    }

    private func bindBlob(_ stmt: OpaquePointer?, _ index: Int32, _ data: Data) {
        _ = data.withUnsafeBytes { raw -> Int32 in
            sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
        }
    }

    /// Plain (unsealed) `meta` bookkeeping. The store owns this table; the
    /// values here are schema facts, not user data, so they are not encrypted
    /// — a marker saying "the key columns are blobs" reveals nothing a
    /// `PRAGMA table_info` would not.
    private func metaString(_ key: String) -> String? {
        var stmt: OpaquePointer?
        guard store.prepare("SELECT v FROM meta WHERE k = ?", &stmt) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, ENC_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let data = blobData(stmt, column: 0) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    private func writeMeta(_ key: String, _ value: String) -> Bool {
        var stmt: OpaquePointer?
        guard store.prepare("INSERT OR REPLACE INTO meta(k, v) VALUES (?, ?)", &stmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, ENC_SQLITE_TRANSIENT)
        bindBlob(stmt, 2, Data(value.utf8))
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    @discardableResult
    private func deleteMeta(_ key: String) -> Bool {
        var stmt: OpaquePointer?
        guard store.prepare("DELETE FROM meta WHERE k = ?", &stmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, ENC_SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    // MARK: - Entry payload format
    //
    // WHY THERE ARE TWO FORMATS
    // -------------------------
    // The original payload was a JSON-encoded `CatalogVersion`: ten field names
    // repeated per row, two UUIDs repeated per row, two ISO-8601 date strings,
    // and `contentFs` — which is `BackupFs.appending(root, path)` and therefore
    // carries a SECOND full copy of the path. Measured on the real catalog it
    // averaged 659 bytes sealed (631 plaintext + a 12-byte nonce + a 16-byte
    // GCM tag) for entries whose only irreducible content is a path, a size and
    // an mtime.
    //
    // Format 2 seals only what the clear columns cannot already supply:
    //
    //      runID, syncID, kind, capturedAt   -> already clear columns, exact
    //      contentFs                         -> root(runID, kind) + path
    //      path, size, modTime, hash,
    //      hashKind, presence                -> sealed, two-character keys
    //
    // ~200 bytes sealed instead of 659: about 30% off the whole database, with
    // no schema change and no migration. The path is still SEALED and still
    // indexed only by its SHA-256 digest — the privacy property is untouched,
    // and `testPathsAreNotStoredInTheClear` still asserts it.
    //
    // BACKWARD COMPATIBILITY IS NOT OPTIONAL: there is a 1.5 GB catalog on the
    // author's machine full of format-1 rows, and orphaning it would delete
    // years of recoverable history. So the marker byte is the discriminator —
    // format-1 plaintext is JSON and always begins with `{` (0x7B), format 2
    // begins with 0x02 — and legacy rows decode through their original path,
    // forever, with no rewrite pass. Rows re-sealed by `markPruned` are
    // upgraded opportunistically; everything else converts naturally as runs
    // age out.

    /// First plaintext byte of a format-2 payload. Cannot collide with format 1,
    /// which is JSON and starts with `{`.
    private static let entryPayloadV2Marker: UInt8 = 0x02

    /// The sealed half of a format-2 entry row. Two-character keys because
    /// there are 864,640 of these and JSON repeats every key on every row.
    /// Optionals are omitted entirely by the synthesised encoder, so the
    /// overwhelmingly common `hash == nil, hashKind == nil, presence == .present`
    /// row pays nothing for the three fields it does not use.
    private struct EntryPayloadV2: Codable {
        /// Tree-relative path.
        var p: String
        /// Size in bytes.
        var s: Int64
        /// modTime as seconds since 1970. A Double, not ISO-8601: shorter, and
        /// it stops silently truncating sub-second mtimes the way the string
        /// form did.
        var m: Double
        var h: String?
        var k: String?
        /// Presence, absent when `.present`. See `presenceCode`.
        var r: Int?
    }

    /// nil for `.present` so the byte is not spent on the 99.99% case.
    private static func presenceCode(_ presence: BackupManifest.Presence) -> Int? {
        switch presence {
        case .present: return nil
        case .prunedByRetention: return 1
        case .missingUnexpectedly: return 2
        }
    }

    private static func presence(fromCode code: Int?) -> BackupManifest.Presence {
        switch code {
        case 1: return .prunedByRetention
        case 2: return .missingUnexpectedly
        default: return .present
        }
    }

    /// The clear columns every entry read needs, in the order `decodeEntry`
    /// expects them. Named once so a new query cannot drift out of step with
    /// the decoder and start handing back entries whose `contentFs` points at
    /// the wrong tree.
    private static let entryColumns = "run_id, sync_id, kind, captured_at, payload"

    private func sealEntryPayload(
        path: String, size: Int64, modTime: Date,
        hash: String?, hashKind: String?, presence: BackupManifest.Presence
    ) -> Data? {
        let compact = EntryPayloadV2(
            p: path, s: size, m: modTime.timeIntervalSince1970,
            h: hash, k: hashKind, r: Self.presenceCode(presence))
        guard let json = try? encoder.encode(compact) else { return nil }
        var plain = Data([Self.entryPayloadV2Marker])
        plain.append(json)
        return store.encrypt(plain)
    }

    /// The tree a run's entries of `kind` are rooted at — exactly the `root`
    /// `insertEntries` used when it wrote them, recovered from the run summary.
    ///
    /// Caller must already hold `lock`.
    private func runRoot(runID: UUID, kind: CatalogVersion.Kind) -> String? {
        if let cached = runRoots[runID] {
            return kind == .live ? cached.live : cached.versioned
        }
        guard !runRootMisses.contains(runID) else { return nil }
        guard let summary = runSummary(runID: runID) else {
            runRootMisses.insert(runID)
            return nil
        }
        let roots = (live: summary.destinationFs,
                     versioned: summary.backupDirFs ?? summary.destinationFs)
        runRoots[runID] = roots
        return kind == .live ? roots.live : roots.versioned
    }

    /// Caller must already hold `lock`.
    private func runSummary(runID: UUID) -> BackupRunSummary? {
        var stmt: OpaquePointer?
        guard store.prepare("SELECT payload FROM runs WHERE run_id = ?", &stmt) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindUUIDKey(stmt, 1, runID)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let blob = blobData(stmt, column: 0),
              let plain = store.decrypt(blob) else { return nil }
        return try? decoder.decode(BackupRunSummary.self, from: plain)
    }

    /// Caller must already hold `lock`. Cheap, and correctness beats precision
    /// here: a stale root would fabricate a restore location.
    private func invalidateRunRoots() {
        runRoots.removeAll(keepingCapacity: true)
        runRootMisses.removeAll(keepingCapacity: true)
    }

    // MARK: Path helpers

    /// SHA-256 HEX of a tree-relative path — the LEGACY clear index key, kept
    /// for catalogs that have not been migrated to the BLOB shape yet and for
    /// the migration itself, which has to recompute nothing: it truncates
    /// these strings rather than re-hashing paths it cannot read.
    ///
    /// NOTE: hashed byte-for-byte with NO Unicode normalisation. Remote paths
    /// arrive precomposed (NFC) or decomposed (NFD) depending on the backend,
    /// and "helpfully" normalising here would make the same file hash two ways
    /// depending on which code path recorded it. Normalisation, if it is ever
    /// wanted, belongs upstream where the manifest is built — consistently.
    static func pathDigest(_ path: String) -> String {
        let digest = SHA256.hash(data: Data(path.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Tree-relative parent directory of `path`. "" for a root-level item.
    static func parentPath(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[path.startIndex..<slash])
    }

    /// Every ancestor directory of `path`, shallowest first, excluding "".
    /// `"a/b/c.txt"` → `["a", "a/b"]`.
    static func ancestorDirectories(of path: String) -> [String] {
        var out: [String] = []
        var components = path.split(separator: "/").map(String.init)
        guard components.count > 1 else { return out }
        components.removeLast()
        var running = ""
        for component in components {
            running = running.isEmpty ? component : "\(running)/\(component)"
            out.append(running)
        }
        return out
    }

    private func normalizedDirectory(_ directoryPath: String) -> String {
        directoryPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    // MARK: Writing

    /// Insert a manifest and all of its entries in ONE transaction.
    /// Idempotent on `runID` — re-recording a run replaces it wholesale.
    ///
    /// One transaction is not an optimisation here, it is a correctness
    /// requirement: a half-inserted run reads back as a run whose live tree is
    /// missing files, and the resolver would report those files as "never
    /// backed up". Better to have no row for the run at all.
    @discardableResult
    public func record(_ manifest: BackupManifest) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        syncsChangedSinceSweep.insert(manifest.syncID)

        let summary = BackupRunSummary(
            runID: manifest.runID,
            syncID: manifest.syncID,
            syncName: manifest.syncName,
            startedAt: manifest.startedAt,
            finishedAt: manifest.finishedAt,
            sourceFs: manifest.sourceFs,
            destinationFs: manifest.destinationFs,
            backupDirFs: manifest.backupDirFs,
            outcome: manifest.outcome,
            treeCoverage: manifest.treeCoverage,
            stats: manifest.stats,
            versionedEntryCount: manifest.versionedEntries.count,
            liveEntryCount: manifest.liveEntries.count,
            versionedComplete: manifest.versionedComplete
        )
        guard let runPlain = try? encoder.encode(summary),
              let runSealed = store.encrypt(runPlain) else { return false }

        // Seed the root cache from the manifest rather than re-reading the row
        // we are about to write. Must happen before `insertEntries`, because a
        // caller that reads straight back would otherwise take a cache miss on
        // a run whose summary is still inside this transaction.
        invalidateRunRoots()
        runRoots[manifest.runID] = (live: manifest.destinationFs,
                                    versioned: manifest.backupDirFs ?? manifest.destinationFs)

        var ok = true
        store.withTransaction {
            // Idempotence: a re-recorded run replaces its old rows wholesale
            // rather than merging, so a manifest that shrank (rebuild from a
            // pruned destination) cannot leave orphan entries behind.
            ok = execKeys("DELETE FROM entries WHERE run_id = ?", uuids: [manifest.runID]) && ok
            ok = execKeys("DELETE FROM dirs WHERE run_id = ?", uuids: [manifest.runID]) && ok

            ok = insertRun(runID: manifest.runID, syncID: manifest.syncID,
                           startedAt: manifest.startedAt, finishedAt: manifest.finishedAt,
                           payload: runSealed) && ok

            ok = insertEntries(
                manifest.liveEntries, kind: .live, manifest: manifest,
                root: manifest.destinationFs, snapshotFs: nil,
                capturedAt: manifest.finishedAt) && ok

            // A manifest with no backup dir must carry no versioned entries;
            // if one somehow does, root them at the destination rather than
            // dropping them — losing a version record is the unrecoverable
            // direction of this error.
            ok = insertEntries(
                manifest.versionedEntries, kind: .versioned, manifest: manifest,
                root: manifest.backupDirFs ?? manifest.destinationFs,
                snapshotFs: manifest.backupDirFs,
                capturedAt: manifest.finishedAt) && ok
        }

        if !ok {
            // `EncryptedSQLiteStore.withTransaction` always COMMITs, so undo by
            // hand. A half-inserted run reads back as a run whose live tree is
            // missing files, and the resolver would report those files as never
            // backed up — strictly worse than having no row for the run.
            store.withTransaction {
                _ = execKeys("DELETE FROM entries WHERE run_id = ?", uuids: [manifest.runID])
                _ = execKeys("DELETE FROM dirs WHERE run_id = ?", uuids: [manifest.runID])
                _ = execKeys("DELETE FROM runs WHERE run_id = ?", uuids: [manifest.runID])
            }
            invalidateRunRoots()
        }
        return ok
    }

    private func insertRun(runID: UUID, syncID: UUID, startedAt: Date, finishedAt: Date, payload: Data) -> Bool {
        var stmt: OpaquePointer?
        guard store.prepare("INSERT OR REPLACE INTO runs(run_id, sync_id, started_at, finished_at, payload) VALUES (?, ?, ?, ?, ?)", &stmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindUUIDKey(stmt, 1, runID)
        bindUUIDKey(stmt, 2, syncID)
        sqlite3_bind_double(stmt, 3, startedAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 4, finishedAt.timeIntervalSince1970)
        return payload.withUnsafeBytes { raw -> Bool in
            sqlite3_bind_blob(stmt, 5, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
            return sqlite3_step(stmt) == SQLITE_DONE
        }
    }

    private func insertEntries(
        _ entries: [BackupManifest.Entry],
        kind: CatalogVersion.Kind,
        manifest: BackupManifest,
        root: String,
        snapshotFs: String?,
        capturedAt: Date
    ) -> Bool {
        guard !entries.isEmpty else { return true }

        var entryStmt: OpaquePointer?
        guard store.prepare("""
            INSERT OR REPLACE INTO entries
              (run_id, sync_id, kind, path_hash, parent_hash, snapshot_hash, captured_at, pruned_at, payload)
            VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)
            """, &entryStmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(entryStmt) }

        var dirStmt: OpaquePointer?
        guard store.prepare("""
            INSERT OR REPLACE INTO dirs
              (run_id, sync_id, kind, path_hash, parent_hash, payload)
            VALUES (?, ?, ?, ?, ?, ?)
            """, &dirStmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(dirStmt) }

        var ok = true
        var writtenDirectories = Set<String>()

        // `root` is not written per row any more — it is recovered from the run
        // summary at read time (see "ENTRY PAYLOAD FORMAT"). Asserting the
        // agreement here rather than trusting it: if these two ever diverge,
        // every restore location in the run is wrong.
        assert(root == (kind == .live
                        ? manifest.destinationFs
                        : (manifest.backupDirFs ?? manifest.destinationFs)),
               "entry root must match what runRoot(runID:kind:) will reconstruct")

        for entry in entries {
            guard let sealed = sealEntryPayload(
                path: entry.path, size: entry.size, modTime: entry.modTime,
                hash: entry.hash, hashKind: entry.hashKind,
                presence: entry.presence) else { ok = false; continue }

            sqlite3_reset(entryStmt)
            sqlite3_clear_bindings(entryStmt)
            bindUUIDKey(entryStmt, 1, manifest.runID)
            bindUUIDKey(entryStmt, 2, manifest.syncID)
            sqlite3_bind_text(entryStmt, 3, kind.rawValue, -1, ENC_SQLITE_TRANSIENT)
            bindPathKey(entryStmt, 4, path: entry.path)
            bindPathKey(entryStmt, 5, path: Self.parentPath(of: entry.path))
            bindSnapshotKey(entryStmt, 6, snapshotFs: snapshotFs)
            sqlite3_bind_double(entryStmt, 7, capturedAt.timeIntervalSince1970)
            let stepped = sealed.withUnsafeBytes { raw -> Bool in
                sqlite3_bind_blob(entryStmt, 8, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
                return sqlite3_step(entryStmt) == SQLITE_DONE
            }
            ok = stepped && ok

            // Materialise the folders this file implies (see the file header).
            for directory in Self.ancestorDirectories(of: entry.path) where !writtenDirectories.contains(directory) {
                writtenDirectories.insert(directory)
                guard let dirPlain = try? encoder.encode(directory),
                      let dirSealed = store.encrypt(dirPlain) else { ok = false; continue }
                sqlite3_reset(dirStmt)
                sqlite3_clear_bindings(dirStmt)
                bindUUIDKey(dirStmt, 1, manifest.runID)
                bindUUIDKey(dirStmt, 2, manifest.syncID)
                sqlite3_bind_text(dirStmt, 3, kind.rawValue, -1, ENC_SQLITE_TRANSIENT)
                bindPathKey(dirStmt, 4, path: directory)
                bindPathKey(dirStmt, 5, path: Self.parentPath(of: directory))
                let dirStepped = dirSealed.withUnsafeBytes { raw -> Bool in
                    sqlite3_bind_blob(dirStmt, 6, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
                    return sqlite3_step(dirStmt) == SQLITE_DONE
                }
                ok = dirStepped && ok
            }
        }
        return ok
    }

    /// Flip `presence` to `.prunedByRetention` for every versioned entry whose
    /// `contentFs` sits under `snapshotFs`. Called by retention BEFORE it
    /// deletes anything, so the catalog can keep saying "a version existed
    /// here, and it was pruned on <date>" instead of going silent.
    ///
    /// Presence lives inside the sealed payload, so this is a decrypt →
    /// mutate → re-seal pass rather than an UPDATE of a column. That is the
    /// price of not leaking the path in the clear, and retention runs rarely.
    @discardableResult
    public func markPruned(syncID: UUID, snapshotFs: String, prunedAt: Date) -> Int {
        lock.lock()
        defer { lock.unlock() }

        guard !snapshotFs.isEmpty else { return 0 }
        var toRewrite: [(runID: UUID, kind: String, pathHash: KeyValue, version: CatalogVersion)] = []

        var stmt: OpaquePointer?
        // The trailing `versionedRowPredicate` is what lets SQLite use the
        // PARTIAL index — see the schema note. It is also a semantic no-op:
        // the live sentinel can never equal a real snapshot digest, so the
        // term cannot exclude a row the query wanted.
        guard store.prepare("""
            SELECT \(Self.entryColumns), path_hash FROM entries
             WHERE sync_id = ? AND snapshot_hash = ? AND \(versionedRowPredicate)
            """, &stmt) == SQLITE_OK else { return 0 }
        bindUUIDKey(stmt, 1, syncID)
        bindSnapshotKey(stmt, 2, snapshotFs: snapshotFs)
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let pathHash = readKey(stmt, column: 5),
                  var version = decodeEntry(stmt) else { continue }
            guard version.presence == .present else { continue }
            version.presence = .prunedByRetention
            toRewrite.append((version.runID, version.kind.rawValue, pathHash, version))
        }
        sqlite3_finalize(stmt)

        guard !toRewrite.isEmpty else { return 0 }

        var updated = 0
        store.withTransaction {
            var update: OpaquePointer?
            guard store.prepare("UPDATE entries SET payload = ?, pruned_at = ? WHERE run_id = ? AND kind = ? AND path_hash = ?", &update) == SQLITE_OK else { return }
            defer { sqlite3_finalize(update) }
            for row in toRewrite {
                // Re-seal in the CURRENT format, which quietly upgrades a
                // legacy row on its way past. Safe because the reconstructed
                // root is the same string the legacy `contentFs` was built
                // from; `testMarkPrunedUpgradesLegacyPayloadsInPlace` pins it.
                guard let sealed = sealEntryPayload(
                    path: row.version.path, size: row.version.size,
                    modTime: row.version.modTime, hash: row.version.hash,
                    hashKind: row.version.hashKind,
                    presence: row.version.presence) else { continue }
                sqlite3_reset(update)
                sqlite3_clear_bindings(update)
                let stepped = sealed.withUnsafeBytes { raw -> Bool in
                    sqlite3_bind_blob(update, 1, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
                    sqlite3_bind_double(update, 2, prunedAt.timeIntervalSince1970)
                    bindUUIDKey(update, 3, row.runID)
                    sqlite3_bind_text(update, 4, row.kind, -1, ENC_SQLITE_TRANSIENT)
                    bindKey(update, 5, row.pathHash)
                    return sqlite3_step(update) == SQLITE_DONE
                }
                if stepped { updated += 1 }
            }
        }
        return updated
    }

    /// Drop everything for a sync (sync deleted by the user).
    public func forget(syncID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        store.withTransaction {
            _ = execKeys("DELETE FROM entries WHERE sync_id = ?", uuids: [syncID])
            _ = execKeys("DELETE FROM dirs WHERE sync_id = ?", uuids: [syncID])
            _ = execKeys("DELETE FROM runs WHERE sync_id = ?", uuids: [syncID])
        }
        invalidateRunRoots()
    }

    // MARK: Reading

    /// Runs for a sync, newest first. `limit` 0 means all.
    public func runs(syncID: UUID, limit: Int = 0) -> [BackupRunSummary] {
        lock.lock()
        defer { lock.unlock() }
        var sql = "SELECT payload FROM runs WHERE sync_id = ? ORDER BY finished_at DESC"
        if limit > 0 { sql += " LIMIT \(limit)" }
        var stmt: OpaquePointer?
        guard store.prepare(sql, &stmt) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindUUIDKey(stmt, 1, syncID)
        var out: [BackupRunSummary] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let blob = blobData(stmt, column: 0),
                  let plain = store.decrypt(blob),
                  let summary = try? decoder.decode(BackupRunSummary.self, from: plain) else { continue }
            out.append(summary)
        }
        return out
    }

    /// Every sync the catalog holds runs for.
    public func knownSyncIDs() -> [UUID] {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("SELECT DISTINCT sync_id FROM runs", &stmt) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [UUID] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = readUUID(stmt, column: 0) else { continue }
            out.append(id)
        }
        return out
    }

    /// The most recent run for a sync BY CLOCK, if any.
    ///
    /// Note what this is NOT: it is not the run that holds the sync's live
    /// tree. A run that aborted, failed before it could list, or whose
    /// enumeration came back empty is still the newest run, and on the
    /// author's machine 17 of 30 recorded runs are exactly that. Anything
    /// asking "what does this sync's tree look like?" wants
    /// `latestRunCarryingLiveTree` instead — see its note, and see
    /// `RetentionPolicy.standard`, which learned the same lesson first.
    public func latestRun(syncID: UUID) -> BackupRunSummary? {
        runs(syncID: syncID, limit: 1).first
    }

    /// The newest run of a sync that actually HOLDS `.live` entry rows.
    ///
    /// This is the by-tree rule retention's "dense" set already uses, exposed
    /// so the recorder can use it too. A carry-forward keyed on `latestRun`
    /// inherits whatever the newest run happens to hold — and when that run
    /// holds nothing, it records an empty tree, which then becomes the newest
    /// run for the run after it. That is how a sync whose real tree is 6,965
    /// rows ends up with a newest run of zero.
    ///
    /// Returns nil when no run of the sync holds a live tree, which the caller
    /// must read as "there is nothing to carry", never as "the tree is empty".
    public func latestRunCarryingLiveTree(syncID: UUID) -> BackupRunSummary? {
        let all = runs(syncID: syncID)          // newest first; takes `lock` itself
        lock.lock()
        defer { lock.unlock() }
        return all.first { hasLiveRows(runID: $0.runID) }
    }

    /// `.live` entry rows the catalog currently holds for a run.
    ///
    /// Deliberately the rows the INDEX holds, not `BackupRunSummary
    /// .liveEntryCount`, which reports what the run OBSERVED and keeps saying
    /// so after retention has thinned the rows away. Callers comparing the two
    /// are asking exactly the right question: they differ when a tree the run
    /// saw is no longer available to carry forward.
    public func liveEntryRowCount(runID: UUID) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return liveRowCount(runID: runID)
    }

    /// All known versions of one path within one sync, newest `capturedAt` first.
    /// Includes both `.live` and `.versioned` kinds and pruned rows; the caller
    /// decides what to show.
    public func versions(syncID: UUID, path: String) -> [CatalogVersion] {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("""
            SELECT \(Self.entryColumns) FROM entries
             WHERE sync_id = ? AND path_hash = ? ORDER BY captured_at DESC
            """, &stmt) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindUUIDKey(stmt, 1, syncID)
        bindPathKey(stmt, 2, path: path)
        var out: [CatalogVersion] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let version = decodeEntry(stmt) else { continue }
            out.append(version)
        }
        return out
    }

    /// Direct children of `directoryPath` as recorded by `runID`.
    /// `directoryPath` is tree-relative; "" means the tree root. Used to browse
    /// a single run's live tree one level at a time without loading the whole
    /// manifest.
    public func children(runID: UUID, kind: CatalogVersion.Kind, directoryPath: String) -> [CatalogVersion] {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("""
            SELECT \(Self.entryColumns) FROM entries
             WHERE run_id = ? AND kind = ? AND parent_hash = ?
            """, &stmt) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindUUIDKey(stmt, 1, runID)
        sqlite3_bind_text(stmt, 2, kind.rawValue, -1, ENC_SQLITE_TRANSIENT)
        bindPathKey(stmt, 3, path: normalizedDirectory(directoryPath))
        var out: [CatalogVersion] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let version = decodeEntry(stmt) else { continue }
            out.append(version)
        }
        return out.sorted { $0.path < $1.path }
    }

    /// Every entry recorded by one run of one kind. Used by the recorder to
    /// carry a previous run's live tree forward when nothing changed, which is
    /// what keeps a nightly no-op backup from costing a full remote walk.
    ///
    /// NOTE for callers reasoning about counts: after `enforceRetention` has
    /// thinned a run, this returns the rows the CATALOG still holds for it, not
    /// the number `BackupRunSummary.liveEntryCount` says the run saw. That
    /// summary field deliberately keeps reporting what the run observed — it is
    /// a fact about the backup, not about the index. Carry-forward is unaffected
    /// because it only ever reads `latestRun`, which is never thinned.
    public func allEntries(runID: UUID, kind: CatalogVersion.Kind) -> [CatalogVersion] {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("""
            SELECT \(Self.entryColumns) FROM entries WHERE run_id = ? AND kind = ?
            """, &stmt) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindUUIDKey(stmt, 1, runID)
        sqlite3_bind_text(stmt, 2, kind.rawValue, -1, ENC_SQLITE_TRANSIENT)
        var out: [CatalogVersion] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let version = decodeEntry(stmt) else { continue }
            out.append(version)
        }
        return out
    }

    /// THE overlay primitive. For `path` in `syncID`, the versioned entry from
    /// the EARLIEST run strictly after `date` — i.e. the content that was live
    /// at `date` and was subsequently displaced.
    ///
    /// Returns nil when no run after `date` displaced this path, which means
    /// the live destination copy is the `date` content (if it existed then at
    /// all — the resolver decides that from the live entry's modTime).
    ///
    /// EARLIEST, not latest: with three edits after `date`, only the first
    /// displacement carries the bytes that were actually sitting there at
    /// `date`; the later ones carry intermediate revisions. Getting this
    /// backwards silently restores the wrong content, which is worse than
    /// restoring nothing.
    public func earliestVersionAfter(syncID: UUID, path: String, date: Date) -> CatalogVersion? {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard store.prepare("""
            SELECT \(Self.entryColumns) FROM entries
             WHERE sync_id = ? AND path_hash = ? AND kind = 'versioned' AND captured_at > ?
             ORDER BY captured_at ASC LIMIT 1
            """, &stmt) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindUUIDKey(stmt, 1, syncID)
        bindPathKey(stmt, 2, path: path)
        sqlite3_bind_double(stmt, 3, date.timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return decodeEntry(stmt)
    }

    /// Union of every tree-relative path the catalog has ever seen for a sync
    /// under `directoryPath` (one level deep), across all runs. This is what
    /// lets a point-in-time listing include files that were DELETED before the
    /// most recent run — they exist in no live tree, only in old snapshots.
    public func knownChildPaths(syncID: UUID, directoryPath: String) -> [String] {
        knownChildren(syncID: syncID, directoryPath: directoryPath).map(\.path)
    }

    /// As `knownChildPaths`, but flagging which children are directories.
    public func knownChildren(syncID: UUID, directoryPath: String) -> [CatalogChild] {
        lock.lock()
        defer { lock.unlock() }
        let parent = normalizedDirectory(directoryPath)
        var byPath: [String: Bool] = [:]

        // Files. GROUP BY path_hash collapses the same path across runs; the
        // payload is only needed to recover the cleartext path, and any run's
        // copy has the same one.
        //
        // This is the ONE entry read that does not go through `decodeEntry`,
        // because the path is the only field it wants — no run-root lookup, no
        // `CatalogVersion` construction, on a query that runs once per
        // directory level of every Time Portal listing.
        var fileStmt: OpaquePointer?
        if store.prepare("SELECT payload FROM entries WHERE sync_id = ? AND parent_hash = ? GROUP BY path_hash", &fileStmt) == SQLITE_OK {
            bindUUIDKey(fileStmt, 1, syncID)
            bindPathKey(fileStmt, 2, path: parent)
            while sqlite3_step(fileStmt) == SQLITE_ROW {
                guard let blob = blobData(fileStmt, column: 0),
                      let path = decodeEntryPath(payload: blob) else { continue }
                byPath[path] = false
            }
        }
        sqlite3_finalize(fileStmt)

        // Directories, synthesised at record time.
        var dirStmt: OpaquePointer?
        if store.prepare("SELECT payload FROM dirs WHERE sync_id = ? AND parent_hash = ? GROUP BY path_hash", &dirStmt) == SQLITE_OK {
            bindUUIDKey(dirStmt, 1, syncID)
            bindPathKey(dirStmt, 2, path: parent)
            while sqlite3_step(dirStmt) == SQLITE_ROW {
                guard let blob = blobData(dirStmt, column: 0),
                      let plain = store.decrypt(blob),
                      let path = try? decoder.decode(String.self, from: plain) else { continue }
                // A name recorded as both file and directory (a path that
                // changed type between runs) is reported as a directory: the
                // directory listing is the branch that can still show its
                // former contents.
                byPath[path] = true
            }
        }
        sqlite3_finalize(dirStmt)

        return byPath
            .map { CatalogChild(path: $0.key, isDirectory: $0.value) }
            .sorted { $0.path < $1.path }
    }

    // MARK: Maintenance — measurement

    /// Everything needed to say "the catalog is N bytes and here is why",
    /// without opening the database file by hand.
    ///
    /// `bytes` is the honest on-disk footprint: main file + WAL + shm. It is
    /// deliberately NOT `page_count * page_size`, because after a large DELETE
    /// those two disagree by exactly the amount a user would call "the space
    /// you promised to give back and didn't" — `freeBytes` is that gap, and it
    /// is reported separately so a regression cannot hide inside a total.
    public nonisolated struct Storage: Sendable, Hashable {
        public var runs: Int
        public var entries: Int
        public var liveEntries: Int
        public var versionedEntries: Int
        public var directories: Int
        /// Main database + WAL + shm, as the filesystem sees them.
        public var bytes: Int64
        /// Pages on the freelist — allocated, unused, reclaimable.
        public var freeBytes: Int64
        /// Bytes on disk per `entries` row. The number that made this a bug.
        public var bytesPerEntry: Int {
            entries > 0 ? Int(bytes / Int64(entries)) : 0
        }

        public init(runs: Int, entries: Int, liveEntries: Int, versionedEntries: Int,
                    directories: Int, bytes: Int64, freeBytes: Int64) {
            self.runs = runs; self.entries = entries
            self.liveEntries = liveEntries; self.versionedEntries = versionedEntries
            self.directories = directories
            self.bytes = bytes; self.freeBytes = freeBytes
        }

        /// One line for a log or a storage screen. Counts and bytes only.
        public var summary: String {
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            return "\(formatter.string(fromByteCount: bytes)) "
                + "(\(formatter.string(fromByteCount: freeBytes)) reclaimable) — "
                + "\(runs) run\(runs == 1 ? "" : "s"), \(entries) entries "
                + "(\(liveEntries) live / \(versionedEntries) versioned), "
                + "\(directories) directories, \(bytesPerEntry) B per entry"
        }
    }

    /// Full storage report. Cheap: five COUNT(*)s and three `stat`s.
    public func storageReport() -> Storage {
        lock.lock()
        defer { lock.unlock() }

        // The WAL can hold a large share of recent writes, so count it too —
        // a storage screen that under-reports by the size of the WAL is how
        // "where did my disk go" bugs get filed. (Observed: a 1.53 GB main file
        // with a 114 MB WAL beside it.)
        var bytes: Int64 = 0
        for suffix in ["", "-wal", "-shm"] {
            let path = store.url.path + suffix
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let size = attrs[.size] as? NSNumber {
                bytes += size.int64Value
            }
        }
        let pageSize = Int64(scalarCount("PRAGMA page_size"))
        let freePages = Int64(scalarCount("PRAGMA freelist_count"))

        return Storage(
            runs: scalarCount("SELECT COUNT(*) FROM runs"),
            entries: scalarCount("SELECT COUNT(*) FROM entries"),
            liveEntries: scalarCount("SELECT COUNT(*) FROM entries WHERE kind = 'live'"),
            versionedEntries: scalarCount("SELECT COUNT(*) FROM entries WHERE kind = 'versioned'"),
            directories: scalarCount("SELECT COUNT(*) FROM dirs"),
            bytes: bytes,
            freeBytes: pageSize * freePages)
    }

    /// Rows and approximate bytes, for the storage UI. Kept for callers that
    /// only want the headline; `storageReport()` is the full picture.
    public func statistics() -> (runs: Int, entries: Int, bytes: Int64) {
        let report = storageReport()
        return (report.runs, report.entries, report.bytes)
    }

    // MARK: Maintenance — retention

    /// How much history the catalog keeps, expressed as the three questions
    /// that actually matter. Every field is defended in `RetentionPolicy.standard`.
    public nonisolated struct RetentionPolicy: Sendable, Hashable {
        /// How many of the newest runs per sync keep their live tree COMPLETE.
        public var denseLiveRuns: Int
        /// Run summary rows younger than this are never dropped, whatever else
        /// is true.
        public var runSummaryAge: TimeInterval
        /// Newest run summaries always kept, regardless of age.
        public var minimumRuns: Int
        /// Hard ceiling on run summary rows per sync.
        public var maximumRuns: Int
        /// How long a `.live` row that is the LAST sighting of its path — i.e.
        /// a path that has since vanished from the tree — is kept before it is
        /// dropped. Zero disables the rule entirely.
        public var vanishedSightingAge: TimeInterval

        public init(denseLiveRuns: Int, runSummaryAge: TimeInterval,
                    minimumRuns: Int, maximumRuns: Int,
                    vanishedSightingAge: TimeInterval) {
            self.denseLiveRuns = denseLiveRuns
            self.runSummaryAge = runSummaryAge
            self.minimumRuns = minimumRuns
            self.maximumRuns = maximumRuns
            self.vanishedSightingAge = vanishedSightingAge
        }

        /// THE POLICY, AND WHY EACH NUMBER IS THAT NUMBER
        /// ----------------------------------------------
        ///
        /// EVERY NUMBER BELOW IS DEFENDED FROM A MEASUREMENT OF THE REAL
        /// 1.73 GB CATALOG, NOT FROM INTUITION. The first version of this
        /// policy shipped as "working" and thinned exactly zero rows on that
        /// machine — `freelist_count` was 0, meaning no row had ever been
        /// deleted, and `didWork` was never once true in the log. The shape
        /// that defeated it, measured with `sqlite3` on a copy:
        ///
        ///     8 syncs, 12 runs.  Runs per sync: 3, 2, 2, 1, 1, 1, 1, 1.
        ///     3 of the 12 runs recorded ZERO entry rows.
        ///     1,110,159 live rows / 39 versioned.
        ///     Last sightings 1,065,219  —  superseded only 44,940 (4.0%).
        ///     All 44,940 belong to ONE sync, which has not run since the
        ///     retention build shipped.
        ///
        /// Three separate things were wrong, and only the first is a number:
        ///
        ///   1. `minimumRuns = 8` against a measured maximum of 3 runs per
        ///      sync. `compact`'s guard is `all.count > minimumRuns`, so it
        ///      was unreachable for every sync on the machine — not "rarely
        ///      hit", provably never.
        ///   2. Retention only ever visited the sync that had just recorded a
        ///      run. 100% of the superseded rows in the database belong to a
        ///      sync that has not run since, so the entire thinning
        ///      opportunity was invisible to the policy. This is why the pass
        ///      was silent rather than wrong.
        ///   3. "Dense" meant the newest runs BY TIME. A run that records no
        ///      entries is still a run, and 25% of the measured runs are of
        ///      that kind — including the newest run of one sync, whose whole
        ///      live tree therefore lives in an OLDER run. Protecting by time
        ///      protects the empty one and leaves the tree exposed.
        ///
        /// `denseLiveRuns = 1`. The live tree is the expensive thing — 400,000
        /// rows for one of this user's syncs — and every run re-photographs it
        /// in full. Keeping two dense copies would double the floor for no
        /// answer that anything actually asks:
        ///   * `BackupRunRecorder`'s carry-forward reads `latestRun` and only
        ///     `latestRun`;
        ///   * `PointInTimeResolver` rules 2 and 3 both key off the NEWEST live
        ///     sighting of a path, never an intermediate one;
        ///   * rule 1's modified-vs-deleted test asks "was this path seen live
        ///     at or after the displacing run?", and the newest sighting answers
        ///     that whenever any sighting does.
        /// So: run 1 dense, everything older thinned to the rows that are the
        /// LAST sighting of their path — which is precisely the set that
        /// records vanished files, and precisely the stratum
        /// `BackupVerification` wants for its "a path that no longer exists
        /// live" sample.
        ///
        /// It is measured, not assumed: the one sync that does hold two dense
        /// trees carries 44,940 rows and 20,091 directory rows of pure
        /// duplication, 4.0% of the whole database, for zero extra answers.
        ///
        /// "Newest" here means newest run THAT CARRIES A LIVE TREE, not newest
        /// by clock. See defect 3 above — with 3 of 12 measured runs empty,
        /// by-clock would have pinned an empty run as the sole dense run of a
        /// sync and left its real tree unprotected for `vanishedSightingAge`.
        ///
        /// `runSummaryAge = 90 days`. Run summaries are ~1.5 KB each and carry
        /// the timeline; the only reason to drop one is to stop an
        /// hourly-triggered sync accumulating them forever. 90 days is chosen
        /// against two other clocks:
        ///   * `BackupVerification.drillInterval` is 30 days, and a drill
        ///     samples the newest run, the OLDEST run still catalogued, and
        ///     points in between. 90 days is three full drill cycles, so no
        ///     drill can ever find its history shortened out from under it
        ///     between scheduled runs.
        ///   * a sync's `backupDirRetentionDays` is 30 or 365 on this machine.
        ///     90 outlives the 30-day setting, so the run summary describing a
        ///     dated snapshot survives the snapshot itself and the "pruned on
        ///     <date>" story stays attributable to a run. It does NOT outlive
        ///     the 365-day setting — and does not need to, because the thing
        ///     that carries pruned-ness is the `.versioned` ENTRY row, which
        ///     compaction never deletes at any age.
        ///
        /// `minimumRuns = 2`, was 8. The measured distribution of runs per
        /// sync is 3, 2, 2, 1, 1, 1, 1, 1 — a MAXIMUM of three. `compact`
        /// keeps the newest `minimumRuns` and separately protects the oldest,
        /// so the real floor it enforces is `minimumRuns + 1` = three timeline
        /// stops, which is already more than any sync on the machine has.
        /// Eight was not conservative, it was inert: no sync could ever reach
        /// `all.count > 8`, so the age rule below it was dead code. Two is the
        /// largest value that leaves the rule reachable for a sync with a
        /// handful of runs, which is the shape this user actually has.
        ///
        /// `maximumRuns = 500`. Unchanged, and deliberately so — it is the
        /// only number here that was never the problem. At ~1.5 KB a run
        /// summary, 500 is well under a megabyte per sync, and 500 runs of a
        /// sync that changed nothing is already more timeline stops than any
        /// UI can render. Runs are only ever dropped when they hold no entry
        /// rows at all, and never the oldest one, so this cannot shorten
        /// `earliestRunAt`. Note what it does NOT bound: run summaries are
        /// 18 KB of a 1.73 GB database. Nobody should look here for space.
        ///
        /// `vanishedSightingAge = 90 days`. THE ONE GENUINELY NEW RULE, and
        /// the only one that bounds growth over years rather than over runs.
        ///
        /// With `denseLiveRuns = 1` and the all-syncs sweep, the run axis is
        /// fully collapsed: a sync costs one live tree no matter how often it
        /// runs. What is left growing is the set of paths that were seen once
        /// and then vanished — every last sighting is kept forever, so a tree
        /// with churn (caches, build directories, downloads) accumulates rows
        /// that describe files nobody will ever ask for. Measured rate on this
        /// machine: one sync recorded 1,307 paths at 20:04 and a full listing
        /// 3h18m later shared NONE of them — 1,307 stranded last sightings in
        /// a third of a day, on one sync, with 8 syncs configured.
        ///
        /// So a last sighting expires, with three exemptions that keep the
        /// file-header invariants intact:
        ///   * never a `.versioned` row — that is the pruned-ness tombstone
        ///     and it is deleted by nothing, at any age;
        ///   * never a path that HAS a `.versioned` row anywhere in the sync,
        ///     so rule 1's "was this seen live at or after the displacing
        ///     run?" test keeps both halves of its evidence;
        ///   * never a row in a dense run, and never a row in the sync's
        ///     OLDEST run — so `earliestRunAt`'s "history only goes back to X"
        ///     still points at a run that has a tree behind it.
        ///
        /// 90 days, matching `runSummaryAge` exactly, so the live-tree history
        /// and the run-summary history end at the same instant. A catalog that
        /// kept sightings longer than the runs that explain them, or runs
        /// longer than the sightings they name, would be able to answer
        /// "something was here" without being able to say when — and that is
        /// the failure mode this subsystem exists to avoid.
        public static let standard = RetentionPolicy(
            denseLiveRuns: 1,
            runSummaryAge: 90 * 24 * 60 * 60,
            minimumRuns: 2,
            maximumRuns: 500,
            vanishedSightingAge: 90 * 24 * 60 * 60)
    }

    /// What one retention pass did — AND, when it did nothing, why.
    ///
    /// The `didWork` flag used to be the only thing the recorder logged, which
    /// is exactly how a policy that thinned zero rows on a 1.73 GB catalog was
    /// reported as working: a no-op pass wrote nothing to the log, and an
    /// absent log line reads the same as a healthy one. Every field below
    /// exists so that `summary` can state a decision even when the decision
    /// was "nothing was eligible", and name the reason.
    public nonisolated struct RetentionOutcome: Sendable, Hashable {
        public var liveEntriesThinned: Int
        public var directoriesThinned: Int
        public var vanishedSightingsExpired: Int
        public var runsDropped: Int

        /// Syncs the pass looked at.
        public var syncsVisited: Int
        /// Syncs that had more than one run carrying a live tree — i.e. the
        /// only syncs where supersession thinning can find anything at all.
        public var syncsWithThinnableHistory: Int
        /// Live rows left standing, counted across the syncs visited. This is
        /// the floor the policy is holding the catalog at, and printing it is
        /// what makes "nothing to thin" distinguishable from "never ran".
        public var liveEntriesRemaining: Int

        public var didWork: Bool {
            liveEntriesThinned > 0 || directoriesThinned > 0
                || vanishedSightingsExpired > 0 || runsDropped > 0
        }

        public init(liveEntriesThinned: Int = 0, directoriesThinned: Int = 0,
                    vanishedSightingsExpired: Int = 0, runsDropped: Int = 0,
                    syncsVisited: Int = 0, syncsWithThinnableHistory: Int = 0,
                    liveEntriesRemaining: Int = 0) {
            self.liveEntriesThinned = liveEntriesThinned
            self.directoriesThinned = directoriesThinned
            self.vanishedSightingsExpired = vanishedSightingsExpired
            self.runsDropped = runsDropped
            self.syncsVisited = syncsVisited
            self.syncsWithThinnableHistory = syncsWithThinnableHistory
            self.liveEntriesRemaining = liveEntriesRemaining
        }

        static func + (lhs: RetentionOutcome, rhs: RetentionOutcome) -> RetentionOutcome {
            RetentionOutcome(
                liveEntriesThinned: lhs.liveEntriesThinned + rhs.liveEntriesThinned,
                directoriesThinned: lhs.directoriesThinned + rhs.directoriesThinned,
                vanishedSightingsExpired: lhs.vanishedSightingsExpired + rhs.vanishedSightingsExpired,
                runsDropped: lhs.runsDropped + rhs.runsDropped,
                syncsVisited: lhs.syncsVisited + rhs.syncsVisited,
                syncsWithThinnableHistory: lhs.syncsWithThinnableHistory + rhs.syncsWithThinnableHistory,
                liveEntriesRemaining: lhs.liveEntriesRemaining + rhs.liveEntriesRemaining)
        }

        /// One line for the log that ALWAYS says what was decided. Never
        /// gate this behind `didWork` — the silent case is the one that
        /// misled everybody the first time.
        public var summary: String {
            guard didWork else {
                let why: String
                if syncsVisited == 0 {
                    why = "no syncs in catalog"
                } else if syncsWithThinnableHistory == 0 {
                    why = "no sync has a second run carrying a live tree — "
                        + "already at the one-tree-per-sync floor"
                } else {
                    why = "every live row is the last sighting of its path "
                        + "and inside the retention window"
                }
                return "kept \(liveEntriesRemaining) live entries across "
                    + "\(syncsVisited) sync\(syncsVisited == 1 ? "" : "s"), "
                    + "thinned 0 — \(why)"
            }
            return "kept \(liveEntriesRemaining) live entries across "
                + "\(syncsVisited) sync\(syncsVisited == 1 ? "" : "s"); "
                + "thinned \(liveEntriesThinned) superseded live entries, "
                + "\(vanishedSightingsExpired) expired vanished sightings, "
                + "\(directoriesThinned) directories; "
                + "dropped \(runsDropped) run summaries"
        }
    }

    /// Bring the WHOLE catalog back inside `policy` — every sync, not just one.
    ///
    /// This is the entry point `BackupRunRecorder` uses, and the per-sync form
    /// below is now an implementation detail plus a test seam.
    ///
    /// WHY IT SWEEPS EVERYTHING. Retention used to run only for the sync that
    /// had just recorded a run, which sounds like the cheap and obvious
    /// scoping and is in fact the bug that made the whole policy invisible.
    /// Measured on the real 1.73 GB catalog: 44,940 superseded live rows and
    /// 20,091 duplicate directory rows — 100% of the thinning opportunity in
    /// the database — belonged to a sync that had not recorded a run since the
    /// retention build shipped. Under per-sync scoping those rows are
    /// unreachable until that sync happens to run again, which for a sync the
    /// user has paused or retired is never. A sweep is cheap for the syncs
    /// with nothing to do (one indexed DELETE that matches no rows each) and
    /// is the only scoping under which "the catalog is bounded" is a property
    /// of the catalog rather than of the schedule.
    /// Retention after a recorded run, without re-sweeping what cannot have changed.
    ///
    /// `enforceRetention()` visits every sync, and it ran after EVERY recorded
    /// run — so N backups finishing close together meant N full sweeps of every
    /// sync, queued on `lock`. A sync is only worth visiting when it recorded
    /// a run since the last sweep, OR when time has passed (the age rules —
    /// `vanishedSightingAge`, `runSummaryAge` — can expire rows with no new
    /// run), so every `fullSweepInterval` seconds, and on the first call of a
    /// process, every sync is visited anyway. What a visited sync keeps and
    /// deletes is exactly `enforceRetention(syncID:)`'s, unchanged.
    @discardableResult
    public func enforceRetentionIfNeeded(
        now: Date = Date(),
        policy: RetentionPolicy = .standard,
        fullSweepInterval: TimeInterval = 6 * 3_600
    ) -> RetentionOutcome {
        lock.lock()
        let full = lastFullSweep.map { now.timeIntervalSince($0) >= fullSweepInterval || now < $0 } ?? true
        let changed = syncsChangedSinceSweep
        syncsChangedSinceSweep.removeAll()
        if full { lastFullSweep = now }
        lock.unlock()

        let targets = full ? knownSyncIDs() : knownSyncIDs().filter { changed.contains($0) }
        return targets.reduce(into: RetentionOutcome()) { total, syncID in
            total = total + enforceRetention(syncID: syncID, now: now, policy: policy)
        }
    }

    @discardableResult
    public func enforceRetention(
        now: Date = Date(),
        policy: RetentionPolicy = .standard
    ) -> RetentionOutcome {
        knownSyncIDs().reduce(into: RetentionOutcome()) { total, syncID in
            total = total + enforceRetention(syncID: syncID, now: now, policy: policy)
        }
    }

    /// Bring one sync's slice of the catalog back inside `policy`.
    ///
    /// Called from `BackupRunRecorder` after every run — the bound has to be
    /// maintained by the thing that causes the growth, not by a timer the user
    /// has to find. Cheap when there is nothing to do (indexed DELETEs that
    /// match no rows), and never on the main thread: see the recorder.
    ///
    /// Order matters. Thin first, THEN consider dropping run summaries, because
    /// "does this run still hold anything?" is only meaningful after the
    /// redundant rows are gone.
    @discardableResult
    public func enforceRetention(
        syncID: UUID,
        now: Date = Date(),
        policy: RetentionPolicy = .standard
    ) -> RetentionOutcome {
        guard !runs(syncID: syncID).isEmpty else { return RetentionOutcome() }

        var outcome = RetentionOutcome(syncsVisited: 1)

        // ONE LOCK HOLD PER PHASE, NOT ONE ACROSS THE WHOLE SWEEP.
        //
        // `lock` is this catalog's only mutex, so every other caller queues
        // behind it — including `runs(syncID:)` reached from the main actor,
        // which is how `BackupRunRecorder.finish` records a file-change sync.
        // Held for the whole sweep that is a multi-second main-thread stall:
        // sampled during one, 714 of 1421 main-thread frames sat in
        // `__psynch_mutexwait` under `runs(syncID:)` while this function stayed
        // in `thinSupersededLiveEntries` for the entire sample. The app
        // beachballs for as long as retention runs.
        //
        // The three deletes were ALREADY separate transactions, so nothing was
        // atomic across them and splitting the hold gives up no atomicity that
        // existed. What a naive split WOULD give up is the protected set:
        // `dense` computed once and reused goes stale the moment a run lands
        // mid-sweep, and a run missing from it has its live tree thinned. So
        // each phase re-reads the runs and re-derives `dense` under its own
        // hold — the same read-then-lock window the original had, entered three
        // times instead of once.

        /// The runs whose live tree must survive. CALL WITH `lock` HELD: every
        /// helper it uses assumes the caller holds it.
        func protectedSet(_ all: [BackupRunSummary]) -> (dense: [UUID], thinnable: Int) {
            // DENSE MEANS "NEWEST RUNS THAT ACTUALLY CARRY A LIVE TREE".
            //
            // Not newest by clock. A run that recorded no entry rows — a sync
            // that found nothing to do, or one that failed before listing — is
            // still a run summary with the newest `finished_at`, and 3 of the
            // 12 runs on the real catalog are exactly that. Protecting by
            // clock would pin an EMPTY run as a sync's only dense run and
            // leave the run that holds its actual 6,965-row tree eligible for
            // the vanished-sighting rule below. Measured: sync
            // 5907B6FD's newest run has zero entries and its predecessor holds
            // the entire tree.
            //
            // AN INDEX SEEK PER RUN, STOPPING EARLY. This used to be
            // `liveRowCount(runID:) > 0` over EVERY run of the sync — a full
            // COUNT(*) of each run's live rows (400,000 on a big tree), twice per
            // sync per sweep, for every sync after every recorded run, all under
            // `lock`. Sampled on a 33 GB beachballing Mac: 3,871 of 3,928 samples
            // of the lock holder sat in that count. The answer only needs the
            // newest `denseLiveRuns` tree-bearing runs plus whether a SECOND
            // one exists, so ask `hasLiveRows` (EXISTS, one seek) and stop as
            // soon as that is known. Same result as the full filter.
            let wanted = max(1, policy.denseLiveRuns)
            var treeBearing: [BackupRunSummary] = []
            for run in all where hasLiveRows(runID: run.runID) {
                treeBearing.append(run)
                if treeBearing.count >= wanted && treeBearing.count >= 2 { break }
            }
            let dense = treeBearing.isEmpty
                ? Array(all.prefix(wanted).map(\.runID))
                : Array(treeBearing.prefix(wanted).map(\.runID))
            return (dense, treeBearing.count > 1 ? 1 : 0)
        }

        // Phase 1 — superseded live entries.
        let liveRuns = runs(syncID: syncID)          // newest first; takes `lock` itself
        if !liveRuns.isEmpty {
            lock.lock()
            defer { lock.unlock() }
            let (dense, thinnable) = protectedSet(liveRuns)
            outcome.syncsWithThinnableHistory = thinnable
            store.withTransaction {
                outcome.liveEntriesThinned = thinSupersededLiveEntries(
                    syncID: syncID, protecting: dense)
            }
        }

        // Phase 2 — vanished sightings.
        //
        // Deliberately NOT exempting the sync's oldest run. The invariant
        // in the file header is that the oldest run SUMMARY is never
        // dropped — `compact`'s `dropLast()` is what guarantees that, and
        // `earliestRunAt` reads run summaries, not entry rows. Pinning the
        // oldest run's entries as well would hold a second complete tree
        // forever, doubling the one-tree-per-sync floor for exactly the
        // syncs that have the most history. On the measured machine that
        // is a 400,000-row tree per affected sync — the opposite of what
        // this policy exists to do.
        if policy.vanishedSightingAge > 0 {
            let vanishedRuns = runs(syncID: syncID)
            if !vanishedRuns.isEmpty {
                lock.lock()
                defer { lock.unlock() }
                let (dense, _) = protectedSet(vanishedRuns)
                // "VANISHED" HAS TO BE PROVEN, AND ONLY A FULL LISTING PROVES IT.
                //
                // A last sighting is only a sighting of something GONE if a run
                // that listed the whole destination finished after it and did
                // not see the path. A newer tree that was cut short — the entry
                // cap, the time budget, a tree carried across a run that moved
                // files — never reached most paths, so their sightings look
                // "last" without anything having vanished. Expiring those
                // erases the catalog's only record of files that are sitting
                // at the destination untouched, and Time Portal then cannot
                // show them at all. So the age cutoff is capped at the newest
                // full run, and a sync with no full run expires nothing.
                let ageCutoff = now.addingTimeInterval(-policy.vanishedSightingAge)
                if let newestFull = vanishedRuns.first(where: { $0.treeCoverage == .full }) {
                    store.withTransaction {
                        outcome.vanishedSightingsExpired = expireVanishedSightings(
                            syncID: syncID,
                            protecting: dense,
                            before: min(ageCutoff, newestFull.finishedAt))
                    }
                }
            }
        }

        // Phase 3 — directories.
        //
        // Directories are thinned against every NEWER run, not just the
        // newest. A `dirs` row is a bare (run, path) fact with no
        // timestamp, and `knownChildren` groups them by `path_hash` across
        // the whole sync, so ONE surviving row per path is all that is ever
        // read. Pairwise keeps the delete on the primary key (verified:
        // 20,091 rows in 1.1 s on the real catalog) — but pairwise against
        // the newest run ALONE leaves a directory that was deleted from the
        // tree accumulating one row per run forever, since the newest run
        // no longer names it. Walking every newer survivor collapses that
        // to the newest sighting per path, which is the same rule the entry
        // table already follows, and is what takes the measured catalog
        // from 91,615 directory rows to its 71,524-row floor.
        //
        // The nested walk is O(runs²) STATEMENTS, which is acceptable only
        // because both loops skip runs that hold no directory rows, and the
        // first pass is what makes almost every older run hold none.
        // Measured on the real catalog: 9 of 12 runs carry directory rows
        // before the pass and 4 after, so the walk is 36 primary-key
        // deletes once and then 6. `maximumRuns` caps the pathological end.
        let dirRuns = runs(syncID: syncID)
        if !dirRuns.isEmpty {
            lock.lock()
            defer { lock.unlock() }
            let (dense, _) = protectedSet(dirRuns)
            let dirBearing = dirRuns.filter { hasRows(table: "dirs", runID: $0.runID) }
            var thinned = 0
            store.withTransaction {
                for (index, run) in dirBearing.enumerated() where !dense.contains(run.runID) {
                    // `dirBearing` is newest-first, so everything before
                    // `index` is a strictly newer sighting of the same paths.
                    for survivor in dirBearing.prefix(index) {
                        thinned += thinSupersededDirs(runID: run.runID, survivorRunID: survivor.runID)
                    }
                }
            }
            outcome.directoriesThinned = thinned
        }

        // Age-based first, then the hard ceiling. Both go through `compact`,
        // which is the only thing allowed to remove a run summary.
        outcome.runsDropped = compact(
            syncID: syncID,
            olderThan: now.addingTimeInterval(-policy.runSummaryAge),
            minimumRuns: policy.minimumRuns)
        outcome.runsDropped += compact(
            syncID: syncID,
            olderThan: .distantFuture,
            minimumRuns: policy.maximumRuns)

        // Counted LAST and always, so the log line can state the floor the
        // policy is holding rather than only what it removed. A pass that
        // reports "kept 1,065,219, thinned 0" is a measurement; a pass that
        // reports nothing is what let a policy that never fired ship as
        // working.
        lock.lock()
        outcome.liveEntriesRemaining = liveRowCount(syncID: syncID)
        lock.unlock()

        return outcome
    }

    /// Live entry rows recorded by one run. Caller must already hold `lock`.
    private func liveRowCount(runID: UUID) -> Int {
        var stmt: OpaquePointer?
        guard store.prepare("SELECT COUNT(*) FROM entries WHERE run_id = ? AND kind = 'live'", &stmt) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bindUUIDKey(stmt, 1, runID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// "Does this run hold a live tree at all?" — an index SEEK rather than
    /// the full index scan a COUNT(*) over a 400,000-row run costs, because
    /// `latestRunCarryingLiveTree` may ask it once per run of a sync.
    /// Caller must already hold `lock`.
    private func hasLiveRows(runID: UUID) -> Bool {
        var stmt: OpaquePointer?
        guard store.prepare("SELECT EXISTS(SELECT 1 FROM entries WHERE run_id = ? AND kind = 'live')", &stmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindUUIDKey(stmt, 1, runID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
        return sqlite3_column_int64(stmt, 0) != 0
    }

    /// Live entry rows held for one sync. Caller must already hold `lock`.
    private func liveRowCount(syncID: UUID) -> Int {
        var stmt: OpaquePointer?
        guard store.prepare("SELECT COUNT(*) FROM entries WHERE sync_id = ? AND kind = 'live'", &stmt) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bindUUIDKey(stmt, 1, syncID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Delete `.live` rows that are the LAST sighting of a path that has since
    /// vanished from the tree, once that sighting is older than `before`.
    ///
    /// This is the rule that bounds the catalog over YEARS rather than over
    /// runs. Supersession thinning collapses the run axis — a sync costs one
    /// live tree however often it runs — but it keeps every last sighting
    /// forever, so a tree with churn grows without limit in the one direction
    /// nothing else bounds. See `RetentionPolicy.standard`.
    ///
    /// FOUR THINGS IT MUST NEVER TOUCH, and each is a term in the WHERE clause
    /// rather than a convention:
    ///
    ///   1. `kind = 'live'` — a `.versioned` row is the `.prunedByRetention`
    ///      tombstone and is deleted by nothing in this file, at any age.
    ///   2. `run_id NOT IN (protected)` — the dense runs, so the CURRENT tree
    ///      is never aged out however old its last enumeration is. Note what
    ///      is NOT in that set: the sync's oldest run. `earliestRunAt` reads
    ///      run SUMMARIES, and `compact` already refuses to drop the oldest
    ///      one at any age, so the "history only goes back to X" line stays
    ///      truthful without pinning a second complete tree forever.
    ///   3. Paths with a `.versioned` row anywhere in the sync. The resolver's
    ///      rule 1 pairs the displaced version with the question "was this
    ///      seen live at or after the displacing run?", and deleting half of
    ///      that evidence to save a row would be a bad trade — measured, it is
    ///      39 rows out of 1,110,159.
    ///   4. Anything a NEWER live sighting exists for. Those are handled by
    ///      `thinSupersededLiveEntries` and are not last sightings at all;
    ///      excluding them here keeps this rule strictly about vanished paths,
    ///      so the two counts in the log stay independently meaningful.
    ///
    /// Caller must already hold `lock`.
    @discardableResult
    private func expireVanishedSightings(
        syncID: UUID, protecting protectedRunIDs: [UUID], before cutoff: Date
    ) -> Int {
        guard !protectedRunIDs.isEmpty else { return 0 }
        let placeholders = protectedRunIDs.map { _ in "?" }.joined(separator: ", ")

        var stmt: OpaquePointer?
        guard store.prepare("""
            DELETE FROM entries
             WHERE sync_id = ?
               AND kind = 'live'
               AND captured_at < ?
               AND run_id NOT IN (\(placeholders))
               AND NOT EXISTS (SELECT 1 FROM entries newer
                                WHERE newer.sync_id     = entries.sync_id
                                  AND newer.path_hash   = entries.path_hash
                                  AND newer.kind        = 'live'
                                  AND newer.captured_at > entries.captured_at)
               AND NOT EXISTS (SELECT 1 FROM entries version
                                WHERE version.sync_id   = entries.sync_id
                                  AND version.path_hash = entries.path_hash
                                  AND version.kind      = 'versioned')
            """, &stmt) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }

        bindUUIDKey(stmt, 1, syncID)
        sqlite3_bind_double(stmt, 2, cutoff.timeIntervalSince1970)
        for (offset, runID) in protectedRunIDs.enumerated() {
            bindUUIDKey(stmt, Int32(offset + 3), runID)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { return 0 }
        return store.changes
    }

    /// Delete `.live` entry rows that a NEWER live sighting of the same path
    /// has already superseded, outside the protected runs.
    ///
    /// The surviving set is "every path's newest live sighting, plus everything
    /// in the newest run" — see `RetentionPolicy.standard` for why that is
    /// answer-preserving for the resolver. `.versioned` rows are excluded by
    /// the `kind = 'live'` term and are never touched by anything in this file.
    ///
    /// The correlated EXISTS rides `idx_entries_path (sync_id, path_hash, kind,
    /// captured_at)` as a covering index on both sides — verified with EXPLAIN
    /// QUERY PLAN against the 864,640-row catalog.
    ///
    /// Ties (two runs with identical `captured_at`) keep BOTH rows: `>` rather
    /// than `>=`. Wasting a row is the recoverable direction.
    ///
    /// Caller must already hold `lock`.
    @discardableResult
    private func thinSupersededLiveEntries(syncID: UUID, protecting protectedRunIDs: [UUID]) -> Int {
        // An empty protected set would be a bug (a sync always has a newest
        // run), and `NOT IN ()` is a syntax error, so refuse rather than
        // silently thin the tree the whole app reads.
        guard !protectedRunIDs.isEmpty else { return 0 }
        let placeholders = protectedRunIDs.map { _ in "?" }.joined(separator: ", ")

        var stmt: OpaquePointer?
        guard store.prepare("""
            DELETE FROM entries
             WHERE sync_id = ?
               AND kind = 'live'
               AND run_id NOT IN (\(placeholders))
               AND EXISTS (SELECT 1 FROM entries newer
                            WHERE newer.sync_id     = entries.sync_id
                              AND newer.path_hash   = entries.path_hash
                              AND newer.kind        = 'live'
                              AND newer.captured_at > entries.captured_at)
            """, &stmt) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }

        bindUUIDKey(stmt, 1, syncID)
        for (offset, runID) in protectedRunIDs.enumerated() {
            bindUUIDKey(stmt, Int32(offset + 2), runID)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { return 0 }
        return store.changes
    }

    /// Delete `dirs` rows of `runID` whose path is also recorded by
    /// `survivorRunID`. Caller must already hold `lock`.
    @discardableResult
    private func thinSupersededDirs(runID: UUID, survivorRunID: UUID) -> Int {
        guard runID != survivorRunID else { return 0 }
        var stmt: OpaquePointer?
        guard store.prepare("""
            DELETE FROM dirs
             WHERE run_id = ?
               AND EXISTS (SELECT 1 FROM dirs survivor
                            WHERE survivor.run_id    = ?
                              AND survivor.kind      = dirs.kind
                              AND survivor.path_hash = dirs.path_hash)
            """, &stmt) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        bindUUIDKey(stmt, 1, runID)
        bindUUIDKey(stmt, 2, survivorRunID)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return 0 }
        return store.changes
    }

    /// Drop run summary rows older than `date`, keeping at least `minimumRuns`
    /// of the newest regardless of age.
    ///
    /// A run is droppable ONLY when it holds no entry and no directory rows —
    /// which, after `enforceRetention` has thinned it, means the run recorded
    /// nothing that is not also recorded elsewhere. That single condition
    /// replaces the old `soleRecordCount` heuristic, and it is strictly
    /// stronger in the two ways that matter:
    ///
    ///   * The old test asked whether ANY other run had a row for the same
    ///     path. A `.versioned` row for `notes.txt` displaced on June 1 and a
    ///     `.live` row for `notes.txt` seen on June 8 are not the same content,
    ///     but they satisfied that test — so the June 1 version could be
    ///     deleted, and `earliestVersionAfter` would then hand a restore of
    ///     "as of May 30" the CURRENT bytes. Silently restoring the wrong
    ///     content is the failure this whole subsystem exists to prevent.
    ///   * A run summary carries the tree roots that `contentFs` is recomputed
    ///     from, so dropping one while its entries survive would orphan them.
    ///
    /// The OLDEST run of a sync is never dropped, at any age, so
    /// `UnifiedRecoveryIndex.earliestRunAt` — the "history only goes back to
    /// X" line — keeps telling the truth.
    ///
    /// Returns the number of runs actually dropped.
    @discardableResult
    public func compact(syncID: UUID, olderThan date: Date, minimumRuns: Int) -> Int {
        let all = runs(syncID: syncID)
        guard all.count > max(0, minimumRuns) else { return 0 }

        lock.lock()
        defer { lock.unlock() }

        // `runs` is newest-first. Everything past `minimumRuns` is a candidate;
        // `dropLast()` protects the oldest run. Oldest-first so a long backlog
        // is worked through from the end that matters least.
        let candidates = all.dropFirst(max(0, minimumRuns))
            .dropLast()
            .filter { $0.finishedAt < date }
            .sorted { $0.finishedAt < $1.finishedAt }

        var dropped = 0
        for candidate in candidates {
            guard rowCount(table: "entries", runID: candidate.runID) == 0,
                  rowCount(table: "dirs", runID: candidate.runID) == 0 else { continue }
            store.withTransaction {
                _ = execKeys("DELETE FROM runs WHERE run_id = ?", uuids: [candidate.runID])
            }
            dropped += 1
        }
        if dropped > 0 { invalidateRunRoots() }
        return dropped
    }

    /// Caller must already hold `lock`. `table` is never caller-supplied.
    /// "Does this run hold any row of `table`?" — one index seek, not a COUNT.
    /// Fails open (true) like `rowCount`'s `Int.max`. Caller holds `lock`.
    private func hasRows(table: String, runID: UUID) -> Bool {
        var stmt: OpaquePointer?
        guard store.prepare("SELECT EXISTS(SELECT 1 FROM \(table) WHERE run_id = ?)", &stmt) == SQLITE_OK else { return true }
        defer { sqlite3_finalize(stmt) }
        bindUUIDKey(stmt, 1, runID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return true }
        return sqlite3_column_int64(stmt, 0) != 0
    }

    private func rowCount(table: String, runID: UUID) -> Int {
        var stmt: OpaquePointer?
        guard store.prepare("SELECT COUNT(*) FROM \(table) WHERE run_id = ?", &stmt) == SQLITE_OK else { return Int.max }
        defer { sqlite3_finalize(stmt) }
        bindUUIDKey(stmt, 1, runID)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return Int.max }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // MARK: Maintenance — key column migration

    /// What one call to `migrateKeyColumnsToBlobIfNeeded` did.
    public nonisolated struct KeyMigrationOutcome: Sendable, Hashable {
        /// True when the file was already in the BLOB shape and nothing ran.
        public var alreadyMigrated: Bool = false
        /// True when this call finished the job, staging tables swapped in.
        public var completed: Bool = false
        public var runsCopied: Int = 0
        public var entriesCopied: Int = 0
        public var dirsCopied: Int = 0
        /// Set when the migration declined to start or could not finish.
        public var refusal: String? = nil

        public var summary: String {
            if alreadyMigrated { return "key columns already stored as blobs" }
            if let refusal { return "not migrated — \(refusal)" }
            let copied = "\(runsCopied) runs, \(entriesCopied) entries, \(dirsCopied) dirs"
            return completed
                ? "key columns converted to blobs (\(copied))"
                : "key column conversion in progress (\(copied) this pass)"
        }
    }

    /// Convert an old catalog's text key columns to 16-byte BLOBs, in place.
    ///
    /// WHY IT IS A COPY AND NOT AN UPDATE. Rewriting the columns of the live
    /// tables would leave the database in a state no query can read: half the
    /// rows keyed by text, half by blob, and every lookup silently returning
    /// the half that matches whatever it happened to bind. "Silently returns
    /// less than the truth" is the exact failure this subsystem exists to
    /// eliminate, so the conversion never touches the tables anything is
    /// reading. It fills `*_blob` staging tables, and ONE transaction at the
    /// end drops, renames and re-indexes. A reader either sees the whole old
    /// shape or the whole new one.
    ///
    /// RESUMABILITY. The chunk loop commits every `chunkSize` rows and records
    /// the last rowid it copied in `meta`, so a quit, crash or cancellation
    /// costs one chunk, not the pass. Restarting is free: the staging tables
    /// survive, the cursor points at the last committed row, and the copy is
    /// `INSERT OR REPLACE` on the source rowid, so re-copying a row is a
    /// no-op rather than a duplicate.
    ///
    /// WHAT THE SWAP RECONCILES. The catalog stays fully writable while the
    /// chunks run — runs are recorded, retention thins, `markPruned` re-seals
    /// — so the source can gain, lose and rewrite rows behind the cursor. The
    /// swap transaction therefore, before it renames anything, drops every
    /// staged row the source no longer agrees with and re-copies every source
    /// row that is not staged. Agreement is rowid AND payload, never the
    /// cursor and never the rowid alone: `record`'s delete-then-reinsert hands
    /// new rows the rowids it just freed, so "past the high-water mark" misses
    /// them and "same rowid" would match the wrong row. Both passes run under
    /// `lock` inside the swap transaction, so nothing can slip in behind them.
    ///
    /// DISK. Staging is a plain table with no indexes, measured at ~43% of the
    /// source's footprint, and the source is not freed until the swap — so the
    /// peak is roughly 1.5x the file. It refuses below that rather than
    /// filling the disk, exactly as `reclaimSpace` does.
    ///
    /// NEVER ON THE MAIN THREAD: it is minutes of I/O on a gigabyte-scale
    /// file. `BackupRunRecorder` drives it from its detached utility task.
    @discardableResult
    public func migrateKeyColumnsToBlobIfNeeded(
        chunkSize: Int = 20_000,
        budget: TimeInterval = .infinity
    ) -> KeyMigrationOutcome {
        migrationLock.lock()
        if migrationInFlight { migrationLock.unlock(); return KeyMigrationOutcome(refusal: "already running") }
        migrationInFlight = true
        migrationLock.unlock()
        defer {
            migrationLock.lock()
            migrationInFlight = false
            migrationLock.unlock()
        }

        lock.lock()
        let needed = keyEncoding == .hexText
        lock.unlock()
        guard needed else { return KeyMigrationOutcome(alreadyMigrated: true) }

        var outcome = KeyMigrationOutcome()
        let deadline = budget.isFinite ? Date().addingTimeInterval(budget) : Date.distantFuture

        lock.lock()
        let roomy = hasRoomForKeyMigration()
        if roomy { _ = execRaw(Self.migrationStagingSchema) }
        lock.unlock()
        guard roomy else {
            outcome.refusal = "not enough free space to stage the conversion"
            return outcome
        }

        for table in Self.migrationTables {
            var copied = 0
            while true {
                if Date() >= deadline {
                    outcome.refusal = "time budget exhausted; will resume"
                    recordCopied(table, into: &outcome, copied)
                    return outcome
                }
                lock.lock()
                guard keyEncoding == .hexText else { lock.unlock(); break }
                var chunk = 0
                store.withTransaction {
                    chunk = copyMigrationChunk(table, limit: chunkSize)
                }
                lock.unlock()
                copied += chunk
                if chunk < chunkSize { break }
            }
            recordCopied(table, into: &outcome, copied)
        }

        lock.lock()
        defer { lock.unlock() }
        guard keyEncoding == .hexText else {
            outcome.alreadyMigrated = true
            return outcome
        }

        // Explicit transaction control rather than `store.withTransaction`,
        // which always COMMITs: a DDL swap that fails half way through must
        // ROLL BACK, not be committed in pieces.
        var swapped = false
        if execRaw("BEGIN IMMEDIATE") {
            swapped = performKeyMigrationSwap()
            _ = execRaw(swapped ? "COMMIT" : "ROLLBACK")
        }

        if swapped {
            keyEncoding = .blob
            invalidateRunRoots()
            outcome.completed = true
        } else {
            outcome.refusal = "swap transaction did not complete; will retry"
        }
        return outcome
    }

    /// The reconcile-and-rename half. Caller holds `lock` AND an open
    /// transaction; returns false to have that transaction rolled back.
    private func performKeyMigrationSwap() -> Bool {
        for table in Self.migrationTables {
            // Drop every staged row the source no longer agrees with, then
            // re-copy every source row that is not staged. Together those two
            // make staging equal to the source whatever happened behind the
            // cursor — rows added, rows deleted, rows re-sealed in place by
            // `markPruned`.
            guard execRaw("""
                DELETE FROM \(table.staging)
                 WHERE NOT EXISTS (SELECT 1 FROM \(table.source) s
                                    WHERE s.rowid = \(table.staging).rowid
                                      AND s.payload = \(table.staging).payload)
                """) else { return false }
            _ = copyMigrationStragglers(table)
        }

        for table in Self.migrationTables {
            guard execRaw("DROP TABLE \(table.source)"),
                  execRaw("ALTER TABLE \(table.staging) RENAME TO \(table.source)") else { return false }
        }
        // Built AFTER the rows are in place: one bulk sort beats 1.2M
        // incremental B-tree inserts, and it is why the staging tables carry
        // no indexes of their own.
        guard execRaw(Self.schema),
              writeMeta(Self.keyEncodingMetaKey, KeyEncoding.blob.rawValue) else { return false }

        for table in Self.migrationTables { _ = deleteMeta(table.cursorKey) }
        return true
    }

    private func recordCopied(_ table: MigrationTable, into outcome: inout KeyMigrationOutcome, _ n: Int) {
        switch table.source {
        case "runs": outcome.runsCopied += n
        case "entries": outcome.entriesCopied += n
        default: outcome.dirsCopied += n
        }
    }

    /// A column's role in the conversion.
    private enum MigrationColumn: Sendable {
        /// 36-character UUID text -> its own 16 bytes.
        case uuidKey
        /// 64-character SHA-256 hex -> its first 16 bytes. Truncating the hex
        /// IS re-hashing and taking the prefix, so no payload has to be
        /// decrypted to migrate a row.
        case pathKey
        /// As `pathKey`, but the live sentinel ('') becomes NULL.
        case snapshotKey
        /// Copied bytes-for-bytes with its storage class intact.
        case passthrough
    }

    private struct MigrationTable: Sendable {
        let source: String
        let staging: String
        let columns: [String]
        let roles: [MigrationColumn]
        var columnList: String { columns.joined(separator: ", ") }
        var placeholders: String { columns.map { _ in "?" }.joined(separator: ", ") }
        var cursorKey: String { "catalog_blob_migration_cursor_\(source)" }
    }

    private static let migrationTables: [MigrationTable] = [
        MigrationTable(
            source: "runs", staging: "runs_blob",
            columns: ["run_id", "sync_id", "started_at", "finished_at", "payload"],
            roles: [.uuidKey, .uuidKey, .passthrough, .passthrough, .passthrough]),
        MigrationTable(
            source: "entries", staging: "entries_blob",
            columns: ["run_id", "sync_id", "kind", "path_hash", "parent_hash",
                      "snapshot_hash", "captured_at", "pruned_at", "payload"],
            roles: [.uuidKey, .uuidKey, .passthrough, .pathKey, .pathKey,
                    .snapshotKey, .passthrough, .passthrough, .passthrough]),
        MigrationTable(
            source: "dirs", staging: "dirs_blob",
            columns: ["run_id", "sync_id", "kind", "path_hash", "parent_hash", "payload"],
            roles: [.uuidKey, .uuidKey, .passthrough, .pathKey, .pathKey, .passthrough])
    ]

    /// Staging tables carry the PRIMARY KEY (it is the uniqueness the copy
    /// relies on) and nothing else; the real indexes are built once at the
    /// swap. Rowids are copied from the source so the swap can reconcile by
    /// rowid without a second key comparison.
    private static let migrationStagingSchema = """
    CREATE TABLE IF NOT EXISTS runs_blob (
        run_id      BLOB PRIMARY KEY,
        sync_id     BLOB NOT NULL,
        started_at  REAL NOT NULL,
        finished_at REAL NOT NULL,
        payload     BLOB NOT NULL
    );
    CREATE TABLE IF NOT EXISTS entries_blob (
        run_id        BLOB NOT NULL,
        sync_id       BLOB NOT NULL,
        kind          TEXT NOT NULL,
        path_hash     BLOB NOT NULL,
        parent_hash   BLOB NOT NULL,
        snapshot_hash BLOB,
        captured_at   REAL NOT NULL,
        pruned_at     REAL NOT NULL DEFAULT 0,
        payload       BLOB NOT NULL,
        PRIMARY KEY (run_id, kind, path_hash)
    );
    CREATE TABLE IF NOT EXISTS dirs_blob (
        run_id      BLOB NOT NULL,
        sync_id     BLOB NOT NULL,
        kind        TEXT NOT NULL,
        path_hash   BLOB NOT NULL,
        parent_hash BLOB NOT NULL,
        payload     BLOB NOT NULL,
        PRIMARY KEY (run_id, kind, path_hash)
    );
    """

    /// Copy the next `limit` source rows past the persisted cursor.
    /// Returns how many were copied. Caller holds `lock` and a transaction.
    private func copyMigrationChunk(_ table: MigrationTable, limit: Int) -> Int {
        let cursor = Int64(metaString(table.cursorKey).flatMap { Int($0) } ?? -1)
        var select: OpaquePointer?
        guard store.prepare("""
            SELECT rowid, \(table.columnList) FROM \(table.source)
             WHERE rowid > ? ORDER BY rowid LIMIT ?
            """, &select) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(select) }
        sqlite3_bind_int64(select, 1, cursor)
        sqlite3_bind_int64(select, 2, Int64(limit))

        let copied = copyMigrationRows(table, from: select)
        if copied.rows > 0 { writeMeta(table.cursorKey, String(copied.lastRowid)) }
        return copied.rows
    }

    /// Copy every source row that has no staging counterpart. The tail of the
    /// migration, and the only pass that is not cursor-bounded.
    ///
    /// "Counterpart" is rowid AND payload, never rowid alone. `record` deletes
    /// a run's rows and reinserts them in one transaction, and SQLite hands
    /// the reinserted rows the rowids the delete just freed — so a staged row
    /// can find a source row at its rowid that is a DIFFERENT row. The payload
    /// settles it: every seal draws a fresh AES-GCM nonce, so no two rows in
    /// the catalog have ever shared one.
    ///
    /// Caller holds `lock` and a transaction.
    @discardableResult
    private func copyMigrationStragglers(_ table: MigrationTable) -> Int {
        var select: OpaquePointer?
        guard store.prepare("""
            SELECT s.rowid, \(table.columns.map { "s.\($0)" }.joined(separator: ", "))
              FROM \(table.source) s
             WHERE NOT EXISTS (SELECT 1 FROM \(table.staging) d
                                WHERE d.rowid = s.rowid AND d.payload = s.payload)
            """, &select) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(select) }
        return copyMigrationRows(table, from: select).rows
    }

    /// Step `select` — which must yield `rowid` then `table.columns` — and
    /// write each row into the staging table with its keys converted.
    private func copyMigrationRows(
        _ table: MigrationTable, from select: OpaquePointer?
    ) -> (rows: Int, lastRowid: Int64) {
        var insert: OpaquePointer?
        guard store.prepare("""
            INSERT OR REPLACE INTO \(table.staging)(rowid, \(table.columnList))
            VALUES (?, \(table.placeholders))
            """, &insert) == SQLITE_OK else { return (0, -1) }
        defer { sqlite3_finalize(insert) }

        var rows = 0
        var lastRowid: Int64 = -1
        while sqlite3_step(select) == SQLITE_ROW {
            let rowid = sqlite3_column_int64(select, 0)
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            sqlite3_bind_int64(insert, 1, rowid)

            var ok = true
            for (offset, role) in table.roles.enumerated() {
                let from = Int32(offset + 1)      // column 0 is the rowid
                let to = Int32(offset + 2)        // parameter 1 is the rowid
                switch role {
                case .passthrough:
                    sqlite3_bind_value(insert, to, sqlite3_column_value(select, from))
                case .uuidKey:
                    guard let id = readUUID(select, column: from) else { ok = false; break }
                    bindBlob(insert, to, Self.uuidKeyData(id))
                case .pathKey:
                    guard let key = migrationDigestKey(select, column: from) else { ok = false; break }
                    bindBlob(insert, to, key)
                case .snapshotKey:
                    if let key = migrationDigestKey(select, column: from) {
                        bindBlob(insert, to, key)
                    } else {
                        sqlite3_bind_null(insert, to)
                    }
                }
                if !ok { break }
            }
            // A row whose keys will not convert is left in the source table
            // and skipped here, so the swap's straggler pass finds it again
            // rather than the migration losing it silently.
            guard ok, sqlite3_step(insert) == SQLITE_DONE else { continue }
            rows += 1
            lastRowid = rowid
        }
        return (rows, lastRowid)
    }

    /// The 16-byte key for a legacy digest column, or nil for the live
    /// sentinel and for anything that is not a digest.
    private func migrationDigestKey(_ stmt: OpaquePointer?, column: Int32) -> Data? {
        if sqlite3_column_type(stmt, column) == SQLITE_BLOB {
            guard let data = blobData(stmt, column: column) else { return nil }
            return data.count >= Self.pathDigestBytes ? data.prefix(Self.pathDigestBytes) : nil
        }
        guard let text = sqlite3_column_text(stmt, column) else { return nil }
        return Self.digestKey(fromLegacyHex: String(cString: text))
    }

    /// Truncating the hex of a SHA-256 is exactly hashing and truncating the
    /// digest, which is what lets the migration rewrite key columns without
    /// decrypting a single path.
    static func digestKey(fromLegacyHex hex: String) -> Data? {
        let wanted = pathDigestBytes * 2
        guard hex.count >= wanted else { return nil }
        var out = Data(capacity: pathDigestBytes)
        var high: UInt8?
        for character in hex.prefix(wanted) {
            guard let value = character.hexDigitValue else { return nil }
            if let stored = high {
                out.append(stored << 4 | UInt8(value))
                high = nil
            } else {
                high = UInt8(value)
            }
        }
        return out.count == pathDigestBytes ? out : nil
    }

    /// Caller must already hold `lock`. Same shape as `hasRoomForFullVacuum`,
    /// and `attributesOfFileSystem` for the same tvOS reason.
    private func hasRoomForKeyMigration() -> Bool {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: store.url.path))?[.size]
                as? NSNumber else { return false }
        let directory = store.url.deletingLastPathComponent().path
        guard let free = (try? FileManager.default.attributesOfFileSystem(forPath: directory))?[.systemFreeSize]
                as? NSNumber else { return false }
        return free.int64Value > size.int64Value
    }

    // MARK: Maintenance — space

    /// Hand the freed pages back to the filesystem.
    ///
    /// SQLite does not shrink on DELETE: the pages go on the freelist and the
    /// file stays exactly as large as it ever was. The 1.5 GB catalog that
    /// prompted this work would have stayed 1.5 GB through any amount of
    /// compaction without this step. Three separate mechanisms are needed:
    ///
    ///   1. `wal_checkpoint(TRUNCATE)` — collapse the write-ahead log. Observed
    ///      at 114 MB on the real catalog, and it is pure duplicate of pages
    ///      already in the main file.
    ///   2. `PRAGMA incremental_vacuum` — return freelist pages to the OS a
    ///      few at a time, no full-file rewrite, no lock held for minutes.
    ///      Requires `auto_vacuum = INCREMENTAL`.
    ///   3. Exactly once per database: the conversion to
    ///      `auto_vacuum = INCREMENTAL`, which SQLite only allows via a full
    ///      VACUUM. Every catalog written before this change has
    ///      `auto_vacuum = 0` (verified on the real file), so this path is the
    ///      one that actually runs first, on 1.5 GB.
    ///
    /// A full VACUUM rewrites the database into a temporary copy, so it needs
    /// free space of roughly the database's own size and it holds the write
    /// lock throughout — measured at 13 s for 1.5 GB on the author's Mac,
    /// which is tolerable exactly once and only off the main thread. It is
    /// guarded by a free-space check, it runs at most once at a time
    /// (`reclaimInFlight`), and callers reach it only from
    /// `BackupRunRecorder`'s detached utility task.
    ///
    /// The WAL round-trip is deliberate: SQLite historically refuses some
    /// VACUUM-time page-layout changes on a WAL database, so the conversion
    /// drops to a rollback journal and restores WAL afterwards. If the journal
    /// mode will not switch — another connection is reading — the conversion is
    /// abandoned and a plain VACUUM is run instead, which still reclaims the
    /// space even though it leaves `auto_vacuum` alone.
    ///
    /// Returns true when it changed anything on disk.
    @discardableResult
    public func reclaimSpace(allowFullVacuum: Bool = true) -> Bool {
        reclaimLock.lock()
        if reclaimInFlight { reclaimLock.unlock(); return false }
        reclaimInFlight = true
        reclaimLock.unlock()
        defer {
            reclaimLock.lock()
            reclaimInFlight = false
            reclaimLock.unlock()
        }

        lock.lock()
        defer { lock.unlock() }

        store.checkpoint()

        let mode = scalarCount("PRAGMA auto_vacuum")
        if mode == 0 {
            guard allowFullVacuum, hasRoomForFullVacuum() else { return false }
            let switched = execRaw("PRAGMA journal_mode=DELETE")
            if switched { _ = execRaw("PRAGMA auto_vacuum=INCREMENTAL") }
            let vacuumed = execRaw("VACUUM")
            if switched { _ = execRaw("PRAGMA journal_mode=WAL") }
            store.checkpoint()
            return vacuumed
        }

        let reclaimed = execRaw("PRAGMA incremental_vacuum")
        store.checkpoint()
        return reclaimed
    }

    /// A full VACUUM writes a second copy of the database before swapping it
    /// in. Refusing on a full disk is much better than filling it: the catalog
    /// is a cache, and there is no version of "out of space" that is worth
    /// paying to shrink it.
    ///
    /// Caller must already hold `lock`.
    /// `attributesOfFileSystem` rather than
    /// `.volumeAvailableCapacityForImportantUsageKey`, which does not exist on
    /// tvOS — and this file compiles into the TV target.
    private func hasRoomForFullVacuum() -> Bool {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: store.url.path))?[.size]
                as? NSNumber else { return false }
        let directory = store.url.deletingLastPathComponent().path
        guard let free = (try? FileManager.default.attributesOfFileSystem(forPath: directory))?[.systemFreeSize]
                as? NSNumber else { return false }
        // 1.25x rather than 1.0x: the copy, plus the journal, plus headroom for
        // whatever else the machine is doing while it runs.
        return free.int64Value > Int64(Double(size.int64Value) * 1.25)
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        store.close()
    }

    // MARK: SQLite helpers

    /// A statement whose only parameters are UUID key columns.
    /// Caller must already hold `lock`.
    private func execKeys(_ sql: String, uuids: [UUID]) -> Bool {
        var stmt: OpaquePointer?
        guard store.prepare(sql, &stmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in uuids.enumerated() {
            bindUUIDKey(stmt, Int32(index + 1), value)
        }
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func scalarCount(_ sql: String) -> Int {
        var stmt: OpaquePointer?
        guard store.prepare(sql, &stmt) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func blobData(_ stmt: OpaquePointer?, column: Int32) -> Data? {
        guard let ptr = sqlite3_column_blob(stmt, column) else { return nil }
        let n = Int(sqlite3_column_bytes(stmt, column))
        guard n > 0 else { return nil }
        return Data(bytes: ptr, count: n)
    }

    /// `sqlite3_exec` with the result discarded, for statements that return no
    /// rows we care about (PRAGMAs, VACUUM). Caller must already hold `lock`.
    @discardableResult
    private func execRaw(_ sql: String) -> Bool {
        store.exec(sql) == SQLITE_OK
    }

    /// Decode one entry row selected with `Self.entryColumns`, in that order:
    /// run_id, sync_id, kind, captured_at, payload.
    ///
    /// Caller must already hold `lock` (the format-2 branch may consult the
    /// run-root cache, which is lock-guarded).
    private func decodeEntry(_ stmt: OpaquePointer?) -> CatalogVersion? {
        guard let runID = readUUID(stmt, column: 0),
              let syncID = readUUID(stmt, column: 1),
              let kindText = sqlite3_column_text(stmt, 2),
              let kind = CatalogVersion.Kind(rawValue: String(cString: kindText)),
              let blob = blobData(stmt, column: 4),
              let plain = store.decrypt(blob),
              let marker = plain.first else { return nil }

        // FORMAT 1 — a whole `CatalogVersion` in the payload. Decoded exactly as
        // it always was, from its own bytes: the clear columns agree with it,
        // but the payload is the one that shipped and it stays authoritative.
        guard marker == Self.entryPayloadV2Marker else {
            return try? decoder.decode(CatalogVersion.self, from: plain)
        }

        // FORMAT 2 — see "ENTRY PAYLOAD FORMAT".
        guard let compact = try? decoder.decode(EntryPayloadV2.self, from: plain.dropFirst()) else {
            return nil
        }
        let capturedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))

        // A missing run summary should be impossible: `compact` refuses to drop
        // a run that still has entry rows, and `record` writes both in one
        // transaction. If the database is damaged anyway, report the entry as
        // KNOWN BUT UNRECOVERABLE rather than inventing a restore location or
        // dropping the row — the resolver renders that as `.prunedUnavailable`,
        // which is the honest answer, and silence is the one answer that is not.
        guard let root = runRoot(runID: runID, kind: kind) else {
            return CatalogVersion(
                runID: runID, syncID: syncID, kind: kind, path: compact.p,
                size: compact.s, modTime: Date(timeIntervalSince1970: compact.m),
                hash: compact.h, hashKind: compact.k,
                presence: .missingUnexpectedly, contentFs: "", capturedAt: capturedAt)
        }

        return CatalogVersion(
            runID: runID, syncID: syncID, kind: kind, path: compact.p,
            size: compact.s, modTime: Date(timeIntervalSince1970: compact.m),
            hash: compact.h, hashKind: compact.k,
            presence: Self.presence(fromCode: compact.r),
            contentFs: BackupFs.appending(root, compact.p),
            capturedAt: capturedAt)
    }

    /// Just the cleartext path out of a sealed entry payload, in either format.
    /// Skips the run-root lookup and the `CatalogVersion` construction, for
    /// `knownChildren` — which is the hottest read in Time Portal and wants
    /// nothing else.
    private func decodeEntryPath(payload blob: Data) -> String? {
        guard let plain = store.decrypt(blob), let marker = plain.first else { return nil }
        guard marker == Self.entryPayloadV2Marker else {
            return (try? decoder.decode(CatalogVersion.self, from: plain))?.path
        }
        return (try? decoder.decode(EntryPayloadV2.self, from: plain.dropFirst()))?.p
    }
}

public nonisolated enum BackupCatalogError: LocalizedError {
    case notImplemented
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .notImplemented: return "Backup catalog is not implemented yet."
        case .unavailable(let why): return "Backup catalog unavailable: \(why)"
        }
    }
}
