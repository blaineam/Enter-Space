//
//  ICloudBackupMigrationTests.swift
//  EnterSpaceTests
//
//  Collapsing the "iCloud Drive" + "… (App Data)" pairs into one sync each.
//
//  The fixtures here are the shapes on the machine that motivated the change —
//  five destinations, each with a narrow `com~apple~CloudDocs` job at `<dest>`
//  and an app-data job at `<dest>/Apps`:
//
//      PCloud Syncs:iCloud Drive          + PCloud Syncs:iCloud Drive/Apps
//      Fortified:Backup/iCloud Drive      + Fortified:Backup/iCloud Drive/Apps
//      Stronghold / Ark / Arc, likewise.
//
//  What these tests are really guarding is a refusal. A destination that has
//  already been written to holds CloudDocs content at `<dest>/…` and containers
//  at `<dest>/Apps/…`; the unified shape wants them at
//  `<dest>/com~apple~CloudDocs/…` and `<dest>/<container>/…`. No single
//  destination satisfies both, so merging a seeded pair means deleting and
//  re-uploading every byte at that destination, or stranding one of the two
//  trees. Tens of GB, five times over, to remove five rows from a list. The
//  migration must decline — and it must keep declining every time it's asked.
//

import XCTest
@testable import EnterSpace

final class ICloudBackupMigrationTests: XCTestCase {

    private let home = URL(fileURLWithPath: "/Users/blaine")
    private let homeBookmark = Data("mobile-documents-bookmark".utf8)
    private let cloudDocsBookmark = Data("clouddocs-bookmark".utf8)

    private var cloudDocsURL: URL {
        home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
    }
    private var mobileDocumentsURL: URL {
        ICloudDriveBackupTemplate.mobileDocumentsURL(homeURL: home)
    }

    // MARK: - Fixtures

    /// The narrow "iCloud Drive — <remote>" job, exactly as the old template
    /// produced it.
    private func primary(
        remote: String,
        destination: String,
        hasRun: Bool
    ) -> ScheduledSync {
        var sync = ICloudDriveBackupTemplate.make(
            sourceICloudURL: cloudDocsURL,
            sourceBookmarkData: cloudDocsBookmark,
            destinationRemote: remote,
            destinationPath: destination
        )
        if hasRun {
            sync.lastRunDate = Date(timeIntervalSince1970: 1_750_000_000)
            sync.lastRunStatus = .completed
        }
        return sync
    }

    /// Its "(App Data)" companion: rooted at the parent, CloudDocs excluded,
    /// landing at `<dest>/Apps`, carrying the HOME bookmark (the only one that
    /// reaches the parent).
    private func companion(
        to parent: ScheduledSync,
        hasRun: Bool,
        bookmark: Data? = nil
    ) -> ScheduledSync {
        var sync = ICloudDriveBackupTemplate.makeAppContainersSync(
            mobileDocumentsURL: mobileDocumentsURL,
            sourceBookmarkData: bookmark ?? homeBookmark,
            destinationRemote: parent.destinationRemote,
            destinationPath: parent.destinationPath
        )
        sync.name = ScheduledSyncManager.appDataCompanionName(forParent: parent.name)
        if hasRun {
            sync.lastRunDate = Date(timeIntervalSince1970: 1_750_000_100)
            sync.lastRunStatus = .completed
        }
        return sync
    }

    /// What every new setup creates: one job at the parent, no exclude.
    private func unifiedSync(remote: String, destination: String) -> ScheduledSync {
        ICloudDriveBackupTemplate.makeUnified(
            mobileDocumentsURL: mobileDocumentsURL,
            sourceBookmarkData: homeBookmark,
            destinationRemote: remote,
            destinationPath: destination
        )
    }

    /// The real five, all of them long since seeded.
    private func realWorldPairs() -> [ScheduledSync] {
        let shapes: [(String, String)] = [
            ("PCloud Syncs", "iCloud Drive"),
            ("Fortified", "Backup/iCloud Drive"),
            ("Stronghold", "Backup/iCloud Drive"),
            ("Ark", "Backup/iCloud Drive"),
            ("Arc", "Backup/iCloud Drive"),
        ]
        return shapes.flatMap { remote, destination -> [ScheduledSync] in
            let parent = primary(remote: remote, destination: destination, hasRun: true)
            return [parent, companion(to: parent, hasRun: true)]
        }
    }

