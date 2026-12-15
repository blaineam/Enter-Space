//
//  TimePortalModels.swift
//  Enter Space
//
//  Data models for Time Portal versioning feature
//

import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Fs strings

/// `BackupFs` semantics, reachable from every target.
///
/// WHY THIS SHIM EXISTS
/// --------------------
/// `BackupFs` lives in `BackupManifest.swift`, which is a member of the app
/// target only — the File Provider and FPUI extensions compile a hand-picked
/// subset of `EnterSpaceShared/`, and this file is in that subset while the
/// backup-catalog files are not. Time Portal is presented from inside those
/// extensions (`FPUITimePortalWrapper`), so its destination handling has to
/// exist there too.
///
/// In the app this forwards to `BackupFs` so there is exactly one
/// implementation where it matters. In an extension it mirrors it. Keep the two
/// branches byte-identical in behaviour; the mirror exists for reachability,
/// not for different semantics.
nonisolated enum TimePortalFs {

    /// `"remote:path"` for a remote, the path itself for local.
    static func make(remote: String?, path: String) -> String {
        #if FILE_PROVIDER_EXTENSION
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let remote, !remote.isEmpty else {
            return path.hasPrefix("/") ? "/" + trimmed : trimmed
        }
        return "\(remote):\(trimmed)"
        #else
        return BackupFs.make(remote: remote, path: path)
        #endif
    }

    /// Split back into `(remote, path)`; `remote` is nil for local paths.
    static func split(_ fs: String) -> (remote: String?, path: String) {
        #if FILE_PROVIDER_EXTENSION
        if fs.hasPrefix("/") { return (nil, fs) }
        guard let colon = fs.firstIndex(of: ":") else { return (nil, fs) }
        return (String(fs[fs.startIndex..<colon]), String(fs[fs.index(after: colon)...]))
        #else
        return BackupFs.split(fs)
        #endif
    }

    /// Append a tree-relative path to an fs string.
    static func appending(_ fs: String, _ relative: String) -> String {
        #if FILE_PROVIDER_EXTENSION
        let rel = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if rel.isEmpty { return fs }
        let base = fs.hasSuffix("/") ? String(fs.dropLast()) : fs
        if base.hasSuffix(":") { return base + rel }
        return "\(base)/\(rel)"
        #else
        return BackupFs.appending(fs, relative)
        #endif
    }

    static func isLocal(_ fs: String) -> Bool { split(fs).remote == nil }
}

// MARK: - Point-in-Time State (target-independent mirror)

/// What happened to a file between the instant the user chose and now.
///
/// Mirrors `ResolvedItem.State` so the view models, the rows, and the tests can
/// speak about reconstruction state in targets that don't compile the resolver.
/// The mapping lives next to the resolver call, in app-target code.
nonisolated enum PointInTimeState: String, Hashable, Codable {
    case unchangedSince
    case modifiedSince
    case deletedSince
    case prunedUnavailable
    case unknown
}

/// Mirrors `ResolvedItem.Confidence`. Surfaced in the UI on purpose: an
/// inference presented as a fact is what made this screen untrustworthy.
nonisolated enum PointInTimeConfidence: String, Hashable, Codable {
    case authoritative
    case inferred
    case uncertain
}

// MARK: - Time Portal Destination

/// Where a Time Portal session is pointed, expressed so that a LOCAL
/// destination (an external drive, a folder on this Mac) is as first-class as
/// an rclone remote.
///
/// WHY THIS EXISTS
/// ---------------
/// Time Portal used to be keyed on a bare `remoteName: String` from the sheet
/// initialiser all the way down to the rclone call. A backup whose destination
/// was a USB stick — or any other local path — had no remote name to put there,
/// so `VersionDiscoveryService.discoverSnapshotsFromSync` bailed out with
/// "Local backups not yet supported", `fullScan`'s relevance filter
/// (`destinationRemote == remote`) never matched, and the screen came up empty
/// with no explanation. That is one whole half of "Time Portal claims it
/// doesn't have anything even with a backup dir set": there was literally no
/// code path for the destination the user had chosen.
///
/// `BackupFs` already encodes both shapes in a single string; this wraps it
/// with the `(remote, path)` split that the views and the rclone bindings
/// actually need, and keeps `legacyRemoteName` around so the five-plus call
/// sites that still hand us a bare remote name keep working untouched.
nonisolated struct TimePortalDestination: Hashable, Codable {

    /// nil means the destination lives on the local filesystem.
    let remote: String?
    /// Path within the remote (no leading/trailing slash), or the absolute
    /// local path.
    let path: String

    init(remote: String?, path: String) {
        let cleanRemote = (remote?.isEmpty == false) ? remote : nil
        self.remote = cleanRemote
        self.path = Self.normalize(path, isLocal: cleanRemote == nil)
    }

    /// Build from a `BackupFs` string — `"b2:Backup/Home"` or `"/Volumes/Archive"`.
    init(fs: String) {
        let split = TimePortalFs.split(fs)
        self.init(remote: split.remote, path: split.path)
    }

    /// COMPATIBILITY: the shape every pre-existing caller uses. An empty remote
    /// name means "no remote", which is exactly the local case the old code
    /// could not express.
    init(remoteName: String, currentPath: String) {
        self.init(remote: remoteName.isEmpty ? nil : remoteName, path: currentPath)
    }

    /// rclone fs string for this destination.
    var fs: String { TimePortalFs.make(remote: remote, path: path) }

    var isLocal: Bool { remote == nil }

    /// The bare remote name the older APIs still take. Empty for local — the
    /// callers that receive it must check `isLocal` first, never treat "" as a
    /// usable remote.
    var legacyRemoteName: String { remote ?? "" }

    /// Human-readable form for headers and banners.
    var displayName: String { isLocal ? path : "\(remote ?? ""):\(path)" }

    /// Fully-qualified fs for a path below this destination.
    func appending(_ relative: String) -> String {
        TimePortalFs.appending(fs, relative)
    }

    /// A destination rooted at a subdirectory of this one.
    func child(_ relative: String) -> TimePortalDestination {
        TimePortalDestination(fs: appending(relative))
    }

    /// Canonicalise so the fs-based and remoteName-based initialisers land on
    /// the same value — the compatibility overload has to be observationally
    /// identical or the two entry points drift apart silently.
    private static func normalize(_ path: String, isLocal: Bool) -> String {
        var result = Substring(path)
        while result.hasSuffix("/") && result.count > 1 { result = result.dropLast() }
        if !isLocal {
            while result.hasPrefix("/") { result = result.dropFirst() }
        }
        if isLocal && result == "/" { return "/" }
        return String(result)
    }
}

