//
//  ScheduledSync.swift
//  Enter Space
//
//  Scheduled background file sync/copy operations
//

import Foundation

/// Tunables for `BackupDeleteGuard`, persisted per-sync on `ScheduledSync`.
///
/// Declared HERE rather than in `BackupDeleteGuard.swift` — which is where the
/// rest of the guard lives and where the design rationale is written down —
/// because this file is compiled into the File Provider extension and TV
/// targets and `BackupDeleteGuard.swift` is not. A stored property whose type
/// isn't a member of the same targets doesn't resolve, and target membership
/// is a project.pbxproj concern. Keeping the persisted model type next to the
/// model that persists it avoids the problem entirely.
///
/// Read `BackupDeleteGuard.swift`'s header before changing any default here:
/// every value is chosen to be silent on healthy backups, because a guard that
/// fires on normal churn gets switched off and then protects nothing.
struct BackupDeleteGuardPolicy: Codable, Hashable {

    /// Abort when a run would delete more than this fraction of the files
    /// currently at the destination. 0.0 disables the ratio brake.
    var maxDeleteFraction: Double

    /// Absolute floor: never trip the ratio brake when the destination holds
    /// fewer than this many files. Small trees have wild ratios — deleting 2 of
    /// 3 files is 66% and completely routine.
    var minimumFilesForRatioCheck: Int

    /// Hard cap on deletions in a single run regardless of ratio. 0 disables.
    var maxDeletedFiles: Int

    /// Hard cap on deleted bytes in a single run. nil disables. Encoded as an
    /// rclone size string ("50G").
    var maxDeletedSize: String?

    /// Abort when the source enumerates to zero entries but the destination is
    /// non-empty. This is the unmounted-volume signature and it is never
    /// legitimate for a backup.
    var abortOnEmptySource: Bool

    /// Defaults chosen to be invisible to healthy backups and decisive on
    /// catastrophic ones. Tuned deliberately loose — a guard that fires on
    /// normal churn gets disabled by the user and then protects nothing.
    static let `default` = BackupDeleteGuardPolicy(
        maxDeleteFraction: 0.25,
        minimumFilesForRatioCheck: 100,
        maxDeletedFiles: 0,
        maxDeletedSize: nil,
        abortOnEmptySource: true
    )

    /// For syncs the user has explicitly opted out of guarding.
    static let disabled = BackupDeleteGuardPolicy(
        maxDeleteFraction: 0,
        minimumFilesForRatioCheck: 0,
        maxDeletedFiles: 0,
        maxDeletedSize: nil,
        abortOnEmptySource: false
    )

    /// True when at least one brake is armed.
    ///
    /// This is what `BackupDeleteGuardPolicy.disabled` expresses: every knob at
    /// its off value. Both guard entry points short-circuit on this, so a user
    /// who opted out gets byte-identical behaviour to the pre-guard build — no
    /// `--max-delete` in the job, no pre-flight abort, nothing in the logs.
    var isEnabled: Bool {
        if abortOnEmptySource { return true }
        if maxDeleteFraction > 0 { return true }
        if maxDeletedFiles > 0 { return true }
        if let size = maxDeletedSize, !size.isEmpty { return true }
        return false
    }
}

// Represents a scheduled sync operation
struct ScheduledSync: Identifiable, Codable {
    let id: UUID
    var name: String
    var sourcePath: String
    var sourceRemote: String? // nil for local

    /// `sourcePath` names a single FILE, not a directory.
    ///
    /// A one-file job is the case filters handle badly: to copy `report.pdf`
    /// out of a home folder you previously had to point the sync at the folder,
    /// add `+ /report.pdf`, add an exclude-everything default, and hope the
    /// patterns were right — and rclone still walked the whole tree to find the
    /// one file. With this set the run skips the walk entirely and issues
    /// rclone's single-file operation (`copyto` / `moveto`, RC
    /// `operations/copyfile` / `operations/movefile`) against the file's
    /// containing directory plus its basename, which is how rclone's own CLI
    /// resolves a file argument.
    ///
    /// Only `.copy` and `.move` can express it. `.sync` and `.bisync` are
    /// whole-directory mirrors — "sync one file" would mean "delete everything
    /// else at the destination", which nobody asks for by ticking a box — so
    /// `effectiveSingleFile` gates on the type rather than trusting this flag
    /// alone. Defaults false, so every sync saved before this existed keeps its
    /// directory semantics.
    var sourceIsFile: Bool = false

    /// The name the file takes at the destination, for a single-file job.
    ///
    /// nil or empty means "keep the source's own name", which is what every
    /// single-file sync did before this existed and remains the default. This
    /// is the `dstRemote` half of rclone's `operations/copyfile` — the same
    /// thing `rclone copyto src/a.txt dst/b.txt` expresses — so renaming on
    /// copy costs nothing extra at run time.
    ///
    /// A NAME, never a path. The destination folder is what the security-scoped
    /// bookmark grants and what the write probe checks, so a `/` here would aim
    /// the write at a directory nobody granted; `sanitizedFileName` keeps only
    /// the last component and the editor refuses a separator outright.
    var singleFileDestinationName: String? = nil
    var destinationPath: String
    var destinationRemote: String? // nil for local
    var syncType: SyncType
    var triggers: [SyncTrigger]
    var isEnabled: Bool
    var notifyOnSuccess: Bool
    var notifyOnFailure: Bool
    var lastRunDate: Date?
    var lastRunStatus: SyncStatus?
    /// Why the last run ended the way it did, when that wasn't "it worked".
    ///
    /// `lastRunStatus` alone is unreadable after a relaunch: the detailed error
    /// text lives on `SyncExecution`, which is separate storage, so a user
    /// coming back to three syncs sitting at "Failed" was shown three red
    /// badges and no reason for any of them. That is most of the "it doesn't
    /// even seem to alert me of any issues" complaint — the app knew, it just
    /// didn't keep the sentence.
    ///
    /// Written by `ScheduledSyncManager` every time it sets `lastRunStatus` to
    /// anything other than `.completed`, and cleared on success. Truncated to
    /// `maxLastRunErrorLength` before storage: this whole array is one
    /// UserDefaults blob (already ~79 KB across 21 syncs) and rclone error
    /// dumps can run to kilobytes each.
    var lastRunError: String?

    /// How long this sync has been failing, why, and what the owner has
    /// already been told about it.
    ///
    /// Lives here rather than in its own store because it is per-sync state
    /// that the status row wants to read and that is already written to
    /// disk on every run. See `SyncFailureStreak` for the seven-day rule it
    /// implements.
    var failureStreak = SyncFailureStreak()

    var createdDate: Date

    // Security-scoped bookmarks for local paths (macOS only)
    var sourceBookmarkData: Data? // for accessing source if it's local
    var destinationBookmarkData: Data? // for accessing destination if it's local

    // For external drives (/Volumes/*), we store bookmark for volume root and relative path separately
    // This provides more reliable access for CFExpress, Thunderbolt drives, etc.
    var sourceVolumeRootBookmark: Data? // bookmark for /Volumes/DriveName
    var sourceRelativePath: String? // path relative to volume root (e.g., "folder/subfolder")
    var destinationVolumeRootBookmark: Data? // bookmark for /Volumes/DriveName
    var destinationRelativePath: String? // path relative to volume root

    // Filter configuration
    var filters: [SyncFilter] = []
    var defaultFilterAction: DefaultFilterAction? = nil // nil means no default filter

    // Age and size filters (rclone options)
    // NOTE: Only ONE value allowed for each filter type (enforced by data model)
    var maxAge: String? // e.g., "1.5h", "30d" - filters files older than this (only files NEWER than maxAge are transferred)
    var minAge: String? // e.g., "1h", "7d" - filters files newer than this (only files OLDER than minAge are transferred)
    var maxSize: String? // e.g., "100M", "1G" - filters files larger than this (only files SMALLER than maxSize are transferred)
    var minSize: String? // e.g., "1K", "10M" - filters files smaller than this (only files LARGER than minSize are transferred)

    /// Apply the built-in exclusions for OS scratch and regenerable caches (see
    /// `DefaultSyncExcludes`).
    ///
    /// Defaults to `true`, including for syncs saved before this existed — a Codable default is
    /// what makes an old record decode as protected rather than as opted out.
    ///
    /// It is a per-sync switch rather than a global one because the reason to turn it off is
    /// per-sync: someone deliberately archiving a caches directory has one job that wants it and
    /// several that do not. The rows are shown in the filter editor either way, so what is being
    /// excluded is never invisible — a backup quietly skipping paths you cannot see is the failure
    /// this whole feature exists to prevent, and hiding the fix inside it would be its own version
    /// of the same bug.
    var applyDefaultExcludes: Bool = true

    /// Skip files that are mostly holes — see `SparseFileGuard`.
    ///
    /// A sparse file reports a size it does not occupy, and the holes read back as zeros, so
    /// copying one transfers its CLAIMED size. Docker Desktop's `Docker.raw` claimed 3.6 TiB while
    /// holding 4.5 GiB of real data.
    ///
    /// Separate from `applyDefaultExcludes` because the two work differently and can reasonably be
    /// set differently: that one is a fixed list of paths we know about, this one is a measurement
    /// that catches files nobody listed. Turning off the name list should not disarm the
    /// measurement, which is the only defence against the sparse file we have not seen yet.
    ///
    /// Defaults to `true`, and `decodeIfPresent ?? true` keeps records saved before this existed
    /// protected rather than opted out. Every skip is named, with both sizes, in the run report —
    /// the reported size is the one thing the user cannot check for themselves, since Finder and
    /// `ls` repeat the same claim the backup would.
    var skipSparseFiles: Bool = true

    /// Run restore drills for this destination automatically.
    ///
    /// Optional, and nil means "decide from the destination" — see
    /// `autoVerifyEnabled`. Storing nil rather than a Bool is what lets the
    /// default be a rule instead of a snapshot: a sync created before this
    /// existed, or one whose destination later stops being an external volume,
    /// gets the right answer without a migration.
    var autoVerifyRestores: Bool?

    /// Whether restore drills should run unattended for this sync.
    ///
    /// DEFAULT ON for an enabled sync to a networked destination, OFF for one
    /// that lives on an external volume. A network remote is generally
    /// reachable, so a drill can be attempted quietly and will usually succeed;
    /// an external drive has to be physically plugged in, so an automatic drill
    /// against it is mostly a way to manufacture failures the user cannot act
    /// on. Per the request: "the restore confidence checks should be default on
    /// for an enabled and networked (not external volume) scheduled sync job."
    var autoVerifyEnabled: Bool {
        if let explicit = autoVerifyRestores { return explicit }
        return isEnabled && !usesExternalVolume
    }

