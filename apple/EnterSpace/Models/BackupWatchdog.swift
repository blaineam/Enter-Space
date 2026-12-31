//
//  BackupWatchdog.swift
//  Enter Space
//
//  Notices when a backup has quietly stopped working, and says so out loud.
//
//  WHY THIS EXISTS
//  ---------------
//  Enter Space could already tell that a backup was stale — `BackupHealth`
//  computes `.staleOrFailingSyncs` correctly. But it rendered ONLY as an
//  in-app banner, on a screen the user has no reason to visit precisely when
//  everything looks fine. A backup that silently stopped running six weeks ago
//  produced no notification, no badge, nothing. The user found out when they
//  needed a restore.
//
//  Run-failure notifications existed, but they only fire when a run FAILS.
//  The dangerous failures are the ones where no run happens at all (schedule
//  never fired, app never launched, volume never mounted) and the ones where a
//  run "succeeds" while doing something absurd (transferred 0 bytes for a
//  month; deleted 90% of the destination).
//
//  WHAT IT WATCHES
//  ---------------
//    - missed schedule: a sync with a time-interval trigger whose last run is
//      older than `missedWindowMultiplier` × its own interval
//    - never ran: enabled, scheduled, and has never completed once
//    - repeated failure: N consecutive non-`.completed` outcomes
//    - guard aborts: any `.aborted` manifest (the delete guard tripped)
//    - flatline: a sync whose runs keep succeeding but have transferred
//      nothing for `flatlineInterval` while its source is demonstrably
//      changing — the signature of a stale bookmark or a filter that
//      accidentally excludes everything
//    - verification overdue / failed: no successful restore drill within
//      `BackupVerification.drillInterval`
//
//  ESCALATION
//  ----------
//  Alerts are DEDUPLICATED and ESCALATING, not repeated. The same condition
//  notifies once, then again only if it persists past the next escalation
//  step. Users mute channels that cry wolf, and a muted backup alarm is worse
//  than none. Unlike the health banner's recommendations, watchdog alerts for
//  critical conditions are NOT snoozeable into silence — they de-escalate to a
//  persistent badge rather than disappearing.
//
//  DESIGN NOTES (read before changing the detection rules)
//  ------------------------------------------------------
//  1. `evaluate` is `nonisolated static` and PURE. Every input it needs is a
//     parameter, so the entire detection matrix is unit-testable with no app,
//     no catalog, no notification centre and no clock. All I/O — reading the
//     catalog, reading the verification reports, posting notifications,
//     persisting escalation state — lives in the instance methods below. If a
//     new condition needs a new fact, add a PARAMETER, don't reach out from
//     inside `evaluate`.
//
//  2. Conservative, exactly like `BackupHealth`: when in doubt we stay quiet.
//     A false "your backup is broken" costs more than a missed detection here,
//     because the user's response to the first one is to turn the alerts off.
//     That is why `missedWindowMultiplier` is 2.5 (a laptop asleep through one
//     window is normal), why manual/appIntent-only syncs are never judged as
//     "missed schedule" (they were never on a schedule), why disabled syncs
//     are ignored entirely (the user turned it off on purpose), and why
//     `flatline` demands proof that the sync USED to transfer data before it
//     will call a run of zeroes suspicious.
//
//  3. At most ONE run-state alert per sync. A backup that has failed three
//     times in a row is also, necessarily, overdue and possibly aborted — three
//     notifications for one broken sync is the definition of alarm fatigue.
//     Precedence: neverRan → repeatedFailure → guardAborted → missedSchedule →
//     flatline. Verification alerts are independent (they describe a different
//     question: "can I actually restore this?") but are themselves collapsed to
//     one per sync.
//

import Foundation
import UserNotifications

/// One thing that is wrong right now.
struct BackupAlert: Identifiable, Hashable {

    /// Stable across recomputes for the same condition on the same sync, so
    /// dedup and escalation work. Format: `"<kind>.<syncID>"`.
    var id: String

    var kind: Kind
    var syncID: UUID?
    var syncName: String?
    var severity: Severity
    var firstDetected: Date
    var lastDetected: Date
    /// User-facing title, ≤ 50 chars, suitable for a notification title.
    var title: String
    /// User-facing body. Must say what is wrong AND what to do about it.
    var body: String

    enum Kind: String, Hashable, Codable {
        case missedSchedule
        case neverRan
        case repeatedFailure
        case guardAborted
        case flatline
        case verificationOverdue
        case verificationFailed
        case catalogUnavailable
    }

    enum Severity: Int, Hashable, Codable, Comparable {
        case info = 0
        case warning = 1
        case critical = 2
        static func < (l: Severity, r: Severity) -> Bool { l.rawValue < r.rawValue }
    }

    /// Build the canonical id for a condition on a sync. Kept in one place so
    /// the escalation ledger and the evaluator can never disagree about it.
    static func makeID(kind: Kind, syncID: UUID?) -> String {
        "\(kind.rawValue).\(syncID?.uuidString ?? "global")"
    }

    /// Critical conditions describe a backup that is not happening. Those are
    /// the ones the health banner refuses to let the user snooze into silence.
    var isCritical: Bool { severity == .critical }

    /// SF Symbol for the banner row. Deliberately distinct per kind so a
    /// glance at the dashboard distinguishes "never ran" from "keeps failing".
    var iconName: String {
        switch kind {
        case .missedSchedule:      return "clock.badge.exclamationmark.fill"
        case .neverRan:            return "shield.slash.fill"
        case .repeatedFailure:     return "exclamationmark.octagon.fill"
        case .guardAborted:        return "hand.raised.fill"
        case .flatline:            return "waveform.path.ecg"
        case .verificationOverdue: return "checkmark.shield"
        case .verificationFailed:  return "xmark.shield.fill"
        case .catalogUnavailable:  return "questionmark.folder.fill"
        }
    }
}