// MARK: - File Version

/// Represents a single version of a file from a backup snapshot
nonisolated struct FileVersion: Identifiable, Codable, Hashable {
    let id: UUID
    let originalPath: String      // "Documents/report.pdf" - path relative to remote root
    let backupPath: String        // ".backups/2024-01-15/Documents/report.pdf" - full backup path
    let timestamp: Date           // When this version was backed up
    let size: Int64               // File size in bytes
    let source: BackupSource      // Which backup system created this version

    /// Tree-relative path exactly as the catalog recorded it
    /// (`CatalogVersion.path`). When this is present the restore path is a
    /// LOOKUP, not a guess — see `computeRestorePath()`.
    let catalogRelativePath: String?

    /// Fully-qualified rclone fs of this version's bytes
    /// (`CatalogVersion.contentFs`), ready to hand to a copy. nil when the
    /// version did not come from a catalog row, in which case the caller
    /// derives it from `backupPath` plus the destination remote.
    let contentFs: String?

    /// Backend hash of the version's bytes when one was available, for
    /// post-restore verification. nil is normal (crypt remotes have none).
    let hash: String?
    let hashKind: String?

    init(
        id: UUID = UUID(),
        originalPath: String,
        backupPath: String,
        timestamp: Date,
        size: Int64,
        source: BackupSource,
        catalogRelativePath: String? = nil,
        contentFs: String? = nil,
        hash: String? = nil,
        hashKind: String? = nil
    ) {
        self.id = id
        self.originalPath = originalPath
        self.backupPath = backupPath
        self.timestamp = timestamp
        self.size = size
        self.source = source
        self.catalogRelativePath = catalogRelativePath
        self.contentFs = contentFs
        self.hash = hash
        self.hashKind = hashKind
    }

    /// Where the bytes are, fully qualified. Prefers the catalog's precomputed
    /// `contentFs`; otherwise joins `backupPath` onto the destination we were
    /// browsing.
    ///
    /// For a REMOTE destination `backupPath` is relative to the remote root, so
    /// the join is `remote:backupPath`. For a LOCAL destination the discovery
    /// side records absolute snapshot paths, so `backupPath` is already the
    /// whole answer and `TimePortalFs.make(remote: nil, …)` passes it through.
    func sourceFs(destination: TimePortalDestination) -> String {
        if let contentFs, !contentFs.isEmpty { return contentFs }
        return TimePortalFs.make(remote: destination.remote, path: backupPath)
    }

    /// Filename component of the path
    var fileName: String {
        (originalPath as NSString).lastPathComponent
    }

    /// Parent directory path
    var parentPath: String {
        (originalPath as NSString).deletingLastPathComponent
    }

    /// Formatted size string
    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    /// Formatted timestamp
    var formattedTimestamp: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: timestamp)
    }

    /// Relative time description (e.g., "2 hours ago")
    var relativeTimestamp: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: timestamp, relativeTo: Date())
    }

    // MARK: - Restore Path Computation

    /// For scheduled syncs, compute the path where the file should be restored
    /// Returns the restore path and remote (nil for local filesystem)
    ///
    /// CATALOG FIRST, HEURISTIC SECOND.
    /// `BackupCatalog` records the tree-relative path of every entry at insert
    /// time (`CatalogVersion.path`, carried here as `catalogRelativePath`), so
    /// when a version came from a catalog row we KNOW the relative path and no
    /// path archaeology is needed. `extractRelativePath` below is the
    /// pre-catalog reconstruction and is now a FALLBACK ONLY — used when the
    /// catalog is unavailable (fresh machine, App Group missing, sync that
    /// predates the catalog) or has no row for this version. Its comments
    /// document two real misfires; they stay because that path still runs.
    func computeRestorePath() -> (path: String, remote: String?)? {
        guard let restoreInfo = source.scheduledSyncRestoreInfo else {
            // Not a scheduled sync - use originalPath with same remote
            return nil
        }

        // Authoritative when present; pattern-matching when not.
        let relativePath: String
        if let catalogRelativePath, !catalogRelativePath.isEmpty {
            relativePath = Self.trimmingSlashes(catalogRelativePath)
        } else {
            // backupPath structure: <backupDir>/<timestamp>/<relativePath>
            // We need to find the timestamp directory and get everything after it
            relativePath = extractRelativePath(from: backupPath)
        }

        // Combine with restore base path
        var fullRestorePath = restoreInfo.basePath
        if !fullRestorePath.hasSuffix("/") && !relativePath.isEmpty {
            fullRestorePath += "/"
        }
        fullRestorePath += relativePath

        return (fullRestorePath, restoreInfo.remote)
    }

    /// Tree-relative path of this version, catalog-first. Used to build restore
    /// destinations under a user-chosen root without going through the
    /// scheduled-sync restore base at all.
    var treeRelativePath: String {
        if let catalogRelativePath, !catalogRelativePath.isEmpty {
            return Self.trimmingSlashes(catalogRelativePath)
        }
        return extractRelativePath(from: backupPath)
    }

    /// Extract the relative path from a backup path by stripping the snapshot's own prefix.
    ///
    /// FALLBACK ONLY as of the catalog. `computeRestorePath()` prefers
    /// `catalogRelativePath` (`CatalogVersion.path`), which is recorded by the
    /// run itself and needs no inference. Everything below is still reached when
    /// there is no catalog row, so the incident history it encodes is still
    /// load-bearing — do not delete it.
    ///
    /// A scheduled-sync snapshot always records where it lives
    /// (`backupRelativeToDestination`), so strip THAT rather than hunting the path for
    /// something date-shaped. Two reasons the hunt isn't good enough:
    ///
    ///   - The "(Current)" snapshot — the live destination itself — has no dated
    ///     component at all. The date scan found nothing, fell through to the
    ///     filename-only fallback, and restoring `Documents/report.pdf` would have
    ///     written `report.pdf` to the ROOT of the source. Two same-named files in
    ///     different folders would have collided on top of that.
    ///   - A destination path that merely contains a date-shaped segment
    ///     (`Backups/2026-01-01-migration/…`) matched the scan and truncated the
    ///     relative path in the middle.
    ///
    /// After the known prefix is gone, a leading dated component is still dropped —
    /// that's the `<backup base>/<timestamp>/…` layout of a real versioned snapshot.
    /// `.remoteVersioning` sources carry no base path, so they keep the original scan.
    private func extractRelativePath(from backupPath: String) -> String {
        let path = Self.trimmingSlashes(backupPath)

        if case .scheduledSync(_, _, _, _, let backupBase) = source {
            let base = Self.trimmingSlashes(backupBase)
            if base.isEmpty {
                // Destination is the remote root — the whole path is already relative.
                return Self.strippingLeadingTimestamp(path)
            }
            if path == base { return "" }
            if path.hasPrefix(base + "/") {
                let remainder = String(path.dropFirst(base.count + 1))
                return Self.strippingLeadingTimestamp(remainder)
            }
        }

        return Self.scanningForTimestamp(path)
    }

    /// Drop the first path component when it's a snapshot timestamp
    /// (`2026-01-15`, `2026-01-15_14-30-00`, …). Anything else is real content.
    private static func strippingLeadingTimestamp(_ relativePath: String) -> String {
        let components = relativePath.split(separator: "/")
        guard let first = components.first, isTimestampComponent(String(first)) else {
            return relativePath
        }
        return components.dropFirst().joined(separator: "/")
    }

    /// Legacy behaviour: find the first date-shaped component anywhere in the path and
    /// take everything after it. Only reached when we have no recorded prefix to strip
    /// (remote-versioning snapshots), or the prefix didn't match.
    private static func scanningForTimestamp(_ backupPath: String) -> String {
        let components = backupPath.split(separator: "/")
        for (index, component) in components.enumerated() where isTimestampComponent(String(component)) {
            return components.dropFirst(index + 1).joined(separator: "/")
        }
        // Fallback: if no timestamp found, return the filename
        return (backupPath as NSString).lastPathComponent
    }

    private static func isTimestampComponent(_ component: String) -> Bool {
        guard let regex = timestampRegex else { return false }
        let range = NSRange(component.startIndex..., in: component)
        return regex.firstMatch(in: component, options: [], range: range) != nil
    }

    /// Matches common snapshot dir names like `2024-01-15` or `2024-01-15_14-30-00`.
    private static let timestampRegex = try? NSRegularExpression(pattern: "^\\d{4}-\\d{2}-\\d{2}", options: [])

    private static func trimmingSlashes(_ path: String) -> String {
        var result = Substring(path)
        while result.hasPrefix("/") { result = result.dropFirst() }
        while result.hasSuffix("/") { result = result.dropLast() }
        return String(result)
    }

    /// Display-friendly restore location description
    var restoreLocationDescription: String {
        if let restorePath = computeRestorePath() {
            if let remote = restorePath.remote {
                return "\(remote):\(restorePath.path)"
            } else {
                return restorePath.path
            }
        } else {
            return originalPath
        }
    }
}

