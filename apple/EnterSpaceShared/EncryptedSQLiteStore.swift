//
//  EncryptedSQLiteStore.swift
//  EnterSpaceShared
//
//  Reusable SQLite + envelope-encryption primitive used by every
//  long-running cache in the app. Replaces the copy-paste of
//  "open SQLite, set PRAGMAs, generate DEK, wrap under password KEK,
//  re-wrap on rotation" that was beginning to multiply across
//  DoppelHashStore, DoppelExactGroupStore, the per-execution sync log
//  writer, and (planned) editor buffer / media gallery caches.
//
//  Threat model + what's encrypted:
//    - Every value passed through `encrypt(_:)` is sealed with AES-GCM
//      under a per-store random Data Encryption Key (DEK).
//    - The DEK itself is wrapped under a Key Encryption Key (KEK) and
//      stored in a `meta(key='wrapped_dek', value=BLOB)` row. The KEK
//      is derived per `KEKSource`:
//         .rotatingPassword(provider): KEK = SHA-256(provider()).
//             Re-wrapping the DEK on EnterSpacePasswordRolled is
//             O(constant) — only the meta row changes. The provider
//             closure is captured so the helper doesn't need a hard
//             dependency on any specific singleton (works in any
//             target with Foundation + CryptoKit).
//         .ephemeral: random per-instance, never persisted. Use for
//             short-lived per-scan tempfiles where post-scan recovery
//             shouldn't even theoretically be possible.
//    - Index columns (anything you put into a SQLite column directly,
//      not via encrypt()) are NOT encrypted. SQLite needs them in the
//      clear to do range / equality lookups. Use SHA-256 of the
//      natural key, or HMAC-SHA-256(salt, key) with a random salt, as
//      your indexed column when you want at-rest opacity for the key
//      as well.
//
//  Lifecycle:
//    - Caller owns the URL. Open via `init(at:schema:kekSource:)`.
//    - Schema is run with CREATE IF NOT EXISTS semantics; the helper
//      additionally creates a `meta(k TEXT PRIMARY KEY, v BLOB)` table
//      it uses for its own bookkeeping.
//    - On open, the wrapped DEK is loaded from `meta`. If absent, a
//      fresh DEK is generated and wrapped. If present but unwrap
//      fails (e.g. password reset out-of-band) the helper throws — the
//      caller is expected to wipe the file and retry, or accept that
//      the cached contents are gone.
//    - `close()` finalizes the SQLite handle. For `.ephemeral` stores
//      the caller is also expected to delete the URL.
//

import Foundation
import SQLite3
import CryptoKit

/// Pinned to all the places that bind text/blob to SQLite statements —
/// SQLITE_TRANSIENT tells SQLite to copy the bytes into its own buffer
/// before sqlite3_step runs, which is what every Swift String/Data does.
/// nonisolated(unsafe): an immutable C function-pointer constant — safe to
/// read from any executor (needed under default-MainActor targets).
internal nonisolated(unsafe) let ENC_SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// How the helper derives the Key Encryption Key.
public enum EncryptedSQLiteKEKSource {
    /// KEK = SHA-256(passwordProvider()). On `EnterSpacePasswordRolled`,
    /// the helper re-wraps the DEK row in `meta` automatically using the
    /// `newPassword` from the notification's userInfo.
    /// O(constant) regardless of how many encrypted records exist.
    /// The closure is captured so the helper doesn't need a hard
    /// dependency on the Rclone singleton — it works in any target that
    /// has access to `Notification` and `CryptoKit`.
    case rotatingPassword(@Sendable () -> String)
    /// KEK = random 32 bytes generated at init. Not persisted — used
    /// for short-lived per-scan tempfiles where post-scan recovery
    /// shouldn't even theoretically be possible.
    case ephemeral
    /// KEK = SHA-256(`stable`) — a stable, app-owned secret that NEVER
    /// rolls (see `StableLocalDBKEK`). On open, if the wrapped DEK can't
    /// be unwrapped under the stable KEK, the helper transparently tries
    /// every key in `legacy` (e.g. the historical rolling app password +
    /// `KeychainManager.passwordHistory()`); the first that unwraps
    /// re-wraps the DEK under the stable KEK so the store is migrated
    /// in place — existing encrypted records keep decrypting (same DEK)
    /// and never need re-encryption. If nothing unwraps, the helper
    /// throws as usual (the caller recreates the file).
    ///
    /// This is the durable replacement for `.rotatingPassword` on the
    /// app's long-lived local caches: the DB opens whenever the app runs,
    /// regardless of lock state or password rotation, while preserving
    /// encryption at rest.
    case stableWithLegacyFallback(stable: String, legacy: @Sendable () -> [String])
}

