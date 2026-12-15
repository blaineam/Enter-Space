//
//  WatchFolderTree.swift
//  WatchSyncKit
//
//  Pure flat-vs-structured browsing logic for the Apple Watch media
//  library. Given a set of manifest entries that share a synced ROOT, it
//  builds either:
//
//    - a FLAT list (every recursively-synced item in one list/grid), or
//    - a navigable FOLDER TREE (one level of child folders + the files at
//      the current level), driven by each entry's `relativePath` under the
//      synced root.
//
//  Compiled into BOTH the phone (manifest builder) and watch (browser)
//  targets. No UIKit/WatchKit — Foundation only — so it is fully
//  unit-testable and identical on every platform.
//
//  Backward-compatible: entries written before `relativePath` existed
//  (relativePath == nil) are treated as living at the ROOT level, which
//  yields the same FLAT render older builds produced.
//

import Foundation

/// How a synced root is browsed on the watch.
public enum WatchFolderBrowseMode: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Every recursively-synced item in one flat list/grid (the historical
    /// behaviour). The folder hierarchy under the root is ignored.
    case flat
    /// Navigable folder hierarchy: tapping a folder drills into it; only the
    /// files at the current level are shown alongside its child folders.
    case structured

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .flat: return "Flat List"
        case .structured: return "Folder Structure"
        }
    }
}

/// One row in a structured folder browse: either a child SUBFOLDER (drill
/// in) or a media FILE (open in the player). Files keep their index into
/// the level's playable list so a tap can open the player at that item.
public enum WatchBrowseNode: Equatable {
    /// A child folder: its leaf name + the relative-path PREFIX (under the
    /// synced root) you descend into to list its contents.
    case folder(name: String, relativePrefix: String, itemCount: Int)
    /// A media item at this level, with its index into `playableEntries`.
    case file(entry: WatchManifestEntry, playlistIndex: Int)
}

/// The contents of one level of a structured browse: the child folders and
/// the files that live directly at this level, plus the flat list of files
/// (used as the player's playlist when a file is tapped).
public struct WatchBrowseLevel: Equatable {
    public var nodes: [WatchBrowseNode]
    /// Files at THIS level only, in display order — the playlist a tapped
    /// file opens the player on (its `playlistIndex` is the start index).
    public var playableEntries: [WatchManifestEntry]

    public init(nodes: [WatchBrowseNode], playableEntries: [WatchManifestEntry]) {
        self.nodes = nodes
        self.playableEntries = playableEntries
    }
}

public enum WatchFolderTree {

    /// The effective relative path of an entry under its synced root.
    /// Falls back to the bare file name when `relativePath` is absent
    /// (pre-relativePath manifest) so such items render at the root level.
    public static func effectiveRelativePath(_ entry: WatchManifestEntry) -> String {
        if let rel = entry.relativePath, !rel.isEmpty { return rel }
        return entry.name
    }

    /// Split a relative path into clean, non-empty components.
    static func components(_ relativePath: String) -> [String] {
        relativePath.split(separator: "/").map(String.init).filter { !$0.isEmpty }
    }

    /// Build the level shown when browsing `entries` (all sharing one synced
    /// root) at `prefix` — the relative-path prefix already descended into
    /// ("" = the root level, "Trip" = inside the Trip subfolder).
    ///
    /// At a level you see:
    ///   - each immediate CHILD FOLDER (deduplicated, with a recursive item
    ///     count), folder-name sorted, then
    ///   - the FILES living directly at this level, name sorted.
    ///
    /// Files are returned both as `.file` nodes (interleaved after folders)
    /// and gathered into `playableEntries` so a tapped file opens the player
    /// on this level's file list at the right index.
    public static func level(of entries: [WatchManifestEntry], at prefix: String) -> WatchBrowseLevel {
        let prefixComponents = components(prefix)
        let depth = prefixComponents.count

        // Entries that live somewhere under this prefix.
        let underPrefix = entries.filter { entry in
            let comps = components(effectiveRelativePath(entry))
            guard comps.count > depth else { return false }
            return Array(comps.prefix(depth)) == prefixComponents
        }

        // Files directly at this level (exactly one component past the prefix).
        let levelFiles = underPrefix
            .filter { components(effectiveRelativePath($0)).count == depth + 1 }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        // Immediate child folder names (more than one component past prefix),
        // with a recursive count of the items beneath each.
        var folderCounts: [String: Int] = [:]
        for entry in underPrefix {
            let comps = components(effectiveRelativePath(entry))
            guard comps.count > depth + 1 else { continue }
            folderCounts[comps[depth], default: 0] += 1
        }
        let childFolders = folderCounts.keys
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { name -> WatchBrowseNode in
                let childPrefix = (prefixComponents + [name]).joined(separator: "/")
                return .folder(name: name, relativePrefix: childPrefix, itemCount: folderCounts[name] ?? 0)
            }

        var nodes: [WatchBrowseNode] = childFolders
        for (index, file) in levelFiles.enumerated() {
            nodes.append(.file(entry: file, playlistIndex: index))
        }
        return WatchBrowseLevel(nodes: nodes, playableEntries: levelFiles)
    }

    /// Every entry under a synced root flattened into one playlist, folder-
    /// then-name sorted so the FLAT list and the player share a stable order.
    public static func flatEntries(_ entries: [WatchManifestEntry]) -> [WatchManifestEntry] {
        entries.sorted {
            let a = effectiveRelativePath($0), b = effectiveRelativePath($1)
            return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }
    }
}
