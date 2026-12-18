//
//  DoppelDownloadCache.swift
//  EnterSpaceShared
//
//  Manages the temp-file download lifecycle for Doppel's perceptual hashers.
//
//  Hashing remote files (image pHash / video frames / audio fingerprints)
//  requires the actual bytes, so we have to download them first. To keep
//  network and disk usage bounded:
//
//    - At most `maxConcurrent` (default 4) downloads are in flight at once.
//    - Each download lands in a session-unique scratch dir under tmpDir;
//      the scratch dir is wiped wholesale when `purge()` is called (and at
//      scanner shutdown). Individual files can be removed sooner via
//      `consume`.
//    - Computed hashes are cached in-memory, keyed by
//      (remote, path, modTime, size). Re-running the same scan does not
//      re-download files whose modTime + size haven't changed.
//
//  The cache is process-local — it does NOT persist across app restarts.
//  Persisting hashes would buy us a lot but would also need versioning,
//  invalidation on backend changes, and would complicate the scanner's
//  cancellation guarantees. Out of scope for v2.
//

import Foundation
import os.log
import SQLite3
import CryptoKit

/// Builds the on-disk path of a listing entry under an alias remote's local
/// folder. Listing paths come from the storage, so one with a ".." component
/// is refused instead of being followed out of that folder.
nonisolated enum DoppelAliasPath {
    static func join(base: String, relative: String) -> String? {
        if relative.isEmpty { return base }
        if relative.split(separator: "/", omittingEmptySubsequences: false).contains("..") { return nil }
        return "\(base)/\(relative)"
    }
}

private let cacheLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "DoppelDownload")

// MARK: - Cache key

/// Identity of a remote file for caching purposes. modTime + size narrow
/// false-cache-hits dramatically — same path with a different size or modTime
/// is treated as a different file.
public struct DoppelHashCacheKey: Hashable, Sendable {
    public let remote: String
    public let path: String
    public let modTime: Date?
    public let size: Int64

    public init(remote: String, path: String, modTime: Date?, size: Int64) {
        self.remote = remote
        self.path = path
        self.modTime = modTime
        self.size = size
    }
}

// MARK: - Download manager

/// Bounded-concurrency downloader for Doppel hashing.
/// Single instance per scan; not designed to be shared across overlapping scans.
public final class DoppelDownloadManager: @unchecked Sendable {

    /// Cap on simultaneous downloads / fingerprint passes. 4 is the
    /// historical default that visual (image pHash) and exact scans run
    /// on; audio's heavier-per-file decode is bounded separately via the
    /// TaskGroup's `.utility` priority instead of cutting concurrency
    /// here, so we don't slow down the cheap modes.
    public static let maxConcurrent = 4

    private let semaphore = AsyncSemaphore(value: maxConcurrent)
    private let tmpRoot: URL
    private let lock = NSLock()
    private var inFlight: [String: Task<URL?, Never>] = [:]

