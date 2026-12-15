//
//  FolderChangeLogic.swift
//  EnterSpaceShared
//
//  The pure decisions behind the File Provider's FolderChangeTracker: when a
//  remembered folder is due for a re-list, which children of a re-listed
//  folder are new/changed/deleted, and how the tracking records move when a
//  diff is applied. Lives in Shared (compiled into the app and the File
//  Provider extension) so it is unit-testable without the extension; the
//  tracker owns storage, listing and the FileProvider types.
//

import Foundation

enum FolderChangeLogic {

    /// One child of a listed folder, as remembered between listings.
    struct Entry: Codable, Equatable {
        var isDir: Bool
        var modTime: String
        var size: Int64
    }

    /// Tracking state for one folder. Field names are persisted (index.json).
    struct Record: Codable, Equatable {
        /// Last time the folder was listed or re-listed.
        var scannedAt: Date
        /// Last time the user or the service touched it: listed, refreshed, or changed.
        /// Recently active folders are checked often, idle ones rarely.
        var activeAt: Date
        /// The user asked for a refresh; check at the next opportunity.
        var forced: Bool
        /// There is a stored listing to compare against.
        var hasSnapshot: Bool
    }

    /// Where a folder the user hasn't opened starts: checked every 15 minutes.
    static let idleActivity: TimeInterval = -24 * 3600

    /// How long after a failed first check (no snapshot yet) to try again.
    static let adoptedRetry: TimeInterval = 600

    /// The File Provider identifier of the folder holding `path` on `remote`
    /// (the remote itself for a top-level item). Tolerates leading/trailing slashes.
    static func parentFolderIdentifier(remote: String, path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count > 1 else { return remote }
        return "\(remote)/" + parts.dropLast().joined(separator: "/")
    }

    /// Re-list interval for a folder that has been idle for `idle` seconds.
    static func interval(idle: TimeInterval) -> TimeInterval {
        switch idle {
        case ..<(15 * 60): return 30
        case ..<(2 * 3600): return 120
        case ..<(24 * 3600): return 300
        default: return 900
        }
    }

    /// Folders due for a check, most urgent first: every forced folder, then
    /// tracked folders by most recent activity (capped at `limit`), then up to
    /// four shallowest adopted-but-never-listed folders.
    static func dueFolders(records: [String: Record], now: Date, limit: Int) -> [String] {
        var forced: [String] = []
        var tracked: [(String, Date)] = []
        var adopted: [String] = []
        for (folder, record) in records {
            if record.forced {
                forced.append(folder)
            } else if !record.hasSnapshot {
                // A failed first check waits before trying again.
                if now.timeIntervalSince(record.scannedAt) >= adoptedRetry { adopted.append(folder) }
            } else if now.timeIntervalSince(record.scannedAt) >= interval(idle: now.timeIntervalSince(record.activeAt)) {
                tracked.append((folder, record.activeAt))
            }
        }
        let recent = tracked.sorted { $0.1 > $1.1 }.map(\.0)
        // Shallow adopted folders first: they're the ones people browse.
        let shallow = adopted.sorted { $0.split(separator: "/").count < $1.split(separator: "/").count }
        return Array((forced + recent).prefix(max(limit, forced.count)) + shallow.prefix(4))
    }

    /// Children that are new or changed, and children that disappeared, when
    /// `current` replaces `previous`. With no previous listing (first check)
    /// everything is reported as new and nothing as deleted.
    static func changes(previous: [String: Entry]?, current: [String: Entry]) -> (updated: [String], deleted: [String]) {
        let updated = current.filter { previous?[$0.key] != $0.value }.map(\.key)
        let deleted = (previous ?? [:]).keys.filter { current[$0] == nil }
        return (updated, Array(deleted))
    }

    /// The record after a complete listing was handed to the system. Only a
    /// folder the user opened counts as active; a system-driven listing never
    /// makes an existing folder look less active than it was.
    static func recordAfterListing(existing: Record?, now: Date, openedByUser: Bool) -> Record {
        let idle = now.addingTimeInterval(idleActivity)
        let activeAt = max(openedByUser ? now : idle, existing?.activeAt ?? idle)
        return Record(scannedAt: now, activeAt: activeAt, forced: false, hasSnapshot: true)
    }

    /// The record after the user asked for a refresh.
    static func recordAfterRefreshRequest(existing: Record?, now: Date) -> Record {
        var record = existing ?? Record(scannedAt: .distantPast, activeAt: now, forced: true, hasSnapshot: false)
        record.forced = true
        record.activeAt = now
        return record
    }

    /// Mark the `cap` most recently active tracked folders for an immediate
    /// check (an on-demand "check for changes": app launch, Shortcuts, the
    /// extension starting). Returns how many were marked.
    @discardableResult
    static func forceRecentlyActive(records: inout [String: Record], now: Date, cap: Int = 50) -> Int {
        let chosen = records.sorted { $0.value.activeAt > $1.value.activeAt }.prefix(cap).map(\.key)
        for folder in chosen { records[folder]?.forced = true }
        return chosen.count
    }

    /// Apply a committed diff to the records. Returns every folder whose
    /// tracking was dropped because it (or an ancestor) was deleted.
    static func applyCommit(records: inout [String: Record], folder: String, now: Date,
                            diffIsEmpty: Bool, tooBig: Bool, deletedIdentifiers: [String]) -> [String] {
        if tooBig {
            records[folder] = nil
        } else {
            var record = records[folder] ?? Record(scannedAt: now, activeAt: now, forced: false, hasSnapshot: true)
            record.scannedAt = now
            record.forced = false
            record.hasSnapshot = true
            if !diffIsEmpty { record.activeAt = now }
            records[folder] = record
        }
        // A deleted folder takes its tracked subfolders with it.
        var removed: [String] = []
        for gone in deletedIdentifiers {
            for key in records.keys where key == gone || key.hasPrefix(gone + "/") {
                records[key] = nil
                removed.append(key)
            }
        }
        return removed
    }

    /// A listing that comes back empty while the stored one was not must be
    /// confirmed by a second listing before everything is reported deleted.
    static func needsConfirmation(listedCount: Int, previous: [String: Entry]?) -> Bool {
        listedCount == 0 && !(previous ?? [:]).isEmpty
    }
}