    /// True when this sync's source or destination lives on an external volume.
    ///
    /// Lives here rather than on `BackupHealth` because it is a fact about the
    /// sync, and because this file is built into targets that do not compile
    /// `BackupHealth` at all. `BackupHealth.usesExternalVolume` delegates here,
    /// so there is still one definition — two features disagreeing about which
    /// backups may go quiet for a month would put contradictory cards on one
    /// screen.
    ///
    /// Two signals, either sufficient:
    ///   (a) a stored volume-root bookmark — set when the user picked an
    ///       external drive in the picker;
    ///   (b) a path literally under /Volumes/, for syncs created before the
    ///       volume-bookmark machinery existed.
    var usesExternalVolume: Bool {
        if sourceVolumeRootBookmark != nil { return true }
        if destinationVolumeRootBookmark != nil { return true }
        if sourceRemote == nil && sourcePath.hasPrefix("/Volumes/") { return true }
        if destinationRemote == nil && destinationPath.hasPrefix("/Volumes/") { return true }
        return false
    }

    // Incremental backup options (rclone --backup-dir)
    // The backup directory stores previous versions of files that would be overwritten or deleted
    var backupDirEnabled: Bool = false
    var backupDirPath: String? // Path relative to destination remote, e.g., ".backups" or "backup-versions"
    var backupDirUseDateSuffix: Bool = true // Append date/time to path, e.g., ".backups/2024-01-15_14-30-00"
    var backupDirSizeLimit: String? // e.g., "10G", "500M" - maximum total size for all backup versions
    var backupDirDateFormat: String = "yyyy-MM-dd_HH-mm-ss" // Date format for suffix
    var backupDirRetentionDays: Int? // Automatically delete backup versions older than this many days

    /// Refuses to mirror a mass deletion into the destination. See
    /// `BackupDeleteGuard` for the failure modes this exists to catch — the
    /// short version is that `.sync` is a MIRROR, and a source that reads as
    /// empty (unmounted volume, stale bookmark, fully-evicted iCloud tree)
    /// propagates as mass deletion at the destination.
    ///
    /// Defaults to `.default` for NEW syncs and — deliberately — for MIGRATED
    /// ones too. Every other option added to this type defaults off on
    /// migration so behaviour is byte-identical after an upgrade; this one is
    /// the exception, because the syncs most at risk are exactly the ones that
    /// already exist. The defaults are calibrated to be silent on healthy runs.
    var deleteGuardPolicy: BackupDeleteGuardPolicy = .default

    // BiSync-specific options
    var bisyncInitialized: Bool = false // True after first successful bisync run
    var bisyncResync: Bool = false // One-time flag to force resync (e.g., after errors or manual request)
    var bisyncConflictResolve: BiSyncConflictResolve = .newer // How to handle conflicts
    var bisyncCheckSyncOnly: Bool = false // One-time flag for check-sync-only mode
    var bisyncForce: Bool = false // One-time flag to force bisync even with errors
    var bisyncMaxDelete: Int? = nil // Maximum percentage of files to delete (--max-delete)
    var bisyncCheckSync: Bool = true // Enable --check-sync after bisync (default true)
    var bisyncResilient: Bool = false // Enable --resilient mode for network issues

    // BiSync-specific backup directories (path1 and path2 can have separate backup dirs)
    var bisyncBackupDir1Enabled: Bool = false
    var bisyncBackupDir1Path: String? // Backup directory for path1 changes
    var bisyncBackupDir2Enabled: Bool = false
    var bisyncBackupDir2Path: String? // Backup directory for path2 changes

    // File change trigger debounce (FSEvents latency in seconds)
    var fileChangeDebounceSeconds: Double = 300.0

    // Performance / behavior tuning (rclone flags)
    var useFastList: Bool = false       // --fast-list: faster listings, more memory
    var deleteExcluded: Bool = false    // --delete-excluded: also delete files at destination matching exclude filters
    var useSizeOnly: Bool = false       // --size-only: compare by size only, skip modtime (fixes pCloud/crypt modtime precision re-transfer loop)
    var modifyWindow: String = "1s"     // --modify-window: treat modtime differences smaller than this as equal ("" = off, "1s" = pCloud/Dropbox/Box precision fix)
    var createEmptyDirs: Bool = false   // --create-empty-src-dirs: also create empty source directories at the destination
    var ignoreChecksum: Bool = false    // --ignore-checksum: skip per-file hash verification (avoids pCloud /checksumfile API storm)

    // Rate-limit tuning (rclone flags) — for backends like pCloud whose dynamic,
    // unpredictable rate limits otherwise cause endless retry storms.
    var tpsLimit: Int = 0               // --tpslimit: cap transactions/sec to stay under a backend's rate limit (0 = unlimited)
    var lowLevelRetries: Int = 0        // --low-level-retries: retries per low-level (per-chunk) op (0 = rclone default of 10)
    // Abort the whole sync once it has been continuously rate-limited for this
    // many stats cycles (~20s each) — so a remote that's hard-limiting doesn't
    // hammer forever. 0 = never auto-abort.
    var rateLimitAbortStrikes: Int = 8

    // Source-walk safety / link behaviour (Home Backup defaults)
    // These guard against the classic "walking into a mounted cloud at $HOME/.../Mounts/..." blowout
    // and let users restore symlinks/aliases without duplicating linked data.
    var oneFileSystem: Bool = false                 // --one-file-system: rclone refuses to cross a mount boundary at source
    var linksMode: LinksMode = .rcloneDefault       // --links / --copy-links / --skip-links — how symlinks are handled (rcloneDefault = no flag)
    var honorExcludeFromBackupAttr: Bool = false    // Pre-scan honors kCFURLIsExcludedFromBackupKey (Apple's per-item "don't back this up" flag)
    var followExternalSymlinks: Bool = false        // After main sync, back up symlink/alias targets that fall OUTSIDE the source and aren't covered by another sync
    var externalSymlinkTargetsRoot: String = "__external_symlink_targets__" // Subdir at destination where follow-once data lands
    /// Re-evict iCloud files the backup itself pulled down. See `SyncPreScan.Options.recordDatalessICloudItems`:
    /// the pre-scan records which items were `.notDownloaded` before the run, and the post-sync pass evicts
    /// exactly that set — so a backup of an offloaded iCloud tree doesn't leave the whole tree on disk, while
    /// files the user deliberately keeps downloaded stay downloaded.
    var evictMaterializedICloudFiles: Bool = false

    // Photos Backup-specific options
    var photosIncludePhotos: Bool = true
    var photosIncludeVideos: Bool = true
    var photosBackupOriginals: Bool = true
    var photosBackupEdited: Bool = true
    var photosExportMetadata: Bool = true // Export JSON sidecar files with favorites, albums, etc.
    var photosForceBackup: Bool = false // One-time flag to force re-export all files
    var photosSkipSizeCheck: Bool = false // Skip file size verification - just check if file exists
    var photosSyncDeletions: Bool = false // Sync deletions: remove files from destination if deleted from Photos library

    /// Recurring maintenance on top of the normal triggers: a periodic FULL
    /// backup (Photos) and a periodic integrity check (any sync type). Kept off
    /// `triggers` on purpose: the trigger machinery keeps one timer and one
    /// "last run" per sync, so a second interval would silently collide with
    /// the sync's own schedule.
    var maintenance: SyncMaintenance = SyncMaintenance()

    enum SyncType: String, Codable, CaseIterable {
        case copy = "Copy"
        case sync = "Sync"
        case move = "Move"
        case bisync = "BiSync"
        case photosBackup = "Photos Backup"

        var description: String {
            switch self {
            case .copy:
                return "Copy files (one-way, doesn't delete)"
            case .sync:
                return "Sync (one-way, deletes extra files at destination)"
            case .move:
                return "Move files (one-way, deletes source files after transfer)"
            case .bisync:
                return "BiSync (two-way sync, changes propagate both directions)"
            case .photosBackup:
                return "Export photos from Photos library to destination"
            }
        }

        var rcloneCommand: String {
            switch self {
            case .copy:
                return "copy"
            case .sync:
                return "sync"
            case .move:
                return "move"
            case .bisync:
                return "bisync"
            case .photosBackup:
                return "" // Not an rclone command - handled separately
            }
        }

        /// Whether this sync type uses a source path (Photos Backup doesn't - source is Photos library)
        var usesSourcePath: Bool {
            switch self {
            case .photosBackup:
                return false
            default:
                return true
            }
        }
    }

    enum SyncStatus: String, Codable, CaseIterable {
        case pending = "Pending"
        case running = "Running"
        case completed = "Completed"
        case failed = "Failed"
        case cancelled = "Cancelled"
        /// The run was stopped because the destination was throttling it into
        /// uselessness. Its own state rather than a flavour of `.failed`:
        /// nothing is broken, the destination just won't take the data right
        /// now, and the difference is what stops the app from reporting a
        /// throttled backup as a broken one.
        case rateLimited = "Rate Limited"
        /// The run was cut short before it could finish — the Mac slept, the
        /// app was quit or relaunched, the process died — so its result is
        /// UNKNOWN. Not `.failed`: nothing about the backup is known to be
        /// broken, and recording it as a failure was putting a red badge on
        /// every laptop sync that happened to be running when the lid closed,
        /// and feeding those into the failure streak that decides when to
        /// interrupt the owner. Same reasoning as `.rateLimited` above.
        case interrupted = "Interrupted"
    }

    /// How symlinks and macOS aliases in the source tree are handled.
    /// - preserve: store the link itself (rclone `--links`; symlinks become `.rclonelink` sidecar files,
    ///   macOS aliases are copied byte-for-byte as the small alias file they already are).
    ///   No linked data is transferred. The link is fully recoverable.
    /// - follow:   replace the link with a copy of its target's data (rclone `--copy-links`).
    ///   Loses the link itself; can multiply data size for shared targets.
    /// - skip:     silently ignore symlinks (rclone `--skip-links`). Lossy.
    ///
    /// Independent of this, `followExternalSymlinks` will back up TARGETS that fall outside the
    /// source tree and aren't covered by another scheduled sync — even when mode is `.preserve`.
    enum LinksMode: String, Codable, CaseIterable {
        /// No rclone link flag passed — preserves the historical default behaviour
        /// for syncs created before linksMode existed. Currently this means rclone
        /// silently skips symlinks with a warning.
        case rcloneDefault = "rcloneDefault"
        case preserve = "preserve"
        case follow = "follow"
        case skip = "skip"

        var description: String {
            switch self {
            case .rcloneDefault: return "Default (rclone behaviour, currently skips symlinks)"
            case .preserve:      return "Preserve links (recoverable, no data duplicated)"
            case .follow:        return "Follow links (copy target data, loses link)"
            case .skip:          return "Skip links entirely"
            }
        }
    }

    /// Conflict resolution strategy for BiSync
    enum BiSyncConflictResolve: String, Codable, CaseIterable {
        case newer = "newer"
        case older = "older"
        case larger = "larger"
        case smaller = "smaller"
        case path1 = "path1"  // Prefer source
        case path2 = "path2"  // Prefer destination

