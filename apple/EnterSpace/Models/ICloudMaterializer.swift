//
//  ICloudMaterializer.swift
//  Enter Space
//
//  Materialize-and-evict engine for backing up iCloud Drive folders
//  that don't fit entirely on device. Downloads files on-demand from iCloud,
//  uploads them via rclone, then evicts them to free local storage.
//

import Foundation

/// Handles file-by-file materialization of iCloud Drive files for sync operations.
/// Used when the source is an iCloud Drive path and the device doesn't have enough
/// storage to hold all files simultaneously.
class ICloudMaterializer {

    /// Maximum number of files to materialize concurrently
    private let maxConcurrentMaterializations = 3

    /// Maximum total bytes to have materialized at once (500MB default)
    private let maxMaterializedBytes: Int64 = 500 * 1024 * 1024

    /// Timeout for a single file materialization (5 minutes)
    private let materializationTimeout: TimeInterval = 300

    /// Poll interval when waiting for iCloud download (2 seconds)
    private let pollInterval: TimeInterval = 2.0

    /// Represents a file discovered in the iCloud source directory
    struct ICloudFileInfo {
        let url: URL
        let relativePath: String
        let size: Int64
        let modificationDate: Date
        let isEvicted: Bool
    }

    /// Progress callback for the materialize-sync-evict loop
    struct MaterializeProgress {
        let totalFiles: Int
        let processedFiles: Int
        let currentFile: String
        let bytesTransferred: Int64
        let totalBytes: Int64
        let phase: Phase

        enum Phase: String {
            case scanning = "Scanning"
            case materializing = "Downloading from iCloud"
            case uploading = "Uploading"
            case evicting = "Freeing space"
            case comparing = "Comparing"
        }
    }

    // MARK: - Scan iCloud Directory

