//
//  BackupHealth.swift
//  Enter Space
//
//  Aggregates the user's current backup configuration into a typed list of
//  recommendations. Drives the dashboard "Complete your backup setup" banner
//  and, later, the comprehensive setup wizard.
//
//  Design principles:
//    - Pure & synchronous: no async work, no rclone RC calls, no FileManager I/O.
//      Inputs are the cached `scheduledSyncs` and `remotes` arrays. This keeps the
//      banner reactive (recomputes cheaply when @Published collections change) and
//      free of UI flicker / loading states.
//    - Conservative: when in doubt, DON'T raise a recommendation. False positives
//      train users to dismiss the banner.
//    - Ordered by importance, not by category: the first recommendation should be
//      the one a brand-new user benefits most from acting on.
//    - Each recommendation has a stable ID so dismissals survive across restarts
//      and don't reappear for items the user explicitly snoozed.
//
//  WATCHDOG-BACKED RECOMMENDATIONS (added later — read before touching snooze)
//  --------------------------------------------------------------------------
//  Everything above is ADVICE: "you'd be safer if you also…". Snoozing advice
//  for 14 days is exactly right, because the user is allowed to decide that
//  3-2-1 isn't for them this fortnight.
//
//  `BackupWatchdog` produces something categorically different: a statement
//  that a backup the user already asked for is NOT HAPPENING. That is not
//  advice, and a 14-day snooze on it is a 14-day hole in someone's data. So the
//  recommendations fed from critical watchdog alerts are marked
//  `isSnoozeable == false`: the ✕ is not offered on them, and
//  `visibleRecommendations` ignores any snooze record they might have picked up.
//  They disappear when the condition clears, and not before.
//
//  The advisory ones (a sync that's transferring nothing, a restore test that's
//  overdue) keep the normal snooze behaviour — those really are "worth knowing,
//  not urgent", and making everything unsnoozeable would just teach the user to
//  ignore the whole banner, which is the failure mode this file's header has
//  warned about from the start.
//
//  Watchdog alerts are passed IN (`compute(syncs:remotes:alerts:)`) rather than
//  computed here, because the watchdog needs run history from the catalog and
//  this type is deliberately pure and synchronous. The parameter defaults to
//  empty so every existing call site keeps its original behaviour.
//

import Foundation

// MARK: - Recommendation kinds

/// One actionable suggestion. Cases are ordered by typical importance — see
/// `BackupHealth.compute` for the actual sort.
enum BackupHealthRecommendation: Hashable, Identifiable {
    /// User has no enabled scheduled syncs at all. Highest priority — without
    /// at least one configured sync nothing else matters.
    ///
    /// `wizardPreviouslyCompleted` is set when `BackupWizardStorage.lastCompletedAt`
    /// is non-nil — i.e. the user has walked through the setup wizard before and
    /// then deleted (or never saved) their syncs. We use it to soften the copy
    /// ("Re-run setup" instead of "Start setup") so the user isn't shown the
    /// brand-new-user welcome twice.
    case noBackupAtAll(wizardPreviouslyCompleted: Bool)

    // MARK: Watchdog-backed (non-snoozeable) — see the header note.

    /// One or more enabled, scheduled syncs have NEVER completed a run.
    /// Fed by `BackupAlert.Kind.neverRan`. The user configured a backup, the
    /// app showed it in the list ever since, and nothing was ever copied.
    case backupNeverRan(syncNames: [String])
    /// Syncs that used to run and have now been silent for many multiples of
    /// their own schedule. Fed by critical `BackupAlert.Kind.missedSchedule`.
    case backupStoppedRunning(syncNames: [String])
    /// Syncs failing run after run. Fed by critical
    /// `BackupAlert.Kind.repeatedFailure`.
    case backupRepeatedlyFailing(syncNames: [String])
    /// Syncs the delete guard refused to run, and which therefore haven't run
    /// since. Fed by `BackupAlert.Kind.guardAborted`. Distinct from a failure:
    /// nothing is broken, but a human decision is blocking the backup.
    case backupBlockedBySafetyGuard(syncNames: [String])
    /// A restore drill downloaded samples and they didn't match. Fed by
    /// critical `BackupAlert.Kind.verificationFailed`. The backup exists; the
    /// claim that it is restorable does not currently hold.
    case restoreTestFailed(syncNames: [String])
    /// Syncs that keep succeeding while transferring nothing at all. Fed by
    /// `BackupAlert.Kind.flatline`. Advisory (and snoozeable): the usual cause
    /// is a lost folder permission or an over-broad filter, but a genuinely
    /// static source looks the same from here.
    case backupTransferringNothing(syncNames: [String])

