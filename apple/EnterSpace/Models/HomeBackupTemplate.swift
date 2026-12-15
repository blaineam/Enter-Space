//
//  HomeBackupTemplate.swift
//  Enter Space
//
//  Pre-filled "Back up my home folder" scheduled sync.
//
//  Goals:
//    1. The user clicks one button and gets a sane, safe backup of /Users/$USER.
//    2. The result is a regular `ScheduledSync` they can still edit later —
//       no special sync type, no hidden behaviour.
//    3. The classic blowups (rclone walking into our own NFS mount, ballooning
//       size from APFS clones / hardlinks, eating open mailbox DBs) cannot happen
//       with the defaults this factory sets.
//
//  What we set vs. what the user controls afterward:
//    - oneFileSystem = true        (NEVER cross a mount boundary at source)
//    - linksMode = .preserve       (symlinks recoverable, no data duplicated)
//    - honorExcludeFromBackupAttr  (pre-scan respects kCFURLIsExcludedFromBackupKey)
//    - followExternalSymlinks      (links whose targets fall outside source get backed up once)
//    - backupDirEnabled            (with date-suffixed prior versions, like Time Machine)
//    - A curated baseline filter list — see `homeBackupBaselineExcludes`.
//    - Enter Space's own NFS mount path is hard-excluded too.
//
//  What we don't set (user picks at template button time):
//    - destinationRemote / destinationPath
//    - triggers (the button defaults to a daily schedule — see HomeBackupTemplate.make)
//

import Foundation

enum HomeBackupTemplate {