@MainActor
final class BackupWatchdog: ObservableObject {

    static let shared = BackupWatchdog()

    /// Currently-active alerts, newest severity-sorted first. Drives the
    /// dashboard badge and the sync list's per-row indicators.
    @Published private(set) var activeAlerts: [BackupAlert] = []

    private init() {
        ledger = Self.loadLedger()
    }

    #if DEBUG
    /// Testability seam: show a given set of alerts on the dashboard without running the
    /// evaluator (which reads the run catalog). Never persists anything.
    func setActiveAlertsForTesting(_ alerts: [BackupAlert]) { activeAlerts = alerts }
    #endif

    /// How many schedule intervals may elapse before a missed run is an alert.
    /// 2.5 rather than 1 because a laptop that was asleep through one window is
    /// completely normal.
    nonisolated static let missedWindowMultiplier: Double = 2.5

    /// Consecutive non-completed runs before `repeatedFailure` fires.
    nonisolated static let repeatedFailureThreshold = 3

    /// A sync transferring nothing for this long, with a reachable and
    /// non-empty source, is suspicious.
    nonisolated static let flatlineInterval: TimeInterval = 30 * 24 * 60 * 60

    /// A brand-new sync gets at least this long to run for the first time
    /// before `neverRan` fires, even if its interval is five minutes. Covers
    /// "configured it on Friday, machine was off all weekend".
    nonisolated static let neverRanMinimumGrace: TimeInterval = 24 * 60 * 60

    /// Grace period for a sync with no computable interval (volume-mount /
    /// file-change triggers only). An external drive that isn't plugged in for
    /// a week is normal; a month is not, but `BackupHealth` already covers the
    /// slow-stale case, so the watchdog only speaks up about the *never once*
    /// case here.
    nonisolated static let neverRanUnscheduledGrace: TimeInterval = 7 * 24 * 60 * 60

    /// Floor under every missed-schedule window, whatever the interval. A sync
    /// that runs every 15 minutes is 2.5 windows late by the time you get back
    /// from lunch; alerting on that is how the channel gets muted.
    nonisolated static let minimumMissedWindow: TimeInterval = 6 * 60 * 60

    /// Floor for syncs whose source or destination is legitimately absent for
    /// long stretches: an external volume, or another of the user's own devices
    /// (`__device_<uuid>__` remotes). A laptop that hasn't seen the desk drive —
    /// or hasn't been on the same network as the other Mac — for three weeks is
    /// ordinary life, not a fault. `BackupHealth` already draws the same
    /// distinction for external volumes (`usesExternalVolume`); this extends it
    /// to peer devices, which behave identically from an availability point of
    /// view.
    nonisolated static let offlineEndpointMissedWindow: TimeInterval = 30 * 24 * 60 * 60

    /// How long a not-completed last run must sit unimproved before the
    /// watchdog speaks up on the fallback (no-catalog) path. Non-zero purely so
    /// we don't land on top of `ScheduledSyncManager`'s own run-failure
    /// notification, which the user has just read.
    nonisolated static let failedRunSettlePeriod: TimeInterval = 60 * 60

    /// How many runs of history we ask the catalog for per sync. Enough to
    /// span a flatline window at a daily cadence with room to spare, small
    /// enough that the query stays trivial.
    static let runHistoryLimit = 60

    /// Periodic re-evaluation cadence. Deliberately slow: every condition here
    /// is measured in days, and the app also refreshes on launch and on
    /// foreground, which is what actually catches things in practice.
    private static let evaluationInterval: TimeInterval = 6 * 60 * 60

    // MARK: - Evaluation (pure)

    /// Recompute alerts from current state. Pure with respect to the inputs so
    /// it can be unit-tested without a running app: pass syncs and their
    /// catalog run history, get alerts back.
    ///
    /// `runsBySync` is the catalog's recent runs per sync, newest first.
    ///
    /// The two trailing parameters are defaulted so the documented four-argument
    /// call site keeps working: `verificationOutcomes` carries the LAST drill's
    /// result (a date alone can't distinguish "verified" from "tried and
    /// failed"), and `catalogAvailable` lets the caller say "I had to fall back
    /// to ScheduledSync.lastRunDate" so we can report degraded monitoring
    /// instead of quietly under-reporting.
    nonisolated static func evaluate(
        syncs: [ScheduledSync],
        runsBySync: [UUID: [BackupRunSummary]],
        lastVerification: [UUID: Date],
        now: Date,
        verificationOutcomes: [UUID: VerificationReport.Outcome] = [:],
        catalogAvailable: Bool = true
    ) -> [BackupAlert] {

        // Disabled syncs are a deliberate user choice. Never alert on them —
        // that's the fastest way to teach someone to ignore this channel.
        let watched = syncs.filter { $0.isEnabled }
        guard !watched.isEmpty else { return [] }

        var alerts: [BackupAlert] = []

        for sync in watched {
            // Newest first, defensively re-sorted: the catalog promises this
            // ordering, but the fallback path and tests may not.
            let runs = (runsBySync[sync.id] ?? []).sorted { $0.finishedAt > $1.finishedAt }

            if let runState = runStateAlert(for: sync, runs: runs, now: now) {
                alerts.append(runState)
            }
            if let verification = verificationAlert(
                for: sync,
                runs: runs,
                lastVerification: lastVerification[sync.id],
                outcome: verificationOutcomes[sync.id],
                now: now
            ) {
                alerts.append(verification)
            }
        }

        // Monitoring itself is degraded. Say so rather than going quiet: an
        // absent alert and a blind watchdog look identical from the dashboard,
        // and that ambiguity is exactly the illusion we're trying to remove.
        // Advisory severity — the backups may well be fine; it's our VIEW of
        // them that is impaired, so this never notifies (see
        // `notificationSeverityFloor`), it just shows in-app.
        // Only when the catalog genuinely could not be OPENED. An open catalog
        // holding no runs yet is the normal state of a fresh install and of
        // every upgrade — history starts accumulating at the next sync — and
        // announcing that as a problem is exactly the kind of card users learn
        // to ignore, which then costs us the one time it means something.
        if !catalogAvailable {
            alerts.append(BackupAlert(
                id: BackupAlert.makeID(kind: .catalogUnavailable, syncID: nil),
                kind: .catalogUnavailable,
                syncID: nil,
                syncName: nil,
                severity: .info,
                firstDetected: now,
                lastDetected: now,
                title: "Limited backup history",
                body: "Enter Space can't open its backup catalog, so it's watching your backups using only each sync's last run instead of full history. Checks for repeated failures and stalled transfers are paused. This usually clears on its own once the Mac is unlocked; if it persists, reopen Enter Space."
            ))
        }

        return sorted(alerts)
    }

