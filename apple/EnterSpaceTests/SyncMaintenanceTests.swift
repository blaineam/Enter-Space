//
//  SyncMaintenanceTests.swift
//  EnterSpaceTests
//
//  The recurring-maintenance schedule (periodic full backup, integrity checks)
//  and the integrity report's bookkeeping.
//

import XCTest
@testable import EnterSpace

final class SyncMaintenanceTests: XCTestCase {

    func testDefaultIsInactiveAndNeverDue() {
        let m = SyncMaintenance()
        XCTAssertFalse(m.isActive)
        XCTAssertFalse(m.fullBackupDue())
        XCTAssertFalse(m.integrityCheckDue())
    }

    func testDueOnlyAfterIntervalElapses() {
        var m = SyncMaintenance(fullBackupEveryHours: 24, integrityCheckEveryHours: 168)
        let now = Date()
        m.lastFullBackupAt = now.addingTimeInterval(-23 * 3600)
        m.lastIntegrityCheckAt = now.addingTimeInterval(-169 * 3600)
        XCTAssertFalse(m.fullBackupDue(now: now))
        XCTAssertTrue(m.integrityCheckDue(now: now))
        m.lastFullBackupAt = now.addingTimeInterval(-25 * 3600)
        XCTAssertTrue(m.fullBackupDue(now: now))
    }

    func testOlderSavedSyncsDecodeWithDefaultMaintenance() throws {
        // A SyncMaintenance written by a build that only knew some of the keys.
        let json = #"{"integrityCheckEveryHours":72}"#.data(using: .utf8)!
        let m = try JSONDecoder().decode(SyncMaintenance.self, from: json)
        XCTAssertEqual(m.integrityCheckEveryHours, 72)
        XCTAssertNil(m.fullBackupEveryHours)
        XCTAssertFalse(m.autoRepair)
    }

    func testReportCountsOnlyUnrepairedIssues() {
        var r = IntegrityReport(syncID: UUID(), syncName: "t", isPhotos: false, startedAt: Date())
        XCTAssertTrue(r.isClean)
        r.issues = [
            IntegrityIssue(kind: .missing, path: "a", detail: ""),
            IntegrityIssue(kind: .missing, path: "b", detail: ""),
        ]
        XCTAssertEqual(r.totalProblemCount, 2)
        XCTAssertFalse(r.isClean)
        r.issues[0].repaired = true
        XCTAssertEqual(r.totalProblemCount, 1)
        r.issues[1].repaired = true
        XCTAssertTrue(r.isClean)
        r.droppedIssues = 3
        XCTAssertFalse(r.isClean, "rows dropped past the cap still count as problems")
    }

    func testMoveAndBisyncAreNotCheckable() {
        func sync(_ type: ScheduledSync.SyncType) -> ScheduledSync {
            ScheduledSync(name: "x", sourcePath: "/a", sourceRemote: nil, destinationPath: "/b",
                          destinationRemote: nil, syncType: type, triggers: [.manual])
        }
        XCTAssertTrue(SyncIntegrityService.supports(sync(.copy)))
        XCTAssertTrue(SyncIntegrityService.supports(sync(.sync)))
        XCTAssertTrue(SyncIntegrityService.supports(sync(.photosBackup)))
        XCTAssertFalse(SyncIntegrityService.supports(sync(.move)))
        XCTAssertFalse(SyncIntegrityService.supports(sync(.bisync)))
    }

    func testProgressReportsFractionCountsAndStaysHonestWhenUnknown() {
        var p = IntegrityProgress(phase: "Comparing files", done: 0, total: 0, noun: "files")
        XCTAssertNil(p.fraction, "unknown total: the bar is indeterminate")
        XCTAssertNil(p.countLine)
        XCTAssertNil(p.remaining)

        p.done = 1_204; p.total = 5_310
        XCTAssertNil(p.fraction, "a total that is not marked final is not a fraction")
        p.totalIsFinal = true
        XCTAssertEqual(try XCTUnwrap(p.fraction), 1_204.0 / 5_310.0, accuracy: 0.0001)
        XCTAssertEqual(p.countLine, "\(Int64(1_204).formatted()) of \(Int64(5_310).formatted()) files")

        p.done = 9_000                                   // a total that grew behind the count
        XCTAssertEqual(try XCTUnwrap(p.fraction), 1.0, "never past 100%")

        var bytes = IntegrityProgress(phase: "Re-sending", done: 5_000_000, total: 20_000_000, totalIsFinal: true, unit: .bytes)
        XCTAssertEqual(try XCTUnwrap(bytes.fraction), 0.25, accuracy: 0.0001)
        XCTAssertEqual(bytes.countLine, "\(ByteCountFormatter().string(fromByteCount: 5_000_000)) of \(ByteCountFormatter().string(fromByteCount: 20_000_000))")

        // Time left needs real elapsed time AND real progress before it says anything.
        bytes.startedAt = Date().addingTimeInterval(-60)
        XCTAssertEqual(try XCTUnwrap(bytes.remaining), 180, accuracy: 5)   // 25% in 60s -> ~180s left
        bytes.startedAt = Date()
        XCTAssertNil(bytes.remaining, "no estimate in the first seconds")
    }

