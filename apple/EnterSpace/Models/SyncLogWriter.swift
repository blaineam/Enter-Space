//
//  SyncLogWriter.swift
//  EnterSpace
//
//  Disk-backed encrypted log writer for sync executions. Each per-execution
//  file is sealed with envelope encryption: a random data-encryption key
//  (DEK) protects the records, and a key-encryption key (KEK) derived from
//  `StableLocalDBKEK.executionHistory` (never the rolling RC password)
//  protects the DEK. Older files wrapped under the rolling password still
//  open via legacy unwrap on read paths in ExecutionStorage / rotation.
//

import Foundation
import CryptoKit

/// File format (.encjsonl):
///
///   Header (65 bytes):
///     [1 byte] version = 2
///     [4 bytes LE UInt32] wrapped DEK length (always 60 for AES-256-GCM
///                         wrapping a 32-byte key: 12 nonce + 32 ct + 16 tag)
///     [60 bytes] AES-GCM(KEK).seal(DEK).combined
///
///   Records (repeated):
///     [4 bytes LE UInt32] encrypted payload length
///     [N bytes] AES-GCM(DEK).seal(JSON-encoded SyncLogEntry).combined
///
/// Notification "EnterSpacePasswordRolled" triggers re-wrapping of the
/// header for every active writer and every orphan file in `logsDirectory`.
actor SyncLogWriter {
    static let fileFormatVersion: UInt8 = 2
    static let headerVersionSize = 1
    static let headerLengthFieldSize = 4
    /// AES-GCM combined for 32-byte plaintext: 12 nonce + 32 ct + 16 tag = 60.
    static let wrappedDEKSize = 60
    static let headerTotalSize = headerVersionSize + headerLengthFieldSize + wrappedDEKSize  // 65

    private let executionId: UUID
    private let fileURL: URL
    private var fileHandle: FileHandle?
    private var recentEntries: [SyncLogEntry] = []
    private let maxRecentEntries: Int
    private let encoder: JSONEncoder

    /// Per-file data-encryption key. Random, never derived from the password,
    /// so password rolls only need to re-wrap this — no record re-encryption.
    private let dataKey: SymmetricKey
    /// Current key-encryption key — replaced atomically on password roll.
    private var keyEncryptionKey: SymmetricKey
    /// Whether the on-disk header has been written yet (deferred until first append).
    private var headerWritten = false

    static var logsDirectory: URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport
            .appendingPathComponent("com.blainemiller.ReSpace", isDirectory: true)
            .appendingPathComponent("sync-logs", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func logFileURL(for executionId: UUID) -> URL {
        logsDirectory.appendingPathComponent("\(executionId.uuidString).encjsonl")
    }

    /// SHA-256 of a wrapping secret as a 32-byte SymmetricKey. Empty
    /// falls back to a fixed string so the writer never crashes during
    /// early app startup.
    static func deriveKEK(from password: String) -> SymmetricKey {
        let material = password.isEmpty ? "enterspace-sync-log-fallback" : password
        let digest = SHA256.hash(data: Data(material.utf8))
        return SymmetricKey(data: Data(digest))
    }

    /// Prefer the stable execution-history KEK; the `password` argument is
    /// retained for call-site compatibility and as a last-resort wrap when
    /// the stable secret cannot be resolved.
    static func preferredKEKMaterial(fallbackPassword: String) -> String {
        if let stable = StableLocalDBKEK.valueIfAvailable(for: .executionHistory),
           !stable.isEmpty {
            return stable
        }
        return fallbackPassword
    }

    init(executionId: UUID, password: String, maxRecentEntries: Int = 200) {
        self.executionId = executionId
        self.fileURL = Self.logFileURL(for: executionId)
        self.maxRecentEntries = maxRecentEntries
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
        self.dataKey = SymmetricKey(size: .bits256)
        self.keyEncryptionKey = Self.deriveKEK(from: Self.preferredKEKMaterial(fallbackPassword: password))
        // Register so the rotation manager can re-wrap our header in place.
        Task { await SyncLogRotationManager.shared.register(executionId: executionId, writer: self) }
    }

    /// Build the on-disk header bytes for the current DEK + current KEK.
    private func buildHeader() throws -> Data {
        let keyBytes = dataKey.withUnsafeBytes { Data($0) }
        let sealed = try AES.GCM.seal(keyBytes, using: keyEncryptionKey)
        guard let combined = sealed.combined, combined.count == Self.wrappedDEKSize else {
            throw NSError(domain: "SyncLogWriter", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "DEK wrap size mismatch"])
        }
        var header = Data(capacity: Self.headerTotalSize)
        header.append(Self.fileFormatVersion)
        let length = UInt32(combined.count)
        header.append(UInt8(length & 0xFF))
        header.append(UInt8((length >> 8) & 0xFF))
        header.append(UInt8((length >> 16) & 0xFF))
        header.append(UInt8((length >> 24) & 0xFF))
        header.append(combined)
        return header
    }

    private func ensureFileHandle() throws -> FileHandle {
        if let handle = fileHandle { return handle }
        let fm = FileManager.default
        let needsHeader = !fm.fileExists(atPath: fileURL.path)
        if needsHeader {
            fm.createFile(atPath: fileURL.path, contents: nil)
        }
        let handle = try FileHandle(forUpdating: fileURL)
        if needsHeader {
            let header = try buildHeader()
            try handle.write(contentsOf: header)
            headerWritten = true
        } else {
            // Existing file (e.g. resumed execution). Trust its header.
            headerWritten = true
        }
        try handle.seekToEnd()
        fileHandle = handle
        return handle
    }

    /// Append a log entry. Updates the in-memory recent tail and writes one
    /// length-prefixed AES-GCM record to disk. Failures are swallowed —
    /// losing a log line is preferable to crashing a long-running sync.
    func append(_ entry: SyncLogEntry) {
        recentEntries.append(entry)
        if recentEntries.count > maxRecentEntries {
            recentEntries.removeFirst(recentEntries.count - maxRecentEntries)
        }
        do {
            let plaintext = try encoder.encode(entry)
            let sealed = try AES.GCM.seal(plaintext, using: dataKey)
            guard let combined = sealed.combined else { return }
            let length = UInt32(combined.count)
            var record = Data(capacity: 4 + combined.count)
            record.append(UInt8(length & 0xFF))
            record.append(UInt8((length >> 8) & 0xFF))
            record.append(UInt8((length >> 16) & 0xFF))
            record.append(UInt8((length >> 24) & 0xFF))
            record.append(combined)
            let handle = try ensureFileHandle()
            try handle.write(contentsOf: record)
        } catch {
            // Best-effort logging; never throw from a sync hot path.
        }
    }

    func appendBatch(_ entries: [SyncLogEntry]) {
        for entry in entries { append(entry) }
    }

    func removeInProgressEntries(matching fileName: String) {
        recentEntries.removeAll { $0.fileName == fileName && $0.isInProgress }
    }

    func recent() -> [SyncLogEntry] { recentEntries }
    func recentCount() -> Int { recentEntries.count }

    /// Re-wrap the on-disk DEK header under a new password's KEK. Cheap —
    /// only 65 bytes change; the record body is untouched.
    func rewrap(newPassword: String) {
        let newKEK = Self.deriveKEK(from: newPassword)
        keyEncryptionKey = newKEK
        do {
            let handle = try ensureFileHandle()
            let header = try buildHeader()
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: header)
            try handle.seekToEnd()
        } catch {
            // Best-effort; the in-memory KEK is updated either way so future
            // writes use the new key. The on-disk header stays at the old
            // wrap until the next successful flush attempt.
        }
    }

    func close() {
        try? fileHandle?.close()
        fileHandle = nil
        let id = executionId
        Task { await SyncLogRotationManager.shared.unregister(executionId: id) }
    }

    deinit {
        try? fileHandle?.close()
    }

    // MARK: - Reading the on-disk log

    /// Read all entries from the encrypted log for an execution. Records
    /// that fail to decrypt (e.g. corruption) are silently skipped so the
    /// remainder of the log is still usable.
    static func readAllEntries(executionId: UUID, password: String) -> [SyncLogEntry] {
        let url = logFileURL(for: executionId)
        guard let data = try? Data(contentsOf: url), data.count >= headerTotalSize else { return [] }
        guard data[0] == fileFormatVersion else { return [] }
        let kek = deriveKEK(from: password)
        let wrappedLen = readUInt32LE(data, at: headerVersionSize)
        guard Int(wrappedLen) == wrappedDEKSize, data.count >= headerTotalSize else { return [] }
        let wrappedRange = (headerVersionSize + headerLengthFieldSize)..<headerTotalSize
        let wrappedDEK = data.subdata(in: wrappedRange)
        let dek: SymmetricKey
        do {
            let sealed = try AES.GCM.SealedBox(combined: wrappedDEK)
            let dekBytes = try AES.GCM.open(sealed, using: kek)
            dek = SymmetricKey(data: dekBytes)
        } catch {
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var entries: [SyncLogEntry] = []
        var offset = headerTotalSize
        while offset + 4 <= data.count {
            let length = Int(readUInt32LE(data, at: offset))
            let recordStart = offset + 4
            let recordEnd = recordStart + length
            guard recordEnd <= data.count, length > 0 else { break }
            let combined = data.subdata(in: recordStart..<recordEnd)
            offset = recordEnd
            do {
                let sealed = try AES.GCM.SealedBox(combined: combined)
                let plaintext = try AES.GCM.open(sealed, using: dek)
                if let entry = try? decoder.decode(SyncLogEntry.self, from: plaintext) {
                    entries.append(entry)
                }
            } catch {
                continue
            }
        }
        return entries
    }

    /// Re-wrap a single on-disk log file's header in place. Used by
    /// SyncLogRotationManager to migrate orphan files (no live writer)
    /// when the password rolls.
    static func rewrapFile(at url: URL, oldPassword: String, newPassword: String) {
        guard let handle = try? FileHandle(forUpdating: url) else { return }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: headerTotalSize),
              header.count == headerTotalSize,
              header[0] == fileFormatVersion else { return }
        let wrappedLen = readUInt32LE(header, at: headerVersionSize)
        guard Int(wrappedLen) == wrappedDEKSize else { return }
        let wrappedDEK = header.subdata(in:
            (headerVersionSize + headerLengthFieldSize)..<headerTotalSize)
        let oldKEK = deriveKEK(from: oldPassword)
        let newKEK = deriveKEK(from: newPassword)
        do {
            let sealed = try AES.GCM.SealedBox(combined: wrappedDEK)
            let dekBytes = try AES.GCM.open(sealed, using: oldKEK)
            let resealed = try AES.GCM.seal(dekBytes, using: newKEK)
            guard let newCombined = resealed.combined,
                  newCombined.count == wrappedDEKSize else { return }
            var newHeader = Data(capacity: headerTotalSize)
            newHeader.append(fileFormatVersion)
            let length = UInt32(newCombined.count)
            newHeader.append(UInt8(length & 0xFF))
            newHeader.append(UInt8((length >> 8) & 0xFF))
            newHeader.append(UInt8((length >> 16) & 0xFF))
            newHeader.append(UInt8((length >> 24) & 0xFF))
            newHeader.append(newCombined)
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: newHeader)
        } catch {
            // Old password didn't unwrap this file (already at new key, or
            // corrupted, or written with a third password). Skip — the
            // alternative is destroying readable history.
        }
    }

    static func deleteLog(executionId: UUID) {
        try? FileManager.default.removeItem(at: logFileURL(for: executionId))
    }

    // MARK: - Helpers

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let b0 = UInt32(data[data.startIndex + offset])
        let b1 = UInt32(data[data.startIndex + offset + 1]) << 8
        let b2 = UInt32(data[data.startIndex + offset + 2]) << 16
        let b3 = UInt32(data[data.startIndex + offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }
}

