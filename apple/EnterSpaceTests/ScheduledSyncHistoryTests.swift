//
//  ScheduledSyncHistoryTests.swift
//  EnterSpaceTests
//
//  The run-history half of ScheduledSyncManager against a temp executions
//  folder (`ExecutionStorage.directoryOverride`): the launch-time sweep that
//  closes out runs a dead process left marked running, the storage round trip
//  and its newest-first ordering, and the fictional demo syncs. Nothing here
//  saves the sync list, so the owner's persisted syncs are never touched.
//

import XCTest
@testable import EnterSpace

@MainActor
final class ScheduledSyncHistoryTests: SyncUIHostingCase {

    private typealias S = SyncUIHostingCase

    func testLaunchSweepClosesOutRunningAndPendingRunsOnly() {
        let sync = S.sync("Sweep")
        let running = S.execution(for: sync, status: .running, offset: 0, duration: nil)
        let pending = S.execution(for: sync, status: .pending, offset: 60, duration: nil)
        let done = S.execution(for: sync, status: .completed, offset: 120)
        let failed = S.execution(for: sync, status: .failed, offset: 180, error: "boom")
        for e in [running, pending, done, failed] { ExecutionStorage.shared.saveExecution(e) }

        let now = S.t0.addingTimeInterval(10_000)
        ScheduledSyncManager.shared.reconcileOrphanedExecutionsAtLaunch(now: now)

        let byID = Dictionary(uniqueKeysWithValues: ExecutionStorage.shared.loadAllExecutions().map { ($0.id, $0) })
        XCTAssertEqual(byID.count, 4)
        for id in [running.id, pending.id] {
            let e = byID[id]
            XCTAssertEqual(e?.status, .interrupted)
            XCTAssertEqual(e?.endDate, now, "an open run is closed at the sweep time")
            XCTAssertTrue(e?.errorMessage?.contains("interrupted") == true)
        }
        XCTAssertEqual(byID[done.id]?.status, .completed)
        XCTAssertEqual(byID[failed.id]?.status, .failed)
        XCTAssertEqual(byID[failed.id]?.errorMessage, "boom", "finished runs keep their own message")
    }

    func testLaunchSweepKeepsAnExistingEndDateAndIsIdempotent() {
        let sync = S.sync("Sweep2")
        var odd = S.execution(for: sync, status: .running, duration: 30)   // already has an end date
        odd.progress = 7                                                    // out-of-range progress is clamped
        ExecutionStorage.shared.saveExecution(odd)
        let now = S.t0.addingTimeInterval(99_999)
        ScheduledSyncManager.shared.reconcileOrphanedExecutionsAtLaunch(now: now)
        let first = ExecutionStorage.shared.loadExecution(id: odd.id)
        XCTAssertEqual(first?.status, .interrupted)
        XCTAssertEqual(first?.endDate, odd.endDate)
        XCTAssertEqual(first?.progress, 1.0)
        ScheduledSyncManager.shared.reconcileOrphanedExecutionsAtLaunch(now: now.addingTimeInterval(5))
        XCTAssertEqual(ExecutionStorage.shared.loadExecution(id: odd.id)?.errorMessage, first?.errorMessage)
    }

    func testSweepWithNothingOpenChangesNothing() {
        let sync = S.sync("Quiet")
        let done = S.execution(for: sync, status: .completed)
        ExecutionStorage.shared.saveExecution(done)
        ScheduledSyncManager.shared.reconcileOrphanedExecutionsAtLaunch(now: S.t0)
        XCTAssertEqual(ExecutionStorage.shared.loadAllExecutions().map(\.status), [.completed])
    }

    func testStorageRoundTripsLogEntriesAndSortsNewestFirst() {
        let sync = S.sync("Order")
        let old = S.execution(for: sync, status: .completed, offset: 0, log: S.logEntries())
        let mid = S.execution(for: sync, status: .failed, offset: 3_600, error: "x")
        let new = S.execution(for: sync, status: .running, offset: 7_200, duration: nil)
        for e in [mid, old, new] { ExecutionStorage.shared.saveExecution(e) }
        let all = ExecutionStorage.shared.loadAllExecutions()
        XCTAssertEqual(all.map(\.id), [new.id, mid.id, old.id])
        XCTAssertEqual(ExecutionStorage.shared.loadExecution(id: old.id)?.logEntries.count, S.logEntries().count)
        XCTAssertEqual(ExecutionStorage.shared.loadExecution(id: old.id)?.skipped, 3)
        ExecutionStorage.shared.deleteExecution(id: mid.id)
        XCTAssertNil(ExecutionStorage.shared.loadExecution(id: mid.id))
        XCTAssertEqual(ExecutionStorage.shared.loadAllExecutions().count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: execDir.path), "the override directory is the one in use")
    }

    func testFileChangeRunsCollapseToOnePerSyncPerDay() {
        let sync = S.sync("Watcher", triggers: [.fileChange])
        let a = S.execution(for: sync, status: .completed, trigger: .fileChange, offset: 0)
        let b = S.execution(for: sync, status: .completed, trigger: .fileChange, offset: 600)
        ExecutionStorage.shared.saveExecution(a)
        ExecutionStorage.shared.saveExecution(b)
        XCTAssertEqual(ExecutionStorage.shared.loadAllExecutions().map(\.id), [b.id],
                       "a busy watcher keeps one record a day, the newest")
        let manual = S.execution(for: sync, status: .completed, trigger: .manual, offset: 900)
        ExecutionStorage.shared.saveExecution(manual)
        XCTAssertEqual(ExecutionStorage.shared.loadAllExecutions().count, 2)
    }

    func testDemoSyncsAreFictionalAndDistinct() {
        let demo = ScheduledSyncManager.demoSyncs()
        XCTAssertEqual(demo.count, 3)
        XCTAssertEqual(Set(demo.map(\.id)).count, 3)
        XCTAssertEqual(Set(demo.map(\.syncType)), [.copy, .sync, .bisync])
        XCTAssertTrue(demo.allSatisfy { $0.lastRunStatus == .completed })
        XCTAssertFalse(demo.contains { $0.sourcePath.contains("/Users/") || $0.destinationPath.contains("/Users/") },
                       "screenshot data carries no real paths")
    }

    func testIdleManagerReportsNoActiveBytesAndNothingRunning() {
        let manager = ScheduledSyncManager.shared
        XCTAssertEqual(manager.snapshotActiveBytes(), 0)
        XCTAssertFalse(manager.isRunning(syncID: UUID()))
    }
}