        var description: String {
            switch self {
            case .newer: return "Keep newer file"
            case .older: return "Keep older file"
            case .larger: return "Keep larger file"
            case .smaller: return "Keep smaller file"
            case .path1: return "Prefer Path 1"
            case .path2: return "Prefer Path 2"
            }
        }
    }

    init(
        id: UUID = UUID(),
        name: String,
        sourcePath: String,
        sourceRemote: String?,
        destinationPath: String,
        destinationRemote: String?,
        syncType: SyncType,
        triggers: [SyncTrigger],
        isEnabled: Bool = true,
        notifyOnSuccess: Bool = true,
        notifyOnFailure: Bool = true,
        lastRunDate: Date? = nil,
        lastRunStatus: SyncStatus? = nil,
        lastRunError: String? = nil,
        createdDate: Date = Date(),
        sourceBookmarkData: Data? = nil,
        destinationBookmarkData: Data? = nil,
        sourceVolumeRootBookmark: Data? = nil,
        sourceRelativePath: String? = nil,
        destinationVolumeRootBookmark: Data? = nil,
        destinationRelativePath: String? = nil,
        filters: [SyncFilter] = [],
        defaultFilterAction: DefaultFilterAction? = nil,
        maxAge: String? = nil,
        minAge: String? = nil,
        maxSize: String? = nil,
        minSize: String? = nil,
        applyDefaultExcludes: Bool = true,
        skipSparseFiles: Bool = true,
        autoVerifyRestores: Bool? = nil,
        backupDirEnabled: Bool = false,
        backupDirPath: String? = nil,
        backupDirUseDateSuffix: Bool = true,
        backupDirSizeLimit: String? = nil,
        backupDirDateFormat: String = "yyyy-MM-dd_HH-mm-ss",
        backupDirRetentionDays: Int? = nil,
        deleteGuardPolicy: BackupDeleteGuardPolicy = .default,
        bisyncInitialized: Bool = false,
        bisyncResync: Bool = false,
        bisyncConflictResolve: BiSyncConflictResolve = .newer,
        bisyncCheckSyncOnly: Bool = false,
        bisyncForce: Bool = false,
        bisyncMaxDelete: Int? = nil,
        bisyncCheckSync: Bool = true,
        bisyncResilient: Bool = false,
        bisyncBackupDir1Enabled: Bool = false,
        bisyncBackupDir1Path: String? = nil,
        bisyncBackupDir2Enabled: Bool = false,
        bisyncBackupDir2Path: String? = nil,
        photosIncludePhotos: Bool = true,
        photosIncludeVideos: Bool = true,
        photosBackupOriginals: Bool = true,
        photosBackupEdited: Bool = true,
        photosExportMetadata: Bool = true,
        fileChangeDebounceSeconds: Double = 300.0,
        photosForceBackup: Bool = false,
        photosSkipSizeCheck: Bool = false,
        photosSyncDeletions: Bool = false,
        useFastList: Bool = false,
        deleteExcluded: Bool = false,
        useSizeOnly: Bool = false,
        modifyWindow: String = "1s",
        ignoreChecksum: Bool = false,
        createEmptyDirs: Bool = false,
        tpsLimit: Int = 0,
        lowLevelRetries: Int = 0,
        rateLimitAbortStrikes: Int = 8,
        oneFileSystem: Bool = false,
        linksMode: LinksMode = .rcloneDefault,
        honorExcludeFromBackupAttr: Bool = false,
        followExternalSymlinks: Bool = false,
        externalSymlinkTargetsRoot: String = "__external_symlink_targets__",
        evictMaterializedICloudFiles: Bool = false,
        sourceIsFile: Bool = false,
        singleFileDestinationName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.sourcePath = sourcePath
        self.sourceRemote = sourceRemote
        self.sourceIsFile = sourceIsFile
        self.singleFileDestinationName = ScheduledSync.sanitizedFileName(singleFileDestinationName)
        self.destinationPath = destinationPath
        self.destinationRemote = destinationRemote
        self.syncType = syncType
        self.triggers = triggers
        self.isEnabled = isEnabled
        self.notifyOnSuccess = notifyOnSuccess
        self.notifyOnFailure = notifyOnFailure
        self.lastRunDate = lastRunDate
        self.lastRunStatus = lastRunStatus
        self.lastRunError = ScheduledSync.truncatedRunError(lastRunError)
        self.createdDate = createdDate
        self.sourceBookmarkData = sourceBookmarkData
        self.destinationBookmarkData = destinationBookmarkData
        self.sourceVolumeRootBookmark = sourceVolumeRootBookmark
        self.sourceRelativePath = sourceRelativePath
        self.destinationVolumeRootBookmark = destinationVolumeRootBookmark
        self.destinationRelativePath = destinationRelativePath
        self.filters = filters
        self.defaultFilterAction = defaultFilterAction
        self.maxAge = maxAge
        self.minAge = minAge
        self.maxSize = maxSize
        self.minSize = minSize
        self.applyDefaultExcludes = applyDefaultExcludes
        self.skipSparseFiles = skipSparseFiles
        self.autoVerifyRestores = autoVerifyRestores
        self.backupDirEnabled = backupDirEnabled
        self.backupDirPath = backupDirPath
        self.backupDirUseDateSuffix = backupDirUseDateSuffix
        self.backupDirSizeLimit = backupDirSizeLimit
        self.backupDirDateFormat = backupDirDateFormat
        self.backupDirRetentionDays = backupDirRetentionDays
        self.deleteGuardPolicy = deleteGuardPolicy
        self.bisyncInitialized = bisyncInitialized
        self.bisyncResync = bisyncResync
        self.bisyncConflictResolve = bisyncConflictResolve
        self.bisyncCheckSyncOnly = bisyncCheckSyncOnly
        self.bisyncForce = bisyncForce
        self.bisyncMaxDelete = bisyncMaxDelete
        self.bisyncCheckSync = bisyncCheckSync
        self.bisyncResilient = bisyncResilient
        self.bisyncBackupDir1Enabled = bisyncBackupDir1Enabled
        self.bisyncBackupDir1Path = bisyncBackupDir1Path
        self.bisyncBackupDir2Enabled = bisyncBackupDir2Enabled
        self.bisyncBackupDir2Path = bisyncBackupDir2Path
        self.photosIncludePhotos = photosIncludePhotos
        self.photosIncludeVideos = photosIncludeVideos
        self.photosBackupOriginals = photosBackupOriginals
        self.photosBackupEdited = photosBackupEdited
        self.photosExportMetadata = photosExportMetadata
        self.fileChangeDebounceSeconds = fileChangeDebounceSeconds
        self.photosForceBackup = photosForceBackup
        self.photosSkipSizeCheck = photosSkipSizeCheck
        self.photosSyncDeletions = photosSyncDeletions
        self.useFastList = useFastList
        self.deleteExcluded = deleteExcluded
        self.useSizeOnly = useSizeOnly
        self.modifyWindow = modifyWindow
        self.ignoreChecksum = ignoreChecksum
        self.createEmptyDirs = createEmptyDirs
        self.tpsLimit = tpsLimit
        self.lowLevelRetries = lowLevelRetries
        self.rateLimitAbortStrikes = rateLimitAbortStrikes
        self.oneFileSystem = oneFileSystem
        self.linksMode = linksMode
        self.honorExcludeFromBackupAttr = honorExcludeFromBackupAttr
        self.followExternalSymlinks = followExternalSymlinks
        self.externalSymlinkTargetsRoot = externalSymlinkTargetsRoot
        self.evictMaterializedICloudFiles = evictMaterializedICloudFiles
    }

    // Custom decoder to handle migration from old data formats
    // This allows loading syncs that don't have newer fields like backupDir*
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        // Required fields
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        sourcePath = try container.decode(String.self, forKey: .sourcePath)
        sourceRemote = try container.decodeIfPresent(String.self, forKey: .sourceRemote)
        destinationPath = try container.decode(String.self, forKey: .destinationPath)
        destinationRemote = try container.decodeIfPresent(String.self, forKey: .destinationRemote)
        syncType = try container.decode(SyncType.self, forKey: .syncType)
        triggers = try container.decode([SyncTrigger].self, forKey: .triggers)
        isEnabled = try container.decode(Bool.self, forKey: .isEnabled)
        notifyOnSuccess = try container.decode(Bool.self, forKey: .notifyOnSuccess)
        notifyOnFailure = try container.decode(Bool.self, forKey: .notifyOnFailure)
        lastRunDate = try container.decodeIfPresent(Date.self, forKey: .lastRunDate)
        lastRunStatus = try container.decodeIfPresent(SyncStatus.self, forKey: .lastRunStatus)
        // Absent for every sync persisted before this field existed — which is
        // exactly the population that is sitting at "Failed" with no visible
        // reason. nil reads as "we don't know why", which is honest.
        lastRunError = ScheduledSync.truncatedRunError(
            try container.decodeIfPresent(String.self, forKey: .lastRunError)
        )
        // Absent for every sync saved before the seven-day rule existed; an
        // empty streak is the right reading — nothing has failed yet as far
        // as this bookkeeping is concerned.
        failureStreak = try container.decodeIfPresent(SyncFailureStreak.self, forKey: .failureStreak)
            ?? SyncFailureStreak()
        createdDate = try container.decode(Date.self, forKey: .createdDate)

        // Optional bookmark fields
        sourceBookmarkData = try container.decodeIfPresent(Data.self, forKey: .sourceBookmarkData)
        destinationBookmarkData = try container.decodeIfPresent(Data.self, forKey: .destinationBookmarkData)
        sourceVolumeRootBookmark = try container.decodeIfPresent(Data.self, forKey: .sourceVolumeRootBookmark)
        sourceRelativePath = try container.decodeIfPresent(String.self, forKey: .sourceRelativePath)
        destinationVolumeRootBookmark = try container.decodeIfPresent(Data.self, forKey: .destinationVolumeRootBookmark)
        destinationRelativePath = try container.decodeIfPresent(String.self, forKey: .destinationRelativePath)

        // Filter fields with defaults for migration
        filters = try container.decodeIfPresent([SyncFilter].self, forKey: .filters) ?? []
        defaultFilterAction = try container.decodeIfPresent(DefaultFilterAction.self, forKey: .defaultFilterAction)
        maxAge = try container.decodeIfPresent(String.self, forKey: .maxAge)
        minAge = try container.decodeIfPresent(String.self, forKey: .minAge)
        maxSize = try container.decodeIfPresent(String.self, forKey: .maxSize)
        minSize = try container.decodeIfPresent(String.self, forKey: .minSize)

