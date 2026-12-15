//
//  ICloudBackupMigration.swift
//  Enter Space
//
//  Collapsing the "iCloud Drive" + "iCloud Drive (App Data)" pair into the one
//  sync it should always have been — and, far more often, declining to.
//
//  THE SPLIT WE'RE UNDOING
//  -----------------------
//  "iCloud Drive" in Finder is exactly one directory:
//  `~/Library/Mobile Documents/com~apple~CloudDocs`. Every app that keeps
//  documents in iCloud keeps them in a SIBLING ubiquity container beside it,
//  and a security-scoped bookmark to CloudDocs grants nothing on its siblings.
//  Home-folder backups skip `Library/Mobile Documents/**` wholesale (so they
//  don't materialize an offloaded tree), so app data had no coverage at all —
//  28.83 GB of it on one real machine.
//
//  The first fix was a SECOND sync per destination, rooted at the parent with
//  CloudDocs excluded, landing at `<dest>/Apps`. It worked. It also doubled the
//  sync list: this user has five destinations and therefore five extra rows
//  named "… (App Data)", for a split that exists only because of how macOS
//  hands out folder permissions. `ICloudDriveBackupTemplate` now sources the
//  parent directly, so new setups are one job. This file is about the ones that
//  already exist.
//
//  WHY MOST PAIRS CANNOT BE COLLAPSED IN PLACE
//  -------------------------------------------
//  A collapse means re-rooting a job's SOURCE, and a job's destination mirrors
//  its source. Take the real shapes on this machine:
//
//      primary    src …/Mobile Documents/com~apple~CloudDocs
//                 dst PCloud Syncs:iCloud Drive
//      companion  src …/Mobile Documents            (CloudDocs excluded)
//                 dst PCloud Syncs:iCloud Drive/Apps
//
//  So today the destination holds CloudDocs content at `<dest>/…` and each
//  container at `<dest>/Apps/<container>/…`. A unified job rooted at Mobile
//  Documents wants CloudDocs at `<dest>/com~apple~CloudDocs/…` and each
//  container at `<dest>/<container>/…`. Pick any destination D for the unified
//  job and both requirements can't hold at once:
//
//      D/com~apple~CloudDocs == <dest>          ⇒ D is <dest>'s parent
//      D/<container>         == <dest>/Apps/…   ⇒ D is <dest>/Apps
//
//  Those contradict. Every byte already at the destination is in the wrong
//  place under the new layout, and rclone would see that as: delete everything
//  here, upload everything again. Tens of GB, per destination, for a cosmetic
//  win. Pointing the unified job at `<dest>/Apps` instead keeps the app data
//  where it is but strands the whole CloudDocs tree at `<dest>` — never updated
//  again, and invisible to anything that looks at the sync list.
//
//  Both outcomes are worse than an extra row. So the rule is:
//
//      Collapse ONLY when the destination provably holds the unified shape —
//      because it holds NOTHING, or because it has been RESHAPED to hold it.
//
//  "Holds nothing" means never run at all — no `lastRunDate`, no
//  `lastRunStatus`. A failed or cancelled run may still have uploaded a partial
//  tree, so it counts as seeded. This is deliberately the strictest reading
//  available to a pure function; anything looser would be guessing about bytes
//  we can't see from here.
//
//  "Has been reshaped" is the second, later answer, and it is NOT something
//  this file can work out either: it is a fact about bytes at a remote.
//  `ICloudDestinationReshape` moves a seeded destination into the unified
//  geometry — CloudDocs content down into `<dest>/com~apple~CloudDocs`, each
//  container up out of `<dest>/Apps` — verifying every move and re-observing
//  the finished tree before it records anything. The set of destinations it has
//  confirmed arrives here as `reshapedDestinations`, exactly like
//  `mobileDocumentsBookmark`: one external fact, passed in, so the collapse
//  rules stay a pure function of their inputs. A destination in that set
//  satisfies both equations above with `D = <dest>`, so the contradiction is
//  gone and the collapse is once again free.
//
//  Nothing here reshapes anything, and nothing here is reached BY the reshape
//  except through this parameter. If the set is empty — which it is for every
//  user who has not deliberately run the reshape — this file behaves exactly as
//  it always did.
//
//  Everything else is left EXACTLY as it is and reported as a refusal with the
//  reason, so the user hears "these two rows are staying, and here's why"
//  instead of watching 30 GB re-upload.
//
//  PURE ON PURPOSE
//  ---------------
//  `plan` and `apply` are pure functions over `[ScheduledSync]`. No
//  UserDefaults, no BookmarkManager, no FileManager — the manager passes in the
//  one external fact this needs (whether a Mobile Documents grant exists) and
//  writes the result back. That's what makes the collapse rules testable
//  without an app, which matters more here than usual: the failure mode is
//  silent data loss at a destination nobody looks at until they need it.
//

