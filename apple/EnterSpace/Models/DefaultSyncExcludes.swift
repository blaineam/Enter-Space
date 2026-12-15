import Foundation

/// Paths no backup should ever carry, merged into every scheduled sync's filters.
///
/// **Why this exists.** On 2026-08-13 a home-rooted backup uploaded 411 GB of
/// `~/Library/Containers/com.blaineam.Ari/Data/tmp/TemporaryItems/` to object storage — macOS
/// `NSItemProvider` staging directories holding a complete copy of a source tree (git worktrees,
/// xcframeworks, build output, exported .app bundles) that had been dragged into another app three
/// weeks earlier. 39,013 of the 40,718 files transferred in one log window came from that single
/// path.
///
/// The multiplier is what makes it expensive rather than merely wasteful: every staging directory
/// gets a **fresh random name** (`.com.apple.Foundation.NSItemProvider.TJuHh6`), so to rclone each
/// one is entirely new content. The same 200 GB uploads again under a different path every time
/// something is shared. Nothing in the sync was misconfigured — there was simply no default
/// exclusion set, so a backup pointed anywhere near `$HOME` hoovers up temp staging and package
/// caches indefinitely.
///
/// **Deliberately narrow.** This does NOT exclude `~/Library` wholesale — real application data
/// lives there and people back it up on purpose. Each entry below is either OS-managed scratch
/// space or a package cache that is regenerated from a manifest on demand, so excluding it loses
/// nothing recoverable.
///
/// Patterns are rclone filter syntax, relative to the sync's source root, and are merged
/// alongside the pre-scan's transient excludes rather than written into the user's saved filters —
/// so they stay visible as a product default and never silently rewrite someone's configuration.
enum DefaultSyncExcludes {

    /// OS-managed scratch. The first entry is the one that cost 411 GB.
    static let temporary: [String] = [
        // Per-app sandbox scratch. `Data/tmp` is documented as purgeable by the system; the
        // TemporaryItems subtree beneath it is where drag/share staging copies land.
        "Library/Containers/*/Data/tmp/**",
        "Library/Group Containers/*/tmp/**",
        // The same staging directories reached by any other route (a container symlinked
        // elsewhere, a source root pointed deeper into the tree).
        "**/TemporaryItems/**",
        "**/.com.apple.Foundation.NSItemProvider.*/**",
        // Trash is not a backup.
        ".Trash/**",
        "**/.Trashes/**",
    ]

    /// Caches and build output — all regenerable, none worth storage or egress.
    static let regenerable: [String] = [
        "Library/Caches/**",
        "Library/Developer/Xcode/DerivedData/**",
        "Library/Developer/CoreSimulator/Caches/**",
        "go/pkg/mod/**",
        ".gradle/caches/**",
        ".cargo/registry/**",
        ".npm/_cacache/**",
        ".cache/**",
        "**/node_modules/**",
        "**/.DS_Store",
    ]

    /// Container and VM disk stores — bytes a file-level copy could not restore even if it carried
    /// them.
    ///
    /// **Why this exists.** On 2026-08-14 a home backup carried Docker Desktop's `Docker.raw` at
    /// **3.6 TiB**. The file held **4.5 GiB** of real data. It is a sparse disk image sized to the
    /// whole volume at creation, so 99.9% of it is holes — and a hole reads back as zeros, which
    /// means it transfers as zeros. Nothing was misconfigured; the file simply reports a size 800×
    /// larger than it occupies, and every tool that asks the filesystem how big it is gets told
    /// 3.6 TiB.
    ///
    /// **Size is only half the argument.** The other half is that the copy would be useless. These
    /// are live guest filesystems written by a running VM, so reading one file-by-file catches it
    /// mid-transaction: you get a torn image, not a restorable one. What is inside is also
    /// reconstructible by definition — images re-pull from a registry, volumes are declared in
    /// compose files, simulators and emulators are recreated from a menu.
    ///
    /// **User-authored VMs are deliberately absent.** UTM, Parallels and VMware bundles are hand-built
    /// machines someone may well want kept, so they are not name-excluded here. `SparseFileGuard`
    /// catches those by measurement instead — which reports what it found and why, rather than
    /// assuming the file is worthless.
    static let virtualMachineDisks: [String] = [
        // Docker Desktop — the 3.6 TiB file. `vms/` holds the disk image and its VM state; the
        // settings and credentials that are worth keeping live elsewhere under Data/.
        "Library/Containers/com.docker.docker/Data/vms/**",
        // The same Linux VM behind other front ends.
        "Library/Application Support/rancher-desktop/lima/**",
        ".lima/**",
        ".colima/**",
        ".local/share/containers/podman/machine/**",
        // Rootless container image store — every layer re-pulls from its registry.
        ".local/share/containers/storage/**",
        // Simulator and emulator device images. Tens of GB each, recreated from a menu, and stale
        // the moment a new runtime installs.
        "Library/Developer/CoreSimulator/Devices/**",
        ".android/avd/**",
    ]

