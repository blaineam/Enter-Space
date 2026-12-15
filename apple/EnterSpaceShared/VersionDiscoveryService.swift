//
//  VersionDiscoveryService.swift
//  Enter Space
//
//  Service for discovering and indexing backup versions from rclone backup-dir
//

import Foundation
import Combine

/// Service for scanning backup directories and building version indexes
@MainActor
class VersionDiscoveryService: ObservableObject {

    static let shared = VersionDiscoveryService()

    /// The current version index
    @Published var versionIndex = VersionIndex()

    /// Whether a scan is in progress
    @Published var isScanning = false

    /// Last scan error
    @Published var lastError: String?

    /// Last scan date
    @Published var lastScanDate: Date?

    private let directRclone = DirectRcloneInterface.shared

    // MARK: - Public API

    /// Discover all backup snapshots for a remote with versioning enabled
    /// - Parameters:
    ///   - remote: The remote name
    ///   - folderPath: The folder path to check for backups
    ///   - config: The versioning configuration
    /// - Returns: Array of discovered snapshots
    func discoverSnapshots(
        remote: String,
        folderPath: String,
        config: RemoteVersioningConfig
    ) async throws -> [BackupSnapshot] {
        // Screenshot automation: return the fictional snapshot history regardless
        // of path/config (the demo remotes have no real backup dir configured).
        if EnterSpaceScreenshotMode.isActive {
            return try await directRclone.listBackupSnapshots(
                remote: remote, backupBasePath: "Documents/.versions", dateFormat: config.dateFormat)
        }
        // Use TOP-LEVEL folder for versioning (same as backupBeforeModify)
        // e.g., "lestone/Documents/subdir" -> topLevelFolder = "lestone"
        let pathComponents = folderPath.split(separator: "/")
        let topLevelFolder: String
        if pathComponents.isEmpty {
            // At root level - can't have versioning
            print("[VersionDiscovery] At root level, versioning not supported")
            return []
        } else {
            topLevelFolder = String(pathComponents[0])
        }

        let backupDirName = config.backupDirName(for: topLevelFolder)
        let backupBasePath = "\(topLevelFolder)/\(backupDirName)"

        print("[VersionDiscovery] Scanning \(remote):\(backupBasePath) for snapshots (topLevelFolder=\(topLevelFolder))...")

        var snapshots = try await directRclone.listBackupSnapshots(
            remote: remote,
            backupBasePath: backupBasePath,
            dateFormat: config.dateFormat
        )

        print("[VersionDiscovery] Found \(snapshots.count) snapshots")

        // Fix snapshot paths if they're missing the top-level folder prefix
        // This handles cases where the Go code returns paths relative to the versioning dir
        // instead of relative to the remote root
        snapshots = snapshots.map { snapshot in
            var correctedPath = snapshot.path

            // If the path doesn't start with the topLevelFolder but should, prepend it
            if !correctedPath.hasPrefix(topLevelFolder + "/") && correctedPath.hasPrefix(backupDirName) {
                correctedPath = "\(topLevelFolder)/\(correctedPath)"
            }

            return BackupSnapshot(
                id: snapshot.id,
                path: correctedPath,
                timestamp: snapshot.timestamp,
                source: snapshot.source,
                fileCount: snapshot.fileCount,
                totalSize: snapshot.totalSize
            )
        }

        versionIndex.addSnapshots(snapshots)

        return snapshots
    }

