//
//  FileCopyOperation.swift
//  Enter Space
//
//  File copy operation manager for drag and drop operations
//

import Foundation
import Combine

// Represents a single file or folder copy operation
struct CopyOperation: Identifiable {
    let id = UUID()
    let contextId: String // Window/context identifier to scope progress display
    let sourcePath: String
    let sourceRemote: String? // nil for local files
    let destinationPath: String
    let destinationRemote: String? // nil for local files
    let fileName: String
    let isDirectory: Bool
    var progress: Double = 0.0
    var bytesTransferred: Int64 = 0
    var totalBytes: Int64
    var status: CopyStatus = .pending
    var error: String?

    enum CopyStatus {
        case pending
        case copying
        case completed
        case failed
        case cancelled
    }
}

// Manages all file copy operations
@MainActor
class FileCopyManager: ObservableObject {
    static let shared = FileCopyManager()

    @Published var operations: [CopyOperation] = []
    @Published var isExpanded: Bool = false

    /// Active tasks keyed by operation ID for cancellation support
    private var activeTasks: [UUID: Task<Void, Never>] = [:]

    private init() {}

    // Add a new copy operation (auto-starts the copy)
    func addCopyOperation(
        contextId: String,
        sourcePath: String,
        sourceRemote: String?,
        destinationPath: String,
        destinationRemote: String?,
        fileName: String,
        isDirectory: Bool,
        totalBytes: Int64
    ) {
        let operation = CopyOperation(
            contextId: contextId,
            sourcePath: sourcePath,
            sourceRemote: sourceRemote,
            destinationPath: destinationPath,
            destinationRemote: destinationRemote,
            fileName: fileName,
            isDirectory: isDirectory,
            totalBytes: totalBytes
        )
        operations.append(operation)

        // Automatically expand when new operation is added
        if !isExpanded {
            isExpanded = true
        }

        // Start the copy operation and track the task for cancellation
        let operationId = operation.id
        let task = Task {
            await performCopy(operationId: operationId)
            activeTasks.removeValue(forKey: operationId)
        }
        activeTasks[operationId] = task
    }

    /// Add a paste operation for manual progress tracking (used by clipboard paste)
    /// Returns the operation ID for progress updates
    @discardableResult
    func addPasteOperation(
        contextId: String,
        sourcePath: String,
        sourceRemote: String?,
        destinationPath: String,
        destinationRemote: String?,
        fileName: String,
        isDirectory: Bool,
        totalBytes: Int64 = 0
    ) -> UUID {
        let operation = CopyOperation(
            contextId: contextId,
            sourcePath: sourcePath,
            sourceRemote: sourceRemote,
            destinationPath: destinationPath,
            destinationRemote: destinationRemote,
            fileName: fileName,
            isDirectory: isDirectory,
            totalBytes: totalBytes
        )
        operations.append(operation)

        // Automatically expand when new operation is added
        if !isExpanded {
            isExpanded = true
        }

        // Mark as copying immediately
        if let index = operations.firstIndex(where: { $0.id == operation.id }) {
            operations[index].status = .copying
        }

        return operation.id
    }

    // Update progress for an operation
    func updateProgress(operationId: UUID, bytesTransferred: Int64, totalBytes: Int64) {
        guard let index = operations.firstIndex(where: { $0.id == operationId }) else { return }
        operations[index].bytesTransferred = bytesTransferred
        operations[index].totalBytes = totalBytes
        operations[index].progress = totalBytes > 0 ? Double(bytesTransferred) / Double(totalBytes) : 0.0
        operations[index].status = .copying
    }

