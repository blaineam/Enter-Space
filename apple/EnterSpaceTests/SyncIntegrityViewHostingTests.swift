//
//  SyncIntegrityViewHostingTests.swift
//  EnterSpaceTests
//
//  Hosts the per-sync integrity screen over an isolated service (its own temp
//  report file) in every state: never checked, running with each kind of
//  progress, a clean report, failed, findings in every kind with the 100-row
//  cap, a repaired report, history of several checks, and each sync type's
//  schedule section. Plus the pure pieces: the summary headline and the time
//  formatters.
//
//  Rendered, not clicked: the buttons call the service, which the service
//  tests cover.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class SyncIntegrityViewHostingTests: SyncUIHostingCase {

    private var service: SyncIntegrityService!
    private var reportDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        reportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-integrity-view-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: reportDir, withIntermediateDirectories: true)
        service = SyncIntegrityService(storeURL: reportDir.appendingPathComponent("r.json"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: reportDir)
        service = nil
        try await super.tearDown()
    }

    // MARK: Fixtures

    private func report(for sync: ScheduledSync, issues: [IntegrityIssue] = [], dropped: Int = 0,
                        failure: String? = nil, checked: Int = 120, offset: TimeInterval = 0,
                        scheduled: Bool = false, repair: IntegrityReport.RepairState = .notStarted) -> IntegrityReport {
        var r = IntegrityReport(syncID: sync.id, syncName: sync.name, isPhotos: sync.syncType == .photosBackup,
                                startedAt: Self.t0.addingTimeInterval(offset))
        r.finishedAt = Self.t0.addingTimeInterval(offset + 60)
        r.checked = checked
        r.issues = issues
        r.droppedIssues = dropped
        r.failure = failure
        r.wasScheduled = scheduled
        r.repairState = repair
        return r
    }

    private func issue(_ kind: IntegrityIssue.Kind, _ path: String, repaired: Bool = false) -> IntegrityIssue {
        var i = IntegrityIssue(kind: kind, path: path, detail: "detail for \(path)")
        i.repaired = repaired
        return i
    }

    private func host(_ sync: ScheduledSync) {
        ScheduledSyncManager.shared.scheduledSyncs = [sync]
        let h = hosted(SyncIntegrityView(syncID: sync.id, service: service), size: size)
        XCTAssertTrue(h.didRender, sync.name)
        h.tearDown()
    }

    // MARK: Screen states

    func testNeverCheckedShowsTheCheckNowState() {
        host(Self.sync("Docs", type: .copy))
    }

    func testMissingSyncStillRenders() {
        let h = hosted(SyncIntegrityView(syncID: UUID(), service: service), size: size)
        XCTAssertTrue(h.didRender)
        h.tearDown()
    }

    func testMoveAndBisyncExplainWhyTheyCannotBeChecked() {
        host(Self.sync("Moves", type: .move))
        host(Self.sync("Two-way", type: .bisync))
    }

    func testRunningSyncDisablesTheButtons() {
        let sync = Self.sync("Busy", type: .copy)
        service.seedForTesting(reports: [report(for: sync, issues: [issue(.missing, "a")])])
        ScheduledSyncManager.shared.activeExecutions = [Self.execution(for: sync, status: .running)]
        host(sync)
    }

    func testEveryProgressShapeRenders() {
        let sync = Self.sync("Checking", type: .copy)
        let shapes: [IntegrityProgress] = {
            var determinate = IntegrityProgress(phase: "Comparing files", done: 40, total: 100, totalIsFinal: true, noun: "files")
            determinate.startedAt = Date(timeIntervalSinceNow: -120)
            determinate.detail = "Sending a.bin"
            var bytes = IntegrityProgress(phase: "Re-sending", done: 1_000, total: 4_000, totalIsFinal: true, noun: "files")
            bytes.unit = .bytes
            var listing = IntegrityProgress(phase: "Counting files", noun: "files")
            listing.found = 5_000
            listing.estimate = 120_000
            var hours = IntegrityProgress(phase: "Comparing files", done: 10, total: 100, totalIsFinal: true, noun: "files")
            hours.startedAt = Date(timeIntervalSinceNow: -7_200)
            return [determinate, bytes, listing, hours, IntegrityProgress(phase: "Preparing")]
        }()
        for p in shapes {
            service.seedForTesting(activity: [sync.id: p.phase], progress: [sync.id: p])
            host(sync)
        }
        // Busy with no progress record falls back to a bare phase.
        service.seedForTesting(activity: [sync.id: "Starting"], progress: [:])
        host(sync)
        // Cancelling disables the cancel button.
        service.seedForTesting(activity: [sync.id: "Cancelling…"], cancelling: [sync.id])
        host(sync)
    }

    func testCleanReportRenders() {
        let sync = Self.sync("Clean", type: .sync)
        service.seedForTesting(reports: [report(for: sync)])
        host(sync)
    }

    func testFailedReportWithoutRowsRendersTheFailure() {
        let sync = Self.sync("Failed", type: .copy)
        service.seedForTesting(reports: [report(for: sync, failure: "The remote is offline")])
        host(sync)
    }

    func testFindingsListEveryKindWithTheRowCap() {
        let sync = Self.sync("Findings", type: .copy)
        let many = (0..<130).map { issue(.missing, "dir/file\($0).txt", repaired: $0 % 2 == 0) }
        let rows = many + [issue(.sizeMismatch, "s.bin"), issue(.contentMismatch, "c.bin"),
                           issue(.sidecarMissing, "IMG.heic"), issue(.unreadable, "locked.db"),
                           issue(.sizeMismatch, "done.bin", repaired: true)]
        service.seedForTesting(reports: [report(for: sync, issues: rows, dropped: 17)])
        host(sync)
    }

    func testPartiallyRepairedAndFullyRepairedReports() {
        let sync = Self.sync("Repaired", type: .copy)
        service.seedForTesting(reports: [report(for: sync, issues: [issue(.missing, "a", repaired: true),
                                                                    issue(.contentMismatch, "b")],
                                                repair: .finished)])
        host(sync)
        service.seedForTesting(reports: [report(for: sync, issues: [issue(.missing, "a", repaired: true)],
                                                repair: .finished)])
        host(sync)
        service.seedForTesting(reports: [report(for: sync, issues: [issue(.missing, "a")], repair: .running)])
        host(sync)
    }

    func testHistoryListsEarlierChecks() {
        let sync = Self.sync("History", type: .copy)
        service.seedForTesting(reports: [
            report(for: sync, issues: [issue(.missing, "a")], offset: 0),
            report(for: sync, offset: -86_400, scheduled: true),
            report(for: sync, issues: [issue(.missing, "x")], offset: -172_800, scheduled: true),
            report(for: sync, failure: "boom", offset: -259_200),
        ])
        host(sync)
    }

    func testScheduleSectionPerSyncType() {
        var photos = Self.sync("Photos", type: .photosBackup, source: "")
        photos.maintenance = SyncMaintenance(fullBackupEveryHours: 168, integrityCheckEveryHours: 24, autoRepair: true)
        host(photos)
        var copy = Self.sync("Copy", type: .copy)
        copy.maintenance = SyncMaintenance(integrityCheckEveryHours: 72)
        host(copy)
        host(Self.sync("Sync", type: .sync))
    }

    // MARK: Pure pieces

    func testHeadlineForEveryState() {
        let sync = Self.sync("Docs", type: .copy)
        let now = Self.t0.addingTimeInterval(7_200)

        let busy = SyncIntegrityView.headline(busy: true, syncName: "Docs", report: nil, now: now)
        XCTAssertEqual(busy.title, "Checking Docs")
        XCTAssertEqual(SyncIntegrityView.headline(busy: true, syncName: nil, report: nil, now: now).title, "Checking")

        let none = SyncIntegrityView.headline(busy: false, syncName: "Docs", report: nil, now: now)
        XCTAssertEqual(none.title, "Not checked yet")

        let failed = SyncIntegrityView.headline(busy: false, syncName: "Docs",
                                                report: report(for: sync, failure: "no route"), now: now)
        XCTAssertEqual(failed.title, "The check couldn't finish")
        XCTAssertEqual(failed.detail, "no route")

        let clean = SyncIntegrityView.headline(busy: false, syncName: "Docs", report: report(for: sync, checked: 1_200), now: now)
        XCTAssertEqual(clean.title, "Everything is where it should be")
        XCTAssertTrue(clean.detail?.hasPrefix("\(1_200.formatted()) files checked · ") == true, clean.detail ?? "")
        XCTAssertFalse(clean.detail?.contains("repaired") ?? true)

        let repairedClean = SyncIntegrityView.headline(
            busy: false, syncName: "Docs",
            report: report(for: sync, issues: [issue(.missing, "a", repaired: true)], checked: 0, repair: .finished), now: now)
        XCTAssertTrue(repairedClean.detail?.hasSuffix(" · repaired") == true, repairedClean.detail ?? "")
        XCTAssertFalse(repairedClean.detail?.contains("files checked") ?? true, "no count line when the engine gave none")

        let one = SyncIntegrityView.headline(busy: false, syncName: "Docs",
                                             report: report(for: sync, issues: [issue(.missing, "a")]), now: now)
        XCTAssertEqual(one.title, "1 item missing or wrong")
        let many = SyncIntegrityView.headline(busy: false, syncName: "Docs",
                                              report: report(for: sync, issues: [issue(.missing, "a")], dropped: 1_999), now: now)
        XCTAssertEqual(many.title, "\(2_000.formatted()) items missing or wrong")

        var unfinished = report(for: sync, issues: [issue(.missing, "a")])
        unfinished.finishedAt = nil
        XCTAssertTrue(SyncIntegrityView.headline(busy: false, syncName: "Docs", report: unfinished, now: now)
            .detail?.hasSuffix("just now") == true)
    }

    func testClockAndTimeLeftFormatting() {
        XCTAssertEqual(SyncIntegrityView.clock(0), "0:00")
        XCTAssertEqual(SyncIntegrityView.clock(75), "1:15")
        XCTAssertEqual(SyncIntegrityView.clock(3_725), "1:02:05")
        XCTAssertEqual(SyncIntegrityView.clock(-5), "0:00")
        XCTAssertTrue(SyncIntegrityView.timeLeft(30).hasSuffix(" left"))
        XCTAssertTrue(SyncIntegrityView.timeLeft(300).contains("5"))
        XCTAssertTrue(SyncIntegrityView.timeLeft(7_300).contains("2"))
        XCTAssertTrue(SyncIntegrityView.timeLeft(0.2).hasSuffix(" left"))
    }

    func testScheduleFooterMentionsFullBackupsOnlyForPhotos() {
        let photos = Self.sync("P", type: .photosBackup, source: "")
        let copy = Self.sync("C", type: .copy)
        XCTAssertTrue(SyncIntegrityView.scheduleFooter(for: photos).contains("full backup"))
        XCTAssertFalse(SyncIntegrityView.scheduleFooter(for: copy).contains("full backup"))
        XCTAssertTrue(SyncIntegrityView.scheduleFooter(for: copy).contains("Checks only read."))
    }

    func testRelativeDateReadsInWords() {
        let text = SyncIntegrityView.relative(Self.t0, now: Self.t0.addingTimeInterval(7_200))
        XCTAssertFalse(text.isEmpty)
        XCTAssertTrue(text.contains("2"), text)
    }
}
