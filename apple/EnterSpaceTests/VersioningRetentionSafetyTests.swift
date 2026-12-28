//
//  VersioningRetentionSafetyTests.swift
//  EnterSpaceTests
//
//  Retention used to be "parse a date out of the directory name, purge
//  anything older than N days" — with no idea what those directories held. A
//  user who deleted a file by mistake and came looking 31 days later found the
//  version history had cleaned it up for them.
//
//  `planRetention` is the rule that stops that, extracted as a pure function
//  precisely so it can be tested without a remote: no clock, no network, no
//  rclone. These tests are the specification of "never delete the last copy".
//

import XCTest
@testable import EnterSpace

final class VersioningRetentionSafetyTests: XCTestCase {

    // MARK: - Helpers

    private func day(_ offset: Int) -> Date {
        Date(timeIntervalSince1970: 1_700_000_000).addingTimeInterval(TimeInterval(offset) * 86_400)
    }

    private func snapshot(_ name: String, day offset: Int, _ paths: String...) -> VersioningMaintenanceManager.RetentionSnapshot {
        VersioningMaintenanceManager.RetentionSnapshot(name: name, date: day(offset), paths: Set(paths))
    }

    // MARK: - The ordinary case: everything is still live

    func testPrunesSnapshotsWhoseFilesAllSurviveInTheLiveTree() {
        // The overwhelmingly common shape: versioned copies are superseded
        // versions of files still sitting at the destination. Retention should
        // reclaim all of it.
        let plan = VersioningMaintenanceManager.planRetention(
            expiring: [
                snapshot("2026-06-01_02-00-00", day: -60, "Documents/notes.txt", "Photos/a.jpg"),
                snapshot("2026-06-02_02-00-00", day: -59, "Documents/notes.txt")
            ],
            survivingPaths: ["Documents/notes.txt", "Photos/a.jpg", "Documents/other.txt"]
        )

        XCTAssertEqual(Set(plan.pruneNames), ["2026-06-01_02-00-00", "2026-06-02_02-00-00"])
        XCTAssertTrue(plan.keepNames.isEmpty)
        XCTAssertTrue(plan.rescuedPaths.isEmpty)
    }

    func testEmptyInputProducesEmptyPlan() {
        let plan = VersioningMaintenanceManager.planRetention(expiring: [], survivingPaths: [])
        XCTAssertTrue(plan.pruneNames.isEmpty)
        XCTAssertTrue(plan.keepNames.isEmpty)
        XCTAssertTrue(plan.rescuedPaths.isEmpty)
    }

    func testSnapshotHoldingNothingIsPruned() {
        // Vacuously safe — there is no last copy to lose.
        let plan = VersioningMaintenanceManager.planRetention(
            expiring: [snapshot("2026-06-01_02-00-00", day: -60)],
            survivingPaths: []
        )
        XCTAssertEqual(plan.pruneNames, ["2026-06-01_02-00-00"])
    }

    // MARK: - The case retention used to get wrong

    func testKeepsASnapshotHoldingTheLastCopyOfAFile() {
        // `Documents/deleted-by-mistake.txt` exists in no live tree and no
        // other snapshot. Deleting this directory destroys it permanently —
        // which is the exact data loss the backup existed to prevent.
        let plan = VersioningMaintenanceManager.planRetention(
            expiring: [
                snapshot("2026-06-01_02-00-00", day: -60,
                         "Documents/notes.txt",
                         "Documents/deleted-by-mistake.txt")
            ],
            survivingPaths: ["Documents/notes.txt"]
        )

        XCTAssertTrue(plan.pruneNames.isEmpty)
        XCTAssertEqual(plan.keepNames, ["2026-06-01_02-00-00"])
        XCTAssertEqual(plan.rescuedPaths, ["Documents/deleted-by-mistake.txt"])
    }

    func testOneOrphanKeepsOnlyItsOwnSnapshot() {
        // The orphan must not pin unrelated directories. Retention still has to
        // reclaim space; it just isn't allowed to destroy the last copy.
        let plan = VersioningMaintenanceManager.planRetention(
            expiring: [
                snapshot("2026-06-01_02-00-00", day: -60, "orphan.txt"),
                snapshot("2026-06-02_02-00-00", day: -59, "live.txt"),
                snapshot("2026-06-03_02-00-00", day: -58, "live.txt")
            ],
            survivingPaths: ["live.txt"]
        )

        XCTAssertEqual(plan.keepNames, ["2026-06-01_02-00-00"])
        XCTAssertEqual(Set(plan.pruneNames), ["2026-06-02_02-00-00", "2026-06-03_02-00-00"])
    }

    // MARK: - Which copy gets kept when several hold the same orphan

    func testKeepsTheNEWESTSnapshotWhenSeveralHoldTheSameOrphan() {
        // A versioned entry is the content that was live BEFORE its snapshot's
        // instant, so the newest surviving copy is the closest to what the user
        // last had. Keeping the oldest would technically satisfy "don't delete
        // the last copy" while handing the user a worse file.
        let plan = VersioningMaintenanceManager.planRetention(
            expiring: [
                snapshot("2026-06-01_02-00-00", day: -60, "orphan.txt"),
                snapshot("2026-06-05_02-00-00", day: -56, "orphan.txt"),
                snapshot("2026-06-03_02-00-00", day: -58, "orphan.txt")
            ],
            survivingPaths: []
        )

        XCTAssertEqual(plan.keepNames, ["2026-06-05_02-00-00"], "The newest copy is the one worth keeping")
        XCTAssertEqual(Set(plan.pruneNames), ["2026-06-01_02-00-00", "2026-06-03_02-00-00"])
        XCTAssertEqual(plan.rescuedPaths, ["orphan.txt"])
    }