    /// No sync sends its data to a `crypt`-type rclone remote. Anything stored
    /// at a destination without encryption is readable by whoever has access to
    /// that destination — a 3rd-party cloud admin, anyone who steals a USB drive, etc.
    case destinationNotEncrypted
    /// No sync covers the iCloud Drive folder. iCloud is a sync service, not a
    /// backup — Apple does not keep version history of every file forever.
    case iCloudDriveNotCovered
    /// No `photosBackup` sync exists. Same argument as iCloud Drive: iCloud Photos
    /// is sync, not backup; deleted photos disappear from all devices after 30 days.
    case photosLibraryNotCovered
    /// No sync covers the user's home folder. The big catch-all — captures app
    /// settings, dotfiles, project trees, anything outside iCloud and Photos.
    case homeFolderNotCovered
    /// All enabled syncs target the same destination remote. The "1" in 3-2-1 says
    /// at least one copy should be offsite / on different media.
    case noOffsiteCopy
    /// No sync has `backupDirEnabled = true`. Without `--backup-dir` rclone overwrites
    /// in place; you can recover from "this file is gone" but not "this file was edited
    /// last Tuesday and I want yesterday's version."
    case noVersionHistory
    /// One or more enabled syncs have never successfully run, or haven't run in 7+ days.
    /// Includes the offending sync names so the user knows which to investigate.
    case staleOrFailingSyncs(syncNames: [String])
    /// User has an existing sync whose source equals their real home directory
    /// but isn't using the safe-home-backup flags (`oneFileSystem`,
    /// `honorExcludeFromBackupAttr`, `linksMode = .preserve`). Without
    /// `oneFileSystem` in particular, a re-run can dive into the Enter Space FPE
    /// mount and try to back the cloud up onto itself — see the earlier 4.8 TB
    /// incident. Surfacing this prompts the user to upgrade the sync to
    /// HomeBackupTemplate defaults. Carries the sync IDs the upgrade applies to.
    case upgradeHomeBackupSafety(syncIds: [UUID])
    /// An iCloud backup exists, but it was granted only the NARROW folder —
    /// `com~apple~CloudDocs` — so app data under `Library/Mobile Documents`
    /// isn't covered, and can't be until the user grants the parent.
    ///
    /// "Back up my iCloud Drive" only ever meant `com~apple~CloudDocs` — the
    /// folder Finder shows. Every app's iCloud documents live in a SIBLING
    /// ubiquity container, and nothing else covers them: home backups exclude
    /// `Library/Mobile Documents/**` wholesale to avoid materializing the tree.
    /// One real machine had 28.83 GB of app data in that position.
    ///
    /// A backup rooted at `Library/Mobile Documents` covers all of it from one
    /// grant, which is what every new setup now creates — so this fires only
    /// for the narrow shape, and only when no unified sync and no legacy
    /// app-data companion is picking those containers up. A security-scoped
    /// bookmark to `com~apple~CloudDocs` grants nothing on its siblings, so a
    /// user whose only bookmark is the narrow one gets no coverage and —
    /// without this — no indication of it.
    /// Carries the iCloud syncs that are missing coverage.
    case iCloudAppDataNeedsAccess(syncIds: [UUID])

    var id: String {
        switch self {
        case .noBackupAtAll: return "backup.health.noBackupAtAll"
        case .backupNeverRan: return "backup.health.backupNeverRan"
        case .backupStoppedRunning: return "backup.health.backupStoppedRunning"
        case .backupRepeatedlyFailing: return "backup.health.backupRepeatedlyFailing"
        case .backupBlockedBySafetyGuard: return "backup.health.backupBlockedBySafetyGuard"
        case .restoreTestFailed: return "backup.health.restoreTestFailed"
        case .backupTransferringNothing: return "backup.health.backupTransferringNothing"
        case .destinationNotEncrypted: return "backup.health.destinationNotEncrypted"
        case .iCloudDriveNotCovered: return "backup.health.iCloudDriveNotCovered"
        case .photosLibraryNotCovered: return "backup.health.photosLibraryNotCovered"
        case .homeFolderNotCovered: return "backup.health.homeFolderNotCovered"
        case .noOffsiteCopy: return "backup.health.noOffsiteCopy"
        case .noVersionHistory: return "backup.health.noVersionHistory"
        case .staleOrFailingSyncs: return "backup.health.staleOrFailingSyncs"
        case .upgradeHomeBackupSafety: return "backup.health.upgradeHomeBackupSafety"
        case .iCloudAppDataNeedsAccess: return "backup.health.iCloudAppDataNeedsAccess"
        }
    }

    enum Severity {
        case critical    // red — no backup, no encryption
        case warning     // orange — missing coverage, stale syncs
        case info        // blue/gray — best-practice nudges (3-2-1, version history)
    }

    var severity: Severity {
        switch self {
        case .noBackupAtAll, .destinationNotEncrypted,
             .upgradeHomeBackupSafety,
             .backupNeverRan, .backupStoppedRunning,
             .backupRepeatedlyFailing, .backupBlockedBySafetyGuard,
             .restoreTestFailed:                                 return .critical
        case .iCloudDriveNotCovered, .photosLibraryNotCovered,
             .homeFolderNotCovered, .staleOrFailingSyncs,
             .iCloudAppDataNeedsAccess,
             .backupTransferringNothing:                         return .warning
        case .noOffsiteCopy, .noVersionHistory:                  return .info
        }
    }

    /// Whether the user is allowed to snooze this away for 14 days.
    ///
    /// False for every recommendation that says a backup the user already
    /// asked for is not happening. Those aren't suggestions — hiding one for a
    /// fortnight hides a fortnight of unprotected data, and the whole reason
    /// this feature exists is that the app used to give "the illusion of solid
    /// backups". They clear when the condition clears. See the file header.
    var isSnoozeable: Bool {
        switch self {
        case .backupNeverRan, .backupStoppedRunning,
             .backupRepeatedlyFailing, .backupBlockedBySafetyGuard,
             .restoreTestFailed:
            return false
        default:
            return true
        }
    }

    /// "‘A’, ‘B’ and 2 more" — the shared phrasing for the watchdog-backed
    /// cases, which all carry a list of sync names. Kept to three so the body
    /// stays a readable sentence rather than a dump.
    private static func nameList(_ names: [String]) -> String {
        let quoted = names.prefix(3).map { "\u{2018}\($0)\u{2019}" }
        let more = names.count > 3 ? " and \(names.count - 3) more" : ""
        return quoted.joined(separator: ", ") + more
    }

