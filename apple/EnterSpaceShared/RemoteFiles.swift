//
//  RemoteFiles.swift
//  Enter Space
//
//  Created by Blaine Miller on 5/19/25.
//

import Foundation
import OSLog
import CryptoKit
import os
import Rclone
#if canImport(FileProvider)
import FileProvider
#endif

// MARK: - Temp File Decryption

/// Salt for temp file encryption (must match Go side)
private let tempFileEncryptionSalt = "enter-space-temp-files-v1"

/// Get decryption key from the shared password
func getTempFileDecryptionKey() -> SymmetricKey? {
    tempFileDecryptionKey(password: Rclone.getInstance().sharedPassword)
}

/// The key the Go side derives from the shared password; nil for an empty one.
func tempFileDecryptionKey(password: String) -> SymmetricKey? {
    guard !password.isEmpty else { return nil }

    let combined = password + tempFileEncryptionSalt
    let hash = SHA256.hash(data: Data(combined.utf8))
    return SymmetricKey(data: hash)
}

/// Decrypt a line of text that was encrypted by Go's encryptLine function
/// Format: base64(nonce + ciphertext + tag)
/// Returns decrypted data, or original data if not encrypted/decryption fails
func decryptLine(_ encryptedLine: Data) -> Data {
    decryptLine(encryptedLine, key: getTempFileDecryptionKey)
}

/// `key` is read only when the line turns out to be base64 (not plain JSON).
func decryptLine(_ encryptedLine: Data, key keyProvider: () -> SymmetricKey?) -> Data {
    // If it's already valid JSON, return as-is (backwards compatibility)
    if let str = String(data: encryptedLine, encoding: .utf8),
       str.hasPrefix("{") {
        return encryptedLine
    }

    // Try to decode as base64
    guard let str = String(data: encryptedLine, encoding: .utf8),
          let ciphertext = Data(base64Encoded: str) else {
        // Not base64, return as-is
        return encryptedLine
    }

    // Try to decrypt
    guard let key = keyProvider() else {
        // No key available - this might be during startup before password is loaded
        // Return original data (backwards compatibility)
        return encryptedLine
    }

    do {
        let sealedBox = try AES.GCM.SealedBox(combined: ciphertext)
        let decrypted = try AES.GCM.open(sealedBox, using: key)
        return decrypted
    } catch {
        // Decryption failed - might be old unencrypted data
        return encryptedLine
    }
}

/// Decrypt progress file data
/// Format: base64(nonce + ciphertext + tag) containing "filename|current|total|percentage"
func decryptProgressData(_ data: Data) -> String? {
    decryptProgressData(data, key: getTempFileDecryptionKey)
}

func decryptProgressData(_ data: Data, key keyProvider: () -> SymmetricKey?) -> String? {
    // Try to decode as base64 first
    guard let str = String(data: data, encoding: .utf8) else { return nil }

    // Check if it looks like encrypted data (base64)
    if let ciphertext = Data(base64Encoded: str) {
        guard let key = keyProvider() else {
            // No key - try as plaintext
            return str
        }

        do {
            let sealedBox = try AES.GCM.SealedBox(combined: ciphertext)
            let decrypted = try AES.GCM.open(sealedBox, using: key)
            return String(data: decrypted, encoding: .utf8)
        } catch {
            // Not encrypted or wrong key - try as plaintext
            return str
        }
    }

    // Not base64, return as plaintext
    return str
}

// MARK: - Local Bookmark Support for EnterSpaceFiles target

// Lightweight bookmark data structure for local use
struct LocalBookmarkData: Codable {
    var id: UUID = UUID()
    var name: String
    var bookmarkData: Data
    var isStale: Bool = false
    
    // Security-scoped bookmark options
    private static let _NSURLBookmarkCreationWithSecurityScope = URL.BookmarkCreationOptions(rawValue: 1 << 11)
    private static let _NSURLBookmarkCreationSecurityScopeAllowOnlyReadAccess = URL.BookmarkCreationOptions(rawValue: 1 << 12)
    private static let _NSURLBookmarkResolutionWithSecurityScope = URL.BookmarkResolutionOptions(rawValue: 1 << 10)
    
    func resolveURL() -> URL? {
        do {
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: bookmarkData,
                options: ProcessInfo.processInfo.isiOSAppOnMac ? [Self._NSURLBookmarkResolutionWithSecurityScope] : [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            
            if isStale {
                print("⚠️ Bookmark for '\(name)' is stale")
            }
            
            return url
        } catch {
            print("❌ Failed to resolve bookmark for '\(name)': \(error)")
            return nil
        }
    }
}

extension RemoteFiles {
    /// Pass remote paths to rclone byte for byte instead of NFC-normalizing them.
    ///
    /// The File Provider extension sets this at launch: every path it handles is
    /// built from an item identifier, whose names are the bytes a listing returned
    /// (new items are named in NFC by `createItem`). A remote that matches names
    /// exactly and stores them decomposed has nothing at the NFC spelling: an
    /// object store lists that as an empty folder and a download never finds it.
    nonisolated(unsafe) static var preservesNameBytes = false

    /// userInfo key under which a failed listing carries what rclone said. The
    /// File Provider extension reads it to tell an unreachable remote from one
    /// that answered "no" (FileProviderLogic.rcloneErrorTextKey is the same
    /// string; this file is also built into targets without FileProviderLogic).
    static let rcloneErrorTextKey = "ESRcloneErrorText"

    #if DEBUG
    /// Unit tests only: pin the transport instead of deciding it by bundle —
    /// `true` runs the File Provider extension's in-process (native) paths,
    /// `false` the app's RC paths. The test host is the app, so without this
    /// the extension's half of this file could never run under test.
    nonisolated(unsafe) static var nativeTransportOverride: Bool?
    #endif
}

private extension String {
    /// A remote path as it should be handed to rclone; see `RemoteFiles.preservesNameBytes`.
    nonisolated var remoteNormalized: String {
        RemoteFiles.preservesNameBytes ? self : precomposedStringWithCanonicalMapping
    }
}

struct RemoteFiles: Codable {
    var list: [RemoteFile]
}

// MARK: - Native Method Helpers

/// iOS FPE always uses native methods (20MB memory limit).
/// macOS FPE prefers RC server (faster, runs in main app) but falls back to native if unavailable.
/// Main app never uses native methods.
/// Remote file transport. `os.Logger` because Enter Space defines its own
/// `Logger` type, and because a GUI app launched by LaunchServices discards
/// stdout — every `print` in this file is invisible in normal use.
///   /usr/bin/log stream --predicate 'subsystem == "com.blainemiller.ReSpace.sync"'
let remoteFilesLog = os.Logger(subsystem: "com.blainemiller.ReSpace.sync", category: "remotefiles")

/// Where rclone writes transfer progress files.
nonisolated private func progressFilesDirectory() -> URL? {
    #if os(tvOS)
    return TVStorage.cachesDirectory
    #else
    return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)
    #endif
}

/// A copy of `file` under the App Group container when it lives elsewhere, else nil.
/// Used for RC uploads, where the main app's rclone has to read the file.
private func rcReadableStagingCopy(of file: URL) -> URL? {
    #if os(tvOS)
    // The in-process rclone reads the app's own files where they are.
    return nil
    #else
    guard let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else { return nil }
    if file.path.hasPrefix(group.path) { return nil }
    let dir = group.appendingPathComponent("Library/Caches/RCUploadStaging/\(UUID().uuidString)", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: dest)
        return dest
    } catch {
        try? FileManager.default.removeItem(at: dir)
        return nil
    }
    #endif
}

private func shouldUseNativeMethods() -> Bool {
    #if DEBUG
    if let forced = RemoteFiles.nativeTransportOverride { return forced }
    #if ES_FSKIT_TEST
    // The isolated test variant's extension can be told to take the in-process (iOS-style) path
    // on macOS, so the benchmark exercises it. Set by FPESelfTest from `-ESFPENative`.
    if SharedData.defaultsGroup?.bool(forKey: "ESForceNativeTransport") == true { return true }
    #endif
    #endif
    #if os(iOS)
    return Bundle.main.bundlePath.hasSuffix(".appex")
    #elseif os(macOS)
    guard Bundle.main.bundlePath.hasSuffix(".appex") else { return false } // Main app: always RC
    // macOS FPE: check if RC server is reachable, fall back to native if not
    return !isRCServerReachable()
    #else
    return false
    #endif
}

/// Cached RC server reachability — avoids a synchronous HTTP check on every single operation.
/// The cache is valid for 30 seconds; after that, the next call re-checks.
/// If the RC server was unreachable, re-check sooner (5 seconds) so recovery is fast.
private var _rcReachable: Bool? = nil
private var _rcReachableTimestamp: TimeInterval = 0

private func isRCServerReachable() -> Bool {
    let now = Date().timeIntervalSince1970
    // Cache for 60 seconds when reachable, 10 seconds when not (to allow recovery)
    let cacheLifetime: TimeInterval = (_rcReachable == true) ? 60 : 10
    if let cached = _rcReachable, (now - _rcReachableTimestamp) < cacheLifetime {
        return cached
    }

    let rclone = Rclone.getInstance()
    // Reachability probe must hit the same scheme the rest of the app
    // uses, otherwise it always reports "down" once the HTTP listener
    // is gone. Use the canonical RC URL the trust delegate is paired
    // with.
    let url = rclone.appRcUrl.appendingPathComponent("rc/noop")
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = 2
    request.httpBody = "{}".data(using: .utf8)
    let password = rclone.sharedPassword
    if !password.isEmpty {
        let loginString = "\(defaultUser):\(password)"
        if let loginData = loginString.data(using: .utf8) {
            request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
        }
    }
    let semaphore = DispatchSemaphore(value: 0)
    var reachable = false
    let task = CertificateTrustHelper.sharedTrustingSession.dataTask(with: request) { _, response, error in
        if let http = response as? HTTPURLResponse, http.statusCode == 200, error == nil {
            reachable = true
        }
        semaphore.signal()
    }
    task.resume()
    let result = semaphore.wait(timeout: .now() + 2)
    if result == .timedOut {
        task.cancel() // Prevent orphaned connection leak
    }

    _rcReachable = reachable
    _rcReachableTimestamp = now

    if !reachable {
        print("⚠️ [FPE] RC server not reachable at \(url.absoluteString), falling back to native methods")
    }
    return reachable
}

// MARK: - Security-Scoped Access for Underlying Local Paths

/// Parses the rclone.conf to find the underlying local path for any remote
/// This traces through crypt -> alias chains to find the final local path
/// Returns the local path if the remote ultimately points to a local filesystem, nil otherwise
private func getUnderlyingLocalPath(for remoteName: String) -> String? {
    #if os(tvOS)
    // No security-scoped local folders on Apple TV.
    return nil
    #else
    // Get the rclone config file path from App Group
    guard let appGroupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) else {
        print("❌ [SecurityScope] Failed to get App Group container URL")
        return nil
    }

    let configPath = appGroupURL.appendingPathComponent("Documents/rclone.conf").path
    guard let configContent = try? String(contentsOfFile: configPath, encoding: .utf8) else {
        print("❌ [SecurityScope] Failed to read rclone.conf at \(configPath)")
        return nil
    }
    return underlyingLocalPath(inConfig: configContent, for: remoteName)
    #endif
}

/// The local directory a remote ultimately points at, followed through
/// alias / crypt chains in `configContent` (rclone.conf text); nil when the
/// chain ends at a non-local backend, breaks, or loops.
func underlyingLocalPath(inConfig configContent: String, for remoteName: String) -> String? {
    // Parse the INI-style config into a dictionary of remote configs
    var remotes: [String: [String: String]] = [:]
    var currentRemote: String?

    for line in configContent.components(separatedBy: .newlines) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)

        // Section header [RemoteName]
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            currentRemote = String(trimmed.dropFirst().dropLast())
            remotes[currentRemote!] = [:]
        }
        // Key=value pair
        else if let equalsIndex = trimmed.firstIndex(of: "="), let remote = currentRemote {
            let key = String(trimmed[..<equalsIndex]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: equalsIndex)...]).trimmingCharacters(in: .whitespaces)
            remotes[remote]?[key] = value
        }
    }

    // Trace the remote chain (max 10 hops to prevent infinite loops)
    var currentName = remoteName
    for _ in 0..<10 {
        guard let config = remotes[currentName] else {
            print("⚠️ [SecurityScope] Remote '\(currentName)' not found in config")
            return nil
        }

        guard let remoteType = config["type"] else {
            print("⚠️ [SecurityScope] Remote '\(currentName)' has no type")
            return nil
        }

        guard let remotePath = config["remote"] else {
            print("⚠️ [SecurityScope] Remote '\(currentName)' has no remote path")
            return nil
        }

        // Clean the remote path (remove triple quotes used for paths with spaces)
        let cleanPath = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "\""))

        if remoteType == "alias" {
            // Check if this is a local path (starts with /)
            if cleanPath.hasPrefix("/") {
                print("✅ [SecurityScope] Found local path for '\(remoteName)': \(cleanPath)")
                return cleanPath
            }
            // Otherwise it's a remote reference - follow it
            if let colonIndex = cleanPath.firstIndex(of: ":") {
                currentName = String(cleanPath[..<colonIndex])
            } else {
                currentName = cleanPath
            }
        } else if remoteType == "crypt" {
            // Crypt remotes wrap another remote - extract the remote name
            if let colonIndex = cleanPath.firstIndex(of: ":") {
                currentName = String(cleanPath[..<colonIndex])
            } else {
                print("⚠️ [SecurityScope] Crypt remote '\(currentName)' has invalid remote path: \(cleanPath)")
                return nil
            }
        } else {
            // Other remote types (webdav, s3, etc.) - not local paths
            print("ℹ️ [SecurityScope] Remote '\(currentName)' is type '\(remoteType)' - not a local path")
            return nil
        }
    }

    print("⚠️ [SecurityScope] Max hops reached tracing remote '\(remoteName)'")
    return nil
}

/// Finds the bookmark URL that grants access to the given local path
/// This looks through all stored bookmarks to find one whose path contains the target path
func getBookmarkForLocalPath(_ localPath: String) -> URL? {
    guard let data = UserDefaults.appGroup.data(forKey: "LocalFolderBookmarks"),
          let bookmarks = try? JSONDecoder().decode([LocalBookmarkData].self, from: data) else {
        print("ℹ️ [SecurityScope] No bookmarks stored")
        return nil
    }

    // Look for a bookmark whose resolved path is a prefix of or equals the local path
    for bookmark in bookmarks {
        if let resolvedURL = bookmark.resolveURL() {
            let resolvedPath = resolvedURL.path
            // Check if the local path starts with the bookmark's path
            if localPath.hasPrefix(resolvedPath) || resolvedPath.hasPrefix(localPath) {
                print("✅ [SecurityScope] Found matching bookmark '\(bookmark.name)' for path '\(localPath)'")
                return resolvedURL
            }
        }
    }

    print("ℹ️ [SecurityScope] No matching bookmark found for path '\(localPath)'")
    return nil
}

/// Helper to start security-scoped access for a remote if needed
/// Returns a closure that should be called when access is no longer needed
private func startSecurityScopedAccessIfNeeded(for remoteName: String) -> (() -> Void)? {
    // Only needed for FPE (sandboxed environment)
    guard shouldUseNativeMethods() else { return nil }

    // Trace the remote to find its underlying local path
    guard let localPath = getUnderlyingLocalPath(for: remoteName) else {
        return nil
    }

    // Find a bookmark that covers this local path
    guard let bookmarkURL = getBookmarkForLocalPath(localPath) else {
        print("⚠️ [SecurityScope] No bookmark found for local path: \(localPath)")
        return nil
    }

    // Start security-scoped access
    if bookmarkURL.startAccessingSecurityScopedResource() {
        print("✅ [SecurityScope] Started security-scoped access for '\(remoteName)' via bookmark at '\(bookmarkURL.path)'")
        return {
            bookmarkURL.stopAccessingSecurityScopedResource()
            print("✅ [SecurityScope] Stopped security-scoped access for '\(remoteName)'")
        }
    } else {
        print("❌ [SecurityScope] Failed to start security-scoped access for bookmark at '\(bookmarkURL.path)'")
        return nil
    }
}