import Foundation

enum ICloudBackupMigration {

    // MARK: - Plan

    /// Why a sync (or a pair) was left alone. Every case is a statement about
    /// what we could NOT prove safe, not a fault of the user's setup.
    enum RefusalReason: String, Hashable {
        /// One or both jobs have run, so the destination holds data laid out
        /// for the old two-job shape. See the file header for the geometry.
        case destinationAlreadySeeded
        /// Nothing in the configuration grants read access to
        /// `~/Library/Mobile Documents`, so a unified job couldn't read its own
        /// source. Re-rooting would produce a sync that fails every run.
        case noMobileDocumentsGrant
        /// An app-data job exists for this destination but isn't where we put
        /// it (`<dest>/Apps`) — the user moved it, or it predates the shape we
        /// generate. We don't know what its destination tree looks like.
        case unexpectedCompanionShape
        /// More than one app-data job claims the same primary. Merging one and
        /// leaving the other would orphan a destination tree.
        case multipleCompanions
        /// An "(App Data)" job whose iCloud Drive partner is gone. It's already
        /// rooted at Mobile Documents and it's the only thing covering those
        /// containers, so it stays untouched.
        case appDataSyncHasNoPartner
        /// The source is a folder INSIDE `com~apple~CloudDocs`, not the
        /// container itself. We can't derive the parent by dropping one path
        /// component, and re-rooting would widen the backup far beyond what the
        /// user asked for.
        case sourceIsNotAContainerRoot
    }

    /// A pair we can merge for free: the primary survives, re-rooted at Mobile
    /// Documents, and the companion is removed.
    struct Collapse: Equatable {
        /// The iCloud Drive job that becomes the unified job. Keeps its id,
        /// name, triggers, retention and destination — the user's settings.
        let survivingSyncID: UUID
        /// The "(App Data)" job that goes away.
        let retiredSyncID: UUID
        /// `~/Library/Mobile Documents`, taken from the companion (which was
        /// already rooted there) rather than re-derived.
        let newSourcePath: String
        /// The companion's bookmark — the one that actually reaches the parent.
        /// The primary's CloudDocs-scoped bookmark grants nothing on siblings,
        /// so carrying it forward would produce a job that can't read itself.
        let newSourceBookmark: Data?
        /// For logs: "PCloud Syncs:iCloud Drive".
        let destinationDescription: String
    }

    /// A lone iCloud Drive job with no companion, widened to cover app data.
    struct Upgrade: Equatable {
        let syncID: UUID
        let newSourcePath: String
        let newSourceBookmark: Data?
        let destinationDescription: String
    }

    /// A sync (or pair) we deliberately did not touch.
    struct Refusal: Equatable {
        let syncIDs: [UUID]
        let syncNames: [String]
        let reason: RefusalReason

