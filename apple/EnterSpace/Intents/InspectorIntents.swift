//
//  InspectorIntents.swift
//  Enter Space
//
//  Storage analysis from Shortcuts:
//  - Run Space Inspector: recursive size/count summary of a source or
//    folder (the headline numbers of the in-app Space Inspector tree).
//  - Run Doppel: duplicate finder over a source/folder, returning a
//    summary entity (group count, duplicate files, wasted bytes, top
//    offenders). Uses the same DoppelScanner engine as the in-app view,
//    including its encrypted hash cache.
//
//  Both can be long-running; they run to completion in the background
//  app process and report progress-free results (Shortcuts shows its
//  own spinner).
//

import Foundation
import AppIntents

// MARK: - Space report entity

struct SpaceReportEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "Space Report")
    static var defaultQuery = SpaceReportQuery()

    var id: String

    @Property(title: "Location")
    var location: String

    @Property(title: "Files")
    var fileCount: Int

    @Property(title: "Total Bytes")
    var totalBytes: Int

    @Property(title: "Total Size")
    var formattedSize: String

    @Property(title: "Measured At")
    var measuredAt: Date

    init(remote: String, path: String, displayName: String, fileCount: Int, totalBytes: Int64) {
        self.id = "esreport|\(remote)|\(path)|\(Date().timeIntervalSince1970)"
        self.location = path.isEmpty ? displayName : "\(displayName)/\(path)"
        self.fileCount = fileCount
        self.totalBytes = Int(totalBytes)
        self.formattedSize = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        self.measuredAt = Date()
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(location)",
            subtitle: "\(fileCount) files, \(formattedSize)",
            image: .init(systemName: "chart.pie")
        )
    }
}

/// SpaceReportEntity is an OUTPUT-ONLY entity: it is produced by
/// `RunSpaceInspectorIntent` as a return value and never appears as a
/// `@Parameter`, so there is no Shortcuts picker for it. `AppEntity` still
/// requires a `defaultQuery`; reports are transient (produced by a run,
/// consumed by the shortcut) and aren't persisted, so an empty query is the
/// correct behaviour — there is intentionally nothing to suggest or resolve.
struct SpaceReportQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [SpaceReportEntity] { [] }
    func suggestedEntities() async throws -> [SpaceReportEntity] { [] }
}

// MARK: - Flat storage entry (one path → size, for the Shortcuts dictionary)

/// One node of the Space Inspector's flat result: a path (relative to the scan
/// root) and the TOTAL bytes at that path (a folder rolls up everything inside
/// it). `RunSpaceInspectorIntent` returns an ARRAY of these — a flat list of
/// path/size pairs a shortcut can turn into a dictionary keyed by `path`.
struct StorageEntryEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "Storage Entry")
    static var defaultQuery = StorageEntryQuery()

    var id: String

    @Property(title: "Path")
    var path: String

    @Property(title: "Bytes")
    var bytes: Int

    @Property(title: "Size")
    var size: String

    init(path: String, bytes: Int64) {
        self.id = path
        self.path = path
        self.bytes = Int(bytes)
        self.size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(path)", subtitle: "\(size)",
                              image: .init(systemName: "folder"))
    }
}

struct StorageEntryQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [StorageEntryEntity] { [] }
    func suggestedEntities() async throws -> [StorageEntryEntity] { [] }
}

// MARK: - Run Space Inspector

struct RunSpaceInspectorIntent: AppIntent {
    static var title: LocalizedStringResource = "Run Space Inspector"
    static var description = IntentDescription(
        "Measures a storage source (or one folder of it) recursively and returns the total file count and size.",
        categoryName: "Analyze"
    )

    @Parameter(title: "Storage Source")
    var remote: RemoteEntity

    @Parameter(title: "Folder Path", description: "Optional folder to limit the scan, e.g. Photos/2025. Empty scans the whole source.")
    var path: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Inspect space used by \(\.$remote)") {
            \.$path
        }
    }

    /// Returns a FLAT list of path→size entries (one per file and folder in the
    /// tree, folders rolled up). A shortcut can build its own dictionary keyed by
    /// `Path` and look up any item's size, or iterate the list directly.
    func perform() async throws -> some IntentResult & ReturnsValue<[StorageEntryEntity]> & ProvidesDialog {
        try IntentPlan.require()
        try await IntentServices.fileOps.ensureReady()
        let cleanPath = OfflinePin.normalize(path ?? "")
        let tree = try await IntentServices.fileOps.flatSizeTree(remote: remote.id, path: cleanPath)
        let (count, totalBytes) = try await IntentServices.fileOps.sizeOf(remote: remote.id, path: cleanPath)
        let entries = tree.map { StorageEntryEntity(path: $0.path, bytes: $0.bytes) }
        let location = cleanPath.isEmpty ? remote.displayName : "\(remote.displayName)/\(cleanPath)"
        let formatted = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        return .result(
            value: entries,
            dialog: "\(location): \(count) files, \(formatted) across \(entries.count) paths.")
    }
}

// MARK: - Doppel summary entity