    /// At most one alert about whether the sync is RUNNING. See design note 3.
    private nonisolated static func runStateAlert(
        for sync: ScheduledSync,
        runs: [BackupRunSummary],
        now: Date
    ) -> BackupAlert? {

        // Only syncs that are supposed to run on their own are judged here.
        // Manual and App Intent syncs run when the user says so; "you haven't
        // run it" is not a fault report, it's a nag.
        let hasAutomaticTrigger = sync.triggers.contains { trigger in
            switch trigger {
            case .timeInterval, .volumeMount, .fileChange: return true
            case .manual, .appIntent: return false
            }
        }
        guard hasAutomaticTrigger else { return nil }

        // Shortest configured interval wins: if a sync runs hourly AND daily,
        // an hourly window is the one it promised to keep.
        let interval = sync.triggers.compactMap { $0.intervalInSeconds }.filter { $0 > 0 }.min()

        func alert(
            _ kind: BackupAlert.Kind,
            _ severity: BackupAlert.Severity,
            _ title: String,
            _ body: String
        ) -> BackupAlert {
            BackupAlert(
                id: BackupAlert.makeID(kind: kind, syncID: sync.id),
                kind: kind,
                syncID: sync.id,
                syncName: sync.name,
                severity: severity,
                firstDetected: now,
                lastDetected: now,
                title: title,
                body: body
            )
        }

        // What we know about this sync's history, from the catalog if it's
        // open and from the two `lastRun*` fields on the sync if it isn't.
        //
        // The distinction that matters throughout: the catalog can prove a
        // NEGATIVE ("here are its last 60 runs, none succeeded"), whereas
        // `lastRunStatus` only ever describes the most recent attempt. A
        // failed `lastRunStatus` therefore does NOT mean the backup never
        // worked — it means we don't know. Every rule below is written so the
        // unknown case stays quiet or degrades to a weaker claim.
        let successes = runs.filter { $0.outcome == .completed || $0.outcome == .completedWithErrors }
        let lastAttempt = runs.first?.finishedAt ?? sync.lastRunDate
        let lastSuccess = successes.first?.finishedAt
            ?? (sync.lastRunStatus == .completed ? sync.lastRunDate : nil)
        let lastRunCompleted = runs.first.map { $0.outcome == .completed || $0.outcome == .completedWithErrors }
            ?? (sync.lastRunStatus.map { $0 == .completed })
        // `.cancelled` is NOT a benign outcome. A cancelled run copied part of
        // the tree and stopped; treating it as "fine" is precisely the illusion
        // this file exists to break.
        let neverAttempted = runs.isEmpty && sync.lastRunDate == nil && sync.lastRunStatus == nil
        let provenNeverSucceeded = successes.isEmpty && !runs.isEmpty
        let errorDetail = sync.lastRunError.map { " Last error: \($0)" } ?? ""

        // ── 1. Never ran ─────────────────────────────────────────────────
        // The worst state in this file, and — on real user data — the most
        // common one: the user believes they are protected, and there is
        // nothing at the destination at all. Always critical; a backup that has
        // never once completed is indistinguishable from no backup.
        if neverAttempted || provenNeverSucceeded {
            // AN UNPLUGGED DISK IS NOT A BROKEN BACKUP.
            //
            // `missedSchedule` below already gives offline-capable endpoints a
            // 30-day floor instead of 6 hours; this case did not, so a backup
            // to a desk drive started nagging — at CRITICAL, which is also the
            // severity that makes a card non-snoozeable — 24 hours after being
            // created, whether or not the drive had been plugged in since.
            // Reported as: "backups to external drives should not be as
            // annoying as a backup to a networks remote... an external volume
            // destination or source must be manually plugged in."
            //
            // A network remote is generally reachable, so the app not having
            // managed a first run there is genuinely worth saying loudly. A
            // drive in a drawer is the user's schedule, not a fault.
            let offlineCapable = Self.usesOfflineCapableEndpoint(sync)
            let grace: TimeInterval = {
                if offlineCapable { return offlineEndpointMissedWindow }
                return interval.map { max($0 * missedWindowMultiplier, neverRanMinimumGrace) }
                    ?? neverRanUnscheduledGrace
            }()
            guard now.timeIntervalSince(sync.createdDate) > grace else { return nil }
            let setUp = Self.approximateAge(from: sync.createdDate, to: now)
            // Warning, not critical, when the endpoint is one that is meant to
            // come and go — it stays on the dashboard and stays dismissible,
            // instead of being pinned there as an emergency.
            return alert(
                .neverRan, offlineCapable ? .warning : .critical,
                "‘\(sync.name)’ has never run",
                neverAttempted
                    ? "This backup was set up \(setUp) ago and has never started once, so nothing has been copied to its destination. Open it and tap Run Now — if it can't start, the error will name the folder permission or destination that needs fixing."
                    : "This backup was set up \(setUp) ago and has tried \(runs.count) time\(runs.count == 1 ? "" : "s") without ever finishing, so nothing of it is restorable yet.\(errorDetail) Open it and run it once while you watch, so you can see where it stops."
            )
        }

        // ── 2. Repeated failure ──────────────────────────────────────────
        // Needs real run history: the single `lastRunStatus` field can't
        // express "three in a row". The fallback below handles the no-catalog
        // case with a deliberately weaker claim.
        // "Non-completed" per the spec at the top of this file, which
        // deliberately includes `.completedWithErrors`: three runs in a row
        // that each left files behind is a real, reportable condition — just a
        // milder one, hence the severity split below.
        let failureStreak = runs.prefix(while: { $0.outcome != .completed })
        if failureStreak.count >= repeatedFailureThreshold {
            let hard = failureStreak.contains { $0.outcome == .failed || $0.outcome == .aborted }
            let reason = failureStreak.compactMap { $0.stats.abortReason }.first
            let because = reason.map { " Last error: \($0)" } ?? errorDetail
            let since = lastSuccess.map { Self.approximateAge(from: $0, to: now) }
                ?? Self.approximateAge(from: failureStreak.last?.finishedAt ?? now, to: now)
            return alert(
                .repeatedFailure, hard ? .critical : .warning,
                "‘\(sync.name)’ keeps failing",
                hard
                    ? "The last \(failureStreak.count) runs of this backup didn't finish, so its destination has been out of date for \(since).\(because) Open the sync and run it once while you watch, so you can see which step it stops at."
                    : "The last \(failureStreak.count) runs finished with errors — some files were copied and some were not, so this backup is incomplete.\(because) Open the sync's log to see which files are being skipped."
            )
        }

        // ── 3. Guard abort ───────────────────────────────────────────────
        // The delete guard refusing a run is not a malfunction — it did its
        // job. But the backup did NOT happen, and it will not happen again
        // until a human decides whether the deletion was intended.
        if let latest = runs.first, latest.outcome == .aborted {
            let because = latest.stats.abortReason.map { " Reason: \($0)" } ?? errorDetail
            return alert(
                .guardAborted, .critical,
                "‘\(sync.name)’ was stopped for safety",
                "Enter Space refused to run this backup because it was about to delete an unusual amount of data at the destination, and it has not run since.\(because) Your existing backup is untouched. Open the sync to review what it wanted to remove, then approve it or fix the source."
            )
        }

        // ── 4. Last run didn't finish (fallback path) ────────────────────
        // Without a catalog we can't count a streak, but we CAN see that the
        // most recent run failed or was cancelled and nothing has fixed it
        // since. That state is what three of the user's syncs are sitting in
        // right now, and until it clears, everything changed since the last
        // good run is unprotected. Weaker claim than `repeatedFailure`, and
        // deliberately warning-not-critical: we don't know it's persistent.
        //
        // `failedRunSettlePeriod` keeps this off the heels of
        // ScheduledSyncManager's own failure notification for the same run.
        if runs.isEmpty,
           lastRunCompleted == false,
           let attempt = lastAttempt,
           now.timeIntervalSince(attempt) >= failedRunSettlePeriod {
            let statusWord = sync.lastRunStatus == .cancelled ? "was cancelled" : "failed"
            return alert(
                .repeatedFailure, .warning,
                "‘\(sync.name)’ didn't finish",
                "The last run of this backup \(statusWord) \(Self.approximateAge(from: attempt, to: now)) ago and it hasn't completed since, so anything you've changed since then isn't backed up.\(errorDetail) Open the sync and run it again — if it stops in the same place, the log will say why."
            )
        }

        // ── 5. Missed schedule ───────────────────────────────────────────
        // Only for syncs with a real interval to be late against. Volume-mount
        // and file-change syncs have no promised window — a drive that isn't
        // plugged in isn't a fault — and `BackupHealth`'s 7/30-day staleness
        // rule already covers the slow version of that case.
        //
        // The clock runs from the last SUCCESSFUL run, not the last attempt:
        // a sync that retries and fails hourly is not "up to date because it
        // tried recently".
        if let interval, let staleSince = lastSuccess ?? lastAttempt {
            let window = max(
                interval * missedWindowMultiplier,
                Self.usesOfflineCapableEndpoint(sync) ? offlineEndpointMissedWindow : minimumMissedWindow
            )
            let elapsed = now.timeIntervalSince(staleSince)
            if elapsed > window {
                let age = Self.approximateAge(from: staleSince, to: now)
                // Relative to the window, so "long dead" means the same thing
                // whether the sync runs hourly or targets a peer device.
                let severity: BackupAlert.Severity = elapsed > window * 3 ? .critical : .warning
                return alert(
                    .missedSchedule, severity,
                    "‘\(sync.name)’ hasn't run in \(age)",
                    "This backup is set to run \(Self.describeInterval(interval)), but it last completed \(age) ago — anything you've changed since then isn't backed up.\(errorDetail) Open Enter Space and run it now; if it keeps skipping, check that its source and destination are still reachable and that Enter Space is allowed to run in the background."
                )
            }
        }

        // ── 5. Flatline ──────────────────────────────────────────────────
        if let flat = flatlineAlert(for: sync, runs: runs, now: now, make: alert) {
            return flat
        }

        return nil
    }

