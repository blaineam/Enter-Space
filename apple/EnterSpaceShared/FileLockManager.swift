//
//  FileLockManager.swift
//  Enter Space
//
//  Created by Claude on 1/17/26.
//

import Foundation
import os.log

/// Typealias to avoid conflict with custom Logger struct
private typealias OSLogger = os.Logger

/// Hybrid file locking system that provides:
/// 1. Lock files on remote - prevents conflicts between Enter Space users
/// 2. Version tracking - catches conflicts from ANY source (web, native apps, CLI)
class FileLockManager {
    static let shared = FileLockManager()

    /// Logger with public privacy for iOS debugging
    private static let osLog = OSLogger(subsystem: "com.blainemiller.ReSpace", category: "FileLock")

    /// Instances are creatable so tests get fresh session/cache state.
    init() {}

    /// Test seam: where the "locks I created" list lives. nil = the App Group
    /// container (production).
    nonisolated(unsafe) static var trackingFileURLOverride: URL?

    // MARK: - Settings

    /// UserDefaults key for enabling file locking
    private static let fileLockingEnabledKey = "FileLockingEnabled"

    /// UserDefaults key for lock timeout in minutes
    private static let lockTimeoutMinutesKey = "FileLockTimeoutMinutes"

    /// Whether file locking is enabled (default: false - opt-in feature)
    static var isEnabled: Bool {
        get { UserDefaults.appGroup.bool(forKey: fileLockingEnabledKey) }
        set { UserDefaults.appGroup.set(newValue, forKey: fileLockingEnabledKey) }
    }

    /// Lock timeout in minutes (default: 60 minutes)
    static var lockTimeoutMinutes: Int {
        get {
            let value = UserDefaults.appGroup.integer(forKey: lockTimeoutMinutesKey)
            return value > 0 ? value : 60 // Default 60 minutes
        }
        set { UserDefaults.appGroup.set(newValue, forKey: lockTimeoutMinutesKey) }
    }

    // MARK: - Lock File Structure

    struct RemoteLock: Codable {
        let lockedBy: String          // Device ID
        let deviceName: String        // Human-readable device name
        let lockedAt: Date
        let expiresAt: Date           // Auto-expire stale locks
        let filePath: String
        let appVersion: String
    }

    // MARK: - Version Tracking Structure

    struct EditSession {
        let remote: String
        let path: String
        let originalModTime: String   // Remote modTime when we started editing
        let originalSize: Int64
        let startedAt: Date
        let hasLock: Bool             // Whether we acquired a lock
    }

    // MARK: - State

    /// Active edit sessions tracked by item identifier
    private var activeSessions: [String: EditSession] = [:]
    private let sessionsLock = NSLock()

    /// Cached lock info for quick capability checks (don't hit remote every time)
    private var lockCache: [String: (lock: RemoteLock?, checkedAt: Date)] = [:]
    private let cacheLock = NSLock()
    private let cacheExpiry: TimeInterval = 30 // Re-check every 30 seconds

    /// Lock file suffix
    private let lockSuffix = ".enterspace-lock"

    // MARK: - Local Lock Tracking (stored in app group file)

    /// URL for the lock tracking file
    private var lockTrackingFileURL: URL? {
        if let override = Self.trackingFileURLOverride { return override }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
            .appendingPathComponent("my_lock_files.json")
    }

    /// Get the list of lock files we've created (remote:lockPath format)
    private func loadMyCreatedLocks() -> [String] {
        guard let url = lockTrackingFileURL,
              let data = try? Data(contentsOf: url),
              let locks = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return locks
    }

    /// Save the list of lock files we've created
    private func saveMyCreatedLocks(_ locks: [String]) {
        guard let url = lockTrackingFileURL,
              let data = try? JSONEncoder().encode(locks) else {
            return
        }
        try? data.write(to: url, options: .atomic)
    }

    /// Track a lock we created
    private func trackLock(remote: String, lockPath: String) {
        let key = "\(remote):\(lockPath)"
        var locks = loadMyCreatedLocks()
        if !locks.contains(key) {
            locks.append(key)
            saveMyCreatedLocks(locks)
            print("📝 [Lock] Tracking lock: \(key)")
        }
    }

    /// Remove a lock from tracking
    private func untrackLock(remote: String, lockPath: String) {
        let key = "\(remote):\(lockPath)"
        var locks = loadMyCreatedLocks()
        locks.removeAll { $0 == key }
        saveMyCreatedLocks(locks)
        print("📝 [Lock] Untracked lock: \(key)")
    }