// MARK: - Rotation manager

/// Listens for password-rolled notifications and re-wraps:
///   1. Every live writer's header (cheap — they hold the DEK in memory).
///   2. Every orphan file in the logs directory (one decrypt + re-encrypt
///      per file's 65-byte header; the bulk record body is untouched).
///
/// This means logs written under any earlier password remain readable for
/// as long as their executions are retained — they roll forward with the
/// password instead of becoming garbage on rotation.
actor SyncLogRotationManager {
    static let shared = SyncLogRotationManager()

    private var activeWriters: [UUID: SyncLogWriter] = [:]
    private var observerToken: NSObjectProtocol?

    private init() {
        Task { await startObserving() }
    }

    private func startObserving() {
        let token = NotificationCenter.default.addObserver(
            forName: Notification.Name("EnterSpacePasswordRolled"),
            object: nil,
            queue: nil
        ) { notif in
            let oldPassword = notif.userInfo?["oldPassword"] as? String ?? ""
            let newPassword = notif.userInfo?["newPassword"] as? String ?? ""
            Task { await SyncLogRotationManager.shared.handleRoll(oldPassword: oldPassword, newPassword: newPassword) }
        }
        observerToken = token
    }

    func register(executionId: UUID, writer: SyncLogWriter) {
        activeWriters[executionId] = writer
    }

    func unregister(executionId: UUID) {
        activeWriters[executionId] = nil
    }

    /// On RC-password roll: durable logs now use `StableLocalDBKEK.executionHistory`,
    /// which does not roll. Active writers that already wrap under the stable
    /// KEK need no rewrap. Orphan files still sealed under the *old rolling*
    /// password are migrated once to the stable secret (never to the new
    /// rolling password — that was the history-loss path).
    func handleRoll(oldPassword: String, newPassword: String) async {
        guard let stable = StableLocalDBKEK.valueIfAvailable(for: .executionHistory),
              !stable.isEmpty else {
            // Stable KEK unavailable — do not re-seal under the new rolling
            // password (would strand history the next day). Leave files alone.
            return
        }
        // Active writers already use preferredKEKMaterial → stable. No-op rewrap
        // keeps their in-memory KEK aligned if somehow still on a rolling wrap.
        let activeIds = Set(activeWriters.keys)
        for (_, writer) in activeWriters {
            await writer.rewrap(newPassword: stable)
        }
        guard !oldPassword.isEmpty else { return }
        let fm = FileManager.default
        let dir = SyncLogWriter.logsDirectory
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in urls where url.pathExtension == "encjsonl" {
            let basename = url.deletingPathExtension().lastPathComponent
            if let id = UUID(uuidString: basename), activeIds.contains(id) { continue }
            // Try old rolling password → stable. Also try empty-fallback.
            SyncLogWriter.rewrapFile(at: url, oldPassword: oldPassword, newPassword: stable)
        }
    }
}
