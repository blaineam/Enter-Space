//
//  LogPrivacyTests.swift
//  EnterSpaceTests
//
//  Standard logging (Debug Logging off) writes problems only, with the names
//  of the user's files and folders removed.
//

import XCTest
@testable import EnterSpace

final class LogPrivacyTests: XCTestCase {

    func testOrdinaryLinesAreNotWritten() {
        XCTAssertNil(LogPrivacy.standard("✅ Offline mirror for Drive:Photos: 12 downloaded, 0 removed"))
        XCTAssertNil(LogPrivacy.standard("🔄 Offline refresh pass starting (timer) — 3 pin(s)"))
        XCTAssertNil(LogPrivacy.standard("Scanning Music/Harbor Lights/Low Tide/01 Breakwater.mp3"))
    }

    func testProblemLinesAreKept() {
        XCTAssertNotNil(LogPrivacy.standard("❌ Could not open the offline files database"))
        XCTAssertNotNil(LogPrivacy.standard("Upload failed: timed out"))
        XCTAssertNotNil(LogPrivacy.standard("⚠️ pushSeedContext SKIPPED — WCSession not ready"))
    }

    func testPathsAndFileNamesAreRemovedFromProblemLines() {
        XCTAssertEqual(LogPrivacy.standard("❌ Failed to upload My Holiday Video.mov: timed out"),
                       "❌ Failed to upload <file>: timed out")
        XCTAssertEqual(LogPrivacy.standard("❌ download failed for Music/Harbor Lights/Low Tide/01 Breakwater.mp3 (HTTP 500)"),
                       "❌ download failed for <path> (HTTP 500)")
        XCTAssertEqual(LogPrivacy.standard("Error reading /Users/someone/Documents/taxes-2025.pdf"),
                       "Error reading <path>")
        XCTAssertEqual(LogPrivacy.standard("Watch transcode failed: “Demo Tape.m4a”: Invalid sample cursor"),
                       "Watch transcode failed: <file>”: Invalid sample cursor")
        XCTAssertEqual(LogPrivacy.standard("❌ request to https://nas.example.net/dav/Private failed"),
                       "❌ request to <url> failed")
    }

    func testOrdinaryWordsNumbersAndTheAppsOwnNamesSurvive() {
        XCTAssertEqual(LogPrivacy.standard("❌ operations/list failed after 1.5s on version 7.10.0 (3/10 done)"),
                       "❌ operations/list failed after 1.5s on version 7.10.0 (3/10 done)")
        XCTAssertEqual(LogPrivacy.standard("❌ Could not open watchsync.sqlite: com.blainemiller.ReSpace error"),
                       "❌ Could not open watchsync.sqlite: com.blainemiller.ReSpace error")
    }

    func testHangBacktracesAreKeptWhole() {
        let line = "[Hang] main thread stalled 2.10s — backtrace:\n  0 libswiftCore.dylib + 1234"
        XCTAssertEqual(LogPrivacy.standard(line), line)
    }

    func testTheTestHostLogsInFull() {
        // Tests read lines back from the host's own log; it is never shared.
        XCTAssertEqual(LogPrivacy.filtered("Scanning Music/01 Breakwater.mp3"), "Scanning Music/01 Breakwater.mp3")
    }
}

/// Values on their way to the system log. The test host has Debug Logging
/// off in its App Group unless a developer turned it on, so these check the
/// pure parts.
final class LogRedactionTests: XCTestCase {

    func testValuesWithNoPathOrFileNameAreLeftAlone() {
        XCTAssertEqual(LogRedaction.text(42), "42")
        XCTAssertEqual(LogRedaction.text("activated"), "activated")
        XCTAssertEqual(LogRedaction.text(true), "true")
    }

    func testRedactRemovesPathsAndFileNamesFromAnyText() {
        XCTAssertEqual(LogRedaction.redact("The file “Tax Return 2025.pdf” couldn’t be opened."),
                       "The file <file>” couldn’t be opened.")
        XCTAssertEqual(LogRedaction.redact("no such file: /private/var/mobile/Library/secret-plan.txt"),
                       "no such file: <path>")
        XCTAssertEqual(LogRedaction.redact("3 of 10 items"), "3 of 10 items")
    }

    func testPlaceholderKinds() {
        XCTAssertEqual(LogRedaction.placeholder(for: "Music/Low Tide"), "<path>")
        XCTAssertEqual(LogRedaction.placeholder(for: "song.m4a"), "<file>")
        XCTAssertEqual(LogRedaction.placeholder(for: "https://example.net/x"), "<url>")
        XCTAssertNil(LogRedaction.placeholder(for: "operations/list"))
        XCTAssertNil(LogRedaction.placeholder(for: "7.10.0"))
        XCTAssertNil(LogRedaction.placeholder(for: "rclone.conf"))
    }
}