    // MARK: - A pair that CAN collapse

    func testUnseededPairCollapsesIntoOneSync() {
        let parent = primary(remote: "Fortified", destination: "Backup/iCloud Drive", hasRun: false)
        let child = companion(to: parent, hasRun: false)

        let plan = ICloudBackupMigration.plan(for: [parent, child])
        XCTAssertEqual(plan.collapses.count, 1)
        XCTAssertTrue(plan.refusals.isEmpty, "Nothing to refuse: \(plan.refusals.map(\.explanation))")

        let result = ICloudBackupMigration.apply(plan, to: [parent, child])
        XCTAssertEqual(result.count, 1, "The pair must become ONE sync")

        let merged = result.first
        XCTAssertNotNil(merged)
        XCTAssertEqual(merged?.id, parent.id, "The user's own job survives — id, name, schedule and all")
        XCTAssertEqual(merged?.name, parent.name)
        XCTAssertEqual(merged?.sourcePath, "/Users/blaine/Library/Mobile Documents")
        XCTAssertEqual(merged?.destinationRemote, "Fortified")
        XCTAssertEqual(merged?.destinationPath, "Backup/iCloud Drive",
                       "The destination must not move — that's the whole point")
    }

    /// The merged job must carry the bookmark that actually reaches the parent.
    /// The primary's own bookmark is scoped to `com~apple~CloudDocs`, which
    /// grants nothing on its siblings — keeping it would produce a job that
    /// can't read its own source.
    func testCollapsedSyncInheritsTheParentReachingBookmark() {
        let parent = primary(remote: "Ark", destination: "Backup/iCloud Drive", hasRun: false)
        let child = companion(to: parent, hasRun: false)
        let plan = ICloudBackupMigration.plan(for: [parent, child])
        let merged = ICloudBackupMigration.apply(plan, to: [parent, child]).first

        XCTAssertEqual(merged?.sourceBookmarkData, homeBookmark)
        XCTAssertNotEqual(merged?.sourceBookmarkData, cloudDocsBookmark)
    }

    /// The CloudDocs exclude was a statement about a job that no longer exists.
    /// Leaving it on would produce a "unified" sync that covers everything
    /// EXCEPT iCloud Drive — the exact inverse of what was asked for.
    func testCollapsedSyncNoLongerExcludesCloudDocs() {
        let parent = primary(remote: "Arc", destination: "Backup/iCloud Drive", hasRun: false)
        let child = companion(to: parent, hasRun: false)
        let plan = ICloudBackupMigration.plan(for: [parent, child])
        let merged = ICloudBackupMigration.apply(plan, to: [parent, child]).first

        XCTAssertNotNil(merged)
        XCTAssertFalse(ICloudDriveBackupTemplate.excludesCloudDocs(merged?.filters ?? []))
        XCTAssertTrue(merged?.evictMaterializedICloudFiles ?? false,
                      "Every iCloud source must self-evict, or a run materializes the whole tree")
    }

    /// A pair whose bookmark can't reach the parent is left alone: re-rooting
    /// it would produce a sync that fails every run.
    func testUnseededPairWithNoParentGrantIsRefused() {
        let parent = primary(remote: "Stronghold", destination: "Backup/iCloud Drive", hasRun: false)
        var child = companion(to: parent, hasRun: false)
        child.sourceBookmarkData = nil

        let plan = ICloudBackupMigration.plan(for: [parent, child], mobileDocumentsBookmark: nil)
        XCTAssertTrue(plan.collapses.isEmpty)
        XCTAssertEqual(plan.refusals.map(\.reason), [.noMobileDocumentsGrant])

        // …and once the user grants it, the same pair merges.
        let granted = ICloudBackupMigration.plan(for: [parent, child], mobileDocumentsBookmark: homeBookmark)
        XCTAssertEqual(granted.collapses.count, 1)
    }

