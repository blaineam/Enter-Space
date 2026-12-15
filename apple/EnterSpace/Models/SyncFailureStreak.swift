//
//  SyncFailureStreak.swift
//  EnterSpace
//
//  Per-sync memory of how long something has been going wrong, and the one
//  place that decides whether to interrupt the owner about it.
//
//  The owner's rule, in their words: "if a destination is unavailable for
//  one scheduled run that shouldn't be a bother but if scheduled run fails
//  for an extended time of attempted runs say like 7 days then I want to be
//  notified."
//
//  So: one failed run is silent. A week of failed ATTEMPTS — attempts, not
//  merely elapsed days, so a sync that never got the chance to run cannot
//  trip it — notifies exactly once, names the sync, the date it last
//  succeeded, and the dominant reason. After that it goes quiet again and
//  escalates only on a much longer interval. The first success clears
//  everything.
//
//  Nothing here writes to disk or touches the network: it is a value type
//  stored inside `ScheduledSync`, which is already persisted on every run.
//  That keeps the whole rule unit-testable and puts the state exactly where
//  the status row can read it.
//

import Foundation

/// What, if anything, to tell the owner about a run that just failed.
enum SyncNotificationDecision: Equatable, Sendable {
    /// Say nothing. The failure is still recorded and visible in the
    /// sync's status row and history — this only means "do not interrupt".
    case silent

    /// Something only the owner can fix, and we haven't already told them
    /// about this same problem.
    case actionable(SyncFailureKind)

    /// This sync has been failing for a sustained stretch. Notify once.
    case sustained(kind: SyncFailureKind, lastSuccess: Date?, attempts: Int)
}

/// Rolling per-sync failure state.
///
/// Stored on `ScheduledSync` and encoded with it. Every field is optional
/// or defaulted so an older saved sync decodes into a clean, empty streak.
struct SyncFailureStreak: Codable, Equatable, Sendable {

    // MARK: Thresholds

    /// How long a sync must have been failing before it is worth an
    /// interruption. The owner named seven days.
    static let sustainedFailureWindow: TimeInterval = 7 * 24 * 60 * 60

    /// How many runs must have ACTUALLY BEEN ATTEMPTED in that window.
    ///
    /// Elapsed time alone is not enough: a sync that was disabled, or whose
    /// trigger never fired, has not "been failing for a week" — it simply
    /// hasn't run. Requiring attempts as well means the notification always
    /// describes something the app really tried and really couldn't do.
    ///
    /// Seven is one attempt per day for a daily sync. Note that seven
    /// attempts only SPAN six days — the gap between the first and the
    /// seventh — so a daily sync satisfies both halves of the rule on its
    /// eighth consecutive failure, which is the first one that is a full week
    /// after the streak began. That is the intended reading: "a week of
    /// failures", not "six days of failures".
    ///
    /// A sync scheduled less often than daily therefore needs more than seven
    /// days to reach it, which is also the correct reading of "an extended
    /// time of attempted runs" — a weekly backup that fails once has not been
    /// failing for a week.
    static let sustainedFailureMinimumAttempts = 7

    /// After the one sustained notification, stay quiet this long before
    /// escalating. Deliberately much longer than the window so a
    /// destination that is dead for a month produces two notifications, not
    /// thirty.
    static let sustainedEscalationInterval: TimeInterval = 30 * 24 * 60 * 60

    /// An actionable problem notifies once per distinct problem. If the
    /// SAME problem is still there after this long, say it once more.
    static let actionableRenotifyInterval: TimeInterval = 7 * 24 * 60 * 60

    /// First back-off after a rate-limited run, doubling per consecutive
    /// rate-limited run up to `rateLimitBackoffMaximum`. Half an hour is
    /// long enough for a per-minute or per-hour bucket to refill and short
    /// enough that an hourly sync loses at most one slot.
    static let rateLimitBackoffBase: TimeInterval = 30 * 60
    static let rateLimitBackoffMaximum: TimeInterval = 24 * 60 * 60

    // MARK: State

    /// Consecutive failed ATTEMPTS since the last clean run.
    var consecutiveFailures: Int = 0
    /// When the current streak of failures began.
    var firstFailureDate: Date?
    /// The most recent failed attempt.
    var lastFailureDate: Date?
    /// The last time this sync completed without real errors. Nil means it
    /// has never succeeded (or predates this bookkeeping).
    var lastSuccessDate: Date?
    /// Why the most recent attempt failed.
    var lastReason: SyncFailureKind?
    /// The raw error behind `lastReason`, kept so a `.unknown` classification
    /// is still diagnosable from the status row without opening the log.
    var lastErrorText: String?

    /// When the sustained-failure notification was last sent.
    var sustainedNotifiedAt: Date?
    /// Which actionable problem the owner was last told about, and when.
    /// The signature is the kind's raw value — one notification per DISTINCT
    /// problem, not one per run.
    var actionableSignature: String?
    var actionableNotifiedAt: Date?

    /// Consecutive runs that ended in `.rateLimited`. Drives the back-off.
    var consecutiveRateLimits: Int = 0
    /// Scheduled triggers are skipped until this instant. Never blocks a
    /// manual "Run Now" — the owner asking for it overrides any back-off.
    var backoffUntil: Date?

    init() {}

    // MARK: Recording

    /// A clean run. Clears everything, including the notification
    /// bookkeeping, so the next genuine problem can speak up immediately.
    mutating func recordSuccess(at now: Date = Date()) {
        consecutiveFailures = 0
        firstFailureDate = nil
        lastFailureDate = nil
        lastReason = nil
        lastErrorText = nil
        lastSuccessDate = now
        sustainedNotifiedAt = nil
        actionableSignature = nil
        actionableNotifiedAt = nil
        consecutiveRateLimits = 0
        backoffUntil = nil
    }