    /// "Succeeding" runs that move nothing, for a month, on a sync that used to
    /// move data. That combination is the fingerprint of a stale security-scoped
    /// bookmark or a filter that accidentally excludes everything — the failure
    /// mode where every screen in the app says green.
    ///
    /// The evidence bar is deliberately high, because a backup of a genuinely
    /// static folder legitimately transfers zero bytes forever and must never be
    /// flagged. We require ALL of:
    ///   - the full window is covered by history (oldest run in it is ≥ a
    ///     window old), so we aren't judging a young sync;
    ///   - at least three successful runs in the window, so the sync IS running;
    ///   - every one of them transferred nothing;
    ///   - at least one of them CHECKED files, proving the source was reachable
    ///     and non-empty (a vanished source checks nothing — a different fault,
    ///     and misdiagnosing it would send the user hunting the wrong thing);
    ///   - and an older run that DID transfer data, i.e. this sync demonstrably
    ///     used to have something to copy.
    private nonisolated static func flatlineAlert(
        for sync: ScheduledSync,
        runs: [BackupRunSummary],
        now: Date,
        make alert: (BackupAlert.Kind, BackupAlert.Severity, String, String) -> BackupAlert
    ) -> BackupAlert? {
        let windowStart = now.addingTimeInterval(-flatlineInterval)
        let succeeded = runs.filter { $0.outcome == .completed || $0.outcome == .completedWithErrors }
        let inWindow = succeeded.filter { $0.finishedAt >= windowStart }
        let beforeWindow = succeeded.filter { $0.finishedAt < windowStart }

        guard inWindow.count >= 3 else { return nil }
        guard let oldestInWindow = inWindow.last,
              oldestInWindow.finishedAt <= windowStart.addingTimeInterval(flatlineInterval * 0.1)
        else { return nil }
        guard inWindow.allSatisfy({ $0.stats.bytesTransferred == 0 && $0.stats.filesTransferred == 0 }) else { return nil }
        guard inWindow.contains(where: { $0.stats.filesChecked > 0 }) else { return nil }
        guard beforeWindow.contains(where: { $0.stats.bytesTransferred > 0 }) else { return nil }

        return alert(
            .flatline, .warning,
            "‘\(sync.name)’ is backing up nothing",
            "This backup has run \(inWindow.count) times in the last month and reported success every time, but it hasn't copied a single file. That usually means its source folder permission was lost or a filter is excluding everything. Open the sync, confirm the source folder still opens, and run it once to see what it finds."
        )
    }

