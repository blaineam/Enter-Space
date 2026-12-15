//
//  ExecutionStorage.swift
//  Enter Space
//
//  File-based storage for sync execution history. Each execution is a
//  single JSON record serialized to disk under
//  `Application Support/com.blainemiller.ReSpace/executions/<uuid>.json`
//  and AES-256-GCM encrypted with a KEK derived from the rolling app
//  shared password — matching SyncLogWriter's KEK scheme so a single
//  password covers both the per-execution log files and the rolled-up
//  execution metadata. Without encryption, the on-disk JSON would leak
//  sensitive `fileName` values from `logEntries[]` (every file the user
//  was syncing, in order).
//
//  File format ("v1 envelope"):
//      [1 byte] version = 0x01
//      [N bytes] AES-GCM(KEK).seal(JSON-encoded SyncExecution).combined
//
//  Plaintext files written by build 804 and earlier are migrated
//  transparently the first time they're read: decode, re-encrypt under
//  the current KEK, overwrite the file in place.
//

import Foundation
import CryptoKit

class ExecutionStorage {
    static let shared = ExecutionStorage()

    private let fileManager = FileManager.default
    private let maxStoredExecutions = 50 // Keep last 50 executions

    /// File format magic — first byte of any encrypted-v1 record. We use
    /// 0x01 (a control byte) so it can never collide with a JSON file
    /// which always starts with `{` (0x7B) or `[` (0x5B).
    private static let v1MagicByte: UInt8 = 0x01

    /// Test seam: when set, executions are read from and written to this
    /// directory instead of the app's Application Support folder, so a unit
    /// test that hosts a view over the history never touches (or quarantines)
    /// the owner's real records. Always nil in production.
    nonisolated(unsafe) static var directoryOverride: URL?

    private var storageURL: URL {
        if let override = Self.directoryOverride {
            try? fileManager.createDirectory(at: override, withIntermediateDirectories: true)
            return override
        }
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let appFolder = appSupport.appendingPathComponent("com.blainemiller.ReSpace", isDirectory: true)

        // Create directory if it doesn't exist
        try? fileManager.createDirectory(at: appFolder, withIntermediateDirectories: true)

        return appFolder.appendingPathComponent("executions", isDirectory: true)
    }

    private init() {
        // Create executions directory if it doesn't exist
        try? fileManager.createDirectory(at: storageURL, withIntermediateDirectories: true)

        // Subscribe to password rolls so existing files get re-wrapped
        // under the new KEK. Without this, the next save would use the
        // new KEK but every prior file would become unreadable.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePasswordRolled(_:)),
            name: Notification.Name("EnterSpacePasswordRolled"),
            object: nil
        )