// MARK: - Backup Source

/// Identifies the source of a backup (scheduled sync or remote versioning)
nonisolated enum BackupSource: Codable, Hashable {
    /// Backup from a scheduled sync task
    /// - Parameters:
    ///   - syncId: The sync's unique identifier
    ///   - syncName: Display name of the sync
    ///   - restoreBasePath: The base path where files should be restored (source path for one-way syncs,
    ///                      or the appropriate path1/path2 for bisync based on which backup-dir)
    ///   - restoreRemote: The remote for the restore path (nil for local filesystem)
    ///   - backupRelativeToDestination: The backup-dir path relative to the sync's destination
    case scheduledSync(
        syncId: UUID,
        syncName: String,
        restoreBasePath: String,
        restoreRemote: String?,
        backupRelativeToDestination: String
    )
    case remoteVersioning(remoteName: String)

    /// Display name for the source
    var displayName: String {
        switch self {
        case .scheduledSync(_, let syncName, _, _, _):
            return syncName
        case .remoteVersioning(let remoteName):
            return "\(remoteName) Versioning"
        }
    }

    /// Icon for the source
    var iconName: String {
        switch self {
        case .scheduledSync:
            return "clock.arrow.circlepath"
        case .remoteVersioning:
            return "externaldrive.badge.timemachine"
        }
    }

    /// For scheduled syncs, get the restore location info
    var scheduledSyncRestoreInfo: (basePath: String, remote: String?)? {
        switch self {
        case .scheduledSync(_, _, let restoreBasePath, let restoreRemote, _):
            return (restoreBasePath, restoreRemote)
        case .remoteVersioning:
            return nil
        }
    }
}

