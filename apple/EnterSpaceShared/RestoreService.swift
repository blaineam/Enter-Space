//
//  RestoreService.swift
//  Enter Space
//
//  Service for restoring file versions from backups
//

import Foundation
import Combine
import CryptoKit

// MARK: - Restore Execution Result

/// What a `RestorePlan` execution actually did.
///
/// WHY THIS IS A VALUE, NOT A BOOL
/// -------------------------------
/// The old bulk restore reported "Restore Complete — N items restored" where N
/// counted every item it walked past, including ones it skipped because they
/// had no backup version. A restore that silently drops files is the exact
/// failure mode this subsystem exists to eliminate, so the result carries the
/// skips and the verification outcome and the UI is expected to show them.
struct RestoreExecutionResult {
    var completed: [String] = []
    var failed: [(path: String, reason: String)] = []
    /// Copied straight from `RestorePlan.unavailable` — files that existed at
    /// the chosen instant but whose bytes are gone.
    var unavailable: [(path: String, reason: String)] = []
    var bytesRestored: Int64 = 0
    /// Files whose restored bytes were checked against a known size/hash.
    var verified: [String] = []
    var verificationFailures: [(path: String, reason: String)] = []
    /// Files we could not verify because no hash or size was available. Not an
    /// error — most crypt remotes have no usable hash — but the user is told
    /// rather than shown a green checkmark that means nothing.
    var unverifiable: [String] = []

    var isFullySuccessful: Bool {
        failed.isEmpty && unavailable.isEmpty && verificationFailures.isEmpty
    }

    /// One-line human summary for the completion state.
    var summary: String {
        var parts = ["\(completed.count) restored"]
        if !failed.isEmpty { parts.append("\(failed.count) failed") }
        if !unavailable.isEmpty { parts.append("\(unavailable.count) unavailable") }
        if !verificationFailures.isEmpty { parts.append("\(verificationFailures.count) failed verification") }
        else if !verified.isEmpty { parts.append("\(verified.count) verified") }
        return parts.joined(separator: ", ")
    }
}

/// Service for handling file restore operations from Time Portal
class RestoreService: ObservableObject {

    static let shared = RestoreService()

    /// Active restore operations
    @Published var activeOperations: [RestoreOperation] = []

    /// Completed operations (kept for undo capability)
    @Published var completedOperations: [RestoreOperation] = []

    /// Current operation in progress
    @Published var currentOperation: RestoreOperation?

    /// Whether a restore is in progress
    @Published var isRestoring: Bool = false

    /// Last error
    @Published var lastError: String?

    private let directRclone = DirectRcloneInterface.shared

    // MARK: - Public API

    /// Restore a file version in place (replaces current file at its original location)
    /// For remote versioning: restores to the same remote path
    /// For scheduled syncs: restores to the SOURCE location (not destination)
    /// - Parameters:
    ///   - version: The version to restore
    ///   - remote: The remote where the backup lives
    /// - Returns: The restore operation result
    @discardableResult
    func restoreInPlace(version: FileVersion, remote: String) async throws -> RestoreOperation {
        // Check if this is a scheduled sync with a different restore location
        if let restorePath = version.computeRestorePath() {
            return try await restoreScheduledSyncVersion(
                version: version,
                sourceRemote: remote,
                restorePath: restorePath.path,
                restoreRemote: restorePath.remote
            )
        }

        // Standard remote versioning restore
        // Use the same versioning backup directory that the app uses for normal backups
        // This way the current file being replaced becomes another version in the timeline
        let backupDir = getVersioningBackupDir(for: version.originalPath, remote: remote)

        let initialOperation = RestoreOperation(
            version: version,
            restoreMode: .inPlace,
            safetyBackupPath: backupDir,
            status: .inProgress
        )

        await MainActor.run {
            currentOperation = initialOperation
            isRestoring = true
            lastError = nil
        }

        do {
            print("[RestoreService] Starting in-place restore: \(version.backupPath) -> \(version.originalPath)")
            print("[RestoreService] Using versioning backup-dir: \(backupDir)")

            try await directRclone.restoreVersion(
                remote: remote,
                backupPath: version.backupPath,
                originalPath: version.originalPath,
                safetyBackupDir: backupDir
            )

            let completedOperation = initialOperation.with(status: .completed, endTime: Date())

            await MainActor.run {
                completedOperations.insert(completedOperation, at: 0)
                currentOperation = nil
                isRestoring = false
            }
            print("[RestoreService] Restore completed successfully - replaced file is now a new version")

            return completedOperation

        } catch {
            await MainActor.run {
                lastError = error.localizedDescription
                currentOperation = nil
                isRestoring = false
            }
            print("[RestoreService] Restore failed: \(error)")

            throw error
        }
    }

