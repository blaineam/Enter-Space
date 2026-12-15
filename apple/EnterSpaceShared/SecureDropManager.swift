//
//  SecureDropManager.swift
//  EnterSpaceShared
//
//  Manages Secure Drop: end-to-end encrypted file sharing via rclone crypt + public links.
//

import Foundation
import Combine

// MARK: - Secure Drop Entry

/// A tracked Secure Drop for cleanup purposes
struct SecureDropEntry: Codable, Identifiable {
    let id: UUID
    let remote: String
    let dropFolderPath: String
    let createdAt: Date
    let expiresAt: Date
    let originalFileName: String
    let publicLink: String?

    var isExpired: Bool {
        Date() > expiresAt
    }
}

// MARK: - Secure Drop Status

enum SecureDropStatus: Equatable {
    case idle
    case preparingSource
    case creatingCryptRemote
    case encrypting
    case uploadingDecryptor
    case generatingLink
    case cleaningUp
    case completed(link: String)
    case failed(message: String)

    var displayText: String {
        switch self {
        case .idle: return ""
        case .preparingSource: return "Preparing source file..."
        case .creatingCryptRemote: return "Setting up encryption..."
        case .encrypting: return "Encrypting and uploading..."
        case .uploadingDecryptor: return "Uploading decryptor..."
        case .generatingLink: return "Generating public link..."
        case .cleaningUp: return "Cleaning up..."
        case .completed: return "Secure Drop created!"
        case .failed(let msg): return "Error: \(msg)"
        }
    }

    var isInProgress: Bool {
        switch self {
        case .idle, .completed, .failed: return false
        default: return true
        }
    }

    var progress: Double {
        switch self {
        case .idle: return 0
        case .preparingSource: return 0.1
        case .creatingCryptRemote: return 0.2
        case .encrypting: return 0.5
        case .uploadingDecryptor: return 0.7
        case .generatingLink: return 0.85
        case .cleaningUp: return 0.95
        case .completed: return 1.0
        case .failed: return 0
        }
    }
}

// MARK: - Secure Drop Manager

@MainActor
class SecureDropManager: ObservableObject {
    static let shared = SecureDropManager()

    @Published var status: SecureDropStatus = .idle

    private let storageKey = "SecureDropEntries"
    private let defaults: UserDefaults?

    /// `defaults` is injectable so tests never touch the App Group store.
    init(defaults: UserDefaults? = UserDefaults(suiteName: ESAppGroup.id)) {
        self.defaults = defaults
    }

    // MARK: - Entry Storage

    func getAllEntries() -> [SecureDropEntry] {
        guard let data = defaults?.data(forKey: storageKey),
              let entries = try? JSONDecoder().decode([SecureDropEntry].self, from: data) else {
            return []
        }
        return entries
    }