    /// Curated baseline of paths that should never end up in a home-folder backup.
    /// Same shape we landed on with rclone — relative to the source root, exclude rules only.
    ///
    /// Categories (loosely ordered as in the file):
    ///   - Big user folders that are backed up separately (Desktop, Documents, Photos…)
    ///   - Enter Space's own state — INCLUDING the NFS mount of the user's remote, which
    ///     lives at ~/Library/Application Support/Enter Space/Mounts/<name>. Without this
    ///     exclusion (plus oneFileSystem=true), rclone walks straight into the destination
    ///     and tries to back the cloud up onto itself.
    ///   - macOS Library subdirs that are caches, indexes, or otherwise volatile / huge
    ///   - Hidden caches (.Trash, .Spotlight-V100, .fseventsd, .dropbox, …) anywhere on disk
    ///   - Apple containers and group containers, collapsed under one wildcard each
    ///
    /// NOTE: these are PATH patterns in rclone's filter grammar. Anchored to the source
    /// root unless they start with `**/`.
    static let baselineExcludes: [String] = [
        // ── Big user folders not worth backing up ──
        // Desktop/** and Documents/** are deliberately NOT here. They used to be, on the
        // theory that the iCloud Drive backup covers them — but with iCloud "Desktop &
        // Documents" on, iCloud Drive's Desktop and Documents are SYMLINKS to ~/Desktop
        // and ~/Documents (the real folders live in the home folder). The iCloud backup
        // stored them as `.rclonelink` placeholders and this one excluded the real
        // folders, so the contents were backed up nowhere. Home is the only job that
        // reaches the real folders, so it must back them up.
        "Music/*.bundle/**",
        "Movies/TV/**",
        "Pictures/*.photoslibrary/**",
        "Music/Logic/**",
        "Music/Audio Music Apps/**",

        // ── iCloud / third-party cloud roots (cloud-only stub files can read at full size) ──
        "Library/Mobile Documents/**",
        "Library/CloudStorage/**",

        // ── Enter Space's own state + the NFS mount of the destination ──
        // This is the single most important rule for safety. The mount lives at
        // Library/Application Support/Enter Space/Mounts/<name>; without this rule the
        // source walk dives into the destination and the transfer size becomes the
        // size of the entire remote.
        "Library/Application Support/Enter Space/**",

        // ── macOS-managed Library subdirs we never want ──
        // fileproviderd's internal store is a DataVault: unreadable by ANY process
        // (Full Disk Access included), so every read attempt EPERMs. Its pacer
        // plists also churn constantly, retriggering on-change syncs for nothing.
        "Library/Application Support/FileProvider/**",
        "Library/Biome/**",
        "Library/Caches/**",
        "Library/Developer/**",
        "Library/Google/GoogleSoftwareUpdate/**",
        "Library/Metadata/CoreSpotlight/**",
        "Library/Mirrors/**",
        "Library/PubSub/**",
        "Library/Safari/Favicon Cache/**",
        "Library/Safari/Icons.db/**",
        "Library/Safari/Touch Icons Cache/**",
        "Library/Safari/WebpageIcons.db/**",
        "Library/Safari/HistoryIndex.sk/**",
        "Library/VoiceTrigger/SAT/**",
        "Library/Containers/com.apple.mail/Data/Library/Mail Downloads/**",
        "Library/Containers/com.apple.mail/Data/DataVaults/**",
        "Library/Accounts/**",
        "Library/AppleMediaServices/**",
        "Library/Assistant/SiriVocabulary/**",
        "Library/Autosave Information/**",
        "Library/ContainerManager/**",
        "Library/CoreFollowUp/**",
        "Library/Daemon Containers/**",
        "Library/DoNotDisturb/**",
        "Library/DuetExpertCenter/**",
        "Library/HomeKit/**",
        "Library/IdentityServices/**",
        "Library/IntelligencePlatform/**",
        "Library/Keychains/**",
        "Library/Cookies/**",
        "Library/Mail/**",
        "Library/Messages/**",
        "Library/PersonalizationPortrait/**",

        // ── Mail's working files (may also live outside containers on older setups) ──
        "**/MailData/AvailableFeeds/**",
        "**/MailData/BackingStoreUpdateJournal/**",
        "**/MailData/Envelope Index",
        "**/MailData/Envelope Index-journal",
        "**/MailData/Envelope Index-shm",
        "**/MailData/Envelope Index-wal",

        // ── Hidden caches / system metadata, name-matched anywhere ──
        "**/.DocumentRevisions-V100/**",
        "**/.MobileBackups/**",
        "**/.MobileBackups.trash/**",
        "**/.Spotlight-V100/**",
        "**/.TemporaryItems/**",
        "**/.Trash/**",
        "**/.Trashes/**",
        "**/.dbfseventsd/**",
        "**/.dropbox/**",
        "**/.dropbox.cache/**",
        "**/.fseventsd/**",
        "**/.hotfiles.btree/**",
        "**/.vol/**",
        "**/Backups.backupdb/**",

        // ── Generic developer / cache / log dirs at any depth ──
        "**/Cache/**",
        "**/Caches/**",
        "**/DerivedData/**",
        "**/node_modules/**",
        "**/Logs/**",
        "**/com.apple.milod/**",
        "**/SpotlightIndexExtension/**",

        // ── iOS-style media shadow tree ──
        "**/Data/Downloads/**",
        "**/Data/Music/**",
        "**/Data/Pictures/**",
        "**/Data/Movies/**",

        // ── Misc dotfiles / known noise ──
        "**/.localized",
        "**/.com.apple.containermanagerd.metadata.plist",

        // ── Apple containers, collapsed (avoid the original list's per-domain copies) ──
        "**/com.apple.*/**",
        "**/group.com.apple.*/**",
    ]

