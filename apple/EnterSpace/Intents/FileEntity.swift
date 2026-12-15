//
//  FileEntity.swift
//  Enter Space
//
//  App Intents entity for files Enter Space has indexed, plus the
//  OpenFile / SearchFiles intents.
//
//  FileEntity conforms to IndexedEntity so entities are donated into
//  Spotlight's semantic index alongside the CSSearchableItems built by
//  SpotlightIndexManager (which calls associateAppEntity on every item).
//  The entity id IS the searchable item's uniqueIdentifier
//  ("esfile|<remote>|<path>"), keeping the two worlds 1:1.
//

import Foundation
import AppIntents
import CoreSpotlight
import UniformTypeIdentifiers

// MARK: - Entity

struct FileEntity: AppEntity, IndexedEntity {

    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "File")
    static var defaultQuery = FileEntityQuery()

    /// "esfile|<remote>|<relative path>" — same as the Spotlight item id.
    var id: String

    @Property(title: "Name")
    var name: String

    @Property(title: "Storage")
    var remoteDisplayName: String

    @Property(title: "Folder")
    var folder: String

    @Property(title: "Size (bytes)")
    var size: Int

    /// rclone remote name (stable identity, may carry a device prefix).
    var remote: String
    /// rclone-relative path, no leading slash.
    var path: String
    var modificationDate: Date?
    /// True when the file's *content* is in the Spotlight index (i.e. the
    /// file is locally available and an extractor understood it).
    var isLocallyIndexed: Bool

    init(
        id: String,
        name: String,
        remote: String,
        remoteDisplayName: String,
        path: String,
        size: Int64,
        modificationDate: Date?,
        isLocallyIndexed: Bool
    ) {
        self.id = id
        self.remote = remote
        self.path = path
        self.modificationDate = modificationDate
        self.isLocallyIndexed = isLocallyIndexed
        self.name = name
        self.remoteDisplayName = remoteDisplayName
        self.folder = (path as NSString).deletingLastPathComponent
        self.size = Int(size)
    }

    var displayRepresentation: DisplayRepresentation {
        let location = folder.isEmpty ? remoteDisplayName : "\(remoteDisplayName)/\(folder)"
        return DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(location)",
            image: .init(systemName: Self.symbolName(forFileName: name))
        )
    }

    /// Extra Spotlight attributes donated with the entity.
    var attributeSet: CSSearchableItemAttributeSet {
        let contentType = UTType(filenameExtension: (name as NSString).pathExtension.lowercased()) ?? .data
        let attributes = CSSearchableItemAttributeSet(contentType: contentType)
        attributes.displayName = name
        attributes.title = name
        attributes.contentDescription = folder.isEmpty ? remoteDisplayName : "\(remoteDisplayName)/\(folder)"
        attributes.fileSize = NSNumber(value: size)
        attributes.contentModificationDate = modificationDate
        attributes.keywords = [remoteDisplayName, "Enter Space"]
        return attributes
    }

    static func symbolName(forFileName name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "pdf": return "doc.richtext"
        case "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp": return "photo"
        case "mp4", "mov", "mkv", "avi", "webm", "m4v": return "film"
        case "mp3", "m4a", "flac", "wav", "aac", "ogg": return "music.note"
        case "zip", "rar", "7z", "tar", "gz", "bz2", "xz": return "doc.zipper"
        case "md", "markdown", "txt", "rtf": return "doc.text"
        case "swift", "js", "ts", "py", "rb", "go", "rs", "c", "cpp", "h", "java", "kt", "sh": return "chevron.left.forwardslash.chevron.right"
        default: return "doc"
        }
    }

    #if canImport(CoreSpotlight)
    /// Build the entity that matches a Spotlight catalog entry.
    static func from(_ entry: SpotlightIndexManager.CatalogEntry, sources: [SpotlightSource]) -> FileEntity {
        let display = sources.first(where: { $0.name == entry.remote })?.displayName
            ?? DeviceIdentifier.shared.removePrefix(from: entry.remote) ?? entry.remote
        return FileEntity(
            id: SpotlightIndexManager.identifier(remote: entry.remote, path: entry.path),
            name: Base64FileNameHelper.displayName(for: entry.name, isDir: false),
            remote: entry.remote,
            remoteDisplayName: display,
            path: entry.path,
            size: entry.size,
            modificationDate: entry.modTime > 0 ? Date(timeIntervalSince1970: entry.modTime) : nil,
            isLocallyIndexed: entry.contentIndexed
        )
    }
    #endif
}

// MARK: - Query

struct FileEntityQuery: EntityQuery, EntityStringQuery {

