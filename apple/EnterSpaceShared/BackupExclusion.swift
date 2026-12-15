//
//  BackupExclusion.swift
//  EnterSpaceShared
//
//  Keeps Enter Space's re-creatable state out of Time Machine (and, on iOS,
//  out of iCloud/device backups) by setting the `isExcludedFromBackup`
//  resource value — the same sticky xattr `tmutil addexclusion` writes.
//
//  Why this exists: a Time Machine run that walked a File Provider placeholder
//  crashed on a bogus size, and the surrounding caches are large, derived and
//  re-downloadable. Nothing here holds user data: `Documents/` in the App
//  Group (rclone.conf, logs) is deliberately left alone, as are the user's
//  own files anywhere.
//
//  Note the File Provider domain root under ~/Library/CloudStorage cannot be
//  excluded this way — fileproviderd refuses the xattr (error -20) — so that
//  one stays a user choice in System Settings › Time Machine.
//

import Foundation

public enum BackupExclusion {

    /// Cache / derived-state roots we own. Each is created if missing (the
    /// xattr needs an existing item) and marked excluded. Safe to call on every
    /// launch: a no-op once the attribute is in place.
    public nonisolated static func markCacheRoots() {
        #if !os(tvOS)
        var roots: [URL] = []
        let fm = FileManager.default
        if let group = fm.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) {
            // scrypt_cache, Application Support/fpe-folder-snapshots, Caches/*
            // (upload staging, certificates). All rebuilt on demand.
            roots.append(group.appendingPathComponent("Library", isDirectory: true))
        }
        // The container's own Library/Caches (rclone VFS cache for the FSKit
        // bridge lives in Caches/rclone). macOS policy already skips
        // Library/Caches; the xattr makes it explicit and covers restores.
        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            roots.append(caches)
        }
        for root in roots { exclude(root) }
        #endif
    }

    /// Marks one directory excluded from backups, creating it if needed.
    /// - Returns: true when the attribute reads back as set.
    @discardableResult
    public nonisolated static func exclude(_ url: URL) -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try target.setResourceValues(values)
        } catch {
            NSLog("[BackupExclusion] could not exclude \(url.path): \(error.localizedDescription)")
            return false
        }
        let check = try? url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        return check?.isExcludedFromBackup == true
    }
}