public enum EncryptedSQLiteError: Error, LocalizedError {
    case openFailed(String)
    case schemaFailed(String)
    case prepareFailed(String)
    case dekUnwrapFailed
    case dekSealFailed

    public var errorDescription: String? {
        switch self {
        case .openFailed(let s): return "SQLite open failed: \(s)"
        case .schemaFailed(let s): return "Schema apply failed: \(s)"
        case .prepareFailed(let s): return "Statement prepare failed: \(s)"
        case .dekUnwrapFailed:
            return "Encrypted store DEK could not be unwrapped under the current password."
        case .dekSealFailed:
            return "Encrypted store DEK could not be sealed under the current password."
        }
    }
}

// nonisolated: this class is its own synchronization domain (NSLock +
// SQLITE_OPEN_FULLMUTEX) and must be callable from actors and background
// executors. Matters on targets that compile with default MainActor
// isolation (EnterSpaceTV) — elsewhere the annotation is a no-op.
public nonisolated final class EncryptedSQLiteStore: @unchecked Sendable {

    public let url: URL
    private let kekSource: EncryptedSQLiteKEKSource

    private let lock = NSLock()
    /// The SQLite handle is deliberately NOT public. The connection can be CLOSED
    /// at any moment while the app is suspending (`releaseForSuspension()`, the
    /// 0xdead10cc defence) and reopened lazily, and that release does not know
    /// about whatever lock the store's owner holds. A caller that read the raw
    /// pointer and then called SQLite with it could be using freed memory:
    /// EXC_BREAKPOINT "os_unfair_lock is corrupt" in `sqlite3LockAndPrepare`, under
    /// `BackupCatalog.runs`. So every use goes through `prepare`, `exec`, `changes`
    /// or `lastErrorMessage`, which hold `handleLock` from reading the pointer until
    /// SQLite is done with it.
    ///
    /// A statement outlives the release: `sqlite3_close_v2` keeps the connection
    /// alive as a zombie until the last statement is finalized, so a query already
    /// prepared can finish.
    private func withConnection<T>(_ body: (OpaquePointer?) -> T) -> T {
        handleLock.lock()
        defer { handleLock.unlock() }
        if handle == nil && !explicitlyClosed {
            try? openLocked()
            // Background work reopened a store that didEnterBackground already
            // released. Nothing else would close it before the next suspension,
            // and an open WAL connection holds the -shm lock: 0xdead10cc.
            if handle != nil && releasesOnSuspension && Self.suspendingProbe() {
                Self.reopenWhileSuspendingHandler()
            }
        }
        #if DEBUG
        Self.fireConnectionVendedHook(self)
        #endif
        return body(handle)
    }

    /// `sqlite3_prepare_v2` against the current connection.
    public func prepare(_ sql: String, _ stmt: inout OpaquePointer?) -> Int32 {
        withConnection { sqlite3_prepare_v2($0, sql, -1, &stmt, nil) }
    }

    /// `sqlite3_exec` against the current connection, with no callback.
    @discardableResult
    public func exec(_ sql: String) -> Int32 {
        withConnection { sqlite3_exec($0, sql, nil, nil, nil) }
    }

    /// `sqlite3_changes`. Only meaningful inside `withTransaction`, which pins the
    /// connection: outside one, a release in between would reset the count.
    public var changes: Int {
        withConnection { Int(sqlite3_changes($0)) }
    }

    /// `sqlite3_total_changes`: rows inserted, updated or deleted through the
    /// current connection since it opened. For diagnostics and tests that pin
    /// "this pass wrote nothing"; a suspension release resets it.
    public var totalChanges: Int {
        withConnection { Int(sqlite3_total_changes($0)) }
    }

    /// `sqlite3_errmsg` of the current connection.
    public var lastErrorMessage: String {
        withConnection { sqlite3_errmsg($0).map { String(cString: $0) } ?? "unknown" }
    }

    #if DEBUG
    /// The raw handle, for tests that inspect a store they alone own.
    var handleForTesting: OpaquePointer? { withConnection { $0 } }

    private static let hookLock = NSLock()
    private nonisolated(unsafe) static var connectionVendedHook: ((EncryptedSQLiteStore) -> Void)?

    /// Test seam: runs at the exact point a caller holds the handle.
    static func setConnectionVendedHookForTesting(_ hook: ((EncryptedSQLiteStore) -> Void)?) {
        hookLock.lock()
        defer { hookLock.unlock() }
        connectionVendedHook = hook
    }

    private static func fireConnectionVendedHook(_ store: EncryptedSQLiteStore) {
        hookLock.lock()
        let hook = connectionVendedHook
        hookLock.unlock()
        hook?(store)
    }
    #endif

    /// Reopen-while-suspending hooks. Inert by default (the Files extension
    /// compiles this file without AppSuspensionGate); `AppSuspensionGate.install()`
    /// wires the real ones on iOS, and tests override them.
    nonisolated(unsafe) static var suspendingProbe: () -> Bool = { false }
    nonisolated(unsafe) static var reopenWhileSuspendingHandler: () -> Void = { }

    /// Guards `handle` / `explicitlyClosed`. Separate from `lock` (which
    /// `rewrap` holds while it itself touches the connection).
    private let handleLock = NSLock()
    private var handle: OpaquePointer?
    private var explicitlyClosed = false
    /// True when this store's file lives in the shared App Group container
    /// (or the caller said so). Only those are released on suspension.
    private let releasesOnSuspension: Bool
    /// Opened with SQLITE_OPEN_READONLY and never written: no file, schema,
    /// meta table or DEK is created, and a DEK that only a legacy password
    /// unwraps is used as it is (not re-wrapped). For a second process reading
    /// a store another process owns (the Files extension reading the app's
    /// Keep Offline mirrors).
    public let isReadOnly: Bool
    private(set) var dataKey: SymmetricKey

    /// Notification observer for password rotations. Kept so we can drop
    /// it on deinit without leaking the closure into the singleton
    /// NotificationCenter.
    private var passwordRollObserver: NSObjectProtocol?

    public init(at url: URL, schema: String, kekSource: EncryptedSQLiteKEKSource,
                releasesOnSuspension: Bool? = nil, readOnly: Bool = false) throws {
        self.url = url
        self.releasesOnSuspension = releasesOnSuspension ?? Self.isInSharedContainer(url)
        self.kekSource = kekSource
        self.isReadOnly = readOnly
        // Bootstrap with a placeholder DEK so the property is non-optional;
        // the real DEK is read or generated inside `resolveDEK()`.
        self.dataKey = SymmetricKey(size: .bits256)

        if readOnly {
            // Never create what is not there: an absent store is an error.
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw EncryptedSQLiteError.openFailed("no store at \(url.lastPathComponent)")
            }
            try open()
        } else {
            try open()
            try applySchema(schema)
            try ensureMetaTable()
        }
        try resolveDEK()
        if self.releasesOnSuspension {
            Self.register(self)
            // The stores are lazy singletons, so background work can be what
            // creates one. Like a reopen, nothing else would close it before
            // the next suspension.
            if Self.suspendingProbe() { Self.reopenWhileSuspendingHandler() }
        }

        if case .rotatingPassword = kekSource {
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
        if let handle { sqlite3_close_v2(handle) }
    }

    /// Finalize and close the SQLite handle. Idempotent. Caller deletes
    /// the URL afterwards if the store was meant to be ephemeral.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        handleLock.lock()
        defer { handleLock.unlock() }
        explicitlyClosed = true
        if let handle { sqlite3_close_v2(handle) }
        self.handle = nil
    }

    // MARK: - Suspension (0xdead10cc)

    /// Whether the SQLite handle is currently open.
    public var isOpen: Bool {
        handleLock.lock()
        defer { handleLock.unlock() }
        return handle != nil
    }

    /// Close the connection so no file lock survives into suspension.
    ///
    /// A WAL-mode connection holds a shared fcntl lock on the `-shm` file for
    /// as long as it is OPEN, idle or not; iOS SIGKILLs (RUNNINGBOARD
    /// 0xdead10cc) a process that suspends holding a lock on a shared-container
    /// file. The next use of the connection reopens the file. Returns false (and leaves
    /// the connection alone) while a transaction is open, so a writer is never
    /// pulled out from under itself; the caller retries.
    ///
    /// `waiting: false` also returns false, instead of blocking, while another
    /// thread is inside SQLite — for a caller with a deadline to keep.
    @discardableResult
    func releaseForSuspension(waiting: Bool = true) -> Bool {
        if waiting {
            handleLock.lock()
        } else if !handleLock.try() {
            return false
        }
        defer { handleLock.unlock() }
        guard let h = handle else { return true }
        if sqlite3_get_autocommit(h) == 0 { return false }
        // Fold the WAL back so the reopen (and other processes) start small.
        sqlite3_exec(h, "PRAGMA wal_checkpoint(PASSIVE);", nil, nil, nil)
        sqlite3_close_v2(h)
        handle = nil
        return true
    }

    private final class WeakStore { weak var store: EncryptedSQLiteStore?; init(_ s: EncryptedSQLiteStore) { store = s } }
    private nonisolated(unsafe) static var registry: [WeakStore] = []
    private static let registryLock = NSLock()

    private static func register(_ store: EncryptedSQLiteStore) {
        registryLock.lock()
        defer { registryLock.unlock() }
        registry.removeAll { $0.store == nil }
        registry.append(WeakStore(store))
    }

    /// Release every registered shared-container store. Returns true when all
    /// of them are closed (false if a transaction kept one open).
    @discardableResult
    public static func releaseAllForSuspension(waiting: Bool = true) -> Bool {
        registryLock.lock()
        let stores = registry.compactMap { $0.store }
        registryLock.unlock()
        var allReleased = true
        for s in stores where !s.releaseForSuspension(waiting: waiting) { allReleased = false }
        return allReleased
    }

    private static func isInSharedContainer(_ url: URL) -> Bool {
        guard let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id) else { return false }
        let g = group.resolvingSymlinksInPath().standardizedFileURL.path
        let p = url.resolvingSymlinksInPath().standardizedFileURL.path
        return p == g || p.hasPrefix(g + "/")
    }

    // MARK: - Open / schema

    private func open() throws {
        handleLock.lock()
        defer { handleLock.unlock() }
        try openLocked()
    }

    /// Caller holds `handleLock`.
    private func openLocked() throws {
        if isReadOnly {
            var handle: OpaquePointer?
            guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
                  handle != nil else {
                let msg = sqlite3_errmsg(handle).map { String(cString: $0) } ?? "unknown"
                if let handle { sqlite3_close_v2(handle) }
                throw EncryptedSQLiteError.openFailed(msg)
            }
            // The owner may be mid-write: wait for it instead of failing the read.
            sqlite3_busy_timeout(handle, 2_000)
            sqlite3_exec(handle, "PRAGMA temp_store=MEMORY;", nil, nil, nil)
            self.handle = handle
            return
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, handle != nil else {
            let msg = sqlite3_errmsg(handle).map { String(cString: $0) } ?? "unknown"
            throw EncryptedSQLiteError.openFailed(msg)
        }
        sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA temp_store=MEMORY;", nil, nil, nil)
        self.handle = handle
    }

    private func applySchema(_ schema: String) throws {
        guard exec(schema) == SQLITE_OK else {
            throw EncryptedSQLiteError.schemaFailed(lastErrorMessage)
        }
    }

    private func ensureMetaTable() throws {
        let createMeta = "CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v BLOB);"
        guard exec(createMeta) == SQLITE_OK else {
            throw EncryptedSQLiteError.schemaFailed(lastErrorMessage)
        }
    }

    // MARK: - Key derivation

    private static func deriveKEK(from password: String) -> SymmetricKey {
        let material = password.isEmpty ? "encrypted-sqlite-store-fallback-kek" : password
        return SymmetricKey(data: Data(SHA256.hash(data: Data(material.utf8))))
    }

    // MARK: - DEK lifecycle

    private func resolveDEK() throws {
        switch kekSource {
        case .ephemeral:
            self.dataKey = SymmetricKey(size: .bits256)
        case .rotatingPassword(let provider):
            let currentPw = provider()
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
                        if !isReadOnly { _ = writeWrappedDEK(dataKey, kek: kek) }
                        return
                    }
                }
                throw EncryptedSQLiteError.dekUnwrapFailed
            } else {
                if isReadOnly { throw EncryptedSQLiteError.dekUnwrapFailed }
                let fresh = SymmetricKey(size: .bits256)
                guard writeWrappedDEK(fresh, kek: kek) else {
                    throw EncryptedSQLiteError.dekSealFailed
                }
                self.dataKey = fresh
            }

        case .stableWithLegacyFallback(let stable, let legacyProvider):
            let stableKEK = Self.deriveKEK(from: stable)
            if let wrapped = readWrappedDEK() {
                // Fast path: already wrapped under the stable KEK.
                if let unwrapped = unwrap(wrapped, with: stableKEK) {
                    self.dataKey = SymmetricKey(data: unwrapped)
                    return
                }
                // Migration path: this DB was created by an older build
                // whose DEK was wrapped under the rolling app password
                // (or one of its historical values). Find the legacy key
                // that unwraps, then RE-WRAP the same DEK under the stable
                // KEK so every future open uses the fast path. No record
                // re-encryption — the DEK itself is unchanged.
                for legacyPw in legacyProvider() where !legacyPw.isEmpty {
                    let legacyKEK = Self.deriveKEK(from: legacyPw)
                    if let unwrapped = unwrap(wrapped, with: legacyKEK) {
                        self.dataKey = SymmetricKey(data: unwrapped)
                        if !isReadOnly { _ = writeWrappedDEK(self.dataKey, kek: stableKEK) }
                        return
                    }
                }
                // FAIL CLOSED: a wrapped DEK exists but no stable/legacy key
                // unwraps it. Throw WITHOUT deleting or recreating the DB file —
                // the wrong KEK may simply be a transient/locked resolution (the
                // caller should have avoided passing a freshly-minted KEK; see
                // MediaIndexStore.stableKEKValue). Preserving the file lets a
                // later open with the correct KEK still read every existing
                // record instead of making the loss permanent.
                throw EncryptedSQLiteError.dekUnwrapFailed
            } else {
                if isReadOnly { throw EncryptedSQLiteError.dekUnwrapFailed }
                let fresh = SymmetricKey(size: .bits256)
                guard writeWrappedDEK(fresh, kek: stableKEK) else {
                    throw EncryptedSQLiteError.dekSealFailed
                }
                self.dataKey = fresh
            }
        }
    }

    private func readWrappedDEK() -> Data? {
        var stmt: OpaquePointer?
        guard prepare("SELECT v FROM meta WHERE k = 'wrapped_dek'", &stmt) == SQLITE_OK else { return nil }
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
        guard prepare("INSERT OR REPLACE INTO meta(k, v) VALUES ('wrapped_dek', ?)", &stmt) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        return combined.withUnsafeBytes { raw -> Bool in
            sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
            return sqlite3_step(stmt) == SQLITE_DONE
        }
    }

    private func unwrap(_ wrapped: Data, with kek: SymmetricKey) -> Data? {
        guard let sealed = try? AES.GCM.SealedBox(combined: wrapped) else { return nil }
        return try? AES.GCM.open(sealed, using: kek)
    }

    /// Re-wrap the DEK under a new password's KEK. O(constant) — only the
    /// meta row changes, no record-level re-encryption needed.
    /// No-op for `.ephemeral` stores.
    public func rewrap(newPassword: String) {
        guard case .rotatingPassword = kekSource else { return }
        lock.lock()
        defer { lock.unlock() }
        let newKEK = Self.deriveKEK(from: newPassword)
        _ = writeWrappedDEK(dataKey, kek: newKEK)
    }

    // MARK: - Public encrypt/decrypt

    /// Encrypt arbitrary plaintext under this store's DEK. Output is the
    /// AES-GCM `combined` form (12-byte nonce + ciphertext + 16-byte tag),
    /// safe to round-trip through a SQLite BLOB column.
    public func encrypt(_ plaintext: Data) -> Data? {
        guard let sealed = try? AES.GCM.seal(plaintext, using: dataKey),
              let combined = sealed.combined else { return nil }
        return combined
    }

    public func decrypt(_ combined: Data) -> Data? {
        guard let sealed = try? AES.GCM.SealedBox(combined: combined) else { return nil }
        return try? AES.GCM.open(sealed, using: dataKey)
    }

    /// Wrap a closure in a SQLite transaction. Use for batched inserts —
    /// without this each implicit commit fsyncs and dominates total cost.
    public func withTransaction(_ body: () -> Void) {
        // One connection for the whole transaction: `releaseForSuspension` refuses
        // to close a handle with an open transaction, so BEGIN..COMMIT stays on
        // the connection it started on. No pointer is kept across `body`: a failed
        // BEGIN, or an automatic rollback, leaves that refusal off, and the
        // connection could then be gone by the time COMMIT runs.
        exec("BEGIN IMMEDIATE")
        body()
        exec("COMMIT")
    }

    /// `withTransaction` for a write that may be abandoned part-way: `body`
    /// returns false to ROLL BACK instead of committing.
    public func withRollbackableTransaction(_ body: () -> Bool) {
        exec("BEGIN IMMEDIATE")
        exec(body() ? "COMMIT" : "ROLLBACK")
    }

    /// `WAL_CHECKPOINT(TRUNCATE)` — collapse the WAL into the main DB
    /// before a snapshot copy / upload.
    public func checkpoint() {
        exec("PRAGMA wal_checkpoint(TRUNCATE);")
    }
}