    /// A run that moved data but reported some real errors.
    ///
    /// Not a streak failure: the destination did receive the transfer, and
    /// counting it would let a sync with three permanently unreadable files
    /// trip the seven-day notification forever. The reason is still
    /// recorded so the status row can show it, and any notification about
    /// it still goes through the same de-duplication.
    @discardableResult
    mutating func recordPartialSuccess(
        kind: SyncFailureKind,
        text: String?,
        at now: Date = Date()
    ) -> SyncNotificationDecision {
        consecutiveFailures = 0
        firstFailureDate = nil
        lastSuccessDate = now
        lastFailureDate = now
        lastReason = kind
        lastErrorText = text
        sustainedNotifiedAt = nil
        consecutiveRateLimits = 0
        backoffUntil = nil

        // There is no streak to wait for — the run finished — so the only
        // question is whether the owner has already been told about this
        // exact problem. One notification per distinct problem, not one per
        // run, which is the difference between a useful warning and the
        // weekly nag the owner asked to be rid of.
        return claimActionableNotification(for: kind, at: now) ? .actionable(kind) : .silent
    }

    /// A run that was cut short — the Mac slept, the app was quit, the RC
    /// server was restarted under it. Its result is unknown, and unknown is
    /// not failed.
    ///
    /// Counters and `lastReason` are left exactly as they were. Incrementing
    /// them was letting three installs in a day walk a sync toward the
    /// sustained-failure notification, and letting an interruption overwrite
    /// a REAL prior reason on the status row with "Run interrupted". Only the
    /// text is kept, so the history can say what happened.
    @discardableResult
    mutating func recordInterruption(
        text: String?,
        at now: Date = Date()
    ) -> SyncNotificationDecision {
        lastErrorText = text
        return .silent
    }

    /// A failed attempt. Returns what to tell the owner, if anything.
    @discardableResult
    mutating func recordFailure(
        kind: SyncFailureKind,
        text: String?,
        at now: Date = Date()
    ) -> SyncNotificationDecision {
        // Routed here rather than at every call site so no caller can forget.
        if kind == .interrupted { return recordInterruption(text: text, at: now) }
        consecutiveFailures += 1
        if firstFailureDate == nil { firstFailureDate = now }
        lastFailureDate = now
        lastReason = kind
        lastErrorText = text

        if kind == .rateLimited {
            consecutiveRateLimits += 1
            backoffUntil = now.addingTimeInterval(Self.rateLimitBackoff(for: consecutiveRateLimits))
        } else {
            consecutiveRateLimits = 0
            backoffUntil = nil
        }

        // An actionable problem doesn't wait a week — but it still speaks
        // at most once per distinct problem.
        if kind.isActionable {
            return claimActionableNotification(for: kind, at: now) ? .actionable(kind) : .silent
        }

        // Environmental: silent until it has persisted long enough to be
        // real. Both conditions must hold — enough attempts AND enough
        // wall-clock.
        guard consecutiveFailures >= Self.sustainedFailureMinimumAttempts,
              let began = firstFailureDate,
              now.timeIntervalSince(began) >= Self.sustainedFailureWindow else {
            return .silent
        }

        if let told = sustainedNotifiedAt {
            guard now.timeIntervalSince(told) >= Self.sustainedEscalationInterval else {
                return .silent
            }
        }
        sustainedNotifiedAt = now
        return .sustained(kind: kind, lastSuccess: lastSuccessDate, attempts: consecutiveFailures)
    }

    /// Claims the right to interrupt the owner about `kind`, if they have not
    /// already been told about that same problem recently.
    ///
    /// Returns true at most once per distinct problem per
    /// `actionableRenotifyInterval`. A DIFFERENT problem always gets through
    /// immediately — "your token expired" and "you're out of space" are not
    /// the same news.
    private mutating func claimActionableNotification(
        for kind: SyncFailureKind,
        at now: Date
    ) -> Bool {
        let signature = kind.rawValue
        let alreadyTold = actionableSignature == signature
        let toldRecently = actionableNotifiedAt.map {
            now.timeIntervalSince($0) < Self.actionableRenotifyInterval
        } ?? false
        guard !alreadyTold || !toldRecently else { return false }
        actionableSignature = signature
        actionableNotifiedAt = now
        return true
    }

    /// Exponential back-off, capped. `attempt` is 1-based.
    static func rateLimitBackoff(for attempt: Int) -> TimeInterval {
        guard attempt > 0 else { return rateLimitBackoffBase }
        // Cap the exponent before it can overflow `pow`'s useful range.
        let steps = min(attempt - 1, 16)
        let delay = rateLimitBackoffBase * pow(2.0, Double(steps))
        return min(delay, rateLimitBackoffMaximum)
    }

    /// Whether a SCHEDULED trigger should be held off right now.
    func isBackingOff(at now: Date = Date()) -> Bool {
        guard let until = backoffUntil else { return false }
        return now < until
    }

    // MARK: Display

    /// One line for the sync's status row, so a suppressed failure is
    /// always visible somewhere even though it never interrupted anyone.
    ///
    /// Nil when there is nothing to report.
    var statusSummary: String? {
        guard let reason = lastReason else { return nil }
        if consecutiveFailures <= 0 { return reason.shortDescription }
        if consecutiveFailures == 1 { return reason.shortDescription }
        return String(localized: "\(reason.shortDescription) — \(consecutiveFailures) failed attempts")
    }
}
