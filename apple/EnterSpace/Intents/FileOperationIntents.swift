//
//  FileOperationIntents.swift
//  Enter Space
//
//  Chainable file-operation intents. Every intent takes entities in and
//  returns entities out so Shortcuts can pipe one result into the next:
//  Search Files → Copy File → Share Link, Upload File → Pin Offline, etc.
//
//  All operations route through IntentServices.fileOps — in production
//  that is the same RemoteFiles/DirectRclone layer the file browser uses,
//  so versioning backups ("Time Portal" safety copies) and Spotlight
//  bookkeeping behave exactly like in-app actions.
//

import Foundation
import AppIntents
import UniformTypeIdentifiers

// MARK: - Get File (resolver for arbitrary paths)

struct GetFileIntent: AppIntent {
    static var title: LocalizedStringResource = "Get File"
    static var description = IntentDescription(
        "Looks up a file on a storage source by path and returns it for use in later actions — works for files that aren't in the search index.",
        categoryName: "Files"
    )

    @Parameter(title: "Storage Source")
    var remote: RemoteEntity

    @Parameter(title: "Path", description: "Path of the file relative to the source's root, e.g. Documents/notes.md")
    var path: String

    static var parameterSummary: some ParameterSummary {
        Summary("Get file at \(\.$path) on \(\.$remote)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<FileEntity> & ProvidesDialog {
        try IntentPlan.require()
        try await IntentServices.fileOps.ensureReady()
        let cleanPath = OfflinePin.normalize(path)
        guard let info = try await IntentServices.fileOps.fileInfo(remote: remote.id, path: cleanPath), !info.isDir else {
            throw EnterSpaceIntentError.message("No file at \(remote.displayName):\(cleanPath).")
        }
        let entity = FileEntity.adHoc(
            remote: remote.id, path: cleanPath,
            size: info.size, modificationDate: info.modTime,
            sources: SpotlightIndexManager.discoverSources()
        )
        return .result(value: entity, dialog: "Found \(entity.name).")
    }
}

// MARK: - Copy

struct CopyFileIntent: AppIntent {
    static var title: LocalizedStringResource = "Copy File"
    static var description = IntentDescription(
        "Copies a file to a destination folder on any storage source.",
        categoryName: "Files"
    )

    @Parameter(title: "File")
    var file: FileEntity

    @Parameter(title: "Destination Folder")
    var destination: FolderEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Copy \(\.$file) to \(\.$destination)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<FileEntity> & ProvidesDialog {
        try IntentPlan.require()
        try await IntentServices.fileOps.ensureReady()
        let dstPath = destination.path.isEmpty ? file.name : "\(destination.path)/\(file.name)"
        try await IntentServices.fileOps.copy(
            srcRemote: file.remote, srcPath: file.path,
            dstRemote: destination.remote, dstPath: dstPath)
        let copied = FileEntity.adHoc(
            remote: destination.remote, path: dstPath,
            size: Int64(file.size), modificationDate: file.modificationDate,
            sources: SpotlightIndexManager.discoverSources())
        return .result(value: copied, dialog: "Copied \(file.name) to \(destination.remoteDisplayName).")
    }
}

struct CopyFolderIntent: AppIntent {
    static var title: LocalizedStringResource = "Copy Folder"
    static var description = IntentDescription(
        "Copies a whole folder (recursively) to a destination folder on any storage source.",
        categoryName: "Files"
    )

    @Parameter(title: "Folder")
    var folder: FolderEntity

    @Parameter(title: "Destination Folder")
    var destination: FolderEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Copy \(\.$folder) to \(\.$destination)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<FolderEntity> & ProvidesDialog {
        try IntentPlan.require()
        try await IntentServices.fileOps.ensureReady()
        let dstPath = destination.path.isEmpty ? folder.name : "\(destination.path)/\(folder.name)"
        try await IntentServices.fileOps.copy(
            srcRemote: folder.remote, srcPath: folder.path,
            dstRemote: destination.remote, dstPath: dstPath)
        let copied = FolderEntity(
            remote: destination.remote, path: dstPath,
            remoteDisplayName: destination.remoteDisplayName)
        return .result(value: copied, dialog: "Copied folder \(folder.name) to \(destination.remoteDisplayName).")
    }
}

// MARK: - Move

struct MoveFileIntent: AppIntent {
    static var title: LocalizedStringResource = "Move File"
    static var description = IntentDescription(
        "Moves a file to a destination folder on any storage source. When Time Portal versioning is enabled for the source, a safety version is kept.",
        categoryName: "Files"
    )