    func entities(for identifiers: [String]) async throws -> [FileEntity] {
        await IntentServices.warmSourcesForQuery()
        let sources = SpotlightIndexManager.discoverSources()
        return identifiers.compactMap { id in
            guard let entry = SpotlightIndexManager.shared.catalogEntry(forIdentifier: id),
                  !IntentLockdown.isLocked(entry.remote) else { return nil }
            return FileEntity.from(entry, sources: sources)
        }
    }

    func entities(matching string: String) async throws -> [FileEntity] {
        await IntentServices.warmSourcesForQuery()
        let sources = SpotlightIndexManager.discoverSources()
        let needle = string.lowercased()
        return SpotlightIndexManager.shared.catalogEntries()
            .filter { !IntentLockdown.isLocked($0.remote) }
            .filter { Base64FileNameHelper.displayName(for: $0.name, isDir: false).lowercased().contains(needle) }
            .prefix(30)
            .map { FileEntity.from($0, sources: sources) }
    }

    func suggestedEntities() async throws -> [FileEntity] {
        await IntentServices.warmSourcesForQuery()
        let sources = SpotlightIndexManager.discoverSources()
        return SpotlightIndexManager.shared.catalogEntries()
            .filter { !IntentLockdown.isLocked($0.remote) }
            .sorted { $0.modTime > $1.modTime }
            .prefix(10)
            .map { FileEntity.from($0, sources: sources) }
    }
}

// MARK: - OpenFile intent

struct OpenFileIntent: AppIntent {
    static var title: LocalizedStringResource = "Open File"
    static var description = IntentDescription(
        "Opens a file from your storage sources in Enter Space.",
        categoryName: "Files"
    )
    static var openAppWhenRun: Bool = true

    @Parameter(title: "File")
    var file: FileEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$file)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        SpotlightIndexManager.navigate(toRemote: file.remote, path: file.path)
        return .result(dialog: "Opening \(file.name)")
    }
}

// MARK: - SearchFiles intent

struct SearchFilesIntent: AppIntent {
    static var title: LocalizedStringResource = "Search Files"
    static var description = IntentDescription(
        "Searches your indexed files by name — and by content for files that are available on this device.",
        categoryName: "Files"
    )

    @Parameter(title: "Search For")
    var query: String

    static var parameterSummary: some ParameterSummary {
        Summary("Search files for \(\.$query)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<[FileEntity]> & ProvidesDialog {
        let sources = SpotlightIndexManager.discoverSources()
        let needle = query.lowercased()

        // 1. Name matches from the indexing catalog.
        var matchedIDs: [String] = SpotlightIndexManager.shared.catalogEntries()
            .filter { Base64FileNameHelper.displayName(for: $0.name, isDir: false).lowercased().contains(needle) }
            .sorted { $0.modTime > $1.modTime }
            .prefix(25)
            .map { SpotlightIndexManager.identifier(remote: $0.remote, path: $0.path) }

        // 2. Content matches from the Spotlight index (locally indexed files).
        for id in await Self.contentSearch(query: query, limit: 25) where !matchedIDs.contains(id) {
            matchedIDs.append(id)
        }

        let entities: [FileEntity] = matchedIDs.prefix(25).compactMap { id in
            guard let entry = SpotlightIndexManager.shared.catalogEntry(forIdentifier: id),
                  !IntentLockdown.isLocked(entry.remote) else { return nil }
            return FileEntity.from(entry, sources: sources)
        }

        let dialog: IntentDialog = entities.isEmpty
            ? "No files matching “\(query)”."
            : "Found \(entities.count) file\(entities.count == 1 ? "" : "s") matching “\(query)”."
        return .result(value: entities, dialog: dialog)
    }

    /// Query Core Spotlight for items whose indexed text content (or display
    /// name) matches. Only returns Enter Space's own items.
    static func contentSearch(query: String, limit: Int) async -> [String] {
        let escaped = query
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        guard !escaped.isEmpty else { return [] }

        let queryString = "(displayName == \"*\(escaped)*\"cd) || (textContent == \"\(escaped)*\"cd)"
        let context = CSSearchQueryContext()
        context.fetchAttributes = ["displayName"]

        return await withCheckedContinuation { continuation in
            var ids: [String] = []
            let searchQuery = CSSearchQuery(queryString: queryString, queryContext: context)
            searchQuery.foundItemsHandler = { items in
                ids.append(contentsOf: items.map(\.uniqueIdentifier))
            }
            searchQuery.completionHandler = { _ in
                let filtered = ids.filter { SpotlightIndexManager.parseIdentifier($0) != nil }
                continuation.resume(returning: Array(filtered.prefix(limit)))
            }
            searchQuery.start()
        }
    }
}