    // Mark operation as completed
    func completeOperation(operationId: UUID) {
        guard let index = operations.firstIndex(where: { $0.id == operationId }) else { return }
        operations[index].status = .completed
        operations[index].progress = 1.0

        // Auto-remove only THIS completed operation after a delay (not all completed ops)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            self.operations.removeAll { $0.id == operationId }

            // Auto-collapse if no operations remain
            if self.operations.isEmpty {
                self.isExpanded = false
                NotificationCenter.default.post(name: NSNotification.Name("FileCopyOperationsCompleted"), object: nil)
            }

            // Successful file transfer — count as a significant win and maybe ask for a review
            AppStoreRatingManager.shared.recordSignificantAction()
        }
    }

    // Mark operation as failed
    func failOperation(operationId: UUID, error: String) {
        guard let index = operations.firstIndex(where: { $0.id == operationId }) else { return }
        operations[index].status = .failed
        operations[index].error = error
    }

    // Cancel an active operation
    func cancelOperation(operationId: UUID) {
        // Cancel the underlying task
        activeTasks[operationId]?.cancel()
        activeTasks.removeValue(forKey: operationId)

        guard let index = operations.firstIndex(where: { $0.id == operationId }) else { return }
        operations[index].status = .cancelled

        // Auto-remove cancelled operations after a short delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            self.operations.removeAll { $0.id == operationId }
            if self.operations.isEmpty {
                self.isExpanded = false
            }
        }
    }

    // Cancel all active operations for a context
    func cancelAllOperations(forContext contextId: String) {
        let contextOps = operations.filter { $0.contextId == contextId && ($0.status == .copying || $0.status == .pending) }
        for op in contextOps {
            cancelOperation(operationId: op.id)
        }
    }

    // Remove completed operations
    func removeCompletedOperations() {
        let hadCompletedOps = operations.contains { $0.status == .completed }
        operations.removeAll { $0.status == .completed }

        // Auto-collapse if no operations remain
        if operations.isEmpty {
            isExpanded = false

            // Notify that all operations are complete so file views can refresh
            if hadCompletedOps {
                NotificationCenter.default.post(name: NSNotification.Name("FileCopyOperationsCompleted"), object: nil)
            }
        }
    }

    // Remove failed operations
    func removeFailedOperations() {
        operations.removeAll { $0.status == .failed }

        // Auto-collapse if no operations remain
        if operations.isEmpty {
            isExpanded = false
        }
    }

    // Clear all operations
    func clearAll() {
        operations.removeAll()
        isExpanded = false
    }

    // Perform the actual copy operation
    private func performCopy(operationId: UUID) async {
        guard let index = operations.firstIndex(where: { $0.id == operationId }) else { return }
        let operation = operations[index]

        do {
            // Check for cancellation before starting
            try Task.checkCancellation()

            // Saving to this device is reading your own files; sending to a
            // location is a copy job.
            if operation.destinationRemote != nil, !FreeAccess.require(.copying) {
                throw FreeAccess.Refusal(feature: .copying)
            }

            // Update status to copying
            operations[index].status = .copying

            // Determine copy type and perform appropriate operation
            if operation.sourceRemote == nil && operation.destinationRemote == nil {
                // Local to local copy
                try await copyLocalToLocal(operation: operation)
            } else if operation.sourceRemote != nil && operation.destinationRemote == nil {
                // Remote to local copy
                try await copyRemoteToLocal(operation: operation)
            } else if operation.sourceRemote == nil && operation.destinationRemote != nil {
                // Local to remote copy
                try await copyLocalToRemote(operation: operation)
            } else {
                // Remote to remote copy
                try await copyRemoteToRemote(operation: operation)
            }

            completeOperation(operationId: operationId)
        } catch is CancellationError {
            // Already handled by cancelOperation
        } catch {
            failOperation(operationId: operationId, error: error.localizedDescription)
        }
    }

    // Copy from local to local
    private func copyLocalToLocal(operation: CopyOperation) async throws {
        let sourceURL = URL(fileURLWithPath: operation.sourcePath)
        let destURL = URL(fileURLWithPath: operation.destinationPath).appendingPathComponent(operation.fileName)

        // Use FileManager to copy
        try FileManager.default.copyItem(at: sourceURL, to: destURL)

        // Update progress (immediate for local copies)
        updateProgress(operationId: operation.id, bytesTransferred: operation.totalBytes, totalBytes: operation.totalBytes)
    }

    // Copy from remote to local
    private func copyRemoteToLocal(operation: CopyOperation) async throws {
        guard let remote = operation.sourceRemote else {
            throw NSError(domain: "FileCopyManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Source remote is nil"])
        }

        // Handle directory downloads recursively
        if operation.isDirectory {
            try await downloadDirectoryRecursively(operation: operation, remote: remote)
            return
        }

        // Construct remote path - ensure it starts with / for remote filesystem
        let remotePathString = operation.sourcePath.hasPrefix("/") ? operation.sourcePath : "/\(operation.sourcePath)"
        let sourcePath = URL.remotePath(remotePathString)
        let destURL = URL(fileURLWithPath: operation.destinationPath).appendingPathComponent(operation.fileName)

        print("🔽 Starting RemoteFiles.download: \(operation.fileName)")
        print("   From: \(remote):\(operation.sourcePath)")
        print("   To: \(destURL.path)")
        print("   Expected size: \(operation.totalBytes) bytes")

        // Create Progress object that reports back to FileCopyManager
        let progress = Progress(totalUnitCount: 100)

        // Monitor progress updates
        let progressObserver = progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            guard let self = self else { return }

            let bytesTransferred = Int64(Double(operation.totalBytes) * progress.fractionCompleted)

            Task { @MainActor in
                self.updateProgress(
                    operationId: operation.id,
                    bytesTransferred: bytesTransferred,
                    totalBytes: operation.totalBytes
                )
            }
        }

        // Use existing RemoteFiles.download with proper progress tracking
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            RemoteFiles.download(
                remote: remote,
                path: sourcePath,
                destination: destURL,
                progress: progress
            ) { error in
                progressObserver.invalidate()

                if let error = error {
                    print("❌ RemoteFiles.download failed: \(error.localizedDescription)")
                    continuation.resume(throwing: error)
                } else {
                    print("✅ RemoteFiles.download complete: \(operation.fileName)")
                    continuation.resume()
                }
            }
        }
    }

    // Download a directory recursively with proper progress tracking
    private func downloadDirectoryRecursively(operation: CopyOperation, remote: String) async throws {
        let destFolderURL = URL(fileURLWithPath: operation.destinationPath).appendingPathComponent(operation.fileName)

        print("📁 Starting recursive folder download: \(operation.fileName)")
        print("   From: \(remote):\(operation.sourcePath)")
        print("   To: \(destFolderURL.path)")

        // Create the destination folder
        try FileManager.default.createDirectory(at: destFolderURL, withIntermediateDirectories: true)

        // Calculate total size recursively first
        let totalSize = await calculateTotalSize(remote: remote, path: operation.sourcePath)
        print("📁 Total size to download: \(totalSize) bytes")

        // Update operation with accurate total size
        if totalSize > 0 {
            updateProgress(operationId: operation.id, bytesTransferred: 0, totalBytes: totalSize)
        }

        // Track cumulative downloaded bytes across all recursive calls
        let progressTracker = DownloadProgress()

        // Download contents recursively
        try await downloadDirectoryContents(
            remote: remote,
            sourcePath: operation.sourcePath,
            destFolder: destFolderURL,
            operationId: operation.id,
            totalBytes: totalSize,
            progressTracker: progressTracker
        )

        print("📁 Completed folder download: \(operation.fileName)")
    }

    // Calculate total size of all files in a directory recursively
    private func calculateTotalSize(remote: String, path: String) async -> Int64 {
        let sourcePath = URL.remotePath(path)

        let files = await withCheckedContinuation { (continuation: CheckedContinuation<[RemoteFile], Never>) in
            RemoteFiles.load(remote: remote, path: sourcePath) { error, files in
                continuation.resume(returning: error != nil ? [] : files)
            }
        }

        var totalSize: Int64 = 0
        for file in files {
            if file.isDir {
                let childPath = (sourcePath.path as NSString).appendingPathComponent(file.name)
                totalSize += await calculateTotalSize(remote: remote, path: childPath)
            } else {
                totalSize += file.size
            }
        }
        return totalSize
    }

    // Wrapper class for tracking downloaded bytes across recursive calls
    // Marked @unchecked Sendable because it's only accessed sequentially within async/await flow
    private final class DownloadProgress: @unchecked Sendable {
        var downloadedBytes: Int64 = 0
    }

    // Download directory contents with progress tracking
    private func downloadDirectoryContents(
        remote: String,
        sourcePath: String,
        destFolder: URL,
        operationId: UUID,
        totalBytes: Int64,
        progressTracker: DownloadProgress
    ) async throws {
        let sourceURL = URL.remotePath(sourcePath)

        let files = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[RemoteFile], Error>) in
            RemoteFiles.load(remote: remote, path: sourceURL) { error, files in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: files)
                }
            }
        }

        print("📁 Found \(files.count) items in \(sourceURL.lastPathComponent)")

        for file in files {
            let childSourcePath = (sourceURL.path as NSString).appendingPathComponent(file.name)

            if file.isDir {
                // Create subdirectory and recurse
                let subFolder = destFolder.appendingPathComponent(file.name, isDirectory: true)
                try FileManager.default.createDirectory(at: subFolder, withIntermediateDirectories: true)

                try await downloadDirectoryContents(
                    remote: remote,
                    sourcePath: childSourcePath,
                    destFolder: subFolder,
                    operationId: operationId,
                    totalBytes: totalBytes,
                    progressTracker: progressTracker
                )
            } else {
                // Download the file
                let fileDestURL = destFolder.appendingPathComponent(file.name)
                let fileSourcePath = URL.remotePath(childSourcePath)

                print("   📄 Downloading: \(file.name)")

                let progress = Progress(totalUnitCount: 100)

                // Capture file size and tracker for progress updates
                let fileSize = file.size
                let tracker = progressTracker

                // Monitor progress for this file
                let progressObserver = progress.observe(\.fractionCompleted) { [weak self] prog, _ in
                    guard let self = self else { return }
                    let fileProgress = Int64(Double(fileSize) * prog.fractionCompleted)
                    let currentTotal = tracker.downloadedBytes + fileProgress

                    Task { @MainActor in
                        self.updateProgress(
                            operationId: operationId,
                            bytesTransferred: currentTotal,
                            totalBytes: totalBytes
                        )
                    }
                }

                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    RemoteFiles.download(
                        remote: remote,
                        path: fileSourcePath,
                        destination: fileDestURL,
                        progress: progress
                    ) { error in
                        progressObserver.invalidate()

                        if let error = error {
                            print("   ❌ Failed: \(file.name) - \(error.localizedDescription)")
                            continuation.resume(throwing: error)
                        } else {
                            print("   ✅ Downloaded: \(file.name)")
                            continuation.resume()
                        }
                    }
                }

                // Update cumulative downloaded bytes
                progressTracker.downloadedBytes += fileSize

                // Update progress with final bytes for this file
                updateProgress(
                    operationId: operationId,
                    bytesTransferred: progressTracker.downloadedBytes,
                    totalBytes: totalBytes
                )
            }
        }
    }

    // Copy from local to remote
    private func copyLocalToRemote(operation: CopyOperation) async throws {
        guard let remote = operation.destinationRemote else {
            throw NSError(domain: "FileCopyManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Destination remote is nil"])
        }

        let sourceURL = URL(fileURLWithPath: operation.sourcePath)

        // Re-acquire security-scoped access — the original URL from drag-and-drop may have
        // been released by the time this async operation runs. On macOS, this ensures
        // the app retains access to dragged files/folders outside the sandbox.
        let didStartAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        // Handle directory uploads using sync/copy.
        // Use EVERY possible method to detect directories — drag-and-drop URLs are unreliable.
        var isDir = operation.isDirectory
        if !isDir {
            // Method 1: FileManager
            var isDirCheck: ObjCBool = false
            if FileManager.default.fileExists(atPath: operation.sourcePath, isDirectory: &isDirCheck), isDirCheck.boolValue {
                isDir = true
                print("📁 [FileCopyManager] Re-detected as directory (FileManager): \(operation.sourcePath)")
            }
        }
        if !isDir {
            // Method 2: POSIX stat
            var statInfo = stat()
            if stat(operation.sourcePath, &statInfo) == 0 && (statInfo.st_mode & S_IFMT) == S_IFDIR {
                isDir = true
                print("📁 [FileCopyManager] Re-detected as directory (stat): \(operation.sourcePath)")
            }
        }
        if !isDir {
            // Method 3: URL resource values
            if let rv = try? sourceURL.resourceValues(forKeys: [.isDirectoryKey]), rv.isDirectory == true {
                isDir = true
                print("📁 [FileCopyManager] Re-detected as directory (resourceValues): \(operation.sourcePath)")
            }
        }
        if !isDir {
            // Method 4: Can we enumerate it? If yes, it's a directory.
            if let _ = try? FileManager.default.contentsOfDirectory(atPath: operation.sourcePath) {
                isDir = true
                print("📁 [FileCopyManager] Re-detected as directory (contentsOfDirectory): \(operation.sourcePath)")
            }
        }
        if !isDir {
            // Method 5: Can we open it as a regular file? If NOT, treat as directory.
            if let fh = FileHandle(forReadingAtPath: operation.sourcePath) {
                fh.closeFile() // It's a regular file
            } else {
                // Can't open as file — likely a directory
                isDir = true
                print("📁 [FileCopyManager] Detected as directory (can't open as file): \(operation.sourcePath)")
            }
        }
        print("📁 [FileCopyManager] Final isDirectory=\(isDir) for: \(operation.sourcePath)")
        if isDir {
            try await uploadDirectoryToRemote(operation: operation, remote: remote)
            return
        }

        // Construct the destination path as a URL
        let destinationPath = operation.destinationPath.isEmpty ?
            URL.remotePath("/\(operation.fileName)") :
            URL.remotePath("/\(operation.destinationPath)/\(operation.fileName)")

        // Backup existing file if versioning is enabled (before overwriting)
        let remoteFilePath = destinationPath.path.hasPrefix("/") ?
            String(destinationPath.path.dropFirst()) : destinationPath.path
        do {
            let didBackup = try await DirectRcloneInterface.shared.backupBeforeModify(remote: remote, path: remoteFilePath)
            if didBackup {
                print("📦 [FileCopyManager] Backed up existing file before overwrite: \(remoteFilePath)")
            }
        } catch {
            print("⚠️ [FileCopyManager] Failed to backup file (continuing anyway): \(error.localizedDescription)")
        }

        print("🔼 Starting RemoteFiles.upload: \(operation.fileName)")
        print("   From: \(sourceURL.path)")
        print("   To: \(remote):\(destinationPath.path)")
        print("   Size: \(operation.totalBytes) bytes")

        // Create Progress object that reports back to FileCopyManager
        let progress = Progress(totalUnitCount: 100)

        // Monitor progress updates
        let progressObserver = progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            guard let self = self else { return }

            let bytesTransferred = Int64(Double(operation.totalBytes) * progress.fractionCompleted)

            Task { @MainActor in
                self.updateProgress(
                    operationId: operation.id,
                    bytesTransferred: bytesTransferred,
                    totalBytes: operation.totalBytes
                )
            }
        }

        // Use existing RemoteFiles.upload with proper progress tracking
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                RemoteFiles.upload(
                    remote: remote,
                    path: destinationPath.path,
                    source: sourceURL,
                    progress: progress,
                    preserveSource: true
                ) { error in
                    progressObserver.invalidate()

                    if let error = error {
                        print("❌ RemoteFiles.upload failed: \(error.localizedDescription)")
                        continuation.resume(throwing: error)
                    } else {
                        print("✅ RemoteFiles.upload complete: \(operation.fileName)")
                        continuation.resume()
                    }
                }
            }
        } catch {
            // Last resort: if single-file upload failed because source is actually a directory,
            // retry with directory upload. This catches the case where ALL detection methods failed.
            let errDesc = error.localizedDescription.lowercased()
            if errDesc.contains("directory") || errDesc.contains("is a directory") || errDesc.contains("not a file") {
                print("📁 [FileCopyManager] Upload failed with directory error — retrying as directory upload")
                try await uploadDirectoryToRemote(operation: operation, remote: remote)
            } else {
                throw error
            }
        }
    }

    // Upload a directory to remote using sync/copy
    private func uploadDirectoryToRemote(operation: CopyOperation, remote: String) async throws {
        let sourceURL = URL(fileURLWithPath: operation.sourcePath)

        // Construct the destination path
        var destPath = operation.destinationPath.isEmpty ? operation.fileName : "\(operation.destinationPath)/\(operation.fileName)"
        if destPath.hasPrefix("/") {
            destPath = String(destPath.dropFirst())
        }

        print("📁 Starting directory upload via sync/copy: \(operation.fileName)")
        print("   From: \(sourceURL.path)")
        print("   To: \(remote):\(destPath)")
        print("   Size: \(operation.totalBytes) bytes")

        // Use rclone sync/copy for directory upload
        let copyUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("sync/copy")
        var request = URLRequest(url: copyUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Add authentication for local rclone server
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let loginString = "\(defaultUser):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                let base64LoginString = loginData.base64EncodedString()
                request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
            }
        }

        // For local to remote, srcFs is the local path, dstFs is remote:path
        let json: [String: Any] = [
            "srcFs": sourceURL.path,
            "dstFs": "\(remote):\(destPath)",
            "createEmptySrcDirs": true
        ]

        print("📋 sync/copy JSON: \(json)")
        request.httpBody = try JSONSerialization.data(withJSONObject: json)

        // Set a longer timeout for directory uploads
        request.timeoutInterval = 600 // 10 minutes

        let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

        // Check HTTP response
        if let httpResponse = response as? HTTPURLResponse {
            if httpResponse.statusCode >= 400 {
                let responseBody = String(data: data, encoding: .utf8) ?? "Unknown error"
                print("❌ sync/copy failed with status \(httpResponse.statusCode): \(responseBody)")
                throw NSError(domain: "FileCopyManager", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "Upload failed: \(responseBody)"])
            }
        }

        print("✅ Directory upload complete: \(operation.fileName)")
        updateProgress(operationId: operation.id, bytesTransferred: operation.totalBytes, totalBytes: operation.totalBytes)
    }

    // Copy from remote to remote
    private func copyRemoteToRemote(operation: CopyOperation) async throws {
        guard let sourceRemote = operation.sourceRemote,
              let destRemote = operation.destinationRemote else {
            throw NSError(domain: "FileCopyManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Remote is nil"])
        }

        // Backup existing file if versioning is enabled on destination remote (before overwriting)
        let destFilePath = "\(operation.destinationPath)/\(operation.fileName)"
        do {
            let didBackup = try await DirectRcloneInterface.shared.backupBeforeModify(remote: destRemote, path: destFilePath)
            if didBackup {
                print("📦 [FileCopyManager] Backed up existing file before overwrite: \(destRemote):\(destFilePath)")
            }
        } catch {
            print("⚠️ [FileCopyManager] Failed to backup file (continuing anyway): \(error.localizedDescription)")
        }

        // Use rclone copy operation
        let copyUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("operations/copyfile")
        var request = URLRequest(url: copyUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Add authentication for local rclone server
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let loginString = "\(defaultUser):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                let base64LoginString = loginData.base64EncodedString()
                request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
            }
        }

        let params: [String: Any] = [
            "srcFs": "\(sourceRemote):",
            "srcRemote": operation.sourcePath,
            "dstFs": "\(destRemote):",
            "dstRemote": "\(operation.destinationPath)/\(operation.fileName)"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: params)

        let (_, _) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

        updateProgress(operationId: operation.id, bytesTransferred: operation.totalBytes, totalBytes: operation.totalBytes)
    }

    var activeOperationsCount: Int {
        operations.filter { $0.status == .copying || $0.status == .pending }.count
    }

    var completedOperationsCount: Int {
        operations.filter { $0.status == .completed }.count
    }

    var failedOperationsCount: Int {
        operations.filter { $0.status == .failed }.count
    }

    // Context-filtered operations
    func operations(forContext contextId: String) -> [CopyOperation] {
        operations.filter { $0.contextId == contextId }
    }

    func activeOperationsCount(forContext contextId: String) -> Int {
        operations.filter { $0.contextId == contextId && ($0.status == .copying || $0.status == .pending) }.count
    }

    func completedOperationsCount(forContext contextId: String) -> Int {
        operations.filter { $0.contextId == contextId && $0.status == .completed }.count
    }

    func failedOperationsCount(forContext contextId: String) -> Int {
        operations.filter { $0.contextId == contextId && $0.status == .failed }.count
    }

    func hasOperations(forContext contextId: String) -> Bool {
        operations.contains { $0.contextId == contextId }
    }

    // Remove completed operations for a specific context
    func removeCompletedOperations(forContext contextId: String) {
        let hadCompletedOps = operations.contains { $0.contextId == contextId && $0.status == .completed }
        operations.removeAll { $0.contextId == contextId && $0.status == .completed }

        // Notify that operations are complete so file views can refresh
        if hadCompletedOps {
            NotificationCenter.default.post(name: NSNotification.Name("FileCopyOperationsCompleted"), object: nil)
        }
    }

    // Remove failed operations for a specific context
    func removeFailedOperations(forContext contextId: String) {
        operations.removeAll { $0.contextId == contextId && $0.status == .failed }
    }
}
