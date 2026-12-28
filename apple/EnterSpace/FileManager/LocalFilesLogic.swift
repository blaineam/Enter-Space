//
//  LocalFilesLogic.swift
//  Enter Space
//
//  The UI-free half of the local file browser: listing, sorting / filtering,
//  breadcrumb and back-navigation maths, file-kind classification, formatting
//  and the file operations (duplicate, rename, create, delete, search). Split
//  out of `LocalFilesView` so each can be unit-tested against a temp directory.
//

import Foundation
import UniformTypeIdentifiers
import MediaStream

enum LocalFilesLogic {
    typealias LocalFile = LocalFilesView.LocalFile
    typealias SortOrder = LocalFilesView.SortOrder

    // MARK: Listing

    // MARK: Lockdown

    /// Whether a file of this name may hold the rclone config: the config, its
    /// backups and exported copies, and the folder of backups.
    static func holdsConfig(name: String, isDirectory: Bool) -> Bool {
        let lower = name.lowercased()
        if isDirectory { return lower == "backups" }
        return lower.contains("rclone.conf") || (lower.hasPrefix("rclone") && lower.hasSuffix(".conf"))
    }

    /// Whether config files are kept out of the browser: while any storage is
    /// locked, because they hold the credentials of all of it.
    static var hidesConfigFiles: Bool {
        #if os(tvOS)
        return false
        #else
        return ESLockdown.anyLocked
        #endif
    }

    /// The folder of Git copies of remote storage, left out while any storage
    /// that has one is locked. `GitMirror.defaultLocalDestination` makes it.
    static let mirrorsFolderName = "Enter Space Mirrors"

    static var hidesMirrors: Bool {
        #if os(tvOS)
        return false
        #else
        guard ESLockdown.shared.hasLockdownRemotes else { return false }
        return savedMirrorRemotes().contains { ESLockdown.isLocked($0) }
        #endif
    }

    /// The storage that has Git copies, read from where `GitMirrorManager` keeps
    /// its list, because a listing is not made on the main actor.
    static func savedMirrorRemotes(
        in defaults: UserDefaults? = UserDefaults(suiteName: ESAppGroup.id)) -> [String] {
        struct Saved: Decodable { let remoteName: String }
        guard let data = defaults?.data(forKey: "gitMirrors.v1"),
              let saved = try? JSONDecoder().decode([Saved].self, from: data) else { return [] }
        return saved.map(\.remoteName)
    }

    /// Whether lockdown keeps this entry out of a listing or search.
    static func isKeptOut(name: String, isDirectory: Bool, hidingConfig: Bool, hidingMirrors: Bool) -> Bool {
        (hidingConfig && holdsConfig(name: name, isDirectory: isDirectory))
            || (hidingMirrors && isDirectory && name == mirrorsFolderName)
    }