    /// One alert per sync about whether the backup has been PROVEN restorable.
    /// Separate from the run-state alert on purpose: a sync can be running
    /// perfectly and still be unverified, and those need different fixes.
    private nonisolated static func verificationAlert(
        for sync: ScheduledSync,
        runs: [BackupRunSummary],
        lastVerification: Date?,
        outcome: VerificationReport.Outcome?,
        now: Date
    ) -> BackupAlert? {

        func alert(
            _ kind: BackupAlert.Kind,
            _ severity: BackupAlert.Severity,
            _ title: String,
            _ body: String
        ) -> BackupAlert {
            BackupAlert(
                id: BackupAlert.makeID(kind: kind, syncID: sync.id),
                kind: kind,
                syncID: sync.id,
                syncName: sync.name,
                severity: severity,
                firstDetected: now,
                lastDetected: now,
                title: title,
                body: body
            )
        }

        // A failed drill outranks an overdue one — we didn't just fail to look,
        // we looked and didn't like what we saw.
        switch outcome {
        case .failed:
            return alert(
                .verificationFailed, .critical,
                "‘\(sync.name)’ failed its restore test",
                "Enter Space downloaded a sample of files from this backup and they didn't match the originals, so a restore from it can't be trusted right now. Open Recovery Confidence to see which files differed, then run the backup again to re-upload them."
            )
        case .partial:
            return alert(
                .verificationFailed, .warning,
                "‘\(sync.name)’ partly failed its test",
                "Some sampled files from this backup didn't match their originals. Most of it is fine, but the claim that everything is restorable no longer holds. Open Recovery Confidence to see which files differed, then re-run the backup."
            )
        case .passed, .skipped, .none:
            break
        }

        // Nothing to verify until something has been backed up. And don't nag
        // about a drill that couldn't run for reasons that aren't the backup's
        // fault (`.skipped` — offline, empty catalog): report the overdue state
        // only when enough time has genuinely passed.
        let successes = runs.filter { $0.outcome == .completed || $0.outcome == .completedWithErrors }
        guard let firstSuccess = successes.last?.finishedAt
            ?? (sync.lastRunStatus == .completed ? sync.lastRunDate : nil)
        else { return nil }

        let since = lastVerification ?? firstSuccess
        let elapsed = now.timeIntervalSince(since)
        guard elapsed > BackupVerification.drillInterval else { return nil }

        // DON'T NAG ABOUT WORK THE APP HAS TAKEN ON ITSELF.
        //
        // "Overdue a restore test" asks the user to go and run one. That is the
        // right ask when they have switched automatic testing OFF for this
        // destination — nobody else is going to do it. When it is ON, being
        // overdue is the app's own scheduling lag (the sweep drills one sync at
        // a time, and jitters), so telling the user about it hands them a chore
        // that is not theirs and buries the alerts that are.
        //
        // A FAILED drill still speaks, above — that is a real concern and it is
        // reported whether or not testing is automatic. Per the request: the
        // check runs on its own "and the user is only notified if there is a
        // potention concern".
        guard !sync.autoVerifyEnabled else { return nil }

        // Advisory by default: an unverified backup is very probably a fine
        // backup. It escalates to a warning only once it is twice overdue.
        let severity: BackupAlert.Severity =
            elapsed > BackupVerification.drillInterval * 2 ? .warning : .info
        let neverTested = lastVerification == nil
        return alert(
            .verificationOverdue, severity,
            neverTested ? "‘\(sync.name)’ has never been tested" : "‘\(sync.name)’ is overdue a restore test",
            neverTested
                ? "This backup has been running for \(Self.approximateAge(from: firstSuccess, to: now)) but Enter Space has never restored a sample from it to confirm the files come back intact. Open Recovery Confidence and run a restore test — it downloads a few files and takes a minute."
                : "The last restore test on this backup was \(Self.approximateAge(from: since, to: now)) ago. Testing is how you find out that a backup is unreadable BEFORE you need it. Open Recovery Confidence and run a restore test."
        )
    }

