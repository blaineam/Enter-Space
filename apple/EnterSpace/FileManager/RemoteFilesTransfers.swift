//
//  RemoteFilesTransfers.swift
//  Enter Space
//
//  The data movement behind RemoteFilesView's paste, cut-and-move and drop
//  handling, taken out of the view so it can run against a remote without a
//  window: clipboard items to a destination (a local import is uploaded, a
//  remote item is copied or moved with rclone), and a dropped file or folder
//  staged into the app's temp directory and queued for upload.
//

import Foundation
import UniformTypeIdentifiers

@MainActor
enum RemoteFilesTransfers {

    /// Copy a clipboard item to `destinationPath` on `destinationRemote`.
    /// A "local" source (a document handed to the app) is uploaded; anything
    /// else is an rclone remote-to-remote copy.
    static func copy(
        clipboardItem: ClipboardItem,
        destinationPath: URL,
        destinationRemote: String,
        completion: @escaping (Error?) -> Void
    ) {
        if !FreeAccess.require(.copying) {
            completion(FreeAccess.Refusal(feature: .copying))
            return
        }
        let file = clipboardItem.file
        let sourceRemote = clipboardItem.sourceRemote
        // For remote paths, use URL(string:) with percent encoding to preserve remote path structure
        // URL(fileURLWithPath:) resolves against the current directory which breaks remote paths
        let encodedPath = file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path
        guard let sourcePath = URL(string: encodedPath) else {
            completion(NSError(domain: "RemoteFilesView", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid source file path"]))
            return
        }
        
        // Check if this is an imported document (local file)
        if sourceRemote == "local" {
            // This is a local file import, need to use upload
            let progress = Progress(totalUnitCount: 100)
            
            // Create a file URL from the path - need to handle both file:// URLs and plain paths
            var sourceFileURL: URL
            if file.path.hasPrefix("file://") {
                sourceFileURL = URL(string: file.path) ?? URL(fileURLWithPath: file.path)
            } else {
                sourceFileURL = URL(fileURLWithPath: file.path)
            }
            
            print("📋 Attempting to upload local file from: \(sourceFileURL.path)")
            
            // For shared files, we need to check if they exist and create a security bookmark
            var didStartAccess = false
            if sourceFileURL.path.contains("/tmp/") || sourceFileURL.path.contains("/private/var/mobile/Containers/") {
                // This is likely a shared file that needs security scoped access
                didStartAccess = sourceFileURL.startAccessingSecurityScopedResource()
                if !didStartAccess {
                    print("⚠️ Could not access security scoped resource, attempting direct access")
                }
            }
            
            // Verify the file exists before attempting upload
            var fileExists = FileManager.default.fileExists(atPath: sourceFileURL.path)
            
            // If file doesn't exist and it looks like it's in a shared location, try to resolve it differently
            if !fileExists && (sourceFileURL.path.contains("/tmp/") || sourceFileURL.path.contains("/private/var/mobile/Containers/")) {
                print("🔍 Attempting alternative path resolution for shared file...")
                
                // Try to find the file in the app's documents directory (where shared files are copied)
                if let documentsURL = getWritableTempDirectory()?.appendingPathComponent("../Documents"),
                   let fileName = sourceFileURL.path.components(separatedBy: "/").last {
                    let possibleURL = documentsURL.appendingPathComponent(fileName)
                    if FileManager.default.fileExists(atPath: possibleURL.path) {
                        print("✅ Found file in documents directory: \(possibleURL.path)")
                        // Use the documents copy instead
                        if didStartAccess {
                            sourceFileURL.stopAccessingSecurityScopedResource()
                        }
                        sourceFileURL = possibleURL
                        didStartAccess = sourceFileURL.startAccessingSecurityScopedResource()
                        fileExists = true
                    }
                }
            }
            
            guard fileExists else {
                if didStartAccess {
                    sourceFileURL.stopAccessingSecurityScopedResource()
                }
                let fileNotFoundError = NSError(
                    domain: NSCocoaErrorDomain, 
                    code: NSFileReadNoSuchFileError, 
                    userInfo: [
                        NSLocalizedDescriptionKey: "The file '\(file.name)' could not be found. It may have been moved or deleted after being shared to Enter Space. Try sharing the file again.",
                        NSFilePathErrorKey: sourceFileURL.path,
                        NSLocalizedRecoverySuggestionErrorKey: "Shared files are temporary. Please share the file to Enter Space again."
                    ]
                )
                print("❌ File not found at \(sourceFileURL.path)")
                completion(fileNotFoundError)
                return
            }
            
            // Upload the local file to the destination remote
            RemoteFiles.upload(
                remote: destinationRemote,
                path: destinationPath.path,
                source: sourceFileURL,
                progress: progress,
                preserveSource: clipboardItem.isTemporaryImport
            ) { uploadError in
                // Stop accessing security-scoped resource
                if didStartAccess {
                    sourceFileURL.stopAccessingSecurityScopedResource()
                }
                
                if let error = uploadError {
                    print("❌ Failed to upload local file: \(error)")
                } else {
                    print("✅ Successfully uploaded local file: \(file.name)")
                }
                
                completion(uploadError)
            }
        } else {
            // Use the new RemoteFiles.copy for remote-to-remote copy operations
            RemoteFiles.copy(
                srcRemote: sourceRemote,
                srcPath: sourcePath,
                dstRemote: destinationRemote,
                dstPath: destinationPath
            ) { error in
                completion(error)
            }
        }
    }

    /// Move a clipboard item. A "local" source is uploaded and then deleted
    /// (unless it is a temporary import, which is kept); anything else is an
    /// rclone rename across or within remotes.
    static func move(
        clipboardItem: ClipboardItem,
        destinationPath: URL,
        destinationRemote: String,
        completion: @escaping (Error?) -> Void
    ) {
        // Moving inside one location is renaming; anywhere else is a copy job.
        if clipboardItem.sourceRemote != destinationRemote, !FreeAccess.require(.copying) {
            completion(FreeAccess.Refusal(feature: .copying))
            return
        }
        let file = clipboardItem.file
        let sourceRemote = clipboardItem.sourceRemote
        // For remote paths, use URL(string:) with percent encoding to preserve remote path structure
        // URL(fileURLWithPath:) resolves against the current directory which breaks remote paths
        let encodedPath = file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path
        guard let sourcePath = URL(string: encodedPath) else {
            completion(NSError(domain: "RemoteFilesView", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid source file path"]))
            return
        }
        
        // Check if this is a local file being moved to a remote
        if sourceRemote == "local" {
            // For local files, we need to upload then delete
            copy(
                clipboardItem: clipboardItem,
                destinationPath: destinationPath,
                destinationRemote: destinationRemote
            ) { copyError in
                if let copyError = copyError {
                    completion(copyError)
                    return
                }
                
                // Only delete local file after move if it's not a temporary import
                if !clipboardItem.isTemporaryImport {
                    let localFileURL: URL
                    if file.path.hasPrefix("file://") {
                        localFileURL = URL(string: file.path) ?? URL(fileURLWithPath: file.path)
                    } else {
                        localFileURL = URL(fileURLWithPath: file.path)
                    }

                    print("🗑️ Deleting local file after move: \(localFileURL.path)")

                    // Start accessing security-scoped resource for deletion
                    var didStartAccess = false
                    if localFileURL.path.contains("/tmp/") || localFileURL.path.contains("/private/var/mobile/Containers/") {
                        didStartAccess = localFileURL.startAccessingSecurityScopedResource()
                        if !didStartAccess {
                            print("⚠️ Could not access security scoped resource for deletion")
                        }
                    }

                    defer {
                        if didStartAccess {
                            localFileURL.stopAccessingSecurityScopedResource()
                        }
                    }

                    do {
                        try FileManager.default.removeItem(at: localFileURL)
                        print("✅ Successfully deleted local file: \(file.name)")
                        completion(nil)
                    } catch {
                        print("❌ Failed to delete local file: \(error)")
                        completion(error)
                    }
                } else {
                    print("🔒 Preserving temporary import file: \(file.name)")
                    completion(nil)
                }
            }
        } else {
            // Use RemoteFiles.rename for remote-to-remote moves
            RemoteFiles.rename(
                srcRemote: sourceRemote,
                srcPath: sourcePath.path,
                dstRemote: destinationRemote,
                dstPath: destinationPath.path
            ) { error in
                completion(error)
            }
        }
    }

    /// A provider's suggested name usually has no extension; take the file's.
    static func droppedFileName(suggested: String?, url: URL) -> String {
        guard let suggested, !suggested.isEmpty else { return url.lastPathComponent }
        let ext = url.pathExtension
        let given = (suggested as NSString).pathExtension
        guard !ext.isEmpty, given.lowercased() != ext.lowercased() else { return suggested }
        // "photo.jpg" for a ".jpeg" file already has its extension.
        if let type = UTType(filenameExtension: given), type.isDeclared, type == UTType(filenameExtension: ext) {
            return suggested
        }
        return suggested + "." + ext
    }

    /// Stage a dropped file or folder into the temp directory and queue its
    /// upload with the copy manager. False when it could not be staged.
    static func stageDroppedItem(url: URL, suggestedName: String?, remote: String, destination path: URL) async -> Bool {
        guard FreeAccess.require(.copying) else { return false }
        print("   📁 Copying file immediately from: \(url.path)")

        // Start accessing security-scoped resource
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        // Check if this is a directory
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        let isDir = exists && isDirectory.boolValue

        if isDir {
            // Handle directory drop - copy entire directory to temp and upload
            print("   📁 Detected directory drop")
            let filename = suggestedName ?? url.lastPathComponent

            guard let tempDir = getWritableTempDirectory() else {
                print("   ❌ Cannot access temp directory")
                return false
            }

            let tempFolder = tempDir.appendingPathComponent(filename)

            do {
                // Remove existing temp folder if present
                if FileManager.default.fileExists(atPath: tempFolder.path) {
                    try FileManager.default.removeItem(at: tempFolder)
                }

                // Copy entire directory to temp
                try FileManager.default.copyItem(at: url, to: tempFolder)
                print("   ✅ Copied directory to temp: \(tempFolder.path)")

                // Calculate directory size
                let dirSize = RemoteFilesLogic.localDirectorySize(at: tempFolder)
                print("   📁 Directory size: \(dirSize) bytes")

                // Queue upload with FileCopyManager
                await MainActor.run {
                    FileCopyManager.shared.addCopyOperation(
                        contextId: remote,
                        sourcePath: tempFolder.path,
                        sourceRemote: nil,
                        destinationPath: path.path,
                        destinationRemote: remote,
                        fileName: filename,
                        isDirectory: true,
                        totalBytes: dirSize
                    )
                }

                return true
            } catch {
                print("   ❌ Failed to copy dropped directory: \(error)")
                return false
            }
        }

        // Handle regular file
        do {
            // Read the file data immediately before iOS cleans it up
            let data = try Data(contentsOf: url)
            print("   ✅ Read \(data.count) bytes from dropped file")

            // Get filename
            let filename = droppedFileName(suggested: suggestedName, url: url)

            // Write to our own temp location
            guard let tempDir = getWritableTempDirectory() else {
                print("   ❌ Cannot access temp directory")
                return false
            }

            let tempFile = tempDir.appendingPathComponent(filename)
            try data.write(to: tempFile)
            print("   ✅ Wrote to temp: \(tempFile.path)")

            // Now upload from our temp file
            await MainActor.run {
                FileCopyManager.shared.addCopyOperation(
                    contextId: remote,
                    sourcePath: tempFile.path,
                    sourceRemote: nil,
                    destinationPath: path.path,
                    destinationRemote: remote,
                    fileName: filename,
                    isDirectory: false,
                    totalBytes: Int64(data.count)
                )
            }

            return true
        } catch {
            print("   ❌ Failed to copy dropped file: \(error)")
            return false
        }
    }

    /// Upload picked files into `directory` on `remote`, one at a time, each
    /// with a row in the transfer list. Returns how many succeeded and failed.
    /// (On iOS the picker's temp copy is removed once uploaded.)
    static func uploadImported(urls: [URL], remote: String, directory: URL) async -> (success: Int, failed: Int) {
        guard FreeAccess.require(.copying) else { return (0, urls.count) }
        var successCount = 0
        var errorCount = 0

        for url in urls {
            print("📁 Processing file for upload: \(url.lastPathComponent)")

            #if os(macOS)
            // On macOS, we need to handle security scoped resources from .fileImporter
            let didStartAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didStartAccess {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            #endif

            // Get file size for progress tracking
            let fileSize: Int64 = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0

            let destinationPath = directory.appendingPathComponent(url.lastPathComponent)
            print("📁 Uploading to remote path: \(destinationPath)")

            // Register with FileCopyManager for progress UI
            let currentPathStr = directory.path.hasPrefix("/") ? String(directory.path.dropFirst()) : directory.path
            let operationId = FileCopyManager.shared.addPasteOperation(
                contextId: remote,
                sourcePath: url.path,
                sourceRemote: nil,
                destinationPath: currentPathStr,
                destinationRemote: remote,
                fileName: url.lastPathComponent,
                isDirectory: false,
                totalBytes: fileSize
            )

            let progress = Progress(totalUnitCount: 100)

            // Monitor progress updates
            let progressObserver = progress.observe(\.fractionCompleted) { prog, _ in
                let bytesTransferred = Int64(Double(fileSize) * prog.fractionCompleted)
                Task { @MainActor in
                    FileCopyManager.shared.updateProgress(
                        operationId: operationId,
                        bytesTransferred: bytesTransferred,
                        totalBytes: fileSize
                    )
                }
            }

            await withCheckedContinuation { continuation in
                RemoteFiles.upload(
                    remote: remote,
                    path: destinationPath.path,
                    source: url,
                    progress: progress
                ) { error in
                    progressObserver.invalidate()
                    if let error = error {
                        print("❌ Failed to upload \(url.lastPathComponent): \(error)")
                        errorCount += 1
                        Task { @MainActor in
                            FileCopyManager.shared.failOperation(operationId: operationId, error: error.localizedDescription)
                        }
                    } else {
                        print("✅ Successfully uploaded \(url.lastPathComponent)")
                        successCount += 1
                        Task { @MainActor in
                            FileCopyManager.shared.completeOperation(operationId: operationId)
                        }
                    }

                    #if os(iOS)
                    // On iOS, clean up temp file (from DocumentPickerView)
                    try? FileManager.default.removeItem(at: url)
                    #endif
                    continuation.resume()
                }
            }
        }
        return (successCount, errorCount)
    }

    // MARK: - In-app drag and drop

    /// Strips leading/trailing slashes so paths compare and join cleanly
    /// regardless of which form the row carried.
    static func normalizedRemotePath(_ path: String) -> String {
        var s = path
        while s.hasPrefix("/") { s.removeFirst() }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    static func parentRemotePath(of path: String) -> String {
        guard let idx = path.lastIndex(of: "/") else { return "" }
        return String(path[..<idx])
    }

    /// The dragged items that would actually change something: within one
    /// remote, items already in the target folder and folders dropped into
    /// themselves or their own subtree are no-ops.
    static func movableDropItems(payload: RemoteFilesView.InternalDragPayload, intoRemote remote: String,
                                 intoDirPath rawDirPath: String) -> [RemoteFilesView.InternalDragPayload.Item] {
        let targetDir = normalizedRemotePath(rawDirPath)
        let isSameRemote = payload.sourceRemote == remote
        return payload.items.filter { item in
            let src = normalizedRemotePath(item.path)
            if isSameRemote {
                if parentRemotePath(of: src) == targetDir { return false }
                if item.isDir && (targetDir == src || targetDir.hasPrefix(src + "/")) { return false }
            }
            return true
        }
    }

    /// Carry out an in-app drop: a server-side move within one remote, a copy
    /// between remotes (the drag-between-volumes convention). Each item gets a
    /// row in the transfer list. `completion` receives the names that failed.
    static func performInternalDrop(payload: RemoteFilesView.InternalDragPayload,
                                    items movable: [RemoteFilesView.InternalDragPayload.Item],
                                    intoRemote remote: String, intoDirPath rawDirPath: String,
                                    completion: @escaping ([String]) -> Void) {
        if payload.sourceRemote != remote, !FreeAccess.require(.copying) {
            completion(movable.map(\.name))
            return
        }
        let targetDir = normalizedRemotePath(rawDirPath)
        let isSameRemote = payload.sourceRemote == remote
        let group = DispatchGroup()
        var failures: [String] = []

        for item in movable {
            let src = normalizedRemotePath(item.path)
            let dst = targetDir.isEmpty ? item.name : "\(targetDir)/\(item.name)"

            let operationId = FileCopyManager.shared.addPasteOperation(
                contextId: remote,
                sourcePath: src,
                sourceRemote: payload.sourceRemote,
                destinationPath: dst,
                destinationRemote: remote,
                fileName: item.name,
                isDirectory: item.isDir,
                totalBytes: item.size
            )

            let finish: (Error?) -> Void = { error in
                DispatchQueue.main.async {
                    if let error = error {
                        failures.append(item.name)
                        FileCopyManager.shared.failOperation(operationId: operationId, error: error.localizedDescription)
                    } else {
                        FileCopyManager.shared.completeOperation(operationId: operationId)
                    }
                    group.leave()
                }
            }

            group.enter()
            if isSameRemote {
                // Same remote: a real server-side move.
                RemoteFiles.rename(srcRemote: payload.sourceRemote, srcPath: src,
                                   dstRemote: remote, dstPath: dst, completion: finish)
            } else {
                let encodedSrc = src.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? src
                let encodedDst = dst.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? dst
                guard let srcURL = URL(string: "/" + encodedSrc),
                      let dstURL = URL(string: "/" + encodedDst) else {
                    finish(NSError(domain: "RemoteFilesView", code: -1,
                                   userInfo: [NSLocalizedDescriptionKey: "Invalid path"]))
                    continue
                }
                RemoteFiles.copy(srcRemote: payload.sourceRemote, srcPath: srcURL,
                                 dstRemote: remote, dstPath: dstURL, completion: finish)
            }
        }

        group.notify(queue: .main) {
            completion(failures)
        }
    }

    /// Download several rows into one temp folder named `folderName`: files
    /// over the RC server's per-file HTTP endpoint, folders with rclone
    /// sync/copy. Reports through `completion` once all are done: the folder if
    /// at least one item arrived, else the error. Progress is the batch total.
    @discardableResult
    nonisolated static func exportMultiple(files: [RemoteFile], remote: String, folderName: String, rcBaseURL: URL,
                                           password: String, totalSize: Int64,
                                           completion: @escaping (URL?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: totalSize > 0 ? totalSize : Int64(files.count))
        progress.kind = .file
        progress.fileOperationKind = .downloading

        Task.detached(priority: .userInitiated) {
            let operationId = await MainActor.run {
                FileCopyManager.shared.addPasteOperation(
                    contextId: remote,
                    sourcePath: files.first?.path ?? "",
                    sourceRemote: remote,
                    destinationPath: "Drag Export",
                    destinationRemote: nil,
                    fileName: "\(files.count) files",
                    isDirectory: true,
                    totalBytes: totalSize
                )
            }

            do {
                let timestamp = Int(Date().timeIntervalSince1970 * 1000)
                guard let tempBase = getWritableTempDirectory() else {
                    await MainActor.run { FileCopyManager.shared.failOperation(operationId: operationId, error: "No writable temp directory") }
                    completion(nil, NSError(domain: "DragDrop", code: -1))
                    return
                }
                let tempFolder = tempBase.appendingPathComponent("\(folderName)-\(timestamp)", isDirectory: true)
                try FileManager.default.createDirectory(at: tempFolder, withIntermediateDirectories: true)

                print("📥 [Drag] Downloading \(files.count) files to \(tempFolder.lastPathComponent)")

                var downloadedBytes: Int64 = 0
                var completedCount: Int64 = 0
                var downloadError: Error?

                for file in files {
                    if progress.isCancelled { break }
                    let dest = tempFolder.appendingPathComponent(file.name)

                    // Folders in the selection can't ride the per-file HTTP
                    // endpoint — download them recursively via sync/copy,
                    // same as a single-folder drag.
                    if file.isDir {
                        let dirPath = file.path.trimmingCharacters(in: ["/"])
                        let destDir = tempFolder.appendingPathComponent(file.name, isDirectory: true)
                        try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
                        if let errorBody = await RemoteFilesView.syncCopyDirectory(
                            remote: remote, remotePath: dirPath,
                            to: destDir, password: password
                        ) {
                            downloadError = NSError(domain: "DragDrop", code: -1,
                                                    userInfo: [NSLocalizedDescriptionKey: "Failed to download folder \(file.name): \(errorBody)"])
                            print("❌ [Drag] Failed to download folder \(file.name)")
                        } else {
                            completedCount += 1
                            print("✅ [Drag] Downloaded folder \(file.name) (\(completedCount)/\(files.count))")
                        }
                        continue
                    }

                    guard var components = URLComponents(url: rcBaseURL, resolvingAgainstBaseURL: false) else { continue }
                    let filePath = file.path.hasPrefix("/") ? String(file.path.dropFirst()) : file.path
                    let encodedPath = filePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? filePath
                    let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
                    components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
                    guard let targetUrl = components.url else { continue }

                    var request = URLRequest(url: targetUrl)
                    if !password.isEmpty {
                        let loginString = "\(defaultUser):\(password)"
                        if let loginData = loginString.data(using: .utf8) {
                            request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
                        }
                    }

                    // Use URLSessionDownloadDelegate for real-time per-file progress
                    let baseBytes = downloadedBytes
                    let multiDelegate = MultiFileDownloadDelegate(
                        overallProgress: progress,
                        operationId: operationId,
                        destinationURL: dest,
                        previousBytesDownloaded: baseBytes,
                        overallTotalBytes: totalSize
                    )

                    let result: URL? = await withCheckedContinuation { cont in
                        let config = URLSessionConfiguration.default
                        config.timeoutIntervalForRequest = 300
                        let session = URLSession(configuration: config, delegate: multiDelegate, delegateQueue: nil)
                        multiDelegate.completion = { fileURL, error in
                            session.invalidateAndCancel()
                            cont.resume(returning: fileURL)
                        }
                        multiDelegate.downloadError = { error in
                            session.invalidateAndCancel()
                            cont.resume(returning: nil)
                        }
                        session.downloadTask(with: request).resume()
                    }

                    if let fileURL = result {
                        let fileSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int64) ?? 0
                        completedCount += 1
                        downloadedBytes += fileSize
                        print("✅ [Drag] Downloaded \(file.name) (\(completedCount)/\(files.count))")
                    } else {
                        downloadError = NSError(domain: "DragDrop", code: -1,
                                                userInfo: [NSLocalizedDescriptionKey: "Failed to download \(file.name)"])
                        print("❌ [Drag] Failed to download \(file.name)")
                    }
                }

                if let error = downloadError, completedCount == 0 {
                    await MainActor.run { FileCopyManager.shared.failOperation(operationId: operationId, error: error.localizedDescription) }
                    completion(nil, error)
                } else {
                    await MainActor.run { FileCopyManager.shared.completeOperation(operationId: operationId) }
                    completion(tempFolder, nil)
                }
            } catch {
                await MainActor.run { FileCopyManager.shared.failOperation(operationId: operationId, error: error.localizedDescription) }
                completion(nil, error)
            }
        }
        return progress
    }
}