    @Parameter(title: "File")
    var file: FileEntity

    @Parameter(title: "Destination Folder")
    var destination: FolderEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Move \(\.$file) to \(\.$destination)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<FileEntity> & ProvidesDialog {
        try IntentPlan.require()
        try await IntentServices.fileOps.ensureReady()
        let dstPath = destination.path.isEmpty ? file.name : "\(destination.path)/\(file.name)"
        try await IntentServices.fileOps.move(
            srcRemote: file.remote, srcPath: file.path,
            dstRemote: destination.remote, dstPath: dstPath)
        let moved = FileEntity.adHoc(
            remote: destination.remote, path: dstPath,
            size: Int64(file.size), modificationDate: file.modificationDate,
            sources: SpotlightIndexManager.discoverSources())
        return .result(value: moved, dialog: "Moved \(file.name) to \(destination.remoteDisplayName).")
    }
}

// MARK: - Rename

struct RenameFileIntent: AppIntent {
    static var title: LocalizedStringResource = "Rename File"
    static var description = IntentDescription(
        "Renames a file in place.",
        categoryName: "Files"
    )

    @Parameter(title: "File")
    var file: FileEntity

    @Parameter(title: "New Name")
    var newName: String

    static var parameterSummary: some ParameterSummary {
        Summary("Rename \(\.$file) to \(\.$newName)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<FileEntity> & ProvidesDialog {
        try IntentPlan.require()
        let cleanName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanName.contains("/") else {
            throw EnterSpaceIntentError.message("“\(newName)” isn't a valid file name.")
        }
        try await IntentServices.fileOps.ensureReady()
        let parent = (file.path as NSString).deletingLastPathComponent
        let dstPath = parent.isEmpty ? cleanName : "\(parent)/\(cleanName)"
        try await IntentServices.fileOps.move(
            srcRemote: file.remote, srcPath: file.path,
            dstRemote: file.remote, dstPath: dstPath)
        let renamed = FileEntity.adHoc(
            remote: file.remote, path: dstPath,
            size: Int64(file.size), modificationDate: file.modificationDate,
            sources: SpotlightIndexManager.discoverSources())
        return .result(value: renamed, dialog: "Renamed to \(cleanName).")
    }
}

// MARK: - Delete

struct DeleteFileIntent: AppIntent {
    static var title: LocalizedStringResource = "Delete File"
    static var description = IntentDescription(
        "Deletes a file. When Time Portal versioning is enabled for the source, the file is preserved as a recoverable version first.",
        categoryName: "Files"
    )

    @Parameter(title: "File")
    var file: FileEntity

    @Parameter(title: "Confirm Before Deleting", default: true)
    var confirm: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Delete \(\.$file)") {
            \.$confirm
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        try IntentPlan.require()
        if confirm {
            try await requestConfirmation(
                actionName: .custom(
                    acceptLabel: "Delete", acceptAlternatives: [],
                    denyLabel: "Cancel", denyAlternatives: [],
                    destructive: true),
                dialog: IntentDialog("Delete \(file.name) from \(file.remoteDisplayName)?"))
        }
        try await IntentServices.fileOps.ensureReady()
        try await IntentServices.fileOps.deleteFile(remote: file.remote, path: file.path)
        return .result(dialog: "Deleted \(file.name).")
    }
}

// MARK: - Create Folder

struct CreateFolderIntent: AppIntent {
    static var title: LocalizedStringResource = "Create Folder"
    static var description = IntentDescription(
        "Creates a new folder inside an existing folder on a storage source.",
        categoryName: "Files"
    )

    @Parameter(title: "Parent Folder")
    var parent: FolderEntity

    @Parameter(title: "Folder Name")
    var name: String

    static var parameterSummary: some ParameterSummary {
        Summary("Create folder \(\.$name) in \(\.$parent)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<FolderEntity> & ProvidesDialog {
        try IntentPlan.require()
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanName.contains("/") else {
            throw EnterSpaceIntentError.message("“\(name)” isn't a valid folder name.")
        }
        try await IntentServices.fileOps.ensureReady()
        let newPath = parent.path.isEmpty ? cleanName : "\(parent.path)/\(cleanName)"
        try await IntentServices.fileOps.mkdir(remote: parent.remote, path: newPath)
        let entity = FolderEntity(remote: parent.remote, path: newPath, remoteDisplayName: parent.remoteDisplayName)
        return .result(value: entity, dialog: "Created \(cleanName) in \(parent.remoteDisplayName).")
    }
}

// MARK: - Upload

struct UploadFileIntent: AppIntent {
    static var title: LocalizedStringResource = "Upload File"
    static var description = IntentDescription(
        "Uploads a file from Shortcuts (photo, document, output of a previous action…) into a folder on any storage source.",
        categoryName: "Files"
    )