    /// Compute hidden lock file path (dot-prefixed so it's hidden)
    /// e.g., "folder/file.txt" → "folder/.file.txt.enterspace-lock"
    private func lockPath(for path: String) -> String {
        // Use string manipulation - URL(fileURLWithPath:) mangles remote paths
        if let lastSlash = path.lastIndex(of: "/") {
            let directory = String(path[..<lastSlash])
            let filename = String(path[path.index(after: lastSlash)...])
            return "\(directory)/.\(filename)\(lockSuffix)"
        } else {
            // No directory, just filename
            return ".\(path)\(lockSuffix)"
        }
    }

    // MARK: - Lock Management

    /// Check if a file is locked on the remote
    /// - Returns: The lock info if locked, nil if not locked
    func checkLock(remote: String, path: String) async -> RemoteLock? {
        let lockPath = lockPath(for: path)
        let cacheKey = "\(remote):\(path)"

        // Check cache first (using withLock for async-safe access)
        let cachedResult: RemoteLock? = cacheLock.withLock {
            if let cached = lockCache[cacheKey], Date().timeIntervalSince(cached.checkedAt) < cacheExpiry {
                return cached.lock
            }
            return nil
        }

        // If we found a valid cached result, return it
        if let cached = cachedResult {
            return cached
        }

        // Check if we had a cache entry at all (to distinguish "cached nil" from "no cache")
        let hadCacheEntry: Bool = cacheLock.withLock {
            if let cached = lockCache[cacheKey], Date().timeIntervalSince(cached.checkedAt) < cacheExpiry {
                return true
            }
            return false
        }

        if hadCacheEntry {
            return nil // Cached "no lock" state
        }

        // Fetch lock file from remote
        do {
            let lockData = try await readRemoteFile(remote: remote, path: lockPath)
            let lock = try JSONDecoder().decode(RemoteLock.self, from: lockData)

            // Check if expired
            if lock.expiresAt < Date() {
                print("🔓 [Lock] Found expired lock for \(path), cleaning up")
                try? await deleteRemoteFile(remote: remote, path: lockPath)
                updateCache(key: cacheKey, lock: nil)
                return nil
            }

            print("🔒 [Lock] File \(path) is locked by \(lock.deviceName)")
            updateCache(key: cacheKey, lock: lock)
            return lock

        } catch {
            // No lock file or error reading - assume unlocked
            updateCache(key: cacheKey, lock: nil)
            return nil
        }
    }

    /// Acquire a lock on a file before editing
    /// - Returns: .success if lock acquired, .failure with lock info if already locked
    func acquireLock(remote: String, path: String) async -> Result<Void, LockError> {
        let lockPath = lockPath(for: path)
        let cacheKey = "\(remote):\(path)"

        // Check for existing lock
        if let existingLock = await checkLock(remote: remote, path: path) {
            let myDeviceId = DeviceIdentifier.shared.id
            let myDeviceName = DeviceIdentifier.shared.deviceName

            Self.osLog.info("🔍 Checking lock ownership for: \(LogRedaction.name(path), privacy: .public)")
            Self.osLog.info("🔍   Lock held by ID: \(LogRedaction.text(existingLock.lockedBy), privacy: .public)")
            Self.osLog.info("🔍   Lock held by name: \(LogRedaction.name(existingLock.deviceName), privacy: .public)")
            Self.osLog.info("🔍   My device ID: \(LogRedaction.text(myDeviceId), privacy: .public)")
            Self.osLog.info("🔍   My device name: \(LogRedaction.name(myDeviceName), privacy: .public)")

            // Compare IDs (trim whitespace and compare case-insensitively for robustness)
            let theirIdTrimmed = existingLock.lockedBy.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let myIdTrimmed = myDeviceId.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let idsMatch = theirIdTrimmed == myIdTrimmed

            // Fallback: if IDs don't match but device names match exactly, treat as same device
            // This handles iOS FPE restart issues where the device ID might change
            let namesMatch = existingLock.deviceName == myDeviceName

            Self.osLog.info("🔍   IDs match: \(LogRedaction.text(idsMatch), privacy: .public)")
            Self.osLog.info("🔍   Names match: \(LogRedaction.text(namesMatch), privacy: .public)")

            if idsMatch {
                // We already have the lock - just return success
                Self.osLog.info("✅ We already own this lock (ID match)")
                return .success(())
            } else if namesMatch {
                // Device names match - likely same device with different ID (iOS FPE restart issue)
                // Update the lock file with our current ID so future checks work
                Self.osLog.warning("⚠️ ID mismatch but name matches - assuming same device, updating lock")
                let updatedLock = RemoteLock(
                    lockedBy: myDeviceId,
                    deviceName: myDeviceName,
                    lockedAt: existingLock.lockedAt,
                    expiresAt: Date().addingTimeInterval(TimeInterval(FileLockManager.lockTimeoutMinutes * 60)),
                    filePath: path,
                    appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
                )
                if let lockData = try? JSONEncoder().encode(updatedLock) {
                    try? await writeRemoteFile(remote: remote, path: lockPath, data: lockData)
                    updateCache(key: cacheKey, lock: updatedLock)
                }
                return .success(())
            } else {
                // Locked by another device
                Self.osLog.error("🚫 Cannot acquire lock - different device!")
                Self.osLog.error("🚫   Their ID: \(LogRedaction.text(existingLock.lockedBy), privacy: .public)")
                Self.osLog.error("🚫   My ID: \(LogRedaction.text(myDeviceId), privacy: .public)")
                Self.osLog.error("🚫   Their Name: \(LogRedaction.name(existingLock.deviceName), privacy: .public)")
                Self.osLog.error("🚫   My Name: \(LogRedaction.name(myDeviceName), privacy: .public)")
                return .failure(.lockedByOther(existingLock))
            }
        }

        // Create lock
        let lock = RemoteLock(
            lockedBy: DeviceIdentifier.shared.id,
            deviceName: DeviceIdentifier.shared.deviceName,
            lockedAt: Date(),
            expiresAt: Date().addingTimeInterval(TimeInterval(FileLockManager.lockTimeoutMinutes * 60)),
            filePath: path,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        )

        do {
            let lockData = try JSONEncoder().encode(lock)
            try await writeRemoteFile(remote: remote, path: lockPath, data: lockData)

            print("🔒 [Lock] Acquired lock on \(path)")
            updateCache(key: cacheKey, lock: lock)
            trackLock(remote: remote, lockPath: lockPath)  // Track locally
            return .success(())

        } catch {
            print("❌ [Lock] Failed to create lock file: \(error)")
            return .failure(.networkError(error))
        }
    }