// MARK: - Snapshot Timestamp Parsing

/// Parses a dated backup-dir name (`2026-01-15_14-30-00`, `20260115T143000`, …)
/// back into a `Date`.
///
/// Shared rather than duplicated because the local-destination discovery path
/// added by the fs rework needs exactly the same set of formats the remote
/// path already accepted; two copies would drift and a snapshot would show up
/// on one destination kind but not the other.
nonisolated enum SnapshotTimestampParser {

    /// Every format `VersioningDateFormatPreset` can produce, ordered
    /// most-specific first so a partial match can't win over a full one.
    static let formats: [String] = [
        "yyyy-MM-dd'T'HH-mm-ss",
        "yyyy-MM-dd'T'HH:mm:ss",
        "yyyy-MM-dd_HH-mm-ss",
        "yyyyMMdd'T'HHmmss",
        "yyyyMMddHHmmss",
        "MM-dd-yyyy_HH-mm-ss",
        "dd-MM-yyyy_HH-mm-ss",
        "yyyy-MM-dd",
        "yyyyMMdd",
        "MM-dd-yyyy",
        "dd-MM-yyyy",
        "M-d-yy",
        "d-M-yy",
        "MMM d, yyyy",
        "d MMM yyyy",
    ]

    /// Try `preferred` (the sync's configured format) first, then everything
    /// else, then regex extraction of an embedded timestamp.
    static func parse(_ name: String, preferredFormat: String? = nil) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")

        var ordered = formats
        if let preferredFormat, !preferredFormat.isEmpty {
            ordered.removeAll { $0 == preferredFormat }
            ordered.insert(preferredFormat, at: 0)
        }

        for format in ordered {
            formatter.dateFormat = format
            if let date = formatter.date(from: name) { return date }
        }

        let embedded: [(pattern: String, format: String)] = [
            (#"(\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2})"#, "yyyy-MM-dd'T'HH-mm-ss"),
            (#"(\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2})"#, "yyyy-MM-dd_HH-mm-ss"),
            (#"(\d{8}T\d{6})"#, "yyyyMMdd'T'HHmmss"),
            (#"(\d{14})"#, "yyyyMMddHHmmss"),
            (#"(\d{4}-\d{2}-\d{2})"#, "yyyy-MM-dd"),
            (#"(\d{8})"#, "yyyyMMdd"),
        ]

        for (pattern, format) in embedded {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
                  let range = Range(match.range(at: 1), in: name) else { continue }
            formatter.dateFormat = format
            if let date = formatter.date(from: String(name[range])) { return date }
        }

        return nil
    }
}

// MARK: - Backup Snapshot

/// Represents a single backup point in time (a directory containing backed up files)
nonisolated struct BackupSnapshot: Identifiable, Codable, Hashable {
    let id: UUID
    let path: String              // Full backup directory path (e.g., ".backups/2024-01-15_14-30-00")
    let timestamp: Date           // Parsed from directory name
    let source: BackupSource      // Which backup system created this
    var fileCount: Int?           // Number of files in this snapshot (if known)
    var totalSize: Int64?         // Total size of files (if known)

    init(
        id: UUID = UUID(),
        path: String,
        timestamp: Date,
        source: BackupSource,
        fileCount: Int? = nil,
        totalSize: Int64? = nil
    ) {
        self.id = id
        self.path = path
        self.timestamp = timestamp
        self.source = source
        self.fileCount = fileCount
        self.totalSize = totalSize
    }

    /// Directory name component
    var directoryName: String {
        (path as NSString).lastPathComponent
    }

    /// Formatted timestamp
    var formattedTimestamp: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: timestamp)
    }

    /// Relative time description
    var relativeTimestamp: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: timestamp, relativeTo: Date())
    }

    /// Formatted size string
    var formattedSize: String? {
        guard let size = totalSize else { return nil }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

// MARK: - Filesystem Integration Mode

/// How an individual remote surfaces as a filesystem on the host.
///
/// `fpe` (the default) is the standard File Provider Extension path that works on
/// every platform. `fskit` mounts the remote as a native POSIX volume backed
/// directly by rclone's in-process VFS through the `EnterSpaceFSKit` extension
/// (macOS only) — no NetFS layer. `both` exposes the remote through both paths
/// simultaneously. Persisted per-remote via `RemoteFilesystemIntegrationConfig`;
/// when no config exists for a remote, callers treat it as `.fpe`.
public enum FilesystemIntegrationMode: String, CaseIterable, Identifiable, Codable, Hashable {
    case fpe   = "fpe"     // File Provider Extension only (default, all platforms)
    case fskit = "fskit"   // Native FSKit POSIX volume only (macOS)
    case both  = "both"    // FPE and FSKit simultaneously

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fpe:   return "File Provider"
        case .fskit: return "FSKit (POSIX)"
        case .both:  return "Both"
        }
    }

    /// Whether this mode should expose the remote through the File Provider domain.
    public var usesFileProvider: Bool { self == .fpe || self == .both }

    /// Whether this mode should mount the remote as a native FSKit volume.
    public var usesFSKit: Bool { self == .fskit || self == .both }
}

/// Per-remote selection of how the remote surfaces as a filesystem
/// (File Provider, native FSKit volume, or both). Keyed by rclone remote name,
/// mirroring `RemoteVersioningConfig`. Absent config ⇒ `.fpe`.
public struct RemoteFilesystemIntegrationConfig: Identifiable, Codable, Hashable {
    public let id: UUID
    public var remoteName: String
    public var mode: FilesystemIntegrationMode

    public init(
        id: UUID = UUID(),
        remoteName: String,
        mode: FilesystemIntegrationMode = .fpe
    ) {
        self.id = id
        self.remoteName = remoteName
        self.mode = mode
    }
}

// MARK: - Remote Versioning Config

/// Configuration for per-remote file versioning
public struct RemoteVersioningConfig: Identifiable, Codable, Hashable {
    public let id: UUID
    public var remoteName: String
    public var enabled: Bool
    public var backupDirPattern: String  // Pattern for backup dirs (e.g., ".<folder>-versioning")
    public var dateFormat: String        // Date format for backup subdirs
    public var sizeLimit: String?        // Max total backup size (e.g., "10G")
    public var retentionDays: Int?       // Optional: auto-delete backups older than this

    public init(
        id: UUID = UUID(),
        remoteName: String,
        enabled: Bool = false,
        backupDirPattern: String = ".<folder>-versioning",
        dateFormat: String = "yyyy-MM-dd_HH-mm-ss",
        sizeLimit: String? = nil,
        retentionDays: Int? = nil
    ) {
        self.id = id
        self.remoteName = remoteName
        self.enabled = enabled
        self.backupDirPattern = backupDirPattern
        self.dateFormat = dateFormat
        self.sizeLimit = sizeLimit
        self.retentionDays = retentionDays
    }

    /// Generate the backup directory name for a given folder
    public nonisolated func backupDirName(for folderName: String) -> String {
        return backupDirPattern.replacingOccurrences(of: "<folder>", with: folderName)
    }

    /// Generate full backup path with timestamp
    public func fullBackupPath(for folderName: String, at date: Date = Date()) -> String {
        let dirName = backupDirName(for: folderName)
        let formatter = DateFormatter()
        formatter.dateFormat = dateFormat
        let timestamp = formatter.string(from: date)
        return "\(folderName)/\(dirName)/\(timestamp)"
    }

    /// Parse size limit to bytes
    public var sizeLimitBytes: Int64? {
        guard let limit = sizeLimit else { return nil }
        return parseSizeToBytes(limit)
    }

    /// Parse a size string like "10G" or "500M" into bytes
    private func parseSizeToBytes(_ sizeString: String) -> Int64? {
        let pattern = "^([0-9]+(\\.[0-9]+)?)([BKMGTP])$"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: sizeString, options: [], range: NSRange(sizeString.startIndex..., in: sizeString)),
              match.numberOfRanges == 4 else {
            return nil
        }

        guard let valueRange = Range(match.range(at: 1), in: sizeString),
              let unitRange = Range(match.range(at: 3), in: sizeString),
              let value = Double(sizeString[valueRange]) else {
            return nil
        }

        let unit = sizeString[unitRange]
        let multiplier: Int64
        switch unit {
        case "B": multiplier = 1
        case "K": multiplier = 1024
        case "M": multiplier = 1024 * 1024
        case "G": multiplier = 1024 * 1024 * 1024
        case "T": multiplier = 1024 * 1024 * 1024 * 1024
        case "P": multiplier = 1024 * 1024 * 1024 * 1024 * 1024
        default: return nil
        }

        return Int64(value * Double(multiplier))
    }
}