        /// One sentence, written for a human reading a log or a support reply.
        var explanation: String {
            let names = syncNames.map { "\u{2018}\($0)\u{2019}" }.joined(separator: " + ")
            switch reason {
            case .destinationAlreadySeeded:
                return "\(names): left as-is. The destination already holds a backup laid out for the two-job shape; merging would move every file there, which means re-uploading all of it. Two rows is cheaper than that."
            case .noMobileDocumentsGrant:
                return "\(names): left as-is. Nothing here can read ~/Library/Mobile Documents, so a merged job would fail every run. Grant access to that folder and this can be revisited."
            case .unexpectedCompanionShape:
                return "\(names): left as-is. The app-data job doesn't sit at <destination>/Apps, so we can't tell what its destination tree looks like."
            case .multipleCompanions:
                return "\(names): left as-is. More than one app-data job targets this destination; merging one would strand the other's files."
            case .appDataSyncHasNoPartner:
                return "\(names): left as-is. It has no iCloud Drive partner to merge into, and it's the only thing backing up those app containers."
            case .sourceIsNotAContainerRoot:
                return "\(names): left as-is. Its source is a folder inside iCloud Drive rather than iCloud Drive itself, so widening it would back up far more than was asked for."
            }
        }
    }

    /// The whole decision, computed and inspectable before anything is written.
    struct Plan: Equatable {
        var collapses: [Collapse] = []
        var upgrades: [Upgrade] = []
        var refusals: [Refusal] = []

        /// True when applying this plan would change nothing. Refusals are NOT
        /// mutations — a plan of pure refusals is empty, and the manager can
        /// skip the save entirely.
        var isEmpty: Bool { collapses.isEmpty && upgrades.isEmpty }

        /// Log line. Deliberately reports refusals too: a migration that
        /// quietly did nothing is indistinguishable from one that crashed.
        var summary: String {
            var parts: [String] = []
            if !collapses.isEmpty { parts.append("\(collapses.count) pair(s) merged") }
            if !upgrades.isEmpty { parts.append("\(upgrades.count) sync(s) widened") }
            if !refusals.isEmpty { parts.append("\(refusals.count) left alone") }
            return parts.isEmpty ? "nothing to do" : parts.joined(separator: ", ")
        }
    }

    // MARK: - Planning

