//
//  ExtensionsTests.swift
//  EnterSpaceTests
//
//  Unit tests for String, URL, and Date extensions
//

import XCTest
@testable import EnterSpace

final class ExtensionsTests: XCTestCase {
    private var savedEnabledRemotes: [String] = []
    private var savedEnabledRemotesInitialized = false

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Restore whatever was there instead of tearing down to []: in a
        // test host signed into the App Group this list is the live File
        // Provider membership, and [] (with "initialized" set) switches every
        // remote off in Finder for good.
        savedEnabledRemotes = SharedData.enabledRemotes
        savedEnabledRemotesInitialized = SharedData.enabledRemotesInitialized
        SharedData.enabledRemotes = ["test_remote", "drive", "s3"]
    }

    override func tearDownWithError() throws {
        SharedData.enabledRemotes = savedEnabledRemotes
        SharedData.enabledRemotesInitialized = savedEnabledRemotesInitialized
        try super.tearDownWithError()
    }

    // MARK: - String.parseRcloneModTime Tests

    func testParseRcloneModTimeValidISO8601() {
        let validDates = [
            "2025-08-24T12:00:00Z",
            "2025-01-15T23:59:59Z",
            "2024-12-31T00:00:00Z"
        ]

        for dateString in validDates {
            let date = dateString.parseRcloneModTime()
            XCTAssertNotNil(date, "Should parse valid ISO8601 date: \(dateString)")
        }
    }

    func testParseRcloneModTimeWithFractionalSeconds() {
        let dateString = "2025-08-24T12:00:00.123456Z"
        let date = dateString.parseRcloneModTime()

        XCTAssertNotNil(date, "Should parse date with fractional seconds")
    }

    func testParseRcloneModTimeWithTimezone() {
        let dateString = "2025-05-27T22:41:34.911854000-07:00"
        let date = dateString.parseRcloneModTime()

        XCTAssertNotNil(date, "Should parse date with timezone offset")
    }

    func testParseRcloneModTimeInvalidFormat() {
        let invalidDates = [
            "invalid-date",
            "2025/08/24",
            "not a date",
            "2025-13-45T99:99:99Z" // Invalid values
        ]

        for dateString in invalidDates {
            let date = dateString.parseRcloneModTime()
            XCTAssertNil(date, "Should return nil for invalid date: \(dateString)")
        }
    }

    func testParseRcloneModTimeEmptyString() {
        let date = "".parseRcloneModTime()
        XCTAssertNil(date, "Should return nil for empty string")
    }

    /// The fast manual parser must produce the SAME instant as the old
    /// Foundation formatters for the rclone shapes (build-854 launch-crash
    /// fix swapped the implementation).
    func testParseRcloneModTimeExactValues() {
        let cases: [(String, TimeInterval)] = [
            ("2023-08-22T05:22:21Z", 1_692_681_741),
            ("2023-08-22T05:22:21.123Z", 1_692_681_741.123),
            ("2024-01-15T12:30:45+02:00", 1_705_314_645),
            ("2024-01-15T12:30:45.500000+05:30", 1_705_302_045.5),
            ("2024-12-31T23:59:59Z", 1_735_689_599),
            ("2020-02-29T00:00:00Z", 1_582_934_400),
        ]
        for (str, expected) in cases {
            guard let date = str.parseRcloneModTime() else {
                XCTFail("Should parse \(str)"); continue
            }
            XCTAssertEqual(date.timeIntervalSince1970, expected, accuracy: 0.002,
                           "Wrong instant for \(str)")
        }
    }

    /// CONCURRENCY REGRESSION (build-854 #6 launch crash): the previous
    /// implementation parsed modtimes through shared, mutable
    /// `ISO8601DateFormatter`/`DateFormatter` instances. `NSDateFormatter`
    /// is NOT thread-safe even for read-only `date(from:)` — concurrent
    /// calls corrupted ICU state and the app watchdog-killed itself spinning
    /// in `udat_parseCalendar`. Hammer the parser from many tasks at once;
    /// the value must stay correct and the run must not crash/hang.
    func testParseRcloneModTimeIsThreadSafe() async {
        let samples = [
            "2025-05-27T22:41:34.911854000-07:00",
            "2023-08-22T05:22:21Z",
            "2024-01-15T12:30:45+02:00",
            "2024-12-31T23:59:59Z",
            "2020-02-29T00:00:00Z",
            "not-a-date",
            "",
        ]
        let expected = samples.map { $0.parseRcloneModTime() }
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<200 {
                group.addTask {
                    for (i, s) in samples.enumerated() {
                        let d = s.parseRcloneModTime()
                        if d?.timeIntervalSince1970 != expected[i]?.timeIntervalSince1970 {
                            return false
                        }
                    }
                    return true
                }
            }
            for await ok in group {
                XCTAssertTrue(ok, "parseRcloneModTime produced an inconsistent result under concurrency")
            }
        }
    }

    // MARK: - String.remote Tests

    func testRemoteExtractionValid() {
        let path = "test_remote/folder/file.txt"
        XCTAssertEqual(path.remote, "test_remote")
    }

    func testRemoteExtractionRootPath() {
        let path = "drive"
        XCTAssertEqual(path.remote, "drive")
    }

    func testRemoteExtractionNonEnabledRemote() {
        let path = "unknown_remote/folder/file.txt"
        XCTAssertNil(path.remote, "Should return nil for non-enabled remote")
    }

    // MARK: - String.path Tests

    func testPathExtraction() {
        let fullPath = "test_remote/folder/subfolder/file.txt"
        XCTAssertEqual(fullPath.path, "folder/subfolder/file.txt")
    }

    func testPathExtractionRootOnly() {
        let path = "test_remote"
        XCTAssertEqual(path.path, "/")
    }

    func testPathExtractionSingleFolder() {
        let path = "test_remote/folder"
        XCTAssertEqual(path.path, "folder")
    }

    // MARK: - String.isValidIPAddress Tests

    func testIsValidIPAddressIPv4Valid() {
        let validIPv4s = [
            "192.168.1.1",
            "10.0.0.1",
            "255.255.255.255",
            "0.0.0.0",
            "127.0.0.1"
        ]

        for ip in validIPv4s {
            XCTAssertTrue(ip.isValidIPAddress(), "Should recognize valid IPv4: \(ip)")
        }
    }

    func testIsValidIPAddressIPv6Valid() {
        let validIPv6s = [
            "::1",
            "2001:db8::1",
            "fe80::1",
            "::ffff:192.168.1.1"
        ]

        for ip in validIPv6s {
            XCTAssertTrue(ip.isValidIPAddress(), "Should recognize valid IPv6: \(ip)")
        }
    }

    func testIsValidIPAddressInvalid() {
        let invalidIPs = [
            "not-an-ip",
            "192.168.1",
            "256.256.256.256",
            "google.com",
            ""
        ]

        for ip in invalidIPs {
            XCTAssertFalse(ip.isValidIPAddress(), "Should reject invalid IP: '\(ip)'")
        }
    }

    // MARK: - Date.toRcloneModTimeString Tests

    func testDateToRcloneModTimeString() {
        let date = Date(timeIntervalSince1970: 0) // Unix epoch
        let result = date.toRcloneModTimeString()

        // Should be ISO8601 format
        XCTAssertTrue(result.contains("1970"))
        XCTAssertTrue(result.contains("T"))
    }

    func testDateToRcloneModTimeStringRoundTrip() {
        let originalDate = Date()
        let dateString = originalDate.toRcloneModTimeString()
        let parsedDate = dateString.parseRcloneModTime()

        XCTAssertNotNil(parsedDate)

        // Allow 1 second difference due to fractional second precision
        if let parsed = parsedDate {
            let difference = abs(originalDate.timeIntervalSince(parsed))
            XCTAssertLessThan(difference, 1.0, "Round trip should preserve date within 1 second")
        }
    }

    // MARK: - URL.fileType Tests

    func testURLFileTypeImage() {
        let imageURLs = [
            URL(fileURLWithPath: "/test/photo.jpg"),
            URL(fileURLWithPath: "/test/image.png"),
            URL(fileURLWithPath: "/test/picture.gif"),
            URL(fileURLWithPath: "/test/raw.heic")
        ]

        for url in imageURLs {
            XCTAssertEqual(url.fileType, .image, "Should detect image type for: \(url.lastPathComponent)")
        }
    }

    func testURLFileTypeVideo() {
        let videoURLs = [
            URL(fileURLWithPath: "/test/movie.mp4"),
            URL(fileURLWithPath: "/test/video.mov"),
            URL(fileURLWithPath: "/test/clip.m4v")
        ]

        for url in videoURLs {
            XCTAssertEqual(url.fileType, .video, "Should detect video type for: \(url.lastPathComponent)")
        }
    }

    func testURLFileTypeAudio() {
        let audioURLs = [
            URL(fileURLWithPath: "/test/song.mp3"),
            URL(fileURLWithPath: "/test/audio.m4a"),
            URL(fileURLWithPath: "/test/music.wav")
        ]

        for url in audioURLs {
            XCTAssertEqual(url.fileType, .audio, "Should detect audio type for: \(url.lastPathComponent)")
        }
    }

    func testURLFileTypeDocument() {
        let docURLs = [
            URL(fileURLWithPath: "/test/readme.txt"),
            URL(fileURLWithPath: "/test/config.conf"),
            URL(fileURLWithPath: "/test/rclone.conf.backup")
        ]

        for url in docURLs {
            XCTAssertEqual(url.fileType, .document, "Should detect document type for: \(url.lastPathComponent)")
        }
    }

    func testURLFileTypeUnknown() {
        let unknownURLs = [
            URL(fileURLWithPath: "/test/file.xyz"),
            URL(fileURLWithPath: "/test/data.bin")
        ]

        for url in unknownURLs {
            XCTAssertEqual(url.fileType, .unknown, "Should return unknown for: \(url.lastPathComponent)")
        }
    }

    // MARK: - URL.isWritableFolder Tests

    func testIsWritableFolderTempDirectory() {
        let tempDir = FileManager.default.temporaryDirectory
        XCTAssertTrue(tempDir.isWritableFolder(), "Temp directory should be writable")
    }

    // MARK: - URL.fileSize Tests

    func testFileSizeForNonExistentFile() {
        let nonExistentURL = URL(fileURLWithPath: "/nonexistent/file.txt")
        let size = nonExistentURL.fileSize()

        // Should return 0 for non-existent files
        XCTAssertEqual(size, 0.0)
    }
}