// MARK: - Virtual Folder Item

/// Represents an item in a virtual folder view (browse as of date X)
nonisolated struct VirtualFolderItem: Identifiable, Hashable {
    let id: UUID
    let name: String
    let path: String
    let isDirectory: Bool
    let size: Int64
    let modTime: Date
    let status: ItemStatus
    let currentVersion: FileVersion?  // Current live version (if exists)
    let backupVersion: FileVersion?   // Backup version being viewed (if exists)

    /// Reconstruction state from `PointInTimeResolver`, when this row came from
    /// a point-in-time listing rather than the legacy live-vs-snapshot diff.
    /// nil means "legacy row, `status` is all we know".
    let resolvedState: PointInTimeState?
    /// How much the resolver trusts `resolvedState`. Shown, never hidden — a
    /// guess presented as a fact is what made this screen untrustworthy.
    let confidence: PointInTimeConfidence?
    /// Fully-qualified fs of the bytes for this row, from the catalog.
    let contentFs: String?

    enum ItemStatus: String, Codable {
        case current      // File exists now and in backup (same)
        case modified     // File exists in both but different
        case deleted      // File was deleted (only in backup)
        case new          // File is new (not in backup)
        /// Existed at the chosen instant, but retention has removed the bytes.
        /// Listed deliberately: "we had this and it's gone" is a different and
        /// far more useful answer than showing nothing.
        case unavailable
    }

    init(
        id: UUID = UUID(),
        name: String,
        path: String,
        isDirectory: Bool,
        size: Int64,
        modTime: Date,
        status: ItemStatus,
        currentVersion: FileVersion? = nil,
        backupVersion: FileVersion? = nil,
        resolvedState: PointInTimeState? = nil,
        confidence: PointInTimeConfidence? = nil,
        contentFs: String? = nil
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.modTime = modTime
        self.status = status
        self.currentVersion = currentVersion
        self.backupVersion = backupVersion
        self.resolvedState = resolvedState
        self.confidence = confidence
        self.contentFs = contentFs
    }

    /// Whether restoring this row can actually move bytes.
    var isRecoverable: Bool {
        if status == .unavailable { return false }
        if backupVersion != nil { return true }
        return isDirectory && (status == .modified || status == .deleted)
    }

    /// Color for the status indicator
    var statusColor: String {
        switch status {
        case .current: return "secondary"
        case .modified: return "orange"
        case .deleted: return "red"
        case .new: return "green"
        case .unavailable: return "red"
        }
    }

    /// Icon for the status
    var statusIcon: String {
        switch status {
        case .current: return "checkmark.circle"
        case .modified: return "pencil.circle"
        case .deleted: return "trash.circle"
        case .new: return "plus.circle"
        case .unavailable: return "exclamationmark.triangle"
        }
    }

    /// Description of the status. Phrased "…since" for point-in-time rows
    /// because the user picked an instant: the interesting fact is what has
    /// happened to the file BETWEEN then and now.
    var statusDescription: String {
        if let resolvedState {
            switch resolvedState {
            case .unchangedSince: return String(localized: "Unchanged")
            case .modifiedSince: return String(localized: "Modified since")
            case .deletedSince: return String(localized: "Deleted since")
            case .prunedUnavailable: return String(localized: "Pruned — bytes gone")
            case .unknown: return String(localized: "Unknown")
            }
        }
        switch status {
        case .current: return String(localized: "Unchanged")
        case .modified: return String(localized: "Modified")
        case .deleted: return String(localized: "Deleted")
        case .new: return String(localized: "New")
        case .unavailable: return String(localized: "Unavailable")
        }
    }

    /// Short qualifier shown next to the status when the resolver had to infer.
    /// Silence here means "a manifest says so".
    var confidenceNote: String? {
        switch confidence {
        case .authoritative, .none: return nil
        case .inferred: return "inferred"
        case .uncertain: return "uncertain"
        }
    }
}