    /// Decide what to do with the current sync list. Pure.
    ///
    /// - Parameters:
    ///   - syncs: the full list, in order. Disabled syncs are considered too —
    ///     a disabled job still owns a destination tree.
    ///   - mobileDocumentsBookmark: a bookmark that reaches
    ///     `~/Library/Mobile Documents`, if one exists (the manager reads the
    ///     home-folder bookmark). Used only when a lone sync has no companion
    ///     to inherit one from.
    ///   - reshapedDestinations: `"remote:path"` keys of destinations
    ///     `ICloudDestinationReshape` has moved into the unified geometry AND
    ///     verified. A seeded pair whose destination is in this set is
    ///     collapsible: the tree already looks the way the merged job expects,
    ///     so the merge moves no bytes. Empty by default — the reshape is
    ///     opt-in, so every other caller gets the original behaviour.
    ///     Applies ONLY to pairs, never to the lone-sync `Upgrade` path: a
    ///     lone sync has no `Apps` folder for the reshape to have promoted, so
    ///     a reshaped destination cannot exist for one.
    static func plan(
        for syncs: [ScheduledSync],
        mobileDocumentsBookmark: Data? = nil,
        reshapedDestinations: Set<String> = []
    ) -> Plan {
        var plan = Plan()

        let localSyncs = syncs.filter { $0.sourceRemote == nil }
        // Rooted at the narrow Finder folder — the jobs we'd like to widen.
        let narrowSyncs = localSyncs.filter {
            ICloudDriveBackupTemplate.isCloudDocsRooted($0.sourcePath)
        }
        // Rooted at the parent WITH CloudDocs carved out — the "(App Data)" jobs.
        let companions = localSyncs.filter {
            ICloudDriveBackupTemplate.isMobileDocumentsRooted($0.sourcePath)
                && ICloudDriveBackupTemplate.excludesCloudDocs($0.filters)
        }

        // Anything rooted at the parent WITHOUT the CloudDocs exclude is already
        // a unified job. Nothing to do, nothing to say.

        var matchedCompanionIDs = Set<UUID>()

        for primary in narrowSyncs {
            let expectedAppsPath = appDataDestinationPath(forPrimaryDestination: primary.destinationPath)
            let sameRemote = companions.filter { $0.destinationRemote == primary.destinationRemote }
            let exact = sameRemote.filter {
                normalizedPath($0.destinationPath) == normalizedPath(expectedAppsPath)
            }

            if exact.count > 1 {
                matchedCompanionIDs.formUnion(exact.map(\.id))
                plan.refusals.append(Refusal(
                    syncIDs: [primary.id] + exact.map(\.id),
                    syncNames: [primary.name] + exact.map(\.name),
                    reason: .multipleCompanions
                ))
                continue
            }

            if let companion = exact.first {
                matchedCompanionIDs.insert(companion.id)
                let names = [primary.name, companion.name]
                let ids = [primary.id, companion.id]

                // Either proof will do, and they are the only two there are:
                // the destination holds nothing, or it holds the unified shape
                // because the reshape put it there and checked.
                let isReshaped = reshapedDestinations.contains(destinationKey(for: primary))
                guard isReshaped || (hasNeverRun(primary) && hasNeverRun(companion)) else {
                    plan.refusals.append(Refusal(
                        syncIDs: ids, syncNames: names, reason: .destinationAlreadySeeded
                    ))
                    continue
                }
                guard let bookmark = companion.sourceBookmarkData ?? mobileDocumentsBookmark else {
                    plan.refusals.append(Refusal(
                        syncIDs: ids, syncNames: names, reason: .noMobileDocumentsGrant
                    ))
                    continue
                }
                plan.collapses.append(Collapse(
                    survivingSyncID: primary.id,
                    retiredSyncID: companion.id,
                    newSourcePath: companion.sourcePath,
                    newSourceBookmark: bookmark,
                    destinationDescription: describeDestination(primary)
                ))
                continue
            }

            // A companion on this remote that ISN'T where we put them. We have no
            // idea what its destination tree contains, so we touch neither job.
            if let odd = sameRemote.first {
                matchedCompanionIDs.insert(odd.id)
                plan.refusals.append(Refusal(
                    syncIDs: [primary.id, odd.id],
                    syncNames: [primary.name, odd.name],
                    reason: .unexpectedCompanionShape
                ))
                continue
            }

            // Lone iCloud Drive job. Widening it is the same re-rooting, subject
            // to the same "is the destination empty" proof.
            guard isContainerRoot(primary.sourcePath) else {
                plan.refusals.append(Refusal(
                    syncIDs: [primary.id], syncNames: [primary.name],
                    reason: .sourceIsNotAContainerRoot
                ))
                continue
            }
            guard hasNeverRun(primary) else {
                plan.refusals.append(Refusal(
                    syncIDs: [primary.id], syncNames: [primary.name],
                    reason: .destinationAlreadySeeded
                ))
                continue
            }
            guard let bookmark = mobileDocumentsBookmark else {
                plan.refusals.append(Refusal(
                    syncIDs: [primary.id], syncNames: [primary.name],
                    reason: .noMobileDocumentsGrant
                ))
                continue
            }
            plan.upgrades.append(Upgrade(
                syncID: primary.id,
                newSourcePath: parentOfContainer(primary.sourcePath),
                newSourceBookmark: bookmark,
                destinationDescription: describeDestination(primary)
            ))
        }

        // Companions whose primary is gone. They're already rooted at the parent
        // and they are the only coverage those containers have — leave them.
        for orphan in companions where !matchedCompanionIDs.contains(orphan.id) {
            plan.refusals.append(Refusal(
                syncIDs: [orphan.id], syncNames: [orphan.name],
                reason: .appDataSyncHasNoPartner
            ))
        }

        return plan
    }

    // MARK: - Applying

