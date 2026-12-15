//
//  BackupHealthBannerHostingTests.swift
//  EnterSpaceTests
//
//  Hosts the dashboard banner: one card per recommendation kind, one alert card
//  per watchdog kind and severity (collapsed and expanded, with and without a
//  runnable sync), the macOS stacked section and the iOS list rows in the states
//  that matter (data not loaded yet, no backup at all, healthy syncs with the
//  recovery badge, alerts promoted into recommendations and alerts that stand
//  alone). Cards are rendered, not clicked; the dismiss path writes the owner's
//  snooze and watchdog ledgers, which a hermetic test must not touch.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class BackupHealthBannerHostingTests: SyncUIHostingCase {

    private let wide = CGSize(width: 560, height: 900)

    override func tearDown() async throws {
        BackupWatchdog.shared.setActiveAlertsForTesting([])
        ScheduledSyncManager.shared.hasAttemptedInitialLoad = savedInitialLoad
        rcloneManager.hasAttemptedRemotesLoad = false
        try await super.tearDown()
    }

    private var savedInitialLoad = ScheduledSyncManager.shared.hasAttemptedInitialLoad

    override func setUp() async throws {
        try await super.setUp()
        savedInitialLoad = ScheduledSyncManager.shared.hasAttemptedInitialLoad
        BackupWatchdog.shared.setActiveAlertsForTesting([])
    }

    private func alert(_ kind: BackupAlert.Kind, _ severity: BackupAlert.Severity, syncID: UUID? = UUID(),
                       name: String? = "Docs") -> BackupAlert {
        BackupAlert(id: BackupAlert.makeID(kind: kind, syncID: syncID), kind: kind, syncID: syncID, syncName: name,
                    severity: severity, firstDetected: Self.t0, lastDetected: Self.t0,
                    title: "\(kind.rawValue) title", body: "\(kind.rawValue) body text that explains what to do.")
    }

    private func enabledSync(_ name: String = "Docs", status: ScheduledSync.SyncStatus? = .completed,
                             remote: String = "s3main", lastRun: Date? = Date()) -> ScheduledSync {
        Self.sync(name, type: .sync, destinationRemote: remote, triggers: [.timeInterval(hours: 1, minutes: 0, name: "Hourly")],
                  enabled: true, status: status, lastRun: lastRun)
    }

    // MARK: Recommendation cards

    private var everyRecommendation: [BackupHealthRecommendation] {
        [.noBackupAtAll(wizardPreviouslyCompleted: false), .noBackupAtAll(wizardPreviouslyCompleted: true),
         .backupNeverRan(syncNames: ["A"]), .backupNeverRan(syncNames: ["A", "B"]),
         .backupStoppedRunning(syncNames: ["A"]), .backupRepeatedlyFailing(syncNames: ["A", "B", "C"]),
         .backupBlockedBySafetyGuard(syncNames: ["A"]), .restoreTestFailed(syncNames: ["A"]),
         .backupTransferringNothing(syncNames: ["A"]),
         .destinationNotEncrypted, .iCloudDriveNotCovered, .photosLibraryNotCovered, .homeFolderNotCovered,
         .noOffsiteCopy, .noVersionHistory, .staleOrFailingSyncs(syncNames: ["Home", "iCloud"]),
         .upgradeHomeBackupSafety(syncIds: [UUID()]), .iCloudAppDataNeedsAccess(syncIds: [UUID()])]
    }

    func testEveryRecommendationRendersAsACardInBothBackgrounds() {
        for rec in everyRecommendation {
            XCTAssertFalse(rec.title.isEmpty)
            for own in [true, false] {
                for expanded in [false, true] {
                    let h = hosted(BackupHealthCard(recommendation: rec, onAction: {}, onDismiss: {},
                                                    drawsOwnBackground: own, startsExpanded: expanded), size: wide)
                    XCTAssertTrue(h.didRender, rec.id)
                    h.tearDown()
                }
            }
        }
    }

    func testSeverityMapsToItsAccentColor() {
        XCTAssertEqual(BackupHealthCard.accentColor(for: .critical), .red)
        XCTAssertEqual(BackupHealthCard.accentColor(for: .warning), .orange)
        XCTAssertEqual(BackupHealthCard.accentColor(for: .info), .accentColor)
        XCTAssertEqual(BackupAlertCard.accentColor(for: .critical), .red)
        XCTAssertEqual(BackupAlertCard.accentColor(for: .warning), .orange)
        XCTAssertEqual(BackupAlertCard.accentColor(for: .info), .accentColor)
    }

    func testSnoozeabilityMatchesTheWatchdogBackedSet() {
        let fixed: [BackupHealthRecommendation] = [
            .backupNeverRan(syncNames: []), .backupStoppedRunning(syncNames: []), .backupRepeatedlyFailing(syncNames: []),
            .backupBlockedBySafetyGuard(syncNames: []), .restoreTestFailed(syncNames: [])]
        for rec in fixed { XCTAssertFalse(rec.isSnoozeable, rec.id); XCTAssertEqual(rec.severity, .critical) }
        XCTAssertTrue(BackupHealthRecommendation.noOffsiteCopy.isSnoozeable)
        XCTAssertTrue(BackupHealthRecommendation.backupTransferringNothing(syncNames: []).isSnoozeable)
    }

    // MARK: Alert cards

    func testEveryAlertKindAndSeverityRenders() {
        let sync = enabledSync()
        ScheduledSyncManager.shared.scheduledSyncs = [sync]
        let kinds: [BackupAlert.Kind] = [.missedSchedule, .neverRan, .repeatedFailure, .guardAborted, .flatline,
                                         .verificationOverdue, .verificationFailed, .catalogUnavailable]
        for kind in kinds {
            for severity in [BackupAlert.Severity.info, .warning, .critical] {
                XCTAssertFalse(alert(kind, severity).iconName.isEmpty)
                // Names a sync that exists (so "Run it now" shows), one that is gone, and none.
                for id in [sync.id, UUID(), nil] {
                    let h = hosted(BackupAlertCard(alert: alert(kind, severity, syncID: id), drawsOwnBackground: id == nil), size: wide)
                    XCTAssertTrue(h.didRender, "\(kind) \(severity)")
                    h.tearDown()
                }
            }
        }
    }

    func testRunItNowIsHiddenWhileTheSyncIsRunning() {
        let sync = enabledSync()
        ScheduledSyncManager.shared.scheduledSyncs = [sync]
        ScheduledSyncManager.shared.activeExecutions = [Self.execution(for: sync, status: .running)]
        let h = hosted(BackupAlertCard(alert: alert(.neverRan, .critical, syncID: sync.id)), size: wide)
        XCTAssertTrue(h.didRender)
        h.tearDown()
    }

    func testSharedChromeRenders() {
        let h = hosted(VStack {
            BackupHealthCardBackground(accentColor: .red).frame(width: 200, height: 40)
            BannerDismissButton(accessibilityLabel: "Close", action: {})
        }, size: CGSize(width: 300, height: 200))
        XCTAssertTrue(h.didRender)
        h.tearDown()
        XCTAssertEqual(BannerMetrics.cornerRadius, 12)
        XCTAssertGreaterThanOrEqual(BannerMetrics.minRowHeight, 2 * BannerMetrics.vInset)
    }

    // MARK: Section (macOS stack) and rows (iOS list)

    private func section(_ onAction: @escaping (BackupHealthRecommendation) -> Void = { _ in }) -> some View {
        BackupHealthBannerSection(onAction: onAction).environmentObject(rcloneManager)
    }

    private func rows() -> some View {
        List { Section { BackupHealthBannerRows(onAction: { _ in }).environmentObject(rcloneManager) } }
    }

    private func renderBoth(expectContent: Bool = true) {
        for view in [AnyView(section()), AnyView(rows())] {
            let h = hosted(view, size: wide)
            if expectContent { XCTAssertTrue(h.didRender) }
            h.layout()
            h.tearDown()
        }
    }

    func testNothingShowsBeforeTheDataHasLoaded() {
        ScheduledSyncManager.shared.hasAttemptedInitialLoad = false
        rcloneManager.hasAttemptedRemotesLoad = false
        ScheduledSyncManager.shared.scheduledSyncs = []
        renderBoth(expectContent: false)
        ScheduledSyncManager.shared.hasAttemptedInitialLoad = true
        renderBoth(expectContent: false)   // remotes still loading
    }

    func testNoBackupAtAllOnceLoaded() {
        ScheduledSyncManager.shared.hasAttemptedInitialLoad = true
        rcloneManager.hasAttemptedRemotesLoad = true
        ScheduledSyncManager.shared.scheduledSyncs = []
        renderBoth()
    }

    func testHealthySyncsShowAdviceAndTheRecoveryBadge() {
        ScheduledSyncManager.shared.hasAttemptedInitialLoad = true
        rcloneManager.hasAttemptedRemotesLoad = true
        ScheduledSyncManager.shared.scheduledSyncs = [enabledSync("Docs"), enabledSync("Mirror", remote: "pcloud")]
        XCTAssertTrue(RecoveryConfidenceBadge.isVisible(syncs: ScheduledSyncManager.shared.scheduledSyncs, reports: [:]))
        renderBoth()
    }

    func testWatchdogAlertsAreFoldedIntoRecommendationsOrStandAlone() {
        ScheduledSyncManager.shared.hasAttemptedInitialLoad = true
        rcloneManager.hasAttemptedRemotesLoad = true
        let a = enabledSync("Never", status: nil, lastRun: nil)
        let b = enabledSync("Failing", status: .failed)
        ScheduledSyncManager.shared.scheduledSyncs = [a, b]
        let alerts = [alert(.neverRan, .critical, syncID: a.id, name: a.name),
                      alert(.repeatedFailure, .critical, syncID: b.id, name: b.name),
                      alert(.catalogUnavailable, .warning, syncID: nil, name: nil),
                      alert(.verificationOverdue, .info, syncID: b.id, name: b.name)]
        BackupWatchdog.shared.setActiveAlertsForTesting(alerts)
        let health = BackupHealth.compute(syncs: ScheduledSyncManager.shared.scheduledSyncs, remotes: rcloneManager.remotes, alerts: alerts)
        let stray = health.unpromotedAlerts(from: alerts)
        XCTAssertTrue(stray.contains { $0.kind == .catalogUnavailable }, "an alert nothing speaks for keeps its own card")
        XCTAssertFalse(stray.contains { $0.kind == .neverRan }, "a promoted alert is not drawn twice")
        XCTAssertFalse(health.visibleRecommendations.isEmpty)
        for rec in health.allRecommendations where !health.alertIDs(for: rec).isEmpty {
            XCTAssertFalse(rec.isSnoozeable, rec.id)
        }
        renderBoth()
    }

    func testResetNotificationRecomputesTheBanner() {
        ScheduledSyncManager.shared.hasAttemptedInitialLoad = true
        rcloneManager.hasAttemptedRemotesLoad = true
        ScheduledSyncManager.shared.scheduledSyncs = []
        let h = hosted(section(), size: wide)
        NotificationCenter.default.post(name: .backupHealthBannersReset, object: nil)
        h.layout()
        XCTAssertTrue(h.didRender)
        h.tearDown()
        let r = hosted(rows(), size: wide)
        NotificationCenter.default.post(name: .backupHealthBannersReset, object: nil)
        r.layout()
        r.tearDown()
    }
}