    private func saveEntries(_ entries: [SecureDropEntry]) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults?.set(data, forKey: storageKey)
    }

    private func addEntry(_ entry: SecureDropEntry) {
        var entries = getAllEntries()
        entries.append(entry)
        saveEntries(entries)
    }

    private func removeEntry(id: UUID) {
        var entries = getAllEntries()
        entries.removeAll { $0.id == id }
        saveEntries(entries)
    }

    // MARK: - Cleanup Expired Drops

    func cleanupExpiredDrops() {
        let entries = getAllEntries()
        let expired = entries.filter { $0.isExpired }

        for entry in expired {
            // Purge the drop folder from the remote
            let params: [String: Any] = [
                "fs": "\(entry.remote):",
                "remote": entry.dropFolderPath
            ]
            if let jsonData = try? JSONSerialization.data(withJSONObject: params) {
                Rclone.getInstance().request(queryString: "operations/purge", jsonData: jsonData, timeout: 60, decodeAs: Empty.self) { _, error in
                    if let error = error {
                        print("⚠️ [SecureDrop] Failed to purge expired drop \(entry.id): \(error.localizedDescription)")
                    } else {
                        print("🗑️ [SecureDrop] Purged expired drop folder: \(entry.remote):\(entry.dropFolderPath)")
                    }
                }
            }
            removeEntry(id: entry.id)
        }

        if !expired.isEmpty {
            print("🧹 [SecureDrop] Cleaned up \(expired.count) expired drops")
        }
    }

    // MARK: - Create Secure Drop

    /// Creates a Secure Drop for a file or folder
    /// - Parameters:
    ///   - sourceRemote: The remote where the source file lives
    ///   - sourcePath: Path to the source file/folder on the remote
    ///   - sourceIsDir: Whether the source is a directory
    ///   - destRemote: The destination remote (must support public links)
    ///   - destPath: The destination path on the remote (folder to place the drop in)
    ///   - password: The user-chosen encryption password
    /// - Returns: The public link URL
    func createSecureDrop(
        sourceRemote: String,
        sourcePath: String,
        sourceIsDir: Bool,
        destRemote: String,
        destPath: String,
        password: String
    ) async throws -> String {
        let entryId = UUID()
        let dropFolderName = "secure-drop-\(entryId.uuidString.prefix(8).lowercased())"
        let dropFolderPath = destPath.isEmpty ? dropFolderName : "\(destPath)/\(dropFolderName)"
        let cryptRemoteName = ".secure-drop-crypt-\(entryId.uuidString.prefix(8).lowercased())"

        let sourceFileName = URL(fileURLWithPath: sourcePath).lastPathComponent
        let zipName = "\(sourceFileName).zip"

        // Temp directories for staging
        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent("secure-drop-\(entryId.uuidString)")
        var zipDir: URL?

        do {
            // Step 1: Download source to local staging directory
            status = .preparingSource
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            try await downloadSourceToLocal(
                sourceRemote: sourceRemote,
                sourcePath: sourcePath,
                sourceIsDir: sourceIsDir,
                destDir: stagingDir,
                fileName: sourceFileName
            )

            // Step 2: Create zip archive from staged files
            let zipURL = try createZipArchive(from: stagingDir, zipName: zipName)
            zipDir = zipURL.deletingLastPathComponent()
            print("[SecureDrop] Created zip: \(zipURL.path) (\(try FileManager.default.attributesOfItem(atPath: zipURL.path)[.size] ?? 0) bytes)")

            // Step 3: Create temporary crypt remote
            status = .creatingCryptRemote
            try await createCryptRemote(
                name: cryptRemoteName,
                backingRemote: destRemote,
                backingPath: dropFolderPath,
                password: password
            )

            // Step 4: Upload zip through crypt remote (rclone encrypts automatically)
            status = .encrypting
            try await uploadLocalFileToCrypt(
                localFile: zipURL,
                cryptRemoteName: cryptRemoteName,
                destFileName: zipName
            )

            // Clean up local temp files
            try? FileManager.default.removeItem(at: stagingDir)
            try? FileManager.default.removeItem(at: zipURL.deletingLastPathComponent())
            zipDir = nil

            // Step 5: List encrypted filenames from dest folder
            status = .uploadingDecryptor
            let encryptedFileNames = try await listEncryptedFiles(
                remote: destRemote,
                path: dropFolderPath
            )

            // Step 6: Upload decrypt.html with encrypted filename manifest
            try await uploadDecryptHtml(
                destRemote: destRemote,
                destPath: dropFolderPath,
                encryptedFileNames: encryptedFileNames
            )

            // Step 7: Delete temporary crypt remote
            status = .cleaningUp
            try await deleteCryptRemote(name: cryptRemoteName)

            // Step 8: Generate public link
            status = .generatingLink
            let link = try await generatePublicLink(
                remote: destRemote,
                path: dropFolderPath,
                expire: "7d"
            )

            // Step 9: Store entry for cleanup tracking
            let entry = SecureDropEntry(
                id: entryId,
                remote: destRemote,
                dropFolderPath: dropFolderPath,
                createdAt: Date(),
                expiresAt: Calendar.current.date(byAdding: .day, value: 7, to: Date())!,
                originalFileName: sourceFileName,
                publicLink: link
            )
            addEntry(entry)

            status = .completed(link: link)
            return link
        } catch {
            // Cleanup on failure
            try? FileManager.default.removeItem(at: stagingDir)
            if let zd = zipDir { try? FileManager.default.removeItem(at: zd) }
            try? await deleteCryptRemote(name: cryptRemoteName)
            status = .failed(message: error.localizedDescription)
            throw error
        }
    }

    /// Create a Secure Drop directly from a local file/folder URL —
    /// skips the "download from source remote" step in
    /// `createSecureDrop` since we already have the bytes on disk.
    /// Used by the iOS Share Extension's "Send via Secure Drop"
    /// action so the user doesn't have to manually upload-then-drop.
    /// Caller must `startAccessingSecurityScopedResource()` for `localURL`
    /// before invoking and stop it after the returned task resolves.
    func createSecureDropFromLocal(
        localURL: URL,
        isDirectory: Bool,
        destRemote: String,
        destPath: String,
        password: String
    ) async throws -> String {
        let entryId = UUID()
        let dropFolderName = "secure-drop-\(entryId.uuidString.prefix(8).lowercased())"
        let dropFolderPath = destPath.isEmpty ? dropFolderName : "\(destPath)/\(dropFolderName)"
        let cryptRemoteName = ".secure-drop-crypt-\(entryId.uuidString.prefix(8).lowercased())"

        let sourceFileName = localURL.lastPathComponent
        let zipName = "\(sourceFileName).zip"

        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("secure-drop-\(entryId.uuidString)")
        var zipDir: URL?

        do {
            // Step 1 (alt): copy the local file/folder into our
            // staging dir. createZipArchive zips the whole directory,
            // so a single file gets nested as expected.
            status = .preparingSource
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            let stagedItem = stagingDir.appendingPathComponent(sourceFileName)
            try FileManager.default.copyItem(at: localURL, to: stagedItem)

            // Step 2: zip the staging dir
            let zipURL = try createZipArchive(from: stagingDir, zipName: zipName)
            zipDir = zipURL.deletingLastPathComponent()

            // Steps 3–8: identical to the remote-source flow
            status = .creatingCryptRemote
            try await createCryptRemote(
                name: cryptRemoteName,
                backingRemote: destRemote,
                backingPath: dropFolderPath,
                password: password
            )

            status = .encrypting
            try await uploadLocalFileToCrypt(
                localFile: zipURL,
                cryptRemoteName: cryptRemoteName,
                destFileName: zipName
            )

            try? FileManager.default.removeItem(at: stagingDir)
            try? FileManager.default.removeItem(at: zipURL.deletingLastPathComponent())
            zipDir = nil

            status = .uploadingDecryptor
            let encryptedFileNames = try await listEncryptedFiles(
                remote: destRemote,
                path: dropFolderPath
            )
            try await uploadDecryptHtml(
                destRemote: destRemote,
                destPath: dropFolderPath,
                encryptedFileNames: encryptedFileNames
            )

            status = .cleaningUp
            try await deleteCryptRemote(name: cryptRemoteName)

            status = .generatingLink
            let link = try await generatePublicLink(
                remote: destRemote,
                path: dropFolderPath,
                expire: "7d"
            )

            let entry = SecureDropEntry(
                id: entryId,
                remote: destRemote,
                dropFolderPath: dropFolderPath,
                createdAt: Date(),
                expiresAt: Calendar.current.date(byAdding: .day, value: 7, to: Date())!,
                originalFileName: sourceFileName,
                publicLink: link
            )
            addEntry(entry)

            status = .completed(link: link)
            _ = isDirectory   // currently unused — both file + folder paths zip the same way; kept for future hooks
            return link
        } catch {
            try? FileManager.default.removeItem(at: stagingDir)
            if let zd = zipDir { try? FileManager.default.removeItem(at: zd) }
            try? await deleteCryptRemote(name: cryptRemoteName)
            status = .failed(message: error.localizedDescription)
            throw error
        }
    }

    // MARK: - Private Helpers

    private func createCryptRemote(name: String, backingRemote: String, backingPath: String, password: String) async throws {
        let params: [String: Any] = [
            "name": name,
            "type": "crypt",
            "parameters": [
                "remote": "\(backingRemote):\(backingPath)",
                "password": password
            ],
            "opt": [
                "obscure": true
            ]
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: params)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Rclone.getInstance().request(queryString: "config/create", jsonData: jsonData, timeout: 30, decodeAs: Empty.self) { _, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    /// Calls an rclone RC endpoint via direct URLSession with full error checking
    private func rcloneRC(endpoint: String, json: [String: Any], timeout: TimeInterval = 3600) async throws {
        // Log endpoint but redact request body which may contain passwords
        print("[SecureDrop] \(endpoint) request: [redacted]")

        let rcUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent(endpoint)
        var request = URLRequest(url: rcUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout

        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let loginString = "\(defaultUser):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

        let responseBody = String(data: data, encoding: .utf8) ?? ""
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        print("[SecureDrop] \(endpoint) response (\(statusCode))")

        if statusCode >= 400 {
            throw NSError(domain: "SecureDrop", code: statusCode, userInfo: [NSLocalizedDescriptionKey: "\(endpoint) failed (\(statusCode)): \(responseBody)"])
        }
        if let errorData = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let errorMsg = errorData["error"] as? String {
            throw NSError(domain: "SecureDrop", code: -1, userInfo: [NSLocalizedDescriptionKey: "\(endpoint) failed: \(errorMsg)"])
        }
    }

    /// Downloads source file/folder from remote to a local staging directory
    private func downloadSourceToLocal(sourceRemote: String, sourcePath: String, sourceIsDir: Bool, destDir: URL, fileName: String) async throws {
        let cleanSource = sourcePath.hasPrefix("/") ? String(sourcePath.dropFirst()) : sourcePath

        if sourceIsDir {
            // Copy directory contents into destDir/fileName/ to preserve folder name in zip
            let destPath = destDir.appendingPathComponent(fileName).path
            try await rcloneRC(endpoint: "sync/copy", json: [
                "srcFs": "\(sourceRemote):\(cleanSource)",
                "dstFs": destPath,
                "createEmptySrcDirs": true
            ])
        } else {
            try await rcloneRC(endpoint: "operations/copyfile", json: [
                "srcFs": "\(sourceRemote):",
                "srcRemote": cleanSource,
                "dstFs": destDir.path,
                "dstRemote": fileName
            ])
        }
    }

    /// Creates a zip archive from a local directory using NSFileCoordinator
    private func createZipArchive(from sourceDir: URL, zipName: String) throws -> URL {
        let zipDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: zipDir, withIntermediateDirectories: true)
        let zipURL = zipDir.appendingPathComponent(zipName)

        let coordinator = NSFileCoordinator()
        var coordinatorError: NSError?
        var copyError: Error?

        coordinator.coordinate(readingItemAt: sourceDir, options: .forUploading, error: &coordinatorError) { tempZipURL in
            do {
                try FileManager.default.copyItem(at: tempZipURL, to: zipURL)
            } catch {
                copyError = error
            }
        }

        if let error = coordinatorError { throw error }
        if let error = copyError { throw error }
        return zipURL
    }

    /// Uploads a local file through the crypt remote
    private func uploadLocalFileToCrypt(localFile: URL, cryptRemoteName: String, destFileName: String) async throws {
        try await rcloneRC(endpoint: "operations/copyfile", json: [
            "srcFs": localFile.deletingLastPathComponent().path,
            "srcRemote": localFile.lastPathComponent,
            "dstFs": "\(cryptRemoteName):",
            "dstRemote": destFileName
        ])
    }

    private func listEncryptedFiles(remote: String, path: String) async throws -> [String] {
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let params: [String: Any] = [
            "fs": "\(remote):",
            "remote": cleanPath,
            "opt": ["recurse": true]
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: params)

        struct ListResponse: Decodable {
            let list: [ListItem]?
        }
        struct ListItem: Decodable {
            let Path: String
            let IsDir: Bool
        }

        // Prefix to strip — operations/list returns paths relative to fs root,
        // but we need paths relative to the drop folder.
        let pathPrefix = cleanPath.isEmpty ? "" : cleanPath + "/"

        return try await withCheckedThrowingContinuation { continuation in
            Rclone.getInstance().request(queryString: "operations/list", jsonData: jsonData, timeout: 60, decodeAs: ListResponse.self) { response, error in
                if let error = error {
                    print("⚠️ [SecureDrop] Failed to list encrypted files: \(error.localizedDescription)")
                    continuation.resume(returning: [])
                } else if let items = response?.list {
                    let filePaths = items
                        .filter { !$0.IsDir && $0.Path != "decrypt.html" }
                        .map { item -> String in
                            // Strip the drop folder prefix so paths are relative to decrypt.html
                            if !pathPrefix.isEmpty && item.Path.hasPrefix(pathPrefix) {
                                return String(item.Path.dropFirst(pathPrefix.count))
                            }
                            return item.Path
                        }
                    print("[SecureDrop] Found encrypted files: \(filePaths)")
                    continuation.resume(returning: filePaths)
                } else {
                    continuation.resume(returning: [])
                }
            }
        }
    }

    private func uploadDecryptHtml(destRemote: String, destPath: String, encryptedFileNames: [String]) async throws {
        // Get the decrypt.html from the app bundle
        guard let htmlURL = Bundle.main.url(forResource: "decrypt", withExtension: "html") else {
            throw NSError(domain: "SecureDrop", code: -1, userInfo: [NSLocalizedDescriptionKey: "decrypt.html not found in app bundle"])
        }

        // Read the HTML and inject encrypted filename manifest
        var htmlString = try String(contentsOf: htmlURL, encoding: .utf8)
        if !encryptedFileNames.isEmpty {
            let jsonNames = try JSONSerialization.data(withJSONObject: encryptedFileNames)
            let jsonString = String(data: jsonNames, encoding: .utf8) ?? "[]"
            // Inject manifest right before </head> — only contains encrypted filenames (no plaintext)
            let manifest = "<script>window.SECURE_DROP_FILES=\(jsonString);</script>\n</head>"
            htmlString = htmlString.replacingOccurrences(of: "</head>", with: manifest)
        }

        // Write modified HTML to temp file
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let tempFile = tempDir.appendingPathComponent("decrypt.html")
        try htmlString.write(to: tempFile, atomically: true, encoding: .utf8)

        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        // Upload via operations/copyfile (local → remote) to avoid multipart streaming issues
        let cleanPath = destPath.hasPrefix("/") ? String(destPath.dropFirst()) : destPath
        let dstRemote = cleanPath.isEmpty ? "decrypt.html" : "\(cleanPath)/decrypt.html"
        let copyJson: [String: Any] = [
            "srcFs": tempDir.path,
            "srcRemote": "decrypt.html",
            "dstFs": "\(destRemote):",
            "dstRemote": dstRemote
        ]
        let copyData = try JSONSerialization.data(withJSONObject: copyJson)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Rclone.getInstance().request(
                queryString: "operations/copyfile",
                jsonData: copyData,
                timeout: 120,
                decodeAs: Empty.self
            ) { _, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func deleteCryptRemote(name: String) async throws {
        let params: [String: Any] = ["name": name]
        let jsonData = try JSONSerialization.data(withJSONObject: params)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Rclone.getInstance().request(queryString: "config/delete", jsonData: jsonData, timeout: 30, decodeAs: Empty.self) { _, error in
                if let error = error {
                    print("⚠️ [SecureDrop] Failed to delete temp crypt remote '\(name)': \(error.localizedDescription)")
                    // Don't throw — this is cleanup, not critical
                }
                continuation.resume()
            }
        }
    }

    private func generatePublicLink(remote: String, path: String, expire: String) async throws -> String {
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let params: [String: Any] = [
            "fs": "\(remote):",
            "remote": cleanPath,
            "expire": expire
        ]
        let jsonData = try JSONSerialization.data(withJSONObject: params)

        struct LinkResponse: Decodable {
            let url: String
        }

        return try await withCheckedThrowingContinuation { continuation in
            Rclone.getInstance().request(queryString: "operations/publiclink", jsonData: jsonData, timeout: 60, decodeAs: LinkResponse.self) { response, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else if let response = response {
                    continuation.resume(returning: response.url)
                } else {
                    continuation.resume(throwing: NSError(domain: "SecureDrop", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to generate public link"]))
                }
            }
        }
    }
}
