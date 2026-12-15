//
//  ICloudAppContainerJobTests.swift
//  EnterSpaceTests
//
//  The iCloud app-data backup job.
//
//  The invariant these tests exist to hold: the NUMBER of syncs created must
//  never depend on how many ubiquity containers exist. Containers accumulate
//  one per iCloud-capable app ever run — a real machine had 364 — so the first
//  cut of this feature (one sync per container) would have produced hundreds of
//  rows, timers and source walks per iCloud destination, multiplied again by
//  every iCloud sync configured. Coverage now comes from ONE job sourced at
//  Mobile Documents with CloudDocs excluded.
//
//  That companion job is now the LEGACY path — new setups source the parent
//  directly and cover CloudDocs and every container from one grant, so there is
//  no companion at all (see the makeAll tests below, and
//  ICloudBackupMigrationTests). It still exists for iCloud backups that have
//  already seeded a destination in the two-job layout, which can't be re-rooted
//  without moving every byte there, so these invariants still have to hold.
//

import XCTest
@testable import EnterSpace

final class ICloudAppContainerJobTests: XCTestCase {

    private let home = URL(fileURLWithPath: "/Users/test")

    private func containersSync(destinationPath: String, remote: String? = "Stronghold") -> ScheduledSync {
        ICloudDriveBackupTemplate.makeAppContainersSync(
            mobileDocumentsURL: ICloudDriveBackupTemplate.mobileDocumentsURL(homeURL: home),
            sourceBookmarkData: nil,
            destinationRemote: remote,
            destinationPath: destinationPath
        )
    }

    // MARK: - Shape

    func testContainersJobIsSourcedAtMobileDocuments() {
        let sync = containersSync(destinationPath: "Backup/iCloud Drive")
        XCTAssertEqual(sync.sourcePath, "/Users/test/Library/Mobile Documents")
    }

    /// The primary iCloud Drive sync already covers CloudDocs; covering it twice
    /// would double the destination's storage for the largest folder of them all.
    func testContainersJobExcludesCloudDocs() {
        let sync = containersSync(destinationPath: "Backup/iCloud Drive")
        let patterns = sync.filters.filter { $0.type == .exclude }.map(\.pattern)
        XCTAssertTrue(
            patterns.contains("/com~apple~CloudDocs/**"),
            "CloudDocs must be excluded — the primary sync owns it. Got: \(patterns)"
        )
    }

    /// The exclude is anchored, so a nested folder of the same name inside some
    /// other container is still backed up.
    func testCloudDocsExcludeIsAnchoredToTheSourceRoot() {
        let sync = containersSync(destinationPath: "Backup/iCloud Drive")
        let pruner = FilterPruner(
            excludePatterns: sync.filters.filter { $0.type == .exclude }.map(\.pattern),
            includePatterns: sync.filters.filter { $0.type == .include }.map(\.pattern)
        )
        XCTAssertTrue(pruner.shouldPruneDirectory("com~apple~CloudDocs"))
        XCTAssertFalse(pruner.shouldPruneDirectory("iCloud~com~example~App/com~apple~CloudDocs"))
    }

    /// Files land at Apps/<container>/… — the same layout a job-per-container
    /// produced, which is what keeps the destination path stable.
    func testContainersJobLandsUnderAppsSubdirectory() {
        XCTAssertEqual(containersSync(destinationPath: "Backup/iCloud Drive").destinationPath,
                       "Backup/iCloud Drive/Apps")
    }

    /// A destination at the remote root must not become "/Apps" — rclone paths
    /// are root-relative and a leading slash is a different path.
    func testDestinationAtRemoteRootProducesNoLeadingSlash() {
        XCTAssertEqual(containersSync(destinationPath: "").destinationPath, "Apps")
        XCTAssertEqual(containersSync(destinationPath: "/").destinationPath, "Apps")
    }

    func testContainersJobSelfEvictsLikeEveryICloudSource() {
        XCTAssertTrue(containersSync(destinationPath: "Backup/iCloud Drive").evictMaterializedICloudFiles)
    }