    /// Short headline (≈40 chars) for the banner card title.
    var title: String {
        switch self {
        case .noBackupAtAll(let wasCompleted):
            return wasCompleted
                ? String(localized: "No backups configured")
                : String(localized: "Set up your first backup")
        case .backupNeverRan(let names):
            return names.count == 1
                ? String(localized: "‘\(names[0])’ has never run")
                : String(localized: "\(names.count) backups have never run")
        case .backupStoppedRunning(let names):
            return names.count == 1
                ? String(localized: "‘\(names[0])’ stopped running")
                : String(localized: "\(names.count) backups stopped running")
        case .backupRepeatedlyFailing(let names):
            return names.count == 1
                ? String(localized: "‘\(names[0])’ keeps failing")
                : String(localized: "\(names.count) backups keep failing")
        case .backupBlockedBySafetyGuard(let names):
            return names.count == 1
                ? String(localized: "‘\(names[0])’ was stopped for safety")
                : String(localized: "\(names.count) backups stopped for safety")
        case .restoreTestFailed(let names):
            return names.count == 1
                ? String(localized: "‘\(names[0])’ failed its restore test")
                : String(localized: "\(names.count) backups failed a restore test")
        case .backupTransferringNothing(let names):
            return names.count == 1
                ? String(localized: "‘\(names[0])’ is backing up nothing")
                : String(localized: "\(names.count) backups are copying nothing")
        case .destinationNotEncrypted:
            return String(localized: "Encrypt your backup destination")
        case .iCloudDriveNotCovered:
            return String(localized: "Back up your iCloud Drive")
        case .photosLibraryNotCovered:
            return String(localized: "Back up your Photos library")
        case .homeFolderNotCovered:
            return String(localized: "Back up your home folder")
        case .noOffsiteCopy:
            return String(localized: "Add a second backup location")
        case .noVersionHistory:
            return String(localized: "Enable version history")
        case .staleOrFailingSyncs(let names):
            if names.count == 1 {
                return String(localized: "‘\(names[0])’ hasn't run successfully")
            } else {
                return String(localized: "\(names.count) backups need attention")
            }
        case .upgradeHomeBackupSafety(let ids):
            return ids.count == 1
                ? String(localized: "Upgrade home backup safety")
                : String(localized: "Upgrade \(ids.count) home backups")
        case .iCloudAppDataNeedsAccess:
            return String(localized: "Your apps' iCloud data isn't backed up")
        }
    }

    /// One-paragraph explanation suitable for the banner body.
    var detail: String {
        switch self {
        case .backupNeverRan(let names):
            // Every case in this switch writes singular and plural out in
            // full rather than interpolating the verb and the pronoun.
            // "has"/"have", "it"/"them", "keeps"/"keep" are English grammar:
            // passing them as arguments left every translation with a choice
            // between printing an English word in the middle of a German or
            // Japanese sentence and dropping the argument altogether, and the
            // catalog contained both. Writing both forms also lets the rest of
            // each sentence agree — "its destination is" against "their
            // destinations are" — which one interpolated string cannot do.
            return names.count == 1
                ? String(localized: "\(Self.nameList(names)) has never completed a single run, so nothing from it exists at the destination — despite appearing in your list of backups all this time. Open it and run it once; the error it stops on will name the folder permission or destination that needs fixing.")
                : String(localized: "\(Self.nameList(names)) have never completed a single run, so nothing from them exists at the destination — despite appearing in your list of backups all this time. Open each one and run it once; the error it stops on will name the folder permission or destination that needs fixing.")
        case .backupStoppedRunning(let names):
            return names.count == 1
                ? String(localized: "\(Self.nameList(names)) has gone far past its own schedule without completing, so everything changed since then is unprotected. Run it now, then check that the source and destination are still reachable and that Enter Space is allowed to run in the background.")
                : String(localized: "\(Self.nameList(names)) have gone far past their own schedules without completing, so everything changed since then is unprotected. Run them now, then check that the sources and destinations are still reachable and that Enter Space is allowed to run in the background.")
        case .backupRepeatedlyFailing(let names):
            return names.count == 1
                ? String(localized: "\(Self.nameList(names)) has failed several runs in a row, so its destination is out of date. Open it and run it while you watch — seeing which step it stops at is usually enough to identify the fix.")
                : String(localized: "\(Self.nameList(names)) have failed several runs in a row, so their destinations are out of date. Open each one and run it while you watch — seeing which step it stops at is usually enough to identify the fix.")
        case .backupBlockedBySafetyGuard(let names):
            return names.count == 1
                ? String(localized: "Enter Space refused to run \(Self.nameList(names)) because it was about to delete an unusual amount of data at the destination, and it hasn't run since. Your existing backup is untouched. Review what it wanted to remove, then approve it or fix the source.")
                : String(localized: "Enter Space refused to run \(Self.nameList(names)) because they were about to delete an unusual amount of data at the destination, and they haven't run since. Your existing backups are untouched. Review what each one wanted to remove, then approve it or fix the source.")
        case .restoreTestFailed(let names):
            return names.count == 1
                ? String(localized: "Enter Space downloaded a sample of files from \(Self.nameList(names)) and they didn't match the originals, so a restore from it can't be trusted right now. Open Recovery Confidence to see which files differed, then run the backup again to re-upload them.")
                : String(localized: "Enter Space downloaded a sample of files from \(Self.nameList(names)) and they didn't match the originals, so a restore from them can't be trusted right now. Open Recovery Confidence to see which files differed, then run the backups again to re-upload them.")
        case .backupTransferringNothing(let names):
            return names.count == 1
                ? String(localized: "\(Self.nameList(names)) keeps reporting success while copying no files at all. That's usually a lost folder permission or a filter that excludes everything — though a source that genuinely never changes looks the same. Open it, confirm the source folder still opens, and run it once to see what it finds.")
                : String(localized: "\(Self.nameList(names)) keep reporting success while copying no files at all. That's usually a lost folder permission or a filter that excludes everything — though a source that genuinely never changes looks the same. Open each one, confirm the source folder still opens, and run it once to see what it finds.")
        case .noBackupAtAll(let wasCompleted):
            return wasCompleted
                ? String(localized: "You don't currently have any backups configured. You've used the setup wizard before — re-run it to get back to full coverage.")
                : String(localized: "You don't have any scheduled backups yet. Let's walk through getting your most important data protected — takes about 5 minutes.")
        case .destinationNotEncrypted:
            return String(localized: "Your backup is going to a destination without rclone crypt. Anyone with access to that destination (a cloud admin, someone who steals a drive) could read your files. Wrap the destination in an encrypted layer.")
        case .iCloudDriveNotCovered:
            return String(localized: "iCloud Drive syncs files; it doesn't keep a history. Deleted files vanish from everywhere after 30 days. Add an iCloud Drive backup so you always have a way back.")
        case .photosLibraryNotCovered:
            return String(localized: "iCloud Photos is sync, not backup — a deletion (yours or otherwise) propagates everywhere. Set up a Photos Backup sync to keep originals safe in your own destination.")
        case .homeFolderNotCovered:
            return String(localized: "Your home folder holds app settings, dotfiles, projects, and everything else not in iCloud or Photos. One-click setup with safe defaults available.")
        case .noOffsiteCopy:
            return String(localized: "All your backups go to the same destination. The 3-2-1 rule (3 copies, 2 media types, 1 offsite) protects against the destination itself failing. Add a second backup target.")
        case .noVersionHistory:
            return String(localized: "Your backups overwrite the destination in place, so you can recover deleted files but not earlier versions of edited ones. Enable `.previous-versions` on at least your most important sync.")
        case .staleOrFailingSyncs(let names):
            let preview = names.prefix(3).joined(separator: ", ")
            let tail = names.count > 3 ? String(localized: " and \(names.count - 3) more") : ""
            return String(localized: "These backups haven't completed successfully in over 7 days: \(preview)\(tail). A backup you can't trust is worse than no backup at all — open each to investigate.")
        case .upgradeHomeBackupSafety:
            return String(localized: "Your home folder backup was created before Enter Space's safe-home-backup defaults existed. Without them, a re-run can dive into mounted cloud storage and try to back the cloud up onto itself. One tap upgrades the sync with the safe flags.")
        case .iCloudAppDataNeedsAccess:
            return String(localized: "“iCloud Drive” in Finder is only part of what you keep in iCloud — every app that stores documents there keeps them in a separate folder alongside it, and your backup covers only the iCloud Drive folder itself. Your home folder backup skips them too, on purpose. One permission fixes it: allow Enter Space to read Library/Mobile Documents, the folder that holds both, and the same backup covers everything. The picker will open there.")
        }
    }