        // Backup directory fields with defaults for migration
        applyDefaultExcludes = try container.decodeIfPresent(Bool.self, forKey: .applyDefaultExcludes) ?? true
        skipSparseFiles = try container.decodeIfPresent(Bool.self, forKey: .skipSparseFiles) ?? true
        // No `?? default` on purpose: absent means "no explicit choice", which
        // is what makes `autoVerifyEnabled` fall through to the destination rule.
        autoVerifyRestores = try container.decodeIfPresent(Bool.self, forKey: .autoVerifyRestores)
        backupDirEnabled = try container.decodeIfPresent(Bool.self, forKey: .backupDirEnabled) ?? false
        backupDirPath = try container.decodeIfPresent(String.self, forKey: .backupDirPath)
        backupDirUseDateSuffix = try container.decodeIfPresent(Bool.self, forKey: .backupDirUseDateSuffix) ?? true
        backupDirSizeLimit = try container.decodeIfPresent(String.self, forKey: .backupDirSizeLimit)
        backupDirDateFormat = try container.decodeIfPresent(String.self, forKey: .backupDirDateFormat) ?? "yyyy-MM-dd_HH-mm-ss"
        backupDirRetentionDays = try container.decodeIfPresent(Int.self, forKey: .backupDirRetentionDays)
        // Migrated syncs get the ARMED default, not the off value the other
        // migrations use. See the property's doc comment: the syncs that
        // predate the guard are the ones with the most to lose, and the
        // defaults are tuned not to fire on healthy runs.
        deleteGuardPolicy = try container.decodeIfPresent(BackupDeleteGuardPolicy.self, forKey: .deleteGuardPolicy) ?? .default

        // BiSync fields with defaults for migration
        // Handle legacy bisyncResyncRequired → if it was true, the sync was already initialized
        if let legacyResync = try container.decodeIfPresent(Bool.self, forKey: .bisyncResyncRequired) {
            bisyncInitialized = legacyResync  // Old true meant "already ran", so initialized
        } else {
            bisyncInitialized = try container.decodeIfPresent(Bool.self, forKey: .bisyncInitialized) ?? false
        }
        bisyncResync = try container.decodeIfPresent(Bool.self, forKey: .bisyncResync) ?? false
        bisyncConflictResolve = try container.decodeIfPresent(BiSyncConflictResolve.self, forKey: .bisyncConflictResolve) ?? .newer
        bisyncCheckSyncOnly = try container.decodeIfPresent(Bool.self, forKey: .bisyncCheckSyncOnly) ?? false
        bisyncForce = try container.decodeIfPresent(Bool.self, forKey: .bisyncForce) ?? false
        bisyncMaxDelete = try container.decodeIfPresent(Int.self, forKey: .bisyncMaxDelete)
        bisyncCheckSync = try container.decodeIfPresent(Bool.self, forKey: .bisyncCheckSync) ?? true
        bisyncResilient = try container.decodeIfPresent(Bool.self, forKey: .bisyncResilient) ?? false
        bisyncBackupDir1Enabled = try container.decodeIfPresent(Bool.self, forKey: .bisyncBackupDir1Enabled) ?? false
        bisyncBackupDir1Path = try container.decodeIfPresent(String.self, forKey: .bisyncBackupDir1Path)
        bisyncBackupDir2Enabled = try container.decodeIfPresent(Bool.self, forKey: .bisyncBackupDir2Enabled) ?? false
        bisyncBackupDir2Path = try container.decodeIfPresent(String.self, forKey: .bisyncBackupDir2Path)

        // File change debounce with default for migration
        fileChangeDebounceSeconds = try container.decodeIfPresent(Double.self, forKey: .fileChangeDebounceSeconds) ?? 300.0

        // Photos Backup fields with defaults for migration
        photosIncludePhotos = try container.decodeIfPresent(Bool.self, forKey: .photosIncludePhotos) ?? true
        photosIncludeVideos = try container.decodeIfPresent(Bool.self, forKey: .photosIncludeVideos) ?? true
        photosBackupOriginals = try container.decodeIfPresent(Bool.self, forKey: .photosBackupOriginals) ?? true
        photosBackupEdited = try container.decodeIfPresent(Bool.self, forKey: .photosBackupEdited) ?? true
        photosExportMetadata = try container.decodeIfPresent(Bool.self, forKey: .photosExportMetadata) ?? true
        photosForceBackup = try container.decodeIfPresent(Bool.self, forKey: .photosForceBackup) ?? false
        maintenance = try container.decodeIfPresent(SyncMaintenance.self, forKey: .maintenance) ?? SyncMaintenance()
        photosSkipSizeCheck = try container.decodeIfPresent(Bool.self, forKey: .photosSkipSizeCheck) ?? false
        photosSyncDeletions = try container.decodeIfPresent(Bool.self, forKey: .photosSyncDeletions) ?? false

        useFastList = try container.decodeIfPresent(Bool.self, forKey: .useFastList) ?? false
        deleteExcluded = try container.decodeIfPresent(Bool.self, forKey: .deleteExcluded) ?? false
        useSizeOnly = try container.decodeIfPresent(Bool.self, forKey: .useSizeOnly) ?? false
        // Default "1s" preserves the global behaviour from before these were per-sync options
        modifyWindow = try container.decodeIfPresent(String.self, forKey: .modifyWindow) ?? "1s"
        ignoreChecksum = try container.decodeIfPresent(Bool.self, forKey: .ignoreChecksum) ?? false
        createEmptyDirs = try container.decodeIfPresent(Bool.self, forKey: .createEmptyDirs) ?? false
        // Rate-limit tuning — default OFF (0) for tps/retries so migrated syncs
        // behave identically; abort-strikes defaults to 8 so the safety cutoff
        // applies to existing syncs too (only fires on SUSTAINED rate limiting).
        tpsLimit = try container.decodeIfPresent(Int.self, forKey: .tpsLimit) ?? 0
        lowLevelRetries = try container.decodeIfPresent(Int.self, forKey: .lowLevelRetries) ?? 0
        rateLimitAbortStrikes = try container.decodeIfPresent(Int.self, forKey: .rateLimitAbortStrikes) ?? 8

        // Source-walk safety / link behaviour — all default OFF so existing syncs are byte-identical
        // to their previous behaviour. The Home Backup template explicitly sets safer values.
        oneFileSystem = try container.decodeIfPresent(Bool.self, forKey: .oneFileSystem) ?? false
        // .rcloneDefault for migrated syncs = no link flag at all (matches historical behaviour).
        // .preserve is the recommended value for new syncs but only takes effect when explicitly set
        // (Home Backup template, or user-chosen in the editor).
        linksMode = try container.decodeIfPresent(LinksMode.self, forKey: .linksMode) ?? .rcloneDefault
        honorExcludeFromBackupAttr = try container.decodeIfPresent(Bool.self, forKey: .honorExcludeFromBackupAttr) ?? false
        followExternalSymlinks = try container.decodeIfPresent(Bool.self, forKey: .followExternalSymlinks) ?? false
        externalSymlinkTargetsRoot = try container.decodeIfPresent(String.self, forKey: .externalSymlinkTargetsRoot) ?? "__external_symlink_targets__"
        // OFF for migrated syncs: eviction removes local file data, so it only ever
        // happens because someone asked for it (template or editor), never by upgrade.
        evictMaterializedICloudFiles = try container.decodeIfPresent(Bool.self, forKey: .evictMaterializedICloudFiles) ?? false
        // Absent means "directory", which is what every sync saved before
        // single-file jobs existed actually is.
        sourceIsFile = try container.decodeIfPresent(Bool.self, forKey: .sourceIsFile) ?? false
        // Absent means "keep the source's name" — the behaviour of every
        // single-file sync saved before renaming existed.
        singleFileDestinationName = ScheduledSync.sanitizedFileName(
            try container.decodeIfPresent(String.self, forKey: .singleFileDestinationName)
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, sourcePath, sourceRemote, destinationPath, destinationRemote
        case syncType, triggers, isEnabled, notifyOnSuccess, notifyOnFailure
        case lastRunDate, lastRunStatus, lastRunError, failureStreak, createdDate
        case sourceBookmarkData, destinationBookmarkData
        case sourceVolumeRootBookmark, sourceRelativePath
        case destinationVolumeRootBookmark, destinationRelativePath
        case filters, defaultFilterAction
        case maxAge, minAge, maxSize, minSize
        case applyDefaultExcludes
        case skipSparseFiles
        case autoVerifyRestores
        case backupDirEnabled, backupDirPath, backupDirUseDateSuffix
        case backupDirSizeLimit, backupDirDateFormat, backupDirRetentionDays
        case deleteGuardPolicy
        case bisyncResyncRequired, bisyncInitialized, bisyncResync, bisyncConflictResolve
        case bisyncCheckSyncOnly, bisyncForce
        case bisyncMaxDelete, bisyncCheckSync, bisyncResilient
        case bisyncBackupDir1Enabled, bisyncBackupDir1Path
        case bisyncBackupDir2Enabled, bisyncBackupDir2Path
        case fileChangeDebounceSeconds
        case photosIncludePhotos, photosIncludeVideos
        case photosBackupOriginals, photosBackupEdited, photosExportMetadata
        case photosForceBackup, photosSkipSizeCheck, photosSyncDeletions
        case useFastList, deleteExcluded, useSizeOnly, modifyWindow, ignoreChecksum, createEmptyDirs
        case tpsLimit, lowLevelRetries, rateLimitAbortStrikes
        case oneFileSystem, linksMode, honorExcludeFromBackupAttr
        case followExternalSymlinks, externalSymlinkTargetsRoot
        case evictMaterializedICloudFiles
        case sourceIsFile, singleFileDestinationName
        case maintenance
    }

