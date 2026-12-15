//
//  BackupWatchdogTests.swift
//  EnterSpaceTests
//
//  Drives `BackupWatchdog.evaluate` across the whole condition matrix.
//
//  WHY THESE TESTS LOOK LIKE THIS
//  ------------------------------
//  Half of them assert that NOTHING fires. That is the point. A backup
//  watchdog's failure mode isn't missing a broken backup — it's crying wolf
//  until the user mutes the channel, after which it can never report anything
//  again. So every condition has a paired negative case: the laptop asleep
//  through one schedule window, the manual sync that was never on a schedule,
//  the brand-new sync inside its grace period, the archive folder that
//  legitimately transfers zero bytes.
//
//  `evaluate` is pure — syncs and run history in, alerts out, clock supplied by
//  the caller — so all of it runs with no app, no catalog, no notification
//  centre and no waiting.
//

import XCTest
@testable import EnterSpace

final class BackupWatchdogTests: XCTestCase {

    // MARK: - Fixtures

    private let now = Date(timeIntervalSince1970: 1_780_000_000) // fixed clock

    private func hours(_ n: Double) -> TimeInterval { n * 3600 }
    private func days(_ n: Double) -> TimeInterval { n * 86_400 }

    /// A sync that runs every `intervalHours` and was created long ago, so no
    /// grace period is in play unless a test asks for one.
    private func makeSync(
        name: String = "Home — Offsite",
        intervalHours: Int = 24,
        triggers: [SyncTrigger]? = nil,
        isEnabled: Bool = true,
        lastRunDate: Date? = nil,
        lastRunStatus: ScheduledSync.SyncStatus? = nil,
        lastRunError: String? = nil,
        createdAgo: TimeInterval = 365 * 86_400,
        destinationRemote: String? = "backblaze",
        destinationPath: String = "/backups",
        // nil = let `autoVerifyEnabled` decide from the destination, which for
        // these defaults (enabled, networked) means ON. Pass `false` for the
        // case the overdue alert actually exists to serve: the user has turned
        // automatic restore testing off, so nobody will run one unprompted.
        autoVerifyRestores: Bool? = nil
    ) -> ScheduledSync {
        var sync = ScheduledSync(
            name: name,
            sourcePath: "/Users/test/Documents",
            sourceRemote: nil,
            destinationPath: destinationPath,
            destinationRemote: destinationRemote,
            syncType: .sync,
            triggers: triggers ?? [.timeInterval(hours: intervalHours, minutes: 0, name: "Daily")],
            isEnabled: isEnabled,
            lastRunDate: lastRunDate,
            lastRunStatus: lastRunStatus,
            lastRunError: lastRunError,
            createdDate: now.addingTimeInterval(-createdAgo)
        )
        sync.autoVerifyRestores = autoVerifyRestores
        return sync
    }

    private func makeRun(
        sync: ScheduledSync,
        finishedAgo: TimeInterval,
        outcome: BackupManifest.Outcome = .completed,
        bytesTransferred: Int64 = 1_000_000,
        filesTransferred: Int = 10,
        filesChecked: Int = 100,
        abortReason: String? = nil
    ) -> BackupRunSummary {
        let finished = now.addingTimeInterval(-finishedAgo)
        return BackupRunSummary(
            runID: UUID(),
            syncID: sync.id,
            syncName: sync.name,
            startedAt: finished.addingTimeInterval(-60),
            finishedAt: finished,
            sourceFs: "/Users/test/Documents",
            destinationFs: "backblaze:/backups",
            backupDirFs: nil,
            outcome: outcome,
            treeCoverage: .full,
            stats: BackupManifest.Stats(
                filesTransferred: filesTransferred,
                filesDeleted: 0,
                filesChecked: filesChecked,
                bytesTransferred: bytesTransferred,
                errors: 0,
                abortReason: abortReason
            ),
            versionedEntryCount: 0,
            liveEntryCount: 100
        )
    }