    /// Direct children of `directory` (hidden files included; the view filters).
    static func listEntries(at directory: URL, hidingConfig: Bool = hidesConfigFiles,
                            hidingMirrors: Bool = hidesMirrors) throws -> [LocalFile] {
        let contents = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])

        return contents.compactMap { url in
            if isKeptOut(name: url.lastPathComponent, isDirectory: url.hasDirectoryPath,
                         hidingConfig: hidingConfig, hidingMirrors: hidingMirrors) {
                return nil
            }
            do {
                let resourceValues = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                return LocalFile(
                    url: url,
                    name: url.lastPathComponent,
                    isDirectory: resourceValues.isDirectory ?? false,
                    size: Int64(resourceValues.fileSize ?? 0),
                    modificationDate: resourceValues.contentModificationDate ?? Date()
                )
            } catch {
                return nil
            }
        }
    }

    // MARK: Filter / sort

    static func filteredFiles(
        files: [LocalFile],
        searchText: String,
        searchResults: [LocalFile],
        isSearching: Bool,
        showHidden: Bool,
        sortOrder: SortOrder,
        ascending: Bool,
        matcher: FileSearchMatcher? = nil
    ) -> [LocalFile] {
        var filtered: [LocalFile]

        if searchText.isEmpty {
            filtered = files
        } else if !searchResults.isEmpty || isSearching {
            // Use recursive search results when available
            filtered = searchResults
        } else {
            // Fallback to local filtering
            let nameMatcher = matcher ?? FileSearchMatcher(query: searchText, level: .any)
            filtered = files.filter { file in
                nameMatcher.matches(file.name)
            }
        }

        // Filter hidden files
        if !showHidden {
            filtered = filtered.filter { !$0.name.hasPrefix(".") }
        }

        // Sort files
        switch sortOrder {
        case .name:
            filtered.sort {
                let comparison = $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                return ascending ? comparison : !comparison
            }
        case .date:
            filtered.sort {
                let comparison = $0.modificationDate.compare($1.modificationDate) == .orderedAscending
                return ascending ? comparison : !comparison
            }
        case .size:
            filtered.sort {
                let comparison = $0.size < $1.size
                return ascending ? comparison : !comparison
            }
        }

        return filtered
    }

    // MARK: Navigation

    /// Breadcrumb trail from the home root down to `path`.
    static func pathComponents(path: URL, homeURL: URL, stopPaths: [String?]) -> [(name: String, url: URL)] {
        var components: [(String, URL)] = []
        var currentPath = path

        while currentPath.path != "/" && !stopPaths.contains(currentPath.path) {
            components.insert((currentPath.lastPathComponent, currentPath), at: 0)
            currentPath = currentPath.deletingLastPathComponent()
        }

        components.insert(("Home", homeURL), at: 0)
        return components
    }

    enum BackTarget: Equatable {
        /// Already at the root: close the browser.
        case close
        case go(URL)
    }

    static func backTarget(path: URL, rootURL: URL) -> BackTarget {
        // If we're at the root, close the view
        if path.path == rootURL.path {
            return .close
        }
        // Navigate to parent directory
        let parentURL = path.deletingLastPathComponent()
        // If parent is above root, go to root instead
        if parentURL.path.count < rootURL.path.count {
            return .go(rootURL)
        }
        return .go(parentURL)
    }

    // MARK: File operations

    static func generateDuplicateName(for url: URL) -> URL {
        let parentDir = url.deletingLastPathComponent()
        let originalName = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension

        var copyNumber = 1
        var newName: String
        var newURL: URL

        repeat {
            if copyNumber == 1 {
                newName = ext.isEmpty ? "\(originalName) copy" : "\(originalName) copy.\(ext)"
            } else {
                newName = ext.isEmpty ? "\(originalName) copy \(copyNumber)" : "\(originalName) copy \(copyNumber).\(ext)"
            }
            newURL = parentDir.appendingPathComponent(newName)
            copyNumber += 1
        } while FileManager.default.fileExists(atPath: newURL.path)

        return newURL
    }

    /// Copy `url` next to itself under a free "copy" name; returns the new URL.
    @discardableResult
    static func duplicate(_ url: URL) throws -> URL {
        let destinationURL = generateDuplicateName(for: url)
        try FileManager.default.copyItem(at: url, to: destinationURL)
        return destinationURL
    }

    /// Rename within the same folder; returns the new URL, or nil when the
    /// name is empty or unchanged (nothing to do).
    @discardableResult
    static func rename(_ url: URL, to newName: String) throws -> URL? {
        guard !newName.isEmpty && newName != url.lastPathComponent else { return nil }

        let newURL = url.deletingLastPathComponent().appendingPathComponent(newName)

        // Start accessing security-scoped resource if needed
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        // If we need access to the destination (for bookmarked folders)
        let didStartDestAccess = newURL.deletingLastPathComponent().startAccessingSecurityScopedResource()
        defer {
            if didStartDestAccess {
                newURL.deletingLastPathComponent().stopAccessingSecurityScopedResource()
            }
        }

        try FileManager.default.moveItem(at: url, to: newURL)
        return newURL
    }

    static func createFolder(named name: String, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(name),
                                                withIntermediateDirectories: false)
    }

    enum CreateFileOutcome: Equatable {
        case emptyName
        case alreadyExists(String)
        case created(URL)
    }

    /// Create an empty file, trimming surrounding spaces from the name.
    static func createEmptyFile(named rawName: String, in directory: URL) throws -> CreateFileOutcome {
        // Trim whitespace but allow any filename including dot-prefixed files
        let trimmedName = rawName.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty else { return .emptyName }

        let newFileURL = directory.appendingPathComponent(trimmedName)
        if FileManager.default.fileExists(atPath: newFileURL.path) {
            return .alreadyExists(trimmedName)
        }
        try Data().write(to: newFileURL)
        return .created(newFileURL)
    }

    /// True when `url` is the rclone config (or a file named rclone.conf in Documents).
    static func isRcloneConfig(_ url: URL, configPath: URL, documentsPath: URL?) -> Bool {
        url == configPath ||
            (url.lastPathComponent == "rclone.conf" && url.deletingLastPathComponent() == documentsPath)
    }

    /// Plain-text form (no wildcard): name contains `searchText`.
    static func recursiveSearch(
        at directory: URL,
        for searchText: String,
        onMatch: @MainActor (LocalFile) -> Void
    ) async throws {
        try await recursiveSearch(
            at: directory, matcher: FileSearchMatcher(query: searchText, level: .any), onMatch: onMatch)
    }

    /// Recursive filename search. Calls `onMatch` for every non-directory whose
    /// name matches `matcher` (plain text or wildcard); stops quietly when the task is cancelled.
    static func recursiveSearch(
        at directory: URL,
        matcher: FileSearchMatcher,
        onMatch: @MainActor (LocalFile) -> Void
    ) async throws {
        guard !Task.isCancelled else { return }

        let contents = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsHiddenFiles])

        for url in contents {
            guard !Task.isCancelled else { return }

            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false

            if isKeptOut(name: url.lastPathComponent, isDirectory: isDirectory,
                         hidingConfig: hidesConfigFiles, hidingMirrors: hidesMirrors) { continue }

            if isDirectory {
                try await recursiveSearch(at: url, matcher: matcher, onMatch: onMatch)
            } else {
                let fileName = url.lastPathComponent
                if matcher.matches(fileName) {
                    let attributes = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    let localFile = LocalFile(
                        url: url,
                        name: fileName,
                        isDirectory: isDirectory,
                        size: Int64(attributes?.fileSize ?? 0),
                        modificationDate: attributes?.contentModificationDate ?? Date()
                    )
                    await MainActor.run { onMatch(localFile) }
                }
            }
        }
    }

    // MARK: Import / paste / drop

    /// Write `data` as `name` inside `directory`, replacing a file of that name.
    @discardableResult
    static func writeData(_ data: Data, named name: String, in directory: URL) throws -> URL {
        // Start accessing destination if needed (bookmarked folders)
        let didStartDestAccess = directory.startAccessingSecurityScopedResource()
        defer {
            if didStartDestAccess {
                directory.stopAccessingSecurityScopedResource()
            }
        }

        let destinationURL = directory.appendingPathComponent(name)
        // Remove existing file if it exists
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try data.write(to: destinationURL)
        return destinationURL
    }

    /// Copy `url` into `directory` under its own name, replacing an existing file.
    @discardableResult
    static func importFile(from url: URL, into directory: URL) throws -> URL {
        // Start accessing security-scoped resource if needed
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let didStartDestAccess = directory.startAccessingSecurityScopedResource()
        defer {
            if didStartDestAccess {
                directory.stopAccessingSecurityScopedResource()
            }
        }

        let destinationURL = directory.appendingPathComponent(url.lastPathComponent)
        // Remove existing file if it exists
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.copyItem(at: url, to: destinationURL)
        return destinationURL
    }

    /// Paste a local clipboard item into `directory` (copy or move). Fails if
    /// the destination name is already taken.
    @discardableResult
    static func pasteLocal(sourcePath: String, name: String, into directory: URL, copy: Bool) throws -> URL {
        let sourceURL = URL(fileURLWithPath: sourcePath)
        let destinationURL = directory.appendingPathComponent(name)

        // Start accessing security-scoped resource if needed
        let didStartAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        // If we need access to the destination (for bookmarked folders)
        let didStartDestAccess = directory.startAccessingSecurityScopedResource()
        defer {
            if didStartDestAccess {
                directory.stopAccessingSecurityScopedResource()
            }
        }

        if copy {
            try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
        } else {
            try FileManager.default.moveItem(at: sourceURL, to: destinationURL)
        }
        return destinationURL
    }

    /// File name for dropped raw data: the provider's suggested name (given an
    /// extension from the type when it has none), else a timestamped one.
    static func droppedDataName(suggestedName: String?, typeIdentifier: String, now: Date = Date()) -> String {
        let fileExtension: String
        if let utType = UTType(typeIdentifier) {
            fileExtension = utType.preferredFilenameExtension ?? "dat"
        } else {
            fileExtension = "dat"
        }
        let fileName = suggestedName ?? "Dropped File \(Int(now.timeIntervalSince1970))"
        return fileName.contains(".") ? fileName : "\(fileName).\(fileExtension)"
    }

    /// A dropped `public.file-url` item arrives either as a `URL` or, from
    /// Finder and most drag sources, as the URL's data representation.
    static func droppedFileURL(from item: Any?) -> URL? {
        // Only files: a web address would be fetched, and its name could
        // replace a file already at the destination.
        guard let url = rawDroppedURL(from: item), url.isFileURL else { return nil }
        return url
    }

    private static func rawDroppedURL(from item: Any?) -> URL? {
        if let url = item as? URL { return url }
        guard let data = item as? Data else { return nil }
        // iOS hands over an NSURL as a property list whose first entry is the
        // URL string; Finder hands over the URL's own bytes.
        if let list = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [Any] {
            return (list.first as? String).flatMap { URL(string: $0) }
        }
        return URL(dataRepresentation: data, relativeTo: nil)
    }

    struct DropOutcome {
        /// Files copied from a dropped URL (each should be checked for rclone.conf).
        var copiedFiles: [URL] = []
        /// Files written from dropped raw data.
        var writtenFiles: [URL] = []
        var errors: [Error] = []
    }

    /// What a row hands to a drag: the file ITSELF, under its real content
    /// type, plus its URL.
    ///
    /// This used to register a file representation typed `public.file-url`.
    /// That identifier is the type of a URL, not of a file, so the drag
    /// promised Finder "a file whose contents are a file-URL" — which nothing
    /// accepts, and dragging out of App Documents simply did nothing.
    ///
    /// `NSItemProvider(contentsOf:)` registers the file in place under the
    /// type its extension declares AND as a file URL, which between them is
    /// what Finder, Mail, and this app's own panes take.
    ///
    /// A folder goes as its URL alone. `contentsOf:` types by extension and
    /// never looks at the disk, so a folder comes out as a made-up `dyn.…`
    /// content type listed FIRST — and a receiver that reads the first type
    /// would be handed a folder as an unknown file.
    static func dragProvider(for url: URL) -> NSItemProvider {
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        let provider = (isDirectory ? nil : NSItemProvider(contentsOf: url))
            ?? NSItemProvider(object: url as NSURL)
        if provider.suggestedName == nil {
            provider.suggestedName = url.deletingPathExtension().lastPathComponent
        }
        return provider
    }

    /// Bring dropped items into `directory`: a file URL is copied, raw data is
    /// written under a derived name. One bad item never stops the others.
    static func ingestDropped(providers: [NSItemProvider], into directory: URL) async -> DropOutcome {
        var outcome = DropOutcome()

        for provider in providers {
            // Try to load as file URL first (most direct method)
            if provider.hasItemConformingToTypeIdentifier("public.file-url") {
                do {
                    let item = try await provider.loadItem(forTypeIdentifier: "public.file-url")
                    if let url = droppedFileURL(from: item) {
                        do {
                            outcome.copiedFiles.append(try importFile(from: url, into: directory))
                        } catch {
                            outcome.errors.append(error)
                        }
                        continue
                    }
                } catch {
                    // Fall through to the generic type below.
                }
            }

            // Try other content types
            if let typeIdentifier = provider.registeredTypeIdentifiers.first {
                do {
                    let item = try await provider.loadItem(forTypeIdentifier: typeIdentifier)

                    if let url = item as? URL {
                        do {
                            outcome.copiedFiles.append(try importFile(from: url, into: directory))
                        } catch {
                            outcome.errors.append(error)
                        }
                    } else if let data = item as? Data {
                        let name = droppedDataName(suggestedName: provider.suggestedName, typeIdentifier: typeIdentifier)
                        do {
                            outcome.writtenFiles.append(try writeData(data, named: name, in: directory))
                        } catch {
                            outcome.errors.append(error)
                        }
                    }
                } catch {
                    outcome.errors.append(error)
                }
            }
        }
        return outcome
    }

    // MARK: Media gallery

    /// The browsable media files of a listing, in listing order.
    static func mediaFiles(in files: [LocalFile]) -> [LocalFile] {
        files.filter { !$0.isDirectory && isMediaFile($0.name) }
    }

    /// Gallery items for local media files: audio gets the audio item type.
    static func mediaItems(for files: [LocalFile]) -> [any MediaItem] {
        files.map { file -> any MediaItem in
            if isAudioFile(file.name) {
                return LocalFileAudioMediaItem(
                    url: file.url,
                    filename: file.name,
                    size: file.size,
                    modificationDate: file.modificationDate
                )
            } else {
                return LocalFileMediaItem(
                    url: file.url,
                    filename: file.name,
                    size: file.size,
                    modificationDate: file.modificationDate
                )
            }
        }
    }

    // MARK: Classification

    static func iconForFile(_ filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()

        switch ext {
        case "txt", "md", "rtf", "json", "xml", "html", "css", "js", "ts", "swift", "py", "java", "c", "cpp", "h":
            return "doc.text"
        case "pdf":
            return "doc.fill"
        case "jpg", "jpeg", "png", "gif", "heic", "webp", "bmp", "tiff":
            return "photo"
        case "mp4", "mov", "avi", "mkv", "wmv", "flv":
            return "video"
        case "mp3", "wav", "m4a", "flac", "aac", "ogg":
            return "music.note"
        case "zip", "tar", "gz", "rar", "7z":
            return "doc.zipper"
        case "log":
            return "list.bullet.rectangle"
        default:
            return "doc"
        }
    }

    private static let binaryExtensions: Set<String> = [
        // Images (including RAW formats)
        "jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "webp", "ico", "heic", "heif", "svg",
        "raw", "cr2", "cr3", "nef", "dng", "arw", "orf", "rw2", "pef", "srw", "raf", "3fr", "rwl", "mrw", "nrw", "srf",
        // Video
        "mp4", "mov", "avi", "mkv", "wmv", "flv", "webm", "m4v", "mpeg", "mpg", "3gp", "3g2",
        // Audio
        "mp3", "wav", "aac", "flac", "ogg", "wma", "m4a", "aiff", "alac", "opus",
        // Archives
        "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "lz", "lzma", "cab", "iso", "dmg", "pkg",
        // Documents (binary)
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "pages", "numbers", "keynote",
        // Executables and binaries
        "exe", "dll", "so", "dylib", "app", "ipa", "apk", "deb", "rpm", "msi", "bin", "dat",
        // Compiled/Object files
        "o", "obj", "class", "pyc", "pyo", "wasm",
        // Database
        "db", "sqlite", "sqlite3", "mdb", "accdb",
        // Fonts
        "ttf", "otf", "woff", "woff2", "eot",
        // 3D/Design
        "psd", "ai", "sketch", "fig", "xd", "blend", "fbx", "stl", "3ds",
        // Other binary formats
        "swf", "fla", "jar", "war", "ear"
    ]

    /// Files with no extension are treated as text; known binary extensions are not editable.
    static func isBinaryFile(_ filename: String) -> Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        if ext.isEmpty { return false }
        return binaryExtensions.contains(ext)
    }

    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "webp", "ico", "heic", "heif", "raw", "cr2", "nef", "svg"
    ]

    static let videoExtensions: Set<String> = [
        "mp4", "mov", "avi", "mkv", "wmv", "flv", "webm", "m4v", "mpeg", "mpg", "3gp", "3g2"
    ]

    static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "wav", "aiff", "aif", "flac", "alac", "ogg", "wma", "opus", "caf"
    ]

    static func isMediaFile(_ filename: String) -> Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return imageExtensions.contains(ext) || videoExtensions.contains(ext) || audioExtensions.contains(ext)
    }

    static func isAudioFile(_ filename: String) -> Bool {
        let ext = (filename as NSString).pathExtension.lowercased()
        return audioExtensions.contains(ext)
    }

    // MARK: Formatting

    static func formatFileSize(_ size: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: size)
    }

    /// Time for today's files, abbreviated relative text for everything else.
    static func formatDate(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        // If the date is today, show the time instead of relative date
        if calendar.isDate(date, inSameDayAs: now) {
            let timeFormatter = DateFormatter()
            timeFormatter.timeStyle = .short
            return timeFormatter.string(from: date)
        }

        // For other dates, use relative formatting
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }
}