/// Parse native JSON response into RemoteFile array
func parseNativeFileList(_ jsonString: String, basePath: String = "") -> [RemoteFile]? {
    guard let jsonData = jsonString.data(using: .utf8) else {
        print("❌ Failed to convert JSON string to data")
        return nil
    }

    do {
        struct NativeFileItem: Codable {
            let name: String
            let isDir: Bool
            let size: Int64
            let modTime: String
        }

        let nativeItems = try JSONDecoder().decode([NativeFileItem].self, from: jsonData)

        return nativeItems.map { item in
            // The path from rclone is relative to where we're listing
            // We need to construct the full path from the remote root
            // For example: listing "mirror/privuma" returns "privuma/crypt"
            // We need to construct "mirror/privuma/crypt"

            var fullPath: String
            if basePath.isEmpty {
                fullPath = item.name
            } else {
                // Extract just the filename/relative portion
                // item.name might be "privuma/crypt" when we listed "mirror/privuma"
                // We want to keep only the part after the last directory we listed
                let components = item.name.split(separator: "/")
                if let lastComponent = components.last {
                    fullPath = "\(basePath)/\(lastComponent)"
                } else {
                    fullPath = item.name
                }
            }

            return RemoteFile(
                path: fullPath,
                name: item.name.split(separator: "/").last.map(String.init) ?? item.name,
                size: item.size,
                mimeType: item.isDir ? "inode/directory" : "",
                modTime: item.modTime,
                isDir: item.isDir
            )
        }
    } catch {
        print("❌ Failed to parse native file list: \(error)")
        return nil
    }
}

/// Stream parse JSONL file in batches - calls onBatch for each batch of files
/// Result of reading a page of items from a JSONL file
struct JSONLPageResult {
    let files: [RemoteFile]
    /// Byte offset to continue reading from, or nil if EOF
    let nextOffset: UInt64?
}

/// Read a page of RemoteFile items from a JSONL file starting at the given byte offset.
/// Returns the items and the byte offset to continue from (nil if done).
/// Does NOT delete the file — caller is responsible for cleanup.
func readPageFromJSONLFile(_ filePath: String, basePath: String, byteOffset: UInt64, pageSize: Int) -> JSONLPageResult {
    struct NativeFileItem: Codable {
        let name: String
        let isDir: Bool
        let size: Int64
        let modTime: String
    }

    guard let fileHandle = FileHandle(forReadingAtPath: filePath) else {
        print("❌ [PageRead] Failed to open JSONL file: \(filePath)")
        return JSONLPageResult(files: [], nextOffset: nil)
    }
    defer { try? fileHandle.close() }

    // Seek to the starting offset
    if byteOffset > 0 {
        do {
            try fileHandle.seek(toOffset: byteOffset)
        } catch {
            print("❌ [PageRead] Failed to seek to offset \(byteOffset): \(error)")
            return JSONLPageResult(files: [], nextOffset: nil)
        }
    }

    let decoder = JSONDecoder()
    var files = [RemoteFile]()
    files.reserveCapacity(pageSize)
    var reachedEOF = false

    while files.count < pageSize && !reachedEOF {
        autoreleasepool {
            guard let lineData = try? fileHandle.readLine() else {
                reachedEOF = true
                return
            }
            guard !lineData.isEmpty else { return }

            let decryptedData = decryptLine(lineData)

            do {
                let item = try decoder.decode(NativeFileItem.self, from: decryptedData)
                let itemName = item.name
                let fileName: String
                if let lastSlashIndex = itemName.lastIndex(of: "/") {
                    fileName = String(itemName[itemName.index(after: lastSlashIndex)...])
                } else {
                    fileName = itemName
                }
                let fullPath = basePath.isEmpty ? itemName : basePath + "/" + fileName

                files.append(RemoteFile(
                    path: fullPath,
                    name: fileName,
                    size: item.size,
                    mimeType: item.isDir ? "inode/directory" : "",
                    modTime: item.modTime,
                    isDir: item.isDir
                ))
            } catch {
                // Skip malformed lines
            }
        }
    }

    // If we read a full page and didn't hit EOF, there may be more
    let currentOffset = (try? fileHandle.offset()) ?? 0
    let nextOffset: UInt64? = (!reachedEOF && files.count == pageSize) ? currentOffset : nil

    print("📄 [PageRead] Read \(files.count) items from offset \(byteOffset), nextOffset: \(nextOffset?.description ?? "nil")")
    return JSONLPageResult(files: files, nextOffset: nextOffset)
}

/// This enables progressive enumeration without loading all files into memory
func parseAndStreamFile(_ filePath: String, basePath: String = "", batchSize: Int = 100, onBatch: @escaping ([RemoteFile]) -> Void, onComplete: @escaping (Error?) -> Void) {
    struct NativeFileItem: Codable {
        let name: String
        let isDir: Bool
        let size: Int64
        let modTime: String
    }

    guard let fileHandle = FileHandle(forReadingAtPath: filePath) else {
        print("❌ Failed to open JSONL file: \(filePath)")
        onComplete(NSFileProviderError(.serverUnreachable))
        return
    }
    defer {
        try? fileHandle.close()
    }

    // Delete temp file IMMEDIATELY after opening to prevent OS caching
    // FileHandle keeps it open, but OS knows we don't need it cached
    try? FileManager.default.removeItem(atPath: filePath)
    print("🗑️ [FPE-Streaming] Deleted temp file immediately after opening")

    var currentBatch = [RemoteFile]()
    var lineNumber = 0
    let decoder = JSONDecoder()

    // Read file line by line with aggressive memory management
    var reachedEOF = false
    while !reachedEOF {
        autoreleasepool {
            guard let lineData = try? fileHandle.readLine() else {
                // End of file
                reachedEOF = true
                return
            }

            lineNumber += 1

            // Skip empty lines
            guard !lineData.isEmpty else {
                return
            }

            // Decrypt line (handles both encrypted and unencrypted data)
            let decryptedData = decryptLine(lineData)

            // Parse JSON line
            do {
                let item = try decoder.decode(NativeFileItem.self, from: decryptedData)

                // Extract filename once (avoid duplicate split operations)
                let itemName = item.name
                let fileName: String
                if let lastSlashIndex = itemName.lastIndex(of: "/") {
                    fileName = String(itemName[itemName.index(after: lastSlashIndex)...])
                } else {
                    fileName = itemName
                }

                // Construct full path using pre-extracted filename
                let fullPath: String
                if basePath.isEmpty {
                    fullPath = itemName
                } else {
                    fullPath = basePath + "/" + fileName
                }

                currentBatch.append(RemoteFile(
                    path: fullPath,
                    name: fileName,
                    size: item.size,
                    mimeType: item.isDir ? "inode/directory" : "",
                    modTime: item.modTime,
                    isDir: item.isDir
                ))

                // Send batch when it reaches batchSize
                if currentBatch.count >= batchSize {
                    onBatch(currentBatch)
                    print("📤 [Streaming] Sent batch of \(currentBatch.count) items (line \(lineNumber))")
                    currentBatch.removeAll(keepingCapacity: false) // Release all memory
                }
            } catch {
                print("❌ Failed to parse line \(lineNumber): \(error)")
                // Continue parsing other lines
            }
        }
    }

    // Send any remaining items
    if !currentBatch.isEmpty {
        onBatch(currentBatch)
        print("📤 [Streaming] Sent final batch of \(currentBatch.count) items")
    }
    onComplete(nil)
}

/// Parse native JSONL file into RemoteFile array (memory-efficient line-by-line reading)
/// JSONL format: one JSON object per line
func parseNativeFileListFromFile(_ filePath: String, basePath: String = "") -> [RemoteFile]? {
    struct NativeFileItem: Codable {
        let name: String
        let isDir: Bool
        let size: Int64
        let modTime: String
    }

    guard let fileHandle = FileHandle(forReadingAtPath: filePath) else {
        print("❌ Failed to open JSONL file: \(filePath)")
        return nil
    }
    defer {
        try? fileHandle.close()
    }

    var files = [RemoteFile]()
    var lineNumber = 0
    let decoder = JSONDecoder()

    // Read file line by line to minimize memory usage
    while true {
        // Read until newline or EOF
        guard let lineData = try? fileHandle.readLine() else {
            // End of file
            break
        }

        lineNumber += 1

        // Skip empty lines
        if lineData.isEmpty {
            continue
        }

        // Decrypt line (handles both encrypted and unencrypted data)
        let decryptedData = decryptLine(lineData)

        // Parse JSON line
        do {
            let item = try decoder.decode(NativeFileItem.self, from: decryptedData)

            // Construct full path
            var fullPath: String
            if basePath.isEmpty {
                fullPath = item.name
            } else {
                let components = item.name.split(separator: "/")
                if let lastComponent = components.last {
                    fullPath = "\(basePath)/\(lastComponent)"
                } else {
                    fullPath = item.name
                }
            }

            files.append(RemoteFile(
                path: fullPath,
                name: item.name.split(separator: "/").last.map(String.init) ?? item.name,
                size: item.size,
                mimeType: item.isDir ? "inode/directory" : "",
                modTime: item.modTime,
                isDir: item.isDir
            ))

            // Log progress every 1000 files
            if lineNumber % 1000 == 0 {
                print("📱 [FPE-Native] Parsed \(lineNumber) items from file...")
            }
        } catch {
            print("❌ Failed to parse line \(lineNumber): \(error)")
            // Continue parsing other lines
            continue
        }
    }

    print("✅ [FPE-Native] Finished parsing \(files.count) items from JSONL file")
    return files
}

// Extension to read file line by line
extension FileHandle {
    func readLine() throws -> Data? {
        var buffer = Data()
        let newline = UInt8(ascii: "\n")

        while true {
            let chunk = try read(upToCount: 1024)
            if let chunk = chunk, !chunk.isEmpty {
                if let newlineIndex = chunk.firstIndex(of: newline) {
                    // Found newline
                    buffer.append(chunk.prefix(upTo: newlineIndex))
                    // Seek back to after the newline for next read
                    let remaining = chunk.count - newlineIndex - 1
                    if remaining > 0 {
                        try seek(toOffset: offset() - UInt64(remaining))
                    }
                    return buffer
                } else {
                    buffer.append(chunk)
                }
            } else {
                // EOF
                return buffer.isEmpty ? nil : buffer
            }
        }
    }
}



struct PaginatedRemoteFiles {
    let files: [RemoteFile]
    let nextCursor: String?
    let hasMore: Bool
    let totalCount: Int?

    init(files: [RemoteFile], nextCursor: String? = nil, hasMore: Bool = false, totalCount: Int? = nil) {
        self.files = files
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.totalCount = totalCount
    }

    init(files: [RemoteFile], pageSize: Int = 50, cursor: String? = nil, totalCount: Int? = nil, skipSorting: Bool = false) {
        // Sort files by modification time (newest first), then by name for
        // stable sorting. Parse each modtime ONCE up front
        // (decorate-sort-undecorate) — parsing inside the comparator costs
        // O(n log n) parses and made large listings take seconds.
        let sortedFiles: [RemoteFile]
        if skipSorting {
            sortedFiles = files
        } else {
            sortedFiles = files
                .map { (file: $0, date: $0.modTime.parseRcloneModTime()) }
                .sorted { first, second in
                    if first.file.modTime != second.file.modTime {
                        guard let firstDate = first.date, let secondDate = second.date else {
                            return first.file.modTime > second.file.modTime
                        }
                        return firstDate > secondDate
                    }
                    // If modTimes are equal, sort by path for stable ordering
                    return first.file.path < second.file.path
                }
                .map(\.file)
        }

        // Find start index based on cursor
        let startIndex: Int
        if let cursor = cursor {
            // Parse cursor as "modTime|path"
            let cursorParts = cursor.split(separator: "|", maxSplits: 1)
            if cursorParts.count == 2 {
                let cursorModTime = String(cursorParts[0])
                let cursorPath = String(cursorParts[1])
                // Parse the cursor's modtime once, not per scanned file.
                let cursorDate = cursorModTime.parseRcloneModTime()

                // Find the first file that comes after this cursor
                startIndex = sortedFiles.firstIndex { file in
                    if file.modTime != cursorModTime {
                        guard let fileDate = file.modTime.parseRcloneModTime(),
                              let cursorDate else {
                            return file.modTime < cursorModTime
                        }
                        return fileDate < cursorDate
                    }
                    // Same modTime, compare paths
                    return file.path > cursorPath
                } ?? sortedFiles.count
            } else {
                // Fallback to legacy cursor handling
                startIndex = sortedFiles.firstIndex { file in
                    file.modTime <= cursor
                } ?? 0
            }
        } else {
            startIndex = 0
        }

        let endIndex = min(startIndex + pageSize, sortedFiles.count)
        self.files = Array(sortedFiles[startIndex..<endIndex])
        self.hasMore = endIndex < sortedFiles.count

        // Create stable cursor using "modTime|path" format
        if hasMore && endIndex > 0 {
            let lastFile = sortedFiles[endIndex - 1]
            self.nextCursor = "\(lastFile.modTime)|\(lastFile.path)"
        } else {
            self.nextCursor = nil
        }

        self.totalCount = sortedFiles.count
    }
}

extension RemoteFiles {
    /// Set by the app (never the extension): told after a successful change to a
    /// remote's files, with the remote and the paths touched, so the File Provider
    /// can be signalled. Nil in the extension, which reports its own changes.
    nonisolated(unsafe) static var onRemoteChanged: ((_ remote: String, _ paths: [String]) -> Void)?

    private static func reporting(remote: String, paths: [String], _ completion: @escaping (Error?) -> Void) -> (Error?) -> Void {
        { error in
            if error == nil { onRemoteChanged?(remote, paths) }
            completion(error)
        }
    }

    static func loadPaginated(remote: String, path: URL?, pageSize: Int = 50, cursor: String? = nil, completion: @escaping (Error?, PaginatedRemoteFiles?) -> Void) {

        // Check if this is a bookmark alias and handle security scoped access
        if let bookmarkURL = getBookmarkURL(for: remote) {
            handleBookmarkAliasLoad(remote: remote, path: path, bookmarkURL: bookmarkURL, pageSize: pageSize, cursor: cursor, completion: completion)
            return
        }

        var remotePath = (path?.path.trimmingCharacters(in: ["/"]) ?? "").remoteNormalized
        if remotePath == "." || path?.path == NSFileProviderItemIdentifier.rootContainer.rawValue || path?.path == NSFileProviderItemIdentifier.trashContainer.rawValue || path?.path == NSFileProviderItemIdentifier.workingSet.rawValue {
            remotePath = ""
        }

        // OPTIMIZATION: Use native methods in FPE to save memory
        if shouldUseNativeMethods() {
            let fullPath = remotePath.isEmpty ? "\(remote):" : "\(remote):\(remotePath)"
            print("📱 Using native list method for FPE: \(fullPath)")

            if let jsonResult = Rclone.getInstance().listNative(remotePath: fullPath, maxItems: pageSize * 2) {
                // Pass remotePath as basePath to construct full paths
                if let files = parseNativeFileList(jsonResult, basePath: remotePath) {
                    let paginatedResult = PaginatedRemoteFiles(files: files, pageSize: pageSize, cursor: cursor, skipSorting: false)
                    completion(nil, paginatedResult)
                    return
                }
            }

            // NOT .notAuthenticated: that is a domain-level "signed out" verdict and
            // iOS pauses the whole location until something clears it — a listing
            // failure must never do that.
            completion(NSFileProviderError(.serverUnreachable), nil)
            return
        }

        // Use JSON body for fs/remote to avoid URL encoding issues with special characters (ñ, á, etc.)
        let queryString = "operations/list"

        // Build rclone opts as JSON body for directory listing
        var opts: [String: Any] = [:]
        opts["fs"] = "\(remote):"
        opts["remote"] = remotePath

        // Load entire directory - we'll paginate client-side for simplicity
        // This avoids complex server-side filtering while still providing pagination
        opts["recurse"] = false  // Don't recurse into subdirectories
        opts["no-modtime"] = false  // We need modification times for sorting
        opts["fast-list"] = false   // Disabled - too memory heavy for File Provider Extension

        // Optimize for large folders - skip expensive operations during enumeration
        opts["no-mimetype"] = true    // Skip expensive MIME type detection for speed
        opts["no-checksum"] = true    // Skip checksum calculation for speed
        opts["no-hash"] = true        // Skip hash calculation for speed

        opts["maxDepth"] = 1  // Only current directory

        // Convert opts to JSON data for the request body
        var jsonData: Data? = nil
        do {
            jsonData = try JSONSerialization.data(withJSONObject: opts)
            print("Sending rclone opts as JSON body: \(opts)")
        } catch {
            print("Failed to serialize pagination opts: \(error)")
        }

        print("Loading paginated files with query: \(queryString), pageSize: \(pageSize), cursor: \(cursor ?? "none")")

        Task {
            // Use longer timeout for potentially large directory loads
            let timeout: TimeInterval = 60 // 60 seconds for large directories
            Rclone.getInstance().request(queryString: queryString, jsonData: jsonData, timeout: timeout, decodeAs: RemoteFiles.self) { (decoded, error) in
                DispatchQueue.main.async {
                    if let error = error {
                        if error.localizedDescription.contains("directory not found") {
                            completion(NSFileProviderError(.noSuchItem), nil)
                        } else {
                            completion(NSFileProviderError(.serverUnreachable), nil)
                        }
                        return
                    }
                    if let contents = decoded?.list {
                        // Simple client-side pagination: load all files, paginate them
                        let paginatedResult = PaginatedRemoteFiles(files: contents, pageSize: pageSize, cursor: cursor, skipSorting: false)
                        completion(nil, paginatedResult)
                    } else {
                        completion(NSFileProviderError(.noSuchItem), nil)
                    }
                }
            }
        }
    }
    