    /// Release a lock after saving
    func releaseLock(remote: String, path: String) async {
        let lockPath = lockPath(for: path)
        let cacheKey = "\(remote):\(path)"

        do {
            try await deleteRemoteFile(remote: remote, path: lockPath)
            print("🔓 [Lock] Released lock on \(path)")
        } catch {
            print("⚠️ [Lock] Failed to delete lock file (may already be gone): \(error)")
        }

        updateCache(key: cacheKey, lock: nil)
        untrackLock(remote: remote, lockPath: lockPath)  // Remove from tracking
    }

    /// Renew a lock while still editing
    func renewLock(remote: String, path: String) async -> Result<Void, LockError> {
        let lockPath = lockPath(for: path)
        let cacheKey = "\(remote):\(path)"

        let lock = RemoteLock(
            lockedBy: DeviceIdentifier.shared.id,
            deviceName: DeviceIdentifier.shared.deviceName,
            lockedAt: Date(),
            expiresAt: Date().addingTimeInterval(TimeInterval(FileLockManager.lockTimeoutMinutes * 60)),
            filePath: path,
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        )

        do {
            let lockData = try JSONEncoder().encode(lock)
            try await writeRemoteFile(remote: remote, path: lockPath, data: lockData)

            print("🔄 [Lock] Renewed lock on \(path)")
            updateCache(key: cacheKey, lock: lock)
            return .success(())

        } catch {
            print("❌ [Lock] Failed to renew lock: \(error)")
            return .failure(.networkError(error))
        }
    }

    /// Force unlock a file (use with caution - for stale lock cleanup)
    func forceUnlock(remote: String, path: String) async {
        print("⚠️ [Lock] Force unlocking \(path)")
        await releaseLock(remote: remote, path: path)
    }

    /// Clear all lock files created by this device using local tracking
    /// - Parameter remotes: Unused - kept for API compatibility, uses tracked list instead
    /// - Returns: Number of locks cleared
    func clearAllMyLocks(remotes: [String]) async -> Int {
        let myDeviceId = DeviceIdentifier.shared.id
        var clearedCount = 0

        print("🧹 [Lock] Clearing all locks for device: \(myDeviceId)")

        // Load tracked locks from local storage
        let trackedLocks = loadMyCreatedLocks()
        print("🧹 [Lock] Found \(trackedLocks.count) tracked locks to clear")

        for lockKey in trackedLocks {
            // Format is "remote:lockPath"
            guard let colonIndex = lockKey.firstIndex(of: ":") else {
                print("⚠️ [Lock] Invalid lock key format: \(lockKey)")
                continue
            }

            let remote = String(lockKey[..<colonIndex])
            let lockPath = String(lockKey[lockKey.index(after: colonIndex)...])

            do {
                try await deleteRemoteFile(remote: remote, path: lockPath)
                print("🗑️ [Lock] Deleted lock: \(lockKey)")
                clearedCount += 1
            } catch {
                print("⚠️ [Lock] Could not delete lock \(lockKey): \(error)")
            }
        }

        // Clear the tracking file completely
        saveMyCreatedLocks([])

        // Clear the cache
        clearCache()

        print("🧹 [Lock] Cleared \(clearedCount) locks")
        return clearedCount
    }