    /// Apply a plan to a sync list. Pure; returns a new array.
    ///
    /// Idempotent by construction rather than by bookkeeping: a collapsed sync
    /// is rooted at Mobile Documents with no CloudDocs exclude, which matches
    /// neither `narrowSyncs` nor `companions` in `plan`. Re-planning the result
    /// yields an empty plan, so a second run — from a different code path, a
    /// restored backup, whatever — changes nothing.
    static func apply(_ plan: Plan, to syncs: [ScheduledSync]) -> [ScheduledSync] {
        guard !plan.isEmpty else { return syncs }
        var result = syncs

        for collapse in plan.collapses {
            guard let index = result.firstIndex(where: { $0.id == collapse.survivingSyncID }) else { continue }
            result[index] = unified(
                result[index],
                sourcePath: collapse.newSourcePath,
                bookmark: collapse.newSourceBookmark
            )
        }
        for upgrade in plan.upgrades {
            guard let index = result.firstIndex(where: { $0.id == upgrade.syncID }) else { continue }
            result[index] = unified(
                result[index],
                sourcePath: upgrade.newSourcePath,
                bookmark: upgrade.newSourceBookmark
            )
        }

        // Removal LAST, and only for pairs we actually rewrote. If the surviving
        // sync vanished between planning and applying, its companion stays —
        // deleting the only job covering a destination tree is the one mistake
        // this file exists to avoid.
        let rewritten = Set(result.filter {
            ICloudDriveBackupTemplate.isMobileDocumentsRooted($0.sourcePath)
        }.map(\.id))
        let retirable = Set(plan.collapses
            .filter { rewritten.contains($0.survivingSyncID) }
            .map(\.retiredSyncID))
        result.removeAll { retirable.contains($0.id) }

        return result
    }

    /// Re-root one sync at the ubiquity-container parent.
    ///
    /// Everything the user configured is preserved — name, triggers, retention,
    /// destination, their own filters. Only three things move: the source path,
    /// the bookmark that reaches it, and the CloudDocs exclude (which is a
    /// statement about a job that no longer exists).
    private static func unified(
        _ sync: ScheduledSync,
        sourcePath: String,
        bookmark: Data?
    ) -> ScheduledSync {
        var updated = sync
        updated.sourcePath = sourcePath
        updated.sourceBookmarkData = bookmark
        updated.filters.removeAll {
            $0.type == .exclude && $0.pattern == ICloudDriveBackupTemplate.cloudDocsExcludePattern
        }
        // Every iCloud source needs this: reading an offloaded file materializes
        // it, so a run without the post-pass leaves the whole container on a
        // laptop that only has iCloud because it lacks the space.
        updated.evictMaterializedICloudFiles = true
        return updated
    }

    // MARK: - Helpers

    /// `<dest>` → `<dest>/Apps`, matching
    /// `ICloudDriveBackupTemplate.makeAppContainersSync`. A destination at the
    /// remote root must not become "/Apps": rclone paths are root-relative and
    /// a leading slash is a different path.
    static func appDataDestinationPath(forPrimaryDestination destinationPath: String) -> String {
        let trimmed = destinationPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? "Apps" : "\(trimmed)/Apps"
    }

    /// No run of any kind, ever. Not "no SUCCESSFUL run" — a failed or cancelled
    /// run can still have uploaded a partial tree, and a partial tree is exactly
    /// as expensive to reshape as a complete one.
    private static func hasNeverRun(_ sync: ScheduledSync) -> Bool {
        sync.lastRunDate == nil && sync.lastRunStatus == nil
    }

    /// True when the source is the container itself rather than a folder inside
    /// it, so the parent is one path component up.
    private static func isContainerRoot(_ path: String) -> Bool {
        normalizedPath(path).hasSuffix("/\(ICloudDriveBackupTemplate.cloudDocsContainerName)")
    }

    private static func parentOfContainer(_ path: String) -> String {
        URL(fileURLWithPath: path).deletingLastPathComponent().path
    }

    private static func normalizedPath(_ path: String) -> String {
        path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// `"PCloud Syncs:iCloud Drive"` — the identity of a DESTINATION rather
    /// than of a sync. Must match `ICloudDestinationReshape.destinationKey`
    /// exactly; the reshape's confirmations are filed under it and a
    /// disagreement here reads as "never reshaped", which is at least the safe
    /// direction to be wrong in.
    static func destinationKey(for sync: ScheduledSync) -> String {
        "\(sync.destinationRemote ?? "local"):\(normalizedPath(sync.destinationPath))"
    }

    private static func describeDestination(_ sync: ScheduledSync) -> String {
        "\(sync.destinationRemote ?? "local"):\(sync.destinationPath)"
    }
}