    /// Streaming version of load - calls completion multiple times with batches of files
    /// This allows progressive enumeration in Finder without "Loading..." delays
    /// Completion is called with (nil, [files]) for each batch, and (error, []) or (nil, []) when done
    static func loadStreaming(remote: String, path: URL?, completion: @escaping (Error?, [RemoteFile]) -> Void) {
        var remotePath = (path?.path.trimmingCharacters(in: ["/"]) ?? "").remoteNormalized
        if remotePath == "." || path?.path == NSFileProviderItemIdentifier.rootContainer.rawValue || path?.path == NSFileProviderItemIdentifier.trashContainer.rawValue || path?.path == NSFileProviderItemIdentifier.workingSet.rawValue {
            remotePath = ""
        }

        // Only use streaming in FPE with native methods
        guard shouldUseNativeMethods() else {
            // Fallback to non-streaming load for non-FPE
            // Wrap to maintain consistent API: send files, then send empty batch to signal completion
            load(remote: remote, path: path) { error, files in
                if let error = error {
                    completion(error, [])
                } else {
                    // Send all files in one batch
                    completion(nil, files)
                    // Signal completion with empty batch (consistent with streaming mode)
                    completion(nil, [])
                }
            }
            return
        }

        let rclonePath = remotePath.isEmpty ? "\(remote):" : "\(remote):\(remotePath)"
        print("📱 [FPE-Streaming] Using streaming enumeration for: '\(rclonePath)'")

        // Log scrypt cache state before enumeration (for debugging encrypted remotes)
        #if FILE_PROVIDER_EXTENSION
        let debugState = RcloneGetScryptCacheDebugState()
        print("🔐 [FPE-Enumeration] ScryptCache state before list:")
        print(debugState)
        #endif

        // Get temp file path from listNativeToFile
        let tempFilePath: String
        switch Rclone.getInstance().listNativeToFileResult(remotePath: rclonePath) {
        case .success(let path):
            tempFilePath = path
        case .failure(let failure):
            print("❌ [FPE-Streaming] Failed to create temp file")
            // Still "no such item" to every existing caller, but carrying what
            // rclone said: an unreachable remote and a missing folder used to
            // be indistinguishable here. Under its own key (not the underlying
            // error) so nothing that already classifies errors changes its mind.
            completion(NSError(domain: NSFileProviderError.errorDomain, code: NSFileProviderError.Code.noSuchItem.rawValue,
                               userInfo: [RemoteFiles.rcloneErrorTextKey: failure.localizedDescription]), [])
            return
        }

        print("📱 [FPE-Streaming] Reading from: \(tempFilePath)")

        // Stream parse the file in batches of 200 items
        DispatchQueue.global(qos: .userInitiated).async {
            parseAndStreamFile(tempFilePath, basePath: remotePath, batchSize: 200) { batch in
                // Call completion for each batch
                completion(nil, batch)
            } onComplete: { error in
                // Temp file already deleted immediately after opening
                // No cleanup needed here

                if let error = error {
                    print("❌ [FPE-Streaming] Error: \(error)")
                    completion(error, [])
                } else {
                    // Signal completion with nil error AND empty array
                    print("✅ [FPE-Streaming] Streaming complete, signaling end")
                    completion(nil, [])
                }
            }
        }
    }

    static func load(remote: String, path: URL?, completion: @escaping (Error?, [RemoteFile]) -> Void) {
        load(remote: remote, path: path, exactNameBytes: false, completion: completion)
    }

    /// `exactNameBytes` skips NFC normalization for this call (the decomposed retry).
    private static func load(remote: String, path: URL?, exactNameBytes: Bool, completion: @escaping (Error?, [RemoteFile]) -> Void) {

        // Screenshot automation: serve the fictional dataset directly, BEFORE the
        // bookmark-alias check below. The macOS screenshot build shares the App
        // Group with the user's real app, so a real local-folder bookmark whose
        // name collides with a demo remote (e.g. "Home NAS") would otherwise send
        // this load down handleBookmarkAliasLoad and read the real folder (or
        // hang). Gating here keeps the captured Remote Files window populated with
        // demo content on every platform. (The RC `Rclone.request` path is also
        // intercepted, but only when this method doesn't short-circuit first.)
        if EnterSpaceScreenshotMode.isActive {
            let clean = (path?.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? "")
            let demo = EnterSpaceScreenshotMode.files(forRemote: remote, path: clean).map { (name, isDir, size, mime) -> RemoteFile in
                let p = clean.isEmpty ? name : "\(clean)/\(name)"
                return RemoteFile(
                    path: p, name: name, size: max(0, size),
                    mimeType: mime, modTime: "2026-05-20T14:08:00.000Z", isDir: isDir)
            }
            DispatchQueue.main.async { completion(nil, demo) }
            return
        }

        // Check if this is a bookmark alias and handle security scoped access
        if let bookmarkURL = getBookmarkURL(for: remote) {
            handleBookmarkAliasLoad(remote: remote, path: path, bookmarkURL: bookmarkURL, completion: completion)
            return
        }

        var remotePath = path?.path.trimmingCharacters(in: ["/"]) ?? ""
        if !exactNameBytes { remotePath = remotePath.remoteNormalized }
        if remotePath == "." || path?.path == NSFileProviderItemIdentifier.rootContainer.rawValue || path?.path == NSFileProviderItemIdentifier.trashContainer.rawValue || path?.path == NSFileProviderItemIdentifier.workingSet.rawValue {
            remotePath = ""
        }

        // OPTIMIZATION: Use native methods in FPE to save memory
        if shouldUseNativeMethods() {
            // Format path same as RC server: "remote:" for root, "remote:path" for subdirs
            // Don't URL encode - rclone expects raw paths with spaces
            let rclonePath = remotePath.isEmpty ? "\(remote):" : "\(remote):\(remotePath)"
            print("📱 [FPE-Native] Using native listToFile method for memory-efficient streaming")
            print("📱 [FPE-Native] Remote: '\(remote)'")
            print("📱 [FPE-Native] Original remotePath: '\(remotePath)'")
            print("📱 [FPE-Native] Full rclonePath: '\(rclonePath)'")

            // Use listNativeToFile to stream ALL items to disk (zero memory accumulation)
            // Results are written to a JSONL file that we read line-by-line
            if let tempFilePath = Rclone.getInstance().listNativeToFile(remotePath: rclonePath) {
                print("📱 [FPE-Native] Got temp file path: \(tempFilePath)")

                // Read and parse the JSONL file in chunks
                if let files = parseNativeFileListFromFile(tempFilePath, basePath: remotePath) {
                    print("✅ [FPE-Native] Successfully parsed ALL \(files.count) items from temp file")

                    // Clean up temp file
                    try? FileManager.default.removeItem(atPath: tempFilePath)
                    print("🗑️ [FPE-Native] Cleaned up temp file")

                    // Log the first and last file's path to verify parsing is correct
                    if let firstFile = files.first {
                        print("📱 [FPE-Native] First file path: '\(firstFile.path)'")
                    }
                    if let lastFile = files.last {
                        print("📱 [FPE-Native] Last file path: '\(lastFile.path)'")
                    }
                    completion(nil, files)
                    return
                } else {
                    print("❌ [FPE-Native] Failed to parse JSONL file")
                    // Clean up temp file on error
                    try? FileManager.default.removeItem(atPath: tempFilePath)
                    completion(NSFileProviderError(.serverUnreachable), [])
                    return
                }
            } else {
                print("❌ [FPE-Native] listNativeToFile returned nil - path may not exist or error occurred")
                // Return noSuchItem error for non-existent paths
                completion(NSFileProviderError(.noSuchItem), [])
                return
            }
        }

        // Use JSON body for fs/remote to avoid URL encoding issues with special characters (ñ, á, etc.)
        let queryString = "operations/list"
        let jsonBody: [String: Any] = ["fs": "\(remote):", "remote": remotePath]
        let jsonData = try? JSONSerialization.data(withJSONObject: jsonBody)

        Task {
            Rclone.getInstance().request(queryString: queryString, jsonData: jsonData, timeout: 120, decodeAs: RemoteFiles.self) { (decoded, error) in
                DispatchQueue.main.async {
                    // Paths built from file URLs are always decomposed, so the lookup
                    // above is the NFC spelling; a remote that stores the name
                    // decomposed and matches names exactly has nothing there. One
                    // retry with the decomposed spelling reaches it.
                    if let error = error, error.localizedDescription.contains("directory not found"),
                       !RemoteFiles.preservesNameBytes {
                        let decomposed = remotePath.decomposedStringWithCanonicalMapping
                        if Array(decomposed.utf8) != Array(remotePath.utf8) {
                            RemoteFiles.load(remote: remote, path: URL(string: decomposed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? decomposed), exactNameBytes: true, completion: completion)
                            return
                        }
                    }
                    if let error = error {
                        // FPE fallback: If RC server unavailable, try native methods
                        if Bundle.main.bundlePath.hasSuffix(".appex") {
                            print("⚠️ [FPE-Fallback] RC server unavailable, falling back to native methods")
                            let rclonePath = remotePath.isEmpty ? "\(remote):" : "\(remote):\(remotePath)"

                            if let tempFilePath = Rclone.getInstance().listNativeToFile(remotePath: rclonePath) {
                                if let files = parseNativeFileListFromFile(tempFilePath, basePath: remotePath) {
                                    completion(nil, files)
                                    return
                                }
                            }
                            print("❌ [FPE-Fallback] Native method fallback also failed")
                        }

                        // The same two verdicts as before, now carrying what
                        // rclone said (see RemoteFiles.rcloneErrorTextKey).
                        let verdict: NSFileProviderError.Code = error.localizedDescription.contains("directory not found")
                            ? .noSuchItem : .serverUnreachable
                        completion(NSError(domain: NSFileProviderError.errorDomain, code: verdict.rawValue,
                                           userInfo: [RemoteFiles.rcloneErrorTextKey: error.localizedDescription]), [])
                        return
                    }
                    if let contents = decoded?.list {
                        completion(nil, contents)
                    } else {
                        completion(NSFileProviderError(.noSuchItem), [])
                    }
                }
            }
        }
    }

    // Recursive search through all subdirectories
    static func searchRecursive(remote: String, path: URL?, searchText: String, completion: @escaping (Error?, [RemoteFile]) -> Void) {

        guard !searchText.isEmpty else {
            completion(nil, [])
            return
        }

        // Check if this is a bookmark alias and handle security scoped access
        if let bookmarkURL = getBookmarkURL(for: remote) {
            guard bookmarkURL.startAccessingSecurityScopedResource() else {
                print("❌ Failed to start accessing security scoped resource for bookmark: \(remote)")
                completion(NSFileProviderError(.serverUnreachable), [])
                return
            }

            performRecursiveSearch(remote: remote, path: path, searchText: searchText) { error, files in
                bookmarkURL.stopAccessingSecurityScopedResource()
                completion(error, files)
            }
            return
        }

        performRecursiveSearch(remote: remote, path: path, searchText: searchText, completion: completion)
    }

    private static func performRecursiveSearch(remote: String, path: URL?, searchText: String, completion: @escaping (Error?, [RemoteFile]) -> Void) {
        var remotePath = (path?.path.trimmingCharacters(in: ["/"]) ?? "").remoteNormalized
        if remotePath == "." || path?.path == NSFileProviderItemIdentifier.rootContainer.rawValue || path?.path == NSFileProviderItemIdentifier.trashContainer.rawValue || path?.path == NSFileProviderItemIdentifier.workingSet.rawValue {
            remotePath = ""
        }

        // Two bugs lived here. First, every option below was passed as a
        // TOP-LEVEL rc key — `recurse`, `no-modtime`, `fast-list`, … — and
        // rclone reads listing options only from the nested `opt` object, so
        // ALL of them were silently dropped and this "recursive" search never
        // recursed: it returned one directory's worth of entries. (Two of the
        // names were wrong besides: rclone matches `noModTime`, not
        // `no-modtime`, and there is no `no-checksum`/`no-hash` at all.)
        //
        // Second, simply moving `recurse` into `opt` would have made things
        // worse. A recursive list on a backend with no native ListR drops into
        // fs/walk.listRwalk, which spawns a goroutine per directory blocked on
        // a `--checkers`-sized channel — the pile-up behind a 54 GB Go heap.
        // So the recursive shot is capability-gated, exactly as Spotlight's is,
        // and everything else walks breadth-first under hard caps.
        let searchLower = searchText.lowercased()
        Task {
            func isMatch(_ file: RemoteFile) -> Bool {
                file.name.lowercased().contains(searchLower) && !file.name.hasPrefix(".")
            }
            let finish: (Error?, [RemoteFile]) -> Void = { error, files in
                DispatchQueue.main.async { completion(error, files) }
            }
            do {
                let canRecurse = await Rclone.getInstance().backendSupportsListR(remote: remote)
                let matches: [RemoteFile]
                if canRecurse {
                    matches = try await listOneDirectory(
                        remote: remote, path: remotePath, recurse: true, timeout: 120
                    ).filter(isMatch)
                } else {
                    matches = try await searchBreadthFirst(
                        remote: remote, root: remotePath, isMatch: isMatch)
                }
                finish(nil, matches)
            } catch {
                if error.localizedDescription.contains("directory not found") {
                    finish(NSFileProviderError(.noSuchItem), [])
                } else {
                    finish(NSFileProviderError(.serverUnreachable), [])
                }
            }
        }
    }

    /// Caps for the breadth-first search used on backends without native ListR.
    /// Search is interactive, so it is better to return good partial results
    /// quickly than to enumerate a multi-million-file tree.
    private static let searchMaxDirectories = 400
    private static let searchMaxMatches = 500

