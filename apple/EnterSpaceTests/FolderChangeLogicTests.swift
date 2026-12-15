//
//  FolderChangeLogicTests.swift
//  EnterSpaceTests
//
//  The File Provider only learns about server-side changes in folders it
//  already holds through FolderChangeTracker (7.0.10: files deleted on the
//  service used to stay in Finder forever). These pin the decisions the
//  tracker delegates to FolderChangeLogic:
//    - what counts as new / changed / deleted between two listings,
//    - that an empty listing over a non-empty snapshot is re-checked before
//      everything is reported deleted,
//    - the re-list schedule (forced first, then most recently active, idle
//      folders backed off, failed first checks retried after 10 minutes),
//    - that deleting a folder drops tracking for its whole subtree only.
//

import XCTest
@testable import EnterSpace

final class FolderChangeLogicTests: XCTestCase {

    typealias E = FolderChangeLogic.Entry
    typealias R = FolderChangeLogic.Record
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    // MARK: - Diff

    func testDetectsAddedModifiedAndDeletedChildren() {
        let previous: [String: E] = [
            "keep.txt": E(isDir: false, modTime: "2026-01-01T00:00:00Z", size: 10),
            "edit.txt": E(isDir: false, modTime: "2026-01-01T00:00:00Z", size: 10),
            "gone.txt": E(isDir: false, modTime: "2026-01-01T00:00:00Z", size: 10),
            "Folder":   E(isDir: true, modTime: "2026-01-01T00:00:00Z", size: -1),
        ]
        let current: [String: E] = [
            "keep.txt": E(isDir: false, modTime: "2026-01-01T00:00:00Z", size: 10),
            "edit.txt": E(isDir: false, modTime: "2026-02-01T00:00:00Z", size: 10),
            "new.txt":  E(isDir: false, modTime: "2026-02-01T00:00:00Z", size: 3),
            "Folder":   E(isDir: true, modTime: "2026-01-01T00:00:00Z", size: -1),
        ]
        let c = FolderChangeLogic.changes(previous: previous, current: current)
        XCTAssertEqual(Set(c.updated), ["edit.txt", "new.txt"])
        XCTAssertEqual(c.deleted, ["gone.txt"])
    }

    func testSizeOnlyAndTypeChangesCountAsChanges() {
        let c = FolderChangeLogic.changes(
            previous: ["a": E(isDir: false, modTime: "t", size: 1), "b": E(isDir: false, modTime: "t", size: 1)],
            current: ["a": E(isDir: false, modTime: "t", size: 2), "b": E(isDir: true, modTime: "t", size: 1)])
        XCTAssertEqual(Set(c.updated), ["a", "b"])
        XCTAssertTrue(c.deleted.isEmpty)
    }

    func testUnchangedListingIsEmptyDiff() {
        let l: [String: E] = ["a": E(isDir: false, modTime: "t", size: 1)]
        let c = FolderChangeLogic.changes(previous: l, current: l)
        XCTAssertTrue(c.updated.isEmpty && c.deleted.isEmpty)
    }

    func testFirstCheckReportsEverythingNewAndNothingDeleted() {
        let c = FolderChangeLogic.changes(previous: nil, current: ["a": E(isDir: false, modTime: "t", size: 1)])
        XCTAssertEqual(c.updated, ["a"])
        XCTAssertTrue(c.deleted.isEmpty, "with no snapshot nothing can be called deleted")
    }

    /// A deleted remote file must stay deleted: once the diff is committed the
    /// next identical listing must not report it again as new.
    func testDeletedFileIsNotReimportedOnTheNextCheck() {
        let before: [String: E] = ["a": E(isDir: false, modTime: "t", size: 1), "b": E(isDir: false, modTime: "t", size: 1)]
        let after: [String: E] = ["a": E(isDir: false, modTime: "t", size: 1)]
        XCTAssertEqual(FolderChangeLogic.changes(previous: before, current: after).deleted, ["b"])
        let next = FolderChangeLogic.changes(previous: after, current: after)
        XCTAssertFalse(next.updated.contains("b"))
        XCTAssertTrue(next.deleted.isEmpty)
    }

    func testEmptyListingOverNonEmptySnapshotNeedsConfirmation() {
        XCTAssertTrue(FolderChangeLogic.needsConfirmation(listedCount: 0, previous: ["a": E(isDir: false, modTime: "t", size: 1)]))
        XCTAssertFalse(FolderChangeLogic.needsConfirmation(listedCount: 0, previous: nil))
        XCTAssertFalse(FolderChangeLogic.needsConfirmation(listedCount: 0, previous: [:]))
        XCTAssertFalse(FolderChangeLogic.needsConfirmation(listedCount: 3, previous: ["a": E(isDir: false, modTime: "t", size: 1)]))
    }