    /// Severity first, then a stable kind order, then sync name — so the list
    /// doesn't reshuffle between recomputes and the eye can track a row.
    private nonisolated static func sorted(_ alerts: [BackupAlert]) -> [BackupAlert] {
        let kindOrder: [BackupAlert.Kind: Int] = [
            .neverRan: 0, .repeatedFailure: 1, .guardAborted: 2, .missedSchedule: 3,
            .verificationFailed: 4, .flatline: 5, .verificationOverdue: 6,
            .catalogUnavailable: 7
        ]
        return alerts.sorted { l, r in
            if l.severity != r.severity { return l.severity > r.severity }
            let lk = kindOrder[l.kind] ?? 99
            let rk = kindOrder[r.kind] ?? 99
            if lk != rk { return lk < rk }
            return (l.syncName ?? "") < (r.syncName ?? "")
        }
    }

    // MARK: - Copy helpers

    /// Human duration for alert copy: "3 days", "6 weeks", "2 months". Rounded
    /// DOWN and coarse on purpose — "41 days" reads like a machine, and the
    /// exact number never changes what the user should do about it.
    nonisolated static func approximateAge(from: Date, to: Date) -> String {
        let seconds = max(0, to.timeIntervalSince(from))
        let minutes = Int(seconds / 60)
        let hours = Int(seconds / 3600)
        let days = Int(seconds / 86_400)
        if days >= 60 { return "\(days / 30) months" }
        if days >= 14 { return "\(days / 7) weeks" }
        if days >= 2 { return "\(days) days" }
        if hours >= 48 { return "2 days" }
        if hours >= 2 { return "\(hours) hours" }
        if minutes >= 2 { return "\(minutes) minutes" }
        return "moments"
    }

    /// True when this sync talks to something that is legitimately absent for
    /// long stretches, and therefore deserves the relaxed missed-schedule
    /// window rather than the interval-relative one.
    ///
    /// Two families:
    ///   - external volumes — `BackupHealth.usesExternalVolume` already draws
    ///     this line for the health banner (7 days vs 30); reusing it keeps the
    ///     two features from disagreeing about the same sync.
    ///   - peer devices — a `__device_<uuid>__` remote is another Mac of the
    ///     user's. Real data from the field: three syncs targeting peer devices
    ///     all went quiet on the same two days, which is what "the other
    ///     machine has been off" looks like, not a broken backup. At 75 days it
    ///     is still absolutely worth an alert; at 3 days it is not.
    nonisolated static func usesOfflineCapableEndpoint(_ sync: ScheduledSync) -> Bool {
        if BackupHealth.usesExternalVolume(sync) { return true }
        if sync.sourceRemote?.hasPrefix("__device_") == true { return true }
        if sync.destinationRemote?.hasPrefix("__device_") == true { return true }
        return false
    }

    /// "every 6 hours" / "every day" — phrased to slot into a sentence.
    nonisolated static func describeInterval(_ interval: TimeInterval) -> String {
        let minutes = Int(interval / 60)
        if minutes >= 2 * 24 * 60 { return "every \(minutes / (24 * 60)) days" }
        if minutes >= 24 * 60 { return "every day" }
        if minutes >= 120 { return "every \(minutes / 60) hours" }
        if minutes >= 60 { return "every hour" }
        return "every \(max(1, minutes)) minutes"
    }

    // MARK: - Live refresh

    private var timer: Timer?

    /// Recompute against live state and publish. Called on launch, on
    /// foreground, after every run, and from the periodic timer.
    func refresh() async {
        // Nothing is scheduled without a plan, so nothing is overdue.
        guard FreeAccess.automationAllowed else { return }
        let syncs = ScheduledSyncManager.shared.scheduledSyncs

        // The catalog is a local SQLite read of at most `runHistoryLimit` rows
        // per sync and never touches the network (see BackupCatalog's header),
        // so it's cheap enough to read inline. When it isn't open we fall back
        // to the `lastRunDate` / `lastRunStatus` fields on ScheduledSync — the
        // interval and never-ran checks still work off those — and raise
        // `.catalogUnavailable` so the degraded coverage is visible rather than
        // silently narrower.
        //
        // OPEN IT, don't just read `BackupCatalog.shared`. That property is only
        // populated by `BackupRunRecorder.catalog()`, which runs when a sync
        // FINISHES — so on every launch before the first run of the session it
        // was nil, and the watchdog told the user "Enter Space can't read its
        // backup catalog" when nothing whatsoever was wrong. Opening here makes
        // `catalogAvailable` mean what it says.
        //
        // Done on a background executor: the first `catalog()` call does the
        // keychain key lookup and opens the database, and every `runs` call is
        // SQLite + decrypt + decode under the catalog lock a finishing sync can
        // hold. This runs at launch, several times, on the main actor.
        let syncIDs = syncs.map(\.id)
        let runLimit = Self.runHistoryLimit
        let (catalogAvailable, runsBySync): (Bool, [UUID: [BackupRunSummary]]) =
            await Task.detached(priority: .utility) {
                guard let catalog = BackupRunRecorder.catalog() else { return (false, [:]) }
                var out: [UUID: [BackupRunSummary]] = [:]
                for id in syncIDs {
                    out[id] = catalog.runs(syncID: id, limit: runLimit)
                }
                return (true, out)
            }.value

        let reports = BackupVerificationRunner.shared.reports
        var lastVerification: [UUID: Date] = [:]
        var outcomes: [UUID: VerificationReport.Outcome] = [:]
        for (syncID, report) in reports {
            outcomes[syncID] = report.outcome
            // Only a drill that actually ran counts as "verified at". A skipped
            // drill proves nothing, so it must not reset the overdue clock.
            if report.outcome != .skipped {
                lastVerification[syncID] = report.finishedAt
            }
        }

        let now = Date()
        let computed = Self.evaluate(
            syncs: syncs,
            runsBySync: runsBySync,
            lastVerification: lastVerification,
            now: now,
            verificationOutcomes: outcomes,
            catalogAvailable: catalogAvailable
        )

        let merged = adoptLedgerState(for: computed, now: now)
        activeAlerts = merged
        await deliverNotifications(for: merged)
    }