    // MARK: - A pair that CANNOT collapse

    /// The headline case. Both jobs have run, so `<dest>` holds CloudDocs
    /// content and `<dest>/Apps` holds the containers. Merging means moving
    /// every one of those files.
    func testSeededPairIsLeftExactlyAsItWas() {
        let parent = primary(remote: "PCloud Syncs", destination: "iCloud Drive", hasRun: true)
        let child = companion(to: parent, hasRun: true)
        let before = [parent, child]

        let plan = ICloudBackupMigration.plan(for: before)
        XCTAssertTrue(plan.isEmpty, "A seeded pair must never be rewritten")
        XCTAssertEqual(plan.refusals.map(\.reason), [.destinationAlreadySeeded])
        XCTAssertTrue(plan.refusals[0].explanation.contains("re-uploading"),
                      "The refusal has to say WHY, or it reads as a bug: \(plan.refusals[0].explanation)")

        let after = ICloudBackupMigration.apply(plan, to: before)
        XCTAssertEqual(after.map(\.id), before.map(\.id))
        XCTAssertEqual(after.map(\.sourcePath), before.map(\.sourcePath))
        XCTAssertEqual(after.map(\.destinationPath), before.map(\.destinationPath))
    }

    /// A single failed run is enough. rclone uploads as it walks, so a run that
    /// ended badly can still have put a partial tree at the destination — and a
    /// partial tree costs exactly as much to reshape as a complete one.
    func testAPairWhoseOnlyRunFailedStillCountsAsSeeded() {
        var parent = primary(remote: "Ark", destination: "Backup/iCloud Drive", hasRun: false)
        parent.lastRunDate = Date(timeIntervalSince1970: 1_750_000_000)
        parent.lastRunStatus = .failed
        let child = companion(to: parent, hasRun: false)

        let plan = ICloudBackupMigration.plan(for: [parent, child])
        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(plan.refusals.map(\.reason), [.destinationAlreadySeeded])
    }

    /// An app-data job somewhere other than `<dest>/Apps` — the user moved it,
    /// or it predates the shape we generate. We don't know what its destination
    /// tree looks like, so we touch neither job.
    func testCompanionAtAnUnexpectedDestinationIsLeftAlone() {
        let parent = primary(remote: "Fortified", destination: "Backup/iCloud Drive", hasRun: false)
        var child = companion(to: parent, hasRun: false)
        child.destinationPath = "Backup/App Containers"

        let plan = ICloudBackupMigration.plan(for: [parent, child])
        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(plan.refusals.map(\.reason), [.unexpectedCompanionShape])
    }

    /// Two app-data jobs on one destination: merging one would strand the
    /// other's files.
    func testMultipleCompanionsAreLeftAlone() {
        let parent = primary(remote: "Arc", destination: "Backup/iCloud Drive", hasRun: false)
        let first = companion(to: parent, hasRun: false)
        let second = companion(to: parent, hasRun: false)

        let plan = ICloudBackupMigration.plan(for: [parent, first, second])
        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(plan.refusals.map(\.reason), [.multipleCompanions])
    }

    /// The five real pairs on the machine that prompted this work. All seeded,
    /// so all ten rows survive — this is the migration doing its job, not
    /// failing to.
    func testTheFiveRealPairsAreAllLeftAlone() {
        let before = realWorldPairs()
        XCTAssertEqual(before.count, 10)

        let plan = ICloudBackupMigration.plan(for: before, mobileDocumentsBookmark: homeBookmark)
        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(plan.refusals.count, 5, "One explanation per pair, not per sync")
        XCTAssertTrue(plan.refusals.allSatisfy { $0.reason == .destinationAlreadySeeded })

        let after = ICloudBackupMigration.apply(plan, to: before)
        XCTAssertEqual(after.count, 10)
        XCTAssertEqual(after.map(\.id), before.map(\.id))
    }

    // MARK: - Idempotence