    /// Restore a scheduled sync backup version to the source location
    /// - Parameters:
    ///   - version: The version to restore
    ///   - sourceRemote: The remote where the backup lives
    ///   - restorePath: The local or remote path to restore to
    ///   - restoreRemote: The remote for the restore path (nil for local filesystem)
    @discardableResult
    private func restoreScheduledSyncVersion(
        version: FileVersion,
        sourceRemote: String,
        restorePath: String,
        restoreRemote: String?
    ) async throws -> RestoreOperation {
        let initialOperation = RestoreOperation(
            version: version,
            restoreMode: .inPlace,
            destinationPath: restorePath,
            status: .inProgress
        )

        await MainActor.run {
            currentOperation = initialOperation
            isRestoring = true
            lastError = nil
        }

        do {
            // Both ends as fs strings, then one generalised copy. The previous
            // two-branch version assumed the SOURCE was always a remote, which
            // is why a backup living on an external volume had no restore path
            // at all — `downloadFile(remote:…)` cannot express it.
            let sourceFs = version.sourceFs(
                destination: TimePortalDestination(remoteName: sourceRemote, currentPath: "")
            )
            let destinationFs = TimePortalFs.make(remote: restoreRemote, path: restorePath)
            print("[RestoreService] Restoring scheduled sync backup: \(sourceFs) -> \(destinationFs)")

            try await copyFs(from: sourceFs, to: destinationFs)

            let completedOperation = initialOperation.with(status: .completed, endTime: Date())

            await MainActor.run {
                completedOperations.insert(completedOperation, at: 0)
                currentOperation = nil
                isRestoring = false
            }
            print("[RestoreService] Scheduled sync restore completed successfully to: \(restoreRemote ?? "local"):\(restorePath)")

            return completedOperation

        } catch {
            await MainActor.run {
                lastError = error.localizedDescription
                currentOperation = nil
                isRestoring = false
            }
            print("[RestoreService] Scheduled sync restore failed: \(error)")

            throw error
        }
    }

    /// Restore a file version to a new location on a remote
    /// - Parameters:
    ///   - version: The version to restore
    ///   - remote: The source remote name
    ///   - destinationPath: Where to copy the version
    ///   - destinationRemote: The destination remote (defaults to same as source)
    /// - Returns: The restore operation result
    @discardableResult
    func restoreToNewLocation(
        version: FileVersion,
        remote: String,
        destinationPath: String,
        destinationRemote: String? = nil
    ) async throws -> RestoreOperation {
        let initialOperation = RestoreOperation(
            version: version,
            restoreMode: .toNewLocation,
            destinationPath: destinationPath,
            status: .inProgress
        )

        await MainActor.run {
            currentOperation = initialOperation
            isRestoring = true
            lastError = nil
        }

        let destRemote = destinationRemote ?? remote

        do {
            print("[RestoreService] Starting restore to new location: \(remote):\(version.backupPath) -> \(destRemote):\(destinationPath)")

            if destRemote == remote && !remote.isEmpty {
                // Same remote - use copyWithBackup so the file being replaced
                // becomes a version rather than vanishing.
                try await directRclone.copyWithBackup(
                    remote: remote,
                    sourcePath: version.backupPath,
                    destinationPath: destinationPath,
                    backupDir: getVersioningBackupDir(for: destinationPath, remote: destRemote)
                )
            } else {
                // Anything else — cross-remote, local source, local destination —
                // goes through the one generalised copy.
                let sourceFs = version.sourceFs(
                    destination: TimePortalDestination(remoteName: remote, currentPath: "")
                )
                let destFs = TimePortalFs.make(
                    remote: destRemote.isEmpty ? nil : destRemote,
                    path: destinationPath
                )
                try await copyFs(from: sourceFs, to: destFs)
            }

            let completedOperation = initialOperation.with(status: .completed, endTime: Date())

            await MainActor.run {
                completedOperations.insert(completedOperation, at: 0)
                currentOperation = nil
                isRestoring = false
            }
            print("[RestoreService] Restore to new location completed successfully")

            return completedOperation

        } catch {
            await MainActor.run {
                lastError = error.localizedDescription
                currentOperation = nil
                isRestoring = false
            }
            print("[RestoreService] Restore failed: \(error)")

            throw error
        }
    }

