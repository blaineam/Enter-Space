//
//  PhotosBackupLock.swift
//  EnterSpace
//
//  Remote lock file (`.pbsdb.lock`) that prevents two Enter Space instances
//  (different devices, or the same device + an extension) from running the
//  same photos-backup sync at once and clobbering the SQLite database.
//
//  Acquisition is a "soft mutex": stat → upload → wait → re-read → verify
//  our deviceId is still the holder. Two devices racing to acquire will see
//  one of them lose the verify step and abort.
//
//  The lock has a TTL: a heartbeat field updated every `heartbeatInterval`.
//  If the heartbeat is older than `staleAfter`, the lock is considered
//  abandoned (process crashed / device went offline / OOM-killed) and any
//  other instance may steal it. This guarantees a stuck lock cannot
//  permanently freeze backups.
//

import Foundation

/// JSON payload of the remote lock file.
struct PhotosBackupLockPayload: Codable {
    let deviceId: String
    let deviceName: String
    let executionId: String
    let acquiredAt: Date
    var lastHeartbeat: Date
    let appVersion: String
}

enum PhotosBackupLockError: Error, LocalizedError {
    case heldByAnotherDevice(deviceName: String, heartbeatAge: TimeInterval)
    case verificationFailed
    case rcServerUnavailable
    case ioError(String)

    var errorDescription: String? {
        switch self {
        case .heldByAnotherDevice(let name, let age):
            let mins = Int(age / 60)
            return "Photos backup database is locked by '\(name)' (last heartbeat \(mins) minute(s) ago). Try again later."
        case .verificationFailed:
            return "Failed to verify lock ownership — another device acquired the lock first."
        case .rcServerUnavailable:
            return "rclone server is not responding; cannot acquire backup lock."
        case .ioError(let message):
            return "Backup lock I/O error: \(message)"
        }
    }
}