    // Custom encode to skip legacy bisyncResyncRequired key (only needed for decoding)
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(sourcePath, forKey: .sourcePath)
        try container.encodeIfPresent(sourceRemote, forKey: .sourceRemote)
        try container.encode(destinationPath, forKey: .destinationPath)
        try container.encodeIfPresent(destinationRemote, forKey: .destinationRemote)
        try container.encode(syncType, forKey: .syncType)
        try container.encode(triggers, forKey: .triggers)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(notifyOnSuccess, forKey: .notifyOnSuccess)
        try container.encode(notifyOnFailure, forKey: .notifyOnFailure)
        try container.encodeIfPresent(lastRunDate, forKey: .lastRunDate)
        try container.encodeIfPresent(lastRunStatus, forKey: .lastRunStatus)
        try container.encodeIfPresent(lastRunError, forKey: .lastRunError)
        try container.encode(failureStreak, forKey: .failureStreak)
        try container.encode(createdDate, forKey: .createdDate)
        try container.encodeIfPresent(sourceBookmarkData, forKey: .sourceBookmarkData)
        try container.encodeIfPresent(destinationBookmarkData, forKey: .destinationBookmarkData)
        try container.encodeIfPresent(sourceVolumeRootBookmark, forKey: .sourceVolumeRootBookmark)
        try container.encodeIfPresent(sourceRelativePath, forKey: .sourceRelativePath)
        try container.encodeIfPresent(destinationVolumeRootBookmark, forKey: .destinationVolumeRootBookmark)
        try container.encodeIfPresent(destinationRelativePath, forKey: .destinationRelativePath)
        try container.encode(filters, forKey: .filters)
        try container.encodeIfPresent(defaultFilterAction, forKey: .defaultFilterAction)
        try container.encodeIfPresent(maxAge, forKey: .maxAge)
        try container.encodeIfPresent(minAge, forKey: .minAge)
        try container.encodeIfPresent(maxSize, forKey: .maxSize)
        try container.encodeIfPresent(minSize, forKey: .minSize)
        try container.encode(applyDefaultExcludes, forKey: .applyDefaultExcludes)
        try container.encode(skipSparseFiles, forKey: .skipSparseFiles)
        try container.encodeIfPresent(autoVerifyRestores, forKey: .autoVerifyRestores)
        try container.encode(backupDirEnabled, forKey: .backupDirEnabled)
        try container.encodeIfPresent(backupDirPath, forKey: .backupDirPath)
        try container.encode(backupDirUseDateSuffix, forKey: .backupDirUseDateSuffix)
        try container.encodeIfPresent(backupDirSizeLimit, forKey: .backupDirSizeLimit)
        try container.encode(backupDirDateFormat, forKey: .backupDirDateFormat)
        try container.encodeIfPresent(backupDirRetentionDays, forKey: .backupDirRetentionDays)
        try container.encode(deleteGuardPolicy, forKey: .deleteGuardPolicy)
        // Note: bisyncResyncRequired is NOT encoded (legacy key for migration only)
        try container.encode(bisyncInitialized, forKey: .bisyncInitialized)
        try container.encode(bisyncResync, forKey: .bisyncResync)
        try container.encode(bisyncConflictResolve, forKey: .bisyncConflictResolve)
        try container.encode(bisyncCheckSyncOnly, forKey: .bisyncCheckSyncOnly)
        try container.encode(bisyncForce, forKey: .bisyncForce)
        try container.encodeIfPresent(bisyncMaxDelete, forKey: .bisyncMaxDelete)
        try container.encode(bisyncCheckSync, forKey: .bisyncCheckSync)
        try container.encode(bisyncResilient, forKey: .bisyncResilient)
        try container.encode(bisyncBackupDir1Enabled, forKey: .bisyncBackupDir1Enabled)
        try container.encodeIfPresent(bisyncBackupDir1Path, forKey: .bisyncBackupDir1Path)
        try container.encode(bisyncBackupDir2Enabled, forKey: .bisyncBackupDir2Enabled)
        try container.encodeIfPresent(bisyncBackupDir2Path, forKey: .bisyncBackupDir2Path)
        try container.encode(fileChangeDebounceSeconds, forKey: .fileChangeDebounceSeconds)
        try container.encode(photosIncludePhotos, forKey: .photosIncludePhotos)
        try container.encode(photosIncludeVideos, forKey: .photosIncludeVideos)
        try container.encode(photosBackupOriginals, forKey: .photosBackupOriginals)
        try container.encode(photosBackupEdited, forKey: .photosBackupEdited)
        try container.encode(photosExportMetadata, forKey: .photosExportMetadata)
        try container.encode(photosForceBackup, forKey: .photosForceBackup)
        try container.encode(photosSkipSizeCheck, forKey: .photosSkipSizeCheck)
        try container.encode(photosSyncDeletions, forKey: .photosSyncDeletions)
        try container.encode(maintenance, forKey: .maintenance)
        try container.encode(useFastList, forKey: .useFastList)
        try container.encode(deleteExcluded, forKey: .deleteExcluded)
        try container.encode(useSizeOnly, forKey: .useSizeOnly)
        try container.encode(modifyWindow, forKey: .modifyWindow)
        try container.encode(ignoreChecksum, forKey: .ignoreChecksum)
        try container.encode(createEmptyDirs, forKey: .createEmptyDirs)
        try container.encode(tpsLimit, forKey: .tpsLimit)
        try container.encode(lowLevelRetries, forKey: .lowLevelRetries)
        try container.encode(rateLimitAbortStrikes, forKey: .rateLimitAbortStrikes)
        try container.encode(oneFileSystem, forKey: .oneFileSystem)
        try container.encode(linksMode, forKey: .linksMode)
        try container.encode(honorExcludeFromBackupAttr, forKey: .honorExcludeFromBackupAttr)
        try container.encode(followExternalSymlinks, forKey: .followExternalSymlinks)
        try container.encode(externalSymlinkTargetsRoot, forKey: .externalSymlinkTargetsRoot)
        try container.encode(evictMaterializedICloudFiles, forKey: .evictMaterializedICloudFiles)
        try container.encode(sourceIsFile, forKey: .sourceIsFile)
        try container.encodeIfPresent(singleFileDestinationName, forKey: .singleFileDestinationName)
    }

    var sourceDescription: String {
        if let remote = sourceRemote {
            return "\(remote):\(sourcePath)"
        } else {
            return "Local: \(sourcePath)"
        }
    }

    var destinationDescription: String {
        if let remote = destinationRemote {
            return "\(remote):\(destinationPath)"
        } else {
            return "Local: \(destinationPath)"
        }
    }

    // MARK: - Single-file jobs

    /// True when this sync really is a one-file job — the flag is set AND the
    /// sync type can express one.
    ///
    /// Everything that changes behaviour reads THIS, never `sourceIsFile`, so
    /// a record that somehow carries the flag on a `.sync` still runs as the
    /// directory mirror it is described as in the UI rather than silently
    /// becoming something else.
    var effectiveSingleFile: Bool {
        sourceIsFile && (syncType == .copy || syncType == .move)
    }

    /// The directory that contains `sourcePath`, in whatever form the endpoint
    /// takes ("remote:dir" or a local path). nil unless this is a single-file
    /// job.
    ///
    /// This is the split rclone's own CLI performs when you hand `copyto` a
    /// file: the Fs is the containing directory and the file is addressed by
    /// its name within it. Doing it here means the run never has to enumerate
    /// the directory to find one known file.
    var singleFileSourceDirectoryFs: String? {
        guard effectiveSingleFile else { return nil }
        let (dir, _) = Self.splitParent(sourcePath)
        if let remote = sourceRemote {
            return "\(remote):\(dir)"
        }
        return dir
    }

    /// The file's own name within `singleFileSourceDirectoryFs`.
    var singleFileName: String? {
        guard effectiveSingleFile else { return nil }
        let (_, name) = Self.splitParent(sourcePath)
        return name.isEmpty ? nil : name
    }

    /// The name the file is written under at the destination — the owner's
    /// "Save as" if they set one, otherwise the source's own name.
    ///
    /// Everything that writes reads THIS, never `singleFileDestinationName`
    /// directly, so an empty or whitespace-only field can only ever mean "keep
    /// the source name" and never "write a file called nothing".
    var singleFileDestinationFileName: String? {
        guard let source = singleFileName else { return nil }
        return Self.sanitizedFileName(singleFileDestinationName) ?? source
    }

    /// Reduces a "Save as" entry to a bare filename, or nil when there is
    /// nothing usable left.
    ///
    /// Only the last path component survives. The destination FOLDER is what
    /// the user granted and what the pre-flight write probe checks; a `/` in
    /// this field would send the write somewhere neither of those covers, and
    /// silently — so it is stripped here as well as refused in the editor.
    /// `.` and `..` are dropped for the same reason.
    static func sanitizedFileName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let lastComponent = raw.split(separator: "/").last.map(String.init) ?? ""
        let trimmed = lastComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return nil }
        return trimmed
    }

    /// Splits a path into (containing directory, last component) without
    /// touching the filesystem.
    ///
    /// `URL(fileURLWithPath:)` is deliberately not used: remote paths
    /// ("photos/2024/img.heic") are not file URLs, and on the local side
    /// `standardizedFileURL` would resolve symlinks and `..` in a path the
    /// user's bookmark was granted against verbatim.
    static func splitParent(_ path: String) -> (directory: String, name: String) {
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let slash = trimmed.lastIndex(of: "/") else {
            // No separator at all: a bare name at the remote's root.
            return ("", trimmed)
        }
        let name = String(trimmed[trimmed.index(after: slash)...])
        var dir = String(trimmed[trimmed.startIndex..<slash])
        // An absolute local path whose parent is the filesystem root collapses
        // to "" here; rclone needs "/".
        if dir.isEmpty && trimmed.hasPrefix("/") { dir = "/" }
        return (dir, name)
    }

    // Convert filters to rclone _filter JSON format
    func getRcloneFilterDict() -> [String: Any]? {
        var filterDict: [String: Any] = [:]

        // Same builder the copyable CLI string uses, so the two cannot drift.
        let rules = filterRules()
        if !rules.isEmpty {
            filterDict["FilterRule"] = rules
        }

        // Add age filters
        if let maxAge = maxAge, !maxAge.isEmpty {
            filterDict["MaxAge"] = maxAge
        }
        if let minAge = minAge, !minAge.isEmpty {
            filterDict["MinAge"] = minAge
        }

        // Add size filters
        if let maxSize = maxSize, !maxSize.isEmpty {
            filterDict["MaxSize"] = maxSize
        }
        if let minSize = minSize, !minSize.isEmpty {
            filterDict["MinSize"] = minSize
        }

        return filterDict.isEmpty ? nil : filterDict
    }

    // MARK: - rclone CLI representation

    /// Quotes a value for a POSIX shell.
    ///
    /// Single quotes, not double: the strings going through here are filesystem
    /// paths and rclone filter patterns, and a double-quoted `$`, backtick or
    /// backslash is still live to the shell. Filter patterns routinely contain
    /// `*` and `$`. The only character single quotes can't carry is `'`, spliced
    /// here the standard way — close, escape, reopen.
    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The rclone Fs string for a LOCAL path under a given links mode.
    ///
    /// Lives here, in the file every target compiles, because
    /// `ScheduledSyncManager.localFsString` — which is what the real job uses —
    /// delegates to it. The link flags have to be pinned on the backend rather
    /// than passed globally (see the long note at the `linksMode` block in
    /// `ScheduledSyncManager.executeSync`), and a command string that showed
    /// `--links` while the job sent a connection string would be describing a
    /// different run.
    static func localFsString(path: String, linksMode: LinksMode) -> String {
        guard linksMode != .rcloneDefault else { return path }
        let opts = "copy_links=\(linksMode == .follow),"
            + "links=\(linksMode == .preserve),"
            + "skip_links=\(linksMode == .skip)"
        return ":local,\(opts):\(path)"
    }

    /// Source as rclone addresses it, links mode included.
    ///
    /// Distinct from `sourceFsString` in `BackupRunRecorder`, which is the
    /// plain "remote:path" the catalog records: this one carries the `:local,…`
    /// connection string that pins symlink handling, because that is what the
    /// job actually sends.
    private var sourceCommandFs: String {
        if let remote = sourceRemote { return "\(remote):\(sourcePath)" }
        return Self.localFsString(path: sourcePath, linksMode: linksMode)
    }

    /// Destination as rclone addresses it, links mode included.
    private var destinationCommandFs: String {
        if let remote = destinationRemote { return "\(remote):\(destinationPath)" }
        return Self.localFsString(path: destinationPath, linksMode: linksMode)
    }

    /// The rclone CLI command equivalent to what this sync actually runs.
    ///
    /// This is a command the user is expected to PASTE INTO A SHELL, so every
    /// flag here has to be a real rclone flag, in a form rclone's parser
    /// accepts, carrying the value the job actually sends. Three things were
    /// wrong with the previous version and each of them made the pasted command
    /// fail or lie:
    ///
    ///   * `--no-fast-list` is not an rclone flag. It doesn't exist in any
    ///     version. `--fast-list` is a plain bool, so "off" is
    ///     `--fast-list=false`, which is what the job's `UseListR: false`
    ///     means.
    ///   * `--config "path"` was rejected in practice; `--config=path` is the
    ///     unambiguous form. Every flag below now uses `=`, so nothing depends
    ///     on how the next token is parsed.
    ///   * `--retries 5 --multi-thread-streams 1` described neither the app nor
    ///     rclone: the RC process sets `RCLONE_MULTI_THREAD_STREAMS=0` and
    ///     never touches `Retries`. The first is now reported accurately and
    ///     the second is gone rather than invented.
    ///
    /// - Parameters:
    ///   - transfers: from `SyncConcurrencyPolicy`, so the command shown is the
    ///     command that ran.
    ///   - checkers: likewise.
    ///   - defaultExcludePatterns: `DefaultSyncExcludes.syncFilters` when
    ///     `applyDefaultExcludes` is on, empty otherwise. Passed in rather than
    ///     read here for the same reason as the two above: this file is
    ///     compiled into the widget, watch, share and file-provider targets and
    ///     `DefaultSyncExcludes` is not a member of them.
    func generateRcloneCommand(
        transfers: Int = 2,
        checkers: Int = 4,
        defaultExcludePatterns: [String] = []
    ) -> String {
        // SUBCOMMAND AND OPERANDS FIRST, flags after.
        //
        // rclone is a cobra CLI, and a flag only parses once the command that
        // declares it has been identified. `--resync`, `--conflict-resolve`,
        // `--check-sync` and `--backup-dir1`/`2` belong to `bisync`, so
        // `rclone --resync bisync src dst` dies with cobra's generic
        // `unknown command "src" for "rclone"` — the same unhelpful line an
        // unrecognised GLOBAL flag produces, which is why a command containing
        // `--no-fast-list` looked like a `--config` problem. Leading with the
        // subcommand makes every flag below parse identically whether it is
        // global or command-local.
        var args: [String] = ["rclone"]

        // A single-file job is rclone's own file form: no walk, no filters, no
        // delete guard. `copyto`/`moveto` name the file on both sides — and the
        // destination name is the owner's "Save as" when they set one, which is
        // exactly what `copyto`'s second operand is for.
        let singleFile = effectiveSingleFile ? singleFileDestinationFileName : nil

        if let name = singleFile {
            args.append(syncType == .move ? "moveto" : "copyto")
            args.append(Self.shellQuoted(sourceCommandFs))
            let destinationFile = destinationPath.hasSuffix("/")
                ? "\(destinationPath)\(name)"
                : "\(destinationPath)/\(name)"
            if let remote = destinationRemote {
                args.append(Self.shellQuoted("\(remote):\(destinationFile)"))
            } else {
                args.append(Self.shellQuoted(Self.localFsString(path: destinationFile, linksMode: linksMode)))
            }
        } else {
            args.append(syncType.rcloneCommand)
            args.append(Self.shellQuoted(sourceCommandFs))
            args.append(Self.shellQuoted(destinationCommandFs))
        }

        // Config path — it decides what the remote names in the operands mean.
        args.append("--config=\(Self.shellQuoted(Rclone.getInstance().configPath.path))")

        args.append("--stats-one-line")
        args.append("-P")
        args.append("--transfers=\(transfers)")
        args.append("--checkers=\(checkers)")
        // The RC process runs with RCLONE_MULTI_THREAD_STREAMS=0.
        args.append("--multi-thread-streams=0")
        args.append("--list-cutoff=\(Self.listCutoffForDisplay)")

        if !modifyWindow.isEmpty {
            args.append("--modify-window=\(Self.shellQuoted(modifyWindow))")
        }

        // Shown both ways: the job sends UseListR explicitly in either
        // direction, so omitting the flag when it's off would misrepresent the
        // run as taking rclone's default rather than the owner's setting.
        args.append(useFastList ? "--fast-list" : "--fast-list=false")

        if useSizeOnly { args.append("--size-only") }
        if ignoreChecksum { args.append("--ignore-checksum") }
        if createEmptyDirs { args.append("--create-empty-src-dirs") }
        if oneFileSystem { args.append("--one-file-system") }
        if tpsLimit > 0 { args.append("--tpslimit=\(tpsLimit)") }
        if lowLevelRetries > 0 { args.append("--low-level-retries=\(lowLevelRetries)") }

        // Link handling rides on the local Fs as a connection string (see
        // `localFsString`), not on a global flag, so there is nothing to add
        // here — the operands above carry it.

        // Everything from here is about selecting files out of a tree, and a
        // single-file job has no tree. rclone's `copyto` on a file resolves the
        // object directly and never consults a filter, so printing one would
        // describe a rule set that has no effect on the run.
        if singleFile != nil {
            return args.joined(separator: " ")
        }

        // Path filters. The user's own rules first — rclone takes the FIRST
        // matching rule — then the built-in exclusions, then the catch-all.
        // Same order the job builds `_filter` in.
        for rule in filterRules(defaultExcludePatterns: defaultExcludePatterns) {
            args.append("--filter=\(Self.shellQuoted(rule))")
        }

        if let maxAge, !maxAge.isEmpty { args.append("--max-age=\(Self.shellQuoted(maxAge))") }
        if let minAge, !minAge.isEmpty { args.append("--min-age=\(Self.shellQuoted(minAge))") }
        if let maxSize, !maxSize.isEmpty { args.append("--max-size=\(Self.shellQuoted(maxSize))") }
        if let minSize, !minSize.isEmpty { args.append("--min-size=\(Self.shellQuoted(minSize))") }

        // --delete-excluded only does anything for a command that deletes.
        if deleteExcluded, syncType == .sync || syncType == .move {
            args.append("--delete-excluded")
        }

        if backupDirEnabled, let backupPath = getFullBackupDirPath() {
            let backupDir = destinationRemote.map { "\($0):\(backupPath)" } ?? backupPath
            args.append("--backup-dir=\(Self.shellQuoted(backupDir))")
        }

        // Delete-guard brakes that are knowable without a run. The ratio brake
        // is deliberately absent: it is converted to a count from the
        // destination's CURRENT file count at submit time, so there is no
        // honest number to print here.
        if syncType == .sync, deleteGuardPolicy.isEnabled {
            if deleteGuardPolicy.maxDeletedFiles > 0 {
                args.append("--max-delete=\(deleteGuardPolicy.maxDeletedFiles)")
            }
            if let size = deleteGuardPolicy.maxDeletedSize, !size.isEmpty {
                args.append("--max-delete-size=\(Self.shellQuoted(size))")
            }
        }

        if syncType == .bisync {
            if !bisyncInitialized || bisyncResync { args.append("--resync") }
            args.append(bisyncCheckSync ? "--check-sync=true" : "--check-sync=false")
            args.append("--conflict-resolve=\(bisyncConflictResolve.rawValue)")
            if bisyncForce { args.append("--force") }
            if bisyncResilient { args.append("--resilient") }
            if let maxDelete = bisyncMaxDelete { args.append("--max-delete=\(maxDelete)") }
            if bisyncBackupDir1Enabled, let dir = bisyncBackupDir1Path, !dir.isEmpty {
                args.append("--backup-dir1=\(Self.shellQuoted(dir))")
            }
            if bisyncBackupDir2Enabled, let dir = bisyncBackupDir2Path, !dir.isEmpty {
                args.append("--backup-dir2=\(Self.shellQuoted(dir))")
            }
        }

        return args.joined(separator: " ")
    }

    /// `--list-cutoff` value the job pins per-request. Mirrors
    /// `ScheduledSyncManager.listCutoff`, which can't be referenced from the
    /// targets that compile this file.
    static let listCutoffForDisplay = 100_000

    /// Enter Space's own state inside a synced tree: backup run manifests
    /// (`<destination>/.enterspace/manifests/`) and the Music, Theater and
    /// Photos caches in `<folder>/.enterspace/`. ALWAYS the first rule of every
    /// run, ahead of the user's own includes, and independent of
    /// `applyDefaultExcludes`, because it is not a preference: without it every
    /// `sync` deleted the destination's manifests (moving them into that run's
    /// backup dir), so a catalog rebuilt from the destination held one run.
    ///
    /// Unanchored on purpose: rclone matches it at any depth INCLUDING the
    /// root. `**/.enterspace/**` would not match a top-level `.enterspace`.
    /// Note `--delete-excluded` still deletes excluded destination files —
    /// rclone has no protect rule — which `BackupRunRecorder` repairs by
    /// reclaiming displaced manifests after each run.
    ///
    /// Lives here rather than in `DefaultSyncExcludes`: this file also compiles
    /// into the File Provider targets, which do not include that one.
    static let appStateRule = "- .enterspace/**"

    /// True when `relativePath` is inside an `.enterspace` folder at any depth.
    static func isAppState(_ relativePath: String) -> Bool {
        relativePath.split(separator: "/").contains(".enterspace")
    }

    /// The full ordered filter rule list for a run: `appStateRule`, then user
    /// rules, then the built-in exclusions, then the catch-all.
    ///
    /// One definition shared by the CLI string and by `getRcloneFilterDict`, so
    /// the command a user copies cannot describe a different rule set from the
    /// one the job sends.
    func filterRules(defaultExcludePatterns: [String] = []) -> [String] {
        var rules: [String] = []
        for filter in filters where !filter.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rules.append(filter.rcloneRule)
        }
        for pattern in defaultExcludePatterns {
            rules.append(SyncFilter(type: .exclude, pattern: pattern).rcloneRule)
        }
        // The catch-all is last or it is nothing: rclone stops at the first
        // matching rule, and a `- **` ahead of the user's includes would
        // exclude the very files they named.
        if let defaultAction = defaultFilterAction, !rules.isEmpty {
            rules.append(defaultAction.rcloneRule)
        }
        // First, before anything the user wrote: rclone takes the first
        // matching rule, so a user `+ **` must not reach our own state.
        return [Self.appStateRule] + rules
    }

    // Validate age filter format (e.g., "1.5h", "30d")
    static func validateAgeFilter(_ value: String) -> Bool {
        let pattern = "^[0-9]+(\\.[0-9]+)?(ms|s|m|h|d|w|M|y)$"
        return value.range(of: pattern, options: .regularExpression) != nil
    }

    // Validate size filter format (e.g., "100M", "1.5G")
    static func validateSizeFilter(_ value: String) -> Bool {
        let pattern = "^[0-9]+(\\.[0-9]+)?[BKMGTP]$"
        return value.range(of: pattern, options: .regularExpression) != nil
    }

    // MARK: - Last-Run Error

    /// Cap on `lastRunError`. The whole `scheduledSyncs` array is ONE
    /// UserDefaults blob — already ~79 KB for 21 syncs — and rclone's detailed
    /// error text concatenates one line per failed file, so an unbounded field
    /// would grow the blob by megabytes on a bad night. 600 characters holds
    /// the summary plus the first couple of concrete failures, which is what a
    /// user actually reads; the full text stays on `SyncExecution`.
    static let maxLastRunErrorLength = 600

    /// Normalises and length-caps a run-error string. Empty/whitespace-only
    /// input becomes nil so "no error" has exactly one representation.
    static func truncatedRunError(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count > maxLastRunErrorLength else { return trimmed }
        return String(trimmed.prefix(maxLastRunErrorLength)) + "…"
    }

    // MARK: - Backup Directory Helpers

    /// Get the full backup directory path with date suffix if enabled
    /// This returns the path that will be used for --backup-dir
    func getFullBackupDirPath(forDate date: Date = Date()) -> String? {
        guard backupDirEnabled, let basePath = backupDirPath, !basePath.isEmpty else {
            return nil
        }

        if backupDirUseDateSuffix {
            let formatter = DateFormatter()
            formatter.dateFormat = backupDirDateFormat
            let dateSuffix = formatter.string(from: date)

            // Combine base path with date suffix
            let normalizedBase = basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath
            return "\(normalizedBase)/\(dateSuffix)"
        } else {
            return basePath
        }
    }

    /// Get the base backup directory path (without date suffix)
    func getBackupDirBasePath() -> String? {
        guard backupDirEnabled, let basePath = backupDirPath, !basePath.isEmpty else {
            return nil
        }
        return basePath
    }

    /// Sanitized per-destination namespace for version storage under a shared
    /// base like ".previous-versions". Multiple syncs pointing their backup
    /// dir at the SAME directory collide: same-second runs merge into one
    /// timestamp dir, Time Portal attributes every snapshot to every sync
    /// (wrong restore mapping), and one sync's size-limit cleanup deletes the
    /// other's versions. Namespacing by destination keeps each sync's
    /// snapshots in its own subdirectory — deterministic across devices
    /// (destinations are unique per sync by construction).
    static func backupDirNamespace(forDestinationPath destinationPath: String, fallback: String) -> String {
        let trimmed = destinationPath.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        let raw = trimmed.isEmpty ? fallback : trimmed
        let sanitized = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespaces)
        return sanitized.isEmpty ? "backup" : sanitized
    }

    // Note: Backup directory exclusion rules are NOT needed because rclone requires
    // --backup-dir to be outside the destination path. The backup directory cannot
    // be within the sync destination, so no exclusion filter is necessary.

    /// Parse a size string like "10G" or "500M" into bytes
    static func parseSizeToBytes(_ sizeString: String) -> Int64? {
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

// Represents a trigger condition for scheduled syncs
enum SyncTrigger: Codable, Hashable {
    case timeInterval(hours: Int, minutes: Int, name: String)
    case manual
    case appIntent
    case volumeMount // macOS only - triggers when external volumes are mounted
    case fileChange  // macOS only - triggers when source files/Photos library changes

    var displayName: String {
        switch self {
        case .timeInterval(let hours, let minutes, _):
            if hours > 0 && minutes > 0 {
                return "Every \(hours)h \(minutes)m"
            } else if hours > 0 {
                return "Every \(hours) hour\(hours > 1 ? "s" : "")"
            } else {
                return "Every \(minutes) minute\(minutes > 1 ? "s" : "")"
            }
        case .manual:
            return "Manual Only"
        case .appIntent:
            return "App Intent"
        case .volumeMount:
            return "When Volume Mounts"
        case .fileChange:
            return "On File Change"
        }
    }

    var iconName: String {
        switch self {
        case .timeInterval:
            return "clock.fill"
        case .manual:
            return "hand.tap.fill"
        case .appIntent:
            return "bolt.fill"
        case .volumeMount:
            return "externaldrive.fill"
        case .fileChange:
            return "eye.fill"
        }
    }

    var intervalInSeconds: TimeInterval? {
        switch self {
        case .timeInterval(let hours, let minutes, _):
            return TimeInterval(hours * 3600 + minutes * 60)
        default:
            return nil
        }
    }
}

// Represents a sync execution instance
struct SyncExecution: Identifiable, Codable {
    let id: UUID
    let syncId: UUID
    let startDate: Date
    var endDate: Date?
    var status: ScheduledSync.SyncStatus
    var progress: Double
    var bytesTransferred: Int64
    var totalBytes: Int64
    var filesTransferred: Int
    var totalFiles: Int
    var errorMessage: String?
    var triggeredBy: SyncTrigger

    // Additional progress tracking fields
    var speed: Double? // bytes per second
    var eta: TimeInterval? // estimated time remaining in seconds
    var checks: Int? // number of files checked
    var deletes: Int? // number of files deleted
    var errors: Int? // number of errors encountered
    /// Transfers that failed for a reason the owner cannot act on and the
    /// next run will not repeat as a problem: the source vanished mid-flight,
    /// macOS refused the read, a `._` metadata sidecar, a file that grew
    /// while being copied. Counted here so the row can say "skipped" in grey
    /// instead of folding them into an orange error count that reads as
    /// something broken. Optional so records written before this field
    /// existed still decode.
    var skipped: Int? = nil
    /// Operations the OS refused — App Sandbox, TCC, another app's
    /// container: "operation not permitted", "permission denied". Not
    /// errors. A folder Enter Space may not read is a boundary the owner or
    /// macOS set, and the backup is complete for everything it may read.
    /// Shown in orange, never red, and never fails a run — unless NOTHING
    /// could be read, which is the one case where it is the whole story.
    var accessDenied: Int? = nil
    /// The last refused path, for the row's orange line.
    var accessNote: String? = nil
    /// True once rclone's per-run `errorList` (our fork) has been seen for
    /// this run: from then on the counts are exact, not sampled from
    /// `core/transferred`, and the sampled discounts must not re-apply.
    var errorListSeen: Bool = false
    /// How many items of that list have already become log entries.
    var errorEntriesLogged: Int = 0

    // Log entries captured during execution
    var logEntries: [SyncLogEntry] = []

    init(
        id: UUID = UUID(),
        syncId: UUID,
        startDate: Date = Date(),
        endDate: Date? = nil,
        status: ScheduledSync.SyncStatus = .pending,
        progress: Double = 0.0,
        bytesTransferred: Int64 = 0,
        totalBytes: Int64 = 0,
        filesTransferred: Int = 0,
        totalFiles: Int = 0,
        errorMessage: String? = nil,
        triggeredBy: SyncTrigger,
        speed: Double? = nil,
        eta: TimeInterval? = nil,
        checks: Int? = nil,
        deletes: Int? = nil,
        errors: Int? = nil,
        logEntries: [SyncLogEntry] = []
    ) {
        self.id = id
        self.syncId = syncId
        self.startDate = startDate
        self.endDate = endDate
        self.status = status
        self.progress = progress
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.filesTransferred = filesTransferred
        self.totalFiles = totalFiles
        self.errorMessage = errorMessage
        self.triggeredBy = triggeredBy
        self.speed = speed
        self.eta = eta
        self.checks = checks
        self.deletes = deletes
        self.errors = errors
        self.logEntries = logEntries
    }

    var duration: TimeInterval? {
        guard let endDate = endDate else { return nil }
        return endDate.timeIntervalSince(startDate)
    }

    var durationString: String {
        guard let duration = duration else { return "Running..." }
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        if minutes > 0 {
            return "\(minutes)m \(seconds)s"
        } else {
            return "\(seconds)s"
        }
    }
}

// Represents a log entry captured during sync execution
// Represents a file transfer event (in-progress or completed)
struct SyncLogEntry: Identifiable, Codable, Hashable {
    let id: UUID
    let timestamp: Date
    let fileName: String
    let fileSize: Int64
    let bytesTransferred: Int64
    let operation: String  // "transferring", "deleting", "checking", etc.
    let error: String?  // Error message if failed
    let checked: Bool  // If only checked (skipped, deleted)
    let isInProgress: Bool  // True if currently transferring, false if completed

    init(
        id: UUID = UUID(),
        timestamp: Date,
        fileName: String,
        fileSize: Int64,
        bytesTransferred: Int64,
        operation: String,
        error: String? = nil,
        checked: Bool = false,
        isInProgress: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.fileName = fileName
        self.fileSize = fileSize
        self.bytesTransferred = bytesTransferred
        self.operation = operation
        self.error = error
        self.checked = checked
        self.isInProgress = isInProgress
    }

    var formattedLog: String {
        let bytesFormatter = ByteCountFormatter()
        bytesFormatter.countStyle = .file

        // File name (truncated if too long)
        let displayName = fileName.count > 50 ? "..." + String(fileName.suffix(47)) : fileName

        if isInProgress {
            return displayName
        }

        var result = displayName

        // Size
        if fileSize > 0 {
            result += " · \(bytesFormatter.string(fromByteCount: fileSize))"
        }

        // Error or operation status
        if let error = error, !error.isEmpty {
            result += " · \(error)"
        } else {
            switch operation.lowercased() {
            case "skipped":
                result += " · skipped"
            case "no access":
                result += " · no access"
            case "uploaded":
                result += " · uploaded"
            case "exported":
                result += " · exported"
            case "scanned":
                break  // No suffix for scan info
            default:
                if checked {
                    result += " · skipped"
                }
            }
        }

        return result
    }

    // Full details without truncation for tooltips and detail views
    var fullDetails: String {
        let bytesFormatter = ByteCountFormatter()
        bytesFormatter.countStyle = .file

        if isInProgress {
            return fileName
        }

        var result = fileName

        // Size
        if fileSize > 0 {
            result += "\n\nSize: \(bytesFormatter.string(fromByteCount: fileSize))"
        }

        // Operation
        result += "\nOperation: \(operation.capitalized)"

        // Error or status
        if let error = error, !error.isEmpty {
            result += "\n\nError: \(error)"
        } else {
            switch operation.lowercased() {
            case "skipped":
                result += "\nStatus: Skipped (already exists)"
            case "uploaded":
                result += "\nStatus: Uploaded"
            case "exported":
                result += "\nStatus: Exported"
            case "scanned":
                result += "\nStatus: Scanned"
            default:
                if checked {
                    result += "\nStatus: Skipped"
                } else {
                    result += "\nStatus: Completed"
                }
            }
        }

        return result
    }

    var sfSymbol: String {
        if isInProgress {
            switch operation.lowercased() {
            case "transferring", "uploading", "exporting":
                return "arrow.down.circle.fill"
            case "deleting":
                return "trash.circle.fill"
            default:
                return "arrow.triangle.2.circlepath.circle.fill"
            }
        } else {
            if let _ = error, !error!.isEmpty {
                return "xmark.circle.fill"
            } else {
                switch operation.lowercased() {
                case "transferring", "uploaded", "exported":
                    return "checkmark.circle.fill"
                case "skipped":
                    return "equal.circle"  // Indicates no change needed
                case "no access":
                    return "lock.slash"
                case "deleting":
                    return "trash.fill"
                case "checking", "checked", "scanned":
                    return "checkmark.seal.fill"
                case "moving":
                    return "arrow.right.circle.fill"
                case "renaming":
                    return "character.cursor.ibeam"
                default:
                    if checked {
                        return "checkmark.circle"
                    }
                    return "circle.fill"
                }
            }
        }
    }

    var statusColor: String {
        if isInProgress {
            return "blue"
        } else if let _ = error, !error!.isEmpty {
            return "red"
        } else {
            switch operation.lowercased() {
            case "skipped":
                return "secondary"
            case "no access":
                return "orange"
            case "uploaded", "exported", "transferring":
                return "green"
            case "checking", "checked", "scanned":
                return "secondary"
            default:
                if checked {
                    return "secondary"
                }
                return "green"
            }
        }
    }

    var hasError: Bool {
        return error != nil && !error!.isEmpty
    }

    var wasSkipped: Bool {
        return checked
    }
}

// Represents a file currently being transferred
struct TransferringFile: Codable, Hashable {
    let name: String
    let size: Int64
    let srcFs: String
    let dstFs: String

    var displayName: String {
        // Extract just the filename from the path
        if let lastComponent = name.split(separator: "/").last {
            return String(lastComponent)
        }
        return name
    }
}

// Represents an error entry captured when lastError changes
struct SyncErrorEntry: Identifiable, Codable, Hashable {
    let id: UUID
    let timestamp: Date
    let error: String

    init(id: UUID = UUID(), timestamp: Date = Date(), error: String) {
        self.id = id
        self.timestamp = timestamp
        self.error = error
    }
}

// Represents a sync filter rule
struct SyncFilter: Identifiable, Codable, Hashable {
    let id: UUID
    var type: FilterType
    var pattern: String

    init(id: UUID = UUID(), type: FilterType, pattern: String) {
        self.id = id
        self.type = type
        self.pattern = pattern
    }

    enum FilterType: String, Codable {
        case include = "+"
        case exclude = "-"
    }

    // Convert to rclone filter rule format
    ///
    /// A trailing `/` on an INCLUDE is rewritten to `/**`. rclone reads a glob
    /// ending in `/` as a directory-only rule, which on the include side admits
    /// recursion into the directory and nothing else — so `+ Documents/`
    /// followed by "exclude everything else" descended into `Documents` and
    /// copied not one file out of it. `+ Documents/**` is both a file rule and
    /// a directory rule, and rclone synthesises the parent-directory includes
    /// that get the walk there. Excludes need no such rewrite: rclone already
    /// expands `- dir/` to `- dir/**` itself.
    var rcloneRule: String {
        var glob = pattern.trimmingCharacters(in: .whitespaces)
        if type == .include && glob.hasSuffix("/") {
            glob += "**"
        }
        return "\(type.rawValue) \(glob)"
    }

    /// Turns a path chosen in the file browser into a filter pattern.
    ///
    /// rclone matches filters against a path RELATIVE TO THE SYNC ROOT, so the
    /// absolute path the picker hands back ("/Users/me/Documents/tax.pdf") never
    /// matched anything at all — the rule silently did nothing, which is the
    /// other half of "exclude all other files doesn't work". This anchors the
    /// selection to the root with a leading `/` (so `notes.txt` at the top of
    /// the source can't also match `archive/notes.txt`) and gives a directory
    /// the `/**` it needs to cover its contents.
    ///
    /// A selection that isn't under `sourceRoot` is passed through unchanged
    /// rather than mangled: it's a pattern the user will have to finish
    /// themselves, and quietly rewriting it into something that matches nothing
    /// would be worse than leaving it alone.
    static func pattern(forBrowsedPath picked: String, sourceRoot: String, isDirectory: Bool) -> String {
        func trimmedTrailingSlash(_ value: String) -> String {
            var out = value
            while out.count > 1 && out.hasSuffix("/") { out.removeLast() }
            return out
        }

        let selection = trimmedTrailingSlash(picked.trimmingCharacters(in: .whitespaces))
        let root = trimmedTrailingSlash(sourceRoot.trimmingCharacters(in: .whitespaces))
        guard !selection.isEmpty else { return "" }

        var relative: String
        if !root.isEmpty, root != "/", selection == root {
            // The root itself. "Everything" is the only sensible reading.
            return "/**"
        } else if !root.isEmpty, root != "/", selection.hasPrefix(root + "/") {
            relative = String(selection.dropFirst(root.count + 1))
        } else if root.isEmpty || root == "/" {
            relative = selection.hasPrefix("/") ? String(selection.dropFirst()) : selection
        } else {
            // Outside the source tree — hand it back untouched.
            return selection
        }

        while relative.hasPrefix("/") { relative.removeFirst() }
        guard !relative.isEmpty else { return "/**" }
        return isDirectory ? "/\(relative)/**" : "/\(relative)"
    }
}

// Represents the default filter action for files not matched by user filters
enum DefaultFilterAction: String, Codable {
    case excludeAll = "exclude" // Add "- **" filter
    case includeAll = "include" // Add "+ **" filter

    /// The catch-all rule appended after the user's own rules.
    ///
    /// `**`, NOT `**/*`. rclone compiles a non-rooted glob to `(^|/)…$`, so
    /// `**/*` becomes `(^|/).*/[^/]*$` — a pattern that REQUIRES a slash in the
    /// path and therefore never matches a file sitting at the top of the sync
    /// root. "Exclude all other files" consequently excluded every file in
    /// every subdirectory and copied the whole top level anyway, which for a
    /// flat source meant it copied everything. `**` compiles to `(^|/).*$` and
    /// matches at every depth, including the root.
    ///
    /// The depth bug is also why `**` is the right shape for the INCLUDE side:
    /// rclone treats any glob containing `**` as both a file rule and a
    /// directory rule, so the catch-all prunes (or admits) directory recursion
    /// consistently with how it treats files. Include rules the user wrote are
    /// evaluated first — rclone takes the first matching rule — and rclone
    /// synthesises the parent-directory includes they need, so `- **` after
    /// them still lets the run descend to what was included.
    var rcloneRule: String {
        switch self {
        case .excludeAll:
            return "- **"
        case .includeAll:
            return "+ **"
        }
    }
}

/// Where a "show me this scheduled sync" request should land.
///
/// Pulled out of `ScheduledSyncView` as a pure function so the decision can be
/// tested without a window: the Sync Status widget, the `enterspace://
/// scheduled-sync` deep link and the sync rows all funnel through it, and the
/// rule that matters is that an id we cannot resolve produces NO presentation
/// at all rather than a presentation with nothing in it.
enum ScheduledSyncDetailRoute: Equatable {
    /// Show this execution's detail (live progress, or a finished run's results).
    case execution(UUID)
    /// The sync exists but has never run — show the informational sheet.
    case noRuns(name: String)
    /// The sync list hasn't been loaded yet. The caller should ask again
    /// shortly rather than concluding the sync doesn't exist: a deep link that
    /// cold-starts the app arrives before `ScheduledSyncManager` has read its
    /// store, and treating that as "unknown" drops the user's tap on the floor.
    case notLoaded
    /// No scheduled sync has this id. Present nothing.
    case unknown

    /// Resolve a scheduled-sync id to the surface that should be shown for it.
    ///
    /// The sync configuration is resolved FIRST, before any execution lookup —
    /// an id that matches no configured sync must never reach a presentation
    /// state, whatever stale executions happen to be lying around.
    static func resolve(
        syncID: UUID,
        scheduledSyncs: [ScheduledSync],
        activeExecutions: [SyncExecution],
        recentExecutions: [SyncExecution]
    ) -> ScheduledSyncDetailRoute {
        guard let sync = scheduledSyncs.first(where: { $0.id == syncID }) else {
            return scheduledSyncs.isEmpty ? .notLoaded : .unknown
        }
        // Prefer a currently-running execution — that's live progress and logs.
        if let running = activeExecutions.first(where: { $0.syncId == syncID }) {
            return .execution(running.id)
        }
        // Otherwise the most-recent run from history for this sync.
        if let recent = recentExecutions
            .filter({ $0.syncId == syncID })
            .max(by: { $0.startDate < $1.startDate }) {
            return .execution(recent.id)
        }
        // Configured but never run. We deliberately do NOT open the edit form:
        // the request is to see RUN RESULTS, and the editor can re-add the sync
        // through its save path — the wrong surface entirely.
        return .noRuns(name: sync.name)
    }
}

/// Recurring maintenance for one sync, independent of its normal triggers.
///
/// - `fullBackupEveryHours` (Photos Backup only): every interval, run a FULL
///   backup — the same pass as "Force Backup", which ignores the database and
///   checks every item against the destination.
/// - `integrityCheckEveryHours` (any sync type): every interval, compare the
///   destination to the source and file an integrity report. With
///   `autoRepair`, anything missing or different is fixed right away.
///
/// All optional and off by default. Older saved syncs decode to this default.
struct SyncMaintenance: Codable, Hashable {
    var fullBackupEveryHours: Int?
    var integrityCheckEveryHours: Int?
    var autoRepair: Bool = false
    var lastFullBackupAt: Date?
    var lastIntegrityCheckAt: Date?

    var isActive: Bool { fullBackupEveryHours != nil || integrityCheckEveryHours != nil }

    init(fullBackupEveryHours: Int? = nil, integrityCheckEveryHours: Int? = nil, autoRepair: Bool = false) {
        self.fullBackupEveryHours = fullBackupEveryHours
        self.integrityCheckEveryHours = integrityCheckEveryHours
        self.autoRepair = autoRepair
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fullBackupEveryHours = try c.decodeIfPresent(Int.self, forKey: .fullBackupEveryHours)
        integrityCheckEveryHours = try c.decodeIfPresent(Int.self, forKey: .integrityCheckEveryHours)
        autoRepair = try c.decodeIfPresent(Bool.self, forKey: .autoRepair) ?? false
        lastFullBackupAt = try c.decodeIfPresent(Date.self, forKey: .lastFullBackupAt)
        lastIntegrityCheckAt = try c.decodeIfPresent(Date.self, forKey: .lastIntegrityCheckAt)
    }

    func fullBackupDue(now: Date = Date()) -> Bool {
        guard let h = fullBackupEveryHours, h > 0 else { return false }
        guard let last = lastFullBackupAt else { return true }
        return now.timeIntervalSince(last) >= TimeInterval(h) * 3600
    }

    func integrityCheckDue(now: Date = Date()) -> Bool {
        guard let h = integrityCheckEveryHours, h > 0 else { return false }
        guard let last = lastIntegrityCheckAt else { return true }
        return now.timeIntervalSince(last) >= TimeInterval(h) * 3600
    }
}

