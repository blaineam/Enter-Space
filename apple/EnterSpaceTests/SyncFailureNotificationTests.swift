//
//  SyncFailureNotificationTests.swift
//  EnterSpaceTests
//
//  Covers the machinery that decides whether a failed sync run is worth
//  interrupting its owner about:
//
//  - `SyncFailureClassifier`, against a table of error strings harvested
//    from this Mac's own EnterSpace.log and rclone-debug.log,
//  - `SyncFailureStreak`'s seven-day rule, including clear-on-success and
//    the no-re-nag guarantee,
//  - the poll loop's termination conditions (a vanished job, and the hard
//    ceiling) against the exact `job/status` payloads observed in the wild,
//  - the stale-in-flight reaper, against the real duration of the wedge
//    this work was written to fix,
//  - the stall detector: firing on a degraded transfer, staying quiet on a
//    slow-but-progressing one.
//

import XCTest
@testable import EnterSpace

final class SyncFailureNotificationTests: XCTestCase {

    /// Fixed clock. Every test that cares about time arithmetic works
    /// forward from here so nothing depends on when the suite runs.
    private let t0 = Date(timeIntervalSince1970: 1_780_000_000)

    private func days(_ n: Double) -> TimeInterval { n * 24 * 60 * 60 }
    private func hours(_ n: Double) -> TimeInterval { n * 60 * 60 }

    /// The attempt on which a DAILY sync first satisfies both halves of the
    /// rule.
    ///
    /// Seven attempts only span six days — the gap between the first failure
    /// and the seventh. A full seven days of failing has therefore elapsed on
    /// the EIGHTH consecutive failure, and that is when the notification is
    /// due. Spelled out here because it is the difference between "a week of
    /// failures" and "six days of failures", and only one of those is what
    /// the owner asked for.
    private var dailyAttemptThatCompletesTheWeek: Int {
        SyncFailureStreak.sustainedFailureMinimumAttempts + 1
    }

    /// Fails `count` times, one day apart, starting a day after `t0`.
    private func failDaily(
        _ streak: inout SyncFailureStreak,
        kind: SyncFailureKind,
        text: String,
        count: Int
    ) -> [SyncNotificationDecision] {
        (1...count).map { day in
            streak.recordFailure(kind: kind, text: text,
                                 at: t0.addingTimeInterval(days(Double(day))))
        }
    }

    // MARK: - Classifier: real strings from the owner's logs

    /// Every string in this table was taken verbatim (modulo shortening)
    /// from `EnterSpace.log`, `rclone-debug.log`, or an error path in this
    /// codebase. If a future rclone or macOS release changes one of these
    /// spellings, this table is where it shows up.
    func testClassifiesRealErrorStrings() {
        let table: [(String, SyncFailureKind)] = [
            // --- observed in EnterSpace.log ---
            ("Failed to store device-local data enter-space-fpe-cache-key: -25308",
             .keychainLocked),
            ("Failed to retrieve enter-space-shared-password: -25308",
             .keychainLocked),
            ("job not found", .interrupted),
            ("Failed to get resource values for /Volumes/Enter Space: Error Domain=NSPOSIXErrorDomain Code=5 \"Input/output error\"",
             .volumeUnavailable),

            // --- observed in rclone-debug.log ---
            ("didn't find section in config file (\"Stronghold\")", .destinationMissing),
            ("didn't find section in config file (\"OneDrive\")", .destinationMissing),
            ("Update ReadFrom failed: context canceled", .interrupted),
            ("write tcp 127.0.0.1:5572->127.0.0.1:49216: write: broken pipe",
             .destinationOffline),

            // --- rclone / backend failures this app is known to hit ---
            ("failed to make remote \"Offsite:backups\" to copy: stat failed: connection lost",
             .destinationOffline),
            ("HTTP 429 Too Many Requests", .rateLimited),
            ("userRateLimitExceeded: Rate Limit Exceeded", .rateLimited),
            ("Error 403: The request is being throttled", .rateLimited),
            ("storageQuotaExceeded: The user's Drive storage quota has been exceeded.",
             .quotaExhausted),
            ("write /Volumes/Archive/x: no space left on device", .quotaExhausted),
            ("oauth2: cannot fetch token: 400 Bad Request invalid_grant",
             .credentials),
            ("401 Unauthorized", .credentials),
            ("couldn't fetch token - maybe it has expired? - refresh with \"rclone config reconnect\"",
             .credentials),
            // The SAME 401, but from the app's own loopback RC server. This
            // is the Home→NAS case: the shared password rolled mid-run, the
            // in-process rclone rejected us, and the run was reported as
            // "Sign-in needed" against an SFTP remote whose key was fine.
            // The marker must beat the bare "401" match below it.
            ("\(SyncFailureClassifier.rcLoopbackMarker) HTTP 401 from the local rclone RC server. Unauthorized",
             .interrupted),
            ("\(SyncFailureClassifier.rcLoopbackMarker) Sync operation failed with HTTP 403",
             .interrupted),
            ("dial tcp: lookup s3.example.com: no such host", .networkUnreachable),
            ("connect: network is unreachable", .networkUnreachable),
            ("Get \"https://example.com\": net/http: TLS handshake timeout",
             .destinationOffline),
            ("connect: connection refused", .destinationOffline),
            ("502 Bad Gateway", .destinationOffline),
            ("open /Users/me/Library/Group Containers/x: operation not permitted",
             .permissionDenied),
            ("/System/Library/Whatever: permission denied", .permissionDenied),
            ("open /Users/me/Projects/Archive: no such file or directory", .pathMissing)
        ]

        for (text, expected) in table {
            XCTAssertEqual(
                SyncFailureClassifier.classify(text),
                expected,
                "classifying \(text.prefix(70))"
            )
        }
    }

    /// The actionable/environmental split IS the notification policy. Only
    /// four kinds may interrupt on their first occurrence.
    func testOnlyOwnerFixableKindsAreActionable() {
        let actionable = SyncFailureKind.allCases.filter(\.isActionable)
        XCTAssertEqual(
            Set(actionable),
            [.credentials, .quotaExhausted, .destinationMissing, .pathMissing]
        )
    }

    /// The guard that stops a future macOS release from inventing a nag: an
    /// error string nothing recognises must land on `.unknown`, and
    /// `.unknown` must be environmental.
    func testUnrecognizedErrorIsEnvironmentalNotActionable() {
        let kind = SyncFailureClassifier.classify(
            "ESomethingNewInMacOS29: the widget frobnicator declined"
        )
        XCTAssertEqual(kind, .unknown)
        XCTAssertFalse(kind.isActionable)
    }

    /// Empty and whitespace error text is unknown, not a crash and not an
    /// actionable claim about a problem nobody described.
    func testEmptyErrorTextIsUnknown() {
        XCTAssertEqual(SyncFailureClassifier.classify(nil), .unknown)
        XCTAssertEqual(SyncFailureClassifier.classify("   \n "), .unknown)
    }

    /// An OS upgrade newly protecting a system path must not be reported as
    /// "a folder you chose is missing" — the owner did not choose it and
    /// cannot restore it.
    func testMissingSystemPathIsEnvironmentalNotAMissingFolder() {
        let systemSource = SyncFailureClassifier.classify(
            "no such file or directory",
            sourcePath: "/Users/me/Library/Containers/com.apple.Something"
        )
        XCTAssertEqual(systemSource, .permissionDenied)
        XCTAssertFalse(systemSource.isActionable)

        // The owner's own folder going missing IS theirs to fix.
        let ownSource = SyncFailureClassifier.classify(
            "no such file or directory",
            sourcePath: "/Users/me/Projects"
        )
        XCTAssertEqual(ownSource, .pathMissing)
        XCTAssertTrue(ownSource.isActionable)
    }

