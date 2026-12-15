//
//  PhotosBackupSQLiteStore.swift
//  EnterSpace
//
//  SQLite-backed entry store for the photos backup database. Replaces the
//  in-memory Dictionary + Set that previously pinned ~80–120 MB for a
//  million-photo library. Membership checks are O(log n) prepared-statement
//  queries; only the SQLite page cache stays resident.
//

import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

actor PhotosBackupSQLiteStore {
    /// On-disk SQLite filename used at the destination (replaces `.pbson`).
    static let filename = ".pbsdb"
    /// Lock file co-located with the database file.
    static let lockFilename = ".pbsdb.lock"
    /// Schema version persisted in the `meta` table.
    ///
    /// 2 adds `asset_format` (which assets have been brought to the format-2
    /// backup layout) and `entry_device` (which device's library each entry
    /// was seen in — see `claimEntry`). Additive only: a pre-7.1 build opening a version-2
    /// database ignores the extra table, and this build creates it in a
    /// version-1 database — so devices on mixed versions can share one
    /// destination.
    static let schemaVersion = 2

    private let dbPath: URL
    private var db: OpaquePointer?

    // Prepared statements — kept across calls to avoid re-parsing per row.
    private var stmtHasIdentifier: OpaquePointer?
    private var stmtHasPath: OpaquePointer?
    private var stmtInsertEntry: OpaquePointer?
    private var stmtInsertPathAlias: OpaquePointer?
    private var stmtCount: OpaquePointer?

    init(at path: URL) throws {
        self.dbPath = path
        // open/migrate/prepare run synchronously here; they touch only
        // freshly-allocated state, no other actor isolation needed yet.
        try Self.openDatabase(at: path, into: &db)
        try Self.runMigrations(on: db)
        try Self.prepareStatements(on: db,
                                   hasIdentifier: &stmtHasIdentifier,
                                   hasPath: &stmtHasPath,
                                   insertEntry: &stmtInsertEntry,
                                   insertPathAlias: &stmtInsertPathAlias,
                                   count: &stmtCount)
    }

    deinit {
        for stmt in [stmtHasIdentifier, stmtHasPath, stmtInsertEntry, stmtInsertPathAlias, stmtCount] {
            if let stmt { sqlite3_finalize(stmt) }
        }
        if let db = db {
            sqlite3_close_v2(db)
        }
    }

    // MARK: - Open / migrate (nonisolated helpers — used from init)

    private static func openDatabase(at path: URL, into handle: inout OpaquePointer?) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path.path, &handle, flags, nil) == SQLITE_OK, handle != nil else {
            throw NSError(domain: "PhotosBackupSQLiteStore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to open SQLite database at \(path.path)"])
        }
        // WAL keeps writes fast and lets one writer + many readers coexist.
        // synchronous=NORMAL is the WAL-recommended balance: durable enough
        // (only loses last commit on power loss) at much higher throughput.
        sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA temp_store=MEMORY;", nil, nil, nil)
    }

    private static func runMigrations(on db: OpaquePointer?) throws {
        let createSQL = """
        CREATE TABLE IF NOT EXISTS entries (
            identifier TEXT PRIMARY KEY,
            path TEXT NOT NULL,
            file_size INTEGER NOT NULL,
            original_filename TEXT NOT NULL,
            media_type TEXT NOT NULL,
            exported_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_entries_path ON entries(path);
        CREATE TABLE IF NOT EXISTS path_alias (
            path TEXT PRIMARY KEY,
            identifier TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS dest_scan (
            path TEXT PRIMARY KEY,
            file_size INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS meta (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS asset_format (
            identifier TEXT PRIMARY KEY,
            signature TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS entry_device (
            identifier TEXT PRIMARY KEY,
            device_id TEXT NOT NULL
        );
        """
        guard sqlite3_exec(db, createSQL, nil, nil, nil) == SQLITE_OK else {
            let msg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
            throw NSError(domain: "PhotosBackupSQLiteStore", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Schema creation failed: \(msg)"])
        }
        let setVersion = "INSERT OR REPLACE INTO meta(key, value) VALUES ('schema_version', '\(Self.schemaVersion)');"
        sqlite3_exec(db, setVersion, nil, nil, nil)
    }

    private static func prepareStatements(on db: OpaquePointer?,
                                          hasIdentifier: inout OpaquePointer?,
                                          hasPath: inout OpaquePointer?,
                                          insertEntry: inout OpaquePointer?,
                                          insertPathAlias: inout OpaquePointer?,
                                          count: inout OpaquePointer?) throws {
        try compileStatement(on: db,
            "SELECT 1 FROM entries WHERE identifier = ? LIMIT 1", into: &hasIdentifier)
        try compileStatement(on: db,
            "SELECT 1 FROM path_alias WHERE path = ? LIMIT 1", into: &hasPath)
        try compileStatement(on: db, """
            INSERT OR REPLACE INTO entries
                (identifier, path, file_size, original_filename, media_type, exported_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """, into: &insertEntry)
        try compileStatement(on: db,
            "INSERT OR REPLACE INTO path_alias(path, identifier) VALUES (?, ?)", into: &insertPathAlias)
        try compileStatement(on: db,
            "SELECT COUNT(*) FROM entries", into: &count)
    }

    private static func compileStatement(on db: OpaquePointer?, _ sql: String,
                                         into out: inout OpaquePointer?) throws {
        guard sqlite3_prepare_v2(db, sql, -1, &out, nil) == SQLITE_OK else {
            let msg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
            throw NSError(domain: "PhotosBackupSQLiteStore", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "prepare failed: \(msg)"])
        }
    }

    private func lastError() -> String {
        guard let db = db, let cstr = sqlite3_errmsg(db) else { return "unknown" }
        return String(cString: cstr)
    }

    // MARK: - Queries

    func hasIdentifier(_ identifier: String) -> Bool {
        guard let stmt = stmtHasIdentifier else { return false }
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        sqlite3_bind_text(stmt, 1, identifier, -1, SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    func hasPath(_ path: String) -> Bool {
        guard let stmt = stmtHasPath else { return false }
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        let lower = path.lowercased()
        sqlite3_bind_text(stmt, 1, lower, -1, SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    func count() -> Int {
        guard let stmt = stmtCount else { return 0 }
        defer { sqlite3_reset(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    /// Iterate all entries. Used by the deletion-sync code path to find
    /// orphaned identifiers (backed-up but no longer in the Photos library).
    /// One-shot allocation rather than the per-asset hot path; acceptable
    /// even for large libraries since it only runs at end-of-sync when
    /// `photosSyncDeletions` is enabled.
    struct StoredEntry {
        let identifier: String
        let path: String
        let fileSize: Int64
        let originalFilename: String
        let mediaType: String
    }

    func allEntries() -> [StoredEntry] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "SELECT identifier, path, file_size, original_filename, media_type FROM entries",
            -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var rows: [StoredEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idPtr = sqlite3_column_text(stmt, 0) else { continue }
            let id = String(cString: idPtr)
            let path = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let size = sqlite3_column_int64(stmt, 2)
            let filename = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
            let mediaType = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
            rows.append(StoredEntry(identifier: id, path: path, fileSize: size,
                                    originalFilename: filename, mediaType: mediaType))
        }
        return rows
    }

    /// Delete an entry plus any path aliases that reference its identifier.
    func removeEntry(identifier: String) {
        var del1: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM entries WHERE identifier = ?", -1, &del1, nil) == SQLITE_OK {
            sqlite3_bind_text(del1, 1, identifier, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(del1)
        }
        sqlite3_finalize(del1)
        var del2: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM path_alias WHERE identifier = ?", -1, &del2, nil) == SQLITE_OK {
            sqlite3_bind_text(del2, 1, identifier, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(del2)
        }
        sqlite3_finalize(del2)
        var del3: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM asset_format WHERE identifier = ?", -1, &del3, nil) == SQLITE_OK {
            sqlite3_bind_text(del3, 1, identifier, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(del3)
        }
        sqlite3_finalize(del3)
        var del4: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM entry_device WHERE identifier = ?", -1, &del4, nil) == SQLITE_OK {
            sqlite3_bind_text(del4, 1, identifier, -1, SQLITE_TRANSIENT)
            _ = sqlite3_step(del4)
        }
        sqlite3_finalize(del4)
    }

    // MARK: - Entry ownership (deletion sync)

    /// Record that `identifier` is an asset in THIS device's Photos library.
    ///
    /// One `.pbsdb` is shared by every device backing up to a destination,
    /// and localIdentifiers are per device: a row written by another device
    /// (or a legacy row keyed by the bare UUID) never appears in this
    /// device's library, so "not in my library" alone would read every one of
    /// them as deleted. Deletion sync only removes entries this device has
    /// claimed — ones it has actually seen in its own library.
    func claimEntry(identifier: String, deviceID: String) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "INSERT OR REPLACE INTO entry_device(identifier, device_id) VALUES (?, ?)",
            -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, identifier, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, deviceID, -1, SQLITE_TRANSIENT)
        _ = sqlite3_step(stmt)
    }

    func entryDevice(identifier: String) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "SELECT device_id FROM entry_device WHERE identifier = ? LIMIT 1",
            -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, identifier, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: text)
    }

    /// The file size recorded when this asset's file at `path` was exported,
    /// or nil when the entry records a different path (or doesn't exist).
    func recordedFileSize(identifier: String, path: String) -> Int64? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "SELECT file_size FROM entries WHERE identifier = ? AND lower(path) = ? LIMIT 1",
            -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, identifier, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, path.lowercased(), -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(stmt, 0)
    }

    // MARK: - Backup format (format 2 migration)

    /// The format signature recorded for an asset, or nil when the asset has
    /// never been brought to the current backup layout (every asset backed up
    /// before 7.1). See `PhotosBackupManager.formatSignature(for:)`.
    func assetFormatSignature(identifier: String) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "SELECT signature FROM asset_format WHERE identifier = ? LIMIT 1",
            -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, identifier, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW, let text = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: text)
    }

    func setAssetFormatSignature(identifier: String, signature: String, at date: Date = Date()) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "INSERT OR REPLACE INTO asset_format(identifier, signature, updated_at) VALUES (?, ?, ?)",
            -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, identifier, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, signature, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 3, date.timeIntervalSince1970)
        _ = sqlite3_step(stmt)
    }

    #if DEBUG
    /// Tests: put the database back to how a pre-7.1 build left it.
    func removeAssetFormatRowsForTesting() {
        sqlite3_exec(db, "DELETE FROM asset_format", nil, nil, nil)
    }
    #endif

    /// Which asset a destination path was recorded for. "" when the path came
    /// from a destination scan with no asset attached; nil when unknown.
    ///
    /// The format-2 migration rewrites a photo's sidecar and companions, so it
    /// must not touch a path that belongs to a DIFFERENT asset (two photos
    /// with the same name on the same day map to the same path).
    func pathOwner(_ path: String) -> String? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "SELECT identifier FROM path_alias WHERE path = ? LIMIT 1",
            -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, path.lowercased(), -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
    }

    // MARK: - Mutations

    /// Insert or update an entry plus its path aliases (lowercased actual path
    /// + synthesized "datePath/originalFilename" form, matching the previous
    /// in-memory `allPaths` semantics).
    func addEntry(identifier: String, path: String, fileSize: Int64,
                  originalFilename: String, mediaType: String,
                  exportedAt: Date = Date()) {
        guard let entryStmt = stmtInsertEntry else { return }
        defer { sqlite3_reset(entryStmt); sqlite3_clear_bindings(entryStmt) }
        sqlite3_bind_text(entryStmt, 1, identifier, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(entryStmt, 2, path, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(entryStmt, 3, fileSize)
        sqlite3_bind_text(entryStmt, 4, originalFilename, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(entryStmt, 5, mediaType, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(entryStmt, 6, exportedAt.timeIntervalSince1970)
        _ = sqlite3_step(entryStmt)

        if !path.isEmpty {
            insertAlias(path: path.lowercased(), identifier: identifier)
            // Synthesized form for cross-device matching when filenames gained
            // a "(1)" suffix on this device but didn't on another.
            if let range = path.lowercased().range(of: #"\d{4}/\d{2}/\d{2}/"#, options: .regularExpression) {
                let datePath = String(path.lowercased()[range.lowerBound..<range.upperBound])
                insertAlias(path: datePath + originalFilename.lowercased(), identifier: identifier)
            }
        }
    }

    private func insertAlias(path: String, identifier: String) {
        guard let stmt = stmtInsertPathAlias else { return }
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        sqlite3_bind_text(stmt, 1, path, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, identifier, -1, SQLITE_TRANSIENT)
        _ = sqlite3_step(stmt)
    }

    /// Insert just a path alias (no identifier binding). Used when scanning
    /// the destination directly: we know the path exists at the remote, but
    /// don't yet have a PhotoKit identifier to associate with it.
    func addPathAlias(_ path: String) {
        insertAlias(path: path.lowercased(), identifier: "")
    }

    /// Insert a batch of entries inside a single transaction. Avoids the
    /// fsync-per-commit cost of individual inserts in WAL mode.
    struct BatchEntry {
        let identifier: String
        let path: String
        let fileSize: Int64
        let originalFilename: String
        let mediaType: String
        let exportedAt: Date
    }

    func addEntriesBatch(_ entries: [BatchEntry]) {
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        for entry in entries {
            addEntry(
                identifier: entry.identifier,
                path: entry.path,
                fileSize: entry.fileSize,
                originalFilename: entry.originalFilename,
                mediaType: entry.mediaType,
                exportedAt: entry.exportedAt
            )
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    /// Bulk-insert just path aliases under a single transaction. Used after
    /// a destination scan to seed cross-device path matches.
    func addPathAliasesBatch(_ paths: [String]) {
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        for path in paths {
            insertAlias(path: path.lowercased(), identifier: "")
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    /// Bulk-insert destination scan results (path → file size). Used in
    /// force-mode and coverage-recovery so the per-asset size-verification
    /// check in `executePhotosBackup` doesn't have to keep a million-entry
    /// `[String: DestinationFileInfo]` dict resident — the same lookup
    /// runs as a `SELECT file_size FROM dest_scan` query.
    func addDestScanBatch(_ entries: [(path: String, fileSize: Int64)]) {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "INSERT OR REPLACE INTO dest_scan(path, file_size) VALUES (?, ?)",
            -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        for entry in entries {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, entry.path.lowercased(), -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 2, entry.fileSize)
            _ = sqlite3_step(stmt)
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    /// Look up the recorded file size for a previously-scanned destination
    /// path. Returns nil if the path wasn't seen during scan (i.e., file
    /// doesn't exist at destination).
    func destScanFileSize(forPath path: String) -> Int64? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "SELECT file_size FROM dest_scan WHERE path = ? LIMIT 1",
            -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, path.lowercased(), -1, SQLITE_TRANSIENT)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return sqlite3_column_int64(stmt, 0)
        }
        return nil
    }

    /// Drop the dest_scan table contents. Called between scans so a
    /// previous force-mode result doesn't leak into a non-force run.
    func clearDestScan() {
        sqlite3_exec(db, "DELETE FROM dest_scan", nil, nil, nil)
    }

    func clearAll() {
        sqlite3_exec(db, "DELETE FROM entries; DELETE FROM path_alias; DELETE FROM dest_scan; DELETE FROM asset_format; DELETE FROM entry_device;", nil, nil, nil)
    }

    /// Flush any in-memory WAL buffers to the main database file. Call before
    /// uploading the file to remote so the upload sees a consistent snapshot.
    func checkpoint() {
        sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
    }

    // MARK: - JSON migration

    /// Bulk-import from the legacy `.pbson` JSON database. Existing rows with
    /// the same identifier are replaced. The transaction batches all inserts
    /// into a single fsync.
    func importFromJSON(at url: URL) throws -> Int {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacy = try decoder.decode(PhotosBackupDatabase.self, from: data)

        var imported = 0
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        for (identifier, entry) in legacy.entries {
            addEntry(
                identifier: identifier,
                path: entry.path,
                fileSize: entry.fileSize,
                originalFilename: entry.originalFilename,
                mediaType: entry.mediaType,
                exportedAt: entry.exportedDate
            )
            imported += 1
        }
        // Pre-existing allPaths set may contain entries we don't have an
        // identifier for (cross-device data). Mirror them into path_alias
        // so cross-device lookups still work post-migration.
        if let allPaths = legacy.allPaths {
            for p in allPaths {
                insertAlias(path: p, identifier: "")
            }
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
        checkpoint()
        return imported
    }
}