    // MARK: - Scheduling

    func testIntervalBacksOffWithIdleness() {
        XCTAssertEqual(FolderChangeLogic.interval(idle: 0), 30)
        XCTAssertEqual(FolderChangeLogic.interval(idle: 14 * 60), 30)
        XCTAssertEqual(FolderChangeLogic.interval(idle: 15 * 60), 120)
        XCTAssertEqual(FolderChangeLogic.interval(idle: 3 * 3600), 300)
        XCTAssertEqual(FolderChangeLogic.interval(idle: 24 * 3600), 900)
    }

    func testDueFoldersOrderAndEligibility() {
        let records: [String: R] = [
            // forced: always first, even if just scanned
            "pc:Forced": R(scannedAt: now, activeAt: now.addingTimeInterval(-99_999), forced: true, hasSnapshot: true),
            // active 1 min ago, scanned 31 s ago → due (30 s interval)
            "pc:Hot": R(scannedAt: now.addingTimeInterval(-31), activeAt: now.addingTimeInterval(-60), forced: false, hasSnapshot: true),
            // active 1 h ago, scanned 121 s ago → due (120 s interval), less recent than Hot
            "pc:Warm": R(scannedAt: now.addingTimeInterval(-121), activeAt: now.addingTimeInterval(-3600), forced: false, hasSnapshot: true),
            // idle a day, scanned 10 min ago → NOT due (900 s interval)
            "pc:Idle": R(scannedAt: now.addingTimeInterval(-600), activeAt: now.addingTimeInterval(-90_000), forced: false, hasSnapshot: true),
            // adopted, never listed, retry window passed; deeper vs shallower
            "pc:A/B/C": R(scannedAt: .distantPast, activeAt: now, forced: false, hasSnapshot: false),
            "pc:A": R(scannedAt: .distantPast, activeAt: now, forced: false, hasSnapshot: false),
            // adopted whose first check failed 5 min ago → waits
            "pc:Failed": R(scannedAt: now.addingTimeInterval(-300), activeAt: now, forced: false, hasSnapshot: false),
        ]
        let due = FolderChangeLogic.dueFolders(records: records, now: now, limit: 16)
        XCTAssertEqual(due, ["pc:Forced", "pc:Hot", "pc:Warm", "pc:A", "pc:A/B/C"])
    }

    func testLimitCapsTrackedButNeverDropsForced() {
        var records: [String: R] = [:]
        for i in 0..<5 {
            records["pc:F\(i)"] = R(scannedAt: now, activeAt: now, forced: true, hasSnapshot: true)
            records["pc:T\(i)"] = R(scannedAt: now.addingTimeInterval(-1000), activeAt: now.addingTimeInterval(-Double(i)), forced: false, hasSnapshot: true)
        }
        let due = FolderChangeLogic.dueFolders(records: records, now: now, limit: 2)
        XCTAssertEqual(due.filter { $0.hasPrefix("pc:F") }.count, 5, "every forced folder is checked")
        XCTAssertFalse(due.contains { $0.hasPrefix("pc:T") })
        let roomy = FolderChangeLogic.dueFolders(records: records, now: now, limit: 7)
        XCTAssertEqual(Array(roomy.suffix(2)), ["pc:T0", "pc:T1"], "most recently active first")
    }

    func testAtMostFourAdoptedFoldersPerRound() {
        var records: [String: R] = [:]
        for i in 0..<9 { records["pc:\(i)"] = R(scannedAt: .distantPast, activeAt: now, forced: false, hasSnapshot: false) }
        XCTAssertEqual(FolderChangeLogic.dueFolders(records: records, now: now, limit: 16).count, 4)
    }

    // MARK: - Record transitions

    func testSystemListingDoesNotMakeAFolderLookActive() {
        let r = FolderChangeLogic.recordAfterListing(existing: nil, now: now, openedByUser: false)
        XCTAssertEqual(r.activeAt, now.addingTimeInterval(FolderChangeLogic.idleActivity))
        XCTAssertTrue(r.hasSnapshot)
        XCTAssertFalse(r.forced)
        let user = FolderChangeLogic.recordAfterListing(existing: nil, now: now, openedByUser: true)
        XCTAssertEqual(user.activeAt, now)
        // A later system listing must not demote a recently user-opened folder.
        let later = FolderChangeLogic.recordAfterListing(existing: user, now: now.addingTimeInterval(10), openedByUser: false)
        XCTAssertEqual(later.activeAt, now)
    }