    /// CTA button label.
    var ctaLabel: String {
        switch self {
        case .noBackupAtAll(let wasCompleted):
            return wasCompleted
                ? String(localized: "Re-run setup")
                : String(localized: "Start setup")
        case .backupNeverRan, .backupStoppedRunning,
             .backupRepeatedlyFailing, .backupTransferringNothing:
            return String(localized: "Review backups")
        case .backupBlockedBySafetyGuard:
            return String(localized: "Review what changed")
        case .restoreTestFailed:
            return String(localized: "Open Recovery Confidence")
        case .destinationNotEncrypted: return String(localized: "Create encrypted remote")
        case .iCloudDriveNotCovered:   return String(localized: "Back up iCloud Drive")
        case .photosLibraryNotCovered: return String(localized: "Back up Photos")
        case .homeFolderNotCovered:    return String(localized: "Back up home folder")
        case .noOffsiteCopy:           return String(localized: "Add second location")
        case .noVersionHistory:        return String(localized: "Enable version history")
        case .staleOrFailingSyncs:     return String(localized: "Review backups")
        case .upgradeHomeBackupSafety: return String(localized: "Upgrade safely")
        case .iCloudAppDataNeedsAccess: return String(localized: "Grant access")
        }
    }

    /// SF Symbol name for the leading icon.
    var iconName: String {
        switch self {
        case .noBackupAtAll:           return "shield.lefthalf.filled.slash"
        case .backupNeverRan:          return "shield.slash.fill"
        case .backupStoppedRunning:    return "clock.badge.exclamationmark.fill"
        case .backupRepeatedlyFailing: return "exclamationmark.octagon.fill"
        case .backupBlockedBySafetyGuard: return "hand.raised.fill"
        case .restoreTestFailed:       return "xmark.shield.fill"
        case .backupTransferringNothing: return "waveform.path.ecg"
        case .destinationNotEncrypted: return "lock.open.fill"
        case .iCloudDriveNotCovered:   return "icloud.fill"
        case .photosLibraryNotCovered: return "photo.stack.fill"
        case .homeFolderNotCovered:    return "house.fill"
        case .noOffsiteCopy:           return "externaldrive.connected.to.line.below"
        case .noVersionHistory:        return "clock.arrow.circlepath"
        case .staleOrFailingSyncs:     return "exclamationmark.triangle.fill"
        case .upgradeHomeBackupSafety: return "arrow.up.circle.fill"
        case .iCloudAppDataNeedsAccess: return "folder.badge.questionmark"
        }
    }
}

// MARK: - Computed health

struct BackupHealth {
    /// Every recommendation that applies right now, sorted by importance (critical first).
    /// Includes both visible and snoozed items — `visibleRecommendations` filters.
    let allRecommendations: [BackupHealthRecommendation]

    /// IDs of the watchdog alerts that were folded into `allRecommendations`.
    ///
    /// The banner used to draw `watchdog.activeAlerts` AND the recommendations
    /// computed from them, so every promoted alert appeared TWICE — once as a
    /// `BackupAlertCard` and again as the `BackupHealthCard` it became. Six of
    /// the eight alert kinds are promoted, so this was not a "never ran" quirk;
    /// it was most of the dashboard.
    ///
    /// Identities and not kinds, because promotion is severity-gated: a
    /// warning-level `neverRan` is NOT promoted, and filtering by kind would
    /// erase it from the dashboard entirely instead of deduping it.
    let promotedAlertIDs: Set<String>