    /// Start the periodic evaluation timer. Idempotent.
    func start() {
        guard timer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: Self.evaluationInterval, repeats: true) { _ in
            Task { @MainActor in await BackupWatchdog.shared.refresh() }
        }
        timer.tolerance = 15 * 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        Task { await refresh() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Escalation ledger

    /// What we remember about one condition between recomputes. Persisted, so
    /// that quitting and relaunching the app does NOT re-notify the user about
    /// a condition they were already told about — the single most obvious way
    /// this feature could become the thing people mute.
    private struct LedgerEntry: Codable {
        var firstDetected: Date
        var lastNotifiedAt: Date?
        /// How many rungs of the escalation ladder we've already delivered.
        var escalationStep: Int
        /// Severity at the last delivery, so a condition that gets WORSE can
        /// notify again immediately instead of waiting for the next rung.
        var lastNotifiedSeverity: Int?
        var acknowledgedAt: Date?
        /// Severity at the moment the user dismissed it. Dismissing hides the
        /// card entirely (see `adoptLedgerState`); this is what lets a
        /// condition that later gets WORSE come back instead of staying hidden
        /// forever. Added after the original ledger shipped, so it decodes
        /// leniently — an older entry simply has no recorded severity and is
        /// treated as dismissed at its current level.
        var acknowledgedSeverity: Int?
    }

    private var ledger: [String: LedgerEntry] = [:]
    private static let ledgerKey = "BackupWatchdogAlertLedger"

    /// Conditions below this severity never send a notification; they surface
    /// in the banner only. `.info` here means "worth knowing when you're
    /// already looking", which is not worth a push.
    private static let notificationSeverityFloor: BackupAlert.Severity = .warning

    /// Fold persisted state into the freshly computed alerts: carry each
    /// condition's ORIGINAL detection time forward (so "hasn't run in 6 weeks"
    /// doesn't reset to "just now" on every recompute) and drop ledger entries
    /// whose condition has cleared — which is also what makes a recurrence a
    /// genuinely new alert.
    private func adoptLedgerState(for alerts: [BackupAlert], now: Date) -> [BackupAlert] {
        var updated = alerts
        for index in updated.indices {
            let id = updated[index].id
            if let entry = ledger[id] {
                updated[index].firstDetected = entry.firstDetected
                updated[index].lastDetected = now
            } else {
                ledger[id] = LedgerEntry(
                    firstDetected: updated[index].firstDetected,
                    lastNotifiedAt: nil,
                    escalationStep: 0,
                    lastNotifiedSeverity: nil,
                    acknowledgedAt: nil,
                    acknowledgedSeverity: nil
                )
            }
        }
        let live = Set(updated.map(\.id))
        for id in Array(ledger.keys) where !live.contains(id) {
            ledger.removeValue(forKey: id)
            // Pull the (now stale) notification out of Notification Centre too,
            // so a resolved problem doesn't sit there looking unresolved.
            UNUserNotificationCenter.current()
                .removeDeliveredNotifications(withIdentifiers: [Self.notificationIdentifier(for: id)])
        }
        persistLedger()

        // DISMISSING HIDES THE CARD. The original design kept an acknowledged
        // alert on screen — muted, but present — on the theory that
        // acknowledging isn't fixing. In practice that reads as a banner you
        // cannot get rid of, which is its own kind of nagging, and a user who
        // can't clear a surface stops reading the surface.
        //
        // So a dismissed condition disappears, and comes back only when it has
        // something NEW to say:
        //   - it gets worse (severity above what was dismissed), or
        //   - it clears and later recurs — the ledger entry is dropped above
        //     when a condition goes away, so the recurrence is a fresh alert.
        // The condition itself is never forgotten; it stays queryable via
        // `isAcknowledged` for per-sync row indicators.
        return updated.filter { alert in
            guard let entry = ledger[alert.id], entry.acknowledgedAt != nil else { return true }
            let dismissedAt = entry.acknowledgedSeverity ?? alert.severity.rawValue
            return alert.severity.rawValue > dismissedAt
        }
    }

    /// Seconds after first detection at which escalation rung `step` is due.
    /// 0 → immediately, then 24h, then 72h, then weekly, forever. "Forever" is
    /// intentional: an unfixed broken backup does not become less broken, but
    /// once a week is a reminder rather than a nag.
    nonisolated static func escalationDelay(step: Int) -> TimeInterval {
        switch step {
        case ..<1:  return 0
        case 1:     return 24 * 60 * 60
        case 2:     return 72 * 60 * 60
        default:    return 72 * 60 * 60 + TimeInterval(step - 2) * 7 * 24 * 60 * 60
        }
    }

    /// Deliver notifications for alerts that are new or have escalated since
    /// the last delivery. Must never notify twice for an unchanged condition.
    ///
    /// Escalation ladder per alert id: first detection → notify; then notify
    /// again only after 24h, 72h, then weekly while it persists.
    func deliverNotifications(for alerts: [BackupAlert]) async {
        let now = Date()
        let streaks = Dictionary(
            uniqueKeysWithValues: ScheduledSyncManager.shared.scheduledSyncs.map { ($0.id, $0.failureStreak) }
        )
        for alert in alerts {
            guard alert.severity >= Self.notificationSeverityFloor else { continue }
            guard var entry = ledger[alert.id] else { continue }
            // The failure classifier has the final say on interrupting.
            //
            // This watchdog is the app's SECOND notifier, and it fires its
            // first notification the moment a condition is detected — three
            // consecutive failed runs, for `.repeatedFailure`. For a
            // destination that is merely offline, or a keychain that is
            // merely locked, that is precisely the notification the owner
            // asked not to receive: "I don't want to be annoyed with failures
            // beyond my control as a user." Fixing only
            // `ScheduledSyncManager` and leaving this alone would have moved
            // the nagging rather than removed it.
            //
            // The alert itself is NOT suppressed — it still appears in the
            // backup-health banner and on the badge, where the owner can go
            // and look. Only the interruption waits.
            guard Self.conditionIsWorthInterrupting(alert, streaks: streaks, now: now) else {
                continue
            }
            // Acknowledged means "I know, stop telling me" — the alert stays
            // on the badge until the condition clears, but it goes quiet.
            guard entry.acknowledgedAt == nil else { continue }

            let age = now.timeIntervalSince(entry.firstDetected)
            let rungDue = age >= Self.escalationDelay(step: entry.escalationStep)
            let gotWorse = entry.lastNotifiedSeverity.map { alert.severity.rawValue > $0 } ?? false
            guard rungDue || gotWorse else { continue }

            send(alert)

            entry.lastNotifiedAt = now
            entry.lastNotifiedSeverity = alert.severity.rawValue
            // Advance past every rung already behind us, so a laptop that was
            // off for a fortnight sends ONE notification on wake, not four.
            var step = entry.escalationStep + 1
            while age >= Self.escalationDelay(step: step) { step += 1 }
            entry.escalationStep = step
            ledger[alert.id] = entry
        }
        persistLedger()
    }

    /// Whether a run-failure condition has earned an interruption yet.
    ///
    /// Only the two kinds that describe "your runs keep failing" are gated:
    /// they are the ones whose cause is usually environmental. `.guardAborted`
    /// (a backup refused for safety), `.flatline` (a backup that reports
    /// success while moving nothing), the verification alerts and
    /// `.catalogUnavailable` all describe something the owner genuinely needs
    /// to decide about, and pass through untouched.
    nonisolated static func conditionIsWorthInterrupting(
        _ alert: BackupAlert,
        streaks: [UUID: SyncFailureStreak],
        now: Date
    ) -> Bool {
        switch alert.kind {
        case .repeatedFailure, .missedSchedule, .neverRan:
            break
        case .guardAborted, .flatline, .verificationOverdue,
             .verificationFailed, .catalogUnavailable:
            return true
        }

        guard let syncID = alert.syncID, let streak = streaks[syncID] else { return true }
        // No classification yet (an older install, or a sync that has never
        // reached the new bookkeeping) — say it, rather than swallow it.
        guard let reason = streak.lastReason else { return true }
        // Something the owner can actually fix goes out immediately.
        if reason.isActionable { return true }
        // Environmental: wait for the same sustained threshold the run
        // notifier uses, so the two notifiers cannot disagree about when a
        // problem has become real.
        guard let began = streak.firstFailureDate else { return false }
        return streak.consecutiveFailures >= SyncFailureStreak.sustainedFailureMinimumAttempts
            && now.timeIntervalSince(began) >= SyncFailureStreak.sustainedFailureWindow
    }

    /// Mark an alert acknowledged. Suppresses NOTIFICATIONS for it, but the
    /// alert stays in `activeAlerts` (and therefore on the badge) until the
    /// underlying condition clears. Acknowledging is not fixing.
    func acknowledge(alertID: String) {
        guard var entry = ledger[alertID] else { return }
        entry.acknowledgedAt = Date()
        entry.acknowledgedSeverity = activeAlerts.first { $0.id == alertID }?.severity.rawValue
        ledger[alertID] = entry
        persistLedger()
        UNUserNotificationCenter.current()
            .removeDeliveredNotifications(withIdentifiers: [Self.notificationIdentifier(for: alertID)])
        // Drop it from the published list immediately rather than waiting for
        // the next refresh — dismissing should feel like dismissing.
        activeAlerts.removeAll { $0.id == alertID }
    }

    /// True when the user has acknowledged this condition's CURRENT occurrence.
    /// The banner uses it to mute a row's prominence without hiding it.
    func isAcknowledged(alertID: String) -> Bool {
        ledger[alertID]?.acknowledgedAt != nil
    }

    // MARK: - Notification delivery
    //
    // ScheduledSyncManager has its own private `sendNotification` for run
    // outcomes. This is deliberately separate rather than shared: run
    // notifications are one-shot events keyed to a UUID, whereas these are
    // long-lived CONDITIONS keyed to a stable identifier so each redelivery
    // replaces the previous entry in Notification Centre instead of stacking
    // eight copies of the same complaint.

    private nonisolated static func notificationIdentifier(for alertID: String) -> String {
        "backup.watchdog.\(alertID)"
    }

    private func send(_ alert: BackupAlert) {
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.threadIdentifier = "enterspace.backup.watchdog"
        content.userInfo = ["watchdogAlertID": alert.id, "watchdogAlertKind": alert.kind.rawValue]

        #if os(macOS)
        content.sound = alert.severity == .critical ? .defaultCritical : .default
        #else
        content.sound = .default
        #endif

        let request = UNNotificationRequest(
            identifier: Self.notificationIdentifier(for: alert.id),
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("❌ Watchdog notification failed: \(error)")
            } else {
                print("🔔 Watchdog: \(alert.title)")
            }
        }
    }

    // MARK: - Ledger persistence

    private func persistLedger() {
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        UserDefaults.standard.set(data, forKey: Self.ledgerKey)
    }

    private static func loadLedger() -> [String: LedgerEntry] {
        guard let data = UserDefaults.standard.data(forKey: ledgerKey),
              let decoded = try? JSONDecoder().decode([String: LedgerEntry].self, from: data)
        else { return [:] }
        return decoded
    }
}
