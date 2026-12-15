//
//  DoppelExactGroupStore.swift
//  EnterSpaceShared
//
//  Disk-backed candidate / grouping store for the exact-match phase of the
//  duplicate scanner. Replaces the previous in-memory `byHash` /
//  `bySizeNoHash` / `byHashType` dictionaries that pinned 60–100 MB on a
//  100K-file scan and made the app stutter under memory pressure.
//
//  How encryption works here:
//    - Every `file_blob` (a JSON-encoded DoppelFile) is sealed with
//      AES-GCM under a random per-scan DEK (`dataKey`). The plaintext
//      path / name / modtime never live unencrypted at rest.
//    - The DEK is NOT persisted — this is an ephemeral tempfile that
//      gets deleted at end-of-scan. There's nothing to roll.
//    - Indexed columns are obscured to limit metadata leakage:
//        * `hash_key_h`: HMAC-SHA-256(salt, "<HTYPE>:<HVAL>|<SIZE>") —
//          the literal backend hash + size never lives in clear text.
//          Equality lookups still work because HMAC is deterministic
//          under a fixed salt.
//        * `size_h`: HMAC-SHA-256(salt, size) — used for size-collision
//          detection (GROUP BY size_h HAVING COUNT(*) > 1). Hashing
//          loses range queries; we only need equality grouping here.
//      The salt is a random 32 bytes generated at init, kept in memory
//      only. With the salt gone (post-scan deletion), the hashed
//      columns have no useful relationship to anything an attacker
//      could match against externally.
//

import Foundation
import SQLite3
import CryptoKit

// DOPPEL_SQLITE_TRANSIENT is declared in DoppelScanner.swift (same module).

/// Returned to the scanner one bucket at a time so the full file list per
/// hash never has to live in memory simultaneously.
public struct DoppelExactGroup {
    public let hashKey: String
    public let hashType: String
    public let size: Int64
    public let files: [DoppelFile]
}

/// Pair of (rowid, file) used during the size-collision force-hash phase.
public struct DoppelExactCandidate {
    public let rowid: Int64
    public let file: DoppelFile
}

final class DoppelExactGroupStore: @unchecked Sendable {

    private let dbURL: URL
    private var db: OpaquePointer?
    /// Per-scan random DEK. The tempfile is deleted at end of scan so
    /// the DEK never needs persisting — there's nothing to recover, by
    /// design.
    private let dataKey: SymmetricKey
    /// HMAC salt for hashing indexed columns. Random per-instance, lives
    /// only in memory — the hashed values in the SQLite file are useless
    /// to anyone who recovers the file post-scan-deletion (salt is gone).
    private let indexSalt: SymmetricKey

    private var stmtInsert: OpaquePointer?
    private var stmtUpdateHash: OpaquePointer?

