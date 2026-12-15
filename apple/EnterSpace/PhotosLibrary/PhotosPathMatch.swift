//
//  PhotosPathMatch.swift
//  Enter Space
//
//  Component-anchored remote-path containment, shared by every place that
//  asks "does this write/delete touch that folder?" — the photos delete
//  reconcile, the auto-scan sync trigger, the album-edit gate, and Theater.
//
//  One implementation on purpose: this predicate decides whether a 63k-file
//  library gets re-listed and whether a user's album edits are allowed, and
//  those two must never disagree about what "inside" means.
//

import Foundation

enum PhotosPathMatch {

    /// Strip leading slashes. Remote paths are stored inconsistently — the
    /// picker hands back "Photos/2026", rclone listings yield "Photos/2026",
    /// but a hand-typed sync destination may carry a leading "/".
    static func normalizedPath(_ path: String) -> String {
        var p = path
        while p.hasPrefix("/") { p = String(p.dropFirst()) }
        while p.hasSuffix("/") { p = String(p.dropLast()) }
        return p
    }

    /// True when `path` IS `prefix`, or sits underneath it on a COMPONENT
    /// boundary.
    ///
    /// The boundary matters: a bare `hasPrefix` matches "PhotosOld/x.jpg"
    /// against "Photos", which would re-list the wrong library (and, in the
    /// edit gate, block editing on a folder no sync touches). Both paths are
    /// normalized here so callers can't pass a mix of leading-slash styles and
    /// silently get a false negative.
    ///
    /// An empty prefix is the remote ROOT and therefore contains everything —
    /// explicit because `hasPrefix("")` is vacuously true and reads like a bug.
    static func hasPathPrefix(_ path: String, _ prefix: String) -> Bool {
        let p = normalizedPath(path)
        let root = normalizedPath(prefix)
        if root.isEmpty { return true }
        if p == root { return true }
        return p.hasPrefix(root + "/")
    }

    /// True when a write at (`writeRemote`, `writePath`) could have touched
    /// anything inside the folder at (`sourceRemote`, `sourcePath`).
    ///
    /// BOTH containment directions count:
    ///   - the write landed in a subfolder of the source (`Photos/2026/07`
    ///     written, source is `Photos`), and
    ///   - the write targeted a parent that contains the source (`Photos`
    ///     written, source is `Photos/2026`).
    ///
    /// `writeRemote == nil` means a LOCAL destination, which can never be
    /// inside a photos source: `MediaIndexSource.remote` is always an rclone
    /// remote name (sources only ever come from the remote picker). Returning
    /// false here is correct, not an unhandled case.
    ///
    /// Known gap: an alias remote can point at a local directory
    /// (`DirectRcloneInterface.localPathForAliasRemote`), so a nil-remote sync
    /// writing to that same directory won't be matched. Documented, not solved.
    static func overlaps(
        writeRemote: String?, writePath: String,
        sourceRemote: String, sourcePath: String
    ) -> Bool {
        guard let writeRemote, writeRemote == sourceRemote else { return false }
        return hasPathPrefix(writePath, sourcePath) || hasPathPrefix(sourcePath, writePath)
    }
}