    /// Restore a file version to a local filesystem path
    /// - Parameters:
    ///   - version: The version to restore
    ///   - sourceRemote: The remote where the backup lives
    ///   - localPath: The local filesystem path to restore to
    /// - Returns: The restore operation result
    @discardableResult
    func restoreToLocalPath(
        version: FileVersion,
        sourceRemote: String,
        localPath: String
    ) async throws -> RestoreOperation {
        let initialOperation = RestoreOperation(
            version: version,
            restoreMode: .toNewLocation,
            destinationPath: localPath,
            status: .inProgress
        )

        await MainActor.run {
            currentOperation = initialOperation
            isRestoring = true
            lastError = nil
        }

        do {
            // `sourceRemote` may legitimately be empty now — a backup that lives
            // on an external volume has no remote — so resolve both ends to fs
            // strings and let `copyFs` pick download vs. plain file copy.
            let sourceFs = version.sourceFs(
                destination: TimePortalDestination(remoteName: sourceRemote, currentPath: "")
            )
            print("[RestoreService] Starting restore to local path: \(sourceFs) -> \(localPath)")

            try await copyFs(from: sourceFs, to: TimePortalFs.make(remote: nil, path: localPath))

            let completedOperation = initialOperation.with(status: .completed, endTime: Date())

            await MainActor.run {
                completedOperations.insert(completedOperation, at: 0)
                currentOperation = nil
                isRestoring = false
            }
            print("[RestoreService] Restore to local path completed successfully")

            return completedOperation

        } catch {
            await MainActor.run {
                lastError = error.localizedDescription
                currentOperation = nil
                isRestoring = false
            }
            print("[RestoreService] Restore to local failed: \(error)")

            throw error
        }
    }

    /// Restore an entire folder to a point-in-time state
    /// - Parameters:
    ///   - snapshot: The snapshot to restore from
    ///   - remote: The remote name
    ///   - folderPath: The folder path to restore
    /// - Returns: Array of restore operations (one per file)
    func restoreEntireFolder(snapshot: BackupSnapshot, remote: String, folderPath: String) async throws -> [RestoreOperation] {
        var operations: [RestoreOperation] = []

        print("[RestoreService] Starting entire folder restore from snapshot: \(snapshot.path)")

        // Get all files in the snapshot
        let contents = try await directRclone.listBackupContents(
            remote: remote,
            snapshotPath: snapshot.path
        )

        let dateFormatter = ISO8601DateFormatter()

        for item in contents {
            if item.isDir { continue }
            let path = item.path
            let size = item.size
            var timestamp = snapshot.timestamp

            if let modTime = dateFormatter.date(from: item.modTime) {
                timestamp = modTime
            }

            let backupPath = "\(snapshot.path)/\(path)"
            let originalPath: String
            if folderPath.isEmpty {
                originalPath = path
            } else {
                originalPath = "\(folderPath)/\(path)"
            }

            let version = FileVersion(
                originalPath: originalPath,
                backupPath: backupPath,
                timestamp: timestamp,
                size: size,
                source: snapshot.source
            )

            do {
                let operation = try await restoreInPlace(version: version, remote: remote)
                operations.append(operation)
            } catch {
                print("[RestoreService] Failed to restore \(path): \(error)")
                // Continue with other files
            }
        }

        print("[RestoreService] Folder restore completed: \(operations.filter { $0.status == .completed }.count)/\(operations.count) files")

        return operations
    }

    // MARK: - Destination-Agnostic Copy

