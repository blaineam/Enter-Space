//
//  SyncIntegrityModelTests.swift
//  EnterSpaceTests
//
//  Pure-logic coverage for the integrity-check model: progress rules (a
//  percentage only when the total is final), report roll-ups, the repair plan
//  derived from a check's rows, and which sync types can be verified at all.
//

import XCTest
@testable import EnterSpace

final class SyncIntegrityModelTests: XCTestCase {

    // MARK: IntegrityProgress

    func testFractionIsNilUntilTotalIsFinal() {
        var p = IntegrityProgress(phase: "Comparing files")
        p.done = 50
        p.total = 50
        // done == total while still listing must NOT read as 100%.
        XCTAssertNil(p.fraction)
        p.totalIsFinal = true
        XCTAssertEqual(p.fraction, 1.0)
    }

    func testFractionIsClampedAndNeedsPositiveTotal() {
        var p = IntegrityProgress(phase: "x")
        p.totalIsFinal = true
        p.total = 0
        XCTAssertNil(p.fraction)
        p.total = 10
        p.done = 25
        XCTAssertEqual(p.fraction, 1.0)
        p.done = -5
        XCTAssertEqual(p.fraction, 0.0)
        p.done = 5
        XCTAssertEqual(p.fraction, 0.5)
    }

    func testCountLineForFinalItemsClampsDoneToTotal() {
        var p = IntegrityProgress(phase: "x", noun: "files")
        p.totalIsFinal = true
        p.total = 10
        p.done = 99
        XCTAssertEqual(p.countLine, "\(Int64(10).formatted()) of \(Int64(10).formatted()) files")
    }

    func testCountLineForFinalBytesUsesByteFormatter() {
        var p = IntegrityProgress(phase: "x")
        p.unit = .bytes
        p.totalIsFinal = true
        p.total = 2_000_000
        p.done = 1_000_000
        let f = ByteCountFormatter()
        XCTAssertEqual(p.countLine, "\(f.string(fromByteCount: 1_000_000)) of \(f.string(fromByteCount: 2_000_000))")
    }

    func testCountLineWhileListingReportsFoundSoFar() {
        var p = IntegrityProgress(phase: "x", noun: "photos")
        XCTAssertNil(p.countLine)
        p.found = 0
        XCTAssertNil(p.countLine)
        p.found = 1200
        XCTAssertEqual(p.countLine, "Found \(Int64(1200).formatted()) photos so far…")
    }

    func testEstimateLineOnlyWhileTotalUnknown() {
        var p = IntegrityProgress(phase: "x", noun: "files")
        p.estimate = 120_000
        XCTAssertEqual(p.estimateLine, "About \(Int64(120_000).formatted()) files last time")
        p.totalIsFinal = true
        XCTAssertNil(p.estimateLine)
        p.totalIsFinal = false
        p.estimate = 0
        XCTAssertNil(p.estimateLine)
    }

    func testRemainingNeedsRealElapsedTimeAndMidProgress() {
        var p = IntegrityProgress(phase: "x")
        p.totalIsFinal = true
        p.total = 100
        p.done = 50
        p.startedAt = Date()
        XCTAssertNil(p.remaining, "no estimate before 5s of real elapsed time")
        p.startedAt = Date(timeIntervalSinceNow: -100)
        let remaining = try! XCTUnwrap(p.remaining)
        XCTAssertEqual(remaining, 100, accuracy: 2)
        p.done = 1  // 1% < 3% threshold
        XCTAssertNil(p.remaining)
        p.done = 100  // finished
        XCTAssertNil(p.remaining)
    }

    func testCompareWithKnownTotalIsFinal() {
        let start = Date(timeIntervalSince1970: 1000)
        let p = IntegrityProgress.compare(checks: 30, totalChecks: 31, knownTotal: 120, noun: "files", startedAt: start)
        XCTAssertTrue(p.totalIsFinal)
        XCTAssertEqual(p.done, 30)
        XCTAssertEqual(p.total, 120)
        XCTAssertEqual(p.fraction, 0.25)
        XCTAssertEqual(p.startedAt, start)
        XCTAssertEqual(p.phase, "Comparing files")
    }

    func testCompareWithoutKnownTotalIsIndeterminate() {
        let p = IntegrityProgress.compare(checks: 30, totalChecks: 31, knownTotal: nil, noun: "files", startedAt: Date())
        XCTAssertFalse(p.totalIsFinal)
        XCTAssertNil(p.fraction)
        XCTAssertEqual(p.found, 31)
        let zero = IntegrityProgress.compare(checks: 1, totalChecks: 2, knownTotal: 0, noun: "files", startedAt: Date())
        XCTAssertFalse(zero.totalIsFinal, "a zero known total is not a usable total")
    }

    // MARK: Totals cache

    func testTotalsCacheRoundTripAndIgnoresNonPositive() {
        let id = UUID()
        defer { UserDefaults.standard.removeObject(forKey: "integrity.lastItemCount.\(id.uuidString)") }
        XCTAssertNil(IntegrityTotalsCache.get(id))
        IntegrityTotalsCache.set(id, 0)
        XCTAssertNil(IntegrityTotalsCache.get(id))
        IntegrityTotalsCache.set(id, -4)
        XCTAssertNil(IntegrityTotalsCache.get(id))
        IntegrityTotalsCache.set(id, 4242)
        XCTAssertEqual(IntegrityTotalsCache.get(id), 4242)
    }

    // MARK: Issues & reports