// MARK: - Point-in-Time View State

/// What `VirtualFolderView` actually presents for one directory level at one
/// instant, derived from a `PointInTimeListing`.
///
/// This is deliberately a plain value type computed by a pure function: the
/// interesting behaviour (deleted-since items surviving into the listing,
/// degraded coverage becoming a banner instead of a confident empty screen) is
/// then testable without a resolver, a catalog, a network, or a view.
///
/// `nonisolated` for the same reason as `ResolvedItem` and friends: the project
/// builds with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, so an unannotated
/// type is implicitly main-actor isolated — and `make(from:)` is called from
/// nonisolated context. Without this, `listing.items.map(Row.init)` fails to
/// compile for tvOS with "call to main actor-isolated initializer in a
/// synchronous nonisolated context". Being a pure value type is the whole point
/// of this type, so isolation buys nothing here.
nonisolated struct TimePortalListingViewState: Hashable {
    var items: [VirtualFolderItem]
    /// User-facing sentence for the banner; nil when coverage is complete.
    var coverageMessage: String?
    /// True when the catalog could not fully answer the question.
    var isDegraded: Bool
    /// False when the catalog held nothing at all — the caller must fall back
    /// to live listings rather than show an empty screen.
    var hasCatalogData: Bool

    static let empty = TimePortalListingViewState(
        items: [], coverageMessage: nil, isDegraded: false, hasCatalogData: false
    )

    /// One reconstructed row, expressed without depending on the resolver's
    /// types — so the presentation rules can be exercised in any target and in
    /// tests, with fixtures rather than a live catalog.
    struct Row {
        var path: String
        var name: String
        var isDirectory: Bool
        var size: Int64
        var modTime: Date
        var state: PointInTimeState
        var confidence: PointInTimeConfidence
        var contentFs: String?

        init(
            path: String, name: String, isDirectory: Bool, size: Int64, modTime: Date,
            state: PointInTimeState, confidence: PointInTimeConfidence, contentFs: String?
        ) {
            self.path = path; self.name = name; self.isDirectory = isDirectory
            self.size = size; self.modTime = modTime
            self.state = state; self.confidence = confidence; self.contentFs = contentFs
        }
    }

    /// How complete the reconstruction is, mirroring `PointInTimeListing.Coverage`.
    enum Coverage: Hashable {
        case complete
        case degraded(reason: String)
        case noData
    }

    /// Build the presented state from reconstructed rows.
    ///
    /// - Parameter snapshotSource: the `BackupSource` stamped on the
    ///   `FileVersion` each restorable row carries, so the existing restore
    ///   sheets keep working unchanged.
    static func make(
        rows: [Row],
        coverage: Coverage,
        snapshotSource: BackupSource,
        pathPrefix: String = ""
    ) -> TimePortalListingViewState {
        let prefix = pathPrefix.isEmpty ? "" : pathPrefix + "/"

        let items: [VirtualFolderItem] = rows.map { row in
            let status: VirtualFolderItem.ItemStatus
            switch row.state {
            case .unchangedSince: status = .current
            case .modifiedSince: status = .modified
            // DELETED-SINCE ROWS SURVIVE. Finding a file you deleted is the
            // single most common reason anyone opens Time Portal; the old
            // browser could only show it if that exact run happened to have
            // captured it, so most of the time it simply wasn't there.
            case .deletedSince: status = .deleted
            case .prunedUnavailable: status = .unavailable
            case .unknown: status = .unavailable
            }

            // Only rows we can actually fetch bytes for get a FileVersion —
            // handing the restore sheet a version with no content behind it is
            // how "restore silently did nothing" happens.
            var version: FileVersion?
            if !row.isDirectory, let contentFs = row.contentFs, !contentFs.isEmpty {
                version = FileVersion(
                    originalPath: prefix + row.path,
                    backupPath: row.path,
                    timestamp: row.modTime,
                    size: row.size,
                    source: snapshotSource,
                    catalogRelativePath: row.path,
                    contentFs: contentFs
                )
            }

            return VirtualFolderItem(
                name: row.name,
                path: prefix + row.path,
                isDirectory: row.isDirectory,
                size: row.size,
                modTime: row.modTime,
                status: status,
                backupVersion: version,
                resolvedState: row.state,
                confidence: row.confidence,
                contentFs: row.contentFs
            )
        }

        switch coverage {
        case .complete:
            return TimePortalListingViewState(
                items: items, coverageMessage: nil, isDegraded: false, hasCatalogData: true
            )
        case .degraded(let reason):
            return TimePortalListingViewState(
                items: items, coverageMessage: reason, isDegraded: true, hasCatalogData: true
            )
        case .noData:
            // NOT an empty listing — the caller must degrade to live listings.
            // Showing a confident "This folder was empty" here is precisely the
            // lie this rework exists to remove.
            return TimePortalListingViewState(
                items: items, coverageMessage: nil, isDegraded: false, hasCatalogData: false
            )
        }
    }
}