struct DoppelSummaryEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "Doppel Result")
    static var defaultQuery = DoppelSummaryQuery()

    var id: String

    @Property(title: "Scanned Location")
    var location: String

    @Property(title: "Duplicate Groups")
    var groupCount: Int

    @Property(title: "Duplicate Files")
    var duplicateFileCount: Int

    @Property(title: "Wasted Bytes")
    var wastedBytes: Int

    @Property(title: "Wasted Space")
    var formattedWasted: String

    @Property(title: "Top Groups")
    var topGroups: String

    init(remote: String, path: String, displayName: String, groups: [DoppelGroup]) {
        self.id = "esdoppel|\(remote)|\(path)|\(Date().timeIntervalSince1970)"
        self.location = path.isEmpty ? displayName : "\(displayName)/\(path)"
        self.groupCount = groups.count
        // Every member beyond the first in a group is a duplicate.
        self.duplicateFileCount = groups.reduce(0) { $0 + max(0, $1.members.count - 1) }
        let wasted = groups.reduce(Int64(0)) { $0 + $1.wastedBytes }
        self.wastedBytes = Int(wasted)
        self.formattedWasted = ByteCountFormatter.string(fromByteCount: wasted, countStyle: .file)
        self.topGroups = groups.prefix(5).map { group in
            let name = group.members.first?.name ?? group.hash
            let size = ByteCountFormatter.string(fromByteCount: group.wastedBytes, countStyle: .file)
            return "\(name) ×\(group.members.count) (\(size) wasted)"
        }.joined(separator: "\n")
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(location)",
            subtitle: "\(groupCount) duplicate groups, \(formattedWasted) wasted",
            image: .init(systemName: "doc.on.doc")
        )
    }
}

/// DoppelSummaryEntity is OUTPUT-ONLY: produced by `RunDoppelIntent` as a
/// return value, never a `@Parameter`, so there is no picker for it. The
/// `AppEntity`-required `defaultQuery` is intentionally empty — summaries are
/// transient scan results, not pickable, persisted entities.
struct DoppelSummaryQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [DoppelSummaryEntity] { [] }
    func suggestedEntities() async throws -> [DoppelSummaryEntity] { [] }
}

// MARK: - Duplicate group (one group = a list of matching paths)

/// One set of files that match each other. `RunDoppelIntent` returns an ARRAY
/// of these — a 2-D, one-level-nested structure (a list of groups, each group a
/// list of paths) a shortcut can iterate to act on the matches.
struct DoppelDuplicateGroupEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "Duplicate Group")
    static var defaultQuery = DoppelDuplicateGroupQuery()

    var id: String

    @Property(title: "Matching Paths")
    var paths: [String]

    @Property(title: "File Count")
    var fileCount: Int

    @Property(title: "Wasted Bytes")
    var wastedBytes: Int

    @Property(title: "Wasted Space")
    var wasted: String

    init(index: Int, group: DoppelGroup) {
        self.id = "esdupe|\(index)|\(group.hash)"
        self.paths = group.members.map { $0.path }
        self.fileCount = group.members.count
        self.wastedBytes = Int(group.wastedBytes)
        self.wasted = ByteCountFormatter.string(fromByteCount: group.wastedBytes, countStyle: .file)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(fileCount) matching files",
            subtitle: "\(wasted) reclaimable",
            image: .init(systemName: "doc.on.doc"))
    }
}

struct DoppelDuplicateGroupQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [DoppelDuplicateGroupEntity] { [] }
    func suggestedEntities() async throws -> [DoppelDuplicateGroupEntity] { [] }
}

// MARK: - Doppel scan mode enum

enum DoppelModeAppEnum: String, AppEnum {
    case exact
    case visual
    case audio

    static var typeDisplayRepresentation: TypeDisplayRepresentation =
        TypeDisplayRepresentation(name: "Doppel Scan Mode")

    static var caseDisplayRepresentations: [DoppelModeAppEnum: DisplayRepresentation] = [
        .exact: "Exact (byte-identical)",
        .visual: "Visual (similar images & videos)",
        .audio: "Audio (similar sound)"
    ]

    var modelMode: DoppelScanMode {
        switch self {
        case .exact: return .exact
        case .visual: return .visual
        case .audio: return .audio
        }
    }
}

// MARK: - Run Doppel

struct RunDoppelIntent: AppIntent {
    static var title: LocalizedStringResource = "Run Doppel"
    static var description = IntentDescription(
        "Scans a storage source (or one folder) for duplicate files and returns a summary of duplicate groups and wasted space. Visual/audio modes also catch re-encoded copies. Large scans can take a while.",
        categoryName: "Analyze"
    )

    @Parameter(title: "Storage Source")
    var remote: RemoteEntity

    @Parameter(title: "Folder Path", description: "Optional folder to limit the scan. Empty scans the whole source.")
    var path: String?

    @Parameter(title: "Mode", default: .exact)
    var mode: DoppelModeAppEnum

    static var parameterSummary: some ParameterSummary {
        Summary("Find duplicates on \(\.$remote)") {
            \.$path
            \.$mode
        }
    }

    /// Returns the list of duplicate GROUPS, each carrying the file paths that
    /// match one another (a list of lists). The human summary rides in the
    /// dialog.
    func perform() async throws -> some IntentResult & ReturnsValue<[DoppelDuplicateGroupEntity]> & ProvidesDialog {
        try IntentPlan.require()
        try await IntentServices.fileOps.ensureReady()
        let cleanPath = OfflinePin.normalize(path ?? "")
        try IntentLockdown.require(remote.id)
        let scanner = DoppelScanner(remote: remote.id, path: cleanPath)
        let groups = try await scanner.scanSimilar(mode: mode.modelMode) { _ in }
        let result = groups.enumerated().map {
            DoppelDuplicateGroupEntity(index: $0.offset, group: $0.element)
        }
        let location = cleanPath.isEmpty ? remote.displayName : "\(remote.displayName)/\(cleanPath)"
        let wasted = ByteCountFormatter.string(
            fromByteCount: groups.reduce(Int64(0)) { $0 + $1.wastedBytes }, countStyle: .file)
        let dialog: IntentDialog = groups.isEmpty
            ? "No duplicates found in \(location)."
            : "Found \(groups.count) duplicate group\(groups.count == 1 ? "" : "s") in \(location) — \(wasted) reclaimable."
        return .result(value: result, dialog: dialog)
    }
}