    /// Throttling must win over quota: backends spell rate limits with the
    /// word "exceeded" too, and a rate limit is not a full disk.
    func testRateLimitWinsOverQuotaWording() {
        XCTAssertEqual(
            SyncFailureClassifier.classify("Rate Limit Exceeded for user quota metric"),
            .rateLimited
        )
    }

    /// Every kind must offer advice — a notification whose body says only
    /// what broke is the "Sync Error with no object" this work removes.
    func testEveryKindHasAdviceAndALabel() {
        for kind in SyncFailureKind.allCases {
            XCTAssertFalse(kind.advice.isEmpty, "\(kind) has no advice")
            XCTAssertFalse(kind.shortDescription.isEmpty, "\(kind) has no label")
        }
    }

    // MARK: - The seven-day rule

    /// One failed run is silent. This is the whole complaint, in one test.
    func testSingleEnvironmentalFailureIsSilent() {
        var streak = SyncFailureStreak()
        streak.recordSuccess(at: t0)
        let decision = streak.recordFailure(
            kind: .destinationOffline, text: "connection refused", at: t0.addingTimeInterval(hours(1))
        )
        XCTAssertEqual(decision, .silent)
        XCTAssertEqual(streak.consecutiveFailures, 1)
    }

    /// Enough elapsed days but not enough ATTEMPTS: a sync that barely ran
    /// has not "been failing for a week", it has been idle.
    func testElapsedWeekWithoutEnoughAttemptsStaysSilent() {
        var streak = SyncFailureStreak()
        for i in 0..<(SyncFailureStreak.sustainedFailureMinimumAttempts - 1) {
            let decision = streak.recordFailure(
                kind: .destinationOffline,
                text: "connection refused",
                at: t0.addingTimeInterval(days(Double(i) * 1.5))
            )
            XCTAssertEqual(decision, .silent, "attempt \(i + 1) should be silent")
        }
    }

    /// Enough attempts but crammed into a day: a flapping destination on a
    /// five-minute schedule is not a week-long outage.
    func testEnoughAttemptsInsideOneDayStaysSilent() {
        var streak = SyncFailureStreak()
        for i in 0..<20 {
            let decision = streak.recordFailure(
                kind: .networkUnreachable,
                text: "network is unreachable",
                at: t0.addingTimeInterval(hours(Double(i)))
            )
            XCTAssertEqual(decision, .silent, "attempt \(i + 1) inside a day should be silent")
        }
    }

    /// Seven daily attempts across seven days: notify, once, with the date
    /// it last worked and the reason.
    func testSustainedFailureNotifiesOnceAfterSevenDaysOfAttempts() {
        var streak = SyncFailureStreak()
        streak.recordSuccess(at: t0)

        let decisions = failDaily(&streak, kind: .destinationOffline,
                                  text: "connection refused",
                                  count: dailyAttemptThatCompletesTheWeek)

        XCTAssertTrue(decisions.dropLast().allSatisfy { $0 == .silent },
                      "nothing before a full week of failures may interrupt")
        guard case .sustained(let kind, let lastSuccess, let attempts) = decisions.last else {
            return XCTFail("expected a sustained notification, got \(String(describing: decisions.last))")
        }
        XCTAssertEqual(kind, .destinationOffline)
        XCTAssertEqual(lastSuccess, t0)
        XCTAssertEqual(attempts, dailyAttemptThatCompletesTheWeek)
    }

    /// And then it shuts up. Notifying daily after the first one would be
    /// the same nagging in a longer wrapper.
    func testSustainedFailureDoesNotNagAfterTheFirstNotification() {
        var streak = SyncFailureStreak()
        _ = failDaily(&streak, kind: .volumeUnavailable, text: "not mounted",
                      count: dailyAttemptThatCompletesTheWeek)
        // Three more weeks of daily failures, all silent.
        for i in (dailyAttemptThatCompletesTheWeek + 1)...29 {
            let decision = streak.recordFailure(
                kind: .volumeUnavailable, text: "not mounted",
                at: t0.addingTimeInterval(days(Double(i)))
            )
            XCTAssertEqual(decision, .silent, "day \(i) should not re-notify")
        }
    }

    /// It does escalate eventually — but on a scale of months, not days.
    func testSustainedFailureEscalatesOnlyAfterTheLongInterval() {
        var streak = SyncFailureStreak()
        _ = failDaily(&streak, kind: .volumeUnavailable, text: "not mounted",
                      count: dailyAttemptThatCompletesTheWeek)
        XCTAssertNotNil(streak.sustainedNotifiedAt, "the first notification must have fired")
        let firstNotification = t0.addingTimeInterval(days(Double(dailyAttemptThatCompletesTheWeek)))
        let escalation = streak.recordFailure(
            kind: .volumeUnavailable, text: "not mounted",
            at: firstNotification.addingTimeInterval(SyncFailureStreak.sustainedEscalationInterval)
        )
        guard case .sustained = escalation else {
            return XCTFail("expected an escalation, got \(escalation)")
        }
    }

    /// A single success wipes the slate — including the "already told them"
    /// bookkeeping, so the next genuine problem is heard immediately.
    func testSuccessClearsTheStreakAndTheNotificationMemory() {
        var streak = SyncFailureStreak()
        _ = failDaily(&streak, kind: .destinationOffline, text: "refused",
                      count: dailyAttemptThatCompletesTheWeek)
        XCTAssertNotNil(streak.sustainedNotifiedAt)

        let recovery = t0.addingTimeInterval(days(Double(dailyAttemptThatCompletesTheWeek) + 1))
        streak.recordSuccess(at: recovery)
        XCTAssertEqual(streak.consecutiveFailures, 0)
        XCTAssertNil(streak.firstFailureDate)
        XCTAssertNil(streak.lastReason)
        XCTAssertNil(streak.sustainedNotifiedAt)
        XCTAssertEqual(streak.lastSuccessDate, recovery)

        // The clock restarts: one failure after recovery is silent again.
        XCTAssertEqual(
            streak.recordFailure(kind: .destinationOffline, text: "refused",
                                 at: recovery.addingTimeInterval(days(1))),
            .silent
        )
    }

    // MARK: - Actionable failures

    /// Something the owner can fix does not wait a week.
    func testActionableFailureNotifiesImmediately() {
        var streak = SyncFailureStreak()
        let decision = streak.recordFailure(
            kind: .credentials, text: "401 Unauthorized", at: t0
        )
        XCTAssertEqual(decision, .actionable(.credentials))
    }

    /// ...but it says it once, not once per run.
    func testActionableFailureDeduplicatesPerDistinctProblem() {
        var streak = SyncFailureStreak()
        XCTAssertEqual(
            streak.recordFailure(kind: .credentials, text: "401", at: t0),
            .actionable(.credentials)
        )
        for i in 1...10 {
            XCTAssertEqual(
                streak.recordFailure(kind: .credentials, text: "401",
                                     at: t0.addingTimeInterval(hours(Double(i)))),
                .silent,
                "repeat \(i) of the same problem should be silent"
            )
        }
        // A DIFFERENT problem is different news and gets through at once.
        XCTAssertEqual(
            streak.recordFailure(kind: .quotaExhausted, text: "quota exceeded",
                                 at: t0.addingTimeInterval(hours(11))),
            .actionable(.quotaExhausted)
        )
    }

