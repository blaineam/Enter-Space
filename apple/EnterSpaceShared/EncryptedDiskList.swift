//
//  EncryptedDiskList.swift
//  EnterSpaceShared
//
//  Append-only ordered list backed by an encrypted SQLite file. The
//  primary use case is "we may collect millions of items but only
//  display a window at a time" — search results, git commit history,
//  scheduled-sync execution archive, file-copy operation history.
//
//  Design philosophy (per user direction): no operation is BLOCKED by
//  memory pressure. We just defer the data to disk so the in-memory
//  view doesn't grow without bound. Older pages are still reachable —
//  the caller pages them in via `read(offset:limit:)` when the user
//  scrolls or asks to see more.
//
//  Encryption: every row's `payload` column is AES-GCM sealed under a
//  random per-store DEK. The DEK is wrapped under a KEK derived from
//  the rolling app password (via the `passwordProvider` closure) and
//  stored in the meta table. Re-wrapping on password rotation is
//  O(constant). Use `.ephemeral` semantics by passing a closure that
//  always returns "" if you don't want password-rotation tracking
//  (e.g. for short-lived per-session lists).
//
//  Threat-model note: the `ordinal` column (auto-increment id) is
//  plaintext because we need it for ORDER BY / OFFSET. The encrypted
//  payload is the only place plaintext data lives.
//

import Foundation
import SQLite3
import CryptoKit