    /// The alerts that still need to draw their own card — the ones no
    /// recommendation speaks for.
    func unpromotedAlerts(from alerts: [BackupAlert]) -> [BackupAlert] {
        alerts.filter { !promotedAlertIDs.contains($0.id) }
    }

    /// Watchdog alerts a given card speaks for, keyed by recommendation id.
    ///
    /// Dismissing a card has to silence the condition behind it, not just the
    /// card: these recommendations are deliberately non-snoozeable, so a snooze
    /// record would be ignored and the card would reappear on the next
    /// recompute. That is what "the close button must work reliably" was about.
    let alertIDsByRecommendation: [String: Set<String>]

    func alertIDs(for rec: BackupHealthRecommendation) -> [String] {
        Array(alertIDsByRecommendation[rec.id] ?? [])
    }

    /// Recommendations the user should see right now. Equal to `allRecommendations`
    /// minus snoozed entries.
    ///
    /// Non-snoozeable recommendations (the watchdog-backed criticals) are never
    /// filtered, even if a snooze record exists for them — a record can survive
    /// from an older build, and "a backup that isn't running" must not be
    /// hideable. See the file header.
    var visibleRecommendations: [BackupHealthRecommendation] {
        let snoozed = BackupHealthSnooze.activeSnoozedIDs()
        return allRecommendations.filter { !$0.isSnoozeable || !snoozed.contains($0.id) }
    }

    /// True if at least one critical-severity rec is visible. Used to decide whether
    /// the banner needs prominent treatment.
    var hasCriticalIssue: Bool {
        visibleRecommendations.contains { $0.severity == .critical }
    }

    // MARK: - Computation

    /// Real user home directory, ignoring the sandbox container. Returns nil only
    /// if the system directory service is unreachable (effectively never).
    ///
    /// Why this exists:
    ///   Inside a sandboxed app, `FileManager.default.homeDirectoryForCurrentUser`
    ///   returns `~/Library/Containers/<bundleId>/Data` rather than the real
    ///   `/Users/<user>`. The same is true of `NSHomeDirectory()` and the `HOME`
    ///   environment variable. The Unix-level `getpwuid(getuid())` syscall
    ///   bypasses all of that and reports the real user record, which is exactly
    ///   what string comparisons against `sync.sourcePath` need.
    static func realUserHomeDirectory() -> String? {
        let uid = getuid()
        guard let pw = getpwuid(uid) else { return nil }
        return String(cString: pw.pointee.pw_dir)
    }

    /// Walk the remotes-by-name map and return the set of remote NAMES whose
    /// effective type (following alias chains, peeking through to crypt) is
    /// "crypt". Used by the encryption-coverage check.
    ///
    /// Resolution rules:
    ///   - `type == "crypt"` ⇒ encrypted, done.
    ///   - `type == "alias"` ⇒ follow `underlyingTarget` (strip `:path` suffix).
    ///   - anything else ⇒ not encrypted.
    ///   - depth-limit 4 ⇒ defensive cap against malformed cycles.
    private static func resolveEncryptedRemoteNames(remotesByName: [String: Remote]) -> Set<String> {
        var encrypted = Set<String>()
        for (name, _) in remotesByName {
            if resolvedTypeIsCrypt(name: name, remotesByName: remotesByName, depth: 0) {
                encrypted.insert(name)
            }
        }
        return encrypted
    }

    private static func resolvedTypeIsCrypt(
        name: String,
        remotesByName: [String: Remote],
        depth: Int
    ) -> Bool {
        guard depth < 4, let remote = remotesByName[name] else { return false }
        switch remote.type {
        case "crypt":
            return true
        case "alias":
            // underlyingTarget is "OtherRemote:subpath" or "OtherRemote:". Strip
            // the colon onwards to extract the next hop's name.
            guard let target = remote.underlyingTarget, !target.isEmpty else { return false }
            let nextName: String
            if let colon = target.firstIndex(of: ":") {
                nextName = String(target[target.startIndex..<colon])
            } else {
                nextName = target
            }
            guard !nextName.isEmpty else { return false }
            return resolvedTypeIsCrypt(name: nextName, remotesByName: remotesByName, depth: depth + 1)
        default:
            return false
        }
    }

    /// True when a sync's source or destination lives on an external volume.
    ///
    /// Two signals — either is enough:
    ///   (a) the editor stored a volume-root bookmark (preferred signal, set
    ///       when the user picked an external drive in the picker).
    ///   (b) the path literally starts with /Volumes/ — covers older syncs
    ///       created before the volume-bookmark machinery existed.
    ///
    /// Hoisted out of `compute` (where it was a local function) so
    /// `BackupWatchdog` can apply the same relaxed timing rule to the same
    /// syncs. Two features disagreeing about which backups are allowed to go
    /// quiet for a month would produce contradictory cards on one screen.
    /// Now lives on `ScheduledSync` — this file is not built into every target
    /// that needs the answer. Kept as a forwarding call so existing call sites
    /// and tests read unchanged.
    static func usesExternalVolume(_ sync: ScheduledSync) -> Bool {
        sync.usesExternalVolume
    }

