//
//  ScheduledSyncFormLogicTests.swift
//  EnterSpaceTests
//
//  The rules behind the scheduled-sync editor, table-first: when Save is
//  enabled, the period-string conversions the value pickers rely on, and
//  external-drive detection. Fixed inputs, no clock.
//

import XCTest
import Photos
@testable import EnterSpace

final class ScheduledSyncFormLogicTests: XCTestCase {

    private typealias F = ScheduledSyncFormLogic.Fields

    private func valid() -> F {
        F(name: "Docs", sourcePath: "/Users/qa/Docs", destinationPath: "backups/docs", syncType: .sync)
    }

    // MARK: - isValid

    func testAMinimalSyncIsValid() {
        XCTAssertTrue(ScheduledSyncFormLogic.isValid(valid()))
    }

    func testNameAndDestinationAreAlwaysRequired() {
        var f = valid(); f.name = ""
        XCTAssertFalse(ScheduledSyncFormLogic.isValid(f))
        f = valid(); f.destinationPath = ""
        XCTAssertFalse(ScheduledSyncFormLogic.isValid(f))
        f = valid(); f.syncType = .photosBackup; f.name = ""
        XCTAssertFalse(ScheduledSyncFormLogic.isValid(f), "Photos Backup still needs a name")
    }

    func testEverySourceBackedTypeNeedsASourceButPhotosBackupDoesNot() {
        for type in ScheduledSync.SyncType.allCases {
            var f = valid(); f.syncType = type; f.sourcePath = ""
            XCTAssertEqual(ScheduledSyncFormLogic.isValid(f), type == .photosBackup, "\(type)")
        }
    }

    func testSaveAsNameMustNotBeAPath() {
        var f = valid(); f.singleFileDestinationName = "dir/name.txt"
        XCTAssertFalse(ScheduledSyncFormLogic.isValid(f))
        f.singleFileDestinationName = "name.txt"
        XCTAssertTrue(ScheduledSyncFormLogic.isValid(f))
        f.syncType = .photosBackup; f.singleFileDestinationName = "a/b"
        XCTAssertFalse(ScheduledSyncFormLogic.isValid(f), "the separator rule runs before the Photos shortcut")
    }

    func testVersionsFolderInsideTheDestinationIsRefused() {
        let cases: [(dest: String, backup: String, ok: Bool)] = [
            ("backups/docs", "backups/docs", false),
            ("backups/docs", "backups/docs/.versions", false),
            ("backups/docs/", "backups/docs/.versions/", false),
            ("backups/docs", "backups/docs-old", true),
            ("backups/docs", "other/.versions", true),
            ("backups/docs", "", true),
        ]
        for c in cases {
            var f = valid(); f.destinationPath = c.dest; f.backupDirEnabled = true; f.backupDirPath = c.backup
            XCTAssertEqual(ScheduledSyncFormLogic.isValid(f), c.ok, "\(c.dest) vs \(c.backup)")
        }
        var off = valid(); off.backupDirEnabled = false; off.backupDirPath = "backups/docs/.v"
        XCTAssertTrue(ScheduledSyncFormLogic.isValid(off), "disabled versions folder is not checked")
        var photos = valid(); photos.syncType = .photosBackup; photos.backupDirEnabled = true; photos.backupDirPath = "backups/docs/.v"
        XCTAssertTrue(ScheduledSyncFormLogic.isValid(photos), "Photos Backup has no versions folder")
    }

    func testAgeAndSizeFiltersMustParseWhenPresent() {
        let table: [(WritableKeyPath<F, String>, String, Bool)] = [
            (\.maxAge, "30d", true), (\.maxAge, "1.5h", true), (\.maxAge, "30", false), (\.maxAge, "d", false),
            (\.minAge, "7d", true), (\.minAge, "soon", false),
            (\.maxSize, "100M", true), (\.maxSize, "1.5G", true), (\.maxSize, "100", false), (\.maxSize, "10mb", false),
            (\.minSize, "1K", true), (\.minSize, "-1K", false),
        ]
        for (key, value, ok) in table {
            var f = valid(); f[keyPath: key] = value
            XCTAssertEqual(ScheduledSyncFormLogic.isValid(f), ok, "\(key) = \(value)")
        }
    }

    // MARK: - Periods

    func testPeriodToDays() {
        let table: [(String, Int?)] = [
            ("", nil), ("30d", 30), ("30", 30), ("1w", 7), ("2W", 14), ("2m", 60), ("2M", 60), ("1y", 365),
            ("1.5w", 10), ("12 d", 12), ("abc", nil), ("5h", nil),
        ]
        for (input, expected) in table {
            XCTAssertEqual(ScheduledSyncFormLogic.periodToDays(input), expected, input)
        }
    }