    func testRunningTwiceChangesNothingTheSecondTime() {
        let parent = primary(remote: "Fortified", destination: "Backup/iCloud Drive", hasRun: false)
        let child = companion(to: parent, hasRun: false)

        let firstPlan = ICloudBackupMigration.plan(for: [parent, child], mobileDocumentsBookmark: homeBookmark)
        let once = ICloudBackupMigration.apply(firstPlan, to: [parent, child])

        let secondPlan = ICloudBackupMigration.plan(for: once, mobileDocumentsBookmark: homeBookmark)
        XCTAssertTrue(secondPlan.isEmpty, "Second pass must find nothing to do")
        XCTAssertTrue(secondPlan.refusals.isEmpty, "…and nothing to complain about either")

        let twice = ICloudBackupMigration.apply(secondPlan, to: once)
        XCTAssertEqual(twice.count, once.count)
        XCTAssertEqual(twice.map(\.id), once.map(\.id))
        XCTAssertEqual(twice.map(\.sourcePath), once.map(\.sourcePath))
        XCTAssertEqual(twice.first?.filters.count, once.first?.filters.count)
    }

    /// A config that was already unified — by a previous run, or because the
    /// user set it up after the change — is invisible to the planner.
    func testAlreadyUnifiedConfigIsUntouchedAndUnremarked() {
        let syncs = [unifiedSync(remote: "Stronghold", destination: "Backup/iCloud")]
        let plan = ICloudBackupMigration.plan(for: syncs, mobileDocumentsBookmark: homeBookmark)

        XCTAssertTrue(plan.isEmpty)
        XCTAssertTrue(plan.refusals.isEmpty)
        XCTAssertEqual(ICloudBackupMigration.apply(plan, to: syncs).count, 1)
    }

    // MARK: - Lone syncs