    /// One `operations/list`. Listing options MUST live inside `opt` — rclone
    /// ignores them at the top level.
    ///
    /// `Path` in the response is relative to `fs`, not to `remote`, so a
    /// returned directory's `path` can be fed straight back in as `remote`
    /// with no joining. (Verified against a live RC: listing
    /// `remote: ".previous-versions"` yields `Path: ".previous-versions/…"`.)
    private static func listOneDirectory(
        remote: String, path: String, recurse: Bool, timeout: TimeInterval
    ) async throws -> [RemoteFile] {
        let opts: [String: Any] = [
            "fs": "\(remote):",
            "remote": path,
            "opt": [
                "recurse": recurse,
                "noModTime": false,
                "noMimeType": true,
            ],
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: opts)
        return try await withCheckedThrowingContinuation { continuation in
            Rclone.getInstance().request(
                queryString: "operations/list", jsonData: jsonData,
                timeout: timeout, decodeAs: RemoteFiles.self
            ) { decoded, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: decoded?.list ?? [])
                }
            }
        }
    }

    /// Breadth-first search for backends with no native ListR, keeping only the
    /// matches rather than the whole tree. A directory that fails to list is
    /// skipped; a failure at the ROOT propagates, since that means the remote
    /// itself is unreachable and the caller should surface an error instead of
    /// an empty result.
    private static func searchBreadthFirst(
        remote: String, root: String, isMatch: (RemoteFile) -> Bool
    ) async throws -> [RemoteFile] {
        var matches: [RemoteFile] = []
        var queue: [String] = [root]
        var visited = Set<String>()

        while !queue.isEmpty,
              matches.count < searchMaxMatches,
              visited.count < searchMaxDirectories {
            if Task.isCancelled { break }
            let dir = queue.removeFirst()
            guard visited.insert(dir).inserted else { continue }

            let entries: [RemoteFile]
            do {
                entries = try await listOneDirectory(
                    remote: remote, path: dir, recurse: false, timeout: 60)
            } catch {
                if dir == root { throw error }
                continue
            }

            for entry in entries {
                if isMatch(entry) { matches.append(entry) }
                // Descend into subdirectories, but never into dot-directories —
                // their contents are filtered out of results anyway.
                if entry.isDir, !entry.name.hasPrefix(".") {
                    queue.append(entry.path)
                }
            }
        }
        return matches
    }
    
    static func rename(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String, completion: @escaping (Error?) -> Void) {
        let completion = reporting(remote: srcRemote, paths: [srcPath], reporting(remote: dstRemote, paths: [dstPath], completion))

        // OPTIMIZATION: Use native method in FPE
        if shouldUseNativeMethods() {
            var srcPathStr = srcPath
            var dstPathStr = dstPath

            if srcPathStr.hasPrefix("/") {
                srcPathStr = String(srcPathStr.dropFirst())
            }
            if dstPathStr.hasPrefix("/") {
                dstPathStr = String(dstPathStr.dropFirst())
            }

            let srcRemotePath = "\(srcRemote):\(srcPathStr)"
            let dstRemotePath = "\(dstRemote):\(dstPathStr)"

            // Check if this is a cross-remote move
            if srcRemote != dstRemote {
                print("📱 Cross-remote move detected: \(srcRemotePath) -> \(dstRemotePath)")

                // Check if source is a directory by listing parent
                // Use string manipulation - srcPath is a remote path like "folder/file.txt", not a local file path
                let srcPathComponents = srcPathStr.split(separator: "/").map(String.init)
                let srcFileName = srcPathComponents.last ?? srcPathStr
                let parentPath = srcPathComponents.count > 1 ? srcPathComponents.dropLast().joined(separator: "/") : ""
                let parentRemotePath = parentPath.isEmpty ? "\(srcRemote):" : "\(srcRemote):\(parentPath)"

                var isDir = false
                if let jsonResult = Rclone.getInstance().listNative(remotePath: parentRemotePath, maxItems: 1000),
                   let files = parseNativeFileList(jsonResult, basePath: parentPath) {
                    isDir = files.first(where: { $0.name == srcFileName })?.isDir ?? false
                }

                if isDir {
                    // Directories require recursive operations which native methods don't support efficiently
                    // This would require recursive listing, creating directories, copying files, etc.
                    print("❌ Cross-remote directory moves are not supported with native methods")
                    print("💡 Use the main app to perform cross-remote directory moves")
                    completion(NSError(
                        domain: "com.blainemiller.ReSpace",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "Cross-remote directory moves are not supported. Please use the main app."]
                    ))
                    return
                }

                print("📱 Using read + write + delete approach for cross-remote file move")

                let rclone = Rclone.getInstance()
                DispatchQueue.global(qos: .userInitiated).async {
                    // Create a temporary file for the transfer
                    guard let tempDir = getWritableTempDirectory() else {
                        print("❌ Failed to get temp directory for cross-remote move")
                        completion(NSFileProviderError(.cannotSynchronize))
                        return
                    }

                    let tempFileName = "\(UUID().uuidString)_\(srcFileName)"
                    let tempFileURL = tempDir.appendingPathComponent(tempFileName)

                    // Step 1: Read from source to temp file
                    print("📥 Step 1/3: Reading from source: \(srcRemotePath)")
                    let readProgressPath = progressFilesDirectory()?.appendingPathComponent(".download_progress_\(UUID().uuidString)").path ?? ""
                    let readError = rclone.readFileNative(remotePath: srcRemotePath, destPath: tempFileURL.path, progressPath: readProgressPath)
                    try? FileManager.default.removeItem(atPath: readProgressPath)
                    if let error = readError {
                        print("❌ Failed to read source file during cross-remote move: \(error.localizedDescription)")
                        completion(NSFileProviderError(.serverUnreachable))
                        return
                    }

                    print("📤 Step 2/3: Writing to destination: \(dstRemotePath)")
                    let uploadProgressPath = progressFilesDirectory()?.appendingPathComponent(".upload_progress_\(UUID().uuidString)").path ?? ""

                    let dstBackupDir: String
                    if SharedData.isVersioningEnabled(for: dstRemote) {
                        let pathComponents = dstPathStr.split(separator: "/").map(String.init)
                        let topLevelFolder = pathComponents.first ?? ""

                        if let config = SharedData.versioningConfig(for: dstRemote), !topLevelFolder.isEmpty {
                            let backupDirName = config.backupDirName(for: topLevelFolder)
                            let timestamp = Self.generateTimestamp()
                            dstBackupDir = "\(dstRemote):\(topLevelFolder)/\(backupDirName)/\(timestamp)"
                        } else if !topLevelFolder.isEmpty {
                            let timestamp = Self.generateTimestamp()
                            dstBackupDir = "\(dstRemote):\(topLevelFolder)/.\(topLevelFolder)-versioning/\(timestamp)"
                        } else {
                            let timestamp = Self.generateTimestamp()
                            dstBackupDir = "\(dstRemote):.versioning/\(timestamp)"
                        }
                        print("🔒 [Swift] Versioning enabled for cross-remote move destination, backup dir: \(dstBackupDir)")
                    } else {
                        dstBackupDir = ""
                    }

                    let writeError: Error?
                    if dstBackupDir.isEmpty {
                        writeError = rclone.writeFileNative(sourcePath: tempFileURL.path, remotePath: dstRemotePath, progressPath: uploadProgressPath)
                    } else {
                        writeError = rclone.writeFileNativeWithBackup(sourcePath: tempFileURL.path, remotePath: dstRemotePath, backupDir: dstBackupDir, progressPath: uploadProgressPath)
                    }
                    if let error = writeError {
                        try? FileManager.default.removeItem(at: tempFileURL)
                        try? FileManager.default.removeItem(atPath: uploadProgressPath)
                        print("❌ Failed to write to destination during cross-remote move: \(error.localizedDescription)")
                        completion(NSFileProviderError(.serverUnreachable))
                        return
                    }
                    try? FileManager.default.removeItem(atPath: uploadProgressPath)

                    print("🗑️ Step 3/3: Deleting source file: \(srcRemotePath)")
                    let srcBackupDir: String
                    if SharedData.isVersioningEnabled(for: srcRemote) {
                        let pathComponents = srcPathStr.split(separator: "/").map(String.init)
                        let topLevelFolder = pathComponents.first ?? ""

                        if let config = SharedData.versioningConfig(for: srcRemote), !topLevelFolder.isEmpty {
                            let backupDirName = config.backupDirName(for: topLevelFolder)
                            let timestamp = Self.generateTimestamp()
                            srcBackupDir = "\(srcRemote):\(topLevelFolder)/\(backupDirName)/\(timestamp)"
                        } else if !topLevelFolder.isEmpty {
                            let timestamp = Self.generateTimestamp()
                            srcBackupDir = "\(srcRemote):\(topLevelFolder)/.\(topLevelFolder)-versioning/\(timestamp)"
                        } else {
                            let timestamp = Self.generateTimestamp()
                            srcBackupDir = "\(srcRemote):.versioning/\(timestamp)"
                        }
                        print("🔒 [Swift] Versioning enabled for cross-remote move source delete, backup dir: \(srcBackupDir)")
                    } else {
                        srcBackupDir = ""
                    }

                    let deleteError: Error?
                    if srcBackupDir.isEmpty {
                        deleteError = rclone.deleteFileNative(remotePath: srcRemotePath, isDir: false)
                    } else {
                        deleteError = rclone.deleteFileNativeWithBackup(remotePath: srcRemotePath, backupDir: srcBackupDir, isDir: false)
                    }
                    if let error = deleteError {
                        try? FileManager.default.removeItem(at: tempFileURL)
                        print("⚠️ Copy succeeded but delete failed during cross-remote move: \(error.localizedDescription)")
                        completion(nil)
                        return
                    }

                    try? FileManager.default.removeItem(at: tempFileURL)
                    print("✅ Cross-remote move completed successfully (read + write + delete)")
                    completion(nil)
                }
                return
            }

            // Same-remote move - use native rename
            let debugLog = """
            📱 Using native rename for same-remote move: \(srcRemotePath) -> \(dstRemotePath)
            📱 [DEBUG] Source remote: '\(srcRemote)', Source path: '\(srcPathStr)'
            📱 [DEBUG] Dest remote: '\(dstRemote)', Dest path: '\(dstPathStr)'
            """
            print(debugLog)
            if let handle = FileHandle(forWritingAtPath: "/tmp/fpe_modify.log") {
                handle.seekToEndOfFile()
                handle.write(("\n" + debugLog).data(using: .utf8)!)
                handle.closeFile()
            }

            let rclone2 = Rclone.getInstance()
            DispatchQueue.global(qos: .userInitiated).async {
                let backupDir: String
                if SharedData.isVersioningEnabled(for: dstRemote) {
                    let pathComponents = dstPathStr.split(separator: "/").map(String.init)
                    let topLevelFolder = pathComponents.first ?? ""

                    if let config = SharedData.versioningConfig(for: dstRemote), !topLevelFolder.isEmpty {
                        let backupDirName = config.backupDirName(for: topLevelFolder)
                        let timestamp = Self.generateTimestamp()
                        backupDir = "\(dstRemote):\(topLevelFolder)/\(backupDirName)/\(timestamp)"
                    } else if !topLevelFolder.isEmpty {
                        let timestamp = Self.generateTimestamp()
                        backupDir = "\(dstRemote):\(topLevelFolder)/.\(topLevelFolder)-versioning/\(timestamp)"
                    } else {
                        let timestamp = Self.generateTimestamp()
                        backupDir = "\(dstRemote):.versioning/\(timestamp)"
                    }
                } else {
                    backupDir = ""
                }

                print("📱 [DEBUG] Calling renameFileNative with: '\(srcRemotePath)' -> '\(dstRemotePath)'")
                let error: Error?
                if backupDir.isEmpty {
                    error = rclone2.renameFileNative(srcRemotePath: srcRemotePath, dstRemotePath: dstRemotePath)
                } else {
                    error = rclone2.renameFileNativeWithBackup(srcRemotePath: srcRemotePath, dstRemotePath: dstRemotePath, backupDir: backupDir)
                }

                if let error = error {
                    print("❌ Native rename failed: \(error.localizedDescription)")
                    completion(NSFileProviderError(.serverUnreachable))
                } else {
                    print("✅ Native rename returned success (no error)")
                    completion(nil)
                }
            }
            return
        }

        // Parse path using string manipulation - srcPath is a remote path like "folder/file.txt"
        var cleanSrcPath = srcPath
        if cleanSrcPath.hasPrefix("/") {
            cleanSrcPath = String(cleanSrcPath.dropFirst())
        }
        let pathComponents = cleanSrcPath.split(separator: "/").map(String.init)
        let srcFileName = pathComponents.last ?? cleanSrcPath
        let parentPathStr = pathComponents.count > 1 ? pathComponents.dropLast().joined(separator: "/") : ""

        // Create parent URL for load() - use URL(string:) with encoding to preserve remote path
        let encodedParent = parentPathStr.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? parentPathStr
        let parentPathURL = parentPathStr.isEmpty ? URL(string: "/")! : (URL(string: encodedParent) ?? URL(string: "/")!)

        self.load(remote: srcRemote, path: parentPathURL) { error, files in
            if error != nil {
                print("Error Obtaining Source Directory List: \(error!)")

                DispatchQueue.main.async {
                    completion(NSFileProviderError(.serverUnreachable))
                }
                return
            }
            if let srcFile = files.first(where: { $0.name == srcFileName }) {
                if srcFile.isDir {
                    // For directories, use sync/move with JSON body
                    // Remove leading slash for S3-compatible remotes
                    var srcPathStr = srcPath
                    var dstPathStr = dstPath
                    if srcPathStr.hasPrefix("/") {
                        srcPathStr = String(srcPathStr.dropFirst())
                    }
                    if dstPathStr.hasPrefix("/") {
                        dstPathStr = String(dstPathStr.dropFirst())
                    }

                    var json: [String: Any] = [
                        "srcFs": "\(srcRemote):\(srcPathStr)",
                        "dstFs": "\(dstRemote):\(dstPathStr)",
                        "createEmptySrcDirs": true,
                        "deleteEmptySrcDirs": true
                    ]

                    // Check if versioning is enabled for destination remote
                    if SharedData.isVersioningEnabled(for: dstRemote) {
                        let pathComponents = dstPathStr.split(separator: "/").map(String.init)
                        let topLevelFolder = pathComponents.first ?? ""

                        var backupDir: String
                        if let config = SharedData.versioningConfig(for: dstRemote), !topLevelFolder.isEmpty {
                            let backupDirName = config.backupDirName(for: topLevelFolder)
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):\(topLevelFolder)/\(backupDirName)/\(timestamp)"
                        } else if !topLevelFolder.isEmpty {
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):\(topLevelFolder)/.\(topLevelFolder)-versioning/\(timestamp)"
                        } else {
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):.versioning/\(timestamp)"
                        }

                        json["_config"] = ["BackupDir": backupDir]
                        print("🔒 [Swift] Versioning enabled for directory move, backup dir: \(backupDir)")
                    }

                    print("Move directory JSON: \(json)")

                    Rclone.getInstance().request(queryString: "sync/move",
                                 jsonData: try? JSONSerialization.data(withJSONObject: json),
                                 timeout: 30,
                                 decodeAs: Empty.self) { (_, error) in
                        DispatchQueue.main.async {
                            if let error = error {
                                print("Error Moving Directory: \(error)")
                                completion(NSFileProviderError(.serverUnreachable))
                            } else {
                                print("Successfully moved directory from \(srcRemote):\(srcPath) to \(dstRemote):\(dstPath)")
                                completion(nil)
                            }
                        }
                    }
                } else {
                    // For files, use operations/movefile with JSON body (like RemoteFile.rename does)
                    // Remove leading slash for S3-compatible remotes
                    var srcPathStr = srcPath
                    var dstPathStr = dstPath

                    // Remove leading slash if present (common for S3/B2 remotes)
                    if srcPathStr.hasPrefix("/") {
                        srcPathStr = String(srcPathStr.dropFirst())
                    }
                    if dstPathStr.hasPrefix("/") {
                        dstPathStr = String(dstPathStr.dropFirst())
                    }

                    var json: [String: Any] = [
                        "srcFs": "\(srcRemote):",
                        "srcRemote": srcPathStr,
                        "dstFs": "\(dstRemote):",
                        "dstRemote": dstPathStr
                    ]

                    // Check if versioning is enabled for destination remote
                    if SharedData.isVersioningEnabled(for: dstRemote) {
                        let pathComponents = dstPathStr.split(separator: "/").map(String.init)
                        let topLevelFolder = pathComponents.first ?? ""

                        var backupDir: String
                        if let config = SharedData.versioningConfig(for: dstRemote), !topLevelFolder.isEmpty {
                            let backupDirName = config.backupDirName(for: topLevelFolder)
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):\(topLevelFolder)/\(backupDirName)/\(timestamp)"
                        } else if !topLevelFolder.isEmpty {
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):\(topLevelFolder)/.\(topLevelFolder)-versioning/\(timestamp)"
                        } else {
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):.versioning/\(timestamp)"
                        }

                        json["_config"] = ["BackupDir": backupDir]
                        print("🔒 [Swift] Versioning enabled for file move, backup dir: \(backupDir)")
                    }

                    print("Move file JSON: \(json)")

                    Rclone.getInstance().request(queryString: "operations/movefile",
                                 jsonData: try? JSONSerialization.data(withJSONObject: json),
                                 timeout: 30,
                                 decodeAs: Empty.self) { (_, error) in
                        DispatchQueue.main.async {
                            if let error = error {
                                print("Error Moving File: \(error)")
                                completion(NSFileProviderError(.serverUnreachable))
                            } else {
                                print("Successfully moved file from \(srcRemote):\(srcPath) to \(dstRemote):\(dstPath)")
                                completion(nil)
                            }
                        }
                    }
                }
            } else {

                DispatchQueue.main.async {
                    print("Source file not found: \(srcFileName) in \(files)")
                    completion(NSFileProviderError(.noSuchItem))
                }
                return

            }

        }
    }
    
    static func copy(srcRemote: String, srcPath: URL, dstRemote: String, dstPath: URL, completion: @escaping (Error?) -> Void) {
        // Copying is a paid job. The File Provider is Files/Finder's own
        // by-hand use, held to the one location by the calls underneath.
        #if !os(tvOS) && !FILE_PROVIDER_EXTENSION
        if !FreeAccess.require(.copying) {
            completion(FreeAccess.Refusal(feature: .copying))
            return
        }
        #endif
        let completion = reporting(remote: dstRemote, paths: [dstPath.path], completion)
        self.load(remote: srcRemote, path: srcPath.deletingLastPathComponent()) { error, files in
            if error != nil {
                print("Error Obtaining Source Directory List: \(error!)")

                DispatchQueue.main.async {
                    completion(NSFileProviderError(.serverUnreachable))
                }
                return
            }
            if let srcFile = files.first(where: { $0.name == srcPath.lastPathComponent }) {
                if srcFile.isDir {
                    // For directories, use sync/copy with JSON body
                    // Remove leading slash for S3-compatible remotes
                    var srcPathStr = srcPath.path
                    var dstPathStr = dstPath.path
                    if srcPathStr.hasPrefix("/") {
                        srcPathStr = String(srcPathStr.dropFirst())
                    }
                    if dstPathStr.hasPrefix("/") {
                        dstPathStr = String(dstPathStr.dropFirst())
                    }

                    var json: [String: Any] = [
                        "srcFs": "\(srcRemote):\(srcPathStr)",
                        "dstFs": "\(dstRemote):\(dstPathStr)",
                        "createEmptySrcDirs": true
                    ]

                    // Check if versioning is enabled for destination remote
                    if SharedData.isVersioningEnabled(for: dstRemote) {
                        let pathComponents = dstPathStr.split(separator: "/").map(String.init)
                        let topLevelFolder = pathComponents.first ?? ""

                        var backupDir: String
                        if let config = SharedData.versioningConfig(for: dstRemote), !topLevelFolder.isEmpty {
                            let backupDirName = config.backupDirName(for: topLevelFolder)
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):\(topLevelFolder)/\(backupDirName)/\(timestamp)"
                        } else if !topLevelFolder.isEmpty {
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):\(topLevelFolder)/.\(topLevelFolder)-versioning/\(timestamp)"
                        } else {
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):.versioning/\(timestamp)"
                        }

                        json["_config"] = ["BackupDir": backupDir]
                        print("🔒 [Swift] Versioning enabled for directory copy, backup dir: \(backupDir)")
                    }

                    print("Copy directory JSON: \(json)")

                    Rclone.getInstance().request(queryString: "sync/copy",
                                 jsonData: try? JSONSerialization.data(withJSONObject: json),
                                 timeout: 60,
                                 decodeAs: Empty.self) { (_, error) in
                        DispatchQueue.main.async {
                            if let error = error {
                                print("Error Copying Directory: \(error)")
                                completion(NSFileProviderError(.serverUnreachable))
                            } else {
                                print("Successfully copied directory from \(srcRemote):\(srcPath.path) to \(dstRemote):\(dstPath.path)")
                                completion(nil)
                            }
                        }
                    }
                } else {
                    // For files, use operations/copyfile with JSON body
                    // Remove leading slash for S3-compatible remotes
                    var srcPathStr = srcPath.path
                    var dstPathStr = dstPath.path

                    // Remove leading slash if present (common for S3/B2 remotes)
                    if srcPathStr.hasPrefix("/") {
                        srcPathStr = String(srcPathStr.dropFirst())
                    }
                    if dstPathStr.hasPrefix("/") {
                        dstPathStr = String(dstPathStr.dropFirst())
                    }

                    var json: [String: Any] = [
                        "srcFs": "\(srcRemote):",
                        "srcRemote": srcPathStr,
                        "dstFs": "\(dstRemote):",
                        "dstRemote": dstPathStr
                    ]

                    // Check if versioning is enabled for destination remote
                    if SharedData.isVersioningEnabled(for: dstRemote) {
                        let pathComponents = dstPathStr.split(separator: "/").map(String.init)
                        let topLevelFolder = pathComponents.first ?? ""

                        var backupDir: String
                        if let config = SharedData.versioningConfig(for: dstRemote), !topLevelFolder.isEmpty {
                            let backupDirName = config.backupDirName(for: topLevelFolder)
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):\(topLevelFolder)/\(backupDirName)/\(timestamp)"
                        } else if !topLevelFolder.isEmpty {
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):\(topLevelFolder)/.\(topLevelFolder)-versioning/\(timestamp)"
                        } else {
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):.versioning/\(timestamp)"
                        }

                        // Add backup-dir config to the request
                        json["_config"] = ["BackupDir": backupDir]
                        print("🔒 [Swift] Versioning enabled for copy, backup dir: \(backupDir)")
                    }

                    print("Copy file JSON: \(json)")

                    Rclone.getInstance().request(queryString: "operations/copyfile",
                                 jsonData: try? JSONSerialization.data(withJSONObject: json),
                                 timeout: 60,
                                 decodeAs: Empty.self) { (_, error) in
                        DispatchQueue.main.async {
                            if let error = error {
                                print("Error Copying File: \(error)")
                                completion(NSFileProviderError(.serverUnreachable))
                            } else {
                                print("Successfully copied file from \(srcRemote):\(srcPath.path) to \(dstRemote):\(dstPath.path)")
                                completion(nil)
                            }
                        }
                    }
                }
            } else {

                DispatchQueue.main.async {
                    print("Source file not found: \(srcPath.lastPathComponent) in \(files)")
                    completion(NSFileProviderError(.noSuchItem))
                }
                return

            }

        }
    }

    /// Copy a file or directory using string paths (preferred for remote paths)
    static func copyWithStringPaths(srcRemote: String, srcPath: String, dstRemote: String, dstPath: String, completion: @escaping (Error?) -> Void) {
        // Copying is a paid job. The File Provider is Files/Finder's own
        // by-hand use, held to the one location by the calls underneath.
        #if !os(tvOS) && !FILE_PROVIDER_EXTENSION
        if !FreeAccess.require(.copying) {
            completion(FreeAccess.Refusal(feature: .copying))
            return
        }
        #endif
        let completion = reporting(remote: dstRemote, paths: [dstPath], completion)
        // Get the parent directory to find the source file info
        let srcPathNS = srcPath as NSString
        let parentPath = srcPathNS.deletingLastPathComponent
        let fileName = srcPathNS.lastPathComponent

        // Remove leading slash if present
        var cleanParentPath = parentPath
        if cleanParentPath.hasPrefix("/") {
            cleanParentPath = String(cleanParentPath.dropFirst())
        }

        let parentURL = cleanParentPath.isEmpty ? nil : URL(string: cleanParentPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanParentPath)

        self.load(remote: srcRemote, path: parentURL) { error, files in
            if error != nil {
                print("Error Obtaining Source Directory List: \(error!)")
                DispatchQueue.main.async {
                    completion(NSFileProviderError(.serverUnreachable))
                }
                return
            }

            if let srcFile = files.first(where: { $0.name == fileName }) {
                // Clean the paths - remove leading slashes
                var srcPathStr = srcPath
                var dstPathStr = dstPath
                if srcPathStr.hasPrefix("/") {
                    srcPathStr = String(srcPathStr.dropFirst())
                }
                if dstPathStr.hasPrefix("/") {
                    dstPathStr = String(dstPathStr.dropFirst())
                }

                if srcFile.isDir {
                    // For directories, use sync/copy with JSON body for reliability
                    var json: [String: Any] = [
                        "srcFs": "\(srcRemote):\(srcPathStr)",
                        "dstFs": "\(dstRemote):\(dstPathStr)",
                        "createEmptySrcDirs": true
                    ]

                    // Check if versioning is enabled for destination remote
                    if SharedData.isVersioningEnabled(for: dstRemote) {
                        let pathComponents = dstPathStr.split(separator: "/").map(String.init)
                        let topLevelFolder = pathComponents.first ?? ""

                        var backupDir: String
                        if let config = SharedData.versioningConfig(for: dstRemote), !topLevelFolder.isEmpty {
                            let backupDirName = config.backupDirName(for: topLevelFolder)
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):\(topLevelFolder)/\(backupDirName)/\(timestamp)"
                        } else if !topLevelFolder.isEmpty {
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):\(topLevelFolder)/.\(topLevelFolder)-versioning/\(timestamp)"
                        } else {
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):.versioning/\(timestamp)"
                        }

                        json["_config"] = ["BackupDir": backupDir]
                        print("🔒 [Swift] Versioning enabled for directory copy, backup dir: \(backupDir)")
                    }

                    print("📋 Copy directory JSON: \(json)")

                    Rclone.getInstance().request(queryString: "sync/copy",
                                 jsonData: try? JSONSerialization.data(withJSONObject: json),
                                 timeout: 120,
                                 decodeAs: Empty.self) { (_, error) in
                        DispatchQueue.main.async {
                            if let error = error {
                                print("❌ Error Copying Directory: \(error)")
                                completion(NSFileProviderError(.serverUnreachable))
                            } else {
                                print("✅ Successfully copied directory from \(srcRemote):\(srcPathStr) to \(dstRemote):\(dstPathStr)")
                                completion(nil)
                            }
                        }
                    }
                } else {
                    // For files, use operations/copyfile with JSON body
                    var json: [String: Any] = [
                        "srcFs": "\(srcRemote):",
                        "srcRemote": srcPathStr,
                        "dstFs": "\(dstRemote):",
                        "dstRemote": dstPathStr
                    ]

                    // Check if versioning is enabled for destination remote
                    if SharedData.isVersioningEnabled(for: dstRemote) {
                        let pathComponents = dstPathStr.split(separator: "/").map(String.init)
                        let topLevelFolder = pathComponents.first ?? ""

                        var backupDir: String
                        if let config = SharedData.versioningConfig(for: dstRemote), !topLevelFolder.isEmpty {
                            let backupDirName = config.backupDirName(for: topLevelFolder)
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):\(topLevelFolder)/\(backupDirName)/\(timestamp)"
                        } else if !topLevelFolder.isEmpty {
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):\(topLevelFolder)/.\(topLevelFolder)-versioning/\(timestamp)"
                        } else {
                            let timestamp = generateTimestamp()
                            backupDir = "\(dstRemote):.versioning/\(timestamp)"
                        }

                        json["_config"] = ["BackupDir": backupDir]
                        print("🔒 [Swift] Versioning enabled for file copy, backup dir: \(backupDir)")
                    }

                    print("📋 Copy file JSON: \(json)")

                    Rclone.getInstance().request(queryString: "operations/copyfile",
                                 jsonData: try? JSONSerialization.data(withJSONObject: json),
                                 timeout: 60,
                                 decodeAs: Empty.self) { (_, error) in
                        DispatchQueue.main.async {
                            if let error = error {
                                print("❌ Error Copying File: \(error)")
                                completion(NSFileProviderError(.serverUnreachable))
                            } else {
                                print("✅ Successfully copied file from \(srcRemote):\(srcPathStr) to \(dstRemote):\(dstPathStr)")
                                completion(nil)
                            }
                        }
                    }
                }
            } else {
                DispatchQueue.main.async {
                    print("❌ Source file not found: \(fileName) in directory listing")
                    completion(NSFileProviderError(.noSuchItem))
                }
            }
        }
    }

    static func mkdir(remote: String, path: URL, completion: @escaping (Error?) -> Void) {
        let completion = reporting(remote: remote, paths: [path.path], completion)

        // OPTIMIZATION: Use native method in FPE
        if shouldUseNativeMethods() {
            let remotePath = "\(remote):\(path.path.remoteNormalized)"
            print("📱 Using native mkdir for FPE: \(remotePath)")

            let rcloneMkdir = Rclone.getInstance()
            DispatchQueue.global(qos: .userInitiated).async {
                if let error = rcloneMkdir.mkdirNative(remotePath: remotePath) {
                    print("❌ Native mkdir failed: \(error.localizedDescription)")
                    completion(NSFileProviderError(.serverUnreachable))
                } else {
                    completion(nil)
                }
            }
            return
        }

        Task {
            // Use JSON body for fs/remote to avoid URL encoding issues with special characters
            let mkdirJson: [String: Any] = ["fs": "\(remote):", "remote": path.path.remoteNormalized]
            let mkdirData = try? JSONSerialization.data(withJSONObject: mkdirJson)
            Rclone.getInstance().request(queryString: "operations/mkdir", jsonData: mkdirData, timeout: 5, decodeAs: Empty.self) { (_, error) in
                guard error == nil else {
                    completion(error)
                    return
                }
                // Object-storage backends (S3, B2, R2, etc.) have no real directories - they only
                // show a "folder" when at least one object lives under that prefix.
                // Upload a 0-byte .dir placeholder so the folder appears immediately in listings.
                uploadPlaceholderIfObjectStorage(remote: remote, folderPath: path) {
                    completion(nil)
                }
            }
        }
    }

    /// Object-storage backend type identifiers that require a placeholder file to make
    /// newly-created folders visible in directory listings.
    private static let objectStorageTypes: Set<String> = [
        "s3", "b2", "gcs", "azureblob", "swift", "wasabi", "r2",
        "qingstor", "oracleobjectstorage", "oos", "internetarchive",
        "storj", "sia", "netstorage"
    ]

    /// After a successful mkdir on an object-storage remote, upload a 1-byte `.dir` marker
    /// so the new folder is visible when listing the parent directory.
    ///
    /// Uses `operations/copyfile` (local → remote) instead of `operations/uploadfile`.
    /// copyfile reads the local file stat so rclone knows the size (1 byte) and uses
    /// a single PUT request. uploadfile streams the body so the S3 backend starts a
    /// multipart upload that hangs on tiny files (0-part or 1-byte-chunk stall).
    private static func uploadPlaceholderIfObjectStorage(remote: String, folderPath: URL, completion: @escaping () -> Void) {
        let configParams: [String: Any] = ["name": remote, "obscure": false]
        let configData = try? JSONSerialization.data(withJSONObject: configParams)
        Rclone.getInstance().request(queryString: "config/get", jsonData: configData, timeout: 5, decodeAs: [String: String].self) { configDict, _ in
            guard let dict = configDict,
                  let type = dict["type"],
                  objectStorageTypes.contains(type.lowercased()) else {
                completion()
                return
            }

            // 1-byte content — avoids S3 multipart edge cases with truly empty files
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(".dir_\(UUID().uuidString)")
            do {
                try Data([0]).write(to: tempURL)
            } catch {
                print("⚠️ [mkdir] Could not create placeholder temp file: \(error)")
                completion()
                return
            }

            // operations/copyfile reads the local file (stat → size=1 byte), then uses
            // single-part PUT to the remote (size < S3 upload_cutoff=5MiB).
            let srcFs = tempURL.deletingLastPathComponent().path
            let srcRemote = tempURL.lastPathComponent
            // Strip leading slashes — RemoteFilesView paths come from URL(fileURLWithPath:)
            // which produces "/bucket/folder/.dir". The leading "/" would become a literal
            // prefix in the S3 object key, invisible to listings that use "bucket/folder/".
            var dstRemote = folderPath.appendingPathComponent(".dir").path
            while dstRemote.hasPrefix("/") {
                dstRemote = String(dstRemote.dropFirst())
            }
            let copyJson: [String: Any] = [
                "srcFs": srcFs,
                "srcRemote": srcRemote,
                "dstFs": "\(remote):",
                "dstRemote": dstRemote
            ]
            let copyData = try? JSONSerialization.data(withJSONObject: copyJson)

            Rclone.getInstance().request(queryString: "operations/copyfile", jsonData: copyData, timeout: 30, decodeAs: Empty.self) { (_, error) in
                try? FileManager.default.removeItem(at: tempURL)
                if let error = error {
                    print("⚠️ [mkdir] Could not upload .dir placeholder: \(error)")
                } else {
                    print("✅ [mkdir] Uploaded .dir placeholder: \(dstRemote)")
                }
                completion()
            }
        }
    }
    
    private static let uploadLog = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "Upload")
    /// Below this size an upload shows no progress bar: no polling thread or timer is started for it.
    static let progressMinimumBytes: Int64 = 512 * 1024

    /// In-process uploads run at most this many at once. The system hands the extension a burst of
    /// creates; unbounded, each one holds an rclone transfer (buffers, an SSH channel) at the same
    /// time, which is what the extension's few MB of memory and a server's session limit cannot
    /// take. Four matches rclone's own default.
    static let nativeUploadConcurrency = 4
    private static let nativeUploadQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "es.native-upload"
        queue.maxConcurrentOperationCount = nativeUploadConcurrency
        queue.qualityOfService = .userInitiated
        return queue
    }()

    /// On macOS the extension normally uploads through the app's RC server, a loopback HTTPS call
    /// whose fixed cost (about 45 ms against 10 ms in-process, measured) dominates a small file.
    /// Files up to this size go in-process instead, and retry through the app if that fails.
    static let nativeSmallFileMaxBytes: Int64 = 1024 * 1024

    static func upload(remote: String, path: String, source: URL, progress: Progress, preserveSource: Bool = false, viaRC: Bool = false, completion: @escaping (Error?) -> Void) {
        var completion = reporting(remote: remote, paths: [path], completion)
        var isNative = !viaRC && shouldUseNativeMethods()
        #if os(macOS)
        #if DEBUG
        let transportForced = nativeTransportOverride != nil
        #else
        let transportForced = false
        #endif
        if !viaRC, !isNative, !transportForced, Bundle.main.bundlePath.hasSuffix(".appex"),
           let size = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int64),
           size <= nativeSmallFileMaxBytes {
            isNative = true
            let original = completion
            completion = { error in
                guard error != nil else { original(nil); return }
                // The source file is still there (the native path only removes it after success).
                uploadLog.error("in-process upload failed; retrying through the app")
                RemoteFiles.upload(remote: remote, path: path, source: source, progress: progress,
                                   preserveSource: preserveSource, viaRC: true, completion: original)
            }
        }
        #endif
        uploadLog.info("STEP1 isNative=\(LogRedaction.text(isNative), privacy: .public)")

        // OPTIMIZATION: Use native streaming upload in FPE to save memory
        if isNative {
            // Extract filename using string manipulation - path is a remote path
            let filename = path.split(separator: "/").last.map(String.init) ?? path
            var targetPath = path

            // Remove leading slash for S3-compatible remotes
            if targetPath.hasPrefix("/") {
                targetPath = String(targetPath.dropFirst())
            }

            let remotePath = "\(remote):\(targetPath.remoteNormalized)"
            print("📱 Using native upload (streaming) for FPE: \(remotePath)")

            // Don't override totalUnitCount — caller (createItem) already set it to file size in bytes
            progress.localizedDescription = "Uploading \(filename)..."
            progress.kind = .file
            progress.fileOperationKind = .uploading

            // Calculate the expected progress file path immediately
            // This matches the deterministic path created by Go: .upload_progress_{hash}
            guard let remotePathData = remotePath.data(using: .utf8) else {
                completion(NSFileProviderError(.noSuchItem))
                return
            }

            let uploadHash = Insecure.MD5.hash(data: remotePathData)
            let uploadHashString = uploadHash.prefix(4).map { String(format: "%02x", $0) }.joined()

            // Progress files are written to app group container by Go code
            guard let uploadAppGroupURL = progressFilesDirectory() else {
                print("❌ [Swift] Failed to get app group container URL for upload")
                completion(NSFileProviderError(.cannotSynchronize))
                return
            }

            let uploadProgressFileURL = uploadAppGroupURL.appendingPathComponent(".upload_progress_\(uploadHashString)")
            print("📁 [Swift] Calculated upload progress file path: \(uploadProgressFileURL.path)")

            // Set total to file size upfront so iOS can show a progress bar immediately
            let uploadFileSize = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int64) ?? 0
            if uploadFileSize > 0 {
                progress.totalUnitCount = uploadFileSize
            }

            // Monitor progress using a raw Thread — DispatchSource timers starve in the FPE
            // because the Go upload call blocks all available GCD threads.
            // A progress bar only matters for an upload long enough to watch. Small files skip the
            // 0.5 s polling thread and the 1 s debug timer: a hundred of them in flight cost a
            // hundred threads and timers inside an extension that has ~5-7 MB to work in.
            let wantsProgress = uploadFileSize >= Self.progressMinimumBytes
            // "" tells the Go side to write no progress file at all.
            let goProgressPath = wantsProgress ? uploadProgressFileURL.path : ""
            let progressThread: Thread? = wantsProgress ? Thread {
                var pollCount = 0
                while !Thread.current.isCancelled {
                    Thread.sleep(forTimeInterval: 0.5)
                    pollCount += 1
                    let fileExists = FileManager.default.fileExists(atPath: uploadProgressFileURL.path)
                    if !fileExists {
                        if pollCount <= 4 {
                            uploadLog.info("📊 [progress] poll #\(LogRedaction.text(pollCount), privacy: .public): waiting for progress file...")
                        }
                        continue
                    }
                    guard let rawData = try? Data(contentsOf: uploadProgressFileURL) else {
                        uploadLog.info("📊 [progress] poll #\(LogRedaction.text(pollCount), privacy: .public): file exists but read failed")
                        continue
                    }
                    guard let progressData = decryptProgressData(rawData) else {
                        uploadLog.info("📊 [progress] poll #\(LogRedaction.text(pollCount), privacy: .public): decrypt failed (len=\(LogRedaction.text(rawData.count), privacy: .public))")
                        continue
                    }
                    let components = progressData.split(separator: "|")
                    if components.count >= 4,
                       let current = Int64(components[1]),
                       let total = Int64(components[2]),
                       total > 0 {
                        progress.totalUnitCount = total
                        progress.completedUnitCount = current
                        if pollCount <= 6 || pollCount % 20 == 0 {
                            let pct = total > 0 ? (current * 100 / total) : 0
                            uploadLog.info("📊 [progress] \(LogRedaction.text(current), privacy: .public)/\(LogRedaction.text(total), privacy: .public) (\(LogRedaction.text(pct), privacy: .public)%)")
                        }
                    }
                }
            } : nil
            progressThread?.qualityOfService = .userInitiated
            progressThread?.start()

            let rcloneUpload = Rclone.getInstance()
            let sourceExists = FileManager.default.fileExists(atPath: source.path)
            let sourceReadable = FileManager.default.isReadableFile(atPath: source.path)
            let sourceSize = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int64) ?? -1
            uploadLog.info("STEP2 exists=\(LogRedaction.text(sourceExists), privacy: .public) readable=\(LogRedaction.text(sourceReadable), privacy: .public) size=\(LogRedaction.text(sourceSize), privacy: .public) dst=\(LogRedaction.name(remotePath), privacy: .public)")
            // Use GCD instead of Task.detached — Swift concurrency tasks may not
            // execute reliably in File Provider Extensions due to executor lifecycle.
            // GCD dispatch queues are always available in extensions.
            nativeUploadQueue.addOperation {
                uploadLog.info("STEP3 GCD_EXECUTING")
                // Check if versioning is enabled for this remote
                let backupDir: String
                if SharedData.isVersioningEnabled(for: remote) {
                    // Calculate backup dir path
                    // Path structure: topLevelFolder/.topLevelFolder-versioning/timestamp
                    let pathComponents = targetPath.split(separator: "/").map(String.init)
                    let topLevelFolder = pathComponents.first ?? ""

                    // Get versioning config to use correct backup dir pattern
                    if let config = SharedData.versioningConfig(for: remote), !topLevelFolder.isEmpty {
                        let backupDirName = config.backupDirName(for: topLevelFolder)
                        let timestamp = Self.generateTimestamp()
                        backupDir = "\(remote):\(topLevelFolder)/\(backupDirName)/\(timestamp)"
                        print("🔒 [Swift] Versioning enabled, backup dir: \(backupDir)")
                    } else if !topLevelFolder.isEmpty {
                        // Default pattern
                        let timestamp = Self.generateTimestamp()
                        backupDir = "\(remote):\(topLevelFolder)/.\(topLevelFolder)-versioning/\(timestamp)"
                        print("🔒 [Swift] Versioning enabled (default pattern), backup dir: \(backupDir)")
                    } else {
                        // Root-level file on object storage - use .versioning folder
                        let timestamp = Self.generateTimestamp()
                        backupDir = "\(remote):.versioning/\(timestamp)"
                        print("🔒 [Swift] Versioning enabled for root-level file, backup dir: \(backupDir)")
                    }
                } else {
                    backupDir = ""
                    print("📤 [Swift] Versioning not enabled for remote '\(remote)'")
                }

                // Call the appropriate upload function
                // Verify the source file is readable from this GCD context
                let gcdReadable = FileManager.default.isReadableFile(atPath: source.path)
                // Quick sanity check: can we open the file at all?
                let canOpen: Bool
                if let fh = FileHandle(forReadingAtPath: source.path) {
                    fh.closeFile()
                    canOpen = true
                } else {
                    canOpen = false
                }
                uploadLog.info("STEP4 CALLING_GO backup=\(LogRedaction.text(backupDir.isEmpty ? "none" : "yes"), privacy: .public) readable=\(LogRedaction.text(gcdReadable), privacy: .public) canOpen=\(LogRedaction.text(canOpen), privacy: .public)")

                // Poll the Go debug log file so we can see where Go hangs in Console.app
                let debugLogPath = uploadProgressFileURL.path + ".debug"
                let debugMonitor: DispatchSourceTimer? = wantsProgress ? DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility)) : nil
                var lastDebugSize: UInt64 = 0
                debugMonitor?.schedule(deadline: .now() + 0.5, repeating: 1)
                debugMonitor?.setEventHandler {
                    if let attrs = try? FileManager.default.attributesOfItem(atPath: debugLogPath),
                       let size = attrs[.size] as? UInt64, size > lastDebugSize {
                        if let content = try? String(contentsOfFile: debugLogPath, encoding: .utf8) {
                            uploadLog.info("GO_LOG: \(LogRedaction.text(content), privacy: .public)")
                        }
                        lastDebugSize = size
                    }
                }
                debugMonitor?.resume()

                let error: Error?
                if backupDir.isEmpty {
                    error = rcloneUpload.writeFileNative(sourcePath: source.path, remotePath: remotePath, progressPath: goProgressPath)
                } else {
                    error = rcloneUpload.writeFileNativeWithBackup(sourcePath: source.path, remotePath: remotePath, backupDir: backupDir, progressPath: goProgressPath)
                }
                debugMonitor?.cancel()
                if let content = try? String(contentsOfFile: debugLogPath, encoding: .utf8) {
                    uploadLog.info("GO_LOG_FINAL: \(LogRedaction.text(content), privacy: .public)")
                }
                try? FileManager.default.removeItem(atPath: debugLogPath)
                if let goError = error {
                    // A failure stays at the level the system keeps; the routine breadcrumbs above do not.
                    uploadLog.fault("STEP5 GO_RETURNED error=\(LogRedaction.text(goError.localizedDescription), privacy: .public)")
                } else {
                    uploadLog.info("STEP5 GO_RETURNED error=nil")
                }

                progressThread?.cancel()

                if let error = error {
                    // Clean up progress file on error
                    try? FileManager.default.removeItem(at: uploadProgressFileURL)
                    print("🗑️ Cleaned up progress file after error")
                    print("❌ Native upload failed: \(error.localizedDescription)")
                    completion(NSFileProviderError(.cannotSynchronize))
                    return
                }

                // Clean up progress file on success
                try? FileManager.default.removeItem(at: uploadProgressFileURL)
                print("🗑️ Cleaned up progress file after successful upload")

                progress.localizedDescription = "Upload complete"
                progress.completedUnitCount = progress.totalUnitCount

                // Clean up if needed
                if !preserveSource, let tmpDirURL = getWritableTempDirectory(), source.path.hasPrefix(tmpDirURL.path) {
                    do {
                        if FileManager.default.fileExists(atPath: source.path) {
                            try FileManager.default.removeItem(at: source)
                            print("🗑️ Cleaned up temporary upload file: \(source.lastPathComponent)")
                        }
                    } catch {
                        print("❌ Failed to clean up temporary upload file: \(error)")
                    }
                }

                completion(nil)
            }
            return
        }

        Task {
            // Parse path using string manipulation - path is a remote path like "folder/file.txt"
            var cleanPath = path
            if cleanPath.hasPrefix("/") {
                cleanPath = String(cleanPath.dropFirst())
            }
            let pathComponents = cleanPath.split(separator: "/").map(String.init)
            let filename = pathComponents.last ?? cleanPath
            let targetDir = pathComponents.count > 1 ? pathComponents.dropLast().joined(separator: "/") : ""

            print("Uploading to \(targetDir)/\(filename)")

            progress.localizedDescription = "Preparing upload..."
            progress.kind = .file
            progress.fileOperationKind = .uploading

            guard let tmpDirURL = getWritableTempDirectory() else {
                print("Failed to find writable temp directory")
                completion(NSFileProviderError(.cannotSynchronize))
                return
            }
            
            let tmpAccess = tmpDirURL.startAccessingSecurityScopedResource()
            let sourceAccess = source.startAccessingSecurityScopedResource()
            defer {
                if tmpAccess {
                    tmpDirURL.stopAccessingSecurityScopedResource()
                }
                if sourceAccess {
                    source.stopAccessingSecurityScopedResource()
                }
            }
            
            let tempFile = tmpDirURL.appendingPathComponent(filename)
            
            do {
                print("📋 Preparing file for upload: \(source.path)")
                
                // Check if source file exists
                guard FileManager.default.fileExists(atPath: source.path) else {
                    let error = NSError(
                        domain: NSCocoaErrorDomain,
                        code: NSFileReadNoSuchFileError,
                        userInfo: [
                            NSLocalizedDescriptionKey: "Failed to prepare file for upload: The file '\(filename)' could not be found",
                            NSFilePathErrorKey: source.path,
                            NSURLErrorKey: source
                        ]
                    )
                    print("❌ Failed to prepare file for upload: \(error)")
                    completion(error)
                    return
                }
                
                // Check if source file is already in the temp directory
                if source.path.hasPrefix(tmpDirURL.path) && source.lastPathComponent == filename {
                    print("📋 Source file is already in temp directory, using directly: \(source.path)")
                    // File is already in the correct location, use it directly
                } else {
                    // Need to copy to temp directory
                    try? FileManager.default.removeItem(at: tempFile)
                    print("📋 Copying from \(source.path) to temp location \(tempFile.path)")
                    try FileManager.default.copyItem(at: source, to: tempFile)
                }
                
                // Use the appropriate file for upload (either original source if already in temp, or copied temp file)
                let uploadFile = source.path.hasPrefix(tmpDirURL.path) && source.lastPathComponent == filename ? source : tempFile

                let fileSize = try FileManager.default.attributesOfItem(atPath: uploadFile.path)[.size] as? Int64 ?? 0
                progress.totalUnitCount = 100
                progress.localizedDescription = "Uploading \(filename)..."

                // Check if versioning is enabled and back up existing file before upload
                if SharedData.isVersioningEnabled(for: remote) {
                    let fullRemotePath = targetDir.isEmpty ? filename : "\(targetDir)/\(filename)"
                    let pathComponents = fullRemotePath.split(separator: "/").map(String.init)
                    let topLevelFolder = pathComponents.first ?? ""

                    var backupDir: String
                    if let config = SharedData.versioningConfig(for: remote), !topLevelFolder.isEmpty {
                        let backupDirName = config.backupDirName(for: topLevelFolder)
                        let timestamp = generateTimestamp()
                        backupDir = "\(remote):\(topLevelFolder)/\(backupDirName)/\(timestamp)"
                    } else if !topLevelFolder.isEmpty {
                        let timestamp = generateTimestamp()
                        backupDir = "\(remote):\(topLevelFolder)/.\(topLevelFolder)-versioning/\(timestamp)"
                    } else {
                        let timestamp = generateTimestamp()
                        backupDir = "\(remote):.versioning/\(timestamp)"
                    }

                    print("🔒 [Swift] RC Upload: Versioning enabled, checking for existing file to back up")

                    // Use CopyWithBackup to back up existing file if it exists
                    // This will copy the existing file to backup dir before we overwrite it
                    let backupDest = backupDir + "/" + (pathComponents.count > 1 ? pathComponents.dropFirst().joined(separator: "/") : filename)

                    // Try to copy existing file to backup - if file doesn't exist, this will fail silently
                    let copyJson: [String: Any] = [
                        "srcFs": "\(remote):",
                        "srcRemote": fullRemotePath,
                        "dstFs": backupDir.components(separatedBy: ":").first.map { $0 + ":" } ?? "\(remote):",
                        "dstRemote": backupDest.components(separatedBy: ":").last ?? ""
                    ]

                    // Await the backup operation before proceeding with upload
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        Rclone.getInstance().request(queryString: "operations/copyfile",
                                     jsonData: try? JSONSerialization.data(withJSONObject: copyJson),
                                     timeout: 30,
                                     decodeAs: Empty.self) { (_, backupError) in
                            if let error = backupError {
                                print("🔒 [Swift] RC Upload: No existing file to back up or backup failed: \(error.localizedDescription)")
                            } else {
                                print("🔒 [Swift] RC Upload: Backed up existing file to: \(backupDest)")
                            }
                            continuation.resume()
                        }
                    }
                }

                // Use operations/copyfile (local → remote) instead of operations/uploadfile.
                // copyfile lets rclone read the file directly from disk, avoiding HTTP
                // multipart streaming issues (especially with crypt/wrapper remotes).
                let dstRemote = targetDir.isEmpty ? filename : "\(targetDir)/\(filename)"
                // The RC server is the main app's process: it can open files in the
                // shared App Group container but not in the extension's private
                // temp directory (what the temp resolver falls back to when the
                // domain call fails), so stage there when needed.
                let staged = rcReadableStagingCopy(of: uploadFile)
                defer { _ = staged }
                let rcSource = staged ?? uploadFile
                let copyJson: [String: Any] = [
                    "srcFs": rcSource.deletingLastPathComponent().path,
                    "srcRemote": rcSource.lastPathComponent,
                    "dstFs": "\(remote):",
                    "dstRemote": dstRemote
                ]
                let copyData = try? JSONSerialization.data(withJSONObject: copyJson)

                Rclone.getInstance().request(queryString: "operations/copyfile",
                             jsonData: copyData,
                             timeout: fileSize > 100_000_000 ? -1 : 300,
                             decodeAs: Empty.self) { (_, error) in

                    if let staged { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
                    // Only remove temp file if we created it (not the original shared file)
                    if uploadFile.path != source.path {
                        try? FileManager.default.removeItem(at: uploadFile)
                    }

                    DispatchQueue.main.async {
                        if let error = error {
                            print("Upload Failed: \(error)")
                            uploadLog.error("RC copyfile to \(LogRedaction.text(remote), privacy: .public) failed via \(LogRedaction.text(Rclone.getInstance().appRcUrl.absoluteString), privacy: .public): \(LogRedaction.text(String(describing: error)), privacy: .public)")
                            // Use cannotSynchronize so Files/Finder shows retry option
                            completion(NSFileProviderError(.cannotSynchronize))
                        } else {
                            progress.localizedDescription = "Upload complete"
                            progress.completedUnitCount = progress.totalUnitCount

                            // Clean up temporary import file if it was uploaded from temp directory and not preserved
                            if !preserveSource, let tmpDirURL = getWritableTempDirectory(), uploadFile.path.hasPrefix(tmpDirURL.path) {
                                do {
                                    if FileManager.default.fileExists(atPath: uploadFile.path) {
                                        try FileManager.default.removeItem(at: uploadFile)
                                        print("🗑️ Cleaned up temporary upload file: \(uploadFile.lastPathComponent)")
                                    }
                                } catch {
                                    print("❌ Failed to clean up temporary upload file: \(error)")
                                }
                            } else if preserveSource {
                                print("🔒 Preserving temporary upload file: \(uploadFile.lastPathComponent)")
                            }

                            completion(nil)
                        }
                    }
                }
            } catch {
                print("Failed to prepare file for upload: \(error)")
                completion(NSFileProviderError(.cannotSynchronize))
            }
        }
    }
    
    /// Progress callback for directory deletes: (deletedItems, totalEstimate)
    /// totalEstimate may be 0 if unknown.
    typealias DeleteProgressHandler = (_ deletedItems: Int, _ totalEstimate: Int) -> Void

    static func delete(remote: String, path: String, progressHandler: DeleteProgressHandler? = nil, completion: @escaping (Error?) -> Void) {
        let completion = reporting(remote: remote, paths: [path], completion)

        // OPTIMIZATION: Use native method in FPE
        if shouldUseNativeMethods() {
            var pathStr = path
            if pathStr.hasPrefix("/") {
                pathStr = String(pathStr.dropFirst())
            }

            let remotePath = "\(remote):\(pathStr.remoteNormalized)"
            print("📱 Using native delete for FPE: \(remotePath)")

            let rcloneDelete = Rclone.getInstance()
            DispatchQueue.global(qos: .userInitiated).async {
                let backupDir: String
                if SharedData.isVersioningEnabled(for: remote) {
                    let pathComponents = pathStr.split(separator: "/").map(String.init)
                    let topLevelFolder = pathComponents.first ?? ""

                    if let config = SharedData.versioningConfig(for: remote), !topLevelFolder.isEmpty {
                        let backupDirName = config.backupDirName(for: topLevelFolder)
                        let timestamp = generateTimestamp()
                        backupDir = "\(remote):\(topLevelFolder)/\(backupDirName)/\(timestamp)"
                    } else if !topLevelFolder.isEmpty {
                        let timestamp = generateTimestamp()
                        backupDir = "\(remote):\(topLevelFolder)/.\(topLevelFolder)-versioning/\(timestamp)"
                    } else {
                        let timestamp = generateTimestamp()
                        backupDir = "\(remote):.versioning/\(timestamp)"
                    }
                } else {
                    backupDir = ""
                }

                let error: Error?
                if backupDir.isEmpty {
                    error = rcloneDelete.deleteFileNative(remotePath: remotePath, isDir: false)
                } else {
                    error = rcloneDelete.deleteFileNativeWithBackup(remotePath: remotePath, backupDir: backupDir, isDir: false)
                }

                if let error = error {
                    let errorMsg = error.localizedDescription.lowercased()
                    if errorMsg.contains("directory") || errorMsg.contains("folder") || errorMsg.contains("is a dir") {
                        print("📁 Item is a directory, trying directory delete")
                        let dirError: Error?
                        if backupDir.isEmpty {
                            dirError = rcloneDelete.deleteFileNative(remotePath: remotePath, isDir: true)
                        } else {
                            dirError = rcloneDelete.deleteFileNativeWithBackup(remotePath: remotePath, backupDir: backupDir, isDir: true)
                        }
                        if let dirError = dirError {
                            print("❌ Native directory delete failed: \(dirError.localizedDescription)")
                            completion(NSFileProviderError(.serverUnreachable))
                        } else {
                            print("✅ Directory deleted successfully")
                            completion(nil)
                        }
                    } else if errorMsg.contains("not found") || errorMsg.contains("no such") || errorMsg.contains("doesn't exist") {
                        print("⚠️ File not found - already deleted or doesn't exist")
                        completion(nil)
                    } else {
                        print("❌ Native file delete failed: \(error.localizedDescription)")
                        completion(NSFileProviderError(.serverUnreachable))
                    }
                } else {
                    print("✅ File deleted successfully")
                    completion(nil)
                }
            }
            return
        }

        print("🗑️ [Delete] Deleting: \(remote):\(path)")

        // Handle path parsing manually to avoid URL resolution issues
        // Extract parent directory and filename from the path string
        let pathComponents = path.split(separator: "/").map(String.init)
        let fileName = pathComponents.last ?? path
        let parentPathString: String

        if pathComponents.count > 1 {
            // Path has subdirectories: "folder1/folder2/file" -> parent is "folder1/folder2"
            parentPathString = pathComponents.dropLast().joined(separator: "/")
        } else {
            // Path is at root: "file" -> parent is root (empty string)
            parentPathString = ""
        }

        print("🗑️ [Delete] Parent path string: '\(parentPathString)'")
        print("🗑️ [Delete] File name: '\(fileName)'")

        // Create URL for parent - use URL(string:) with encoding to preserve remote path structure
        let encodedParent = parentPathString.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? parentPathString
        let parentPath = parentPathString.isEmpty ? URL(string: "/")! : (URL(string: encodedParent) ?? URL(string: "/")!)

        self.load(remote: remote, path: parentPath) { error, files in
            if error != nil {
                print("❌ [Delete] Error loading parent directory: \(error!)")

                DispatchQueue.main.async {
                    completion(NSFileProviderError(.serverUnreachable))
                }
                return
            }

            print("✅ [Delete] Loaded parent directory with \(files.count) files")
            print("🔍 [Delete] Looking for file: \(fileName)")
            print("🔍 [Delete] Available files: \(files.map { $0.name }.joined(separator: ", "))")
            if let file = files.first(where: { $0.name == fileName }) {
                print("✅ [Delete] Found file to delete: \(file.name), isDir: \(file.isDir)")

                // Use JSON body to support backup-dir config
                var json: [String: Any] = [
                    "fs": "\(remote):",
                    "remote": path
                ]

                // Check if versioning is enabled for this remote (only back up files, not directories)
                if !file.isDir && SharedData.isVersioningEnabled(for: remote) {
                    let pathComponents = path.split(separator: "/").map(String.init)
                    let topLevelFolder = pathComponents.first ?? ""

                    var backupDir: String
                    if let config = SharedData.versioningConfig(for: remote), !topLevelFolder.isEmpty {
                        let backupDirName = config.backupDirName(for: topLevelFolder)
                        let timestamp = generateTimestamp()
                        backupDir = "\(remote):\(topLevelFolder)/\(backupDirName)/\(timestamp)"
                    } else if !topLevelFolder.isEmpty {
                        let timestamp = generateTimestamp()
                        backupDir = "\(remote):\(topLevelFolder)/.\(topLevelFolder)-versioning/\(timestamp)"
                    } else {
                        let timestamp = generateTimestamp()
                        backupDir = "\(remote):.versioning/\(timestamp)"
                    }

                    json["_config"] = ["BackupDir": backupDir]
                    print("🔒 [Swift] Versioning enabled for delete, backup dir: \(backupDir)")
                }

                let endpoint = file.isDir ? "operations/purge" : "operations/deletefile"
                print("🗑️ [Delete] Sending request: \(endpoint) with JSON: \(json)")

                if file.isDir {
                    // Directory purge can take a long time — run async and poll for completion
                    var asyncJson = json
                    asyncJson["_async"] = true
                    print("🗑️ [Delete] Using async purge for directory")

                    Rclone.getInstance().request(queryString: endpoint,
                                 jsonData: try? JSONSerialization.data(withJSONObject: asyncJson),
                                 timeout: 30,
                                 decodeAs: AsyncJobResponse.self) { (result, error) in
                        if let error = error {
                            print("❌ [Delete] Async purge request failed: \(error)")
                            DispatchQueue.main.async { completion(NSFileProviderError(.serverUnreachable)) }
                            return
                        }

                        if let jobResponse = result {
                            print("🗑️ [Delete] Got job ID: \(jobResponse.jobid), polling for completion...")
                            self.pollDeleteJob(jobId: jobResponse.jobid, progressHandler: progressHandler, completion: completion)
                        } else {
                            // No jobid means it completed synchronously
                            print("✅ [Delete] Purge completed synchronously")
                            DispatchQueue.main.async { completion(nil) }
                        }
                    }
                } else {
                    // Single file delete — use generous timeout
                    Rclone.getInstance().request(queryString: endpoint,
                                 jsonData: try? JSONSerialization.data(withJSONObject: json),
                                 timeout: 60,
                                 decodeAs: Empty.self) { (_, error) in
                        DispatchQueue.main.async {
                            if error != nil {
                                print("❌ [Delete] Rclone request failed: \(error!)")
                                completion(NSFileProviderError(.serverUnreachable))
                            } else {
                                print("✅ [Delete] Rclone request succeeded - file deleted")
                                completion(nil)
                            }
                        }
                    }
                }
            } else {
                print("⚠️ [Delete] File not found in parent directory - assuming already deleted")
                DispatchQueue.main.async {
                    completion(nil)
                }
                return
            }
        }
    }
    
    /// Poll an async rclone job until completion (used for directory purge).
    /// Also fetches `core/stats` to report real-time delete progress.
    private static func pollDeleteJob(jobId: Int, pollCount: Int = 0, progressHandler: DeleteProgressHandler? = nil, completion: @escaping (Error?) -> Void) {
        let maxPolls = 600 // 10 minutes at 1s intervals
        guard pollCount < maxPolls else {
            print("⏰ [Delete] Job \(jobId) timed out after \(maxPolls) polls")
            DispatchQueue.main.async { completion(NSFileProviderError(.serverUnreachable)) }
            return
        }

        let json: [String: Any] = ["jobid": jobId]
        Rclone.getInstance().request(
            queryString: "job/status",
            jsonData: try? JSONSerialization.data(withJSONObject: json),
            timeout: 15,
            decodeAs: JobStatusResponse.self
        ) { (result, error) in
            if let error = error {
                print("⚠️ [Delete] Poll error for job \(jobId): \(error)")
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    pollDeleteJob(jobId: jobId, pollCount: pollCount + 1, progressHandler: progressHandler, completion: completion)
                }
                return
            }

            guard let status = result else {
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    pollDeleteJob(jobId: jobId, pollCount: pollCount + 1, progressHandler: progressHandler, completion: completion)
                }
                return
            }

            // Fetch delete stats for progress reporting
            if let handler = progressHandler {
                let statsJson: [String: Any] = ["group": "job/\(jobId)"]
                Rclone.getInstance().request(
                    queryString: "core/stats",
                    jsonData: try? JSONSerialization.data(withJSONObject: statsJson),
                    timeout: 5,
                    decodeAs: RcloneStatsResponse.self
                ) { (statsResult, _) in
                    if let stats = statsResult {
                        let deleted = stats.deletes + stats.deletedDirs
                        let checks = stats.totalChecks > 0 ? stats.totalChecks : max(deleted * 2, 1)
                        DispatchQueue.main.async {
                            handler(deleted, checks)
                        }
                    }
                }
            }

            if status.finished {
                if status.success == true {
                    print("✅ [Delete] Async purge job \(jobId) completed successfully")
                    DispatchQueue.main.async { completion(nil) }
                } else {
                    let errorMsg = status.error ?? "Unknown error"
                    print("❌ [Delete] Async purge job \(jobId) failed: \(errorMsg)")
                    DispatchQueue.main.async { completion(NSFileProviderError(.serverUnreachable)) }
                }
            } else {
                if pollCount % 10 == 0 {
                    print("🗑️ [Delete] Job \(jobId) still running (poll #\(pollCount))...")
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    pollDeleteJob(jobId: jobId, pollCount: pollCount + 1, progressHandler: progressHandler, completion: completion)
                }
            }
        }
    }

    static func download(remote: String, path: URL, destination: URL, progress: Progress, completion: @escaping (Error?) -> Void) {

        // OPTIMIZATION: Use native streaming method in FPE to save memory
        if shouldUseNativeMethods() {
            // Format path same as RC server
            let remotePath = "\(remote):\(path.path.remoteNormalized)"
            print("📱 Using native download (streaming) for FPE: \(remotePath)")
            print("📱 Original path: '\(path.path)'")

            progress.localizedDescription = "Downloading \(path.lastPathComponent)..."
            progress.kind = .file
            progress.fileOperationKind = .downloading
            progress.totalUnitCount = 100

            let tempDestination = destination.appendingPathExtension("tmp")

            // Calculate the expected progress file path immediately
            // This matches the deterministic path created by Go: .download_progress_{hash}
            // where hash is MD5(remotePath)[:8]
            guard let remotePathData = remotePath.data(using: .utf8) else {
                completion(NSFileProviderError(.noSuchItem))
                return
            }

            let hash = Insecure.MD5.hash(data: remotePathData)
            let hashString = hash.prefix(4).map { String(format: "%02x", $0) }.joined()

            // Progress files are written to app group container by Go code
            guard let appGroupURL = progressFilesDirectory() else {
                print("❌ [Swift] Failed to get app group container URL")
                completion(NSFileProviderError(.cannotSynchronize))
                return
            }

            let progressFileURL = appGroupURL.appendingPathComponent(".download_progress_\(hashString)")
            print("📁 [Swift] Calculated progress file path: \(progressFileURL.path)")
            print("📁 [Swift] Remote path hash: \(hashString) from '\(remotePath)'")

            // Monitor progress from the Go code's progress file
            let progressMonitor = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            progressMonitor.schedule(deadline: .now(), repeating: 0.5) // Check every 500ms

            progressMonitor.setEventHandler {
                if let rawData = try? Data(contentsOf: progressFileURL),
                   let progressData = decryptProgressData(rawData) {
                    let components = progressData.split(separator: "|")
                    if components.count >= 4,
                       let current = Int64(components[1]),
                       let total = Int64(components[2]),
                       total > 0 {
                        let percentage = (Double(current) / Double(total)) * 100.0
                        // Update progress directly — Progress is thread-safe and observed via KVO.
                        // Using DispatchQueue.main.async in the FPE can stall because the
                        // extension may not have an active main run loop during transfers.
                        progress.completedUnitCount = Int64(percentage)
                        progress.localizedAdditionalDescription = String(format: "%.1f%% (%@ of %@)",
                            percentage,
                            ByteCountFormatter.string(fromByteCount: current, countStyle: .file),
                            ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
                        print("📊 [Swift] Download progress: \(Int(percentage))% (\(current)/\(total) bytes)")
                    }
                }
            }

            progressMonitor.resume()

            let rcloneDownload = Rclone.getInstance()
            DispatchQueue.global(qos: .userInitiated).async {
                // A folder download hands a freshly launched extension a dozen files
                // at once, and about half of them failed in the very first second —
                // before the extension's rclone config was ready. Retry a failed read
                // a few times (1 s, 2 s, 4 s) before giving up on the file.
                var error = rcloneDownload.readFileNative(remotePath: remotePath, destPath: tempDestination.path, progressPath: progressFileURL.path)
                var attempt = 0
                while error != nil, attempt < 3 {
                    attempt += 1
                    try? FileManager.default.removeItem(at: tempDestination)
                    Thread.sleep(forTimeInterval: pow(2, Double(attempt - 1)))
                    error = rcloneDownload.readFileNative(remotePath: remotePath, destPath: tempDestination.path, progressPath: progressFileURL.path)
                }
                print("📁 [Swift] Download completed, cleaning up progress file: \(progressFileURL.path)")

                progressMonitor.cancel()

                if let error = error {
                    try? FileManager.default.removeItem(at: progressFileURL)
                    try? FileManager.default.removeItem(at: tempDestination)
                    print("❌ Native download failed: \(error.localizedDescription)")
                    // Same code the system has always seen, but carrying the real cause.
                    // NOT .notAuthenticated: that is a DOMAIN-level "signed out"
                    // verdict — iOS pauses the whole location ("Syncing with
                    // Enter Space Paused"), and it stays paused. Every native
                    // read error used to report it, so one transient S3 failure
                    // paused everything. Auth failures still say so.
                    let text = error.localizedDescription.lowercased()
                    let isAuth = text.contains("auth") || text.contains("credential")
                        || text.contains("401") || text.contains("403")
                        || text.contains("access denied") || text.contains("token")
                    #if os(tvOS)
                    completion(NSFileProviderError(isAuth ? .notAuthenticated : .serverUnreachable))
                    #else
                    completion(NSError(domain: NSFileProviderErrorDomain,
                                       code: (isAuth ? NSFileProviderError.Code.notAuthenticated
                                                     : NSFileProviderError.Code.serverUnreachable).rawValue,
                                       userInfo: [NSUnderlyingErrorKey: error]))
                    #endif
                    return
                }

                try? FileManager.default.removeItem(at: progressFileURL)
                print("🗑️ Cleaned up progress file after successful download")

                do {
                    let fileManager = FileManager.default
                    if fileManager.fileExists(atPath: destination.path) {
                        try fileManager.removeItem(at: destination)
                    }
                    try fileManager.moveItem(at: tempDestination, to: destination)

                    DispatchQueue.global(qos: .background).async {
                        cleanupTempDirectory()
                    }

                    progress.localizedDescription = "Download complete"
                    progress.completedUnitCount = progress.totalUnitCount
                    completion(nil)
                } catch {
                    try? FileManager.default.removeItem(at: tempDestination)
                    print("❌ Failed to move downloaded file: \(error)")
                    completion(NSFileProviderError(.noSuchItem))
                }
            }
            return
        }

        // Held outside the do-block so the catch can report which URL was
        // actually requested — the mapped .noSuchItem tells you nothing.
        var targetUrlForLog: String?
        Task {
            do {
                // Construct proper rclone RC URL: http://host:port/[remote:]/path/to/file
                // We use URLComponents to avoid double-encoding
                let rcUrl = await Rclone.getInstance().getRcUrl()
                let rawPath = path.path.trimmingCharacters(in: ["/"])
                // NFC first; a remote that stores the name decomposed and matches
                // names exactly only answers the decomposed spelling (see load()).
                var spellings = [rawPath.remoteNormalized]
                let decomposed = rawPath.decomposedStringWithCanonicalMapping
                if !RemoteFiles.preservesNameBytes, Array(decomposed.utf8) != Array(spellings[0].utf8) {
                    spellings.append(decomposed)
                }

                // Build the path: /[remote:]/path/to/file
                // Use percentEncodedPath with percent-encoded brackets (%5B = [, %5D = ])
                func downloadURL(for remotePath: String) throws -> URL {
                    guard var components = URLComponents(url: rcUrl, resolvingAgainstBaseURL: false) else {
                        throw NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL, userInfo: [
                            NSLocalizedDescriptionKey: "Failed to get URL components"
                        ])
                    }
                    let encodedPath = remotePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remotePath
                    let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
                    components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
                    guard let targetUrl = components.url else {
                        throw NSError(domain: NSURLErrorDomain, code: NSURLErrorBadURL, userInfo: [
                            NSLocalizedDescriptionKey: "Failed to construct download URL"
                        ])
                    }
                    return targetUrl
                }

                progress.localizedDescription = "Downloading \(path.lastPathComponent)..."
                progress.kind = .file
                progress.fileOperationKind = .downloading

                let tempDestination = destination.appendingPathExtension("tmp")

                for (attempt, remotePath) in spellings.enumerated() {
                    let targetUrl = try downloadURL(for: remotePath)
                    targetUrlForLog = targetUrl.absoluteString
                    print("Downloading \(targetUrl) to \(destination)")
                    do {
                        try await targetUrl.streamData(to: tempDestination, progress: progress)
                        break
                    } catch where attempt < spellings.count - 1 {
                        try? FileManager.default.removeItem(at: tempDestination)
                    }
                }

                let fileManager = FileManager.default
                if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
                try fileManager.moveItem(at: tempDestination, to: destination)

                DispatchQueue.main.async {
                    progress.localizedDescription = "Download complete"
                    progress.completedUnitCount = progress.totalUnitCount
                    completion(nil)
                }
            } catch {
                try? FileManager.default.removeItem(at: destination.appendingPathExtension("tmp"))

                DispatchQueue.main.async {
                    print("Failed to download \(path.path): \(error)")
                    // The mapping below collapses EVERY failure into
                    // .noSuchItem ("The file doesn't exist"), which is what the
                    // caller and the user see — a transport error, an auth
                    // failure and a genuinely missing file are indistinguishable.
                    // Log the real one before it's thrown away.
                    remoteFilesLog.error("""
                        ⬇️ download FAILED remote=\(LogRedaction.text(remote), privacy: .public) \
                        path=\(LogRedaction.name(path.path), privacy: .public) \
                        url=\(LogRedaction.name(targetUrlForLog ?? "<not built>"), privacy: .public) \
                        underlying=\(LogRedaction.text(String(describing: error)), privacy: .public)
                        """)
                    if let urlError = error as? URLError {
                        switch urlError.code {
                        case .notConnectedToInternet, .networkConnectionLost:
                            completion(NSFileProviderError(.serverUnreachable))
                        case .timedOut:
                            completion(NSFileProviderError(.serverUnreachable))
                        default:
                            completion(NSFileProviderError(.noSuchItem))
                        }
                    } else {
                        completion(NSFileProviderError(.noSuchItem))
                    }
                }
            }
        }
    }
    
    // MARK: - Versioning Helpers

    /// Generate a timestamp string for versioning backup directories
    nonisolated private static func generateTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: Date())
    }

    // MARK: - Bookmark Alias Helpers

    static func getBookmarkURL(for remoteName: String) -> URL? {
        // Check if this remote name exists in the locally stored bookmarks and resolve it
        guard let data = UserDefaults.appGroup.data(forKey: "LocalFolderBookmarks"),
              let bookmarks = try? JSONDecoder().decode([LocalBookmarkData].self, from: data) else {
            return nil
        }
        
        guard let bookmark = bookmarks.first(where: { $0.name == remoteName }) else {
            return nil
        }
        
        return bookmark.resolveURL()
    }
    
    // MARK: - Bookmark Alias Handlers
    
    private static func handleBookmarkAliasLoad(remote: String, path: URL?, bookmarkURL: URL, pageSize: Int = 50, cursor: String? = nil, completion: @escaping (Error?, PaginatedRemoteFiles?) -> Void) {
        
        // Start accessing security scoped resource for the duration of the operation
        guard bookmarkURL.startAccessingSecurityScopedResource() else {
            print("❌ Failed to start accessing security scoped resource for bookmark: \(remote)")
            completion(NSFileProviderError(.serverUnreachable), nil)
            return
        }
        
        // Perform the actual rclone operation with security scoped access active
        performStandardPaginatedLoad(remote: remote, path: path, pageSize: pageSize, cursor: cursor) { error, result in
            // Always stop accessing security scoped resource when done
            bookmarkURL.stopAccessingSecurityScopedResource()
            completion(error, result)
        }
    }
    
    private static func handleBookmarkAliasLoad(remote: String, path: URL?, bookmarkURL: URL, completion: @escaping (Error?, [RemoteFile]) -> Void) {
        
        // Start accessing security scoped resource for the duration of the operation
        guard bookmarkURL.startAccessingSecurityScopedResource() else {
            print("❌ Failed to start accessing security scoped resource for bookmark: \(remote)")
            completion(NSFileProviderError(.serverUnreachable), [])
            return
        }
        
        // Perform the actual rclone operation with security scoped access active
        performStandardLoad(remote: remote, path: path) { error, files in
            // Always stop accessing security scoped resource when done
            bookmarkURL.stopAccessingSecurityScopedResource()
            completion(error, files)
        }
    }
    
    private static func performStandardPaginatedLoad(remote: String, path: URL?, pageSize: Int = 50, cursor: String? = nil, completion: @escaping (Error?, PaginatedRemoteFiles?) -> Void) {
        // Extract path - handle both absolute paths starting with / and URL paths
        var remotePath: String
        if let pathValue = path?.path {
            print("🔍 [Load] Original path.path: '\(pathValue)'")

            // If path starts with /, it's already good - just trim
            if pathValue.hasPrefix("/") {
                remotePath = pathValue.trimmingCharacters(in: ["/"])
            } else {
                // Path doesn't start with / - this means URL was resolved incorrectly
                // This happens when URL(string:) creates a relative URL
                // Just use it as-is but trim
                remotePath = pathValue.trimmingCharacters(in: ["/"])
                print("⚠️ [Load] Path doesn't start with / - got: '\(pathValue)'")
            }
        } else {
            remotePath = ""
        }

        print("🔍 [Load] Trimmed remotePath: '\(remotePath)'")

        if remotePath == "." || remotePath.contains("Library/Containers") || path?.path == NSFileProviderItemIdentifier.rootContainer.rawValue || path?.path == NSFileProviderItemIdentifier.trashContainer.rawValue || path?.path == NSFileProviderItemIdentifier.workingSet.rawValue {
            print("⚠️ [Load] Invalid remote path detected - using empty path (root)")
            remotePath = ""
        }

        // NFC-normalize for cloud services (iOS may decompose ñ→n+combining tilde)
        remotePath = remotePath.remoteNormalized

        // Use JSON body for fs/remote to avoid URL encoding issues with special characters (ñ, á, etc.)
        let queryString = "operations/list"
        print("🔍 [Load] Remote path: '\(remotePath)'")

        // Build rclone opts as JSON body for directory listing
        var opts: [String: Any] = [:]
        opts["fs"] = "\(remote):"
        opts["remote"] = remotePath

        // Load entire directory - we'll paginate client-side for simplicity
        // This avoids complex server-side filtering while still providing pagination
        opts["recurse"] = false  // Don't recurse into subdirectories
        opts["no-modtime"] = false  // We need modification times for sorting
        opts["fast-list"] = false   // Disabled - too memory heavy for File Provider Extension

        // Optimize for large folders - skip expensive operations during enumeration
        opts["no-mimetype"] = true    // Skip expensive MIME type detection for speed
        opts["no-checksum"] = true    // Skip checksum calculation for speed
        opts["no-hash"] = true        // Skip hash calculation for speed

        opts["maxDepth"] = 1  // Only current directory

        // Convert opts to JSON data for the request body
        var jsonData: Data? = nil
        do {
            jsonData = try JSONSerialization.data(withJSONObject: opts)
            print("Sending rclone opts as JSON body: \(opts)")
        } catch {
            print("Failed to serialize pagination opts: \(error)")
        }

        print("Loading paginated files with query: \(queryString), pageSize: \(pageSize), cursor: \(cursor ?? "none")")

        Task {
            // Use longer timeout for potentially large directory loads
            let timeout: TimeInterval = 60 // 60 seconds for large directories
            Rclone.getInstance().request(queryString: queryString, jsonData: jsonData, timeout: timeout, decodeAs: RemoteFiles.self) { (decoded, error) in
                DispatchQueue.main.async {
                    if let error = error {
                        if error.localizedDescription.contains("directory not found") {
                            completion(NSFileProviderError(.noSuchItem), nil)
                        } else {
                            completion(NSFileProviderError(.serverUnreachable), nil)
                        }
                        return
                    }
                    if let contents = decoded?.list {
                        // Simple client-side pagination: load all files, paginate them
                        let paginatedResult = PaginatedRemoteFiles(files: contents, pageSize: pageSize, cursor: cursor, skipSorting: false)
                        completion(nil, paginatedResult)
                    } else {
                        completion(NSFileProviderError(.noSuchItem), nil)
                    }
                }
            }
        }
    }
    
    private static func performStandardLoad(remote: String, path: URL?, completion: @escaping (Error?, [RemoteFile]) -> Void) {
        var remotePath = (path?.path.trimmingCharacters(in: ["/"]) ?? "").remoteNormalized
        if remotePath == "." || path?.path == NSFileProviderItemIdentifier.rootContainer.rawValue || path?.path == NSFileProviderItemIdentifier.trashContainer.rawValue || path?.path == NSFileProviderItemIdentifier.workingSet.rawValue {
            remotePath = ""
        }
        // Use JSON body for fs/remote to avoid URL encoding issues with special characters
        let queryString = "operations/list"
        let jsonBody: [String: Any] = ["fs": "\(remote):", "remote": remotePath]
        let jsonData = try? JSONSerialization.data(withJSONObject: jsonBody)

        Task {
            Rclone.getInstance().request(queryString: queryString, jsonData: jsonData, timeout: 30, decodeAs: RemoteFiles.self) { (decoded, error) in
                DispatchQueue.main.async {
                    if let error = error {
                        if error.localizedDescription.contains("directory not found") {
                            completion(NSFileProviderError(.noSuchItem), [])
                        } else {
                            completion(NSFileProviderError(.serverUnreachable), [])
                        }
                        return
                    }
                    if let contents = decoded?.list {
                        completion(nil, contents)
                    } else {
                        completion(NSFileProviderError(.noSuchItem), [])
                    }
                }
            }
        }
    }

    static func getDirectoryStats(remote: String, path: URL?, completion: @escaping (Error?, (fileCount: Int, totalSize: Int64)?) -> Void) {

        var remotePath = (path?.path.trimmingCharacters(in: ["/"]) ?? "").remoteNormalized
        if remotePath == "." || path?.path == NSFileProviderItemIdentifier.rootContainer.rawValue || path?.path == NSFileProviderItemIdentifier.trashContainer.rawValue || path?.path == NSFileProviderItemIdentifier.workingSet.rawValue {
            remotePath = ""
        }

        // Use JSON body for fs/remote to avoid URL encoding issues with special characters
        let queryString = "operations/list"

        let opts: [String: Any] = [
            "fs": "\(remote):",
            "remote": remotePath,
            "recurse": false,
            "no-mimetype": true,
            "no-checksum": true,
            "fast-list": false,  // Disabled - too memory heavy
            "no-modtime": false
        ]

        let jsonData = try? JSONSerialization.data(withJSONObject: opts)

        Task {
            Rclone.getInstance().request(queryString: queryString, jsonData: jsonData, timeout: 30, decodeAs: RemoteFiles.self) { (decoded, error) in
                DispatchQueue.main.async {
                    if let error = error {
                        print("Failed to get directory stats from \(remote):\(remotePath): \(error)")
                        completion(error, nil)
                        return
                    }

                    if let contents = decoded?.list {
                        let fileCount = contents.count
                        // Files only: a directory entry reports no size of its own
                        // (rclone says -1; the local backend says the inode's 64),
                        // and summing it skewed the total either way.
                        let totalSize = contents.reduce(Int64(0)) { $1.isDir ? $0 : $0 + max($1.size, 0) }
                        print("Directory stats for \(remote):\(remotePath): \(fileCount) files, \(totalSize) bytes")
                        completion(nil, (fileCount: fileCount, totalSize: totalSize))
                    } else {
                        completion(nil, (fileCount: 0, totalSize: 0))
                    }
                }
            }
        }
    }

    static func getLatestModTime(remote: String, path: URL?, completion: @escaping (Error?, String?) -> Void) {

        var remotePath = (path?.path.trimmingCharacters(in: ["/"]) ?? "").remoteNormalized
        if remotePath == "." || path?.path == NSFileProviderItemIdentifier.rootContainer.rawValue || path?.path == NSFileProviderItemIdentifier.trashContainer.rawValue || path?.path == NSFileProviderItemIdentifier.workingSet.rawValue {
            remotePath = ""
        }

        // Use JSON body for fs/remote to avoid URL encoding issues with special characters
        let queryString = "operations/list"

        let opts: [String: Any] = [
            "fs": "\(remote):",
            "remote": remotePath,
            "recurse": false,
            "no-mimetype": true,
            "no-checksum": true,
            "fast-list": false,  // Disabled - too memory heavy
            "no-modtime": false
        ]

        let jsonData = try? JSONSerialization.data(withJSONObject: opts)

        Task {
            Rclone.getInstance().request(queryString: queryString, jsonData: jsonData, timeout: 30, decodeAs: RemoteFiles.self) { (decoded, error) in
                DispatchQueue.main.async {
                if let error = error {
                    completion(error, nil)
                    return
                }

                    if let contents = decoded?.list, !contents.isEmpty {
                        let latestModTime = contents.compactMap { file -> Date? in
                            return file.modTime.parseRcloneModTime()
                        }.max()

                        if let latestDate = latestModTime {
                            let latestModTimeString = latestDate.toRcloneModTimeString()
                            completion(nil, latestModTimeString)
                        } else {
                            completion(nil, getMinuteIntervalString())
                        }
                    } else {
                        completion(nil, getMinuteIntervalString())
                    }
                }
            }
        }
    }
}
