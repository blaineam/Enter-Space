//
//  DragDropHelper.swift
//  Enter Space
//
//  Helpers for drag and drop operations
//

import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

// MARK: - Drag Item Provider

struct DraggedFile: Codable {
    let path: String
    let name: String
    let isRemote: Bool
    let remote: String?
    let isDirectory: Bool
}

extension File {
    /// Creates an NSItemProvider for dragging this file
    func itemProvider(remote: String?) -> NSItemProvider {
        let draggedFile = DraggedFile(
            path: self.path,
            name: self.name,
            isRemote: remote != nil,
            remote: remote,
            isDirectory: self.isDir
        )

        let provider = NSItemProvider()

        // Add as JSON data for internal app drag/drop
        if let data = try? JSONEncoder().encode(draggedFile) {
            provider.registerDataRepresentation(
                forTypeIdentifier: "com.enterspace.file",
                visibility: .all
            ) { completion in
                // Call completion asynchronously to satisfy actor isolation requirements
                Task { @MainActor in
                    completion(data, nil)
                }
                return nil
            }
        }

        // For external drag (to Finder, etc.), we need to provide the actual file
        // This will require downloading remote files first
        if remote == nil {
            // Local file - provide URL directly
            let fileURL = URL(fileURLWithPath: self.path)
            provider.suggestedName = self.name

#if os(macOS)
            provider.registerFileRepresentation(
                forTypeIdentifier: UTType.fileURL.identifier,
                fileOptions: [],
                visibility: .all
            ) { completionHandler in
                // Call completion asynchronously to satisfy actor isolation requirements
                Task { @MainActor in
                    completionHandler(fileURL, false, nil)
                }
                return nil
            }
#endif
        }

        return provider
    }
}

// MARK: - Drop Delegate

@MainActor
class FileDropDelegate: DropDelegate {
    let remote: String?
    let currentPath: URL
    let onFilesDropped: ([URL]) -> Void

    init(remote: String?, currentPath: URL, onFilesDropped: @escaping ([URL]) -> Void) {
        self.remote = remote
        self.currentPath = currentPath
        self.onFilesDropped = onFilesDropped
    }

    func validateDrop(info: DropInfo) -> Bool {
        // Accept file URLs
        return info.hasItemsConforming(to: [.fileURL, .url])
    }

    func performDrop(info: DropInfo) -> Bool {
        let items = info.itemProviders(for: [.fileURL])

        guard !items.isEmpty else { return false }

        var droppedURLs: [URL] = []
        let group = DispatchGroup()

        for item in items {
            group.enter()
            _ = item.loadObject(ofClass: URL.self) { url, error in
                defer { group.leave() }

                if let url = url, url.isFileURL {
                    droppedURLs.append(url)
                }
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self, !droppedURLs.isEmpty else { return }
            self.onFilesDropped(droppedURLs)
        }

        return true
    }
}

// MARK: - File Copy Helper

struct FileCopyHelper {
    /// Copies files from source URLs to the destination (local or remote)
    static func copyFiles(
        from sourceURLs: [URL],
        toRemote remote: String?,
        atPath destinationPath: URL,
        completion: @escaping (Result<Int, Error>) -> Void
    ) {
        Task {
            await MainActor.run {
                let copyManager = FileCopyManager.shared

                for sourceURL in sourceURLs {
                    do {
                        // Get file attributes
                        let attributes = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
                        let fileSize = attributes[.size] as? Int64 ?? 0
                        let isDirectory = (attributes[.type] as? FileAttributeType) == .typeDirectory
                        let fileName = sourceURL.lastPathComponent

                        // Add operation to copy manager (contextId is remote name or "local")
                        copyManager.addCopyOperation(
                            contextId: remote ?? "local",
                            sourcePath: sourceURL.path,
                            sourceRemote: nil, // Always local source for drag and drop
                            destinationPath: destinationPath.path,
                            destinationRemote: remote,
                            fileName: fileName,
                            isDirectory: isDirectory,
                            totalBytes: fileSize
                        )
                    } catch {
                        print("❌ Failed to get attributes for \(sourceURL.path): \(error)")
                    }
                }

                // Report success (operations will continue in background)
                completion(.success(sourceURLs.count))
            }
        }
    }

    /// Downloads a remote file to a local destination
    static func downloadRemoteFile(
        remote: String,
        filePath: String,
        to destinationURL: URL,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        Task {
            do {
                let rcUrl = await Rclone.getInstance().getRcUrl()
                    .appendingPathComponent("[\(remote):]/\(filePath)")

                // Add authentication for local rclone server
                var request = URLRequest(url: rcUrl)
                let password = Rclone.getInstance().sharedPassword
                if !password.isEmpty {
                    let loginString = "\(defaultUser):\(password)"
                    if let loginData = loginString.data(using: .utf8) {
                        let base64LoginString = loginData.base64EncodedString()
                        request.setValue("Basic \(base64LoginString)", forHTTPHeaderField: "Authorization")
                    }
                }

                let (data, _) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
                try data.write(to: destinationURL, options: .atomic)

                await MainActor.run {
                    completion(.success(()))
                }
            } catch {
                await MainActor.run {
                    completion(.failure(error))
                }
            }
        }
    }
}
