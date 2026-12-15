//
//  PhotosBackupTemplate.swift
//  Enter Space
//
//  Pre-filled ScheduledSync targeting the Photos library via PhotosKit.
//
//  Unlike HomeBackupTemplate and ICloudDriveBackupTemplate, this one builds a
//  sync of `syncType = .photosBackup`. That is a first-class sync type the app
//  already understands (see `ScheduledSync.SyncType.photosBackup` and the
//  PhotosBackupManager surface) — it does NOT walk a filesystem source. The
//  PhotosKit-backed flow runs in the main app process, fetches assets
//  directly, and writes resources + sidecar JSON to the destination.
//
//  What this factory locks in:
//    - includePhotos + includeVideos + originals + edited + metadata sidecars
//      (everything on; the user can toggle later if they want a slimmer set).
//    - notifyOnSuccess off (daily, would be noisy), notifyOnFailure on.
//    - Daily 24h trigger.
//    - No backup-dir / .previous-versions — Photos Backup has its own
//      versioning model (asset-id-based dedupe + sidecar JSON), so the rclone
//      backup-dir machinery doesn't apply.
//

import Foundation

enum PhotosBackupTemplate {

    /// Build a pre-filled Photos Backup ScheduledSync.
    ///
    /// - Parameters:
    ///   - destinationRemote: rclone remote name. Encrypted strongly recommended
    ///     because photo libraries leak a lot about a user's life and location.
    ///   - destinationPath: Path on the remote, e.g. "Backup/Photos".
    ///   - destinationBookmarkData: Bookmark for local destinations only.
    ///   - name: User-facing name override. Defaults to "Photos — <remote>".
    static func make(
        destinationRemote: String?,
        destinationPath: String,
        destinationBookmarkData: Data? = nil,
        name: String? = nil
    ) -> ScheduledSync {
        let resolvedName = name ?? defaultName(destinationRemote: destinationRemote)

        // Daily trigger — Photos library changes throughout the day but a
        // 24h cadence captures everything by the next morning without burning
        // device battery / mobile data on frequent runs.
        let trigger = SyncTrigger.timeInterval(hours: 24, minutes: 0, name: "Daily")

        return ScheduledSync(
            id: UUID(),
            name: resolvedName,
            // Photos Backup ignores sourcePath / sourceRemote / source bookmarks —
            // it always reads from PhotosKit. Stick reasonable placeholder values
            // so the ScheduledSync editor doesn't try to render an empty source.
            sourcePath: "Photos Library",
            sourceRemote: nil,
            destinationPath: destinationPath,
            destinationRemote: destinationRemote,
            syncType: .photosBackup,
            triggers: [trigger],
            isEnabled: true,
            notifyOnSuccess: false,
            notifyOnFailure: true,
            createdDate: Date(),
            sourceBookmarkData: nil,
            destinationBookmarkData: destinationBookmarkData,
            filters: [],            // Filters don't apply to Photos Backup (it uses PhotosKit predicates)
            defaultFilterAction: nil,
            // backup-dir would conflict with Photos Backup's own asset-ID layout,
            // so we leave it off. Users who specifically want rclone-style
            // versioning can switch the sync to .sync later (loses the PhotosKit
            // metadata sidecars).
            backupDirEnabled: false,
            // Photos Backup-specific defaults — opt INTO everything by default,
            // user can trim back in the editor.
            photosIncludePhotos: true,
            photosIncludeVideos: true,
            photosBackupOriginals: true,
            photosBackupEdited: true,
            photosExportMetadata: true,
            // Routine: skip the size check unless a user re-enables it. With
            // the deletion sync OFF by default, "file exists" semantics are
            // safe and dramatically faster than checking size for large libs.
            photosSkipSizeCheck: false,
            photosSyncDeletions: false
        )
    }

    private static func defaultName(destinationRemote: String?) -> String {
        if let remote = destinationRemote {
            return "Photos — \(remote)"
        }
        return "Photos Backup"
    }
}