    // MARK: - Version Tracking

    /// Start tracking a file edit session (call when file is opened for editing)
    func startEditSession(identifier: String, remote: String, path: String, modTime: String, size: Int64, hasLock: Bool) {
        let session = EditSession(
            remote: remote,
            path: path,
            originalModTime: modTime,
            originalSize: size,
            startedAt: Date(),
            hasLock: hasLock
        )

        sessionsLock.withLock {
            activeSessions[identifier] = session
        }

        print("📝 [Version] Started edit session for \(path) (modTime: \(modTime), hasLock: \(hasLock))")
    }

    /// Get the current edit session for an item
    func getEditSession(identifier: String) -> EditSession? {
        return sessionsLock.withLock {
            activeSessions[identifier]
        }
    }

    /// End an edit session
    func endEditSession(identifier: String) {
        let session: EditSession? = sessionsLock.withLock {
            activeSessions.removeValue(forKey: identifier)
        }

        if let session = session {
            print("📝 [Version] Ended edit session for \(session.path)")
        }
    }

    /// Check if the remote file has been modified since we started editing
    /// - Returns: true if conflict detected, false if safe to save
    func checkForConflict(identifier: String) async -> ConflictCheckResult {
        guard let session = getEditSession(identifier: identifier) else {
            print("⚠️ [Version] No edit session found for \(identifier)")
            return .noSession
        }

        do {
            let currentInfo = try await getRemoteFileInfo(remote: session.remote, path: session.path)

            if currentInfo.modTime != session.originalModTime {
                print("⚠️ [Version] CONFLICT detected for \(session.path)")
                print("   Original modTime: \(session.originalModTime)")
                print("   Current modTime:  \(currentInfo.modTime)")
                return .conflict(
                    originalModTime: session.originalModTime,
                    currentModTime: currentInfo.modTime,
                    session: session
                )
            }

            print("✅ [Version] No conflict for \(session.path)")
            return .noConflict(session: session)

        } catch {
            print("❌ [Version] Failed to check for conflict: \(error)")
            // If we can't check, assume no conflict but warn
            return .checkFailed(error: error, session: session)
        }
    }

    // MARK: - Conflict Resolution

    /// Generate a conflict copy filename
    func generateConflictFilename(originalPath: String) -> String {
        let directory = (originalPath as NSString).deletingLastPathComponent
        let fileName = (originalPath as NSString).lastPathComponent
        let nameWithoutExt = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension

        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        let timestamp = dateFormatter.string(from: Date())

        let deviceName = DeviceIdentifier.shared.deviceName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")

        let conflictName: String
        if ext.isEmpty {
            conflictName = "\(nameWithoutExt) (Conflict \(deviceName) \(timestamp))"
        } else {
            conflictName = "\(nameWithoutExt) (Conflict \(deviceName) \(timestamp)).\(ext)"
        }

        return directory.isEmpty ? conflictName : "\(directory)/\(conflictName)"
    }

    // MARK: - Cache Management

    private func updateCache(key: String, lock: RemoteLock?) {
        cacheLock.withLock {
            lockCache[key] = (lock: lock, checkedAt: Date())
        }
    }

    /// Clear cached lock info (call when you know lock state changed)
    func invalidateCache(remote: String, path: String) {
        let cacheKey = "\(remote):\(path)"
        _ = cacheLock.withLock {
            lockCache.removeValue(forKey: cacheKey)
        }
    }

    /// Clear all cached lock info
    func clearCache() {
        cacheLock.withLock {
            lockCache.removeAll()
        }
    }

    // MARK: - Quick Checks (for FPE capabilities)

    /// Quick check if file is locked by another device (uses cache)
    func isLockedByOther(remote: String, path: String) -> Bool {
        let cacheKey = "\(remote):\(path)"

        return cacheLock.withLock {
            guard let cached = lockCache[cacheKey],
                  let lock = cached.lock,
                  Date().timeIntervalSince(cached.checkedAt) < cacheExpiry else {
                return false // Unknown or expired cache - assume not locked
            }

            return lock.lockedBy != DeviceIdentifier.shared.id
        }
    }