    public init() {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("doppel-perceptual", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.tmpRoot = base
        cacheLogger.debug("[DoppelDownload] scratch dir: \(LogRedaction.name(base.path), privacy: .public)")
    }

    deinit {
        purge()
    }

    /// Wipe the entire scratch directory. Safe to call multiple times.
    public func purge() {
        try? FileManager.default.removeItem(at: tmpRoot)
    }

    /// Download `path` from `remote` into a temp file and return the local URL.
    /// Returns nil on download failure. Coalesces concurrent requests for the
    /// same key — second caller waits on the first's task.
    public func download(remote: String, path: String) async -> URL? {
        let key = "\(remote)|\(path)"
        // Check-or-create atomically under the lock, returning the
        // existing-or-newly-spawned task. NSLock.withLock keeps the
        // critical section synchronous so Swift 6's "lock unavailable
        // from async contexts" warnings stay silent.
        let task = lock.withLock { () -> Task<URL?, Never> in
            if let existing = inFlight[key] { return existing }
            let new = Task<URL?, Never> { [weak self] in
                guard let self else { return nil }
                return await self.runDownloadTaskBody(remote: remote, path: path)
            }
            inFlight[key] = new
            return new
        }
        let result = await task.value
        lock.withLock { inFlight[key] = nil }
        return result
    }

    private func runDownloadTaskBody(remote: String, path: String) async -> URL? {
        // FAST PATH: if `remote` is an rclone alias whose target is a
        // local folder (the very common case for users browsing their
        // own iCloud Drive / Documents via an alias remote), there is
        // nothing to download — the bytes already live on disk.
        if let aliasRoot = DirectRcloneInterface.shared.localPathForAliasRemote(remote) {
            var rel = path
            while rel.hasPrefix("/") { rel.removeFirst() }
            let base = aliasRoot.hasSuffix("/") ? String(aliasRoot.dropLast()) : aliasRoot
            let aliasLeading = "\(remote)/"
            if rel.hasPrefix(aliasLeading) { rel = String(rel.dropFirst(aliasLeading.count)) }
            // Collapse a doubled scan-root prefix. Some upstream listers
            // return the scan root prepended onto every result, and our
            // earlier exact-match path-builders also re-add the scan root,
            // resulting in `Foo/Bar/Foo/Bar/file.mp3`. Detect the doubled
            // prefix and strip the duplicate.
            let halfLen = rel.count / 2
            if halfLen > 0 {
                let half = String(rel.prefix(halfLen))
                if rel.hasPrefix(half + "/" + half + "/") || rel.hasPrefix(half + half) {
                    rel = String(rel.dropFirst(half.count + 1))
                }
            }
            // A listing entry with a ".." component could name a file outside
            // the alias folder; such an entry never takes the local fast path.
            if let fullPath = DoppelAliasPath.join(base: base, relative: rel),
               FileManager.default.fileExists(atPath: fullPath) {
                return URL(fileURLWithPath: fullPath)
            }
            let fullPath = DoppelAliasPath.join(base: base, relative: rel) ?? "(outside the alias folder)"
            // Only log when fast-path FAILS — successes are fast and
            // routine; logging every one drowns the unified log.
            print("📥 [DoppelDownload] fast-path miss: aliasRoot='\(aliasRoot)' rel='\(rel)' fullPath='\(fullPath)' (does not exist)")
        }

        await self.semaphore.wait()
        defer { Task { await self.semaphore.signal() } }

        // Generate a unique temp path; preserve extension so AVFoundation
        // sniffing works (e.g. .mp4 → MPEG-4 demuxer).
        let ext = (path as NSString).pathExtension
        let local = self.tmpRoot
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(ext)

        do {
            try await DirectRcloneInterface.shared.downloadFile(
                remote: remote,
                remotePath: path,
                localPath: local.path
            )
            if FileManager.default.fileExists(atPath: local.path) {
                return local
            } else {
                cacheLogger.debug("[DoppelDownload] downloadFile returned without writing: \(LogRedaction.name(path), privacy: .public)")
                print("📥 [DoppelDownload] downloadFile returned without writing: \(path)")
                return nil
            }
        } catch {
            cacheLogger.debug("[DoppelDownload] download failed for \(LogRedaction.name(path), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            print("📥 [DoppelDownload] download failed for \(path): \(error.localizedDescription)")
            return nil
        }
    }

    /// Delete a previously-downloaded temp file. Used to bound disk usage —
    /// callers should consume each downloaded file as soon as the hash is
    /// computed.
    public func discard(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - In-memory hash caches

/// Caches of computed hashes, keyed by (remote, path, modTime, size).
/// Hot in-memory layer + persistent on-disk JSON layer so a re-scan after
/// app restart is free for files whose modTime+size haven't changed.
/// Disk persistence buys huge wins on big remote folders that would
/// otherwise re-download megabytes per file on every scan.
public final class DoppelHashStore: @unchecked Sendable {

    private let lock = NSLock()
    /// Hot in-memory mirror — cheap O(1) reads during a scan. Disk persistence
    /// is delta-only: each set() does a single SQLite UPSERT (~10–100 µs)
    /// instead of re-encoding the entire envelope (the previous JSON model
    /// was costing seconds during long scans because every set() rewrote
    /// every other entry).
    private var images: [DoppelHashCacheKey: DoppelPHash] = [:]
    private var videos: [DoppelHashCacheKey: DoppelVideoHash] = [:]
    private var audios: [DoppelHashCacheKey: DoppelAudioFingerprint] = [:]
    private var mediaInfos: [DoppelHashCacheKey: DoppelMediaInfo] = [:]

    /// SQLite handle. nil only if open failed; in that case the in-memory
    /// cache still works, just isn't persisted.
    private var db: OpaquePointer?

    /// Per-store random data-encryption key. Encrypts every record body.
    /// Stays the same across password rotations — only the small wrapped-
    /// DEK header in the `meta` table needs to be re-encrypted on rotation,
    /// which is microseconds regardless of how many cached entries exist.
    private var dataKey: SymmetricKey

    public init() {
        // Bootstrap: open the DB, load (or generate) the wrapped DEK.
        // dataKey is replaced inside openDatabase() once we read or create
        // the wrapped header — this temporary value is just so the property
        // is non-optional during init.
        self.dataKey = SymmetricKey(size: .bits256)
        openDatabase()
        loadFromDisk()
        // No password-roll observer: KEK is StableLocalDBKEK.doppelHash and
        // never rolls. Older DBs wrapped under the RC password migrate once
        // on open via the legacy key list.
    }

    deinit {
        if let db = db { sqlite3_close_v2(db) }
    }

    /// SHA-256 of a wrapping secret as the KEK. Same derivation as
    /// EncryptedSQLiteStore so legacy rolling-password wraps still open.
    private static func deriveKEK(from password: String) -> SymmetricKey {
        let material = password.isEmpty ? "encrypted-sqlite-store-fallback-kek" : password
        return SymmetricKey(data: Data(SHA256.hash(data: Data(material.utf8))))
    }

    public func image(for key: DoppelHashCacheKey) -> DoppelPHash? {
        lock.lock(); defer { lock.unlock() }
        return images[key]
    }
    public func setImage(_ h: DoppelPHash, for key: DoppelHashCacheKey) {
        lock.lock(); images[key] = h; lock.unlock()
        persistImage(h, for: key)
    }

    public func video(for key: DoppelHashCacheKey) -> DoppelVideoHash? {
        lock.lock(); defer { lock.unlock() }
        return videos[key]
    }
    public func setVideo(_ h: DoppelVideoHash, for key: DoppelHashCacheKey) {
        lock.lock(); videos[key] = h; lock.unlock()
        persistVideo(h, for: key)
    }

    public func audio(for key: DoppelHashCacheKey) -> DoppelAudioFingerprint? {
        lock.lock(); defer { lock.unlock() }
        return audios[key]
    }
    public func setAudio(_ h: DoppelAudioFingerprint, for key: DoppelHashCacheKey) {
        lock.lock(); audios[key] = h; lock.unlock()
        persistAudio(h, for: key)
    }

    public func mediaInfo(for key: DoppelHashCacheKey) -> DoppelMediaInfo? {
        lock.lock(); defer { lock.unlock() }
        return mediaInfos[key]
    }
    public func setMediaInfo(_ info: DoppelMediaInfo, for key: DoppelHashCacheKey) {
        lock.lock(); mediaInfos[key] = info; lock.unlock()
        persistMediaInfo(info, for: key)
    }

    // MARK: - Disk persistence (SQLite, AES-GCM-wrapped values)

    /// Schema: a single `entries` table covering all four types. The hash
    /// kind is encoded in the `kind` column so a single statement-prepared
    /// insert path is reused. Values are AES-GCM-sealed JSON.
    ///
    /// `key_hash` is a deterministic SHA-256 fingerprint of (remote, path,
    /// modTime, size) — small fixed-size primary key that lets us look up
    /// without ever indexing the user's plaintext path on disk.
    private struct EncodedKey: Codable {
        let remote: String
        let path: String
        let modTime: Date?
        let size: Int64
    }

    private static let schemaVersion = 1
    /// Bumping this invalidates ALL persisted hashes — recompute happens on
    /// next scan. Use when the on-disk format / hash algorithm changes in
    /// an incompatible way.
    private static let formatGeneration = 7

    private static var diskCacheURL: URL? {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        return caches?.appendingPathComponent("DoppelHashCache.sqlite")
    }

    private func openDatabase() {
        guard let url = Self.diskCacheURL else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, handle != nil else {
            cacheLogger.error("[DoppelHashStore] Failed to open SQLite at \(LogRedaction.name(url.path), privacy: .public)")
            return
        }
        sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
        sqlite3_exec(handle, "PRAGMA temp_store=MEMORY;", nil, nil, nil)
        let create = """
        CREATE TABLE IF NOT EXISTS entries (
            kind INTEGER NOT NULL,
            key_hash BLOB NOT NULL,
            value BLOB NOT NULL,
            PRIMARY KEY (kind, key_hash)
        );
        CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v BLOB);
        """
        sqlite3_exec(handle, create, nil, nil, nil)

        // Enforce format generation. If the on-disk file was written by an
        // older format (or by a previous build that didn't have the wrapped
        // DEK), wipe entries + reset the DEK rather than risk decryption
        // failures cascading.
        let expected = Int64(Self.formatGeneration)
        var readGen: Int64 = 0
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "SELECT v FROM meta WHERE k = 'format_generation'", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                readGen = sqlite3_column_int64(stmt, 0)
            }
        }
        sqlite3_finalize(stmt)
        if readGen != expected {
            sqlite3_exec(handle, "DELETE FROM entries", nil, nil, nil)
            sqlite3_exec(handle, "DELETE FROM meta WHERE k = 'wrapped_dek'", nil, nil, nil)
            var setGen: OpaquePointer?
            if sqlite3_prepare_v2(handle, "INSERT OR REPLACE INTO meta(k, v) VALUES ('format_generation', ?)", -1, &setGen, nil) == SQLITE_OK {
                sqlite3_bind_int64(setGen, 1, expected)
                _ = sqlite3_step(setGen)
            }
            sqlite3_finalize(setGen)
        }

        // Resolve the wrapped DEK under the STABLE doppel-hash KEK, with
        // legacy rolling-password unwrap for pre-migration files. Never wipe
        // on a failed unwrap when the stable KEK is merely unavailable —
        // leave the handle open for in-memory use only and keep the file.
        guard case .ready(let stableSecret) = StableLocalDBKEK.resolve(for: .doppelHash),
              !stableSecret.isEmpty else {
            cacheLogger.error("[DoppelHashStore] stable KEK unavailable — disk cache not used this session")
            sqlite3_close_v2(handle)
            return
        }
        let stableKEK = Self.deriveKEK(from: stableSecret)
        if let existing = readWrappedDEK(handle: handle) {
            if let unwrapped = unwrap(existing, with: stableKEK) {
                self.dataKey = SymmetricKey(data: unwrapped)
            } else {
                // Migration: try rolling password + history + empty-fallback.
                var unwrappedData: Data?
                for legacy in StableLocalDBKEK.legacyRollingPasswords() + [""] {
                    let legacyKEK = Self.deriveKEK(from: legacy)
                    if let u = unwrap(existing, with: legacyKEK) {
                        unwrappedData = u
                        break
                    }
                }
                if let unwrappedData {
                    self.dataKey = SymmetricKey(data: unwrappedData)
                    // Re-wrap under the stable KEK once. Never rewrap back to RC password.
                    writeWrappedDEK(self.dataKey, kek: stableKEK, handle: handle)
                    cacheLogger.info("[DoppelHashStore] migrated DEK from rolling password → stable KEK")
                } else {
                    // True unknown key. Entries are regenerable — wipe only now.
                    cacheLogger.info("[DoppelHashStore] Wrapped DEK unreadable under stable+legacy KEKs — wiping regenerable cache")
                    sqlite3_exec(handle, "DELETE FROM entries", nil, nil, nil)
                    let fresh = SymmetricKey(size: .bits256)
                    self.dataKey = fresh
                    writeWrappedDEK(fresh, kek: stableKEK, handle: handle)
                }
            }
        } else {
            let fresh = SymmetricKey(size: .bits256)
            self.dataKey = fresh
            writeWrappedDEK(fresh, kek: stableKEK, handle: handle)
        }
        self.db = handle
    }

    private func readWrappedDEK(handle: OpaquePointer?) -> Data? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT v FROM meta WHERE k = 'wrapped_dek'", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let blobPtr = sqlite3_column_blob(stmt, 0) else { return nil }
        let n = Int(sqlite3_column_bytes(stmt, 0))
        return Data(bytes: blobPtr, count: n)
    }

    @discardableResult
    private func writeWrappedDEK(_ dek: SymmetricKey, kek: SymmetricKey, handle: OpaquePointer?) -> Bool {
        let dekBytes = dek.withUnsafeBytes { Data($0) }
        guard let sealed = try? AES.GCM.seal(dekBytes, using: kek),
              let combined = sealed.combined else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "INSERT OR REPLACE INTO meta(k, v) VALUES ('wrapped_dek', ?)", -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        return combined.withUnsafeBytes { raw -> Bool in
            sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), Self.SQLITE_TRANSIENT_DESTRUCTOR)
            return sqlite3_step(stmt) == SQLITE_DONE
        }
    }

    private func unwrap(_ wrapped: Data, with kek: SymmetricKey) -> Data? {
        guard let sealed = try? AES.GCM.SealedBox(combined: wrapped) else { return nil }
        return try? AES.GCM.open(sealed, using: kek)
    }

    private func keyHash(_ k: DoppelHashCacheKey) -> Data {
        // Fixed-format string -> SHA-256, so plaintext path never lives in
        // the index. Modtime is millisecond-resolution to match what we get
        // from rclone listings.
        let modMs: Int64 = k.modTime.map { Int64($0.timeIntervalSince1970 * 1000) } ?? -1
        let s = "\(k.remote)\u{0}\(k.path)\u{0}\(modMs)\u{0}\(k.size)"
        let digest = SHA256.hash(data: Data(s.utf8))
        return Data(digest)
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

    /// Encoded JSON payload — includes the original key so we can rebuild
    /// the in-memory dict on load without having to keep plaintext paths
    /// in the SQLite key column.
    private struct StoredImage: Codable { let key: EncodedKey; let bits: UInt64 }
    private struct StoredVideo: Codable { let key: EncodedKey; let start: UInt64; let end: UInt64 }
    private struct StoredAudio: Codable { let key: EncodedKey; let words: [UInt64] }
    private struct StoredMediaInfo: Codable { let key: EncodedKey; let info: DoppelMediaInfo }

    private static let kindImage: Int32 = 1
    private static let kindVideo: Int32 = 2
    private static let kindAudio: Int32 = 3
    private static let kindMediaInfo: Int32 = 4

    private static let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func upsert(kind: Int32, key: DoppelHashCacheKey, value: Data) {
        guard let db = db, let encrypted = encrypt(value) else { return }
        let kh = keyHash(key)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "INSERT OR REPLACE INTO entries(kind, key_hash, value) VALUES (?, ?, ?)",
            -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, kind)
        kh.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(raw.count), Self.SQLITE_TRANSIENT_DESTRUCTOR)
        }
        encrypted.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 3, raw.baseAddress, Int32(raw.count), Self.SQLITE_TRANSIENT_DESTRUCTOR)
        }
        _ = sqlite3_step(stmt)
    }

    private func persistImage(_ h: DoppelPHash, for key: DoppelHashCacheKey) {
        let payload = StoredImage(key: encode(key), bits: h.bits)
        if let data = try? JSONEncoder().encode(payload) {
            upsert(kind: Self.kindImage, key: key, value: data)
        }
    }

    private func persistVideo(_ h: DoppelVideoHash, for key: DoppelHashCacheKey) {
        let payload = StoredVideo(key: encode(key), start: h.start.bits, end: h.end.bits)
        if let data = try? JSONEncoder().encode(payload) {
            upsert(kind: Self.kindVideo, key: key, value: data)
        }
    }

    private func persistAudio(_ h: DoppelAudioFingerprint, for key: DoppelHashCacheKey) {
        let payload = StoredAudio(key: encode(key), words: h.words)
        if let data = try? JSONEncoder().encode(payload) {
            upsert(kind: Self.kindAudio, key: key, value: data)
        }
    }

    private func persistMediaInfo(_ info: DoppelMediaInfo, for key: DoppelHashCacheKey) {
        let payload = StoredMediaInfo(key: encode(key), info: info)
        if let data = try? JSONEncoder().encode(payload) {
            upsert(kind: Self.kindMediaInfo, key: key, value: data)
        }
    }

    private func encode(_ k: DoppelHashCacheKey) -> EncodedKey {
        EncodedKey(remote: k.remote, path: k.path, modTime: k.modTime, size: k.size)
    }
    private func decode(_ k: EncodedKey) -> DoppelHashCacheKey {
        DoppelHashCacheKey(remote: k.remote, path: k.path, modTime: k.modTime, size: k.size)
    }

    private func loadFromDisk() {
        guard let db = db else { return }
        var i: [DoppelHashCacheKey: DoppelPHash] = [:]
        var v: [DoppelHashCacheKey: DoppelVideoHash] = [:]
        var a: [DoppelHashCacheKey: DoppelAudioFingerprint] = [:]
        var m: [DoppelHashCacheKey: DoppelMediaInfo] = [:]

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "SELECT kind, value FROM entries", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        let decoder = JSONDecoder()
        while sqlite3_step(stmt) == SQLITE_ROW {
            let kind = sqlite3_column_int(stmt, 0)
            guard let blobPtr = sqlite3_column_blob(stmt, 1) else { continue }
            let blobLen = Int(sqlite3_column_bytes(stmt, 1))
            let blob = Data(bytes: blobPtr, count: blobLen)
            guard let plaintext = decrypt(blob) else { continue }
            switch kind {
            case Self.kindImage:
                if let s = try? decoder.decode(StoredImage.self, from: plaintext) {
                    i[decode(s.key)] = DoppelPHash(bits: s.bits)
                }
            case Self.kindVideo:
                if let s = try? decoder.decode(StoredVideo.self, from: plaintext) {
                    v[decode(s.key)] = DoppelVideoHash(
                        start: DoppelPHash(bits: s.start),
                        end: DoppelPHash(bits: s.end))
                }
            case Self.kindAudio:
                if let s = try? decoder.decode(StoredAudio.self, from: plaintext) {
                    a[decode(s.key)] = DoppelAudioFingerprint(words: s.words)
                }
            case Self.kindMediaInfo:
                if let s = try? decoder.decode(StoredMediaInfo.self, from: plaintext) {
                    m[decode(s.key)] = s.info
                }
            default:
                break
            }
        }
        lock.lock()
        self.images = i
        self.videos = v
        self.audios = a
        self.mediaInfos = m
        lock.unlock()
        cacheLogger.info("[DoppelHashStore] Loaded from disk (SQLite, AES-GCM): \(i.count) image, \(v.count) video, \(a.count) audio, \(m.count) info")
    }
}

// AsyncSemaphore is provided by Rclone.swift — re-using it keeps the
// concurrency primitive count down. We pass `value: maxConcurrent` to bound
// the simultaneous downloads at the same default the rest of the app uses
// for parallel rclone RC requests.
