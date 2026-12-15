//
//  ICloudDriveBackupTemplate.swift
//  Enter Space
//
//  Pre-filled ScheduledSync for backing up everything the user has in iCloud —
//  `~/Library/Mobile Documents` — to a user-chosen destination. Sibling of
//  HomeBackupTemplate.
//
//  Why a separate template (not just "back up a folder"):
//    - iCloud Drive is a sync service, not a backup. Files deleted there are
//      gone from all devices after 30 days. Users who don't know that often
//      assume iCloud is a backup until they need it.
//    - The path is consistent on macOS but requires a security-scoped bookmark
//      to access from a sandboxed app. The caller resolves that bookmark (via
//      NSOpenPanel or iOS .fileImporter) before calling `make`.
//    - Some standard exclusions apply that don't make sense for arbitrary
//      folders: nested .photoslibrary, .Trash inside iCloud Drive, etc.
//
//  WHY THE SOURCE IS THE PARENT AND NOT `com~apple~CloudDocs`
//  ---------------------------------------------------------
//  "iCloud Drive" as Finder shows it is exactly ONE directory:
//  `~/Library/Mobile Documents/com~apple~CloudDocs`. Every app that stores
//  documents in iCloud keeps them in a SIBLING ubiquity container next to it
//  (`iCloud~com~blainemiller~Ari`, `com~apple~Pages`, …). Nothing else covers
//  those: home-folder backups exclude `Library/Mobile Documents/**` wholesale
//  on purpose, so that a home backup doesn't materialize an offloaded iCloud
//  tree. One real machine had 28.83 GB of app data sitting in that gap.
//
//  This template used to source `com~apple~CloudDocs` and hand the siblings to
//  a SECOND job (`makeAppContainersSync`, below) rooted at the parent with
//  CloudDocs excluded. That worked, but it cost a second sync — and a second
//  folder-access grant — for every destination. A user with five destinations
//  ended up with ten rows, five of them named "… (App Data)", for a split that
//  exists only as an artifact of macOS permissions. Their words: "i think its
//  stupid app data has to be separate from icloud backups". They're right.
//
//  So the source is now the PARENT, `~/Library/Mobile Documents`. One grant,
//  one job, and CloudDocs comes along as a subfolder of it. The destination
//  tree changes shape as a result — see `makeUnified` for exactly how, and
//  `ICloudBackupMigration` for why an already-seeded destination can NOT be
//  reshaped in place and is therefore left alone.
//
//  Like HomeBackupTemplate, this factory does not pick the destination — the
//  caller (wizard or banner handler) provides remote + path + optional name.
//

import Foundation
import CryptoKit

enum ICloudDriveBackupTemplate {

    /// Curated baseline of exclusions for an iCloud Drive backup.
    /// Mirrors the structure of `HomeBackupTemplate.baselineExcludes` but
    /// tailored to what tends to live inside iCloud Drive (mostly user
    /// documents; rarely caches or app state since apps use their own
    /// ubiquity containers instead).
    static let baselineExcludes: [String] = [
        // Apple "ignore this for backup" sentinel anywhere in tree
        "**/.com.apple.containermanagerd.metadata.plist",

        // Trash inside iCloud Drive (rare but exists if user emptied via Mac)
        "**/.Trash/**",
        "**/.Trashes/**",

        // Photoslibrary bundles users sometimes drop into iCloud Drive — these
        // belong in the Photos Backup sync, not here. Backing them up twice would
        // burn destination quota on potentially huge libraries.
        "**/*.photoslibrary/**",

        // Photo bundles other apps create
        "**/*.imovielibrary/**",
        "**/*.tvlibrary/**",
        "**/*.musiclibrary/**",

        // System metadata that follows iCloud Drive content around
        "**/.DS_Store",
        "**/.localized",
        "**/.DocumentRevisions-V100/**",
        "**/.Spotlight-V100/**",
        "**/.TemporaryItems/**",
        "**/.fseventsd/**",

        // App-cache directories that some apps drop into iCloud Drive containers
        "**/Cache/**",
        "**/Caches/**",
        "**/cache/**",
        "**/.cache/**",

        // Apple's hidden "Mobile Documents" sub-stuff that's metadata-only
        "**/.ubd/**",
    ]