    func testAKeptSnapshotBecomesEvidenceForOlderOnes() {
        // Keeping the newest snapshot makes everything inside it a survivor, so
        // an older snapshot holding only those same paths becomes prunable.
        // Without that step, a single orphan would pin every directory that
        // ever held it and retention would effectively stop working.
        let plan = VersioningMaintenanceManager.planRetention(
            expiring: [
                snapshot("2026-06-01_02-00-00", day: -60, "a.txt", "b.txt"),
                snapshot("2026-06-09_02-00-00", day: -52, "a.txt", "b.txt", "c.txt")
            ],
            survivingPaths: []
        )

        XCTAssertEqual(plan.keepNames, ["2026-06-09_02-00-00"])
        XCTAssertEqual(plan.pruneNames, ["2026-06-01_02-00-00"])
        XCTAssertEqual(plan.rescuedPaths, ["a.txt", "b.txt", "c.txt"])
    }

    func testAnOlderSnapshotWithItsOwnOrphanIsAlsoKept() {
        // The older directory holds something the newer one doesn't. Both must
        // survive — partial coverage is not coverage.
        let plan = VersioningMaintenanceManager.planRetention(
            expiring: [
                snapshot("2026-06-01_02-00-00", day: -60, "a.txt", "only-here.txt"),
                snapshot("2026-06-09_02-00-00", day: -52, "a.txt")
            ],
            survivingPaths: []
        )

        XCTAssertEqual(Set(plan.keepNames), ["2026-06-01_02-00-00", "2026-06-09_02-00-00"])
        XCTAssertTrue(plan.pruneNames.isEmpty)
        XCTAssertEqual(plan.rescuedPaths, ["a.txt", "only-here.txt"])
    }

    // MARK: - Retained snapshots count as evidence

    func testPathsHeldByARetainedSnapshotCountAsSurviving() {
        // The caller folds in-window snapshots into `survivingPaths` before
        // asking. A file whose only other copy sits in a snapshot we're keeping
        // anyway is not at risk.
        let plan = VersioningMaintenanceManager.planRetention(
            expiring: [snapshot("2026-06-01_02-00-00", day: -60, "gone-from-live.txt")],
            survivingPaths: ["gone-from-live.txt"]
        )
        XCTAssertEqual(plan.pruneNames, ["2026-06-01_02-00-00"])
    }

    // MARK: - Determinism

    func testPlanIsIndependentOfInputOrder() {
        let snapshots = [
            snapshot("2026-06-01_02-00-00", day: -60, "a.txt"),
            snapshot("2026-06-05_02-00-00", day: -56, "a.txt", "orphan.txt"),
            snapshot("2026-06-03_02-00-00", day: -58, "a.txt")
        ]

        let forward = VersioningMaintenanceManager.planRetention(
            expiring: snapshots,
            survivingPaths: ["a.txt"]
        )
        let reversed = VersioningMaintenanceManager.planRetention(
            expiring: snapshots.reversed(),
            survivingPaths: ["a.txt"]
        )

        XCTAssertEqual(Set(forward.pruneNames), Set(reversed.pruneNames))
        XCTAssertEqual(forward.keepNames, reversed.keepNames)
        XCTAssertEqual(forward.rescuedPaths, reversed.rescuedPaths)
    }

    func testEverySnapshotIsAccountedForExactlyOnce() {
        let snapshots = [
            snapshot("s1", day: -60, "a.txt"),
            snapshot("s2", day: -59, "orphan.txt"),
            snapshot("s3", day: -58, "a.txt", "orphan.txt"),
            snapshot("s4", day: -57)
        ]
        let plan = VersioningMaintenanceManager.planRetention(
            expiring: snapshots,
            survivingPaths: ["a.txt"]
        )

        let decided = plan.pruneNames + plan.keepNames
        XCTAssertEqual(decided.count, snapshots.count, "No snapshot may be silently dropped")
        XCTAssertEqual(Set(decided), Set(snapshots.map(\.name)))
    }

    // MARK: - Finding what is still live

    /// Made-up tree. Only the directories holding versions may be listed: one
    /// recursive listing of a big destination timed out and stopped all pruning.
    func testLivePathsListsOnlyTheDirectoriesThatHoldVersions() async {
        let tree: [String: Set<String>] = [
            "": ["top.txt"],
            "Docs": ["a.txt"],
            "Docs/Sub": ["b.txt"],
            "Huge/Unrelated": ["c.bin"]
        ]
        let asked = Asked()
        let live = await VersioningMaintenanceManager.livePaths(
            among: ["top.txt", "Docs/a.txt", "Docs/deleted.txt", "Docs/Sub/b.txt", "Gone/x.txt"]
        ) { directory in
            await asked.add(directory)
            return tree[directory]
        }

        XCTAssertEqual(live, ["top.txt", "Docs/a.txt", "Docs/Sub/b.txt"])
        let directories = await asked.all
        XCTAssertEqual(directories.sorted(), ["", "Docs", "Docs/Sub", "Gone"])
    }

    func testUnreadableDirectoryKeepsTheSnapshotThatNeedsIt() async {
        let live = await VersioningMaintenanceManager.livePaths(among: ["ok/a", "broken/b"]) {
            $0 == "ok" ? ["a"] : nil
        }
        let plan = VersioningMaintenanceManager.planRetention(
            expiring: [snapshot("old-ok", day: -60, "ok/a"), snapshot("old-broken", day: -61, "broken/b")],
            survivingPaths: live
        )

        XCTAssertEqual(plan.pruneNames, ["old-ok"])
        XCTAssertEqual(plan.keepNames, ["old-broken"])
    }
}

private actor Asked {
    private(set) var all: [String] = []
    func add(_ directory: String) { all.append(directory) }
}