    /// Get cached lock info for display
    func getCachedLockInfo(remote: String, path: String) -> RemoteLock? {
        let cacheKey = "\(remote):\(path)"

        return cacheLock.withLock {
            lockCache[cacheKey]?.lock
        }
    }

    /// Cache a lock from another device (so it can be cleared with "clear locks" button)
    /// Call this when you encounter a lock error from another device
    func cacheRemoteLock(remote: String, path: String, lock: RemoteLock) {
        let cacheKey = "\(remote):\(path)"
        updateCache(key: cacheKey, lock: lock)
        Self.osLog.info("🔒 Cached remote lock for \(LogRedaction.name(path), privacy: .public) from \(LogRedaction.name(lock.deviceName), privacy: .public)")
    }

    // MARK: - Remote File Operations (via rclone native methods)

    private func readRemoteFile(remote: String, path: String) async throws -> Data {
        // Use rclone native method to read file to a temp location
        let tempDir = FileManager.default.temporaryDirectory
        let tempFile = tempDir.appendingPathComponent(UUID().uuidString + ".lock.tmp")
        let progressFile = tempDir.appendingPathComponent(UUID().uuidString + ".progress")

        defer {
            try? FileManager.default.removeItem(at: tempFile)
            try? FileManager.default.removeItem(at: progressFile)
        }

        let remotePath = "\(remote):\(path)"

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                if let error = Rclone.getInstance().readFileNative(
                    remotePath: remotePath,
                    destPath: tempFile.path,
                    progressPath: progressFile.path
                ) {
                    continuation.resume(throwing: error)
                    return
                }

                do {
                    let data = try Data(contentsOf: tempFile)
                    continuation.resume(returning: data)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func writeRemoteFile(remote: String, path: String, data: Data) async throws {
        // Write data to temp file, then upload via native method
        let tempDir = FileManager.default.temporaryDirectory
        let tempFile = tempDir.appendingPathComponent(UUID().uuidString + ".lock")
        let progressFile = tempDir.appendingPathComponent(UUID().uuidString + ".progress")

        defer {
            try? FileManager.default.removeItem(at: tempFile)
            try? FileManager.default.removeItem(at: progressFile)
        }

        try data.write(to: tempFile)

        let remotePath = "\(remote):\(path)"

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                if let error = Rclone.getInstance().writeFileNative(
                    sourcePath: tempFile.path,
                    remotePath: remotePath,
                    progressPath: progressFile.path
                ) {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    private func deleteRemoteFile(remote: String, path: String) async throws {
        let remotePath = "\(remote):\(path)"

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                if let error = Rclone.getInstance().deleteFileNative(
                    remotePath: remotePath,
                    isDir: false
                ) {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    private func getRemoteFileInfo(remote: String, path: String) async throws -> (modTime: String, size: Int64) {
        return try await withCheckedThrowingContinuation { continuation in
            let json: [String: Any] = [
                // "name:" -- a bare name is a LOCAL relative path to rclone, so
                // the stat never reached the remote and version tracking
                // silently saw no file.
                "fs": remote.hasSuffix(":") ? remote : "\(remote):",
                "remote": path
            ]

            guard let jsonData = try? JSONSerialization.data(withJSONObject: json) else {
                continuation.resume(throwing: NSError(domain: "FileLockManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to serialize JSON"]))
                return
            }

            Rclone.getInstance().request(queryString: "operations/stat", jsonData: jsonData, timeout: 30, decodeAs: StatResponse.self) { response, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let response = response {
                    continuation.resume(returning: (modTime: response.item.modTime, size: response.item.size))
                } else {
                    continuation.resume(throwing: NSError(domain: "FileLockManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "No response"]))
                }
            }
        }
    }

    // MARK: - Types

    enum LockError: Error, LocalizedError {
        case lockedByOther(RemoteLock)
        case networkError(Error)
        case expired

        var errorDescription: String? {
            switch self {
            case .lockedByOther(let lock):
                return "File is being edited by \(lock.deviceName)"
            case .networkError(let error):
                return "Network error: \(error.localizedDescription)"
            case .expired:
                return "Lock expired"
            }
        }
    }

    enum ConflictCheckResult {
        case noConflict(session: EditSession)
        case conflict(originalModTime: String, currentModTime: String, session: EditSession)
        case noSession
        case checkFailed(error: Error, session: EditSession)
    }

    // Response type for stat operation
    private struct StatResponse: Codable {
        let item: StatItem

        struct StatItem: Codable {
            let modTime: String
            let size: Int64

            enum CodingKeys: String, CodingKey {
                case modTime = "ModTime"
                case size = "Size"
            }
        }
    }
}