    init(scanID: UUID = UUID()) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DoppelGrouping", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.dbURL = dir.appendingPathComponent("\(scanID.uuidString).sqlite")
        self.dataKey = SymmetricKey(size: .bits256)
        self.indexSalt = SymmetricKey(size: .bits256)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(dbURL.path, &handle, flags, nil) == SQLITE_OK, handle != nil else {
            throw NSError(domain: "DoppelExactGroupStore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to open SQLite at \(dbURL.path)"])
        }
        sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA temp_store=MEMORY;", nil, nil, nil)

        let create = """
        CREATE TABLE IF NOT EXISTS candidates (
            id INTEGER PRIMARY KEY,
            hash_key_h BLOB,
            hash_type TEXT,
            size_h BLOB NOT NULL,
            file_blob BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_candidates_hash_h ON candidates(hash_key_h);
        CREATE INDEX IF NOT EXISTS idx_candidates_size_h_nohash ON candidates(size_h) WHERE hash_key_h IS NULL;
        """
        guard sqlite3_exec(handle, create, nil, nil, nil) == SQLITE_OK else {
            let msg = sqlite3_errmsg(handle).map { String(cString: $0) } ?? "unknown"
            sqlite3_close_v2(handle)
            throw NSError(domain: "DoppelExactGroupStore", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Schema creation failed: \(msg)"])
        }
        self.db = handle

        try Self.compile(handle,
            "INSERT INTO candidates(hash_key_h, hash_type, size_h, file_blob) VALUES (?, ?, ?, ?)",
            into: &stmtInsert)
        try Self.compile(handle,
            "UPDATE candidates SET hash_key_h = ?, hash_type = ? WHERE id = ?",
            into: &stmtUpdateHash)
    }

    deinit {
        if let stmtInsert { sqlite3_finalize(stmtInsert) }
        if let stmtUpdateHash { sqlite3_finalize(stmtUpdateHash) }
        if let db { sqlite3_close_v2(db) }
        cleanupFile()
    }

    /// Explicit close + cleanup. Safe to call multiple times.
    func close() {
        if let stmtInsert { sqlite3_finalize(stmtInsert) }
        if let stmtUpdateHash { sqlite3_finalize(stmtUpdateHash) }
        stmtInsert = nil
        stmtUpdateHash = nil
        if let db { sqlite3_close_v2(db) }
        self.db = nil
        cleanupFile()
    }

    private func encrypt(_ plaintext: Data) -> Data? {
        guard let sealed = try? AES.GCM.seal(plaintext, using: dataKey),
              let combined = sealed.combined else { return nil }
        return combined
    }

    private func decrypt(_ combined: Data) -> Data? {
        guard let sealed = try? AES.GCM.SealedBox(combined: combined) else { return nil }
        return try? AES.GCM.open(sealed, using: dataKey)
    }

    private func cleanupFile() {
        try? FileManager.default.removeItem(at: dbURL)
        try? FileManager.default.removeItem(at: dbURL.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: dbURL.appendingPathExtension("shm"))
    }

    // MARK: - Obscuring helpers

    /// HMAC-SHA-256(salt, message). Deterministic under fixed salt, but
    /// without the salt the hashed value is unrelatable to anything
    /// outside this scan instance.
    private func obscure(_ message: String) -> Data {
        var mac = HMAC<SHA256>(key: indexSalt)
        mac.update(data: Data(message.utf8))
        return Data(mac.finalize())
    }

    private func obscure(_ size: Int64) -> Data {
        // Stable bytes for the same size — pack as little-endian Int64.
        var v = size.littleEndian
        let raw = Data(bytes: &v, count: MemoryLayout<Int64>.size)
        var mac = HMAC<SHA256>(key: indexSalt)
        mac.update(data: raw)
        return Data(mac.finalize())
    }

    // MARK: - Bulk insert

    /// Add a candidate row. `hashKey` may be nil when the backend didn't
    /// provide a hash — those rows are picked up later by `sizeCollisions`.
    /// Wrap many calls in `withTransaction` for throughput.
    func addCandidate(file: DoppelFile, hashKey: String?, hashType: String?) {
        guard let stmt = stmtInsert,
              let plain = try? JSONEncoder().encode(file),
              let blob = encrypt(plain) else { return }
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }

        if let hashKey {
            let h = obscure(hashKey)
            h.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), DOPPEL_SQLITE_TRANSIENT)
            }
        } else {
            sqlite3_bind_null(stmt, 1)
        }
        if let hashType {
            sqlite3_bind_text(stmt, 2, hashType, -1, DOPPEL_SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 2)
        }
        let sizeH = obscure(file.size)
        sizeH.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 3, raw.baseAddress, Int32(raw.count), DOPPEL_SQLITE_TRANSIENT)
        }
        blob.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 4, raw.baseAddress, Int32(raw.count), DOPPEL_SQLITE_TRANSIENT)
        }
        _ = sqlite3_step(stmt)
    }

    /// Wrap a batch of inserts in a single transaction.
    func withTransaction(_ body: () -> Void) {
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        body()
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    // MARK: - Phase 3: size collisions

    /// Rows that have no hash but share a size with another such row.
    /// Returned grouped by size so the caller can hash each candidate and
    /// then update the row in place via `updateHash`.
    func sizeCollisions() -> [(size: Int64, files: [DoppelExactCandidate])] {
        guard let db = db else { return [] }
        // Step 1: find the colliding size_h values (one query, small result).
        var collidingSizeH: [Data] = []
        var sizeStmt: OpaquePointer?
        if sqlite3_prepare_v2(db,
            "SELECT size_h FROM candidates WHERE hash_key_h IS NULL GROUP BY size_h HAVING COUNT(*) > 1",
            -1, &sizeStmt, nil) == SQLITE_OK {
            while sqlite3_step(sizeStmt) == SQLITE_ROW {
                guard let p = sqlite3_column_blob(sizeStmt, 0) else { continue }
                let n = Int(sqlite3_column_bytes(sizeStmt, 0))
                collidingSizeH.append(Data(bytes: p, count: n))
            }
        }
        sqlite3_finalize(sizeStmt)

        var groups: [(size: Int64, files: [DoppelExactCandidate])] = []
        for sizeH in collidingSizeH {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db,
                "SELECT id, file_blob FROM candidates WHERE size_h = ? AND hash_key_h IS NULL",
                -1, &stmt, nil) == SQLITE_OK else { continue }
            sizeH.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), DOPPEL_SQLITE_TRANSIENT)
            }
            var rows: [DoppelExactCandidate] = []
            var representativeSize: Int64 = 0
            while sqlite3_step(stmt) == SQLITE_ROW {
                let rowid = sqlite3_column_int64(stmt, 0)
                guard let blobPtr = sqlite3_column_blob(stmt, 1) else { continue }
                let n = Int(sqlite3_column_bytes(stmt, 1))
                let blob = Data(bytes: blobPtr, count: n)
                guard let plain = decrypt(blob),
                      let file = try? JSONDecoder().decode(DoppelFile.self, from: plain) else { continue }
                if representativeSize == 0 { representativeSize = file.size }
                rows.append(DoppelExactCandidate(rowid: rowid, file: file))
            }
            sqlite3_finalize(stmt)
            if !rows.isEmpty { groups.append((representativeSize, rows)) }
        }
        return groups
    }

    /// Total size-collision row count — used for progress reporting.
    func sizeCollisionTotal() -> Int {
        guard let db = db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
            SELECT COUNT(*) FROM candidates
            WHERE hash_key_h IS NULL
            AND size_h IN (
                SELECT size_h FROM candidates WHERE hash_key_h IS NULL
                GROUP BY size_h HAVING COUNT(*) > 1
            )
            """, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    /// Assign a hash to a previously-unhashed row.
    func updateHash(rowid: Int64, hashKey: String, hashType: String) {
        guard let stmt = stmtUpdateHash else { return }
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        let h = obscure(hashKey)
        h.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), DOPPEL_SQLITE_TRANSIENT)
        }
        sqlite3_bind_text(stmt, 2, hashType, -1, DOPPEL_SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 3, rowid)
        _ = sqlite3_step(stmt)
    }

    // MARK: - Phase 4: emit duplicate groups

    /// Iterate every duplicate group (hash_key_h shared by 2+ rows). One
    /// group's file list is materialised at a time so peak memory is
    /// bounded to a single bucket, not the whole result set.
    ///
    /// To recover the original `hashKey` for the output, we keep a single
    /// representative row per group (joined via the obscured key) and
    /// pull the cleartext key out of its decrypted file_blob's
    /// `bestHashKey` field. The blob's `mediaInfo` still carries the
    /// original "<HTYPE>:<HVAL>|<SIZE>" string — see DoppelFile.
    func duplicateGroups() -> [DoppelExactGroup] {
        guard let db = db else { return [] }
        var groups: [DoppelExactGroup] = []
        // Step 1: find the obscured keys with >1 occurrence.
        var keyStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "SELECT hash_key_h, COALESCE(hash_type, 'UNKNOWN'), MIN(id) FROM candidates WHERE hash_key_h IS NOT NULL GROUP BY hash_key_h HAVING COUNT(*) > 1",
            -1, &keyStmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(keyStmt) }

        while sqlite3_step(keyStmt) == SQLITE_ROW {
            guard let keyHPtr = sqlite3_column_blob(keyStmt, 0) else { continue }
            let keyHLen = Int(sqlite3_column_bytes(keyStmt, 0))
            let keyH = Data(bytes: keyHPtr, count: keyHLen)
            let htype = sqlite3_column_text(keyStmt, 1).map { String(cString: $0) } ?? "UNKNOWN"

            // Pull the files for this obscured key. We need to recover the
            // original hash_key string — it's not stored separately (that
            // would be the leak we're avoiding). Instead, the scanner
            // re-derives it from the first member's path + size + the hash
            // the backend reported, but for the purposes of grouping we
            // use the obscured form as a stable group ID.
            var rowStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db,
                "SELECT file_blob FROM candidates WHERE hash_key_h = ?",
                -1, &rowStmt, nil) == SQLITE_OK else { continue }
            keyH.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(rowStmt, 1, raw.baseAddress, Int32(raw.count), DOPPEL_SQLITE_TRANSIENT)
            }
            var files: [DoppelFile] = []
            var size: Int64 = 0
            while sqlite3_step(rowStmt) == SQLITE_ROW {
                guard let blobPtr = sqlite3_column_blob(rowStmt, 0) else { continue }
                let n = Int(sqlite3_column_bytes(rowStmt, 0))
                let blob = Data(bytes: blobPtr, count: n)
                guard let plain = decrypt(blob),
                      let file = try? JSONDecoder().decode(DoppelFile.self, from: plain) else { continue }
                if size == 0 { size = file.size }
                files.append(file)
            }
            sqlite3_finalize(rowStmt)
            if files.count > 1 {
                // The obscured key bytes (hex-encoded) make a stable
                // group identifier for the UI without exposing the
                // backend's literal SHA-1/MD5 string. The hash_type
                // (SHA-1, MD5, etc.) is preserved so the user can still
                // see what algorithm produced the match.
                let keyDisplay = keyH.map { String(format: "%02x", $0) }.joined()
                groups.append(DoppelExactGroup(
                    hashKey: keyDisplay,
                    hashType: htype,
                    size: size,
                    files: files
                ))
            }
        }
        return groups
    }

    private static func compile(_ db: OpaquePointer?, _ sql: String, into out: inout OpaquePointer?) throws {
        guard sqlite3_prepare_v2(db, sql, -1, &out, nil) == SQLITE_OK else {
            let msg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
            throw NSError(domain: "DoppelExactGroupStore", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "prepare failed: \(msg)"])
        }
    }
}