    /// The folders iCloud Drive "Desktop & Documents" keeps in the HOME folder: `Desktop` and
    /// `Documents` under CloudDocs are symlinks whose targets are `~/Desktop` and `~/Documents`.
    /// Returns the names whose iCloud Drive entry really is such a link.
    static func iCloudBackedHomeFolders(cloudDocs: URL, homeURL: URL, fileManager: FileManager = .default) -> [String] {
        ["Desktop", "Documents"].filter { name in
            let link = cloudDocs.appendingPathComponent(name).path
            guard let dest = try? fileManager.destinationOfSymbolicLink(atPath: link) else { return false }
            let resolved = URL(fileURLWithPath: dest, relativeTo: cloudDocs).standardizedFileURL.path
            return resolved == homeURL.appendingPathComponent(name).standardizedFileURL.path
        }
    }

    /// The extra PHASES of an iCloud Drive backup run: one per iCloud-backed home folder. They are
    /// not separate jobs — the iCloud Drive job runs them itself right after its main sync, so the
    /// user still sees one backup. The iCloud sync can only store a placeholder for a symlink, so
    /// each phase reads the real folder and lands it where it appears in iCloud Drive:
    /// `<iCloud destination>/com~apple~CloudDocs/Desktop` (or `/Desktop` when the parent is rooted
    /// at CloudDocs). The parent's anchored excludes (`symlinkedDesktopDocumentsExcludes`) keep its
    /// own sync from deleting what a phase uploaded. A Home backup skips a folder an iCloud job
    /// covers (`ScheduledSyncManager.coveredChildExcludes`); with no iCloud backup, or without iCloud
    /// Desktop & Documents, the Home backup keeps them.
    ///
    /// Each phase is a normal sync definition (versioning, default excludes, retention) with a stable
    /// id derived from the parent's, and the PARENT's name so progress and errors fold into the
    /// parent's rclone stats group. It is never stored in the sync list.
    static func desktopDocumentsPhases(
        parent: ScheduledSync,
        homeURL: URL,
        homeBookmarkData: Data?,
        fileManager: FileManager = .default
    ) -> [ScheduledSync] {
        guard parent.destinationRemote != nil || !parent.destinationPath.isEmpty else { return [] }
        let rootIsCloudDocs = isCloudDocsRooted(parent.sourcePath) && !isMobileDocumentsRooted(parent.sourcePath)
        let sourceRoot = URL(fileURLWithPath: parent.sourcePath)
        let cloudDocs = rootIsCloudDocs ? sourceRoot : sourceRoot.appendingPathComponent(cloudDocsContainerName)
        let base = parent.destinationPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return iCloudBackedHomeFolders(cloudDocs: cloudDocs, homeURL: homeURL, fileManager: fileManager).map { name in
            let rel = rootIsCloudDocs ? name : "\(cloudDocsContainerName)/\(name)"
            let destination = base.isEmpty ? rel : "\(base)/\(rel)"
            var job = HomeBackupTemplate.make(
                sourceHomeURL: homeURL.appendingPathComponent(name, isDirectory: true),
                sourceBookmarkData: homeBookmarkData,
                destinationRemote: parent.destinationRemote,
                destinationPath: destination,
                destinationBookmarkData: parent.destinationBookmarkData,
                name: parent.name,
                id: stableID(parent: parent.id, folder: name))
            // Home's baseline excludes are rooted at the home folder; this source IS one folder.
            job.filters = []
            return job
        }
    }