    func testRefreshRequestForcesAndActivates() {
        let r = FolderChangeLogic.recordAfterRefreshRequest(existing: nil, now: now)
        XCTAssertTrue(r.forced)
        XCTAssertFalse(r.hasSnapshot)
        XCTAssertEqual(r.activeAt, now)
        XCTAssertEqual(FolderChangeLogic.dueFolders(records: ["pc:X": r], now: now, limit: 1), ["pc:X"])
    }

    func testCommitClearsForceAndDropsDeletedSubtreeOnly() {
        var records: [String: R] = [
            "pc:Root": R(scannedAt: .distantPast, activeAt: .distantPast, forced: true, hasSnapshot: true),
            "pc:Root/Gone": R(scannedAt: now, activeAt: now, forced: false, hasSnapshot: true),
            "pc:Root/Gone/Deep": R(scannedAt: now, activeAt: now, forced: false, hasSnapshot: true),
            "pc:Root/Gone2": R(scannedAt: now, activeAt: now, forced: false, hasSnapshot: true),
        ]
        let removed = FolderChangeLogic.applyCommit(records: &records, folder: "pc:Root", now: now,
                                                    diffIsEmpty: false, tooBig: false,
                                                    deletedIdentifiers: ["pc:Root/Gone"])
        XCTAssertEqual(Set(removed), ["pc:Root/Gone", "pc:Root/Gone/Deep"])
        XCTAssertNotNil(records["pc:Root/Gone2"], "a sibling sharing the name prefix must survive")
        XCTAssertEqual(records["pc:Root"]?.forced, false)
        XCTAssertEqual(records["pc:Root"]?.scannedAt, now)
        XCTAssertEqual(records["pc:Root"]?.activeAt, now, "a non-empty diff marks the folder active")
    }

    func testEmptyCommitKeepsActivityAndTooBigStopsTracking() {
        let old = now.addingTimeInterval(-5000)
        var records: [String: R] = ["pc:F": R(scannedAt: old, activeAt: old, forced: false, hasSnapshot: true)]
        _ = FolderChangeLogic.applyCommit(records: &records, folder: "pc:F", now: now, diffIsEmpty: true, tooBig: false, deletedIdentifiers: [])
        XCTAssertEqual(records["pc:F"]?.activeAt, old)
        _ = FolderChangeLogic.applyCommit(records: &records, folder: "pc:F", now: now, diffIsEmpty: false, tooBig: true, deletedIdentifiers: [])
        XCTAssertNil(records["pc:F"])
    }

    func testRecordJSONKeysAreStable() throws {
        // index.json written by 7.0.10+ must keep decoding.
        let json = #"{"scannedAt":0,"activeAt":1,"forced":true,"hasSnapshot":false}"#
        let r = try JSONDecoder().decode(R.self, from: Data(json.utf8))
        XCTAssertTrue(r.forced)
        XCTAssertFalse(r.hasSnapshot)
    }

    // MARK: - App-reported changes

    func testParentFolderIdentifier() {
        XCTAssertEqual(FolderChangeLogic.parentFolderIdentifier(remote: "r", path: "a.txt"), "r")
        XCTAssertEqual(FolderChangeLogic.parentFolderIdentifier(remote: "r", path: "/a.txt"), "r")
        XCTAssertEqual(FolderChangeLogic.parentFolderIdentifier(remote: "r", path: "docs/a.txt"), "r/docs")
        XCTAssertEqual(FolderChangeLogic.parentFolderIdentifier(remote: "r", path: "/docs/sub/a.txt/"), "r/docs/sub")
        XCTAssertEqual(FolderChangeLogic.parentFolderIdentifier(remote: "r", path: ""), "r")
    }

    // MARK: - On-demand check (no server push on iOS)

    func testForceRecentlyActiveMarksOnlyTheMostRecentFolders() {
        var records: [String: R] = [:]
        for n in 0..<5 {
            records["f\(n)"] = R(scannedAt: now, activeAt: now.addingTimeInterval(Double(n)), forced: false, hasSnapshot: true)
        }
        let marked = FolderChangeLogic.forceRecentlyActive(records: &records, now: now, cap: 2)
        XCTAssertEqual(marked, 2)
        XCTAssertEqual(Set(records.filter { $0.value.forced }.keys), ["f3", "f4"])
    }

    func testForcedFoldersAreDueEvenWhenJustScanned() {
        var records: [String: R] = ["a": R(scannedAt: now, activeAt: now.addingTimeInterval(-86_400), forced: false, hasSnapshot: true)]
        XCTAssertTrue(FolderChangeLogic.dueFolders(records: records, now: now, limit: 16).isEmpty)
        FolderChangeLogic.forceRecentlyActive(records: &records, now: now)
        XCTAssertEqual(FolderChangeLogic.dueFolders(records: records, now: now, limit: 16), ["a"])
    }
}