    /// Working state belonging to another sync engine.
    ///
    /// **Why this exists.** A home backup on 2026-08-21 was logging thousands of lines a minute
    /// like `delete skipped for Library/Application Support/FileProvider/<uuid>/wharf/wharf/
    /// propagate/2507646`. That subtree is the File Provider daemon's transaction spool — it
    /// churns continuously while iCloud Drive is doing anything at all, and every one of those
    /// ephemeral files was being enumerated, attempted, and then RECORDED in the backup catalog.
    ///
    /// The catalog on that machine had reached **2,326,982 entries in a 2.0 GB SQLite file**, and
    /// the Time Portal — which walks it — was stalling the main thread inside `sqlite3_step`
    /// (`[Hang] main thread stalled 1.10s`, backtrace through `BackupCatalog.allEntries`). So this
    /// is not only wasted egress: the recovery browser was being made unusable by files that could
    /// never be restored into anything.
    ///
    /// **Nothing here is restorable by design.** These are per-machine daemon internals keyed to
    /// local database rows and provider identifiers; copying them to another Mac and back would
    /// produce a corrupt sync state, not a recovered one. The DOCUMENTS these engines manage are
    /// backed up from their real locations (`~/Library/Mobile Documents`, the provider's own
    /// folder) and are unaffected.
    static let syncEngineState: [String] = [
        // File Provider transaction spool — `wharf` holds the ingest/propagate/delete queues.
        "Library/Application Support/FileProvider/*/wharf/**",
        // iCloud Drive's local session/staging database.
        "Library/Application Support/CloudDocs/session/**",
        // The daemon's own scratch alongside it.
        "Library/Application Support/CloudDocs/*/session/**",
    ]

    /// Everything applied by default.
    ///
    /// Kept as one flat list because rclone evaluates filters in order and these are all excludes —
    /// the split above is for reading, not for precedence.
    /// Paths macOS will not let this app read, whatever the user does.
    ///
    /// **Why this exists.** A home-rooted backup reported
    /// `failed to open directory "Library/Application Support/AddressBook":
    /// operation not permitted` and counted it among the run's errors. The
    /// permission is not missing by accident and cannot be granted: these
    /// subtrees are gated by TCC behind entitlements a sandboxed App Store
    /// build does not carry (Contacts, Calendars, Reminders) or behind Full
    /// Disk Access, which a sandboxed app cannot meaningfully hold. Every run
    /// over a home folder walks into them, fails identically, and reports it as
    /// though the user could act on it.
    ///
    /// Excluding them is not a loss: the copy was never possible. What it buys
    /// is that a home backup stops accruing errors nobody can clear, and stops
    /// burying the failures that ARE actionable underneath them.
    ///
    /// **Deliberately NOT in `all`.** `all` is also `DestinationCleanup`'s
    /// default, and that pass proposes DELETING matching objects already at the
    /// destination. These are real user data — a machine that once had the
    /// grant, or a restore from elsewhere, may well have copies out there.
    /// "Cannot be read from here" is not "safe to delete", so this set filters
    /// what future runs attempt and never nominates anything for removal.
    static let systemReserved: [String] = [
        // Other apps' sandbox containers. Enter Space is itself sandboxed, and
        // the App Sandbox container mechanism is not something user-selected
        // access to the home folder overrides — so these cannot be read no
        // matter what the user grants, and every run produces the same crop of
        // `operation not permitted` failures against the same directories.
        //
        // Nothing is lost by skipping them, because nothing could be copied.
        // What IS gained: each container's `Data` is mostly symlinks pointing
        // back into the real home — Desktop, Downloads, Movies, Music,
        // Pictures — and with ~880 containers on this machine that is several
        // thousand `.rclonelink` sidecars describing paths already being
        // backed up directly. (`linksMode` is `preserve` here, so they are
        // written as sidecars rather than followed; nothing re-walks the home
        // directory. It is waste, not recursion.)
        //
        // `Data/tmp/**` was already excluded; the container itself was not.
        "Library/Containers/*/Data/**",
        // Gated behind entitlements this build does not carry.
        "Library/Application Support/AddressBook/**",
        // Contacts-guarded preferences: "failed to open source object …
        // com.apple.AddressBook.plist: operation not permitted" was the
        // job-level error that marked a 147k-file run failed on 2026-09-10.
        "Library/Preferences/com.apple.AddressBook*",
        "Library/Calendars/**",
        "Library/Reminders/**",
        // Gated behind Full Disk Access.
        "Library/Mail/**",
        "Library/Messages/**",
        "Library/Safari/**",
        "Library/Cookies/**",
        "Library/HomeKit/**",
        "Library/IdentityServices/**",
        "Library/Accounts/**",
        "Library/Application Support/CallHistoryDB/**",
        "Library/Application Support/CallHistoryTransactions/**",
        "Library/Application Support/com.apple.TCC/**",
        // Private system stores that are always denied and never useful.
        "Library/Suggestions/**",
        "Library/Biome/**",
        "Library/Trial/**",
        "Library/DuetExpertCenter/**",
        "Library/PersonalizationPortrait/**",
        "Library/Metadata/CoreSpotlight/**",
        // Each of these produced `failed to open directory … operation not
        // permitted` three times in one day's logs (2026-09-10), on a home
        // backup, from a sandboxed build. Same shape as the rest of this list:
        // macOS will refuse the read however the run is configured, so every
        // run pays a failed open and an error it can do nothing about.
        "Library/Weather/**",
        "Library/StatusKit/**",
        "Library/Shortcuts/**",
        "Library/Sharing/**",
        // Chromium browsers keep cookies and credentials under here and macOS
        // gates the whole profile. Only Brave has shown up in this user's
        // errors so only Brave is listed — this is built from evidence, not
        // from a guess at every browser.
        "Library/Application Support/BraveSoftware/Brave-Browser/**",
    ]