    /// Deterministic id so the phase's per-sync state (stats, guard baselines) persists across runs.
    private static func stableID(parent: UUID, folder: String) -> UUID {
        let digest = SHA256.hash(data: Data("\(parent.uuidString)/\(folder)".utf8))
        let b = Array(digest.prefix(16))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    /// With iCloud "Desktop & Documents" on, iCloud Drive's `Desktop` and `Documents` are SYMLINKS to
    /// `~/Desktop` and `~/Documents`. Under `linksMode = .preserve` a symlink is stored as a
    /// `Desktop.rclonelink` placeholder, never the folder's contents — and it reads as though the
    /// folders were backed up. The real folders are backed up by the Home backup (which no longer
    /// excludes them), so carve the symlinks out here instead of leaving placeholders. Only entries
    /// that ARE symlinks are excluded: where they are real folders (older setups) they back up normally.
    ///
    /// `sourceRoot` is either `Library/Mobile Documents` (CloudDocs is a subfolder) or CloudDocs itself.
    static func symlinkedDesktopDocumentsExcludes(sourceRoot: URL, fileManager: FileManager = .default) -> [String] {
        let rootIsCloudDocs = sourceRoot.lastPathComponent == cloudDocsContainerName
        let cloudDocs = rootIsCloudDocs ? sourceRoot : sourceRoot.appendingPathComponent(cloudDocsContainerName)
        let prefix = rootIsCloudDocs ? "/" : "/\(cloudDocsContainerName)/"
        // rclone lists a preserved symlink as `<name>.rclonelink`, so match that spelling too.
        return ["Desktop", "Documents"].flatMap { name -> [String] in
            let path = cloudDocs.appendingPathComponent(name).path
            guard (try? fileManager.destinationOfSymbolicLink(atPath: path)) != nil else { return [] }
            // `/**` protects what the Desktop/Documents jobs upload INTO that folder: a sync
            // deletes destination files it does not see in the source, filters apply to both sides.
            return [prefix + name, prefix + name + ".rclonelink", prefix + name + "/**"]
        }
    }

    /// Build a pre-filled ScheduledSync backing up an iCloud Drive folder.
    ///
    /// - Parameters:
    ///   - sourceICloudURL: Real URL of the iCloud Drive folder
    ///     (`~/Library/Mobile Documents/com~apple~CloudDocs` on macOS, or its
    ///     iOS equivalent obtained via .fileImporter).
    ///   - sourceBookmarkData: Security-scoped bookmark so the sync can
    ///     re-access the source at run time. iOS requires this; macOS strongly
    ///     recommends it (otherwise sandboxed access can lapse on reboot).
    ///   - destinationRemote: rclone remote name (encrypted strongly preferred).
    ///   - destinationPath: Path on the remote, e.g. "Backup/iCloud Drive".
    ///   - destinationBookmarkData: Bookmark for local destinations; nil for remote.
    ///   - name: User-facing name override. Defaults to "iCloud Drive — <remote>".
    static func make(
        sourceICloudURL: URL,
        sourceBookmarkData: Data?,
        destinationRemote: String?,
        destinationPath: String,
        destinationBookmarkData: Data? = nil,
        name: String? = nil
    ) -> ScheduledSync {
        let resolvedName = name ?? defaultName(destinationRemote: destinationRemote)
        let filters = (baselineExcludes + symlinkedDesktopDocumentsExcludes(sourceRoot: sourceICloudURL))
            .map { SyncFilter(type: .exclude, pattern: $0) }

        // Daily interval — iCloud Drive sees lots of small edits; an hourly trigger
        // would burn API budget without protecting much more in practice.
        let trigger = SyncTrigger.timeInterval(hours: 24, minutes: 0, name: "Daily")

        return ScheduledSync(
            id: UUID(),
            name: resolvedName,
            sourcePath: sourceICloudURL.path,
            sourceRemote: nil,
            destinationPath: destinationPath,
            destinationRemote: destinationRemote,
            syncType: .sync,
            triggers: [trigger],
            isEnabled: true,
            notifyOnSuccess: false,
            notifyOnFailure: true,
            createdDate: Date(),
            sourceBookmarkData: sourceBookmarkData,
            destinationBookmarkData: destinationBookmarkData,
            filters: filters,
            defaultFilterAction: nil,
            // Incremental versioning — same convention as HomeBackupTemplate.
            // Namespaced per destination: a shared bare ".previous-versions"
            // collides when several backups (iCloud + Home, etc.) target the
            // same remote — see ScheduledSync.backupDirNamespace.
            backupDirEnabled: true,
            backupDirPath: ".previous-versions/\(ScheduledSync.backupDirNamespace(forDestinationPath: destinationPath, fallback: "iCloud Drive"))",
            backupDirUseDateSuffix: true,
            backupDirDateFormat: "yyyy-MM-dd_HH-mm-ss",
            backupDirRetentionDays: 30,
            // iCloud Drive doesn't have mount-point children inside it the way
            // the home folder does (no FPE mounts nested), so we leave oneFileSystem
            // off — turning it on would prevent backing up symlinks-to-external-disks
            // that some users put in iCloud Drive deliberately.
            oneFileSystem: false,
            // .preserve is safe here; iCloud has fewer symlinks than home does.
            linksMode: .preserve,
            // Honor Apple's "exclude from backup" extended attribute. App developers
            // mark their throwaway dirs with this; we should respect it everywhere.
            honorExcludeFromBackupAttr: true,
            // External-symlink-target follow makes less sense for iCloud (most files
            // are real files, not links), so leave it off to keep the sync simple.
            followExternalSymlinks: false,
            // ON for every iCloud source, and the reason this template can be trusted
            // on a Mac with "Optimize Storage" enabled at all. Reading an offloaded
            // file materializes it, so a first full backup of a 200GB container would
            // otherwise end with 200GB sitting on a laptop that only has iCloud
            // because it doesn't have the space. The pre-scan records what was
            // dataless going in and the post-run pass evicts exactly that — files the
            // user pinned locally are untouched.
            evictMaterializedICloudFiles: true
        )
    }

    // MARK: - The unified job

    /// THE iCloud backup: one job, sourced at `~/Library/Mobile Documents`.
    ///
    /// Destination layout, and how it differs from the two-job era:
    ///
    ///     before                       after
    ///     <dest>/<CloudDocs files>     <dest>/com~apple~CloudDocs/<files>
    ///     <dest>/Apps/<container>/…    <dest>/<container>/…
    ///
    /// i.e. the destination now MIRRORS the source exactly, with no invented
    /// `Apps` level and no container promoted to the root. That is the point:
    /// a restore is a straight copy back, and the tree at the destination is
    /// legible without knowing this file exists.
    ///
    /// It also means the new shape is NOT compatible with a destination that
    /// was seeded by the old pair — every already-uploaded byte would read as
    /// a move. Nothing here tries to reconcile that; `ICloudBackupMigration`
    /// decides, per configuration, whether a collapse is free and refuses when
    /// it isn't.
    ///
    /// - Parameter mobileDocumentsURL: the folder the user granted. Callers
    ///   pass whatever the picker returned; if that turns out to be the
    ///   narrower `com~apple~CloudDocs`, the resulting sync is still valid —
    ///   it just covers less, and `BackupHealth` says so.
    static func makeUnified(
        mobileDocumentsURL: URL,
        sourceBookmarkData: Data?,
        destinationRemote: String?,
        destinationPath: String,
        destinationBookmarkData: Data? = nil,
        name: String? = nil
    ) -> ScheduledSync {
        make(
            sourceICloudURL: mobileDocumentsURL,
            sourceBookmarkData: sourceBookmarkData,
            destinationRemote: destinationRemote,
            destinationPath: destinationPath,
            destinationBookmarkData: destinationBookmarkData,
            name: name
        )
    }

    // MARK: - App ubiquity containers

    /// The one container that is "iCloud Drive" in Finder.
    static let cloudDocsContainerName = "com~apple~CloudDocs"

    /// Directory name of the parent every ubiquity container lives in.
    static let mobileDocumentsDirName = "Mobile Documents"

    /// Anchored exclude the LEGACY app-data companion carries. Anchored (leading
    /// slash) so a nested directory of the same name inside some other container
    /// is unaffected. Also the marker that tells a companion apart from a
    /// unified job: both are rooted at Mobile Documents, only the companion
    /// carves CloudDocs out.
    static let cloudDocsExcludePattern = "/\(cloudDocsContainerName)/**"

    /// True when `path` is (or is inside) `com~apple~CloudDocs` — the narrow,
    /// Finder-visible "iCloud Drive" folder only.
    static func isCloudDocsRooted(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return false }
        return trimmed.hasSuffix("/\(cloudDocsContainerName)")
            || trimmed.contains("/\(cloudDocsContainerName)/")
    }