    /// Walks the source directory and returns file info including iCloud eviction status
    func scanDirectory(at url: URL) throws -> [ICloudFileInfo] {
        let fm = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isDirectoryKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemIsDownloadingKey
        ]

        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]
        ) else {
            throw NSError(domain: "ICloudMaterializer", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to enumerate directory: \(url.path)"])
        }

        var files: [ICloudFileInfo] = []
        let basePath = url.path

        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(forKeys: resourceKeys)

            // Skip directories
            if values.isDirectory == true { continue }

            // Get relative path
            let fullPath = fileURL.path
            var relativePath = String(fullPath.dropFirst(basePath.count))
            if relativePath.hasPrefix("/") {
                relativePath = String(relativePath.dropFirst())
            }

            let size = Int64(values.fileSize ?? 0)
            let modDate = values.contentModificationDate ?? Date.distantPast

            // Check iCloud eviction status
            let downloadStatus = values.ubiquitousItemDownloadingStatus
            let isEvicted = downloadStatus == .notDownloaded || downloadStatus == nil

            files.append(ICloudFileInfo(
                url: fileURL,
                relativePath: relativePath,
                size: size,
                modificationDate: modDate,
                isEvicted: isEvicted
            ))
        }

        return files
    }

    // MARK: - Materialize File

    /// Downloads a single iCloud file to local storage
    /// Returns true if the file was successfully materialized (or was already local)
    func materializeFile(at url: URL, timeout: TimeInterval? = nil) async throws {
        let fm = FileManager.default
        let effectiveTimeout = timeout ?? materializationTimeout

        // Check current status
        let values = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey])

        if values.ubiquitousItemDownloadingStatus == .current {
            return // Already downloaded
        }

        // Start downloading
        try fm.startDownloadingUbiquitousItem(at: url)

        // Wait for download to complete
        let startTime = Date()
        while true {
            try Task.checkCancellation()

            let currentValues = try url.resourceValues(forKeys: [
                .ubiquitousItemDownloadingStatusKey,
                .ubiquitousItemIsDownloadingKey
            ])

            if currentValues.ubiquitousItemDownloadingStatus == .current {
                return // Download complete
            }

            // Check timeout
            if Date().timeIntervalSince(startTime) > effectiveTimeout {
                throw NSError(domain: "ICloudMaterializer", code: -2,
                              userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for iCloud download: \(url.lastPathComponent)"])
            }

            try await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
    }

    // MARK: - Evict File

    /// Evicts a file from local storage, keeping only the iCloud stub
    func evictFile(at url: URL) {
        do {
            try FileManager.default.evictUbiquitousItem(at: url)
        } catch {
            // Eviction failure is non-fatal — the file stays on disk
            print("⚠️ [Materializer] Could not evict \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    // MARK: - Post-Sync Self-Eviction

    struct EvictionSummary {
        /// Files that were dataless before the run and are dataless again.
        var evicted: Int = 0
        /// Files the run never materialized — still `.notDownloaded`, nothing to do.
        var untouched: Int = 0
        /// Files skipped for safety: gone, no longer ubiquitous, or mid-upload.
        var skipped: Int = 0
        /// Bytes handed back to the volume (sum of evicted file sizes).
        var reclaimedBytes: Int64 = 0
    }

    /// Put back exactly what the backup pulled down.
    ///
    /// `candidates` is `SyncPreScanResult.datalessICloudItems` — the files that were
    /// `.notDownloaded` when the run started. Reading them is what materialized them,
    /// so evicting precisely this set restores the volume to its pre-run state. Files
    /// that were already local before the run are NOT in the set and are never
    /// touched: "back up my iCloud Drive" must not silently undo a user's decision to
    /// keep a project folder offline-available.
    ///
    /// Blocking filesystem work — call it off the cooperative pool. Never throws:
    /// every failure mode here (item vanished, upload in flight, permission) is
    /// "leave the file on disk", which is the safe outcome.
    ///
    /// - Note: Runs while the caller still holds the source's security scope.
    static func evictRematerialized(_ candidates: [URL]) -> EvictionSummary {
        var summary = EvictionSummary()
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemIsUploadingKey,
            .ubiquitousItemUploadingErrorKey,
            .fileSizeKey,
        ]

        for url in candidates {
            guard let values = try? url.resourceValues(forKeys: keys) else {
                // Deleted mid-run, or no longer readable. Nothing to reclaim.
                summary.skipped += 1
                continue
            }

            guard let status = values.ubiquitousItemDownloadingStatus else {
                // No longer an iCloud item (replaced by a plain local file?).
                // evictUbiquitousItem on a non-ubiquitous path is not a safe no-op.
                summary.skipped += 1
                continue
            }

            if status == .notDownloaded {
                // rclone never read it — filtered out, or the run stopped early.
                summary.untouched += 1
                continue
            }

            // Only evict when the cloud demonstrably holds the content. These files
            // were dataless at scan time, so local-only edits are near-impossible —
            // but eviction discards the local copy, and "near-impossible" is not a
            // good enough reason to risk being the one who deletes the user's data.
            if values.ubiquitousItemIsUploading == true || values.ubiquitousItemUploadingError != nil {
                summary.skipped += 1
                continue
            }

            let size = Int64(values.fileSize ?? 0)
            do {
                try fm.evictUbiquitousItem(at: url)
                summary.evicted += 1
                summary.reclaimedBytes += size
            } catch {
                summary.skipped += 1
            }
        }

        return summary
    }

    // MARK: - Materialize-Sync-Evict Loop

    /// Performs the full materialize → upload → evict loop for an iCloud source directory.
    ///
    /// Flow:
    /// 1. Scan the source directory for all files and their iCloud status
    /// 2. List destination files via rclone to determine what needs uploading
    /// 3. For each file that needs uploading:
    ///    a. Materialize (download from iCloud) if evicted
    ///    b. Upload to remote via rclone operations/copyfile
    ///    c. Evict (free local storage) if it was evicted before
    /// 4. Optionally delete files on remote that no longer exist locally (sync mode)
    func performMaterializeSync(
        sourceURL: URL,
        destinationRemote: String,
        destinationPath: String,
        syncType: ScheduledSync.SyncType,
        syncName: String,
        execution: inout SyncExecution,
        progressCallback: ((MaterializeProgress) -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()

        // Phase 1: Scan source directory
        progressCallback?(MaterializeProgress(
            totalFiles: 0, processedFiles: 0, currentFile: "",
            bytesTransferred: 0, totalBytes: 0, phase: .scanning
        ))

        print("📂 [Materializer] Scanning source directory: \(sourceURL.path)")
        let sourceFiles = try scanDirectory(at: sourceURL)
        print("📂 [Materializer] Found \(sourceFiles.count) files (\(sourceFiles.filter { $0.isEvicted }.count) evicted)")

        let totalBytes = sourceFiles.reduce(Int64(0)) { $0 + $1.size }
        execution.totalFiles = sourceFiles.count
        execution.totalBytes = totalBytes

        try Task.checkCancellation()

        // Phase 2: List destination files via rclone to compare
        progressCallback?(MaterializeProgress(
            totalFiles: sourceFiles.count, processedFiles: 0, currentFile: "",
            bytesTransferred: 0, totalBytes: totalBytes, phase: .comparing
        ))

        let destFiles = try await listRemoteFiles(remote: destinationRemote, path: destinationPath)
        print("📂 [Materializer] Destination has \(destFiles.count) files")

        // Build destination lookup: relativePath → (size, modTime)
        var destLookup: [String: (size: Int64, modTime: String)] = [:]
        for df in destFiles {
            destLookup[df.path] = (df.size, df.modTime)
        }

        // Phase 3: Determine which files need uploading
        var filesToUpload: [ICloudFileInfo] = []
        for file in sourceFiles {
            if let dest = destLookup[file.relativePath] {
                // File exists on remote — check if it needs updating
                // Compare size (quick check) and modification time
                if dest.size == file.size {
                    continue // Same size, skip (rclone will do full check if needed)
                }
            }
            filesToUpload.append(file)
        }

        // Sort by size ascending — upload smaller files first for quick wins
        filesToUpload.sort { $0.size < $1.size }

        print("📂 [Materializer] \(filesToUpload.count) files need uploading")

        // Phase 4: Materialize → Upload → Evict loop
        var processedCount = 0
        var bytesUploaded: Int64 = 0
        var errorCount = 0

        for file in filesToUpload {
            try Task.checkCancellation()

            processedCount += 1
            let wasEvicted = file.isEvicted

            // Update progress
            progressCallback?(MaterializeProgress(
                totalFiles: filesToUpload.count,
                processedFiles: processedCount,
                currentFile: file.relativePath,
                bytesTransferred: bytesUploaded,
                totalBytes: filesToUpload.reduce(Int64(0)) { $0 + $1.size },
                phase: wasEvicted ? .materializing : .uploading
            ))

            do {
                // Step A: Materialize if evicted
                if wasEvicted {
                    print("☁️ [Materializer] Materializing: \(file.relativePath) (\(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)))")
                    try await materializeFile(at: file.url)
                    print("✅ [Materializer] Materialized: \(file.relativePath)")
                }

                try Task.checkCancellation()

                // Step B: Upload via rclone
                progressCallback?(MaterializeProgress(
                    totalFiles: filesToUpload.count,
                    processedFiles: processedCount,
                    currentFile: file.relativePath,
                    bytesTransferred: bytesUploaded,
                    totalBytes: filesToUpload.reduce(Int64(0)) { $0 + $1.size },
                    phase: .uploading
                ))

                print("⬆️ [Materializer] Uploading: \(file.relativePath)")
                try await copyFileToRemote(
                    localPath: file.url.path,
                    remote: destinationRemote,
                    remotePath: destinationPath.isEmpty ? file.relativePath : "\(destinationPath)/\(file.relativePath)"
                )

                bytesUploaded += file.size
                execution.bytesTransferred = bytesUploaded
                execution.filesTransferred = processedCount
                if execution.totalBytes > 0 {
                    execution.progress = Double(bytesUploaded) / Double(execution.totalBytes)
                }

                print("✅ [Materializer] Uploaded: \(file.relativePath)")

                // Step C: Evict if it was evicted before (free space for next file)
                if wasEvicted {
                    progressCallback?(MaterializeProgress(
                        totalFiles: filesToUpload.count,
                        processedFiles: processedCount,
                        currentFile: file.relativePath,
                        bytesTransferred: bytesUploaded,
                        totalBytes: filesToUpload.reduce(Int64(0)) { $0 + $1.size },
                        phase: .evicting
                    ))

                    evictFile(at: file.url)
                    print("🗑️ [Materializer] Evicted: \(file.relativePath)")
                }

            } catch is CancellationError {
                throw CancellationError()
            } catch {
                errorCount += 1
                print("❌ [Materializer] Failed to process \(file.relativePath): \(error.localizedDescription)")

                // If file was materialized but upload failed, still try to evict
                if wasEvicted {
                    evictFile(at: file.url)
                }

                // Continue with next file rather than aborting entire sync
                continue
            }
        }

        // Phase 5: Handle deletions (sync mode only — remove remote files that don't exist locally)
        if syncType == .sync {
            let sourceRelativePaths = Set(sourceFiles.map { $0.relativePath })
            var deletedCount = 0

            for destFile in destFiles {
                if !sourceRelativePaths.contains(destFile.path) {
                    do {
                        try await deleteRemoteFile(remote: destinationRemote, path: destFile.path)
                        deletedCount += 1
                    } catch {
                        print("⚠️ [Materializer] Failed to delete remote \(destFile.path): \(error.localizedDescription)")
                    }
                }
            }

            execution.deletes = deletedCount
            if deletedCount > 0 {
                print("🗑️ [Materializer] Deleted \(deletedCount) files from remote")
            }
        }

        // Final stats
        execution.errors = errorCount
        execution.filesTransferred = processedCount - errorCount
        execution.checks = sourceFiles.count

        if errorCount > 0 {
            execution.errorMessage = String(localized: "\(errorCount) file(s) failed to upload")
        }

        print("✅ [Materializer] Complete: \(processedCount - errorCount)/\(filesToUpload.count) files uploaded, \(errorCount) errors")
    }

    // MARK: - Rclone RC API Helpers

    /// Remote file info from rclone list
    struct RemoteFileEntry {
        let path: String
        let size: Int64
        let modTime: String
        let isDir: Bool
    }

    /// Lists files on a remote via rclone RC API
    private func listRemoteFiles(remote: String, path: String) async throws -> [RemoteFileEntry] {
        let rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("operations/list")

        var request = URLRequest(url: rcUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        addAuth(to: &request)

        let params: [String: Any] = [
            "fs": "\(remote):\(path)",
            "remote": "",
            "opt": [
                "recurse": true,
                "noModTime": false,
                "showHash": false
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: params)

        let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            // If remote path doesn't exist yet, return empty list
            return []
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["list"] as? [[String: Any]] else {
            return []
        }

        return list.compactMap { item in
            guard let itemPath = item["Path"] as? String else { return nil }
            let size = item["Size"] as? Int64 ?? 0
            let modTime = item["ModTime"] as? String ?? ""
            let isDir = item["IsDir"] as? Bool ?? false
            if isDir { return nil }
            return RemoteFileEntry(path: itemPath, size: size, modTime: modTime, isDir: isDir)
        }
    }

    /// Copies a single local file to a remote via rclone RC API
    private func copyFileToRemote(localPath: String, remote: String, remotePath: String) async throws {
        let rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("operations/copyfile")

        var request = URLRequest(url: rcUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 3600 // 1 hour for large files
        addAuth(to: &request)

        // Split remotePath into directory and filename
        let remoteDir = (remotePath as NSString).deletingLastPathComponent
        let remoteFileName = (remotePath as NSString).lastPathComponent

        // Split localPath into directory and filename
        let localURL = URL(fileURLWithPath: localPath)
        let localDir = localURL.deletingLastPathComponent().path
        let localFileName = localURL.lastPathComponent

        let params: [String: Any] = [
            "srcFs": localDir,
            "srcRemote": localFileName,
            "dstFs": "\(remote):\(remoteDir)",
            "dstRemote": remoteFileName
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: params)

        let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            let errorMsg = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw NSError(domain: "ICloudMaterializer", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "Upload failed for \(localPath): \(errorMsg)"])
        }
    }

    /// Deletes a file on a remote via rclone RC API
    private func deleteRemoteFile(remote: String, path: String) async throws {
        let rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("operations/deletefile")

        var request = URLRequest(url: rcUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        addAuth(to: &request)

        let fileURL = URL(fileURLWithPath: path)
        let dir = fileURL.deletingLastPathComponent().path
        let fileName = fileURL.lastPathComponent

        let params: [String: Any] = [
            "fs": "\(remote):\(dir)",
            "remote": fileName
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: params)

        let (_, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw NSError(domain: "ICloudMaterializer", code: -4,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to delete remote file: \(path)"])
        }
    }

    /// Adds HTTP Basic Auth to a request
    private func addAuth(to request: inout URLRequest) {
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let loginString = "\(defaultUser):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }
    }
}