    func testIssueKindTitles() {
        XCTAssertEqual(IntegrityIssue.Kind.missing.title, "Missing")
        XCTAssertEqual(IntegrityIssue.Kind.sizeMismatch.title, "Wrong size")
        XCTAssertEqual(IntegrityIssue.Kind.contentMismatch.title, "Different content")
        XCTAssertEqual(IntegrityIssue.Kind.unreadable.title, "Could not check")
        XCTAssertEqual(IntegrityIssue.Kind.sidecarMissing.title, "Metadata missing")
    }

    private func report(issues: [IntegrityIssue] = [], dropped: Int = 0, failure: String? = nil) -> IntegrityReport {
        IntegrityReport(syncID: UUID(), syncName: "S", isPhotos: false, startedAt: Date(),
                        issues: issues, droppedIssues: dropped, failure: failure)
    }

    func testReportCleanOnlyWhenNothingOpenDroppedOrFailed() {
        XCTAssertTrue(report().isClean)
        XCTAssertFalse(report(failure: "boom").isClean)
        XCTAssertFalse(report(dropped: 1).isClean)
        let open = IntegrityIssue(kind: .missing, path: "a", detail: "")
        XCTAssertFalse(report(issues: [open]).isClean)
        var repaired = open
        repaired.repaired = true
        let r = report(issues: [repaired])
        XCTAssertTrue(r.isClean, "repaired rows no longer count")
        XCTAssertTrue(r.openIssues.isEmpty)
    }

    func testTotalProblemCountIncludesDroppedRows() {
        var fixed = IntegrityIssue(kind: .missing, path: "x", detail: "")
        fixed.repaired = true
        let r = report(issues: [fixed,
                                IntegrityIssue(kind: .sizeMismatch, path: "y", detail: ""),
                                IntegrityIssue(kind: .contentMismatch, path: "z", detail: "")],
                       dropped: 7)
        XCTAssertEqual(r.openIssues.count, 2)
        XCTAssertEqual(r.totalProblemCount, 9)
        XCTAssertEqual(IntegrityReport.issueCap, 5000)
    }

    func testReportCodableRoundTrip() throws {
        var issue = IntegrityIssue(kind: .sidecarMissing, path: "2024/a.heic", detail: "d", localIdentifier: "L/1")
        issue.repaired = true
        var r = report(issues: [issue], dropped: 2, failure: "partial")
        r.checked = 99
        r.repairState = .finished
        r.wasScheduled = true
        let data = try JSONEncoder().encode(r)
        let back = try JSONDecoder().decode(IntegrityReport.self, from: data)
        XCTAssertEqual(back, r)
        XCTAssertEqual(back.issues.first?.localIdentifier, "L/1")
    }

    // MARK: Photos collector & repair plan

    func testPhotosCollectorAccumulatesInOrder() async {
        let c = PhotosIntegrityCollector()
        await c.add([IntegrityIssue(kind: .missing, path: "a", detail: "")])
        await c.add([IntegrityIssue(kind: .unreadable, path: "b", detail: ""),
                     IntegrityIssue(kind: .missing, path: "c", detail: "")])
        let all = await c.all()
        XCTAssertEqual(all.map(\.path), ["a", "b", "c"])
    }

    func testRepairPlanNormalizesAndRoutesByKind() {
        let issues = [
            IntegrityIssue(kind: .missing, path: "2024/06/IMG_0001.HEIC", detail: ""),
            IntegrityIssue(kind: .sizeMismatch, path: "2024/06/IMG_0002.JPG", detail: ""),
            IntegrityIssue(kind: .contentMismatch, path: "2024/06/IMG_0003.JPG", detail: ""),
            IntegrityIssue(kind: .sidecarMissing, path: "2024/06/IMG_0004.HEIC", detail: ""),
            IntegrityIssue(kind: .unreadable, path: "2024/06/IMG_0005.HEIC", detail: ""),
        ]
        let plan = SyncIntegrityService.repairPlan(for: issues)
        XCTAssertEqual(plan.missing, [
            "2024/06/img_0001.heic",
            DestinationSidecarKey.key(forLowercasedPath: "2024/06/img_0004.heic"),
        ])
        XCTAssertEqual(plan.wrongSize, ["2024/06/img_0002.jpg", "2024/06/img_0003.jpg"])
        XCTAssertTrue(plan.missing.contains { DestinationSidecarKey.isMarker($0) })
    }

    func testRepairPlanNormalizesUnicodeToPrecomposedLowercase() {
        let decomposed = "Cafe\u{0301}.JPG"
        let plan = SyncIntegrityService.repairPlan(for: [IntegrityIssue(kind: .missing, path: decomposed, detail: "")])
        XCTAssertEqual(plan.missing, ["caf\u{00E9}.jpg"])
    }

    // MARK: supports

    func testSupportsCopySyncAndPhotosOnly() {
        func make(_ t: ScheduledSync.SyncType) -> ScheduledSync {
            ScheduledSync(name: "n", sourcePath: "/s", sourceRemote: nil, destinationPath: "/d",
                          destinationRemote: nil, syncType: t, triggers: [.manual])
        }
        XCTAssertTrue(SyncIntegrityService.supports(make(.copy)))
        XCTAssertTrue(SyncIntegrityService.supports(make(.sync)))
        XCTAssertTrue(SyncIntegrityService.supports(make(.photosBackup)))
        XCTAssertFalse(SyncIntegrityService.supports(make(.move)), "a move leaves nothing at the source to compare")
        XCTAssertFalse(SyncIntegrityService.supports(make(.bisync)))
    }
}