    private func evaluate(
        _ syncs: [ScheduledSync],
        runs: [UUID: [BackupRunSummary]] = [:],
        verifiedAt: [UUID: Date] = [:],
        outcomes: [UUID: VerificationReport.Outcome] = [:],
        catalogAvailable: Bool = true
    ) -> [BackupAlert] {
        BackupWatchdog.evaluate(
            syncs: syncs,
            runsBySync: runs,
            lastVerification: verifiedAt,
            now: now,
            verificationOutcomes: outcomes,
            catalogAvailable: catalogAvailable
        )
    }

    private func kinds(_ alerts: [BackupAlert]) -> Set<BackupAlert.Kind> {
        Set(alerts.map(\.kind))
    }

    /// Run-state kinds only. Verification alerts are independent of whether the
    /// sync is running (a perfectly healthy backup can still be overdue a
    /// restore drill), so tests about run state filter them out rather than
    /// contorting their fixtures to keep the drill clock happy.
    private func runStateKinds(_ alerts: [BackupAlert]) -> Set<BackupAlert.Kind> {
        kinds(alerts.filter { $0.kind != .verificationOverdue && $0.kind != .verificationFailed })
    }

    // MARK: - Never ran

    /// The single most common silent failure in the field: an enabled,
    /// scheduled sync that never started once. Must be CRITICAL — a backup
    /// that never ran is indistinguishable from no backup.
    func testNeverRanFiresForScheduledSyncThatNeverStarted() {
        let sync = makeSync(name: "iCloud — Ark (App Data)", createdAgo: days(75))
        let alerts = evaluate([sync])

        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts.first?.kind, .neverRan)
        XCTAssertEqual(alerts.first?.severity, .critical)
        XCTAssertEqual(alerts.first?.syncID, sync.id)
        XCTAssertTrue(alerts.first?.title.contains("iCloud — Ark (App Data)") == true)
        // Copy contract: say what's wrong AND what to do.
        XCTAssertTrue(alerts.first?.body.contains("Run Now") == true)
    }

    /// Catalog history that contains only failures also proves "never
    /// succeeded" — and that reads better than "keeps failing" when there has
    /// never been a good run to fall back to.
    func testNeverRanFiresWhenEveryRecordedRunFailed() {
        let sync = makeSync(lastRunDate: now.addingTimeInterval(-hours(2)), lastRunStatus: .failed)
        let runs = [
            makeRun(sync: sync, finishedAgo: hours(2), outcome: .failed),
            makeRun(sync: sync, finishedAgo: hours(26), outcome: .failed)
        ]
        let alerts = evaluate([sync], runs: [sync.id: runs])

        XCTAssertEqual(kinds(alerts), [.neverRan])
        XCTAssertEqual(alerts.first?.severity, .critical)
    }

    /// A sync created ten minutes ago has not "never run" — it hasn't had the
    /// chance. The grace period is at least 24h regardless of interval.
    func testNeverRanStaysQuietInsideGracePeriod() {
        let sync = makeSync(intervalHours: 1, createdAgo: hours(3))
        XCTAssertTrue(evaluate([sync]).isEmpty)
    }

    /// Disabled syncs are a deliberate user choice. Never alert on them.
    func testDisabledSyncNeverAlerts() {
        let sync = makeSync(isEnabled: false, createdAgo: days(200))
        XCTAssertTrue(evaluate([sync]).isEmpty)
    }

    /// Manual and App Intent syncs were never on a schedule, so "you haven't
    /// run it" is a nag, not a fault report.
    func testManualAndAppIntentSyncsAreNotJudged() {
        let manual = makeSync(name: "Manual", triggers: [.manual], createdAgo: days(200))
        let intent = makeSync(name: "Shortcut", triggers: [.appIntent], createdAgo: days(200))
        XCTAssertTrue(evaluate([manual, intent]).isEmpty)
    }

    /// A manual sync that HAS run and then gone quiet for months is still not
    /// a missed schedule — there was no schedule to miss.
    ///
    /// (It IS overdue a restore drill, which is trigger-agnostic: whether the
    /// bytes at the destination come back is independent of what started the
    /// run. Hence `runStateKinds`.)
    func testManualSyncIsNotJudgedAsMissedSchedule() {
        let manual = makeSync(
            name: "Manual",
            triggers: [.manual],
            lastRunDate: now.addingTimeInterval(-days(120)),
            lastRunStatus: .completed
        )
        XCTAssertTrue(runStateKinds(evaluate([manual])).isEmpty)
    }

    // MARK: - Missed schedule

    /// THE case that motivated the whole file: a backup that stopped 75 days
    /// ago and produced no notification of any kind.
    func testMissedScheduleFiresForLongSilentSync() {
        let sync = makeSync(name: "iCloud — Arc")
        let runs = [makeRun(sync: sync, finishedAgo: days(75))]
        let alerts = evaluate([sync], runs: [sync.id: runs])

        XCTAssertEqual(kinds(alerts).contains(.missedSchedule), true)
        let alert = alerts.first { $0.kind == .missedSchedule }
        XCTAssertEqual(alert?.severity, .critical)
        XCTAssertTrue(alert?.title.contains("iCloud — Arc") == true)
    }

    /// A laptop asleep through ONE schedule window is completely normal. This
    /// is what `missedWindowMultiplier` (2.5) exists for, and getting it wrong
    /// is how the alert channel gets muted.
    func testLaptopAsleepThroughOneWindowDoesNotAlert() {
        let sync = makeSync(intervalHours: 24)
        let runs = [makeRun(sync: sync, finishedAgo: hours(30))]
        XCTAssertTrue(
            evaluate([sync], runs: [sync.id: runs]).isEmpty,
            "30h since a 24h-interval run is one missed window — must stay quiet"
        )
    }

    /// Even at 2.4 windows we say nothing. The boundary is deliberately soft.
    func testJustUnderTheMissedWindowDoesNotAlert() {
        let sync = makeSync(intervalHours: 24)
        let runs = [makeRun(sync: sync, finishedAgo: hours(59))] // 2.46 windows
        XCTAssertTrue(evaluate([sync], runs: [sync.id: runs]).isEmpty)
    }

    /// A frequent sync must not alert the moment you step away from the
    /// machine: 2.5 × 15 minutes is 37 minutes, which is lunch.
    func testShortIntervalSyncHonoursTheMinimumWindowFloor() {
        let sync = makeSync(triggers: [.timeInterval(hours: 0, minutes: 15, name: "Quarter-hourly")])
        let runs = [makeRun(sync: sync, finishedAgo: hours(4))]
        XCTAssertTrue(evaluate([sync], runs: [sync.id: runs]).isEmpty)

        let stale = [makeRun(sync: sync, finishedAgo: hours(20))]
        XCTAssertEqual(kinds(evaluate([sync], runs: [sync.id: stale])), [.missedSchedule])
    }

    /// Peer-device destinations (`__device_<uuid>__`) and external volumes are
    /// legitimately offline for weeks. Three of the user's real syncs are in
    /// exactly this shape.
    func testPeerDeviceDestinationGetsTheRelaxedWindow() {
        let peer = makeSync(name: "Photos — Arc", destinationRemote: "__device_A97A4AF2__Arc-crypt")
        let recent = [makeRun(sync: peer, finishedAgo: days(10))]
        XCTAssertTrue(
            evaluate([peer], runs: [peer.id: recent]).isEmpty,
            "the other Mac being off for 10 days is ordinary life"
        )

        let stale = [makeRun(sync: peer, finishedAgo: days(76))]
        XCTAssertEqual(runStateKinds(evaluate([peer], runs: [peer.id: stale])), [.missedSchedule])
    }

    /// The staleness clock runs from the last SUCCESSFUL run, not the last
    /// attempt — otherwise a sync that retries and fails hourly looks fresh.
    func testMissedScheduleMeasuresFromLastSuccessNotLastAttempt() {
        let sync = makeSync()
        let runs = [
            makeRun(sync: sync, finishedAgo: hours(1), outcome: .failed),
            makeRun(sync: sync, finishedAgo: days(40), outcome: .completed)
        ]
        let alerts = evaluate([sync], runs: [sync.id: runs])
        XCTAssertEqual(runStateKinds(alerts), [.missedSchedule])
    }

    /// Volume-mount / file-change syncs have no promised window to be late
    /// against — an unplugged drive is not a fault. `BackupHealth`'s 30-day
    /// staleness rule covers the slow version of this.
    func testVolumeMountOnlySyncIsNotJudgedAsMissedSchedule() {
        let sync = makeSync(triggers: [.volumeMount])
        let runs = [makeRun(sync: sync, finishedAgo: days(90))]
        XCTAssertTrue(runStateKinds(evaluate([sync], runs: [sync.id: runs])).isEmpty)
    }

    // MARK: - Repeated failure

    func testRepeatedFailureFiresAtThreshold() {
        let sync = makeSync()
        let runs = [
            makeRun(sync: sync, finishedAgo: hours(1), outcome: .failed),
            makeRun(sync: sync, finishedAgo: hours(25), outcome: .failed),
            makeRun(sync: sync, finishedAgo: hours(49), outcome: .failed),
            makeRun(sync: sync, finishedAgo: hours(73), outcome: .completed)
        ]
        let alerts = evaluate([sync], runs: [sync.id: runs])
        XCTAssertEqual(kinds(alerts), [.repeatedFailure])
        XCTAssertEqual(alerts.first?.severity, .critical)
    }

    /// Two failures then a success is a backup having a bad week, not a broken
    /// one. The threshold is three CONSECUTIVE failures.
    func testTwoFailuresBelowThresholdDoNotFire() {
        let sync = makeSync()
        let runs = [
            makeRun(sync: sync, finishedAgo: hours(1), outcome: .failed),
            makeRun(sync: sync, finishedAgo: hours(25), outcome: .failed),
            makeRun(sync: sync, finishedAgo: hours(49), outcome: .completed)
        ]
        XCTAssertTrue(evaluate([sync], runs: [sync.id: runs]).isEmpty)
    }

    /// A streak of `completedWithErrors` means data IS moving, just not all of
    /// it — real, but a warning rather than a critical.
    func testStreakOfPartialSuccessesIsWarningNotCritical() {
        let sync = makeSync()
        let runs = (0..<4).map {
            makeRun(sync: sync, finishedAgo: hours(Double($0) * 24 + 1), outcome: .completedWithErrors)
        }
        let alerts = evaluate([sync], runs: [sync.id: runs])
        XCTAssertEqual(kinds(alerts), [.repeatedFailure])
        XCTAssertEqual(alerts.first?.severity, .warning)
    }

    /// One sync, one alert. A backup failing repeatedly is also, necessarily,
    /// overdue — three cards about one sync is alarm fatigue by construction.
    func testAtMostOneRunStateAlertPerSync() {
        let sync = makeSync()
        let runs = [
            makeRun(sync: sync, finishedAgo: days(40), outcome: .failed),
            makeRun(sync: sync, finishedAgo: days(41), outcome: .failed),
            makeRun(sync: sync, finishedAgo: days(42), outcome: .aborted),
            makeRun(sync: sync, finishedAgo: days(43), outcome: .completed)
        ]
        let alerts = evaluate([sync], runs: [sync.id: runs])
            .filter { $0.kind != .verificationOverdue && $0.kind != .verificationFailed }
        XCTAssertEqual(alerts.count, 1)
    }

    // MARK: - Guard aborts

    func testGuardAbortFires() {
        let sync = makeSync()
        let runs = [
            makeRun(
                sync: sync, finishedAgo: hours(2), outcome: .aborted,
                abortReason: "Would have deleted 8,412 of 9,001 files"
            ),
            makeRun(sync: sync, finishedAgo: hours(26), outcome: .completed)
        ]
        let alerts = evaluate([sync], runs: [sync.id: runs])
        XCTAssertEqual(kinds(alerts), [.guardAborted])
        XCTAssertEqual(alerts.first?.severity, .critical)
        XCTAssertTrue(alerts.first?.body.contains("8,412") == true, "quote the guard's reason back")
        XCTAssertTrue(alerts.first?.body.contains("untouched") == true, "reassure: nothing was destroyed")
    }

    /// An abort followed by a successful run is resolved. Don't keep shouting.
    func testGuardAbortClearsOnceAsuccessfulRunFollows() {
        let sync = makeSync()
        let runs = [
            makeRun(sync: sync, finishedAgo: hours(1), outcome: .completed),
            makeRun(sync: sync, finishedAgo: hours(25), outcome: .aborted, abortReason: "too many deletes")
        ]
        XCTAssertTrue(evaluate([sync], runs: [sync.id: runs]).isEmpty)
    }

    // MARK: - Flatline

    /// Succeeding forever while copying nothing, on a sync that demonstrably
    /// used to copy things. The failure mode where every screen says green.
    func testFlatlineFiresWhenAsyncThatUsedToTransferStops() {
        let sync = makeSync()
        var runs: [BackupRunSummary] = []
        for day in stride(from: 1.0, through: 31.0, by: 3.0) {
            runs.append(makeRun(
                sync: sync, finishedAgo: days(day),
                bytesTransferred: 0, filesTransferred: 0, filesChecked: 4_000
            ))
        }
        runs.append(makeRun(sync: sync, finishedAgo: days(40), bytesTransferred: 900_000))
        let alerts = evaluate([sync], runs: [sync.id: runs])
        XCTAssertEqual(kinds(alerts).contains(.flatline), true)
        XCTAssertEqual(alerts.first { $0.kind == .flatline }?.severity, .warning)
    }

    /// A backup of a genuinely static archive transfers zero bytes forever and
    /// is perfectly healthy. Without prior evidence of transfers we say nothing.
    func testStaticSourceThatNeverTransferredDoesNotFlatline() {
        let sync = makeSync()
        var runs: [BackupRunSummary] = []
        for day in stride(from: 1.0, through: 40.0, by: 3.0) {
            runs.append(makeRun(
                sync: sync, finishedAgo: days(day),
                bytesTransferred: 0, filesTransferred: 0, filesChecked: 4_000
            ))
        }
        XCTAssertTrue(runStateKinds(evaluate([sync], runs: [sync.id: runs])).isEmpty)
    }

    /// Zero transfers AND zero checks is a source that vanished — a different
    /// fault with a different fix. Misdiagnosing it sends the user hunting the
    /// wrong thing, so flatline stays quiet.
    func testZeroChecksDoesNotFlatline() {
        let sync = makeSync()
        var runs: [BackupRunSummary] = []
        for day in stride(from: 1.0, through: 31.0, by: 3.0) {
            runs.append(makeRun(
                sync: sync, finishedAgo: days(day),
                bytesTransferred: 0, filesTransferred: 0, filesChecked: 0
            ))
        }
        runs.append(makeRun(sync: sync, finishedAgo: days(40), bytesTransferred: 900_000))
        XCTAssertFalse(kinds(evaluate([sync], runs: [sync.id: runs])).contains(.flatline))
    }

    /// A young sync hasn't covered a flatline window yet. Don't guess.
    func testFlatlineNeedsAFullWindowOfHistory() {
        let sync = makeSync()
        var runs: [BackupRunSummary] = []
        for day in stride(from: 1.0, through: 9.0, by: 3.0) {
            runs.append(makeRun(
                sync: sync, finishedAgo: days(day),
                bytesTransferred: 0, filesTransferred: 0, filesChecked: 4_000
            ))
        }
        runs.append(makeRun(sync: sync, finishedAgo: days(12), bytesTransferred: 900_000))
        XCTAssertFalse(kinds(evaluate([sync], runs: [sync.id: runs])).contains(.flatline))
    }

    // MARK: - Verification

    func testVerificationOverdueFiresAfterDrillInterval() {
        let sync = makeSync(autoVerifyRestores: false)
        let runs = [makeRun(sync: sync, finishedAgo: hours(2))]
        let verified = [sync.id: now.addingTimeInterval(-days(45))]
        let alerts = evaluate([sync], runs: [sync.id: runs], verifiedAt: verified)
        XCTAssertEqual(kinds(alerts), [.verificationOverdue])
        XCTAssertEqual(alerts.first?.severity, .info, "an unverified backup is very probably a fine backup")
    }

    func testVerificationOverdueEscalatesWhenTwiceOverdue() {
        let sync = makeSync(autoVerifyRestores: false)
        let runs = [makeRun(sync: sync, finishedAgo: hours(2))]
        let verified = [sync.id: now.addingTimeInterval(-days(75))]
        let alerts = evaluate([sync], runs: [sync.id: runs], verifiedAt: verified)
        XCTAssertEqual(alerts.first?.severity, .warning)
    }

    /// The rule that made the three tests above stale, now pinned so it cannot
    /// change silently again: when Enter Space is testing this destination
    /// itself, being overdue is the app's own scheduling lag, not a chore to
    /// hand the user. A FAILED drill still speaks — that is asserted elsewhere.
    func testOverdueIsSilentWhenTheAppVerifiesAutomatically() {
        let sync = makeSync(autoVerifyRestores: true)
        let runs = [makeRun(sync: sync, finishedAgo: hours(2))]
        let verified = [sync.id: now.addingTimeInterval(-days(75))]
        XCTAssertTrue(
            evaluate([sync], runs: [sync.id: runs], verifiedAt: verified).isEmpty,
            "auto-verified destinations must not raise an overdue chore")
    }

    /// And the default for an enabled, networked destination IS automatic, so
    /// the plain fixture must stay quiet too.
    func testOverdueIsSilentByDefaultForANetworkedDestination() {
        let sync = makeSync()
        XCTAssertTrue(sync.autoVerifyEnabled, "enabled + networked should default to auto-verify")
        let runs = [makeRun(sync: sync, finishedAgo: hours(2))]
        let verified = [sync.id: now.addingTimeInterval(-days(75))]
        XCTAssertTrue(evaluate([sync], runs: [sync.id: runs], verifiedAt: verified).isEmpty)
    }

    func testRecentlyVerifiedSyncIsQuiet() {
        let sync = makeSync()
        let runs = [makeRun(sync: sync, finishedAgo: hours(2))]
        let verified = [sync.id: now.addingTimeInterval(-days(3))]
        XCTAssertTrue(evaluate([sync], runs: [sync.id: runs], verifiedAt: verified).isEmpty)
    }

    /// Nothing has been backed up yet, so there is nothing to verify. Asking
    /// the user to run a restore test on an empty destination is noise on top
    /// of the far more useful "this has never run" alert.
    func testVerificationIsNotDemandedBeforeTheFirstSuccessfulRun() {
        let sync = makeSync(createdAgo: days(90))
        XCTAssertEqual(kinds(evaluate([sync])), [.neverRan])
    }

    func testFailedVerificationOutranksOverdue() {
        let sync = makeSync()
        let runs = [makeRun(sync: sync, finishedAgo: hours(2))]
        let alerts = evaluate(
            [sync],
            runs: [sync.id: runs],
            verifiedAt: [sync.id: now.addingTimeInterval(-days(60))],
            outcomes: [sync.id: .failed]
        )
        XCTAssertEqual(kinds(alerts), [.verificationFailed])
        XCTAssertEqual(alerts.first?.severity, .critical)
    }

    /// `.skipped` means the drill couldn't run (offline, empty catalog) — the
    /// header of BackupVerification is explicit that this is NOT a failure of
    /// the backup, so it must not raise a failure alert.
    func testSkippedVerificationIsNotAFailure() {
        let sync = makeSync()
        let runs = [makeRun(sync: sync, finishedAgo: hours(2))]
        let alerts = evaluate(
            [sync],
            runs: [sync.id: runs],
            verifiedAt: [sync.id: now.addingTimeInterval(-days(3))],
            outcomes: [sync.id: .skipped]
        )
        XCTAssertTrue(alerts.isEmpty)
    }

    // MARK: - Catalog fallback

    /// A blind watchdog and a healthy backup look identical from the
    /// dashboard. Say which one it is.
    func testCatalogUnavailableRaisesAnAdvisoryAlert() {
        let sync = makeSync(lastRunDate: now.addingTimeInterval(-hours(2)), lastRunStatus: .completed)
        let alerts = evaluate([sync], catalogAvailable: false)
        XCTAssertEqual(kinds(alerts), [.catalogUnavailable])
        XCTAssertEqual(alerts.first?.severity, .info)
        XCTAssertNil(alerts.first?.syncID)
    }

    /// With no catalog, the interval check still works off `lastRunDate`.
    func testMissedScheduleStillDetectedFromLastRunDateWithoutCatalog() {
        let sync = makeSync(
            lastRunDate: now.addingTimeInterval(-days(75)),
            lastRunStatus: .completed
        )
        let alerts = evaluate([sync], catalogAvailable: false)
        XCTAssertTrue(kinds(alerts).contains(.missedSchedule))
        XCTAssertTrue(kinds(alerts).contains(.catalogUnavailable))
    }

    /// A last run that failed or was cancelled and hasn't recovered. Cancelled
    /// is NOT a benign outcome — a cancelled run copied part of the tree and
    /// stopped.
    func testCancelledLastRunIsTreatedAsNotCompleted() {
        let sync = makeSync(
            lastRunDate: now.addingTimeInterval(-hours(6)),
            lastRunStatus: .cancelled,
            lastRunError: "Cancelled by user"
        )
        let alerts = evaluate([sync], catalogAvailable: false).filter { $0.kind != .catalogUnavailable }
        XCTAssertEqual(kinds(alerts), [.repeatedFailure])
        XCTAssertEqual(alerts.first?.severity, .warning)
        XCTAssertTrue(alerts.first?.body.contains("Cancelled by user") == true,
                      "the persisted error must reach the user")
    }

    /// Don't land on top of ScheduledSyncManager's own run-failure
    /// notification for the same run the user just read about.
    func testFreshFailureWaitsForTheSettlePeriod() {
        let sync = makeSync(
            lastRunDate: now.addingTimeInterval(-60),
            lastRunStatus: .failed,
            lastRunError: "connection reset"
        )
        let alerts = evaluate([sync], catalogAvailable: false).filter { $0.kind != .catalogUnavailable }
        XCTAssertTrue(alerts.isEmpty)
    }

    /// No enabled syncs at all → nothing to watch, including no catalog moan.
    func testNoEnabledSyncsProducesNoAlerts() {
        XCTAssertTrue(evaluate([], catalogAvailable: false).isEmpty)
    }

    // MARK: - Ordering & identity

    func testAlertsAreSortedBySeverity() {
        let broken = makeSync(name: "Broken", createdAgo: days(90))
        let unverified = makeSync(
            name: "Unverified",
            lastRunDate: now.addingTimeInterval(-hours(1)),
            lastRunStatus: .completed,
            autoVerifyRestores: false
        )
        let runs = [unverified.id: [makeRun(sync: unverified, finishedAgo: hours(1))]]
        let alerts = evaluate(
            [unverified, broken],
            runs: runs,
            verifiedAt: [unverified.id: now.addingTimeInterval(-days(45))]
        )
        XCTAssertEqual(alerts.first?.severity, .critical)
        XCTAssertEqual(alerts.last?.severity, .info)
    }

    /// Ids must be stable across recomputes — the whole dedup/escalation ledger
    /// is keyed on them.
    func testAlertIDIsStableAcrossRecomputes() {
        let sync = makeSync(createdAgo: days(90))
        let first = evaluate([sync])
        let second = evaluate([sync])
        XCTAssertEqual(first.map(\.id), second.map(\.id))
        XCTAssertEqual(first.first?.id, BackupAlert.makeID(kind: .neverRan, syncID: sync.id))
    }

    // MARK: - Escalation ladder

    /// The ladder: immediately, then 24h, 72h, then weekly. An unchanged
    /// condition must NEVER re-notify off-schedule — a muted backup alarm is
    /// worse than no backup alarm.
    func testEscalationLadderSpacing() {
        XCTAssertEqual(BackupWatchdog.escalationDelay(step: 0), 0)
        XCTAssertEqual(BackupWatchdog.escalationDelay(step: 1), hours(24))
        XCTAssertEqual(BackupWatchdog.escalationDelay(step: 2), hours(72))
        XCTAssertEqual(BackupWatchdog.escalationDelay(step: 3), hours(72) + days(7))
        XCTAssertEqual(BackupWatchdog.escalationDelay(step: 4), hours(72) + days(14))
        // Strictly increasing, so a persisting condition can never notify twice
        // for the same rung.
        for step in 0..<12 {
            XCTAssertLessThan(
                BackupWatchdog.escalationDelay(step: step),
                BackupWatchdog.escalationDelay(step: step + 1)
            )
        }
    }

    /// After the first delivery, the next rung is a full day away — an
    /// unchanged condition re-evaluated minutes later must not notify again.
    func testUnchangedConditionIsNotDueForRenotificationImmediately() {
        let firstDetected = now
        let recheck = now.addingTimeInterval(hours(1))
        let stepAfterFirstDelivery = 1
        XCTAssertLessThan(
            recheck.timeIntervalSince(firstDetected),
            BackupWatchdog.escalationDelay(step: stepAfterFirstDelivery),
            "one hour later is not a new notification"
        )
    }

    // MARK: - Health model integration

    /// Critical watchdog conditions must not be snoozeable — a 14-day snooze on
    /// "this backup is not running" is a 14-day hole in the user's data.
    func testCriticalWatchdogRecommendationsAreNotSnoozeable() {
        XCTAssertFalse(BackupHealthRecommendation.backupNeverRan(syncNames: ["A"]).isSnoozeable)
        XCTAssertFalse(BackupHealthRecommendation.backupStoppedRunning(syncNames: ["A"]).isSnoozeable)
        XCTAssertFalse(BackupHealthRecommendation.backupRepeatedlyFailing(syncNames: ["A"]).isSnoozeable)
        XCTAssertFalse(BackupHealthRecommendation.backupBlockedBySafetyGuard(syncNames: ["A"]).isSnoozeable)
        XCTAssertFalse(BackupHealthRecommendation.restoreTestFailed(syncNames: ["A"]).isSnoozeable)
    }

    /// …while the advisory ones keep the existing snooze behaviour. Making
    /// everything unsnoozeable would teach the user to ignore the banner.
    func testAdvisoryRecommendationsRemainSnoozeable() {
        XCTAssertTrue(BackupHealthRecommendation.noOffsiteCopy.isSnoozeable)
        XCTAssertTrue(BackupHealthRecommendation.noVersionHistory.isSnoozeable)
        XCTAssertTrue(BackupHealthRecommendation.backupTransferringNothing(syncNames: ["A"]).isSnoozeable)
    }

    /// Watchdog alerts surface as recommendations, ahead of the advice.
    func testWatchdogAlertsBecomeCriticalRecommendations() {
        let sync = makeSync(name: "iCloud — Ark (App Data)", createdAgo: days(90))
        let alerts = evaluate([sync])
        let health = BackupHealth.compute(syncs: [sync], remotes: [], alerts: alerts)

        XCTAssertEqual(health.allRecommendations.first, .backupNeverRan(syncNames: ["iCloud — Ark (App Data)"]))
        XCTAssertTrue(health.hasCriticalIssue)
    }

    /// A sync the watchdog describes precisely must not ALSO appear in the
    /// generic "hasn't run successfully" list. One problem, one card.
    func testWatchdogCoveredSyncIsDroppedFromTheGenericStaleList() {
        let sync = makeSync(name: "Silent", createdAgo: days(90))
        let health = BackupHealth.compute(syncs: [sync], remotes: [], alerts: evaluate([sync]))
        let staleCards = health.allRecommendations.filter {
            if case .staleOrFailingSyncs = $0 { return true }
            return false
        }
        XCTAssertTrue(staleCards.isEmpty)
    }
}