    /// Fold `BackupWatchdog` alerts into recommendations.
    ///
    /// Only CRITICAL alerts become their own (non-snoozeable) recommendation —
    /// those are the ones that mean "this backup is not happening". Warning and
    /// info alerts are already visible in the banner's alert strip and, for the
    /// run-state kinds, in `.staleOrFailingSyncs`; promoting them here too
    /// would put the same sync on the screen three times. The one exception is
    /// `.flatline`, which nothing else in this file can detect (a sync that is
    /// running, on schedule, succeeding, and copying nothing looks perfect to
    /// every other rule here) — so it gets its own advisory, snoozeable card.
    ///
    /// `coveredSyncNames` reports which syncs got a precise card, so the
    /// generic stale list can skip them.
    private static func watchdogRecommendations(
        from alerts: [BackupAlert]
    ) -> (recs: [BackupHealthRecommendation],
          coveredSyncNames: Set<String>,
          promotedAlertIDs: Set<String>,
          alertIDsByRecommendation: [String: Set<String>]) {

        /// The alerts a kind contributes, not just their names — the CALLER
        /// needs the identities so the raw alert card can be suppressed for
        /// exactly the alerts that became a recommendation. Reported as: "there
        /// are 2 banners for a backup has never run which is too much lol."
        /// Every promoted kind had that problem, not only `neverRan`.
        func matching(_ kind: BackupAlert.Kind, criticalOnly: Bool = true) -> [BackupAlert] {
            alerts.filter { $0.kind == kind && (!criticalOnly || $0.severity == .critical) }
        }

        var recs: [BackupHealthRecommendation] = []
        var covered = Set<String>()
        var promoted = Set<String>()
        var byRec: [String: Set<String>] = [:]

        func add(_ list: [BackupAlert], _ make: ([String]) -> BackupHealthRecommendation) {
            guard !list.isEmpty else { return }
            let rec = make(list.compactMap(\.syncName))
            recs.append(rec)
            covered.formUnion(list.compactMap(\.syncName))
            promoted.formUnion(list.map(\.id))
            // Remember which alerts this card speaks for, so dismissing the
            // card can silence them. Without this the watchdog-backed cards
            // are non-snoozeable, which used to mean they simply HID their ✕ —
            // a banner with no way to close it.
            byRec[rec.id, default: []].formUnion(list.map(\.id))
        }

        add(matching(.neverRan), { .backupNeverRan(syncNames: $0) })
        add(matching(.repeatedFailure), { .backupRepeatedlyFailing(syncNames: $0) })
        add(matching(.guardAborted), { .backupBlockedBySafetyGuard(syncNames: $0) })
        add(matching(.missedSchedule), { .backupStoppedRunning(syncNames: $0) })
        add(matching(.verificationFailed), { .restoreTestFailed(syncNames: $0) })

        // Advisory, and deliberately NOT added to `covered`: a flatlining sync
        // is still running on schedule, so it isn't in the stale list anyway.
        // It IS promoted, though — the card exists, so the raw alert must not
        // also be drawn.
        let flatlined = matching(.flatline, criticalOnly: false)
        if !flatlined.isEmpty {
            let rec = BackupHealthRecommendation
                .backupTransferringNothing(syncNames: flatlined.compactMap(\.syncName))
            recs.append(rec)
            promoted.formUnion(flatlined.map(\.id))
            byRec[rec.id, default: []].formUnion(flatlined.map(\.id))
        }

        return (recs, covered, promoted, byRec)
    }