    /// True when `path` is exactly the ubiquity-container PARENT — the source of
    /// a unified job (and of the legacy app-data companion).
    static func isMobileDocumentsRooted(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.hasSuffix("Library/\(mobileDocumentsDirName)")
    }

    /// True when these filters carve `com~apple~CloudDocs` out of the source —
    /// the signature of the legacy "(App Data)" companion.
    static func excludesCloudDocs(_ filters: [SyncFilter]) -> Bool {
        filters.contains { $0.type == .exclude && $0.pattern == cloudDocsExcludePattern }
    }

    /// "iCloud~com~blainemiller~Ari" → "Ari"; "com~apple~Pages" → "Pages".
    static func friendlyContainerName(_ containerDirName: String) -> String {
        containerDirName.split(separator: "~").last.map(String.init) ?? containerDirName
    }

    /// Parent of every ubiquity container, including CloudDocs.
    static func mobileDocumentsURL(homeURL: URL) -> URL {
        homeURL.appendingPathComponent("Library/Mobile Documents", isDirectory: true)
    }

    #if os(macOS)
    /// Every ubiquity container under `Library/Mobile Documents` EXCEPT
    /// `com~apple~CloudDocs` — that one is the user-visible "iCloud Drive"
    /// folder `make` already covers.
    ///
    /// These siblings are where apps keep their iCloud documents
    /// (`iCloud~com~blainemiller~Ari`, `com~apple~Pages`, …) and NOTHING was
    /// backing them up: this template hardcoded CloudDocs, and every home
    /// backup excludes `Library/Mobile Documents/**` wholesale to avoid
    /// materializing the entire tree. So "iCloud Drive backup" covered only
    /// the folders a user made by hand, and app data had no coverage at all.
    ///
    /// Enumerated through the HOME folder bookmark rather than the iCloud one:
    /// a bookmark scoped to CloudDocs grants nothing on its siblings, whereas
    /// a home-folder bookmark does reach `~/Library` (the home backup reads
    /// `Library/Application Support` through exactly that scope).
    ///
    /// Used only to decide whether the containers job is worth creating and to
    /// report a count. It must never size anything: a Mac accumulates one of
    /// these per iCloud-capable app ever run, which reaches the hundreds.
    static func appContainerURLs(homeURL: URL) -> [URL] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: mobileDocumentsURL(homeURL: homeURL),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else { return [] }