    /// The same unfixed problem is worth repeating eventually — on the same
    /// scale as the sustained rule, not daily.
    func testActionableFailureRepeatsAfterTheRenotifyInterval() {
        var streak = SyncFailureStreak()
        _ = streak.recordFailure(kind: .quotaExhausted, text: "full", at: t0)
        let later = t0.addingTimeInterval(SyncFailureStreak.actionableRenotifyInterval + 60)
        XCTAssertEqual(
            streak.recordFailure(kind: .quotaExhausted, text: "full", at: later),
            .actionable(.quotaExhausted)
        )
    }

    /// A run that moved data is a success for streak purposes, even with
    /// errors — otherwise a handful of permanently unreadable files would
    /// trip the seven-day notification forever.
    /// An interruption — sleep, quit, restart — is not a failure and must not
    /// walk the sync toward the sustained-failure notification. Three installs
    /// in one day had put a "3 failed attempts" badge on a healthy sync.
    func testInterruptionDoesNotAccumulateAStreak() {
        var streak = SyncFailureStreak()
        for i in 0..<20 {
            let decision = streak.recordFailure(
                kind: .interrupted, text: "This run was interrupted",
                at: t0.addingTimeInterval(days(Double(i)))
            )
            XCTAssertEqual(decision, .silent)
            XCTAssertEqual(streak.consecutiveFailures, 0)
        }
        XCTAssertNil(streak.lastReason, "an interruption is not a reason the status row should show")
        XCTAssertNil(streak.statusSummary)
    }

    /// An interruption must not overwrite a REAL prior reason either.
    func testInterruptionLeavesARealReasonStanding() {
        var streak = SyncFailureStreak()
        _ = streak.recordFailure(kind: .quotaExhausted, text: "no space left", at: t0)
        _ = streak.recordFailure(kind: .interrupted, text: "interrupted", at: t0.addingTimeInterval(days(1)))
        XCTAssertEqual(streak.lastReason, .quotaExhausted)
        XCTAssertEqual(streak.consecutiveFailures, 1)
    }

    /// A byte count is not an HTTP status. `3544571904` contains "504" and was
    /// being read as a 504 Gateway Timeout; anything with "401" in it was
    /// being read as a credentials failure. Standalone codes must still match.
    func testAByteCountIsNotAnHTTPStatus() {
        let grew = "corrupted on transfer: sizes differ src(Local file system at /Users/x) 3541504000 vs dst(sftp://y) 3544571904"
        XCTAssertNotEqual(SyncFailureClassifier.classify(grew), .destinationOffline)
        XCTAssertNotEqual(SyncFailureClassifier.classify("failed to copy: read 1401 bytes at offset 44013"), .credentials)
        XCTAssertNotEqual(SyncFailureClassifier.classify("RequestID: 18D429C21C63209F"), .rateLimited)
        // The real thing still classifies.
        XCTAssertEqual(SyncFailureClassifier.classify("HTTP 504 Gateway Timeout"), .destinationOffline)
        XCTAssertEqual(SyncFailureClassifier.classify("HTTP 401 Unauthorized"), .credentials)
        XCTAssertEqual(SyncFailureClassifier.classify("HTTP 429 Too Many Requests"), .rateLimited)
        XCTAssertTrue(SyncFailureClassifier.containsHTTPStatus("status: 401", "401"))
        XCTAssertFalse(SyncFailureClassifier.containsHTTPStatus("size 1401", "401"))
        XCTAssertFalse(SyncFailureClassifier.containsHTTPStatus("4010 bytes", "401"))
    }

    func testPartialSuccessDoesNotAccumulateAStreak() {
        var streak = SyncFailureStreak()
        for i in 0..<20 {
            _ = streak.recordPartialSuccess(
                kind: .permissionDenied, text: "operation not permitted",
                at: t0.addingTimeInterval(days(Double(i)))
            )
            XCTAssertEqual(streak.consecutiveFailures, 0)
        }
        XCTAssertNotNil(streak.lastSuccessDate)
        XCTAssertEqual(streak.lastReason, .permissionDenied)
    }

    /// A partial failure still de-duplicates: one notification for the
    /// problem, not one per nightly run.
    func testPartialSuccessNotifiesOncePerProblem() {
        var streak = SyncFailureStreak()
        XCTAssertEqual(
            streak.recordPartialSuccess(kind: .permissionDenied, text: "denied", at: t0),
            .actionable(.permissionDenied)
        )
        XCTAssertEqual(
            streak.recordPartialSuccess(kind: .permissionDenied, text: "denied",
                                        at: t0.addingTimeInterval(days(1))),
            .silent
        )
    }

    // MARK: - Rate-limit back-off

    /// Rate-limited runs count toward the streak: a destination that
    /// throttles for a week is something the owner wants to know about.
    func testRateLimitedRunsCountTowardTheSustainedRule() {
        var streak = SyncFailureStreak()
        let decisions = failDaily(&streak, kind: .rateLimited, text: "429",
                                  count: dailyAttemptThatCompletesTheWeek)
        guard case .sustained(let kind, _, _) = decisions.last else {
            return XCTFail("a week of throttling should be reported, got \(String(describing: decisions.last))")
        }
        XCTAssertEqual(kind, .rateLimited)
    }

    /// Back-off grows with consecutive throttling and is capped, so a
    /// hostile backend can never push the next attempt past a day away.
    func testRateLimitBackoffGrowsAndIsCapped() {
        XCTAssertEqual(SyncFailureStreak.rateLimitBackoff(for: 1),
                       SyncFailureStreak.rateLimitBackoffBase)
        XCTAssertEqual(SyncFailureStreak.rateLimitBackoff(for: 2),
                       SyncFailureStreak.rateLimitBackoffBase * 2)
        XCTAssertEqual(SyncFailureStreak.rateLimitBackoff(for: 50),
                       SyncFailureStreak.rateLimitBackoffMaximum)

        var streak = SyncFailureStreak()
        _ = streak.recordFailure(kind: .rateLimited, text: "429", at: t0)
        XCTAssertTrue(streak.isBackingOff(at: t0.addingTimeInterval(60)))
        XCTAssertFalse(streak.isBackingOff(at: t0.addingTimeInterval(days(2))))
    }

    /// A non-throttled failure clears the back-off — we only hold a sync
    /// back for the reason we chose to hold it back.
    func testNonRateLimitedFailureClearsBackoff() {
        var streak = SyncFailureStreak()
        _ = streak.recordFailure(kind: .rateLimited, text: "429", at: t0)
        _ = streak.recordFailure(kind: .destinationOffline, text: "refused",
                                 at: t0.addingTimeInterval(60))
        XCTAssertNil(streak.backoffUntil)
        XCTAssertEqual(streak.consecutiveRateLimits, 0)
    }

    // MARK: - Suppressed failures stay visible

    /// Suppression is about not interrupting, never about hiding. A silent
    /// failure must still be able to describe itself in the status row.
    func testSuppressedFailureIsStillVisibleInTheStatusSummary() {
        var streak = SyncFailureStreak()
        for i in 1...4 {
            XCTAssertEqual(
                streak.recordFailure(kind: .volumeUnavailable, text: "not mounted",
                                     at: t0.addingTimeInterval(days(Double(i)))),
                .silent
            )
        }
        let summary = try? XCTUnwrap(streak.statusSummary)
        XCTAssertNotNil(summary)
        XCTAssertTrue(summary!.contains(SyncFailureKind.volumeUnavailable.shortDescription))
        XCTAssertTrue(summary!.contains("4"), "the count of failed attempts must be visible")
    }

    /// A clean sync has nothing to say in the status row.
    func testCleanSyncHasNoStatusSummary() {
        var streak = SyncFailureStreak()
        streak.recordSuccess(at: t0)
        XCTAssertNil(streak.statusSummary)
    }