#if !FILE_PROVIDER_EXTENSION
// The bridge from the resolver's own types. Confined to targets that actually
// compile `PointInTimeResolver` — the File Provider extensions get a hand-picked
// subset of EnterSpaceShared and have no catalog, so they stay on live listings.
extension TimePortalListingViewState.Row {
    init(_ resolved: ResolvedItem) {
        let state: PointInTimeState
        switch resolved.state {
        case .unchangedSince: state = .unchangedSince
        case .modifiedSince: state = .modifiedSince
        case .deletedSince: state = .deletedSince
        case .prunedUnavailable: state = .prunedUnavailable
        case .unknown: state = .unknown
        }
        let confidence: PointInTimeConfidence
        switch resolved.confidence {
        case .authoritative: confidence = .authoritative
        case .inferred: confidence = .inferred
        case .uncertain: confidence = .uncertain
        }
        self.init(
            path: resolved.path, name: resolved.name, isDirectory: resolved.isDirectory,
            size: resolved.size, modTime: resolved.modTime,
            state: state, confidence: confidence, contentFs: resolved.contentFs
        )
    }
}

extension TimePortalListingViewState {
    /// Map a resolver listing onto presented rows.
    static func make(
        from listing: PointInTimeListing,
        snapshotSource: BackupSource,
        pathPrefix: String = ""
    ) -> TimePortalListingViewState {
        let coverage: Coverage
        switch listing.coverage {
        case .complete: coverage = .complete
        case .degraded(let reason): coverage = .degraded(reason: reason)
        case .noData: coverage = .noData
        }
        return make(
            rows: listing.items.map(Row.init),
            coverage: coverage,
            snapshotSource: snapshotSource,
            pathPrefix: pathPrefix
        )
    }
}
#endif

// MARK: - Restore Operation

/// Represents a restore operation request
nonisolated struct RestoreOperation: Identifiable, Codable {
    let id: UUID
    let version: FileVersion
    let restoreMode: RestoreMode
    let destinationPath: String?  // For RestoreMode.toNewLocation
    let safetyBackupPath: String? // Where current file is backed up before restore
    let startTime: Date
    var endTime: Date?
    var status: RestoreStatus
    var error: String?

    enum RestoreMode: String, Codable {
        case inPlace          // Replace current file with backup version
        case toNewLocation    // Copy to user-specified path
        case entireFolder     // Restore entire folder to point-in-time
    }

    enum RestoreStatus: String, Codable {
        case pending
        case inProgress
        case completed
        case failed
        case cancelled
    }

    init(
        id: UUID = UUID(),
        version: FileVersion,
        restoreMode: RestoreMode,
        destinationPath: String? = nil,
        safetyBackupPath: String? = nil,
        startTime: Date = Date(),
        endTime: Date? = nil,
        status: RestoreStatus = .pending,
        error: String? = nil
    ) {
        self.id = id
        self.version = version
        self.restoreMode = restoreMode
        self.destinationPath = destinationPath
        self.safetyBackupPath = safetyBackupPath
        self.startTime = startTime
        self.endTime = endTime
        self.status = status
        self.error = error
    }

    /// Create a copy with updated status, endTime, and optional error
    func with(status: RestoreStatus, error: String? = nil, endTime: Date? = nil) -> RestoreOperation {
        RestoreOperation(
            id: self.id,
            version: self.version,
            restoreMode: self.restoreMode,
            destinationPath: self.destinationPath,
            safetyBackupPath: self.safetyBackupPath,
            startTime: self.startTime,
            endTime: endTime,
            status: status,
            error: error
        )
    }
}