    /// The reported bug: rclone's total grows as it discovers files, so done == total
    /// at every instant and the bar read 100% constantly. Until the total is final the
    /// model must stay indeterminate, whatever the stats say.
    func testGrowingTotalNeverReadsAsAFractionUntilItIsFinal() {
        let began = Date().addingTimeInterval(-120)
        // A feed where the total climbs with done, exactly like rclone while listing.
        for n in stride(from: 100, through: 5_000, by: 100) {
            let p = IntegrityProgress.compare(checks: n, totalChecks: n, knownTotal: nil, noun: "files", startedAt: began)
            XCTAssertNil(p.fraction, "no percentage while the total is only 'found so far' (\(n))")
            XCTAssertNil(p.remaining, "no time left either")
            XCTAssertFalse(p.totalIsFinal)
            XCTAssertEqual(p.countLine, "Found \(Int64(n).formatted()) files so far…")
        }
        // With a final total (a finished count) the same stats become a real fraction.
        let early = IntegrityProgress.compare(checks: 1_000, totalChecks: 1_000, knownTotal: 10_000, noun: "files", startedAt: began)
        XCTAssertEqual(try XCTUnwrap(early.fraction), 0.10, accuracy: 0.0001, "10%, not 100%")
        XCTAssertEqual(early.countLine, "\(Int64(1_000).formatted()) of \(Int64(10_000).formatted()) files")
        XCTAssertNotNil(early.remaining, "time left only once the total is final")
        // Done can overshoot a filtered count; it never reads past 100%.
        let over = IntegrityProgress.compare(checks: 10_500, totalChecks: 10_500, knownTotal: 10_000, noun: "files", startedAt: began)
        XCTAssertEqual(over.fraction, 1.0)
        XCTAssertEqual(over.countLine, "\(Int64(10_000).formatted()) of \(Int64(10_000).formatted()) files")
    }

    func testUnknownTotalShowsLastRunsSizeAsAnEstimateNotAFraction() {
        var p = IntegrityProgress(phase: "Counting files", noun: "files")
        p.estimate = 120_000
        XCTAssertNil(p.fraction)
        XCTAssertEqual(p.estimateLine, "About \(Int64(120_000).formatted()) files last time")
        p.totalIsFinal = true; p.total = 5; p.done = 1
        XCTAssertNil(p.estimateLine, "once the total is known the estimate is gone")
    }

    func testTotalsCacheRoundTripsPerTarget() {
        let a = UUID(), b = UUID()
        XCTAssertNil(IntegrityTotalsCache.get(a))
        IntegrityTotalsCache.set(a, 4_321)
        XCTAssertEqual(IntegrityTotalsCache.get(a), 4_321)
        XCTAssertNil(IntegrityTotalsCache.get(b))
        IntegrityTotalsCache.set(a, 0)                      // zero is not an estimate
        XCTAssertEqual(IntegrityTotalsCache.get(a), 4_321)
        UserDefaults.standard.removeObject(forKey: "integrity.lastItemCount.\(a.uuidString)")
    }

    func testRepairPlanKeysFindingsByNormalizedPathAndKind() {
        let nfd = "2024/05/01/Cafe\u{301}.JPG"          // decomposed spelling
        let plan = SyncIntegrityService.repairPlan(for: [
            IntegrityIssue(kind: .missing, path: nfd, detail: ""),
            IntegrityIssue(kind: .sizeMismatch, path: "2024/05/01/B.HEIC", detail: ""),
            IntegrityIssue(kind: .sidecarMissing, path: "2024/05/01/Cafe\u{301}.json", detail: ""),
            IntegrityIssue(kind: .unreadable, path: "2024/05/01/ignored.jpg", detail: ""),
        ])
        XCTAssertTrue(plan.missing.contains(DestinationKey.normalize("2024/05/01/Caf\u{E9}.jpg")), "NFC and NFD spellings are one key")
        XCTAssertTrue(plan.wrongSize.contains("2024/05/01/b.heic"))
        XCTAssertTrue(plan.missing.contains(DestinationSidecarKey.key(forLowercasedPath: DestinationKey.normalize("2024/05/01/Caf\u{E9}.json"))))
        XCTAssertFalse(plan.missing.contains("2024/05/01/ignored.jpg"))
        XCTAssertFalse(plan.wrongSize.contains("2024/05/01/ignored.jpg"))
    }
}