    /// Versioning must not share a base with the primary, or one sync's
    /// retention window governs the other's history.
    func testContainersJobVersioningNamespaceIsDistinctFromPrimary() {
        let containers = containersSync(destinationPath: "Backup/iCloud Drive")
        let primary = ICloudDriveBackupTemplate.make(
            sourceICloudURL: home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs"),
            sourceBookmarkData: nil,
            destinationRemote: "Stronghold",
            destinationPath: "Backup/iCloud Drive"
        )
        XCTAssertNotNil(containers.backupDirPath)
        XCTAssertNotEqual(containers.backupDirPath, primary.backupDirPath)
    }

    // MARK: - The invariant

    /// makeAll returns a FIXED number of syncs. If this ever becomes
    /// container-count-driven again, this fails.
    func testMakeAllReturnsAtMostTwoSyncsRegardlessOfContainerCount() {
        let syncs = ICloudDriveBackupTemplate.makeAll(
            sourceICloudURL: home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs"),
            sourceBookmarkData: nil,
            destinationRemote: "Stronghold",
            destinationPath: "Backup/iCloud Drive"
        )
        // 1 when the home folder isn't resolvable in the test environment (or no
        // containers exist), 2 when it is. Never a count of containers.
        XCTAssertLessThanOrEqual(
            syncs.count, 2,
            "makeAll must never scale with the number of ubiquity containers"
        )
        XCTAssertGreaterThanOrEqual(syncs.count, 1)
        XCTAssertEqual(syncs.first?.sourcePath.hasSuffix("com~apple~CloudDocs"), true)
    }

    /// Handed the PARENT, there is nothing left over to cover — a companion
    /// here would back the same containers up twice, to two destinations.
    func testMakeAllReturnsASingleJobWhenGrantedTheParent() {
        let syncs = ICloudDriveBackupTemplate.makeAll(
            sourceICloudURL: ICloudDriveBackupTemplate.mobileDocumentsURL(homeURL: home),
            sourceBookmarkData: nil,
            destinationRemote: "Stronghold",
            destinationPath: "Backup/iCloud"
        )
        XCTAssertEqual(syncs.count, 1)
        XCTAssertEqual(syncs.first?.sourcePath, "/Users/test/Library/Mobile Documents")
        XCTAssertEqual(syncs.first?.destinationPath, "Backup/iCloud")
        XCTAssertFalse(
            ICloudDriveBackupTemplate.excludesCloudDocs(syncs.first?.filters ?? []),
            "The unified job must NOT carve CloudDocs out — it's the only job covering it"
        )
    }

    // MARK: - Shape predicates

    /// These decide, everywhere in the app, whether a sync is the unified job,
    /// the narrow one, or the legacy companion. Getting them wrong silently
    /// mis-classifies a user's whole iCloud setup.
    func testShapePredicates() {
        let parent = "/Users/test/Library/Mobile Documents"
        let narrow = parent + "/com~apple~CloudDocs"

        XCTAssertTrue(ICloudDriveBackupTemplate.isMobileDocumentsRooted(parent))
        XCTAssertTrue(ICloudDriveBackupTemplate.isMobileDocumentsRooted(parent + "/"))
        XCTAssertFalse(ICloudDriveBackupTemplate.isMobileDocumentsRooted(narrow))

        XCTAssertTrue(ICloudDriveBackupTemplate.isCloudDocsRooted(narrow))
        XCTAssertTrue(ICloudDriveBackupTemplate.isCloudDocsRooted(narrow + "/Documents"))
        XCTAssertFalse(ICloudDriveBackupTemplate.isCloudDocsRooted(parent))
    }

    func testFriendlyContainerName() {
        XCTAssertEqual(ICloudDriveBackupTemplate.friendlyContainerName("iCloud~com~blainemiller~Ari"), "Ari")
        XCTAssertEqual(ICloudDriveBackupTemplate.friendlyContainerName("com~apple~Pages"), "Pages")
        XCTAssertEqual(ICloudDriveBackupTemplate.friendlyContainerName("Weird"), "Weird")
    }
}