// MARK: - getMinuteIntervalString Tests

final class MinuteIntervalStringTests: XCTestCase {

    func testGetMinuteIntervalStringNoInterval() {
        let result = getMinuteIntervalString()

        // Should return a valid ISO8601 string
        XCTAssertFalse(result.isEmpty)
        XCTAssertTrue(result.contains("T"))
        XCTAssertTrue(result.hasSuffix("Z"))
    }

    func testGetMinuteIntervalStringWithInterval() {
        let result = getMinuteIntervalString(15)

        XCTAssertFalse(result.isEmpty)

        // Parse the result and check minutes are aligned to interval
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: result) {
            let calendar = Calendar.current
            let minute = calendar.component(.minute, from: date)
            XCTAssertEqual(minute % 15, 0, "Minutes should be aligned to 15-minute interval")
        }
    }

    func testGetMinuteIntervalStringZeroInterval() {
        let result = getMinuteIntervalString(0)
        XCTAssertEqual(result, "", "Should return empty string for zero interval")
    }

    func testGetMinuteIntervalStringNegativeInterval() {
        let result = getMinuteIntervalString(-5)
        XCTAssertEqual(result, "", "Should return empty string for negative interval")
    }
}

// MARK: - Rclone memory-monitor restart guard

final class RcloneMemoryRestartGuardTests: XCTestCase {