        // Eager migration: any plaintext .json files left over from
        // build 804 or earlier get re-saved encrypted on first launch
        // with the new code. Runs off the main thread so app launch
        // isn't delayed by a folder full of legacy executions.
        Task.detached(priority: .utility) { [weak self] in
            self?.migratePlaintextFiles()
        }
    }

    // MARK: - Save/Load Executions

    func saveExecution(_ execution: SyncExecution) {
        // Consolidate fileChange-triggered executions: keep only one per day per sync.
        //
        // This used to call `loadAllExecutions()`, which decodes every stored
        // record IN FULL — including each one's `logEntries` array, one entry
        // per file that run touched. On a busy file-change watcher this ran per
        // debounce window and was a top contributor to the 17.8 GB footprint.
        // The scan only needs four scalar fields, so decode just those.
        if case .fileChange = execution.triggeredBy {
            for stale in staleFileChangeHeaders(syncId: execution.syncId,
                                                sameDayAs: execution.startDate)
            where stale.id != execution.id {
                deleteExecution(id: stale.id)
            }
        }

        let fileURL = storageURL.appendingPathComponent("\(execution.id.uuidString).json")

        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let plaintext = try encoder.encode(execution)
            let envelope = try sealEnvelope(plaintext, key: currentKEK())
            try envelope.write(to: fileURL)

            // Clean up old executions if we have too many
            cleanupOldExecutions()
        } catch {
            print("❌ Failed to save execution: \(error)")
        }
    }

    func loadAllExecutions() -> [SyncExecution] {
        do {
            let fileURLs = try fileManager.contentsOfDirectory(
                at: storageURL,
                includingPropertiesForKeys: [.creationDateKey],
                options: [.skipsHiddenFiles]
            )

            var executions: [SyncExecution] = []
            var undecryptable: [URL] = []
            var keyUnavailable = 0
            for fileURL in fileURLs where fileURL.pathExtension == "json" {
                switch decodeFile(at: fileURL) {
                case .decoded(let execution):
                    executions.append(execution)
                case .undecryptable:
                    undecryptable.append(fileURL)
                case .keyUnavailable:
                    keyUnavailable += 1
                case .unreadable:
                    break
                }
            }

            quarantineUndecryptable(undecryptable)
            if keyUnavailable > 0 {
                print("⏸️ \(keyUnavailable) execution record(s) could not be decrypted while the KEK was unavailable (keychain locked?) — left in place, will retry")
            }

            // Sort by start date, newest first
            return executions.sorted { $0.startDate > $1.startDate }
        } catch {
            print("❌ Failed to load executions: \(error)")
            return []
        }
    }

    func loadExecution(id: UUID) -> SyncExecution? {
        let fileURL = storageURL.appendingPathComponent("\(id.uuidString).json")
        switch decodeFile(at: fileURL) {
        case .decoded(let execution):
            return execution
        case .undecryptable:
            quarantineUndecryptable([fileURL])
            return nil
        case .keyUnavailable, .unreadable:
            return nil
        }
    }

    func deleteExecution(id: UUID) {
        let fileURL = storageURL.appendingPathComponent("\(id.uuidString).json")
        try? fileManager.removeItem(at: fileURL)
        SyncLogWriter.deleteLog(executionId: id)
    }

    // MARK: - Encryption helpers

    /// SHA-256 of a wrapping secret as a 32-byte SymmetricKey.
    /// Mirrors `SyncLogWriter.deriveKEK(from:)` exactly so a single
    /// secret unlocks both stores. Empty falls back to a fixed string
    /// only for true-empty legacy wraps.
    private static func deriveKEK(from password: String) -> SymmetricKey {
        let material = password.isEmpty ? "enterspace-sync-log-fallback" : password
        let digest = SHA256.hash(data: Data(material.utf8))
        return SymmetricKey(data: Data(digest))
    }

    /// Short-lived cache of the resolved wrapping key.
    ///
    /// `StableLocalDBKEK.resolve` is a synchronous Keychain
    /// `SecItemCopyMatching` — an XPC round-trip to securityd. `decodeFile`
    /// called it once PER FILE, so a single history scan fired ~50 blocking
    /// IPCs back to back; it was the single hottest stack in the 17.8 GB
    /// sample. The TTL is deliberately short so a Keychain unlock or a
    /// password roll is picked up almost immediately, and `handlePasswordRolled`
    /// clears it outright.
    private static let kekCacheLock = NSLock()
    private static var cachedKEK: (key: SymmetricKey, authoritative: Bool, at: Date)?
    private static let kekCacheTTL: TimeInterval = 5

    static func invalidateKEKCache() {
        kekCacheLock.lock()
        cachedKEK = nil
        kekCacheLock.unlock()
    }

    /// Resolve the wrapping key and whether it is trustworthy for *re-sealing*.
    /// Prefer the stable execution-history KEK; fall back to the rolling RC
    /// password only when the stable secret cannot be resolved (locked
    /// Keychain) so mid-session reads still work.
    private func resolveKEKState() -> (key: SymmetricKey, authoritative: Bool) {
        Self.kekCacheLock.lock()
        if let cached = Self.cachedKEK,
           Date().timeIntervalSince(cached.at) < Self.kekCacheTTL {
            Self.kekCacheLock.unlock()
            return (cached.key, cached.authoritative)
        }
        Self.kekCacheLock.unlock()

        let resolved: (key: SymmetricKey, authoritative: Bool)
        if case .ready(let stable) = StableLocalDBKEK.resolve(for: .executionHistory),
           !stable.isEmpty {
            // Screenshot mode resolves a synthetic secret: fine to decrypt
            // with, never authoritative for re-wrapping real history.
            resolved = (Self.deriveKEK(from: stable), !EnterSpaceScreenshotMode.isActive)
        } else {
            resolved = (Self.deriveKEK(from: Rclone.getInstance().sharedPassword), false)
        }

        Self.kekCacheLock.lock()
        Self.cachedKEK = (resolved.key, resolved.authoritative, Date())
        Self.kekCacheLock.unlock()
        return resolved
    }

    private func currentKEK() -> SymmetricKey {
        resolveKEKState().key
    }

    /// Build the on-disk envelope: [0x01] + AES-GCM(KEK).seal(plaintext).combined.
    private func sealEnvelope(_ plaintext: Data, key: SymmetricKey) throws -> Data {
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else {
            throw NSError(domain: "ExecutionStorage", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "AES-GCM seal returned no combined output"])
        }
        var out = Data(capacity: combined.count + 1)
        out.append(Self.v1MagicByte)
        out.append(combined)
        return out
    }

    /// Try to open an envelope using the current KEK. Returns nil on
    /// any decode failure (file too short, wrong magic, AES-GCM auth
    /// tag mismatch — the latter is what would happen if the password
    /// changed without us re-wrapping).
    private func openEnvelope(_ data: Data, key: SymmetricKey) -> Data? {
        guard data.count > 1, data[data.startIndex] == Self.v1MagicByte else { return nil }
        let ciphertext = data.subdata(in: (data.startIndex + 1)..<data.endIndex)
        do {
            let box = try AES.GCM.SealedBox(combined: ciphertext)
            return try AES.GCM.open(box, using: key)
        } catch {
            return nil
        }
    }

    /// Outcome of reading one execution file. Distinguishes "couldn't
    /// decrypt because the key is wrong" (permanent — quarantine so the
    /// file is never rescanned) from every transient or benign failure
    /// (leave in place, retry next load).
    private enum DecodeOutcome {
        case decoded(SyncExecution)
        /// AES-GCM auth failed under the current KEK *and* every password
        /// in history, while the current key material was verifiably
        /// available — this file can never be decrypted again.
        case undecryptable
        /// Decrypt failed but the KEK may be temporarily wrong (keychain
        /// locked / password unavailable) — do NOT quarantine.
        case keyUnavailable
        /// Unreadable/empty/undecodable for non-KEK reasons — skip quietly.
        case unreadable
    }

    /// True only when the KEK we just derived is trustworthy for *rewrapping*
    /// (we have the stable execution-history secret). If the stable KEK is
    /// unavailable we may still decrypt via legacy passwords, but must not
    /// re-seal under a fallback key.
    private func currentKEKIsAuthoritative() -> Bool {
        resolveKEKState().authoritative
    }

    /// The fields the fileChange consolidation scan needs — and nothing else.
    ///
    /// Decoding into this instead of a full `SyncExecution` means the record's
    /// `logEntries` array (one entry per file the run touched, and the bulk of
    /// the payload) is never materialised. `Decodable` ignores the keys this
    /// struct doesn't declare.
    private struct ExecutionHeader: Decodable {
        let id: UUID
        let syncId: UUID
        let startDate: Date
        let triggeredBy: SyncTrigger
    }

    /// Headers of stored fileChange executions for `syncId` on the same
    /// calendar day as `date`.
    ///
    /// Deliberately does NOT run the legacy-password fallback, plaintext
    /// migration, or quarantine that `loadAllExecutions()` performs — those
    /// are read-path concerns and still happen there and in
    /// `migratePlaintextFiles()`. A record this scan can't open is simply not
    /// consolidated, which at worst leaves one extra day-old record behind.
    private func staleFileChangeHeaders(syncId: UUID, sameDayAs date: Date) -> [ExecutionHeader] {
        guard let fileURLs = try? fileManager.contentsOfDirectory(
            at: storageURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let key = currentKEK()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let calendar = Calendar.current

        var headers: [ExecutionHeader] = []
        for url in fileURLs where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            let plaintext: Data
            if data[data.startIndex] == Self.v1MagicByte {
                guard let opened = openEnvelope(data, key: key) else { continue }
                plaintext = opened
            } else {
                plaintext = data
            }
            guard let header = try? decoder.decode(ExecutionHeader.self, from: plaintext),
                  header.syncId == syncId,
                  header.triggeredBy == .fileChange,
                  calendar.isDate(header.startDate, inSameDayAs: date) else { continue }
            headers.append(header)
        }
        return headers
    }

    /// Read + decode an execution file. Handles both the encrypted v1
    /// envelope and legacy plaintext JSON (build 804 and earlier);
    /// plaintext files are re-saved encrypted as a side effect so
    /// they're no longer sitting on disk in the clear.
    private func decodeFile(at url: URL) -> DecodeOutcome {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return .unreadable }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let firstByte = data[data.startIndex]
        if firstByte == Self.v1MagicByte {
            if let plaintext = openEnvelope(data, key: currentKEK()) {
                guard let execution = try? decoder.decode(SyncExecution.self, from: plaintext) else {
                    return .unreadable
                }
                return .decoded(execution)
            }
            // Current KEK failed. Try legacy rolling passwords (and the
            // empty-password fallback) so history sealed under older builds
            // migrates once under the stable execution-history KEK.
            let kekAuthoritative = currentKEKIsAuthoritative()
            var legacyKeys = StableLocalDBKEK.legacyRollingPasswords()
            if !legacyKeys.contains("") { legacyKeys.append("") }
            for oldPassword in legacyKeys {
                guard let plaintext = openEnvelope(data, key: Self.deriveKEK(from: oldPassword)) else { continue }
                guard let execution = try? decoder.decode(SyncExecution.self, from: plaintext) else {
                    return .unreadable
                }
                // Re-wrap under the *stable* KEK when available — never under
                // a transient rolling password.
                if kekAuthoritative,
                   let envelope = try? sealEnvelope(plaintext, key: currentKEK()) {
                    try? envelope.write(to: url)
                }
                return .decoded(execution)
            }
            return kekAuthoritative ? .undecryptable : .keyUnavailable
        }

        // Legacy plaintext path. JSON files start with `{` or `[`.
        if firstByte == 0x7B || firstByte == 0x5B {
            guard let execution = try? decoder.decode(SyncExecution.self, from: data) else {
                return .unreadable
            }
            // Migrate in place — re-save the same execution through the
            // encrypted path. Best-effort; if this fails we keep returning
            // the decoded value but the plaintext file stays put. The
            // background `migratePlaintextFiles()` call will retry on a
            // future launch.
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let replay = try encoder.encode(execution)
                let envelope = try sealEnvelope(replay, key: currentKEK())
                try envelope.write(to: url)
            } catch {
                print("⚠️ Lazy-migrate failed for \(url.lastPathComponent): \(error)")
            }
            return .decoded(execution)
        }

        return .unreadable
    }

    // MARK: - Quarantine of undecryptable files

    /// Rename files whose AES-GCM auth failed under a verifiably-available
    /// KEK (and every password in history) to `<name>.json.undecryptable`,
    /// so the `pathExtension == "json"` scans never touch them again. The
    /// data is preserved, not deleted — a future build could offer recovery.
    /// Emits a single summary line instead of one warning per file per load.
    private func quarantineUndecryptable(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        var moved = 0
        for url in urls {
            let dest = url.appendingPathExtension("undecryptable")
            try? fileManager.removeItem(at: dest)
            do {
                try fileManager.moveItem(at: url, to: dest)
                moved += 1
            } catch {
                print("⚠️ Failed to quarantine \(url.lastPathComponent): \(error)")
            }
        }
        if moved > 0 {
            print("🧳 Quarantined \(moved) execution record(s) encrypted under an unrecoverable KEK — renamed to .undecryptable, they will not be rescanned")
        }
    }

    // MARK: - Migration of legacy plaintext files

    /// Walk the executions/ folder once and rewrite every plaintext
    /// file as an encrypted envelope. Idempotent — files already in
    /// v1 envelope format are skipped untouched.
    private func migratePlaintextFiles() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: storageURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }

        let kek = currentKEK()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var migrated = 0
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            let firstByte = data[data.startIndex]
            // Already encrypted — skip.
            if firstByte == Self.v1MagicByte { continue }
            // Not JSON-looking — skip rather than overwrite garbage.
            guard firstByte == 0x7B || firstByte == 0x5B else { continue }
            do {
                let execution = try decoder.decode(SyncExecution.self, from: data)
                let replay = try encoder.encode(execution)
                let envelope = try sealEnvelope(replay, key: kek)
                try envelope.write(to: url)
                migrated += 1
            } catch {
                print("⚠️ Migration: failed to re-encrypt \(url.lastPathComponent): \(error)")
            }
        }
        if migrated > 0 {
            print("🔐 Migrated \(migrated) plaintext execution record(s) to encrypted-at-rest")
        }
    }

    // MARK: - Password rotation

    /// Re-encrypt every file under the new KEK. Triggered when the rclone
    /// shared password rolls. Files that fail to open under the old key
    /// are left in place (already at the new key, corrupted, or written
    /// with a third key — re-wrapping would destroy readable history).
    @objc private func handlePasswordRolled(_ notification: Notification) {
        // Drop the cached KEK immediately — sealing new records under the old
        // key after a roll would make them unreadable.
        Self.invalidateKEKCache()
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let userInfo = notification.userInfo ?? [:]
            let oldPassword = (userInfo["oldPassword"] as? String) ?? ""
            let newPassword = (userInfo["newPassword"] as? String)
                ?? Rclone.getInstance().sharedPassword
            self.rewrapAllFiles(oldPassword: oldPassword, newPassword: newPassword)
        }
    }

    private func rewrapAllFiles(oldPassword: String, newPassword: String) {
        let oldKEK = Self.deriveKEK(from: oldPassword)
        let newKEK = Self.deriveKEK(from: newPassword)
        guard let urls = try? fileManager.contentsOfDirectory(
            at: storageURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }

        var rewrapped = 0
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  data.count > 1,
                  data[data.startIndex] == Self.v1MagicByte else { continue }
            guard let plaintext = openEnvelope(data, key: oldKEK) else { continue }
            do {
                let envelope = try sealEnvelope(plaintext, key: newKEK)
                try envelope.write(to: url)
                rewrapped += 1
            } catch {
                print("⚠️ Password roll: failed to re-wrap \(url.lastPathComponent): \(error)")
            }
        }
        if rewrapped > 0 {
            print("🔐 Re-wrapped \(rewrapped) execution record(s) under new password")
        }
    }

    // MARK: - Cleanup

    private func cleanupOldExecutions() {
        do {
            let fileURLs = try fileManager.contentsOfDirectory(
                at: storageURL,
                includingPropertiesForKeys: [.creationDateKey],
                options: [.skipsHiddenFiles]
            ).filter { $0.pathExtension == "json" }

            if fileURLs.count > maxStoredExecutions {
                // Sort by creation date, oldest first
                let sortedURLs = fileURLs.sorted { url1, url2 in
                    let date1 = (try? url1.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date.distantPast
                    let date2 = (try? url2.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date.distantPast
                    return date1 < date2
                }

                // Delete oldest files
                let filesToDelete = sortedURLs.prefix(fileURLs.count - maxStoredExecutions)
                for fileURL in filesToDelete {
                    try? fileManager.removeItem(at: fileURL)
                    // Also drop the per-execution JSONL log file so the
                    // sync-logs/ directory doesn't grow without bound.
                    let basename = fileURL.deletingPathExtension().lastPathComponent
                    if let executionId = UUID(uuidString: basename) {
                        SyncLogWriter.deleteLog(executionId: executionId)
                    }
                    print("🗑️ Deleted old execution: \(fileURL.lastPathComponent)")
                }
            }
        } catch {
            print("⚠️ Failed to cleanup old executions: \(error)")
        }
    }

    // MARK: - Migration from UserDefaults

    func migrateFromUserDefaults(executions: [SyncExecution]) {
        print("📦 Migrating \(executions.count) executions from UserDefaults to file storage...")
        for execution in executions {
            saveExecution(execution)
        }
        print("✅ Migration complete")
    }
}