    /// Compute the current backup health from the cached scheduled syncs + remotes.
    /// Inputs are passed in so this is trivially unit-testable.
    ///
    /// `alerts` are `BackupWatchdog.shared.activeAlerts`. They're passed in
    /// rather than fetched because the watchdog needs catalog run history, and
    /// this function is contractually pure and synchronous. Defaulted to empty
    /// so pre-watchdog call sites behave exactly as they did.
    static func compute(
        syncs: [ScheduledSync],
        remotes: [Remote],
        alerts: [BackupAlert] = []
    ) -> BackupHealth {
        let enabledSyncs = syncs.filter { $0.isEnabled }
        let remotesByName: [String: Remote] = Dictionary(
            uniqueKeysWithValues: remotes.compactMap { r in r.name.map { ($0, r) } }
        )

        var recs: [BackupHealthRecommendation] = []

        // 1. No backup at all — pre-empts everything else. Pass the wizard's
        // completion state through so the CTA copy can soften from
        // "Start setup" to "Re-run setup" if the user has been here before.
        if enabledSyncs.isEmpty {
            let wasCompleted = BackupWizardStorage.lastCompletedAt != nil
            recs.append(.noBackupAtAll(wizardPreviouslyCompleted: wasCompleted))
            // When there's no backup, the rest of the checks would all be "true" in a
            // redundant way (no encryption, no coverage, no version history…). Suppress
            // them; the noBackupAtAll CTA will walk the user through the whole flow.
            return BackupHealth(allRecommendations: recs,
                                promotedAlertIDs: [],
                                alertIDsByRecommendation: [:])
        }

        // 1b. Watchdog conditions, folded in ahead of every piece of advice.
        //
        // Ordering is load-bearing: the sort below is stable within a severity
        // band, so appending these first puts "this backup is not running"
        // above "you should encrypt your destination". A user with both
        // problems should be reading about the first one.
        let watchdog = watchdogRecommendations(from: alerts)
        recs.append(contentsOf: watchdog.recs)

        // 2. Encryption. We treat a destination as encrypted if its remote is type
        // "crypt", OR it's an alias whose chain ultimately resolves to a crypt.
        // Resolution walks `underlyingTarget` (populated from rclone config/dump
        // — see Remote.swift) and caps at 4 hops to defend against malformed
        // config / cycles. Anything indeterminate is counted as NOT encrypted
        // so we never give the user false reassurance.
        let encryptedRemoteNames = resolveEncryptedRemoteNames(remotesByName: remotesByName)
        let usesEncryptedDestination = enabledSyncs.contains { sync in
            guard let destName = sync.destinationRemote else { return false }
            return encryptedRemoteNames.contains(destName)
        }
        if !usesEncryptedDestination {
            recs.append(.destinationNotEncrypted)
        }

        // 3. iCloud coverage.
        //
        // Two shapes count, and they are not the same thing:
        //   - UNIFIED: source is the ubiquity-container parent, `~/Library/
        //     Mobile Documents`. Covers iCloud Drive AND every app's iCloud
        //     documents from one grant. This is what new setups create.
        //   - NARROW: source is (or is inside) `com~apple~CloudDocs` — the
        //     folder Finder labels "iCloud Drive". Covers the user's own files
        //     and nothing an app put in iCloud.
        //
        // A legacy "(App Data)" companion is rooted at the parent TOO, but it
        // excludes CloudDocs. It must not count as iCloud Drive coverage: doing
        // so would silently suppress this recommendation for a user whose
        // actual documents are backed up nowhere. Hence the exclude check
        // rather than a path test alone.
        //
        // `contains` rather than an absolute-prefix match because a source can
        // legitimately be a deep subdir of the container.
        let localSourceSyncs = enabledSyncs.filter { $0.sourceRemote == nil }
        let unifiedICloudSyncs = localSourceSyncs.filter { sync in
            ICloudDriveBackupTemplate.isMobileDocumentsRooted(sync.sourcePath)
                && !ICloudDriveBackupTemplate.excludesCloudDocs(sync.filters)
        }
        let narrowICloudSyncs = localSourceSyncs.filter { sync in
            sync.sourcePath.contains("Mobile Documents/\(ICloudDriveBackupTemplate.cloudDocsContainerName)")
        }

        if unifiedICloudSyncs.isEmpty && narrowICloudSyncs.isEmpty {
            recs.append(.iCloudDriveNotCovered)
        } else if unifiedICloudSyncs.isEmpty {
            // 3b. iCloud is covered, but only by narrow jobs — so every app's
            // iCloud documents are still unprotected. Home backups skip
            // `Library/Mobile Documents/**` wholesale on purpose, so nothing
            // else picks them up; one real machine had 28.83 GB sitting there.
            //
            // The fix is a single grant on `Library/Mobile Documents`, which a
            // bookmark scoped to `com~apple~CloudDocs` does not provide — that
            // permission artifact is the entire reason this case exists.
            //
            // Suppressed the moment ANY unified sync exists (the branch above):
            // if the containers are backed up somewhere, there is nothing to ask
            // the user for, whatever this particular job's grant looks like.
            // Conservative by design — see the file header.
            //
            // Also suppressed per-destination when the legacy companion is
            // present at `<dest>/Apps`. That pair is the old two-job shape: not
            // what we'd build today, but complete. Nagging about a gap that
            // isn't there is how a banner gets trained away.
            let appDataRoots = Set(
                localSourceSyncs.compactMap { sync -> String? in
                    guard ICloudDriveBackupTemplate.isMobileDocumentsRooted(sync.sourcePath) else { return nil }
                    return "\(sync.destinationRemote ?? ""):\(sync.destinationPath)"
                }
            )
            // Container ROOT only, as this check has always done. A sync
            // pointed at a folder INSIDE iCloud Drive is someone backing up one
            // project directory; telling them their app data is missing from it
            // is noise, and noise is what teaches users to close the banner.
            let uncovered = narrowICloudSyncs.filter { sync in
                guard sync.sourcePath.hasSuffix(ICloudDriveBackupTemplate.cloudDocsContainerName) else {
                    return false
                }
                let expected = ICloudBackupMigration.appDataDestinationPath(
                    forPrimaryDestination: sync.destinationPath
                )
                return !appDataRoots.contains("\(sync.destinationRemote ?? ""):\(expected)")
            }
            if !uncovered.isEmpty {
                recs.append(.iCloudAppDataNeedsAccess(syncIds: uncovered.map(\.id)))
            }
        }

        // 4. Photos library coverage — explicit syncType.
        let photosCovered = enabledSyncs.contains { $0.syncType == .photosBackup }
        if !photosCovered {
            recs.append(.photosLibraryNotCovered)
        }

        // 5. Home folder coverage. macOS-only: iOS doesn't expose a user home directory,
        // and HomeBackupTemplate isn't available there.
        //
        // CRITICAL: in a sandboxed app, `FileManager.default.homeDirectoryForCurrentUser`
        // returns the CONTAINER path (e.g. `~/Library/Containers/<bundleId>/Data`),
        // NOT the real `/Users/<user>`. That's why string-equality against
        // `sync.sourcePath = "/Users/blaine"` always failed and the recommendation
        // appeared even when a home backup was clearly configured. We use
        // `getpwuid(getuid())->pw_dir` instead — it returns the real user record from
        // the system directory service and works inside the sandbox.
        #if os(macOS)
        if let realHome = Self.realUserHomeDirectory() {
            let homeNorm = realHome.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            // Identify enabled home-folder syncs (rather than just a boolean
            // "covered or not") so we can additionally surface the safety-
            // upgrade rec for older syncs that don't use the new flags.
            let homeSyncs = enabledSyncs.filter { sync in
                guard sync.sourceRemote == nil else { return false }
                let src = sync.sourcePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return src == homeNorm
            }
            if homeSyncs.isEmpty {
                recs.append(.homeFolderNotCovered)
            } else {
                // Have at least one home sync — flag the ones that pre-date the
                // safe-defaults work. `oneFileSystem == false` is the critical
                // signal (without it, the FPE-mount-eats-itself blowup can recur);
                // we also accept missing exclude-attr / link-mode-default as
                // weaker tells of an older sync.
                let stale = homeSyncs.filter { sync in
                    !sync.oneFileSystem
                        || sync.linksMode == .rcloneDefault
                        || !sync.honorExcludeFromBackupAttr
                }
                if !stale.isEmpty {
                    recs.append(.upgradeHomeBackupSafety(syncIds: stale.map(\.id)))
                }
            }
        }
        #endif

        // 6. 3-2-1 — at least two distinct destination remotes (or local destinations).
        // We treat "no destinationRemote" (purely local destination) as a single bucket
        // keyed by the destinationPath's first component, since two local destinations
        // under different volumes still count as different media.
        let destinations: Set<String> = Set(enabledSyncs.map { sync -> String in
            if let remote = sync.destinationRemote { return "remote:\(remote)" }
            // Local destinations: bucket by volume root to detect different drives.
            // /Volumes/Foo/x and /Volumes/Bar/x are two different "media"; both under
            // /Volumes/Foo are one.
            let path = sync.destinationPath
            if path.hasPrefix("/Volumes/") {
                let components = path.split(separator: "/", maxSplits: 3, omittingEmptySubsequences: true)
                if components.count >= 2 {
                    return "local:/Volumes/\(components[1])"
                }
            }
            return "local:internal"
        })
        if destinations.count < 2 {
            recs.append(.noOffsiteCopy)
        }

        // 7. Version history. At least one enabled sync should have backup-dir on
        // to keep prior versions. Photos Backup has its own model (no rclone backup-dir),
        // so it doesn't count toward this.
        let hasVersioning = enabledSyncs.contains { $0.backupDirEnabled && $0.syncType != .photosBackup }
        if !hasVersioning {
            recs.append(.noVersionHistory)
        }

        // 8. Stale or failing syncs.
        //
        // The threshold depends on what the sync TARGETS:
        //   - Internal-only (no external volumes involved) → 7 days.
        //   - External volumes (source or destination on /Volumes/ — USB SSD,
        //     CFExpress card, etc.) → 30 days. These require physical drive
        //     access, so even a healthy backup routine may go weeks between runs.
        //     Flagging them at 7 days produces noise; users tune out the banner.
        //
        // Manual / appIntent triggers don't count: they're explicitly not on a
        // schedule, so "hasn't run in N days" doesn't carry the same signal.
        let now = Date()
        let internalStaleCutoff = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let externalStaleCutoff = now.addingTimeInterval(-30 * 24 * 60 * 60)

        let staleSyncs: [String] = enabledSyncs.compactMap { sync in
            let hasScheduledTrigger = sync.triggers.contains { trigger in
                switch trigger {
                case .timeInterval, .volumeMount, .fileChange: return true
                case .manual, .appIntent: return false
                }
            }
            guard hasScheduledTrigger else { return nil }
            let cutoff = usesExternalVolume(sync) ? externalStaleCutoff : internalStaleCutoff
            // Never run successfully → stale (regardless of external/internal).
            if sync.lastRunStatus != .completed {
                if let lastRun = sync.lastRunDate, lastRun > cutoff {
                    // Tried recently but didn't complete — still worth flagging as
                    // failing, even on the relaxed external schedule.
                    return sync.name
                }
                return sync.name
            }
            // Last status was completed; just compare against the cutoff.
            if let lastRun = sync.lastRunDate, lastRun < cutoff {
                return sync.name
            }
            return nil
        }
        // Don't say the same thing twice at two severities: any sync the
        // watchdog is already reporting as never-run / stopped / failing is
        // described far more precisely there, so drop it from the generic
        // "hasn't run successfully" list rather than stacking two cards about
        // one sync.
        let remainingStale = staleSyncs.filter { !watchdog.coveredSyncNames.contains($0) }
        if !remainingStale.isEmpty {
            recs.append(.staleOrFailingSyncs(syncNames: remainingStale))
        }

        // Final sort: critical first, warning next, info last. Within the same severity
        // preserve the natural order above (the cases are already ordered by intuition).
        let severityOrder: [BackupHealthRecommendation.Severity: Int] = [
            .critical: 0, .warning: 1, .info: 2
        ]
        let stable = recs.enumerated().sorted { lhs, rhs in
            let ls = severityOrder[lhs.element.severity] ?? 99
            let rs = severityOrder[rhs.element.severity] ?? 99
            if ls != rs { return ls < rs }
            return lhs.offset < rhs.offset
        }.map(\.element)

        return BackupHealth(allRecommendations: stable,
                            promotedAlertIDs: watchdog.promotedAlertIDs,
                            alertIDsByRecommendation: watchdog.alertIDsByRecommendation)
    }
}