    /// Copy one file from any fs to any fs.
    ///
    /// WHY THIS REPLACES THE PER-CALL-SITE SWITCHES
    /// --------------------------------------------
    /// The restore paths each grew their own `if destinationLocationType ==
    /// .local { restoreToLocalPath } else { restoreToNewLocation }` ladder, and
    /// every one of them assumed the SOURCE was a remote. That assumption is
    /// what made a backup on an external drive unrestorable even after you
    /// could see it: there was no local→anything branch anywhere. Both ends are
    /// now just `BackupFs` strings and the four combinations are decided in one
    /// place.
    func copyFs(from sourceFs: String, to destinationFs: String) async throws {
        let src = TimePortalFs.split(sourceFs)
        let dst = TimePortalFs.split(destinationFs)

        switch (src.remote, dst.remote) {
        case let (sourceRemote?, destRemote?):
            try await directRclone.copyBetweenRemotes(
                sourceRemote: sourceRemote, sourcePath: src.path,
                destRemote: destRemote, destPath: dst.path
            )

        case let (sourceRemote?, nil):
            try Self.createParentDirectory(forLocalPath: dst.path)
            try await directRclone.downloadFile(
                remote: sourceRemote, remotePath: src.path, localPath: dst.path
            )

        case let (nil, destRemote?):
            try await directRclone.uploadFile(
                localPath: src.path, remote: destRemote, remotePath: dst.path
            )

        case (nil, nil):
            // Local→local. rclone would work here too, but FileManager is
            // synchronous, needs no config load, and preserves the security
            // scope the caller already holds on an external volume.
            try Self.createParentDirectory(forLocalPath: dst.path)
            if FileManager.default.fileExists(atPath: dst.path) {
                try FileManager.default.removeItem(atPath: dst.path)
            }
            try FileManager.default.copyItem(atPath: src.path, toPath: dst.path)
        }
    }

    private static func createParentDirectory(forLocalPath path: String) throws {
        let parent = (path as NSString).deletingLastPathComponent
        guard !parent.isEmpty else { return }
        try? FileManager.default.createDirectory(
            atPath: parent, withIntermediateDirectories: true, attributes: nil
        )
    }

    // MARK: - Point-in-Time Restore Plans

    // The catalog and the resolver are app-target only (the File Provider
    // extensions compile a hand-picked subset of EnterSpaceShared and have no
    // App Group catalog to consult). In an extension Time Portal keeps its
    // pre-catalog per-item restore, which is the degraded path the whole design
    // already requires.
    #if !FILE_PROVIDER_EXTENSION

    /// Build the plan for restoring `path` as of `asOf`, so the user can be
    /// shown exactly what will and will NOT come back before anything is
    /// written. Returns nil when there is no catalog to plan against — the
    /// caller then falls back to the legacy per-item restore.
    func restorePlan(syncID: UUID, path: String, asOf: Date, recursive: Bool) -> RestorePlan? {
        guard let catalog = BackupCatalog.shared else { return nil }
        return PointInTimeResolver(catalog: catalog)
            .restorePlan(syncID: syncID, path: path, asOf: asOf, recursive: recursive)
    }

