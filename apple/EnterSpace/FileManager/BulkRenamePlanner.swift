//
//  BulkRenamePlanner.swift
//  Enter Space
//
//  The pure half of bulk rename. `BulkRenameSheet` hands it what the user sees
//  (display names, in selection order) and renders whatever comes back;
//  `performBulkRename` turns the applied entries into remote names and paths
//  with the two helpers at the bottom. Nothing here touches SwiftUI, rclone or
//  the live listing, so every rule is unit-testable in isolation and the sheet
//  cannot drift from what actually gets renamed.
//

import Foundation

enum BulkRenamePlanner {

    // MARK: - Inputs

    /// How new names are derived from the current ones.
    enum Mode: Equatable {
        /// Token pattern. `{name}` is the original base name, `{n}` a counter
        /// zero-padded to the width of the largest number in the batch, and
        /// `{ext}` the extension — re-appended automatically when the pattern
        /// omits it, so "{name}_{n}" keeps files openable.
        case pattern(String, counterStart: Int)
        /// Find & replace on the base name only; the extension is preserved.
        /// An empty `find` changes nothing.
        case replace(find: String, with: String)
    }

    /// One selected entry, described the way the user sees it.
    struct Item: Hashable {
        let displayName: String
        let isDir: Bool
        /// Remote path (relative, "folder/sub/name") — the listing's identity.
        let path: String
    }

    // MARK: - Outputs

    struct Entry: Equatable {
        let item: Item
        let newDisplayName: String
        /// Unchanged entries stay in the preview but are never applied.
        var isChanged: Bool { newDisplayName != item.displayName }
    }

    struct Plan: Equatable {
        /// Same order as the input items.
        let entries: [Entry]
        /// Target names that block Apply (drawn red in the preview).
        let conflicts: Set<String>

        /// The entries a caller should actually rename.
        var applicable: [Entry] { entries.filter(\.isChanged) }
        var changedCount: Int { applicable.count }
        var canApply: Bool { changedCount > 0 && conflicts.isEmpty }
    }

    // MARK: - Planning

    /// Splits a display name into base + extension. Folders are never split at
    /// "." and dotfiles / trailing-dot names have no extension (Foundation's
    /// `pathExtension` semantics, the same ones the single-item rename uses).
    static func split(displayName: String, isDir: Bool) -> (base: String, ext: String) {
        guard !isDir else { return (displayName, "") }
        let ext = (displayName as NSString).pathExtension
        guard !ext.isEmpty else { return (displayName, "") }
        return (String(displayName.dropLast(ext.count + 1)), ext)
    }

    /// Proposes a new name for every item (in order) and flags the targets
    /// that must block Apply. Pure: the same inputs always yield the same plan.
    static func plan(mode: Mode, items: [Item], existingNames: Set<String>) -> Plan {
        let entries = items.enumerated().map { index, item in
            Entry(item: item,
                  newDisplayName: proposedName(for: item, at: index, of: items.count, mode: mode))
        }
        return Plan(entries: entries, conflicts: conflicts(in: entries, existingNames: existingNames))
    }

    private static func proposedName(for item: Item, at index: Int, of count: Int, mode: Mode) -> String {
        let (base, ext) = split(displayName: item.displayName, isDir: item.isDir)
        switch mode {
        case let .pattern(pattern, counterStart):
            let width = max(String(counterStart + count - 1).count, 1)
            var out = pattern
                .replacingOccurrences(of: "{name}", with: base)
                .replacingOccurrences(of: "{n}",
                                      with: String(format: "%0\(width)d", counterStart + index))
                .replacingOccurrences(of: "{ext}", with: ext)
            if !pattern.contains("{ext}") && !ext.isEmpty { out += ".\(ext)" }
            return out
        case let .replace(find, replacement):
            guard !find.isEmpty else { return item.displayName }
            let newBase = base.replacingOccurrences(of: find, with: replacement)
            return ext.isEmpty ? newBase : "\(newBase).\(ext)"
        }
    }

    /// Conflicts — any one of them blocks Apply:
    ///   • an empty target,
    ///   • the same target proposed twice within the batch,
    ///   • a target that is already a name in the folder, whether it belongs to
    ///     an untouched file or to ANOTHER selected item. An item's own current
    ///     name is never a conflict — that is simply "unchanged".
    ///
    /// The last rule is deliberately conservative. Renames run one at a time
    /// against the remote, so "1.jpg → 2.jpg" while "2.jpg" is still there
    /// (itself queued to become "3.jpg") would overwrite or fail depending on
    /// the backend, and a failure mid-chain would leave later steps clobbering
    /// names that never moved. A dependency-ordered execution could handle pure
    /// chains but not swaps (those need temporary names, which become orphans
    /// on failure), so every shift, swap and chain is reported as a collision
    /// instead; the user gets there safely with a distinct intermediate pattern.
    /// `BulkRenamePlannerTests` pins each of these cases.
    private static func conflicts(in entries: [Entry], existingNames: Set<String>) -> Set<String> {
        // The listing normally already contains the selection; union anyway so
        // the guarantee does not depend on how the caller built `existingNames`.
        let occupied = existingNames.union(entries.map(\.item.displayName))
        var seen = Set<String>()
        var bad = Set<String>()
        for entry in entries {
            let name = entry.newDisplayName
            if name.isEmpty
                || !seen.insert(name).inserted
                || (occupied.contains(name) && name != entry.item.displayName) {
                bad.insert(name)
            }
        }
        return bad
    }

    // MARK: - Applying

    /// The name to send to the remote for an applied entry. In base64 mode the
    /// listing shows decoded stems, so a new display name must be re-encoded —
    /// but only when the original was encoded (mixed folders stay mixed).
    static func remoteName(forNewDisplayName newDisplayName: String,
                           originalRawName: String,
                           isDir: Bool,
                           decodeBase64Names: Bool) -> String {
        guard decodeBase64Names else { return newDisplayName }
        return Base64FileNameHelper.remoteNameForRename(
            newDisplayName: newDisplayName,
            originalRawName: originalRawName,
            isDir: isDir
        )
    }

    /// The destination path for a rename: the parent of `path` joined with the
    /// new remote name. Listing paths are relative ("folder/sub/file.txt") and
    /// are split on "/" rather than parsed as URLs, because `URL(string:)`
    /// rejects the spaces and unicode that real file names are full of.
    static func newPath(replacingLastComponentOf path: String, with newRemoteName: String) -> String {
        let components = path.split(separator: "/").map(String.init)
        let parent = components.count > 1 ? components.dropLast().joined(separator: "/") : ""
        return parent.isEmpty ? newRemoteName : "\(parent)/\(newRemoteName)"
    }
}