// MARK: - Dismissal / snooze

/// Snooze state for individual recommendations. Backed by UserDefaults so the
/// suppression persists across launches but expires after 14 days — the goal is
/// "don't nag me right now" without making the recommendation invisible forever.
enum BackupHealthSnooze {

    private static let storageKey = "BackupHealthSnoozedRecommendations"
    /// Snooze window: 14 days. After this, the recommendation reappears.
    /// Long enough that a single dismissal isn't annoying; short enough that the
    /// nudge comes back if the underlying problem is still real.
    private static let snoozeDuration: TimeInterval = 14 * 24 * 60 * 60

    /// Suppress this recommendation for the snooze window.
    static func snooze(_ recommendation: BackupHealthRecommendation) {
        var map = currentMap()
        map[recommendation.id] = Date().addingTimeInterval(snoozeDuration).timeIntervalSince1970
        save(map)
    }

    /// Re-show a previously snoozed recommendation immediately.
    static func unsnooze(_ recommendation: BackupHealthRecommendation) {
        var map = currentMap()
        map.removeValue(forKey: recommendation.id)
        save(map)
    }

    /// Set of recommendation IDs that are currently snoozed (not yet past their
    /// expiry timestamp). Auto-purges expired entries on read.
    static func activeSnoozedIDs() -> Set<String> {
        let map = currentMap()
        let now = Date().timeIntervalSince1970
        let active = map.filter { _, expiry in expiry > now }
        // Lazy GC — if we dropped any expired entries, persist the slimmer map.
        if active.count != map.count {
            save(active)
        }
        return Set(active.keys)
    }

    /// Wipe all snoozes (e.g. for a "Show me all recommendations" debug toggle).
    static func clearAll() {
        UserDefaults.standard.removeObject(forKey: storageKey)
    }

    // MARK: - Storage

    private static func currentMap() -> [String: TimeInterval] {
        guard let raw = UserDefaults.standard.dictionary(forKey: storageKey) as? [String: TimeInterval] else {
            return [:]
        }
        return raw
    }

    private static func save(_ map: [String: TimeInterval]) {
        UserDefaults.standard.set(map, forKey: storageKey)
    }
}