private let EDL_SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public final class EncryptedDiskList<Element: Codable>: @unchecked Sendable {

    public let url: URL
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var dataKey: SymmetricKey
    private let passwordProvider: @Sendable () -> String
    /// True if password-rotation tracking is enabled (i.e., the
    /// passwordProvider closure can return a non-empty string and we
    /// expect EnterSpacePasswordRolled notifications).
    private let rotatingPassword: Bool
    private var passwordRollObserver: NSObjectProtocol?

    private var stmtAppend: OpaquePointer?
    private var stmtCount: OpaquePointer?

    /// Open or create an encrypted list at `url`. If `rotatingPassword`
    /// is true, the helper subscribes to `EnterSpacePasswordRolled` and
    /// re-wraps the DEK row in meta. Otherwise the password closure is
    /// only consulted at init.
    public init(at url: URL,
                rotatingPassword: Bool = true,
                passwordProvider: @escaping @Sendable () -> String) throws {
        self.url = url
        self.passwordProvider = passwordProvider
        self.rotatingPassword = rotatingPassword
        self.dataKey = SymmetricKey(size: .bits256)

        try open()
        try ensureSchema()
        try resolveDEK()
        try prepare()

        if rotatingPassword {
            passwordRollObserver = NotificationCenter.default.addObserver(
                forName: Notification.Name("EnterSpacePasswordRolled"),
                object: nil,
                queue: nil
            ) { [weak self] note in
                let newPw = note.userInfo?["newPassword"] as? String ?? ""
                self?.rewrap(newPassword: newPw)
            }
        }
    }

    deinit {
        if let token = passwordRollObserver {
            NotificationCenter.default.removeObserver(token)
        }
        if let stmtAppend { sqlite3_finalize(stmtAppend) }
        if let stmtCount { sqlite3_finalize(stmtCount) }
        if let db { sqlite3_close_v2(db) }
    }

    /// Idempotent close. Caller deletes the URL if the store was meant
    /// to be ephemeral.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let stmtAppend { sqlite3_finalize(stmtAppend) }
        if let stmtCount { sqlite3_finalize(stmtCount) }
        stmtAppend = nil
        stmtCount = nil
        if let db { sqlite3_close_v2(db) }
        db = nil
    }

    // MARK: - Schema

    private func open() throws {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, handle != nil else {
            let msg = sqlite3_errmsg(handle).map { String(cString: $0) } ?? "unknown"
            throw NSError(domain: "EncryptedDiskList", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "open failed: \(msg)"])
        }
        sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA temp_store=MEMORY;", nil, nil, nil)
        self.db = handle
    }

    private func ensureSchema() throws {
        let schema = """
        CREATE TABLE IF NOT EXISTS items (
            ordinal INTEGER PRIMARY KEY AUTOINCREMENT,
            payload BLOB NOT NULL
        );
        CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v BLOB);
        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else {
            let msg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
            throw NSError(domain: "EncryptedDiskList", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "schema failed: \(msg)"])
        }
    }

    private func prepare() throws {
        guard sqlite3_prepare_v2(db, "INSERT INTO items(payload) VALUES (?)", -1, &stmtAppend, nil) == SQLITE_OK else {
            throw NSError(domain: "EncryptedDiskList", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "prepare append failed"])
        }
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM items", -1, &stmtCount, nil) == SQLITE_OK else {
            throw NSError(domain: "EncryptedDiskList", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "prepare count failed"])
        }
    }

    // MARK: - DEK lifecycle

    private static func deriveKEK(from password: String) -> SymmetricKey {
        let material = password.isEmpty ? "encrypted-disk-list-fallback-kek" : password
        return SymmetricKey(data: Data(SHA256.hash(data: Data(material.utf8))))
    }

    private func resolveDEK() throws {
        let currentPw = passwordProvider()
        let kek = Self.deriveKEK(from: currentPw)
        if let wrapped = readWrappedDEK() {
            if let unwrapped = unwrap(wrapped, with: kek) {
                self.dataKey = SymmetricKey(data: unwrapped)
                return
            }
            for oldPw in KeychainManager.shared.passwordHistory() {
                let oldKEK = Self.deriveKEK(from: oldPw)
                if let unwrapped = unwrap(wrapped, with: oldKEK) {
                    self.dataKey = SymmetricKey(data: unwrapped)
                    _ = writeWrappedDEK(dataKey, kek: kek)
                    return
                }
            }
            sqlite3_exec(db, "DELETE FROM items", nil, nil, nil)
            sqlite3_exec(db, "DELETE FROM meta WHERE k = 'wrapped_dek'", nil, nil, nil)
            let fresh = SymmetricKey(size: .bits256)
            _ = writeWrappedDEK(fresh, kek: kek)
            self.dataKey = fresh
        } else {
            let fresh = SymmetricKey(size: .bits256)
            _ = writeWrappedDEK(fresh, kek: kek)
            self.dataKey = fresh
        }
    }

    private func readWrappedDEK() -> Data? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT v FROM meta WHERE k = 'wrapped_dek'", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let blobPtr = sqlite3_column_blob(stmt, 0) else { return nil }
        let n = Int(sqlite3_column_bytes(stmt, 0))
        return Data(bytes: blobPtr, count: n)
    }

    @discardableResult
    private func writeWrappedDEK(_ dek: SymmetricKey, kek: SymmetricKey) -> Bool {
        let dekBytes = dek.withUnsafeBytes { Data($0) }
        guard let sealed = try? AES.GCM.seal(dekBytes, using: kek),
              let combined = sealed.combined else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO meta(k, v) VALUES ('wrapped_dek', ?)", -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        return combined.withUnsafeBytes { raw -> Bool in
            sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), EDL_SQLITE_TRANSIENT)
            return sqlite3_step(stmt) == SQLITE_DONE
        }
    }

    private func unwrap(_ wrapped: Data, with kek: SymmetricKey) -> Data? {
        guard let sealed = try? AES.GCM.SealedBox(combined: wrapped) else { return nil }
        return try? AES.GCM.open(sealed, using: kek)
    }

    public func rewrap(newPassword: String) {
        guard rotatingPassword else { return }
        lock.lock()
        defer { lock.unlock() }
        let newKEK = Self.deriveKEK(from: newPassword)
        _ = writeWrappedDEK(dataKey, kek: newKEK)
    }

    // MARK: - Public API

    public func append(_ element: Element) {
        guard let stmt = stmtAppend,
              let plain = try? JSONEncoder().encode(element),
              let sealed = try? AES.GCM.seal(plain, using: dataKey),
              let combined = sealed.combined else { return }
        lock.lock()
        defer { lock.unlock() }
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        combined.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), EDL_SQLITE_TRANSIENT)
        }
        _ = sqlite3_step(stmt)
    }

    public func appendBatch(_ elements: [Element]) {
        lock.lock()
        defer { lock.unlock() }
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        for el in elements {
            guard let stmt = stmtAppend,
                  let plain = try? JSONEncoder().encode(el),
                  let sealed = try? AES.GCM.seal(plain, using: dataKey),
                  let combined = sealed.combined else { continue }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            combined.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), EDL_SQLITE_TRANSIENT)
            }
            _ = sqlite3_step(stmt)
        }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    public func count() -> Int {
        guard let stmt = stmtCount else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        defer { sqlite3_reset(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    /// Page through stored items. `offset` and `limit` are interpreted in
    /// insertion order (oldest = lowest ordinal). Returns at most
    /// `limit` decoded items.
    public func read(offset: Int, limit: Int) -> [Element] {
        guard let db, limit > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "SELECT payload FROM items ORDER BY ordinal LIMIT ? OFFSET ?",
            -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(limit))
        sqlite3_bind_int64(stmt, 2, Int64(offset))
        var out: [Element] = []
        out.reserveCapacity(limit)
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let blobPtr = sqlite3_column_blob(stmt, 0) else { continue }
            let n = Int(sqlite3_column_bytes(stmt, 0))
            let blob = Data(bytes: blobPtr, count: n)
            guard let sealed = try? AES.GCM.SealedBox(combined: blob),
                  let plain = try? AES.GCM.open(sealed, using: dataKey),
                  let item = try? JSONDecoder().decode(Element.self, from: plain) else { continue }
            out.append(item)
        }
        return out
    }

    public func readAll() -> [Element] {
        let total = count()
        return read(offset: 0, limit: max(1, total))
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        sqlite3_exec(db, "DELETE FROM items", nil, nil, nil)
    }

    /// Remove all items with ordinal less than the given threshold. Used
    /// for retention-style trimming where older items are discarded but
    /// the recent tail is preserved.
    public func trim(keepingMostRecent maxItems: Int) {
        guard maxItems >= 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "DELETE FROM items WHERE ordinal IN (SELECT ordinal FROM items ORDER BY ordinal DESC LIMIT -1 OFFSET ?)",
            -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(maxItems))
        _ = sqlite3_step(stmt)
    }
}