    /// Execute a plan against a restore ROOT.
    ///
    /// `destinationRootFs` is a `BackupFs` string — a remote (`b2:Restored`) or
    /// a local directory (`/Users/me/Restored`). Each step's
    /// `relativeDestinationPath` is appended to it, so restoring to a new
    /// location preserves the original tree shape instead of flattening it into
    /// one directory (the old "restore to new location" path used
    /// `version.fileName`, which collided same-named files from different
    /// folders on top of each other).
    ///
    /// Never throws: a failed step is recorded and the rest continue, because a
    /// restore that aborts at file 3 of 900 is worse than one that tells you
    /// which 4 files it couldn't get.
    func execute(
        plan: RestorePlan,
        destinationRootFs: String,
        verify: Bool = true,
        progress: (@MainActor (Int, Int, String) -> Void)? = nil
    ) async -> RestoreExecutionResult {
        var result = RestoreExecutionResult()
        result.unavailable = plan.unavailable

        await MainActor.run {
            isRestoring = true
            lastError = nil
        }

        let total = plan.steps.count
        for (index, step) in plan.steps.enumerated() {
            if Task.isCancelled { break }

            let destinationFs = TimePortalFs.appending(destinationRootFs, step.relativeDestinationPath)
            let label = (step.relativeDestinationPath as NSString).lastPathComponent
            if let progress {
                await MainActor.run { progress(index, total, label) }
            }

            do {
                try await copyFs(from: step.sourceFs, to: destinationFs)
                result.completed.append(step.relativeDestinationPath)
                result.bytesRestored += step.size

                if verify {
                    // `RestorePlan.Step` carries no hash, so a plan-driven
                    // restore verifies by size and existence. `verifyRestored`
                    // additionally compares a content hash whenever a caller
                    // has one (`FileVersion.hash` / `CatalogVersion.hash`),
                    // and reports `.unverifiable` rather than a green check
                    // when nothing could actually be compared.
                    switch await verifyRestored(fs: destinationFs, expectedSize: step.size) {
                    case .verified:
                        result.verified.append(step.relativeDestinationPath)
                    case .unverifiable:
                        result.unverifiable.append(step.relativeDestinationPath)
                    case .mismatch(let reason):
                        result.verificationFailures.append((step.relativeDestinationPath, reason))
                    }
                }
            } catch {
                result.failed.append((step.relativeDestinationPath, error.localizedDescription))
            }
        }

        let firstFailure = result.failed.first?.reason
        await MainActor.run {
            isRestoring = false
            if let firstFailure { lastError = firstFailure }
        }

        return result
    }

    #endif // !FILE_PROVIDER_EXTENSION

    // MARK: - Verification

    enum VerificationOutcome {
        case verified
        case unverifiable
        case mismatch(String)
    }

    /// Confirm the bytes actually landed. Size is always checkable; a content
    /// hash only where the backend offers one, which is why the third outcome
    /// exists — claiming "verified" when nothing was compared would be the same
    /// class of lie as a confident empty listing.
    func verifyRestored(fs: String, expectedSize: Int64, expectedHash: String? = nil, hashKind: String? = nil) async -> VerificationOutcome {
        let split = TimePortalFs.split(fs)

        if let remote = split.remote {
            let fetched = try? await directRclone.getFileInfo(remote: remote, path: split.path)
            guard let info = fetched ?? nil else {
                return .mismatch("Restored file not found at \(fs)")
            }
            if let size = (info["Size"] as? NSNumber)?.int64Value ?? (info["size"] as? NSNumber)?.int64Value {
                guard size == expectedSize else {
                    return .mismatch("Size mismatch: expected \(expectedSize) bytes, found \(size)")
                }
                return .verified
            }
            return .unverifiable
        }

        // Local: stat, then hash when we were given one to compare against.
        let attributes = try? FileManager.default.attributesOfItem(atPath: split.path)
        guard let attributes, let size = (attributes[.size] as? NSNumber)?.int64Value else {
            return .mismatch("Restored file not found at \(split.path)")
        }
        guard size == expectedSize else {
            return .mismatch("Size mismatch: expected \(expectedSize) bytes, found \(size)")
        }
        guard let expectedHash, !expectedHash.isEmpty,
              let actual = Self.localHash(path: split.path, kind: hashKind) else {
            return .verified
        }
        guard actual.caseInsensitiveCompare(expectedHash) == .orderedSame else {
            return .mismatch("Checksum mismatch after restore")
        }
        return .verified
    }

    /// Hex digest of a local file, for the hash kinds rclone hands back.
    /// Streams the file so a multi-gigabyte restore doesn't get verified by
    /// loading itself back into memory.
    private static func localHash(path: String, kind: String?) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        var md5 = Insecure.MD5()
        var sha1 = Insecure.SHA1()
        var sha256 = SHA256()
        let normalized = (kind ?? "md5").lowercased()

        while true {
            // Autorelease per iteration: FileHandle.readData retains the whole
            // file otherwise (see the readData autorelease trap).
            let chunk: Data? = autoreleasepool {
                let data = handle.readData(ofLength: 4 * 1024 * 1024)
                return data.isEmpty ? nil : data
            }
            guard let chunk else { break }
            switch normalized {
            case "sha1": sha1.update(data: chunk)
            case "sha256": sha256.update(data: chunk)
            default: md5.update(data: chunk)
            }
        }