        return entries.filter { url in
            let name = url.lastPathComponent
            guard name != cloudDocsContainerName, !name.hasPrefix(".") else { return false }
            // Ubiquity containers are always tilde-encoded bundle ids.
            guard name.contains("~") else { return false }
            return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    #endif

    /// LEGACY: one secondary job covering every app ubiquity container.
    ///
    /// Superseded by `makeUnified`, which covers the same containers AND
    /// CloudDocs from a single grant. Kept, and still seeded by
    /// `ScheduledSyncManager`, for exactly one population: an iCloud sync
    /// rooted at `com~apple~CloudDocs` that has ALREADY uploaded to its
    /// destination. Those can't be re-rooted at the parent without reshaping a
    /// seeded destination tree (see `ICloudBackupMigration`), so for them the
    /// companion is still the only way app data gets covered at all. Removing
    /// it would silently drop coverage those users already have.
    ///
    /// Sourced at `Library/Mobile Documents` with `com~apple~CloudDocs`
    /// excluded, landing at `<destination>/Apps` — so files arrive as
    /// `Apps/<container>/…`, exactly the layout a job-per-container produced,
    /// from a single sync.
    ///
    /// It is emphatically NOT one job per container. A real Mac accumulates a
    /// ubiquity container for every iCloud-capable app it has ever run — this
    /// machine has 364, most of them long-dead (`com~apple~movietrailers`,
    /// `alienblue`, `tinydungeon`). One job each would mean 364 rows, 364
    /// triggers and 364 source walks per iCloud destination, multiplied again
    /// by every iCloud sync configured. The container count is unbounded user
    /// data, so it can never drive the number of jobs.
    ///
    /// Still a sibling of the primary rather than a re-rooting of it:
    /// re-rooting the existing sync at `Mobile Documents` would prefix every
    /// already-backed-up path with a container segment, which reads as a move
    /// on every seeded destination and forces a full re-upload.
    static func makeAppContainersSync(
        mobileDocumentsURL: URL,
        sourceBookmarkData: Data?,
        destinationRemote: String?,
        destinationPath: String,
        destinationBookmarkData: Data? = nil
    ) -> ScheduledSync {
        let name = destinationRemote.map { "iCloud App Data — \($0)" } ?? "iCloud App Data"
        // A destination at the remote root is legitimate, and must not become a
        // leading-slash path ("/Apps/…") — rclone paths are root-relative.
        let trimmed = destinationPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let containersDestination = trimmed.isEmpty ? "Apps" : "\(trimmed)/Apps"

        var sync = make(
            sourceICloudURL: mobileDocumentsURL,
            sourceBookmarkData: sourceBookmarkData,
            destinationRemote: destinationRemote,
            destinationPath: containersDestination,
            destinationBookmarkData: destinationBookmarkData,
            name: name
        )
        // The one folder the primary already covers. Leading slash anchors it to
        // the source root so a nested directory of the same name is unaffected.
        sync.filters.insert(
            SyncFilter(type: .exclude, pattern: cloudDocsExcludePattern),
            at: 0
        )
        return sync
    }

    /// Everything needed to cover "my iCloud", given whatever folder the caller
    /// was actually granted.
    ///
    /// - Granted the PARENT (`Library/Mobile Documents`) → ONE sync. This is the
    ///   path every new setup takes; there is nothing left over to cover.
    /// - Granted only `com~apple~CloudDocs` → the narrow primary plus the legacy
    ///   app-data companion, exactly as before. A bookmark scoped to CloudDocs
    ///   grants nothing on its siblings, so the companion rides the HOME
    ///   bookmark; without one we return the primary alone and `BackupHealth`
    ///   raises `.iCloudAppDataNeedsAccess` to ask for the grant.
    ///
    /// Returns one or two syncs, NEVER a count derived from how many containers
    /// exist — a real Mac accumulates hundreds of them.
    static func makeAll(
        sourceICloudURL: URL,
        sourceBookmarkData: Data?,
        destinationRemote: String?,
        destinationPath: String,
        destinationBookmarkData: Data? = nil,
        name: String? = nil
    ) -> [ScheduledSync] {
        let primary = make(
            sourceICloudURL: sourceICloudURL,
            sourceBookmarkData: sourceBookmarkData,
            destinationRemote: destinationRemote,
            destinationPath: destinationPath,
            destinationBookmarkData: destinationBookmarkData,
            name: name
        )

        // Already the parent: this IS the whole backup. Adding a companion here
        // would back the containers up twice, at two different destinations.
        guard !isMobileDocumentsRooted(sourceICloudURL.path) else { return [primary] }

        #if os(macOS)
        guard let homeURL = BookmarkManager.shared.resolvedHomeFolderURL else { return [primary] }
        // Nothing but CloudDocs down there — don't create an empty second job.
        guard !appContainerURLs(homeURL: homeURL).isEmpty else { return [primary] }
        // The containers job rides the HOME bookmark — see appContainerURLs.
        let homeBookmark = UserDefaults.appGroup.data(forKey: "HomeFolderBookmark")
        let containers = makeAppContainersSync(
            mobileDocumentsURL: mobileDocumentsURL(homeURL: homeURL),
            sourceBookmarkData: homeBookmark,
            destinationRemote: destinationRemote,
            destinationPath: destinationPath,
            destinationBookmarkData: destinationBookmarkData
        )
        return [primary, containers]
        #else
        return [primary]
        #endif
    }

    /// The REAL user home, not the sandbox container.
    ///
    /// `FileManager.default.homeDirectoryForCurrentUser` returns
    /// `~/Library/Containers/<bundleId>/Data` inside the sandbox. Every path
    /// built on it below `Library/` therefore points into the container, where
    /// `Mobile Documents` does not exist and never will. `getpwuid` reads the
    /// real user record from directory services and works inside the sandbox —
    /// same helper `BackupHealth.realUserHomeDirectory()` uses, and for the same
    /// reason.
    private static var realHomeURL: URL? {
        guard let pw = getpwuid(getuid()) else { return nil }
        let home = String(cString: pw.pointee.pw_dir)
        guard !home.isEmpty else { return nil }
        return URL(fileURLWithPath: home, isDirectory: true)
    }

    /// Where a folder picker for an iCloud backup should open: the PARENT,
    /// `~/Library/Mobile Documents`.
    ///
    /// Anchored at the folder itself rather than at `~/Library` on purpose —
    /// NSOpenPanel returns its current directory when nothing is selected, so
    /// the user can press the button immediately and still be granting the
    /// parent. Anchoring one level up would make "Mobile Documents" visible but
    /// would also let a mis-click grant all of `~/Library`.
    ///
    /// THAT ONLY HOLDS IF THE ANCHOR RESOLVES. This used to build the path from
    /// `FileManager.default.homeDirectoryForCurrentUser`, which under the
    /// sandbox is the container — so the anchor was
    /// `~/Library/Containers/com.blainemiller.ReSpace/Data/Library/Mobile Documents`,
    /// a path that does not exist. NSOpenPanel silently ignores a directoryURL
    /// it can't resolve and opens wherever it was last, where the sidebar's
    /// "iCloud Drive" (= `com~apple~CloudDocs`) is one click away. The whole
    /// "press the button immediately and still grant the parent" design was
    /// therefore inoperative, and every setup that took the sidebar produced a
    /// NARROW job — which then seeded a legacy "(App Data)" companion beside
    /// it, i.e. the two-row split this template exists to prevent.
    ///
    /// Returns nil off macOS; the caller falls back to a picker with no anchor.
    static var conventionalMobileDocumentsPath: URL? {
        #if os(macOS)
        return realHomeURL?.appendingPathComponent("Library/\(mobileDocumentsDirName)")
        #else
        return nil
        #endif
    }

    /// Best-guess path to the narrow, Finder-visible iCloud Drive folder.
    ///
    /// Still used by the older entry points that ask for `com~apple~CloudDocs`
    /// specifically. New setups should anchor on
    /// `conventionalMobileDocumentsPath` instead — see the file header for why
    /// the narrow folder leaves app data unprotected.
    ///
    /// Returns nil if we can't compute it — caller must fall back to a folder
    /// picker in that case. Reads the real home via `realHomeURL`, NOT
    /// `FileManager.default.homeDirectoryForCurrentUser`, which under the
    /// sandbox is the container: this helper used to do the latter and
    /// documented the hazard in this very comment while walking into it.
    static var conventionalMacOSPath: URL? {
        #if os(macOS)
        // Existence check is best-effort — we may not have permission to stat it
        // without the security-scoped bookmark, but if it returns a sensible URL
        // we hand it off to the caller who has the right access scope.
        return realHomeURL?.appendingPathComponent(
            "Library/\(mobileDocumentsDirName)/\(cloudDocsContainerName)"
        )
        #else
        return nil
        #endif
    }

    private static func defaultName(destinationRemote: String?) -> String {
        if let remote = destinationRemote {
            return "iCloud Drive — \(remote)"
        }
        return "iCloud Drive Backup"
    }
}


extension ScheduledSync {
    /// A local backup rooted at `~/Library/Mobile Documents` or at `com~apple~CloudDocs` — the iCloud
    /// Drive backup the wizard creates.
    var isICloudDriveJob: Bool {
        sourceRemote == nil
            && (sourcePath.hasSuffix(ICloudDriveBackupTemplate.cloudDocsContainerName)
                || ICloudDriveBackupTemplate.isMobileDocumentsRooted(sourcePath))
    }

    /// True when this is an iCloud Drive backup whose iCloud Drive keeps `folder` ("Desktop" or
    /// "Documents") as a link into `homeURL` — i.e. it backs that folder up itself, as a phase.
    func coversHomeFolderThroughICloud(_ folder: String, homeURL: URL) -> Bool {
        guard isICloudDriveJob, destinationRemote != nil || !destinationPath.isEmpty else { return false }
        let root = URL(fileURLWithPath: sourcePath)
        let rootIsCloudDocs = ICloudDriveBackupTemplate.isCloudDocsRooted(sourcePath) && !ICloudDriveBackupTemplate.isMobileDocumentsRooted(sourcePath)
        let cloudDocs = rootIsCloudDocs ? root : root.appendingPathComponent(ICloudDriveBackupTemplate.cloudDocsContainerName)
        return ICloudDriveBackupTemplate.iCloudBackedHomeFolders(cloudDocs: cloudDocs, homeURL: homeURL).contains(folder)
    }
}
