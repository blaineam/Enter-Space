//
//  BackupWatchdogExtraTests.swift
//  EnterSpaceTests
//
//  The watchdog's copy helpers and identity rules, which every alert body
//  and the escalation ledger lean on: coarse human durations, interval
//  phrasing, which endpoints get the relaxed "offline is normal" window,
//  alert ids and icons, and the stable sort the banner relies on so rows do
//  not reshuffle between recomputes. (BackupWatchdogTests covers the
//  evaluation rules themselves.)
//

import XCTest
@testable import EnterSpace

final class BackupWatchdogExtraTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_780_000_000)

    func testApproximateAgeIsCoarseAndRoundsDown() {
        let cases: [(TimeInterval, String)] = [
            (0, "moments"), (90, "moments"), (-500, "moments"),
            (5 * 60, "5 minutes"), (119 * 60, "119 minutes"),
            (2 * 3600, "2 hours"), (47 * 3600, "47 hours"),
            (2 * 86_400, "2 days"), (13 * 86_400, "13 days"),
            (14 * 86_400, "2 weeks"), (59 * 86_400, "8 weeks"),
            (60 * 86_400, "2 months"), (400 * 86_400, "13 months"),
        ]
        for (seconds, expected) in cases {
            XCTAssertEqual(BackupWatchdog.approximateAge(from: now, to: now.addingTimeInterval(seconds)), expected,
                           "\(seconds)s")
        }
    }

    func testDescribeIntervalSlotsIntoASentence() {
        let cases: [(TimeInterval, String)] = [
            (30, "every 1 minutes"), (15 * 60, "every 15 minutes"),
            (3600, "every hour"), (90 * 60, "every hour"),
            (2 * 3600, "every 2 hours"), (6 * 3600, "every 6 hours"),
            (86_400, "every day"), (36 * 3600, "every day"),
            (2 * 86_400, "every 2 days"), (7 * 86_400, "every 7 days"),
        ]
        for (interval, expected) in cases {
            XCTAssertEqual(BackupWatchdog.describeInterval(interval), expected, "\(interval)s")
        }
    }

    private func sync(source: String = "/Users/x/Documents", sourceRemote: String? = nil,
                      destination: String = "Backup", remote: String? = "b2") -> ScheduledSync {
        ScheduledSync(name: "S", sourcePath: source, sourceRemote: sourceRemote,
                      destinationPath: destination, destinationRemote: remote,
                      syncType: .sync, triggers: [.timeInterval(hours: 24, minutes: 0, name: "Daily")])
    }

    func testOfflineCapableEndpoints() {
        XCTAssertFalse(BackupWatchdog.usesOfflineCapableEndpoint(sync()))
        XCTAssertTrue(BackupWatchdog.usesOfflineCapableEndpoint(sync(destination: "/Volumes/Archive/bk", remote: nil)))
        XCTAssertTrue(BackupWatchdog.usesOfflineCapableEndpoint(sync(remote: "__device_5F1C__")),
                      "another of the owner's Macs is off for days at a time")
        XCTAssertTrue(BackupWatchdog.usesOfflineCapableEndpoint(sync(source: "Docs", sourceRemote: "__device_AB__")))
        XCTAssertFalse(BackupWatchdog.usesOfflineCapableEndpoint(sync(remote: "my__device_x")))
        var bookmarked = sync()
        bookmarked.destinationVolumeRootBookmark = Data([1, 2, 3])
        XCTAssertTrue(BackupWatchdog.usesOfflineCapableEndpoint(bookmarked))
    }

    func testAlertIdentityAndIcons() {
        let id = UUID()
        XCTAssertEqual(BackupAlert.makeID(kind: .flatline, syncID: id), "flatline.\(id.uuidString)")
        XCTAssertEqual(BackupAlert.makeID(kind: .catalogUnavailable, syncID: nil), "catalogUnavailable.global")

        let kinds: [BackupAlert.Kind] = [.missedSchedule, .neverRan, .repeatedFailure, .guardAborted,
                                         .flatline, .verificationOverdue, .verificationFailed, .catalogUnavailable]
        let icons = kinds.map { kind in
            BackupAlert(id: BackupAlert.makeID(kind: kind, syncID: nil), kind: kind, syncID: nil, syncName: nil,
                        severity: .info, firstDetected: now, lastDetected: now, title: "t", body: "b").iconName
        }
        XCTAssertEqual(Set(icons).count, kinds.count, "each kind is distinguishable at a glance")

        let critical = BackupAlert(id: "x", kind: .neverRan, syncID: nil, syncName: nil, severity: .critical,
                                   firstDetected: now, lastDetected: now, title: "", body: "")
        XCTAssertTrue(critical.isCritical)
        XCTAssertTrue(BackupAlert.Severity.info < .warning && BackupAlert.Severity.warning < .critical)
    }

    /// Severity first, then kind, then name — run through the real evaluator
    /// with three syncs that never ran plus a degraded catalog.
    func testEvaluationOutputIsSortedStably() {
        func neverRan(_ name: String) -> ScheduledSync {
            ScheduledSync(name: name, sourcePath: "/Users/x/\(name)", sourceRemote: nil,
                          destinationPath: "bk/\(name)", destinationRemote: "b2", syncType: .sync,
                          triggers: [.timeInterval(hours: 24, minutes: 0, name: "Daily")],
                          createdDate: now.addingTimeInterval(-60 * 86_400))
        }
        let syncs = [neverRan("Zulu"), neverRan("Alpha"), neverRan("Mike")]
        let alerts = BackupWatchdog.evaluate(syncs: syncs, runsBySync: [:], lastVerification: [:], now: now,
                                             catalogAvailable: false)
        let neverRanNames = alerts.filter { $0.kind == .neverRan }.compactMap(\.syncName)
        XCTAssertEqual(neverRanNames, ["Alpha", "Mike", "Zulu"])
        XCTAssertEqual(alerts.last?.kind, .catalogUnavailable, "the advisory sorts last")
        XCTAssertEqual(alerts.last?.severity, .info)
        let severities = alerts.map(\.severity.rawValue)
        XCTAssertEqual(severities, severities.sorted(by: >))

        let again = BackupWatchdog.evaluate(syncs: syncs.reversed(), runsBySync: [:], lastVerification: [:], now: now,
                                            catalogAvailable: false)
        XCTAssertEqual(again.map(\.id), alerts.map(\.id), "input order never changes output order")
    }
}
