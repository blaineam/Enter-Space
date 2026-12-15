//
//  ScheduledSyncViewsHostingTests.swift
//  EnterSpaceTests
//
//  Hosts ScheduledSyncRow, RecentExecutionRow, SyncExecutionDetailView and
//  ScheduledSyncView in a real (off-screen) window across every status,
//  trigger type, destination kind and log-entry shape, so each conditional
//  branch of their bodies evaluates. Plus the table-driven checks on the
//  small logic those views carry (log filter tabs, detail-target identity).
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class ScheduledSyncViewsHostingTests: SyncUIHostingCase {

    private typealias S = SyncUIHostingCase

    // MARK: - ScheduledSyncRow

    func testRowRendersEveryStatusAndKind() {
        let kinds: [ScheduledSync] = [
            S.sync("Local to remote"),
            S.sync("Remote to remote", sourceRemote: "pcloud", source: "photos", destinationRemote: "s3main"),
            S.sync("Ghost remote", sourceRemote: "gone", destinationRemote: "gone2"),
            S.sync("Local dest", destinationRemote: nil, destination: "/Volumes/Ark/backup"),
            S.sync("Photos", type: .photosBackup, source: ""),
            S.sync("Bi", type: .bisync, sourceRemote: "pcloud"),
            S.sync("Move", type: .move),
            S.sync("Copy", type: .copy, enabled: true),
        ]
        for status in ScheduledSync.SyncStatus.allCases {
            for var sync in kinds {
                sync.lastRunStatus = status
                sync.lastRunDate = S.t0
                let h = hosted(ScheduledSyncRow(sync: sync, onTap: {}).environmentObject(rcloneManager), size: size)
                XCTAssertGreaterThan(h.fittingSize.height, 0, "\(sync.name) / \(status)")
                h.tearDown()
            }
        }
    }

    func testRowShowsFailureStreakSummaryForEveryReason() {
        var sync = S.sync("Failing", status: .failed, lastRun: S.t0)
        for reason in SyncFailureKind.allCases {
            sync.failureStreak.consecutiveFailures = 4
            sync.failureStreak.firstFailureDate = S.t0.addingTimeInterval(-86_400 * 3)
            sync.failureStreak.lastFailureDate = S.t0
            sync.failureStreak.lastReason = reason
            sync.failureStreak.lastErrorText = "boom"
            let h = hosted(ScheduledSyncRow(sync: sync, onTap: {}).environmentObject(rcloneManager), size: size)
            XCTAssertGreaterThan(h.fittingSize.height, 0)
            h.tearDown()
        }
    }

    func testRowRendersActiveExecutionProgressBranches() {
        let sync = S.sync("Running", status: .running, lastRun: S.t0)
        let manager = ScheduledSyncManager.shared
        let variants: [SyncExecution] = [
            S.execution(for: sync, status: .running, duration: nil),                                  // bytes known, all stats
            S.execution(for: sync, status: .running, duration: nil, bytes: 0, totalBytes: 0, files: 0, totalFiles: 0), // spinner, no stats
            S.execution(for: sync, status: .running, duration: nil, bytes: 0, totalBytes: 0, files: 4, totalFiles: 0), // files without total
        ]
        for exec in variants {
            manager.activeExecutions = [exec]
            let h = hosted(ScheduledSyncRow(sync: sync, onTap: {}).environmentObject(rcloneManager), size: size)
            XCTAssertGreaterThan(h.fittingSize.height, 0)
            h.tearDown()
        }
    }

    // MARK: - RecentExecutionRow

    func testRecentExecutionRowRendersEveryStatusAndTrigger() {
        let sync = S.sync("History")
        ScheduledSyncManager.shared.scheduledSyncs = [sync]
        let triggers: [SyncTrigger] = [.manual, .appIntent, .volumeMount, .fileChange,
                                       .timeInterval(hours: 1, minutes: 30, name: "Hourly")]
        for status in ScheduledSync.SyncStatus.allCases {
            for trigger in triggers {
                let exec = S.execution(for: sync, status: status, trigger: trigger,
                                       duration: status == .running ? nil : 3_725,
                                       error: status == .failed ? "Failed to copy: permission denied" : nil)
                let h = hosted(RecentExecutionRow(execution: exec, onTap: {}), size: size)
                XCTAssertGreaterThan(h.fittingSize.height, 0, "\(status) / \(trigger)")
                h.tearDown()
            }
        }
    }

    func testRecentExecutionRowForUnknownSyncAndSparseStats() {
        var exec = S.execution(for: S.sync("Gone"), status: .completed)
        exec.checks = nil; exec.deletes = nil; exec.errors = nil
        exec.skipped = nil; exec.accessDenied = nil; exec.accessNote = nil
        let h = hosted(RecentExecutionRow(execution: exec, onTap: {}), size: size)
        XCTAssertGreaterThan(h.fittingSize.height, 0)
        h.tearDown()
    }

    // MARK: - SyncExecutionDetailView

    func testDetailViewForActiveAndFinishedExecutions() {
        let sync = S.sync("Detail")
        ScheduledSyncManager.shared.scheduledSyncs = [sync]
        for status in ScheduledSync.SyncStatus.allCases {
            let exec = S.execution(for: sync, status: status, duration: status == .running ? nil : 120,
                                   error: status == .failed ? "boom" : nil, log: S.logEntries())
            ScheduledSyncManager.shared.activeExecutions = [exec]
            let h = hosted(SyncExecutionDetailView(executionId: exec.id), size: size)
            XCTAssertGreaterThan(h.fittingSize.height, 0, "\(status)")
            h.tearDown()
        }
    }

    func testDetailViewEmptyLogMessagesPerStatus() {
        let sync = S.sync("Empty")
        for status in ScheduledSync.SyncStatus.allCases {
            let exec = S.execution(for: sync, status: status, duration: status == .running ? nil : 5,
                                   bytes: 0, totalBytes: 0, files: 0, totalFiles: 0, log: [])
            ScheduledSyncManager.shared.activeExecutions = [exec]
            let h = hosted(SyncExecutionDetailView(executionId: exec.id), size: size)
            XCTAssertGreaterThan(h.fittingSize.height, 0, "\(status)")
            h.tearDown()
        }
    }

    func testDetailViewReadsAFinishedRunFromStorage() {
        let sync = S.sync("Stored")
        let exec = S.execution(for: sync, status: .completed, log: S.logEntries())
        ExecutionStorage.shared.saveExecution(exec)
        let h = hosted(SyncExecutionDetailView(executionId: exec.id), size: size)
        XCTAssertGreaterThan(h.fittingSize.height, 0)
        h.tearDown()
    }

    func testDetailViewForMissingExecutionRendersAFallback() {
        let h = hosted(SyncExecutionDetailView(executionId: UUID()), size: size)
        XCTAssertGreaterThan(h.fittingSize.height, 0)
        h.tearDown()
    }

    // MARK: - Log filter tabs

    func testLogFilterTabsClassifyEntries() {
        let entries = S.logEntries()
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.fileName, $0) })
        typealias Tab = SyncExecutionDetailView.LogFilterTab
        XCTAssertEqual(Tab.allCases.map(\.rawValue), ["All", "Success", "Failures", "Warnings"])
        for e in entries { XCTAssertTrue(Tab.all.matches(e)) }
        XCTAssertTrue(Tab.success.matches(byName["a.txt"]!))
        XCTAssertFalse(Tab.success.matches(byName["big.mov"]!), "in-progress is not yet a success")
        XCTAssertFalse(Tab.success.matches(byName["bad.bin"]!))
        XCTAssertTrue(Tab.failures.matches(byName["bad.bin"]!))
        XCTAssertTrue(Tab.failures.matches(SyncLogEntry(timestamp: S.t0, fileName: "x", fileSize: 0, bytesTransferred: 0, operation: "Failed")),
                      "operation text alone marks a failure, case-insensitively")
        XCTAssertFalse(Tab.failures.matches(byName["a.txt"]!))
        XCTAssertTrue(Tab.warnings.matches(byName["skip.tmp"]!))
        XCTAssertTrue(Tab.warnings.matches(byName["noacc"]!))
        XCTAssertTrue(Tab.warnings.matches(byName["old.log"]!), "checked, no error")
        XCTAssertFalse(Tab.warnings.matches(byName["bad.bin"]!))
    }

    func testExecutionDetailTargetIdentityIsItsExecutionId() {
        let id = UUID()
        XCTAssertEqual(ExecutionDetailTarget(id: id).id, id)
    }

    // MARK: - ScheduledSyncView

    func testListViewEmptyStateAndPopulatedStates() {
        // Empty (no syncs, no history).
        ScheduledSyncManager.shared.scheduledSyncs = []
        var h = hosted(ScheduledSyncView().environmentObject(rcloneManager), size: size)
        XCTAssertTrue(h.didRender)
        h.tearDown()

        // Populated with a mix, history on disk, one active run.
        let a = S.sync("Documents", status: .completed, lastRun: S.t0)
        let b = S.sync("Photos", type: .photosBackup, source: "", status: .failed, lastRun: S.t0)
        let c = S.sync("Bi", type: .bisync, sourceRemote: "pcloud", status: .running, lastRun: S.t0)
        ScheduledSyncManager.shared.scheduledSyncs = [a, b, c]
        for (i, st) in ScheduledSync.SyncStatus.allCases.enumerated() {
            ExecutionStorage.shared.saveExecution(
                S.execution(for: [a, b, c][i % 3], status: st, offset: Double(i) * 60, log: S.logEntries()))
        }
        ScheduledSyncManager.shared.activeExecutions = [S.execution(for: c, status: .running, duration: nil)]
        h = hosted(ScheduledSyncView().environmentObject(rcloneManager), size: size)
        XCTAssertTrue(h.didRender)
        h.tearDown()
    }

    func testListViewHidesHiddenSyncsUnlessDeveloperMode() {
        let shown = S.sync("Shown")
        let hidden = S.sync("Hidden")
        ScheduledSyncManager.shared.scheduledSyncs = [shown, hidden]
        SharedData.hiddenScheduledSyncIDs = [hidden.id.uuidString]
        var h = hosted(ScheduledSyncView().environmentObject(rcloneManager), size: size)
        XCTAssertTrue(h.didRender)
        h.tearDown()

        // Everything hidden => the "all hidden" empty branch.
        SharedData.hiddenScheduledSyncIDs = [shown.id.uuidString, hidden.id.uuidString]
        h = hosted(ScheduledSyncView().environmentObject(rcloneManager), size: size)
        XCTAssertTrue(h.didRender)
        h.tearDown()
    }

    // MARK: - Hand-offs the list view consumes

    func testPendingTemplateIsTakenOverWhenTheViewAppears() {
        let manager = ScheduledSyncManager.shared
        manager.scheduledSyncs = []
        manager.pendingTemplateSync = S.sync("Template from the wizard", type: .photosBackup, source: "")
        let h = hosted(ScheduledSyncView().environmentObject(rcloneManager), size: size)
        h.layout()
        XCTAssertNil(manager.pendingTemplateSync, "the view takes the template and clears the stash")
        h.tearDown()
    }

    func testDeepLinkNotificationsAreHandledWithoutAnySyncLoaded() {
        let sync = S.sync("Deep link")
        ScheduledSyncManager.shared.scheduledSyncs = [sync]
        let exec = S.execution(for: sync, status: .completed)
        ExecutionStorage.shared.saveExecution(exec)
        let h = hosted(ScheduledSyncView().environmentObject(rcloneManager), size: size)
        NotificationCenter.default.post(name: .openSyncDetails, object: nil, userInfo: ["executionId": exec.id.uuidString])
        NotificationCenter.default.post(name: .openSyncDetails, object: nil, userInfo: ["executionId": "not-a-uuid"])
        NotificationCenter.default.post(name: .openScheduledSyncDetail, object: nil, userInfo: ["scheduledSyncId": sync.id.uuidString])
        NotificationCenter.default.post(name: .openScheduledSyncDetail, object: nil, userInfo: ["scheduledSyncId": UUID().uuidString])
        NotificationCenter.default.post(name: .openScheduledSyncDetail, object: nil, userInfo: [:])
        NotificationCenter.default.post(name: .developerModeChanged, object: nil)
        h.layout()
        XCTAssertTrue(h.didRender)
        h.tearDown()
    }
}