    /// The memory monitor used to dispatch a NEW concurrent start() every
    /// 30-second tick while usage stayed above the threshold, exhausting
    /// the thread pool until the process aborted. The pure decision core
    /// must restart only when over threshold, with no restart already in
    /// flight, and not more often than the minimum interval.
    func testRcloneMemoryRestartGuard() {
        let now = Date()
        let longAgo = now.addingTimeInterval(-Rclone.memoryRestartMinInterval - 1)

        // Under threshold: never restart.
        XCTAssertFalse(Rclone.shouldRestartForMemory(
            usageMB: 4999, thresholdMB: 5000,
            restartInFlight: false, lastRestart: .distantPast, now: now))

        // Over threshold, idle, last restart old enough: restart.
        XCTAssertTrue(Rclone.shouldRestartForMemory(
            usageMB: 5001, thresholdMB: 5000,
            restartInFlight: false, lastRestart: longAgo, now: now))

        // Restart already in flight: never stack a second one.
        XCTAssertFalse(Rclone.shouldRestartForMemory(
            usageMB: 9000, thresholdMB: 5000,
            restartInFlight: true, lastRestart: longAgo, now: now))

        // Restarted recently: rate-limited even though usage is high.
        XCTAssertFalse(Rclone.shouldRestartForMemory(
            usageMB: 9000, thresholdMB: 5000,
            restartInFlight: false, lastRestart: now.addingTimeInterval(-30), now: now))

        // Exactly at the interval boundary: allowed again.
        XCTAssertTrue(Rclone.shouldRestartForMemory(
            usageMB: 9000, thresholdMB: 5000,
            restartInFlight: false,
            lastRestart: now.addingTimeInterval(-Rclone.memoryRestartMinInterval), now: now))
    }
}