    /// Home-backup syncs created before Desktop and Documents were allowed carry exclusions for
    /// both. Returns the filters with those two removed when `filters` is recognisably the
    /// template's baseline (all three markers present), nil when there is nothing to repair —
    /// a hand-built sync that merely excludes one of them on purpose is left alone.
    static func repairedFilters(_ filters: [SyncFilter]) -> [SyncFilter]? {
        func has(_ pattern: String) -> Bool { filters.contains { $0.type == .exclude && $0.pattern == pattern } }
        // Recognisably the wizard's list: both exclusions plus any one of its other signature rules
        // (older wizard versions had fewer of them, so don't demand all).
        let signature = ["Library/Application Support/Enter Space/**", "Library/Mobile Documents/**",
                         "Library/CloudStorage/**", "**/com.apple.*/**"]
        guard has("Desktop/**"), has("Documents/**"), signature.contains(where: has) else { return nil }
        return filters.filter { !($0.type == .exclude && ($0.pattern == "Desktop/**" || $0.pattern == "Documents/**")) }
    }

    /// Build a pre-filled ScheduledSync for a one-click home backup.
    ///
    /// - Parameters:
    ///   - sourceHomeURL:        Real home folder URL (resolved from the security-scoped
    ///                           bookmark — call `BookmarkManager.shared.homeFolderURL`).
    ///   - sourceBookmarkData:   Security-scoped bookmark for the home URL (so the
    ///                           sync can re-access at run time without a UI prompt).
    ///   - destinationRemote:    rclone remote name (e.g. "Uni"), or nil for local backups.
    ///   - destinationPath:      Path on the remote (e.g. "Backup/MacBook Pro/Users/blaine").
    ///   - destinationBookmarkData: Bookmark for the destination if local; nil otherwise.
    ///   - name:                 User-visible name (defaults to a sensible value).
    static func make(
        sourceHomeURL: URL,
        sourceBookmarkData: Data?,
        destinationRemote: String?,
        destinationPath: String,
        destinationBookmarkData: Data? = nil,
        name: String? = nil,
        id: UUID = UUID()
    ) -> ScheduledSync {
        let resolvedName = name ?? defaultName(destinationRemote: destinationRemote)
        let filters = baselineExcludes.map { SyncFilter(type: .exclude, pattern: $0) }

        // The trigger model only supports interval-style scheduling (every N hours/minutes)
        // and event triggers — there's no "daily at HH:MM" case. 24h interval is the
        // closest sane default; if the user wants something else they can edit it.
        let trigger = SyncTrigger.timeInterval(hours: 24, minutes: 0, name: "Daily")

        return ScheduledSync(
            id: id,
            name: resolvedName,
            sourcePath: sourceHomeURL.path,
            sourceRemote: nil,
            destinationPath: destinationPath,
            destinationRemote: destinationRemote,
            syncType: .sync,
            triggers: [trigger],
            isEnabled: true,
            notifyOnSuccess: false,    // Daily backups; success notification is noise
            notifyOnFailure: true,     // But failures must be loud
            createdDate: Date(),
            sourceBookmarkData: sourceBookmarkData,
            destinationBookmarkData: destinationBookmarkData,
            filters: filters,
            defaultFilterAction: nil,  // After excludes, everything else is included by default
            // Incremental backups: prior versions live under
            // .previous-versions/<destination-namespace>/<date>. Namespaced so
            // multiple backups targeting one remote (Home + iCloud, or two
            // Macs' home folders) never share a snapshot directory — see
            // ScheduledSync.backupDirNamespace.
            backupDirEnabled: true,
            backupDirPath: ".previous-versions/\(ScheduledSync.backupDirNamespace(forDestinationPath: destinationPath, fallback: "Home"))",
            backupDirUseDateSuffix: true,
            backupDirDateFormat: "yyyy-MM-dd_HH-mm-ss",
            backupDirRetentionDays: 30,        // 30 days of history; user can extend
            // Safety + recovery defaults — see ScheduledSync.swift for what each does.
            oneFileSystem: true,
            linksMode: .preserve,
            honorExcludeFromBackupAttr: true,
            followExternalSymlinks: true
        )
    }

    /// Build the default sync name based on where it's going.
    private static func defaultName(destinationRemote: String?) -> String {
        if let remote = destinationRemote {
            return "Home — \(remote)"
        }
        return "Home Backup"
    }
}