// MARK: - Version Index

/// Index of all versions for quick lookup
class VersionIndex: ObservableObject {
    /// All discovered snapshots, sorted by timestamp (newest first)
    @Published var snapshots: [BackupSnapshot] = []

    /// All file versions, keyed by original path
    @Published var versionsByPath: [String: [FileVersion]] = [:]

    #if canImport(UIKit)
    /// Listen for iOS memory warnings and drop the index. The next access
    /// triggers a re-scan via `VersionDiscoveryService`, which is the
    /// "delay rather than block" model — we don't refuse to operate on
    /// large version histories, we just don't keep the whole index
    /// resident when the system signals tight memory.
    private var memoryWarningObserver: NSObjectProtocol?
    #endif

    init() {
        #if canImport(UIKit)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleMemoryWarning()
        }
        #endif
    }

    deinit {
        #if canImport(UIKit)
        if let token = memoryWarningObserver {
            NotificationCenter.default.removeObserver(token)
        }
        #endif
    }

    private func handleMemoryWarning() {
        // Drop everything. Next call to hasVersions / versions(for:) will
        // see an empty index — the higher-level VersionDiscoveryService
        // will trigger a fresh scan when the user actually navigates
        // somewhere that needs it. Memory is reclaimed; functionality
        // is preserved (just delayed by one re-scan).
        snapshots.removeAll(keepingCapacity: false)
        versionsByPath.removeAll(keepingCapacity: false)
    }

    /// Paths that have versions available
    var pathsWithVersions: Set<String> {
        Set(versionsByPath.keys)
    }

    /// Check if a path has available versions
    func hasVersions(for path: String) -> Bool {
        let normalizedPath = normalizePath(path)
        guard let versions = versionsByPath[normalizedPath] else { return false }
        return !versions.isEmpty
    }

    /// Get versions for a path, sorted by timestamp (newest first)
    func versions(for path: String) -> [FileVersion] {
        let normalizedPath = normalizePath(path)
        guard let versions = versionsByPath[normalizedPath] else {
            return []
        }
        return versions.sorted { $0.timestamp > $1.timestamp }
    }

    /// Normalize a path for consistent lookup (strip leading slashes)
    private func normalizePath(_ path: String) -> String {
        var normalized = path
        while normalized.hasPrefix("/") {
            normalized = String(normalized.dropFirst())
        }
        return normalized
    }

    /// Add a version to the index
    func addVersion(_ version: FileVersion) {
        let normalizedPath = normalizePath(version.originalPath)
        var currentVersions = versionsByPath[normalizedPath] ?? []
        currentVersions.append(version)
        // Reassign to trigger @Published update
        versionsByPath[normalizedPath] = currentVersions
    }

    /// Add a snapshot to the index
    func addSnapshot(_ snapshot: BackupSnapshot) {
        var updatedSnapshots = snapshots
        updatedSnapshots.append(snapshot)
        updatedSnapshots.sort { $0.timestamp > $1.timestamp }
        // Reassign to trigger @Published update
        snapshots = updatedSnapshots
    }

    /// Batch-add many snapshots in a single @Published update.
    /// Prefer this over repeated `addSnapshot` calls — avoids O(n²) sorts and
    /// SwiftUI re-renders that lock up the UI when loading a month of backups.
    func addSnapshots(_ newSnapshots: [BackupSnapshot]) {
        guard !newSnapshots.isEmpty else { return }
        var updated = snapshots
        updated.append(contentsOf: newSnapshots)
        updated.sort { $0.timestamp > $1.timestamp }
        snapshots = updated
    }

    /// Clear all data
    func clear() {
        snapshots.removeAll()
        versionsByPath.removeAll()
    }

    /// Get snapshots in a date range
    func snapshots(from startDate: Date, to endDate: Date) -> [BackupSnapshot] {
        return snapshots.filter { $0.timestamp >= startDate && $0.timestamp <= endDate }
    }

    /// Get the closest snapshot to a given date
    func closestSnapshot(to date: Date) -> BackupSnapshot? {
        return snapshots.min { abs($0.timestamp.timeIntervalSince(date)) < abs($1.timestamp.timeIntervalSince(date)) }
    }
}

// MARK: - Time Portal State

/// State for the Time Portal UI
class TimePortalState: ObservableObject {
    @Published var selectedSnapshot: BackupSnapshot?
    @Published var selectedDate: Date = Date()
    @Published var selectedFile: FileVersion?
    @Published var viewMode: ViewMode = .browseAsOfDate  // Default to browse mode
    @Published var isLoading: Bool = false
    @Published var error: String?
    @Published var singleFileMode: Bool = false  // When opened from a single file's "Show Versions"

    enum ViewMode: String, CaseIterable {
        case browseAsOfDate = "Browse"
        case fileVersions = "File History"

        /// Modes available when in single file context
        static var singleFileModes: [ViewMode] { [.fileVersions] }

        /// Modes available for folder browsing
        static var folderModes: [ViewMode] { [.browseAsOfDate] }
    }

    /// Reset to initial state
    func reset() {
        selectedSnapshot = nil
        selectedDate = Date()
        selectedFile = nil
        viewMode = .browseAsOfDate
        isLoading = false
        error = nil
        singleFileMode = false
    }
}