    /// A lone iCloud Drive job that has never run can be widened for free:
    /// there is nothing at the destination to reshape.
    func testLoneUnseededICloudSyncIsWidenedToCoverAppData() {
        let lone = primary(remote: "Stronghold", destination: "Backup/iCloud Drive", hasRun: false)

        let plan = ICloudBackupMigration.plan(for: [lone], mobileDocumentsBookmark: homeBookmark)
        XCTAssertEqual(plan.upgrades.count, 1)
        XCTAssertTrue(plan.collapses.isEmpty)

        let after = ICloudBackupMigration.apply(plan, to: [lone])
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?.sourcePath, "/Users/blaine/Library/Mobile Documents")
        XCTAssertEqual(after.first?.destinationPath, "Backup/iCloud Drive")
        XCTAssertEqual(after.first?.sourceBookmarkData, homeBookmark)
    }

    /// The same lone job, once it has run, is not widened — same geometry
    /// problem as a seeded pair, minus the companion.
    func testLoneSeededICloudSyncIsLeftAlone() {
        let lone = primary(remote: "Stronghold", destination: "Backup/iCloud Drive", hasRun: true)

        let plan = ICloudBackupMigration.plan(for: [lone], mobileDocumentsBookmark: homeBookmark)
        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(plan.refusals.map(\.reason), [.destinationAlreadySeeded])
        XCTAssertEqual(ICloudBackupMigration.apply(plan, to: [lone]).first?.sourcePath, lone.sourcePath)
    }

    /// Without a grant on the parent there is nothing to widen TO.
    func testLoneUnseededICloudSyncWithoutGrantIsRefused() {
        let lone = primary(remote: "Stronghold", destination: "Backup/iCloud Drive", hasRun: false)

        let plan = ICloudBackupMigration.plan(for: [lone], mobileDocumentsBookmark: nil)
        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(plan.refusals.map(\.reason), [.noMobileDocumentsGrant])
    }

    /// A job pointed at a folder INSIDE iCloud Drive is not an iCloud Drive
    /// backup we can widen — dropping one path component would silently
    /// enlarge the backup from one folder to everything in iCloud.
    func testSyncRootedInsideCloudDocsIsNeverWidened() {
        var deep = primary(remote: "Arc", destination: "Backup/Projects", hasRun: false)
        deep.sourcePath = "/Users/blaine/Library/Mobile Documents/com~apple~CloudDocs/Projects"

        let plan = ICloudBackupMigration.plan(for: [deep], mobileDocumentsBookmark: homeBookmark)
        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(plan.refusals.map(\.reason), [.sourceIsNotAContainerRoot])
    }

    /// An "(App Data)" job whose partner was deleted stays exactly where it is:
    /// it's the only thing covering those containers, and its destination tree
    /// belongs to nothing else.
    func testLoneAppDataSyncWithNoPartnerIsLeftAlone() {
        let ghostParent = primary(remote: "PCloud Syncs", destination: "iCloud Drive", hasRun: true)
        let orphan = companion(to: ghostParent, hasRun: true)

        let plan = ICloudBackupMigration.plan(for: [orphan], mobileDocumentsBookmark: homeBookmark)
        XCTAssertTrue(plan.isEmpty)
        XCTAssertEqual(plan.refusals.map(\.reason), [.appDataSyncHasNoPartner])

        let after = ICloudBackupMigration.apply(plan, to: [orphan])
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?.destinationPath, "iCloud Drive/Apps")
        XCTAssertTrue(ICloudDriveBackupTemplate.excludesCloudDocs(after.first?.filters ?? []),
                      "Left alone means left alone — including its filters")
    }

    // MARK: - Destination arithmetic

    /// Must agree with `makeAppContainersSync`, or the planner won't recognise
    /// the companions it's supposed to merge.
    func testAppDataDestinationMatchesWhatTheTemplateProduces() {
        XCTAssertEqual(
            ICloudBackupMigration.appDataDestinationPath(forPrimaryDestination: "Backup/iCloud Drive"),
            "Backup/iCloud Drive/Apps"
        )
        XCTAssertEqual(
            ICloudBackupMigration.appDataDestinationPath(forPrimaryDestination: "iCloud Drive"),
            "iCloud Drive/Apps"
        )
        // A destination at the remote root must not become "/Apps" — rclone
        // paths are root-relative and a leading slash is a different path.
        XCTAssertEqual(ICloudBackupMigration.appDataDestinationPath(forPrimaryDestination: ""), "Apps")
        XCTAssertEqual(ICloudBackupMigration.appDataDestinationPath(forPrimaryDestination: "/"), "Apps")

        let rootPair = ICloudDriveBackupTemplate.makeAppContainersSync(
            mobileDocumentsURL: mobileDocumentsURL,
            sourceBookmarkData: homeBookmark,
            destinationRemote: "Ark",
            destinationPath: ""
        )
        XCTAssertEqual(
            rootPair.destinationPath,
            ICloudBackupMigration.appDataDestinationPath(forPrimaryDestination: "")
        )
    }

    /// Two destinations, one of them seeded: the free one merges, the seeded
    /// one doesn't, and neither decision leaks into the other.
    func testMixedConfigurationMergesOnlyTheSafePair() {
        let seededParent = primary(remote: "PCloud Syncs", destination: "iCloud Drive", hasRun: true)
        let seededChild = companion(to: seededParent, hasRun: true)
        let freshParent = primary(remote: "Fortified", destination: "Backup/iCloud Drive", hasRun: false)
        let freshChild = companion(to: freshParent, hasRun: false)
        let before = [seededParent, seededChild, freshParent, freshChild]

        let plan = ICloudBackupMigration.plan(for: before, mobileDocumentsBookmark: homeBookmark)
        XCTAssertEqual(plan.collapses.count, 1)
        XCTAssertEqual(plan.refusals.map(\.reason), [.destinationAlreadySeeded])

        let after = ICloudBackupMigration.apply(plan, to: before)
        XCTAssertEqual(after.count, 3)
        XCTAssertEqual(after.map(\.id), [seededParent.id, seededChild.id, freshParent.id],
                       "Order is preserved and only the merged companion is removed")
        XCTAssertEqual(after[0].sourcePath, seededParent.sourcePath, "Untouched")
        XCTAssertEqual(after[2].sourcePath, "/Users/blaine/Library/Mobile Documents")
    }
}
