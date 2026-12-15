//
//  WatchSyncReconciler.swift
//  WatchSyncKit
//
//  Pure selection-reconciliation logic: given the DESIRED watch library
//  (manifest entries built from the user's "Sync to Watch" folders) and
//  the UPLOADED state (itemID → version actually sitting in CloudKit),
//  decide what to upload, delete, and leave alone. No I/O — fully
//  hermetic for tests; WatchSyncEngine executes the plan.
//

import Foundation

public struct WatchSyncDiff: Equatable, Sendable {
    /// Entries that need transcode + encrypt + upload (new or changed).
    public var uploads: [WatchManifestEntry]
    /// Uploaded itemIDs no longer desired — delete from CloudKit.
    public var deletes: [String]
    /// Desired itemIDs already uploaded at the right version.
    public var unchanged: [String]

    public init(uploads: [WatchManifestEntry] = [], deletes: [String] = [], unchanged: [String] = []) {
        self.uploads = uploads
        self.deletes = deletes
        self.unchanged = unchanged
    }

    public var isEmpty: Bool { uploads.isEmpty && deletes.isEmpty }
}

public enum WatchSyncReconciler {

    /// Diff `desired` against `uploaded` (itemID → version).
    /// - New item (not uploaded)            → upload
    /// - Version mismatch (source changed)  → upload (replace)
    /// - Uploaded but no longer desired     → delete
    /// - Same version                       → unchanged
    /// Duplicate desired IDs (the same file reachable through two
    /// selections) collapse to a single upload — first occurrence wins.
    public static func diff(
        desired: [WatchManifestEntry],
        uploaded: [String: String]
    ) -> WatchSyncDiff {
        var plan = WatchSyncDiff()
        var seen = Set<String>()
        for entry in desired {
            guard seen.insert(entry.id).inserted else { continue }
            if let uploadedVersion = uploaded[entry.id], uploadedVersion == entry.version {
                plan.unchanged.append(entry.id)
            } else {
                plan.uploads.append(entry)
            }
        }
        plan.deletes = uploaded.keys
            .filter { !seen.contains($0) }
            .sorted()
        return plan
    }
}