    /// Discover snapshots from a scheduled sync's backup directory
    /// - Parameters:
    ///   - sync: The scheduled sync with backup-dir enabled
    /// - Returns: Array of discovered snapshots
    func discoverSnapshotsFromSync(_ sync: ScheduledSync) async throws -> [BackupSnapshot] {
        var allSnapshots: [BackupSnapshot] = []

        // For BiSync, handle both backup directories separately
        if sync.syncType == .bisync {
            // BackupDir1: backs up changes to path1 (source), restore should go to source
            if sync.bisyncBackupDir1Enabled,
               let backupDir1Path = sync.bisyncBackupDir1Path,
               !backupDir1Path.isEmpty {
                // `let sourceRemote = sync.sourceRemote` used to gate this too,
                // so a bisync with a local path1 had no history either.
                let source1 = BackupSource.scheduledSync(
                    syncId: sync.id,
                    syncName: "\(sync.name) (Path 1)",
                    restoreBasePath: sync.sourcePath,
                    restoreRemote: sync.sourceRemote,
                    backupRelativeToDestination: backupDir1Path
                )
                let snapshots: [BackupSnapshot]
                if let sourceRemote = sync.sourceRemote, !sourceRemote.isEmpty {
                    print("[VersionDiscovery] Scanning BiSync backupDir1: \(sourceRemote):\(backupDir1Path)")
                    snapshots = try await directRclone.listBackupSnapshots(
                        remote: sourceRemote,
                        backupBasePath: backupDir1Path,
                        dateFormat: sync.backupDirDateFormat
                    )
                } else {
                    print("[VersionDiscovery] Scanning LOCAL BiSync backupDir1: \(backupDir1Path)")
                    snapshots = await Self.listLocalBackupSnapshots(
                        basePath: backupDir1Path,
                        dateFormat: sync.backupDirDateFormat,
                        source: source1
                    )
                }

                let updatedSnapshots = snapshots.map { snapshot -> BackupSnapshot in
                    return BackupSnapshot(
                        id: snapshot.id,
                        path: snapshot.path,
                        timestamp: snapshot.timestamp,
                        source: .scheduledSync(
                            syncId: sync.id,
                            syncName: "\(sync.name) (Path 1)",
                            restoreBasePath: sync.sourcePath,
                            restoreRemote: sync.sourceRemote,
                            backupRelativeToDestination: backupDir1Path
                        ),
                        fileCount: snapshot.fileCount,
                        totalSize: snapshot.totalSize
                    )
                }
                allSnapshots.append(contentsOf: updatedSnapshots)
            }

            // BackupDir2: backs up changes to path2 (destination), restore should go to destination
            if sync.bisyncBackupDir2Enabled,
               let backupDir2Path = sync.bisyncBackupDir2Path,
               !backupDir2Path.isEmpty {
                // Same removed gate as path 1 — see above.
                let source2 = BackupSource.scheduledSync(
                    syncId: sync.id,
                    syncName: "\(sync.name) (Path 2)",
                    restoreBasePath: sync.destinationPath,
                    restoreRemote: sync.destinationRemote,
                    backupRelativeToDestination: backupDir2Path
                )
                let snapshots: [BackupSnapshot]
                if let destRemote = sync.destinationRemote, !destRemote.isEmpty {
                    print("[VersionDiscovery] Scanning BiSync backupDir2: \(destRemote):\(backupDir2Path)")
                    snapshots = try await directRclone.listBackupSnapshots(
                        remote: destRemote,
                        backupBasePath: backupDir2Path,
                        dateFormat: sync.backupDirDateFormat
                    )
                } else {
                    print("[VersionDiscovery] Scanning LOCAL BiSync backupDir2: \(backupDir2Path)")
                    snapshots = await Self.listLocalBackupSnapshots(
                        basePath: backupDir2Path,
                        dateFormat: sync.backupDirDateFormat,
                        source: source2
                    )
                }

                let updatedSnapshots = snapshots.map { snapshot -> BackupSnapshot in
                    return BackupSnapshot(
                        id: snapshot.id,
                        path: snapshot.path,
                        timestamp: snapshot.timestamp,
                        source: .scheduledSync(
                            syncId: sync.id,
                            syncName: "\(sync.name) (Path 2)",
                            restoreBasePath: sync.destinationPath,
                            restoreRemote: sync.destinationRemote,
                            backupRelativeToDestination: backupDir2Path
                        ),
                        fileCount: snapshot.fileCount,
                        totalSize: snapshot.totalSize
                    )
                }
                allSnapshots.append(contentsOf: updatedSnapshots)
            }
        } else {
            // One-way sync (copy, sync, move): backup-dir stores destination files before overwrite
            // Restore should go to SOURCE since that's the "original" location
            guard sync.backupDirEnabled,
                  let backupBasePath = sync.getBackupDirBasePath() else {
                return []
            }

            // DESTINATION-AGNOSTIC. This used to be
            //     guard let remote = sync.destinationRemote else { return [] }
            //         // Local backups not yet supported
            // which meant a backup to a USB stick, an external volume, or any
            // folder on this Mac produced a completely empty Time Portal with
            // no message — the user's "it claims it doesn't have anything even
            // with a backup dir set". A local backup dir is just a directory
            // full of dated subdirectories; enumerating it needs FileManager,
            // not rclone, and nothing else about discovery changes.
            let destination = TimePortalDestination(
                remoteName: sync.destinationRemote ?? "",
                currentPath: backupBasePath
            )

            let snapshots: [BackupSnapshot]
            if let remote = destination.remote {
                print("[VersionDiscovery] Scanning scheduled sync backup: \(remote):\(backupBasePath)")
                snapshots = try await directRclone.listBackupSnapshots(
                    remote: remote,
                    backupBasePath: backupBasePath,
                    dateFormat: sync.backupDirDateFormat
                )
            } else {
                print("[VersionDiscovery] Scanning LOCAL scheduled sync backup: \(backupBasePath)")
                snapshots = await Self.listLocalBackupSnapshots(
                    basePath: backupBasePath,
                    dateFormat: sync.backupDirDateFormat,
                    source: .scheduledSync(
                        syncId: sync.id,
                        syncName: sync.name,
                        restoreBasePath: sync.sourcePath,
                        restoreRemote: sync.sourceRemote,
                        backupRelativeToDestination: backupBasePath
                    )
                )
            }

            // For one-way syncs, the "original location" is the SOURCE path
            // The backup contains files that were at the DESTINATION before being overwritten
            // But semantically, restoring should put files back at the source so the sync flow works
            let updatedSnapshots = snapshots.map { snapshot -> BackupSnapshot in
                return BackupSnapshot(
                    id: snapshot.id,
                    path: snapshot.path,
                    timestamp: snapshot.timestamp,
                    source: .scheduledSync(
                        syncId: sync.id,
                        syncName: sync.name,
                        restoreBasePath: sync.sourcePath,
                        restoreRemote: sync.sourceRemote,
                        backupRelativeToDestination: backupBasePath
                    ),
                    fileCount: snapshot.fileCount,
                    totalSize: snapshot.totalSize
                )
            }

            allSnapshots.append(contentsOf: updatedSnapshots)

            // THE LIVE DESTINATION IS A VERSION TOO — the only one a file that
            // has never changed will ever have.
            //
            // A backup dir only ever contains files that were REPLACED or
            // DELETED. So Time Portal, indexing nothing else, showed only the
            // churn: a file copied once and never touched since simply wasn't
            // there. That reads as "my backup is missing Library and every
            // dotfile" when those are all sitting on the destination, backed
            // up correctly, just never modified since the first run.
            //
            // Surfacing the destination as a snapshot alongside the dated ones
            // makes the browser answer the question users actually ask it —
            // "what does my backup contain?" — instead of only "what changed?".
            allSnapshots.append(
                BackupSnapshot(
                    path: sync.destinationPath,
                    // Current state, so it sorts newest. The sync's last run is
                    // when this content was last confirmed.
                    timestamp: sync.lastRunDate ?? Date(),
                    source: .scheduledSync(
                        syncId: sync.id,
                        syncName: "\(sync.name) (Current)",
                        restoreBasePath: sync.sourcePath,
                        restoreRemote: sync.sourceRemote,
                        backupRelativeToDestination: sync.destinationPath
                    )
                )
            )
        }

        versionIndex.addSnapshots(allSnapshots)

        return allSnapshots
    }

