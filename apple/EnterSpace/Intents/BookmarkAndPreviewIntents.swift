//
//  BookmarkAndPreviewIntents.swift
//  Enter Space
//
//  - Open In Enter Space: deep-link a file or folder into the in-app
//    file browser / preview, reusing the same routing Spotlight result
//    taps use (notification on iOS, enterspace:// URL on macOS).
//  - Add Local Bookmark: register a local folder as a bookmark, which
//    also creates the device-scoped rclone alias so it shows up as a
//    storage source everywhere in the app.
//

import Foundation
import AppIntents

// MARK: - Open in app

struct OpenInPreviewIntent: AppIntent {
    static var title: LocalizedStringResource = "Open in Enter Space"
    static var description = IntentDescription(
        "Opens a file's location — or a folder — in Enter Space's file browser, where previews are one tap away. Uses the same navigation as tapping a Spotlight result.",
        categoryName: "Files"
    )
    static var openAppWhenRun: Bool = true

    @Parameter(title: "File", description: "Open this file's folder. Leave empty when opening a folder.")
    var file: FileEntity?

    @Parameter(title: "Folder", description: "Open this folder. Leave empty when opening a file.")
    var folder: FolderEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$file) in Enter Space") {
            \.$folder
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try IntentPlan.require()
        if let file {
            SpotlightIndexManager.navigate(toRemote: file.remote, path: file.path)
            return .result(dialog: "Opening \(file.name) in Enter Space.")
        }
        if let folder {
            // navigate() opens the PARENT of the given path (file
            // semantics); appending a sentinel child component makes it
            // land on the folder itself.
            let sentinelChild = folder.path.isEmpty ? "." : folder.path + "/."
            SpotlightIndexManager.navigate(toRemote: folder.remote, path: sentinelChild)
            return .result(dialog: "Opening \(folder.name) in Enter Space.")
        }
        throw EnterSpaceIntentError.message("Choose a file or a folder to open.")
    }
}

// MARK: - Add local bookmark

struct AddLocalBookmarkIntent: AppIntent {
    static var title: LocalizedStringResource = "Add Local Bookmark"
    static var description = IntentDescription(
        "Bookmarks a local folder so it appears as a storage source in Enter Space (backed by a device-scoped alias).",
        categoryName: "Files"
    )

    @Parameter(title: "Folder", description: "The local folder to bookmark.", supportedContentTypes: [.folder])
    var folder: IntentFile

    @Parameter(title: "Name", description: "Optional bookmark name; the folder's name is used when empty.")
    var name: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Bookmark local folder \(\.$folder)") {
            \.$name
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try IntentPlan.require()
        guard let url = folder.fileURL else {
            throw EnterSpaceIntentError.message(
                "That folder can't be accessed. Pick a folder from Files (or Finder on Mac).")
        }
        var isDir: ObjCBool = false
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw EnterSpaceIntentError.message("Local bookmarks need a folder, not a file.")
        }
        let bookmarkName: String = {
            if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty {
                return name.trimmingCharacters(in: .whitespaces)
            }
            return url.lastPathComponent
        }()
        guard BookmarkManager.shared.addBookmark(url: url, name: bookmarkName) else {
            throw EnterSpaceIntentError.message(
                "Couldn't bookmark \(url.lastPathComponent) — it may already be bookmarked.")
        }
        return .result(dialog: "Bookmarked \(bookmarkName). It now appears as a storage source.")
    }
}