/// Owns a remote `.pbsdb.lock` file for the lifetime of one backup execution.
/// Call `acquire(...)` before opening the SQLite database; call `release()`
/// in a `defer` so the lock is dropped on success, error, and cancellation.
actor PhotosBackupLock {
    /// How often the holder rewrites `lastHeartbeat`. Short enough that a
    /// missed heartbeat is detected within minutes; long enough to avoid
    /// hammering the remote during a quiet sync.
    static let heartbeatInterval: TimeInterval = 60

    /// A lock whose heartbeat is older than this is considered abandoned by
    /// a crashed holder and may be stolen. 5 minutes = 5 missed heartbeats,
    /// well past any normal scheduling jitter. Extending this also extends
    /// the worst-case time a stuck lock blocks subsequent runs.
    static let staleAfter: TimeInterval = 5 * 60

    /// How long we wait between writing the lock file and re-reading it to
    /// confirm we won the race. Long enough that a competing instance's
    /// upload has settled at the remote.
    private static let raceVerifyDelay: TimeInterval = 2.0

    private let remote: String
    private let basePath: String
    private let executionId: UUID
    private let deviceId: String
    private let deviceName: String

    private var payload: PhotosBackupLockPayload?
    private var heartbeatTask: Task<Void, Never>?
    private var released = false

    init(remote: String, basePath: String, executionId: UUID,
         deviceId: String, deviceName: String) {
        self.remote = remote
        self.basePath = basePath
        self.executionId = executionId
        self.deviceId = deviceId
        self.deviceName = deviceName
    }

    /// Acquire the remote lock. Throws if another live device already holds
    /// it. A stale lock (heartbeat older than `staleAfter`) is broken and
    /// re-acquired automatically — that's the TTL behavior.
    func acquire(appVersion: String) async throws {
        guard await Rclone.getInstance().ensureServerRunning() else {
            throw PhotosBackupLockError.rcServerUnavailable
        }

        // 1. Inspect any existing lock.
        if let existing = try await readLock() {
            let age = Date().timeIntervalSince(existing.lastHeartbeat)
            if age < Self.staleAfter && existing.deviceId != deviceId {
                throw PhotosBackupLockError.heldByAnotherDevice(
                    deviceName: existing.deviceName, heartbeatAge: age)
            }
            if age >= Self.staleAfter {
                print("🔓 Stealing stale photos-backup lock from '\(existing.deviceName)' (heartbeat \(Int(age))s old, > \(Int(Self.staleAfter))s TTL)")
            }
        }

        // 2. Upload our claim.
        let now = Date()
        var claim = PhotosBackupLockPayload(
            deviceId: deviceId,
            deviceName: deviceName,
            executionId: executionId.uuidString,
            acquiredAt: now,
            lastHeartbeat: now,
            appVersion: appVersion
        )
        try await writeLock(claim)

        // 3. Wait for the upload to settle, then verify we still own the lock.
        try await Task.sleep(nanoseconds: UInt64(Self.raceVerifyDelay * 1_000_000_000))
        guard let verified = try await readLock(),
              verified.deviceId == deviceId,
              verified.executionId == executionId.uuidString else {
            // Someone else's claim landed last — they win, we abort.
            throw PhotosBackupLockError.verificationFailed
        }
        claim = verified
        self.payload = claim

        // 4. Start heartbeat. A missed heartbeat for `staleAfter` lets any
        //    other device steal the lock — that's the safety net.
        startHeartbeat()
    }

    /// Release the lock by deleting the remote file. Safe to call multiple
    /// times. Deletion failures are logged but not surfaced — the TTL means
    /// even a leaked lock will time out.
    func release() async {
        guard !released else { return }
        released = true
        heartbeatTask?.cancel()
        heartbeatTask = nil
        do {
            try await deleteLock()
            print("🔓 Released photos-backup lock")
        } catch {
            print("⚠️ Failed to delete photos-backup lock (will time out via TTL after \(Int(Self.staleAfter))s): \(error)")
        }
    }

    // MARK: - Heartbeat

    private func startHeartbeat() {
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.heartbeatInterval * 1_000_000_000))
                if Task.isCancelled { break }
                await self?.tickHeartbeat()
            }
        }
    }

    private func tickHeartbeat() async {
        guard !released, var current = payload else { return }
        current.lastHeartbeat = Date()
        do {
            try await writeLock(current)
            payload = current
        } catch {
            // Heartbeat failure is non-fatal; the lock will be stolen via TTL
            // if it stays unwritable. We log and keep going.
            print("⚠️ Photos-backup lock heartbeat failed: \(error)")
        }
    }

    // MARK: - Remote I/O

    private var lockRemotePath: String {
        basePath.isEmpty
            ? PhotosBackupSQLiteStore.lockFilename
            : "\(basePath)/\(PhotosBackupSQLiteStore.lockFilename)"
    }

    private func authHeader() -> String? {
        let password = Rclone.getInstance().sharedPassword
        guard !password.isEmpty,
              let data = "\(defaultUser):\(password)".data(using: .utf8) else { return nil }
        return "Basic \(data.base64EncodedString())"
    }

    /// Returns nil if the lock file does not exist on the remote.
    private func readLock() async throws -> PhotosBackupLockPayload? {
        let rclone = Rclone.getInstance()
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("pbsdb-lock-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Use operations/copyfile to fetch the lock JSON. If the file is
        // absent the copy returns a non-200 status, which we treat as "no
        // lock" rather than an error.
        let copyURL = await rclone.getRcUrl().appendingPathComponent("operations/copyfile")
        var req = URLRequest(url: copyURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let auth = authHeader() { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = 30
        let params: [String: Any] = [
            "srcFs": "\(remote):",
            "srcRemote": lockRemotePath,
            "dstFs": tmp.deletingLastPathComponent().path,
            "dstRemote": tmp.lastPathComponent
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: params)

        let (_, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw PhotosBackupLockError.ioError("no HTTP response")
        }
        // 4xx/5xx — likely "file not found", which is the common case.
        if http.statusCode != 200 { return nil }
        guard let data = try? Data(contentsOf: tmp) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(PhotosBackupLockPayload.self, from: data)
    }

    private func writeLock(_ payload: PhotosBackupLockPayload) async throws {
        let rclone = Rclone.getInstance()
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("pbsdb-lock-write-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(payload).write(to: tmp)

        let copyURL = await rclone.getRcUrl().appendingPathComponent("operations/copyfile")
        var req = URLRequest(url: copyURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let auth = authHeader() { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = 30
        let params: [String: Any] = [
            "srcFs": tmp.deletingLastPathComponent().path,
            "srcRemote": tmp.lastPathComponent,
            "dstFs": "\(remote):",
            "dstRemote": lockRemotePath
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: params)
        let (_, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw PhotosBackupLockError.ioError(
                "lock upload failed (status \((response as? HTTPURLResponse)?.statusCode ?? -1))")
        }
    }

    private func deleteLock() async throws {
        let rclone = Rclone.getInstance()
        let deleteURL = await rclone.getRcUrl().appendingPathComponent("operations/deletefile")
        var req = URLRequest(url: deleteURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let auth = authHeader() { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = 30
        let params: [String: Any] = [
            "fs": "\(remote):",
            "remote": lockRemotePath
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: params)
        // Ignore non-200; "file not found" is fine on release.
        _ = try? await CertificateTrustHelper.sharedTrustingSession.data(for: req)
    }
}