        switch normalized {
        case "sha1": return sha1.finalize().map { String(format: "%02x", $0) }.joined()
        case "sha256": return sha256.finalize().map { String(format: "%02x", $0) }.joined()
        case "md5": return md5.finalize().map { String(format: "%02x", $0) }.joined()
        default: return nil
        }
    }

    /// Undo the last restore operation by restoring from safety backup
    /// - Parameter operation: The operation to undo
    /// - Returns: Whether undo was successful
    func undoRestore(operation: RestoreOperation) async throws -> Bool {
        guard let safetyPath = operation.safetyBackupPath else {
            throw RestoreError.noSafetyBackup
        }

        guard operation.restoreMode == .inPlace else {
            throw RestoreError.cannotUndo
        }

        print("[RestoreService] Undoing restore: \(operation.version.originalPath)")

        // Get remote from source
        let remote: String
        switch operation.version.source {
        case .scheduledSync:
            throw RestoreError.cannotUndo // Would need to look up sync config
        case .remoteVersioning(let remoteName):
            remote = remoteName
        }

        // Restore from safety backup (which is in the versioning directory)
        let safetyFilePath = "\(safetyPath)/\(operation.version.fileName)"

        try await directRclone.restoreVersion(
            remote: remote,
            backupPath: safetyFilePath,
            originalPath: operation.version.originalPath,
            safetyBackupDir: getVersioningBackupDir(for: operation.version.originalPath, remote: remote)
        )

        // Remove from completed operations
        let operationId = operation.id
        await MainActor.run {
            completedOperations.removeAll { $0.id == operationId }
        }

        print("[RestoreService] Undo completed successfully")
        return true
    }

    /// Clear completed operations history
    @MainActor
    func clearHistory() {
        completedOperations.removeAll()
    }

    // MARK: - Private Helpers

    /// Get the versioning backup directory for a given path
    /// This uses the same directory pattern as the versioning system so restored files
    /// become new versions in the timeline automatically
    private func getVersioningBackupDir(for originalPath: String, remote: String) -> String {
        // Get top-level folder from path (e.g., "lestone/Documents/file.txt" -> "lestone")
        let pathComponents = originalPath.split(separator: "/")
        guard !pathComponents.isEmpty else {
            // Fallback for root-level files
            return ".versioning/\(generateTimestamp())"
        }

        let topLevelFolder = String(pathComponents[0])

        // Check if this remote has versioning config
        if let config = SharedData.versioningConfig(for: remote), config.enabled {
            // Use the same backup dir pattern as versioning
            let backupDirName = config.backupDirName(for: topLevelFolder)
            return "\(topLevelFolder)/\(backupDirName)/\(generateTimestamp())"
        } else {
            // Default pattern if versioning not configured
            return "\(topLevelFolder)/.\(topLevelFolder)-versioning/\(generateTimestamp())"
        }
    }

    /// Generate a timestamp string for backup directories
    private func generateTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: Date())
    }
}

// MARK: - Restore Errors

enum RestoreError: LocalizedError {
    case noSafetyBackup
    case cannotUndo
    case operationInProgress
    case versionNotFound

    var errorDescription: String? {
        switch self {
        case .noSafetyBackup:
            return "No safety backup available for undo"
        case .cannotUndo:
            return "This operation cannot be undone"
        case .operationInProgress:
            return "Another restore operation is in progress"
        case .versionNotFound:
            return "The version to restore was not found"
        }
    }
}

// MARK: - Restore Operation Extensions

extension RestoreOperation {
    /// Whether this operation can be undone
    var canUndo: Bool {
        return status == .completed &&
               restoreMode == .inPlace &&
               safetyBackupPath != nil
    }

    /// Duration of the operation
    var duration: TimeInterval? {
        guard let end = endTime else { return nil }
        return end.timeIntervalSince(startTime)
    }

    /// Formatted duration
    var formattedDuration: String? {
        guard let duration = duration else { return nil }
        if duration < 1 {
            return "< 1s"
        } else if duration < 60 {
            return String(format: "%.0fs", duration)
        } else {
            let minutes = Int(duration) / 60
            let seconds = Int(duration) % 60
            return "\(minutes)m \(seconds)s"
        }
    }
}