    // MARK: - Persistence

    /// The streak rides along inside `ScheduledSync`, so it has to survive
    /// the model's hand-written Codable conformance.
    func testStreakSurvivesScheduledSyncRoundTrip() throws {
        var sync = ScheduledSync(
            name: "Home  - Offsite",
            sourcePath: "/Users/me",
            sourceRemote: nil,
            destinationPath: "backups",
            destinationRemote: "Offsite",
            syncType: .sync,
            triggers: [.timeInterval(hours: 24, minutes: 0, name: "Daily")]
        )
        _ = sync.failureStreak.recordFailure(
            kind: .destinationOffline, text: "connection refused", at: t0
        )

        let data = try JSONEncoder().encode(sync)
        let decoded = try JSONDecoder().decode(ScheduledSync.self, from: data)

        XCTAssertEqual(decoded.failureStreak, sync.failureStreak)
        XCTAssertEqual(decoded.failureStreak.lastReason, .destinationOffline)
        XCTAssertEqual(decoded.failureStreak.consecutiveFailures, 1)
    }

    /// A sync saved before any of this existed must decode into a clean,
    /// empty streak rather than failing to decode at all.
    func testScheduledSyncWithoutAStreakDecodesToAnEmptyOne() throws {
        let sync = ScheduledSync(
            name: "Legacy", sourcePath: "/a", sourceRemote: nil,
            destinationPath: "/b", destinationRemote: nil,
            syncType: .copy, triggers: [.manual]
        )
        var json = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(sync)) as? [String: Any]
        )
        json.removeValue(forKey: "failureStreak")
        let data = try JSONSerialization.data(withJSONObject: json)

        let decoded = try JSONDecoder().decode(ScheduledSync.self, from: data)
        XCTAssertEqual(decoded.failureStreak, SyncFailureStreak())
    }

    /// The new status is a distinct state, not a synonym for failure.
    func testRateLimitedIsItsOwnStatus() {
        XCTAssertNotEqual(ScheduledSync.SyncStatus.rateLimited, .failed)
        XCTAssertEqual(ScheduledSync.SyncStatus(rawValue: "Rate Limited"), .rateLimited)
    }

    /// The run-details header wrote `status.rawValue.capitalized` -- the
    /// PERSISTED English identifier -- in every language, and the Offline
    /// Files list did the same with a pin's sync state. Both labels now come
    /// from the catalog. Three things are pinned here: every case has a label
    /// key (a new case without one fails the table check), the label is what
    /// the catalog resolves for that key in whatever language the host runs,
    /// and each of the eight shipped languages actually carries a translation
    /// -- a key with no entry falls back to English silently, which is the
    /// whole bug in a different coat.
    func testEveryStatusWordIsTranslated() {
        let runKeys: [ScheduledSync.SyncStatus: String] = [
            .pending: "Pending", .running: "Running", .completed: "Completed",
            .failed: "Failed", .cancelled: "Cancelled", .rateLimited: "Rate limited",
            .interrupted: "Interrupted",
        ]
        let pinKeys: [OfflinePinSyncStatus: String] = [
            .never: "Never synced", .syncing: "Syncing\u{2026}", .upToDate: "Up to date",
            .failed: "Failed", .skippedNetwork: "Waiting for Wi-Fi", .paused: "Paused",
        ]
        XCTAssertEqual(Set(runKeys.keys), Set(ScheduledSync.SyncStatus.allCases), "a run status has no label key")
        XCTAssertEqual(Set(pinKeys.keys), Set(OfflinePinSyncStatus.allCases), "a pin status has no label key")

        let languages = ["de", "es", "fr", "it", "ja", "ko", "pt-BR", "zh-Hans"]
        let sentinel = "\u{0}missing"
        func translations(of key: String) -> [String: String] {
            var out: [String: String] = [:]
            for lang in languages {
                guard let path = Bundle.main.path(forResource: lang, ofType: "lproj"),
                      let bundle = Bundle(path: path) else { XCTFail("no \(lang).lproj in the host app"); continue }
                let value = bundle.localizedString(forKey: key, value: sentinel, table: nil)
                if value != sentinel, !value.isEmpty { out[lang] = value }
            }
            return out
        }
        for (status, key) in runKeys {
            XCTAssertEqual(status.localizedLabel, Bundle.main.localizedString(forKey: key, value: nil, table: nil), "\(status)")
            XCTAssertEqual(Set(translations(of: key).keys), Set(languages), "run status \(status) (\(key)) is missing translations")
        }
        for (status, key) in pinKeys {
            XCTAssertEqual(status.localizedLabel, Bundle.main.localizedString(forKey: key, value: nil, table: nil), "\(status)")
            XCTAssertEqual(Set(translations(of: key).keys), Set(languages), "pin status \(status) (\(key)) is missing translations")
        }
    }

    /// The FORTRESS NAS answers some STAT requests with "Operation
    /// unsupported" while answering every other request in the same run — 44
    /// refusals against 147,063 successful checks. Rule 8 read "stat failed"
    /// as the destination being gone and the row said "Destination offline"
    /// about a NAS that had just checked 147k files. A refusal is not an
    /// outage: it falls through to `.unknown` (environmental, no
    /// interruption), and the run's explanation says what happened. A stat
    /// that failed because the connection died is still offline. (A stat
    /// that failed with "no route to host" is rule 7's — no network — and
    /// stays there; the first draft of this test asserted otherwise.)
    func testAnUnsupportedStatIsARefusalNotAnOutage() {
        let refusal = "Put mkParentDir failed: mkdir dirExists failed: dirExists stat failed: sftp: \"Operation unsupported\" (unknown)"
        let sorter = "sorter: sorter: failed to re-create object: stat failed: sftp: \"Operation unsupported\" (unknown)"
        let outage = "stat failed: sftp: EOF"   // no earlier rule's keyword; reaches rule 8
        XCTAssertEqual(SyncFailureClassifier.classify(refusal, sourcePath: "/Users/x"), .unknown)
        XCTAssertEqual(SyncFailureClassifier.classify(sorter, sourcePath: "/Users/x"), .unknown)
        XCTAssertEqual(SyncFailureClassifier.classify(outage, sourcePath: "/Users/x"), .destinationOffline)

        let explained = ScheduledSyncManager.statRefusedExplanation(errorText: refusal, destinationName: "FORTRESS")
        XCTAssertNotNil(explained)
        XCTAssertTrue(explained?.contains("FORTRESS") == true, "the explanation names the server that refused")
        XCTAssertNil(ScheduledSyncManager.statRefusedExplanation(errorText: outage, destinationName: "FORTRESS"))
    }

    /// The bridge set --list-cutoff to 50 in every process, so nearly every
    /// directory listing spilled to disk and was read back with a STAT per
    /// entry (a HEAD per object on S3). The per-job pin and the global floor
    /// hold it where spilling is worth a round trip per entry, and they must
    /// agree or the floor enforcer would fight the job.
    func testTheListCutoffIsNotFifty() {
        XCTAssertGreaterThanOrEqual(ScheduledSyncManager.listCutoff, 100_000)
        XCTAssertEqual(ScheduledSyncManager.listCutoff, Rclone.listCutoffFloor)
    }

    /// The OS refusing a read — App Sandbox, TCC, another app's container —
    /// is a boundary the owner (or macOS) set, not a broken backup. Refusals
    /// come out of the error count into their own count, never fail a run
    /// that read anything, and fail it only when NOTHING could be read.
    /// Skipped items stay skipped; anything else stays a real error.
    func testRefusalsAreWarningsUnlessNothingWasReadable() {
        let denied = "failed to open directory \"Library/Group Containers/243LU875E5.groups.com.apple.podcasts\": open /Users/x/Library/Group Containers/243LU875E5.groups.com.apple.podcasts: operation not permitted"
        let vanished = "Documents/tmp.txt: Failed to copy: open /Users/x/Documents/tmp.txt: no such file or directory"
        let sidecar = "Documents/._notes.txt: Failed to copy: operation not permitted"
        let broken = "Photos/IMG_0001.HEIC: Failed to copy: write: broken pipe"

        let mixed = ScheduledSyncManager.classifyErrors([denied, vanished, sidecar, broken])
        XCTAssertEqual(mixed.accessDenied, [denied])
        XCTAssertEqual(mixed.skipped, [vanished, sidecar], "a sidecar's refusal is skipped, not a refusal")
        XCTAssertEqual(mixed.real, [broken])
        XCTAssertEqual(ScheduledSyncManager.runVerdict(errors: mixed, checks: 100, transfers: 3), .failed(real: 1))

        let refusals = ScheduledSyncManager.classifyErrors([denied, denied])
        XCTAssertEqual(ScheduledSyncManager.runVerdict(errors: refusals, checks: 122_174, transfers: 14),
                       .warningsOnly(accessDenied: 2, skipped: 0))
        XCTAssertEqual(ScheduledSyncManager.runVerdict(errors: refusals, checks: 0, transfers: 0),
                       .nothingReadable(accessDenied: 2))
        XCTAssertEqual(ScheduledSyncManager.runVerdict(errors: ScheduledSyncManager.classifyErrors([]), checks: 5, transfers: 0), .clean)
    }

    /// Every item in rclone's error list becomes an Activity Log entry, so
    /// the Failures and Warnings tabs show what the counts count instead of
    /// staying blank beside "8 errors" — only transfers ever made it in.
    func testErrorListEntriesMatchTheCounts() {
        let denied = "failed to open directory \"Library/Application Support/CloudDocs\": open /Users/x/Library/Application Support/CloudDocs: operation not permitted"
        let vanished = "Documents/tmp.txt: Failed to copy: open /Users/x/Documents/tmp.txt: no such file or directory"
        let broken = "Photos/IMG_0001.HEIC: Failed to copy: write: broken pipe"
        let entries = ScheduledSyncManager.errorEntries(from: [denied, vanished, broken][...], at: Date())
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries.filter { $0.hasError }.count, 1, "the Failures tab")
        XCTAssertEqual(entries.filter { $0.operation == "no access" }.count, 1, "the Warnings tab")
        XCTAssertEqual(entries.filter { $0.operation == "skipped" }.count, 1)
        XCTAssertEqual(entries[0].fileName, "Library/Application Support/CloudDocs")
        XCTAssertEqual(entries[1].fileName, "Documents/tmp.txt")
        XCTAssertEqual(entries[2].fileName, "Photos/IMG_0001.HEIC")
        XCTAssertEqual(entries[0].statusColor, "orange")
        XCTAssertEqual(entries[0].sfSymbol, "lock.slash")
    }

    // MARK: - Poll loop termination

    /// The exact payload the RC server returned 47,467 times for the wedged
    /// "Home  - Offsite" sync. It carries no `finished`, which is why the
    /// old loop never ended.
    func testVanishedJobPayloadReportsNoState() {
        let vanished: [String: Any] = [
            "error": "job not found",
            "input": ["jobid": 4449],
            "path": "job/status",
            "status": 500
        ]
        XCTAssertFalse(ScheduledSyncManager.jobStatusReportsState(vanished))
    }

    /// A live job and a finished job both report state, so neither is ever
    /// mistaken for a vanished one.
    func testHealthyJobPayloadsReportState() {
        let running: [String: Any] = [
            "finished": false, "id": 4449, "group": "Home  - Offsite", "error": ""
        ]
        let done: [String: Any] = [
            "finished": true, "success": true, "id": 4449, "duration": 91.2
        ]
        XCTAssertTrue(ScheduledSyncManager.jobStatusReportsState(running))
        XCTAssertTrue(ScheduledSyncManager.jobStatusReportsState(done))
    }

    /// A garbage answer is not a live job either.
    func testEmptyPayloadReportsNoState() {
        XCTAssertFalse(ScheduledSyncManager.jobStatusReportsState([:]))
        XCTAssertFalse(ScheduledSyncManager.jobStatusReportsState(["finished": "yes"]))
    }

    /// The ceiling is generous but real. A long legitimate run is left
    /// alone; the five-and-a-half-day wedge is not.
    func testPollCeilingBoundaries() {
        XCTAssertFalse(ScheduledSyncManager.pollCeilingReached(
            elapsed: hours(48), pollCount: 17_000
        ), "a two-day backup is legitimate and must not be cut off")

        XCTAssertTrue(ScheduledSyncManager.pollCeilingReached(
            elapsed: ScheduledSyncManager.maxPollWallClock, pollCount: 1
        ))
        XCTAssertTrue(ScheduledSyncManager.pollCeilingReached(
            elapsed: days(5.5), pollCount: 47_467
        ), "the observed wedge must be caught")

        // The poll count is a belt-and-braces bound of its own.
        XCTAssertTrue(ScheduledSyncManager.pollCeilingReached(
            elapsed: 60, pollCount: ScheduledSyncManager.maxPollCount + 1
        ))
    }

    // MARK: - Stale-in-flight reaper

    private func run(started: TimeInterval, lastProgress: TimeInterval) -> ScheduledSyncManager.InFlightRun {
        ScheduledSyncManager.InFlightRun(
            startedAt: t0.addingTimeInterval(-started),
            lastProgressAt: t0.addingTimeInterval(-lastProgress)
        )
    }

    private func staleIDs(_ snapshot: [UUID: ScheduledSyncManager.InFlightRun]) -> Set<UUID> {
        Set(ScheduledSyncManager.staleInFlightRuns(from: snapshot, now: t0).map(\.id))
    }

    /// The reaper's whole decision, against the real numbers: a run that
    /// has held the gate for five and a half days is released; a run that
    /// has held it for two hours is a healthy backup and is left alone.
    func testReaperSelectsOnlyRunsPastTheCeiling() {
        let wedged = UUID()
        let healthy = UUID()
        let borderline = UUID()
        let snapshot: [UUID: ScheduledSyncManager.InFlightRun] = [
            // Five and a half days in and silent for all of it.
            wedged: run(started: days(5.5), lastProgress: days(5.5)),
            // Two hours in and still reporting.
            healthy: run(started: hours(2), lastProgress: 5),
            borderline: run(
                started: ScheduledSyncManager.staleInFlightCeiling,
                lastProgress: ScheduledSyncManager.staleInFlightCeiling
            )
        ]
        XCTAssertEqual(staleIDs(snapshot), [wedged, borderline])
    }

    /// The rule that would have caught the outage the absolute ceiling
    /// missed: four and a half hours is nowhere near 78, so age alone left
    /// the gate held. Silence is what actually distinguishes the two.
    func testReaperCatchesASilentRunLongBeforeTheAbsoluteCeiling() {
        let silent = UUID()
        let snapshot = [silent: run(started: hours(4.5), lastProgress: hours(4.5))]

        let decisions = ScheduledSyncManager.staleInFlightRuns(from: snapshot, now: t0)
        XCTAssertEqual(decisions.map(\.id), [silent])
        guard case .silent = decisions.first?.reason else {
            return XCTFail("a run that stopped reporting must be reaped for silence, not age")
        }
        XCTAssertLessThan(
            hours(4.5), ScheduledSyncManager.staleInFlightCeiling,
            "the observed outage sat well inside the absolute ceiling — that is the point"
        )
    }

    /// ...and the corollary that keeps the tight rule safe: a genuinely long
    /// backup is untouched for as long as it keeps reporting. Twenty hours in
    /// and still polling is a first full run, not a stall.
    func testReaperLeavesALongButReportingRunAlone() {
        let longRun = UUID()
        XCTAssertTrue(staleIDs([longRun: run(started: hours(20), lastProgress: 30)]).isEmpty)
    }

    /// A run that keeps reporting forever is still not allowed to hold the
    /// gate forever — that is what the absolute ceiling is left for.
    func testReaperStillEnforcesTheAbsoluteCeilingOnAReportingRun() {
        let immortal = UUID()
        let snapshot = [immortal: run(started: days(5), lastProgress: 10)]

        let decisions = ScheduledSyncManager.staleInFlightRuns(from: snapshot, now: t0)
        guard case .heldTooLong = decisions.first?.reason else {
            return XCTFail("a run past the absolute ceiling must still be released")
        }
    }

    /// The silence ceiling has to sit above the longest gap a healthy run can
    /// leave between two signs of life, which is one file-change window's
    /// whole budget. Otherwise the reaper kills working syncs.
    func testSilenceCeilingClearsTheFileChangeBudget() {
        XCTAssertGreaterThan(
            ScheduledSyncManager.staleInFlightSilence,
            ScheduledSyncManager.fileChangeRunBudget
        )
        // And every bounded wait must end before the reaper would step in, so
        // a run that cannot get a slot gives up cleanly rather than being
        // reaped for waiting.
        XCTAssertLessThan(
            ScheduledSyncManager.scheduledLimiterWait,
            ScheduledSyncManager.staleInFlightSilence
        )
        XCTAssertLessThan(
            ScheduledSyncManager.fileChangeLimiterWait,
            ScheduledSyncManager.staleInFlightSilence
        )
    }

    /// The reaper's ceiling must sit ABOVE the poll loop's, so a run whose
    /// own ceiling is about to end it cleanly is never snatched out from
    /// under itself.
    func testReaperCeilingIsLooserThanThePollCeiling() {
        XCTAssertGreaterThan(
            ScheduledSyncManager.staleInFlightCeiling,
            ScheduledSyncManager.maxPollWallClock
        )
    }

    /// End to end on the live manager: a sync wedged for as long as the
    /// owner's was is released by a sweep, with no restart and no action
    /// from them. This is the "heals on upgrade" guarantee.
    @MainActor
    func testReaperReleasesAnAlreadyWedgedSync() {
        let manager = ScheduledSyncManager.shared
        // An id that is not one of the owner's real syncs, so the sweep
        // touches nothing but the in-flight gate itself.
        let wedgedID = UUID()
        manager.markScheduledSyncInFlight(wedgedID, startedAt: Date().addingTimeInterval(-days(5.5)))
        XCTAssertTrue(manager.isScheduledSyncInFlight(wedgedID))

        manager.reapStaleInFlightSyncs()

        XCTAssertFalse(
            manager.isScheduledSyncInFlight(wedgedID),
            "a wedged sync must be released so its schedule can run again"
        )
    }

    /// ...and a run that started a moment ago is left strictly alone.
    @MainActor
    func testReaperLeavesLiveRunsAlone() {
        let manager = ScheduledSyncManager.shared
        let liveID = UUID()
        manager.markScheduledSyncInFlight(liveID)
        manager.reapStaleInFlightSyncs()
        XCTAssertTrue(manager.isScheduledSyncInFlight(liveID))
        manager.clearScheduledSyncInFlight(liveID)
    }

    /// The in-process half of the guarantee: a run that went quiet an hour
    /// ago is released by an ordinary sweep, with no restart. This is the
    /// case the owner hit — the app was running the whole time.
    @MainActor
    func testReaperReleasesASilentRunInProcess() {
        let manager = ScheduledSyncManager.shared
        let silentID = UUID()
        manager.markScheduledSyncInFlight(
            silentID,
            startedAt: Date().addingTimeInterval(-ScheduledSyncManager.staleInFlightSilence - 60)
        )

        manager.reapStaleInFlightSyncs()

        XCTAssertFalse(
            manager.isScheduledSyncInFlight(silentID),
            "a run that stopped reporting must not keep the gate until the 78-hour ceiling"
        )
    }

    /// ...and reporting progress is what buys a run the time. The same age
    /// that was reaped above survives the sweep once the run says it is alive.
    @MainActor
    func testProgressKeepsARunOutOfTheReapersReach() {
        let manager = ScheduledSyncManager.shared
        let busyID = UUID()
        manager.markScheduledSyncInFlight(
            busyID,
            startedAt: Date().addingTimeInterval(-ScheduledSyncManager.staleInFlightSilence - 60)
        )
        manager.noteScheduledSyncProgress(busyID)
        // The touch is a barrier write on a concurrent queue; read through
        // the same queue so it has landed.
        _ = manager.inFlightSnapshot()

        manager.reapStaleInFlightSyncs()

        XCTAssertTrue(manager.isScheduledSyncInFlight(busyID))
        manager.clearScheduledSyncInFlight(busyID)
    }

    /// A progress touch for a run that has already released the gate must
    /// not put it back. Marker writes are the only thing standing between a
    /// finished run and its next trigger.
    @MainActor
    func testProgressOnAReleasedRunDoesNotResurrectIt() {
        let manager = ScheduledSyncManager.shared
        let goneID = UUID()
        manager.noteScheduledSyncProgress(goneID)
        _ = manager.inFlightSnapshot()
        XCTAssertFalse(manager.isScheduledSyncInFlight(goneID))
    }

    // MARK: - Run budget

    /// The budget is a hard edge, not a soft one: at the deadline there is no
    /// time left, and callers get nil rather than a sliver they would spend
    /// on one more request.
    func testRemainingBudgetIsNilAtAndPastTheDeadline() {
        let deadline = t0.addingTimeInterval(60)
        XCTAssertEqual(ScheduledSyncManager.remainingBudget(until: deadline, now: t0), 60)
        XCTAssertNil(ScheduledSyncManager.remainingBudget(until: deadline, now: deadline))
        XCTAssertNil(ScheduledSyncManager.remainingBudget(until: deadline, now: t0.addingTimeInterval(61)))
    }

    // MARK: - Bounded concurrency waits

    /// The mechanism the outage turned on. `fileChangeLimiter` admits one run
    /// at a time; when the run holding the slot never finished, every other
    /// sync's run parked in `acquire()` forever — each already holding its
    /// own in-flight gate, each therefore dropping its own triggers. A wait
    /// that ends is what breaks that chain.
    func testAcquireGivesUpWhenTheSlotNeverFrees() async {
        let limiter = SyncConcurrencyLimiter(maxConcurrent: 1)
        let tookTheSlot = await limiter.acquire(timeout: 5)
        XCTAssertTrue(tookTheSlot, "the first caller takes the only slot")

        let began = Date()
        let admitted = await limiter.acquire(timeout: 0.2)

        XCTAssertFalse(admitted, "a wait that cannot be satisfied must end, not hang")
        XCTAssertLessThan(Date().timeIntervalSince(began), 4, "it must end at its own timeout")
    }

    /// ...and giving up must not cost a permit. A timed-out waiter that
    /// silently consumed the slot it never got would starve the limiter one
    /// run at a time — a slower version of the same outage.
    func testATimedOutWaiterDoesNotConsumeASlot() async {
        let limiter = SyncConcurrencyLimiter(maxConcurrent: 1)
        let tookTheSlot = await limiter.acquire(timeout: 5)
        XCTAssertTrue(tookTheSlot)

        let timedOut = await limiter.acquire(timeout: 0.2)
        XCTAssertFalse(timedOut)

        // The holder leaves; the next caller must get in immediately.
        await limiter.release()
        let readmitted = await limiter.acquire(timeout: 5)
        XCTAssertTrue(readmitted, "the slot the timed-out waiter never took must still be there")
        await limiter.release()
    }

    /// The ordinary path still works: a waiter parked behind a busy slot is
    /// admitted the moment it frees, without waiting out its timeout.
    func testReleaseAdmitsAWaitingAcquirer() async {
        let limiter = SyncConcurrencyLimiter(maxConcurrent: 1)
        let tookTheSlot = await limiter.acquire(timeout: 5)
        XCTAssertTrue(tookTheSlot)

        async let second = limiter.acquire(timeout: 30)
        try? await Task.sleep(nanoseconds: 100_000_000)
        await limiter.release()

        let admitted = await second
        XCTAssertTrue(admitted, "a freed slot must be handed to the waiter")
        await limiter.release()
    }

    // MARK: - The in-flight gate

    /// The gate must be released when the run inside it THROWS, not only when
    /// it returns. Every run path marks and then defers the release; this
    /// exercises the manager's own mark/clear pair through a throwing body,
    /// which is the half of that pattern that could actually break.
    @MainActor
    func testGateIsReleasedWhenTheRunThrows() async {
        let manager = ScheduledSyncManager.shared
        let id = UUID()

        struct Boom: Error {}
        func run() async throws {
            manager.markScheduledSyncInFlight(id)
            defer { manager.clearScheduledSyncInFlight(id) }
            throw Boom()
        }

        do {
            try await run()
            XCTFail("the body was supposed to throw")
        } catch {
            _ = manager.inFlightSnapshot()   // let the barrier write land
            XCTAssertFalse(
                manager.isScheduledSyncInFlight(id),
                "a run that threw must not keep the gate"
            )
        }
    }

    /// ...and when it is cancelled. A cancelled run unwinds through the same
    /// defer, and `cancelSync` depends on that: without it, cancelling a sync
    /// would block its own retries until the app was killed.
    @MainActor
    func testGateIsReleasedWhenTheRunIsCancelled() async {
        let manager = ScheduledSyncManager.shared
        let id = UUID()

        let task = Task {
            manager.markScheduledSyncInFlight(id)
            defer { manager.clearScheduledSyncInFlight(id) }
            try await Task.sleep(nanoseconds: 30_000_000_000)
        }
        // Let the mark land before cancelling.
        while !manager.isScheduledSyncInFlight(id) {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }

        task.cancel()
        _ = try? await task.value
        _ = manager.inFlightSnapshot()

        XCTAssertFalse(
            manager.isScheduledSyncInFlight(id),
            "a cancelled run must not keep the gate"
        )
    }

    /// Releasing is idempotent, because more than one thing can decide a run
    /// is over — its own defer, and the reaper. A second release must not
    /// disturb a marker a LATER run has since taken.
    @MainActor
    func testClearingTwiceLeavesALaterRunAlone() {
        let manager = ScheduledSyncManager.shared
        let id = UUID()
        manager.markScheduledSyncInFlight(id)
        manager.clearScheduledSyncInFlight(id)
        manager.clearScheduledSyncInFlight(id)
        manager.markScheduledSyncInFlight(id)

        XCTAssertTrue(
            manager.isScheduledSyncInFlight(id),
            "a stale double-release must not cancel the run that came after it"
        )
        manager.clearScheduledSyncInFlight(id)
    }

    // MARK: - Persisted status follows the gate

    /// A `.running` status that survived a relaunch describes a run that no
    /// longer exists. The gate is authoritative about what is happening now,
    /// so the status is rewritten rather than believed.
    func testInterruptedRunIsReconciledAtLaunch() {
        let sync = Self.makeSync(lastRunStatus: .running)
        let repaired = ScheduledSyncManager.reconcilingInterruptedStatus(of: sync, now: t0)

        XCTAssertEqual(repaired?.lastRunStatus, .interrupted,
                       "a run the process died under has an unknown result, not a failed one")
        XCTAssertEqual(repaired?.lastRunDate, t0)
        XCTAssertNotNil(repaired?.lastRunError, "the owner must be told why, not just that")
    }

    /// Every other status is a finished run's own verdict and is left alone.
    func testReconcileTouchesOnlyRunningSyncs() {
        for status: ScheduledSync.SyncStatus in [.completed, .failed, .cancelled, .rateLimited, .interrupted, .pending] {
            XCTAssertNil(
                ScheduledSyncManager.reconcilingInterruptedStatus(
                    of: Self.makeSync(lastRunStatus: status), now: t0
                ),
                "\(status.rawValue) is a finished run's verdict and must survive a relaunch"
            )
        }
    }

    // MARK: - The streak-clear rule

    /// The rule, settled: a clean file-change run clears the failure streak,
    /// exactly as a clean full run does. The owner's plist held a
    /// `credentials` streak from a 401 at 21:11 alongside a run recorded
    /// Completed at 00:49 — two claims that cannot both be current.
    func testACleanFileChangeRunClearsTheFailureStreak() {
        var sync = Self.makeSync(lastRunStatus: .failed)
        _ = sync.failureStreak.recordFailure(
            kind: .credentials,
            text: "Sync operation failed with HTTP 401 - Response: 401 Unauthorized",
            at: t0.addingTimeInterval(-hours(3))
        )
        XCTAssertEqual(sync.failureStreak.consecutiveFailures, 1)

        let after = ScheduledSyncManager.applyingFileChangeOutcome(to: sync, errors: 0, at: t0)

        XCTAssertEqual(after.failureStreak.consecutiveFailures, 0, "the first success ends the streak")
        XCTAssertNil(after.failureStreak.lastReason)
        XCTAssertEqual(after.lastRunStatus, .completed)
        XCTAssertNil(after.lastRunError, "a clean run must not leave the old reason standing")
    }

    /// A run WITH errors does not clear it. The streak is there to notice a
    /// problem that keeps happening, and a partial run is not evidence it
    /// stopped.
    func testAFailingFileChangeRunLeavesTheStreakStanding() {
        var sync = Self.makeSync(lastRunStatus: .failed)
        _ = sync.failureStreak.recordFailure(kind: .credentials, text: "401", at: t0.addingTimeInterval(-hours(3)))

        let after = ScheduledSyncManager.applyingFileChangeOutcome(to: sync, errors: 2, at: t0)

        XCTAssertEqual(after.failureStreak.consecutiveFailures, 1)
        XCTAssertEqual(after.lastRunStatus, .failed)
    }

    private static func makeSync(lastRunStatus: ScheduledSync.SyncStatus?) -> ScheduledSync {
        ScheduledSync(
            name: "Home  - Offsite",
            sourcePath: "/Users/example",
            sourceRemote: nil,
            destinationPath: "Backup/Home",
            destinationRemote: "Offsite",
            syncType: .copy,
            triggers: [.fileChange],
            lastRunStatus: lastRunStatus
        )
    }

    // MARK: - Stall detection

    private typealias Stall = ScheduledSyncManager.StallMonitor

    /// A transfer crawling along with gigabytes still to send is stopped.
    func testStallFiresOnADegradedTransfer() {
        var monitor = Stall()
        let outstanding: Int64 = 1_000_000_000

        // Opens the observation window, past the grace period.
        XCTAssertFalse(monitor.observe(
            bytes: 1_000, totalBytes: outstanding, checks: 10,
            elapsed: Stall.gracePeriod + 100, now: t0
        ))

        // A full window later, 200 bytes have moved. That is a stall.
        XCTAssertTrue(monitor.observe(
            bytes: 1_200, totalBytes: outstanding, checks: 10,
            elapsed: Stall.gracePeriod + 100 + Stall.observationWindow + 1,
            now: t0.addingTimeInterval(Stall.observationWindow + 1)
        ))
    }

    /// A slow but genuinely progressing transfer is NOT a stall. Someone
    /// backing up over a weak link must be left to finish.
    func testStallDoesNotFireOnASlowButProgressingTransfer() {
        var monitor = Stall()
        let outstanding: Int64 = 1_000_000_000
        let window = Stall.observationWindow + 1

        _ = monitor.observe(bytes: 0, totalBytes: outstanding, checks: 0,
                            elapsed: Stall.gracePeriod + 100, now: t0)

        // 5 KiB/s — five times the floor, and slow by any modern standard.
        var moved: Int64 = 0
        for step in 1...5 {
            moved += Int64(5 * 1024 * window)
            XCTAssertFalse(
                monitor.observe(
                    bytes: moved, totalBytes: outstanding, checks: 0,
                    elapsed: Stall.gracePeriod + 100 + window * Double(step),
                    now: t0.addingTimeInterval(window * Double(step))
                ),
                "a 5 KiB/s transfer is slow, not stalled (window \(step))"
            )
        }
    }

    /// A checksum or listing pass moves no bytes by design. Counting that
    /// as a stall would kill big backups at exactly the wrong moment.
    func testStallDoesNotFireWhileCheckingFiles() {
        var monitor = Stall()
        let outstanding: Int64 = 1_000_000_000
        let window = Stall.observationWindow + 1

        _ = monitor.observe(bytes: 5_000, totalBytes: outstanding, checks: 100,
                            elapsed: Stall.gracePeriod + 100, now: t0)
        XCTAssertFalse(monitor.observe(
            bytes: 5_000, totalBytes: outstanding, checks: 90_000,
            elapsed: Stall.gracePeriod + 100 + window,
            now: t0.addingTimeInterval(window)
        ))
    }

    /// The first minutes of a run are spent listing, not transferring.
    func testStallDoesNotFireInsideTheGracePeriod() {
        var monitor = Stall()
        let outstanding: Int64 = 1_000_000_000
        for i in 0...10 {
            XCTAssertFalse(monitor.observe(
                bytes: 0, totalBytes: outstanding, checks: 0,
                elapsed: Stall.gracePeriod - 60,
                now: t0.addingTimeInterval(Double(i) * 60)
            ))
        }
    }

    /// Nothing outstanding means the run is finishing, not stalling.
    func testStallDoesNotFireWithNothingLeftToSend() {
        var monitor = Stall()
        _ = monitor.observe(bytes: 500, totalBytes: 500, checks: 0,
                            elapsed: hours(4), now: t0)
        XCTAssertFalse(monitor.observe(
            bytes: 500, totalBytes: 500, checks: 0,
            elapsed: hours(5), now: t0.addingTimeInterval(hours(1))
        ))
    }

    // MARK: - Copy

    /// The sustained notification must name the sync's situation, not just
    /// announce that something is wrong.
    func testSustainedNotificationBodySaysWhatAndWhatToDo() {
        let body = ScheduledSyncManager.sustainedFailureBody(
            kind: .credentials, lastSuccess: t0, attempts: 9
        )
        XCTAssertTrue(body.contains("9"), "the number of failed runs belongs in the body")
        XCTAssertTrue(body.contains(SyncFailureKind.credentials.shortDescription))
        XCTAssertTrue(body.contains(SyncFailureKind.credentials.advice))
    }

    /// A sync that has never worked has no "last succeeded" date, and must
    /// still produce readable copy.
    func testSustainedNotificationBodyHandlesNeverSucceeded() {
        let body = ScheduledSyncManager.sustainedFailureBody(
            kind: .destinationMissing, lastSuccess: nil, attempts: 7
        )
        XCTAssertFalse(body.isEmpty)
        XCTAssertTrue(body.contains(SyncFailureKind.destinationMissing.advice))
    }

    // MARK: - The second notifier

    /// The backup watchdog must obey the same rule, or the nagging simply
    /// moves house.
    func testWatchdogHoldsBackEnvironmentalRepeatedFailures() {
        let syncID = UUID()
        var streak = SyncFailureStreak()
        _ = streak.recordFailure(kind: .destinationOffline, text: "refused", at: t0)
        _ = streak.recordFailure(kind: .destinationOffline, text: "refused",
                                 at: t0.addingTimeInterval(days(1)))
        _ = streak.recordFailure(kind: .destinationOffline, text: "refused",
                                 at: t0.addingTimeInterval(days(2)))

        let alert = BackupAlert(
            id: BackupAlert.makeID(kind: .repeatedFailure, syncID: syncID),
            kind: .repeatedFailure,
            syncID: syncID,
            syncName: "Home  - Offsite",
            severity: .critical,
            firstDetected: t0,
            lastDetected: t0.addingTimeInterval(days(2)),
            title: "‘Home  - Offsite’ keeps failing",
            body: "The last 3 runs of this backup didn't finish."
        )
        XCTAssertFalse(BackupWatchdog.conditionIsWorthInterrupting(
            alert, streaks: [syncID: streak], now: t0.addingTimeInterval(days(2))
        ))
    }

    /// An actionable cause gets through the watchdog immediately.
    func testWatchdogStillReportsActionableRepeatedFailures() {
        let syncID = UUID()
        var streak = SyncFailureStreak()
        _ = streak.recordFailure(kind: .credentials, text: "401", at: t0)

        let alert = BackupAlert(
            id: BackupAlert.makeID(kind: .repeatedFailure, syncID: syncID),
            kind: .repeatedFailure, syncID: syncID, syncName: "Offsite",
            severity: .critical, firstDetected: t0, lastDetected: t0,
            title: "‘Offsite’ keeps failing", body: "..."
        )
        XCTAssertTrue(BackupWatchdog.conditionIsWorthInterrupting(
            alert, streaks: [syncID: streak], now: t0
        ))
    }

    /// A backup refused for safety is never held back — that alert is the
    /// most important thing the app can say.
    func testWatchdogNeverHoldsBackASafetyAbort() {
        let syncID = UUID()
        var streak = SyncFailureStreak()
        _ = streak.recordFailure(kind: .destinationOffline, text: "refused", at: t0)

        let alert = BackupAlert(
            id: BackupAlert.makeID(kind: .guardAborted, syncID: syncID),
            kind: .guardAborted, syncID: syncID, syncName: "Offsite",
            severity: .critical, firstDetected: t0, lastDetected: t0,
            title: "‘Offsite’ was stopped for safety", body: "..."
        )
        XCTAssertTrue(BackupWatchdog.conditionIsWorthInterrupting(
            alert, streaks: [syncID: streak], now: t0
        ))
    }

    /// A sync with no classification yet (an older install) is reported
    /// rather than swallowed. Silence is only ever a decision we have a
    /// reason for.
    func testWatchdogReportsWhenThereIsNoClassificationYet() {
        let syncID = UUID()
        let alert = BackupAlert(
            id: BackupAlert.makeID(kind: .missedSchedule, syncID: syncID),
            kind: .missedSchedule, syncID: syncID, syncName: "Offsite",
            severity: .warning, firstDetected: t0, lastDetected: t0,
            title: "‘Offsite’ hasn't run in 9 days", body: "..."
        )
        XCTAssertTrue(BackupWatchdog.conditionIsWorthInterrupting(
            alert, streaks: [:], now: t0
        ))
    }
}