    // MARK: - Local Destinations

    /// Enumerate dated snapshot directories inside a LOCAL backup dir.
    ///
    /// The rclone binding takes `(remote, path)` and formats `"remote:path"`,
    /// so there is no way to ask it about a bare local directory without
    /// inventing a remote. There doesn't need to be: a local backup dir is a
    /// directory of dated subdirectories, and `FileManager` reads it directly —
    /// no config, no network, and it works for an unmounted-then-remounted
    /// external volume the moment it comes back.
    ///
    /// Snapshot paths are returned ABSOLUTE, which is what makes them valid
    /// `BackupFs` strings on their own (`BackupFs.split` treats a leading `/`
    /// as local). Everything downstream — browsing, restore-plan building,
    /// the copy itself — then works off the same string shape it uses for
    /// remotes.
    static func listLocalBackupSnapshots(
        basePath: String,
        dateFormat: String,
        source: BackupSource
    ) async -> [BackupSnapshot] {
        await withCheckedContinuation { (continuation: CheckedContinuation<[BackupSnapshot], Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let fm = FileManager.default
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: basePath, isDirectory: &isDir), isDir.boolValue else {
                    print("[VersionDiscovery] Local backup dir does not exist: \(basePath)")
                    continuation.resume(returning: [])
                    return
                }

                let names = (try? fm.contentsOfDirectory(atPath: basePath)) ?? []
                var snapshots: [BackupSnapshot] = []
                for name in names {
                    let full = (basePath as NSString).appendingPathComponent(name)
                    var entryIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: full, isDirectory: &entryIsDir), entryIsDir.boolValue else { continue }
                    guard let timestamp = SnapshotTimestampParser.parse(name, preferredFormat: dateFormat) else { continue }
                    snapshots.append(BackupSnapshot(
                        path: full,
                        timestamp: timestamp,
                        source: source
                    ))
                }
                snapshots.sort { $0.timestamp > $1.timestamp }
                print("[VersionDiscovery] Found \(snapshots.count) local snapshots under \(basePath)")
                continuation.resume(returning: snapshots)
            }
        }
    }

    // MARK: - Catalog Timeline

    /// The points in time a scrubber may legitimately offer for a sync: the
    /// catalog's real run boundaries, newest first.
    ///
    /// WHY NOT ARBITRARY INSTANTS
    /// --------------------------
    /// A continuous scrubber implies the backup can answer "3:47pm last
    /// Tuesday". It cannot — the destination's contents only change when a run
    /// happens, so every instant between two runs resolves to the same tree.
    /// Offering the in-between positions is a lie that costs the user trust the
    /// first time they scrub to a moment they remember and get the wrong
    /// answer. Run boundaries are the only honest stops.
    ///
    /// Returns nil when the catalog is unavailable, which the caller must read
    /// as "fall back to discovered snapshots", never as "no history".
    #if !FILE_PROVIDER_EXTENSION
    static func catalogTimelineSnapshots(
        syncID: UUID,
        destination: TimePortalDestination,
        source: BackupSource
    ) -> [BackupSnapshot]? {
        guard let catalog = BackupCatalog.shared else { return nil }
        let resolver = PointInTimeResolver(catalog: catalog)
        let points = resolver.timelinePoints(syncID: syncID)
        guard !points.isEmpty else { return nil }
        return points
            .sorted(by: >)
            .map { point in
                // `path` is the DESTINATION, not a dated directory: with the
                // catalog in play the browser resolves a whole tree as of
                // `timestamp` rather than listing one run's churn.
                BackupSnapshot(path: destination.path, timestamp: point, source: source)
            }
    }
    #endif // !FILE_PROVIDER_EXTENSION

    /// Build a full version index for a snapshot
    /// - Parameters:
    ///   - snapshot: The snapshot to index
    ///   - remote: The remote name
    /// - Returns: Array of file versions discovered
    func indexSnapshot(snapshot: BackupSnapshot, remote: String) async throws -> [FileVersion] {
        print("[VersionDiscovery] Indexing snapshot: \(snapshot.path)")

        let contents = try await directRclone.listBackupContents(
            remote: remote,
            snapshotPath: snapshot.path
        )

        var versions: [FileVersion] = []
        let dateFormatter = ISO8601DateFormatter()

        for item in contents {
            if item.isDir { continue }
            let path = item.path

            let size = item.size
            var timestamp = snapshot.timestamp

            if let modTime = dateFormatter.date(from: item.modTime) {
                timestamp = modTime
            }

            // Calculate original path by removing the snapshot directory prefix
            let originalPath = calculateOriginalPath(backupPath: path, snapshotPath: snapshot.path)

            let version = FileVersion(
                originalPath: originalPath,
                backupPath: "\(snapshot.path)/\(path)",
                timestamp: timestamp,
                size: size,
                source: snapshot.source
            )

            versions.append(version)
            versionIndex.addVersion(version)
        }

        print("[VersionDiscovery] Indexed \(versions.count) file versions")
        return versions
    }

    /// Scan all sources and build complete version index
    /// - Parameters:
    ///   - remote: The remote name
    ///   - folderPath: The current folder path
    ///   - versioningConfig: Optional per-remote versioning config
    ///   - scheduledSyncs: Array of scheduled syncs to check
    ///   - indexFiles: When true, also recursively list every file inside every snapshot
    ///                 (only needed for single-file mode that queries the per-path version index).
    ///                 Defaults to false — browse mode (`VirtualFolderView`) loads each
    ///                 snapshot's contents lazily on selection, so eager indexing burns
    ///                 minutes of network calls and locks up the UI for a month of backups.
    func fullScan(
        remote: String,
        folderPath: String,
        versioningConfig: RemoteVersioningConfig?,
        scheduledSyncs: [ScheduledSync],
        indexFiles: Bool = false
    ) async {
        // COMPATIBILITY overload. The fs-based one below is the real entry
        // point; this keeps `(remote, folderPath)` callers working.
        await fullScan(
            destination: TimePortalDestination(remoteName: remote, currentPath: folderPath),
            versioningConfig: versioningConfig,
            scheduledSyncs: scheduledSyncs,
            indexFiles: indexFiles
        )
    }

    /// Destination-agnostic full scan. `destination` may be a remote
    /// (`b2:Backup/Home`) or a local path (`/Volumes/Archive/Home`).
    func fullScan(
        destination: TimePortalDestination,
        versioningConfig: RemoteVersioningConfig?,
        scheduledSyncs: [ScheduledSync],
        indexFiles: Bool = false
    ) async {
        let remote = destination.legacyRemoteName
        let folderPath = destination.path

        isScanning = true
        lastError = nil
        versionIndex.clear()

        // Screenshot automation: inject the fictional snapshot history directly
        // (the demo remotes have no real versioning config / backup dir).
        if EnterSpaceScreenshotMode.isActive {
            let snaps = (try? await directRclone.listBackupSnapshots(
                remote: remote, backupBasePath: "Documents/.versions",
                dateFormat: "yyyy-MM-dd_HH-mm-ss")) ?? []
            versionIndex.addSnapshots(snaps)
            isScanning = false
            return
        }

        print("[VersionDiscovery] fullScan starting for remote: \(remote), folderPath: \(folderPath), indexFiles: \(indexFiles)")

        do {
            // 1. Scan remote versioning if enabled. Per-remote versioning is a
            //    remote-only feature by construction (it's configured against a
            //    remote name), so a local destination skips straight to the
            //    scheduled-sync pass rather than probing with an empty remote.
            if destination.isLocal {
                print("[VersionDiscovery] Local destination \(folderPath) — skipping remote-versioning scan")
            } else if let config = versioningConfig, config.enabled {
                let snapshots = try await discoverSnapshots(
                    remote: remote,
                    folderPath: folderPath,
                    config: config
                )

                if indexFiles {
                    for snapshot in snapshots {
                        _ = try await indexSnapshot(snapshot: snapshot, remote: remote)
                    }
                }
            } else {
                // Auto-detect versioning folders in the storage
                let snapshots = try await autoDetectVersioningFolders(
                    remote: remote,
                    folderPath: folderPath
                )

                if !snapshots.isEmpty && indexFiles {
                    for snapshot in snapshots {
                        _ = try await indexSnapshot(snapshot: snapshot, remote: remote)
                    }
                }
            }

            // 2. Scan scheduled sync backups
            let relevantSyncs = scheduledSyncs.filter { sync in
                guard sync.backupDirEnabled else { return false }
                // Compare DESTINATIONS, not remote names. The old
                // `sync.destinationRemote == remote` was a String? == String
                // comparison that could never be true for a local destination
                // (nil != ""), so every local-destination sync was filtered out
                // before discovery even ran.
                let syncDestination = TimePortalDestination(
                    remoteName: sync.destinationRemote ?? "",
                    currentPath: sync.destinationPath
                )
                guard syncDestination.remote == destination.remote else { return false }
                let dest = syncDestination.path
                // Relevant when browsing AT, BELOW, or ABOVE the sync's
                // destination. The old filter only matched at/below, so
                // opening Time Portal at the remote root or at "Backup"
                // (an ancestor of the wizard's "Backup/<kind>" destinations)
                // found NOTHING even though versions existed — the reported
                // "Time Portal can never find the walkthrough's versions".
                if dest == folderPath { return true }
                if folderPath.isEmpty || dest.isEmpty { return true }
                return folderPath.hasPrefix(dest + "/") || dest.hasPrefix(folderPath + "/")
            }

            for sync in relevantSyncs {
                let snapshots = try await discoverSnapshotsFromSync(sync)

                if indexFiles {
                    for snapshot in snapshots {
                        // Eager per-file indexing still goes through the rclone
                        // listing, so it only applies to remote destinations.
                        // Local destinations are browsed lazily by
                        // VirtualFolderView, which reads them with FileManager.
                        if let destRemote = sync.destinationRemote, !destRemote.isEmpty {
                            _ = try await indexSnapshot(snapshot: snapshot, remote: destRemote)
                        }
                    }
                }
            }

            lastScanDate = Date()
            print("[VersionDiscovery] Full scan complete. Found \(versionIndex.snapshots.count) snapshots")

        } catch {
            lastError = error.localizedDescription
            print("[VersionDiscovery] Scan error: \(error)")
        }

        isScanning = false
    }

    /// Quick check if a path has versions (doesn't scan, uses cached index)
    func hasVersions(for path: String) -> Bool {
        return versionIndex.hasVersions(for: path)
    }

    /// Get versions for a path from the cached index
    func getVersions(for path: String) -> [FileVersion] {
        return versionIndex.versions(for: path)
    }

    /// Get all snapshots sorted by date
    func getAllSnapshots() -> [BackupSnapshot] {
        return versionIndex.snapshots
    }

    /// Get snapshot closest to a given date
    func getClosestSnapshot(to date: Date) -> BackupSnapshot? {
        return versionIndex.closestSnapshot(to: date)
    }

    /// Clear the version index
    func clearIndex() {
        versionIndex.clear()
        lastScanDate = nil
        lastError = nil
        objectWillChange.send()
    }

    // MARK: - Private Helpers

    /// Auto-detect versioning folders in the storage when no explicit config is present
    /// This allows Time Portal to work with duplicated remotes or externally-configured versioning
    private func autoDetectVersioningFolders(
        remote: String,
        folderPath: String
    ) async throws -> [BackupSnapshot] {
        // Determine the top-level folder to check for versioning
        let pathComponents = folderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).split(separator: "/")
        let topLevelFolder: String
        if pathComponents.isEmpty {
            // At root level - list root to find top-level folders with versioning
            print("[VersionDiscovery] Auto-detect: At root level, cannot detect versioning")
            return []
        } else {
            topLevelFolder = String(pathComponents[0])
        }

        // Look for versioning folder pattern: .{topLevelFolder}-versioning
        let expectedVersioningDir = ".\(topLevelFolder)-versioning"
        let searchPath = topLevelFolder

        print("[VersionDiscovery] Auto-detect: Looking for '\(expectedVersioningDir)' in '\(searchPath)'")

        // List the top-level folder to check for versioning directory
        let listResult: [DirectRemoteFile] = try await withCheckedThrowingContinuation { continuation in
            directRclone.listFiles(remote: remote, path: searchPath) { result in
                switch result {
                case .success(let files):
                    continuation.resume(returning: files)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }

        // Check if versioning folder exists
        let matchingFolders = listResult.filter { $0.name == expectedVersioningDir && $0.isDirectory }
        guard let versioningFolder = matchingFolders.first else {
            print("[VersionDiscovery] Auto-detect: No versioning folder found")
            return []
        }

        print("[VersionDiscovery] Auto-detect: Found versioning folder '\(versioningFolder.name)'")

        // Create a default config for scanning
        let defaultConfig = RemoteVersioningConfig(
            remoteName: remote,
            enabled: true,
            dateFormat: "yyyy-MM-dd_HH-mm-ss" // Default format
        )

        let backupBasePath = "\(topLevelFolder)/\(expectedVersioningDir)"

        // List snapshot directories inside the versioning folder
        var snapshots = try await directRclone.listBackupSnapshots(
            remote: remote,
            backupBasePath: backupBasePath,
            dateFormat: defaultConfig.dateFormat
        )

        // Fix snapshot paths if needed
        snapshots = snapshots.map { snapshot in
            var correctedPath = snapshot.path

            if !correctedPath.hasPrefix(topLevelFolder + "/") && correctedPath.hasPrefix(expectedVersioningDir) {
                correctedPath = "\(topLevelFolder)/\(correctedPath)"
            }

            return BackupSnapshot(
                id: snapshot.id,
                path: correctedPath,
                timestamp: snapshot.timestamp,
                source: .remoteVersioning(remoteName: remote),
                fileCount: snapshot.fileCount,
                totalSize: snapshot.totalSize
            )
        }

        versionIndex.addSnapshots(snapshots)

        return snapshots
    }

    /// Calculate the original file path from a backup path
    private func calculateOriginalPath(backupPath: String, snapshotPath: String) -> String {
        // The backup structure is: topLevelFolder/.versioning/timestamp/relative/path/file.txt
        // We need to reconstruct: topLevelFolder/relative/path/file.txt
        //
        // Example:
        //   snapshotPath: "lestone/.lestone-versioning/2026-01-18_17-16-08"
        //   backupPath (from listBackupContents): "Documents/index.html"
        //   Result should be: "lestone/Documents/index.html"

        // Extract the top-level folder from the snapshot path
        let snapshotComponents = snapshotPath.split(separator: "/")
        guard let topLevelFolder = snapshotComponents.first else {
            // Fallback: return the backup path as-is
            return backupPath
        }

        // The backupPath from listBackupContents is relative to the snapshot directory
        // So we just need to prepend the top-level folder
        var relativePath = backupPath

        // Remove snapshot path prefix if present (for cases where full path is returned)
        if backupPath.hasPrefix(snapshotPath) {
            relativePath = String(backupPath.dropFirst(snapshotPath.count))
            relativePath = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }

        // Prepend the top-level folder to get the original path
        let originalPath = "\(topLevelFolder)/\(relativePath)"
        return originalPath
    }
}