    /// Enter Space's OWN state. Never backed up by a home-rooted sync.
    ///
    /// Two reasons, either sufficient. It is LIVE during the run: the backup
    /// catalog is written as the sync progresses, and rclone computed an MD5
    /// of `BackupCatalog/BackupCatalog.sqlite`, uploaded it, and S3 rejected
    /// the PutObject with `BadDigest: The Content-Md5 you specified did not
    /// match what we received` — the file had changed under it. That is the
    /// app backing up its own diary of the backup it is in the middle of, and
    /// it cannot ever be consistent. And it holds SECRETS: the working
    /// `rclone.conf` (plaintext when conf encryption is off), `ipc.secret`,
    /// and the certificates — none of which belong on a NAS or in a bucket
    /// as a side effect of backing up Documents.
    ///
    /// Nothing here is restorable by copying it back, for the same reason
    /// `syncEngineState` gives: it is keyed to this machine's live databases.
    /// The catalog rebuilds; the conf is reconciled from iCloud/Keychain.
    ///
    /// Kept OUT of `all` on purpose: `all` is what `DestinationCleanup` may
    /// propose deleting, and whether stale copies of a 2 GB catalog should be
    /// purged from destinations is a separate decision from whether to stop
    /// making new ones.
    static let ownState: [String] = [
        "Library/Group Containers/group.com.blainemiller.ReSpace/**",
        "Library/Group Containers/group.com.blainemiller.ReSpace.fskittest/**",
    ]

    /// Everything a backup should skip because it is junk — and the set
    /// `DestinationCleanup` may propose deleting. `systemReserved` is
    /// deliberately absent; see its note.
    static let all: [String] = temporary + regenerable + virtualMachineDisks + syncEngineState

    /// What a run actually filters on: the junk above, plus the paths macOS
    /// will refuse to hand over however the run is configured.
    static let syncFilters: [String] = all + systemReserved + ownState

    /// Would the default set exclude this path?
    ///
    /// Used by `DestinationCleanup`, which walks a sync's DESTINATION and proposes removing what
    /// an earlier run uploaded before these rules existed — the 411 GB of staging above, and the
    /// `Docker.raw` below. That pass names the specific pattern each object matched, which is why
    /// `patterns` is a parameter rather than always the full set.
    ///
    /// Matching is intentionally simple — `**` spans separators, `*` does not — because these
    /// patterns are also handed verbatim to rclone. It is not identical to rclone, though, and the
    /// difference matters where it is used: this anchors at the root, while rclone treats an
    /// unanchored pattern as matching at any depth. So this is STRICTLY NARROWER than the filter
    /// that produced the exclusion, and a cleanup pass built on it errs toward leaving a file
    /// alone. For something that deletes, that is the right direction for the two to differ.
    static func matches(_ relativePath: String, patterns: [String] = all) -> Bool {
        let path = relativePath.hasPrefix("/") ? String(relativePath.dropFirst()) : relativePath
        for pattern in patterns where matchGlob(pattern: pattern, path: path) { return true }
        return false
    }

    /// Translate an rclone-style glob to a regex and test it.
    private static func matchGlob(pattern: String, path: String) -> Bool {
        var regex = "^"
        var i = pattern.startIndex
        while i < pattern.endIndex {
            let ch = pattern[i]
            if ch == "*" {
                let next = pattern.index(after: i)
                if next < pattern.endIndex, pattern[next] == "*" {
                    regex += ".*"                     // ** — crosses separators
                    i = pattern.index(after: next)
                    continue
                }
                regex += "[^/]*"                      // * — stays within one component
            } else if ch == "?" {
                regex += "[^/]"
            } else {
                regex += NSRegularExpression.escapedPattern(for: String(ch))
            }
            i = pattern.index(after: i)
        }
        regex += "$"
        return path.range(of: regex, options: [.regularExpression]) != nil
    }
}