    func testPeriodToSeconds() {
        let table: [(String, Double)] = [
            ("", 300), ("garbage", 300), ("10", 10), ("30s", 30), ("5m", 300), ("1h", 3600), ("1d", 86_400),
            ("1w", 604_800), ("1M", 2_592_000), ("1y", 31_536_000), ("250ms", 0.25), ("1.5h", 5_400), ("90 s", 90),
        ]
        for (input, expected) in table {
            XCTAssertEqual(ScheduledSyncFormLogic.periodToSeconds(input), expected, accuracy: 0.0001, input)
        }
    }

    func testSecondsToPeriodPicksTheMostCompactExactUnit() {
        let table: [(Double, String)] = [(300, "5m"), (3_600, "1h"), (7_200, "2h"), (90, "90s"), (45, "45s"), (3_660, "61m"), (0, "0s")]
        for (seconds, expected) in table {
            XCTAssertEqual(ScheduledSyncFormLogic.secondsToPeriod(seconds), expected, "\(seconds)")
        }
    }

    func testSecondsRoundTripThroughPeriods() {
        for seconds in [60.0, 300, 900, 3_600, 7_200, 45] {
            XCTAssertEqual(ScheduledSyncFormLogic.periodToSeconds(ScheduledSyncFormLogic.secondsToPeriod(seconds)), seconds)
        }
    }

    func testPeriodToMinutes() {
        let table: [(String, Int)] = [
            ("", 0), ("30", 30), ("30m", 30), ("1h", 60), ("1.5h", 90), ("2d", 2_880), ("1w", 10_080), ("2M", 2), ("x", 0), ("5s", 0),
        ]
        for (input, expected) in table {
            XCTAssertEqual(ScheduledSyncFormLogic.periodToMinutes(input), expected, input)
        }
    }

    func testMinutesToPeriodAndBack() {
        let table: [(Int, String)] = [(45, "45m"), (60, "1h"), (90, "90m"), (1_440, "1d"), (2_880, "2d"), (10_080, "1w"), (20_160, "2w"), (1_500, "25h")]
        for (minutes, expected) in table {
            let period = ScheduledSyncFormLogic.minutesToPeriod(minutes)
            XCTAssertEqual(period, expected, "\(minutes)")
            XCTAssertEqual(ScheduledSyncFormLogic.periodToMinutes(period), minutes, "round trip \(period)")
        }
    }

    func testIntervalTriggerSplitsHoursAndMinutes() {
        XCTAssertEqual(ScheduledSyncFormLogic.intervalTrigger(forPeriod: "90m"), .timeInterval(hours: 1, minutes: 30, name: "Interval"))
        XCTAssertEqual(ScheduledSyncFormLogic.intervalTrigger(forPeriod: "2d"), .timeInterval(hours: 48, minutes: 0, name: "Interval"))
        XCTAssertEqual(ScheduledSyncFormLogic.intervalTrigger(forPeriod: "nope"), .timeInterval(hours: 0, minutes: 0, name: "Interval"))
    }

    // MARK: - Drives

    func testExternalDriveDetectionAndRoot() {
        XCTAssertTrue(ScheduledSyncFormLogic.isExternalDrive("/Volumes/Ark/backup"))
        XCTAssertFalse(ScheduledSyncFormLogic.isExternalDrive("/Users/qa"))
        XCTAssertEqual(ScheduledSyncFormLogic.driveRoot("/Volumes/Ark/backup/x"), "/Volumes/Ark")
        XCTAssertEqual(ScheduledSyncFormLogic.driveRoot("/Volumes/Ark"), "/Volumes/Ark")
        XCTAssertNil(ScheduledSyncFormLogic.driveRoot("/Volumes/"), "no drive name")
        XCTAssertNil(ScheduledSyncFormLogic.driveRoot("/Users/qa"))
    }

    // MARK: - Photos label

    func testPhotosAuthorizationTextCoversEveryStatus() {
        let table: [(PHAuthorizationStatus, String)] = [
            (.notDetermined, "Not yet requested"), (.restricted, "Restricted by parental controls"),
            (.denied, "Access denied"), (.authorized, "Full access granted"), (.limited, "Limited access"),
        ]
        for (status, text) in table { XCTAssertEqual(ScheduledSyncFormLogic.photosAuthorizationText(status), text) }
    }
}