// MARK: - Scheduled Sync Extensions

extension ScheduledSync {
    /// Get all backup snapshots from this sync's backup directory.
    ///
    /// The `destinationRemote != nil` gate that used to live here was the third
    /// copy of "local backups don't exist" — it made even the fixed discovery
    /// path unreachable for a local destination.
    func getBackupSnapshots() async throws -> [BackupSnapshot] {
        guard backupDirEnabled else { return [] }
        return try await VersionDiscoveryService.shared.discoverSnapshotsFromSync(self)
    }
}

// MARK: - Version Comparison

extension FileVersion {
    /// Check if this version is the same as another (by size and approximate time)
    func isSameAs(_ other: FileVersion) -> Bool {
        return size == other.size &&
               abs(timestamp.timeIntervalSince(other.timestamp)) < 1 // Within 1 second
    }

    /// Check if this version is newer than another
    func isNewerThan(_ other: FileVersion) -> Bool {
        return timestamp > other.timestamp
    }

    /// Check if this version is older than another
    func isOlderThan(_ other: FileVersion) -> Bool {
        return timestamp < other.timestamp
    }
}

// MARK: - Backup Source Helpers

extension BackupSource {
    /// Get the remote name associated with this source
    var remoteName: String? {
        switch self {
        case .scheduledSync:
            return nil // Would need to look up the sync
        case .remoteVersioning(let remote):
            return remote
        }
    }
}