    @Parameter(title: "File", description: "The file to upload.", supportedContentTypes: [.data])
    var source: IntentFile

    @Parameter(title: "Destination Folder")
    var destination: FolderEntity

    @Parameter(title: "File Name", description: "Optional name override; the original name is used when empty.")
    var fileName: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Upload \(\.$source) to \(\.$destination)") {
            \.$fileName
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<FileEntity> & ProvidesDialog {
        try IntentPlan.require()
        try await IntentServices.fileOps.ensureReady()

        let name: String = {
            if let fileName, !fileName.trimmingCharacters(in: .whitespaces).isEmpty {
                return fileName.trimmingCharacters(in: .whitespaces)
            }
            return source.filename
        }()
        guard !name.contains("/") else {
            throw EnterSpaceIntentError.message("“\(name)” isn't a valid file name.")
        }

        // Materialize the IntentFile to a temp URL for the streaming upload.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("intent-upload-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: tempURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = source.data
        try data.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL.deletingLastPathComponent()) }

        let dstPath = destination.path.isEmpty ? name : "\(destination.path)/\(name)"
        try await IntentServices.fileOps.upload(
            remote: destination.remote, destinationPath: dstPath, sourceFile: tempURL)

        let entity = FileEntity.adHoc(
            remote: destination.remote, path: dstPath,
            size: Int64(data.count), modificationDate: Date(),
            sources: SpotlightIndexManager.discoverSources())
        return .result(value: entity, dialog: "Uploaded \(name) to \(destination.remoteDisplayName).")
    }
}

// MARK: - Download

struct DownloadFileIntent: AppIntent {
    static var title: LocalizedStringResource = "Download File"
    static var description = IntentDescription(
        "Downloads a file from a storage source and returns it for use in later actions (save, share, quick look…).",
        categoryName: "Files"
    )

    @Parameter(title: "File")
    var file: FileEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Download \(\.$file)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> & ProvidesDialog {
        try IntentPlan.require()
        try await IntentServices.fileOps.ensureReady()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("intent-download-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let localURL = tempDir.appendingPathComponent(file.name)
        try await IntentServices.fileOps.download(remote: file.remote, path: file.path, to: localURL)
        let contentType = UTType(filenameExtension: (file.name as NSString).pathExtension.lowercased()) ?? .data
        let intentFile = IntentFile(fileURL: localURL, filename: file.name, type: contentType)
        return .result(value: intentFile, dialog: "Downloaded \(file.name).")
    }
}

// MARK: - Share Link

struct ShareLinkIntent: AppIntent {
    static var title: LocalizedStringResource = "Create Share Link"
    static var description = IntentDescription(
        "Creates a public share link for a file on sources that support link sharing. The link also appears in the app's Public Links list so it can be revoked later.",
        categoryName: "Files"
    )

    @Parameter(title: "File")
    var file: FileEntity

    @Parameter(title: "Expires After", description: "Optional rclone duration like 1h, 1d or 1w. Leave empty for no expiry (provider permitting).")
    var expiration: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Create share link for \(\.$file)") {
            \.$expiration
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<URL> & ProvidesDialog {
        try IntentPlan.require()
        if let expiration, !expiration.isEmpty {
            let pattern = "^[0-9]+(\\.[0-9]+)?(s|m|h|d|w|M|y)$"
            guard expiration.range(of: pattern, options: .regularExpression) != nil else {
                throw EnterSpaceIntentError.message(
                    "“\(expiration)” isn't a valid expiry. Use formats like 30m, 12h, 1d or 1w.")
            }
        }
        try await IntentServices.fileOps.ensureReady()
        let raw = try await IntentServices.fileOps.publicLink(
            remote: file.remote, path: file.path,
            expire: (expiration?.isEmpty ?? true) ? nil : expiration)
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw EnterSpaceIntentError.message("The storage source returned an invalid link.")
        }
        return .result(value: url, dialog: "Share link created for \(file.name).")
    }
}
