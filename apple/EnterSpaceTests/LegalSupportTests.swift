//
//  LegalSupportTests.swift
//  EnterSpaceTests
//
//  The one-time acknowledgement before the first destructive task, the gate
//  that drives it, and the bundled legal text. Hermetic: isolated defaults
//  suites, no UI.
//

import XCTest
@testable import EnterSpace

@MainActor
final class LegalSupportTests: XCTestCase {

    private func freshDefaults(_ name: String = #function) -> UserDefaults {
        let suite = "es.legal.tests.\(name)"
        let d = UserDefaults(suiteName: suite)!
        d.removePersistentDomain(forName: suite)
        return d
    }

    // MARK: Record

    func testNothingIsAcceptedOnAFreshInstall() {
        let d = freshDefaults()
        XCTAssertFalse(DestructiveTaskAcknowledgement.isAccepted(defaults: d))
        XCTAssertNil(DestructiveTaskAcknowledgement.acceptedDate(defaults: d))
    }

    func testRecordingStoresVersionDateAndTermsVersion() {
        let d = freshDefaults()
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        DestructiveTaskAcknowledgement.record(defaults: d, now: when, version: 1, termsVersion: 3)
        XCTAssertTrue(DestructiveTaskAcknowledgement.isAccepted(defaults: d, requiredVersion: 1))
        XCTAssertEqual(DestructiveTaskAcknowledgement.acceptedDate(defaults: d), when)
        XCTAssertEqual(d.integer(forKey: DestructiveTaskAcknowledgement.termsVersionKey), 3)
    }

    func testOnlyAMaterialWarningChangeAsksAgain() {
        let d = freshDefaults()
        DestructiveTaskAcknowledgement.record(defaults: d, version: 1, termsVersion: 1)
        // A newer Terms version alone must not nag.
        XCTAssertTrue(DestructiveTaskAcknowledgement.isAccepted(defaults: d, requiredVersion: 1))
        // A bumped acknowledgement version does.
        XCTAssertFalse(DestructiveTaskAcknowledgement.isAccepted(defaults: d, requiredVersion: 2))
    }

    // MARK: Which tasks are destructive

    func testSyncBiSyncAndMoveAreDestructiveCopyAndPhotosBackupAreNot() {
        for type in ScheduledSync.SyncType.allCases {
            let expected = (type == .sync || type == .bisync || type == .move)
            XCTAssertEqual(type.isDestructive, expected, "\(type)")
        }
    }

    // MARK: Gate

    func testNonDestructiveActionRunsImmediatelyAndAsksNothing() {
        let gate = DestructiveTaskGate(defaults: freshDefaults())
        var ran = 0
        gate.run(destructive: false) { ran += 1 }
        XCTAssertEqual(ran, 1)
        XCTAssertFalse(gate.isPresenting)
    }

    func testFirstDestructiveActionWaitsThenRunsOnAcceptAndIsRemembered() {
        let d = freshDefaults()
        let gate = DestructiveTaskGate(defaults: d)
        var ran = 0
        gate.run(destructive: true) { ran += 1 }
        XCTAssertEqual(ran, 0)
        XCTAssertTrue(gate.isPresenting)

        gate.accept()
        XCTAssertEqual(ran, 1)
        XCTAssertFalse(gate.isPresenting)
        XCTAssertTrue(DestructiveTaskAcknowledgement.isAccepted(defaults: d))

        // Second time: no sheet, runs straight away.
        gate.run(destructive: true) { ran += 1 }
        XCTAssertEqual(ran, 2)
        XCTAssertFalse(gate.isPresenting)
    }

    func testCancellingNeverRunsTheActionAndRecordsNothing() {
        let d = freshDefaults()
        let gate = DestructiveTaskGate(defaults: d)
        var ran = 0
        gate.run(destructive: true) { ran += 1 }
        gate.cancel()
        XCTAssertEqual(ran, 0)
        XCTAssertFalse(gate.isPresenting)
        XCTAssertFalse(DestructiveTaskAcknowledgement.isAccepted(defaults: d))
        // Accepting after a cancel has nothing pending to run.
        gate.accept()
        XCTAssertEqual(ran, 0)
    }

    // MARK: Text

    func testChunksKeepEveryLineInOrder() {
        let text = (1...95).map { "line \($0)" }.joined(separator: "\n")
        let chunks = LegalText.chunks(text, lines: 40)
        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(chunks.joined(separator: "\n"), text)
    }

    /// Repo root, found from this file's compile-time path.
    /// Source files are not in the QA guest (only build products are copied there); the
    /// legal-terms and legal-notices Soren suites check the same files on the host.
    private func repoText(_ path: String) throws -> String {
        let url = repoRoot.appendingPathComponent(path)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "source tree not present (QA guest)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    func testTermsAreSupplementaryToApplesStandardEULA() throws {
        let t = try repoText("EnterSpaceShared/Legal/EnterSpaceTerms.txt")
        XCTAssertTrue(t.contains("in addition to Apple's standard Licensed Application End User License Agreement"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoRoot.appendingPathComponent("AppStore/EULA.en-US.txt").path),
                       "The store keeps Apple's standard EULA; do not add a custom EULA file.")
    }

    func testTermsCarryTheClausesThisAppDependsOn() throws {
        let t = try repoText("EnterSpaceShared/Legal/EnterSpaceTerms.txt")
        let lower = t.lowercased()
        for needle in ["back up your data first", "permanently delete", "delete guard", "check now",
                       "\"as is\"", "loss of data", "the greater of", "us$100", "state of california",
                       "apple processes payments", "affiliated with", "at least 13", "at least 16",
                       "third-party beneficiaries", "binding arbitration", "american arbitration association",
                       "class action", "jury", "opt out", "small-claims", "within one year",
                       "beyond our control", "sanctions", "whole agreement",
                       "no waiver", "severability", "assign"] {
            XCTAssertTrue(lower.contains(needle), "Terms are missing: \(needle)")
        }
        // The operator and the venue come from the one set of constants.
        XCTAssertTrue(t.contains(LegalConstants.operatorName))
        XCTAssertTrue(t.contains("\(LegalConstants.venueCounty) County, California"))
        XCTAssertTrue(t.contains(LegalConstants.termsURL))
        XCTAssertTrue(t.contains(LegalConstants.privacyURL))
        XCTAssertFalse(t.contains("["), "A placeholder is still in the Terms.")
        XCTAssertFalse(t.contains("{"), "An unresolved field is still in the Terms.")
    }

    func testNoticesCarryDerivedAndBundledThirdPartyLicenses() throws {
        let n = try repoText("THIRD_PARTY_NOTICES.txt")
        for needle in ["Paul Toffoloni", "Niels Provos", "Opus (Xiph.Org", "libvpx (The WebM Project", "dav1d (VideoLAN",
                       "Apache License 2.0 with LLVM Exceptions", "Enter Space only extracts archives",
                       "ships no key of its own", "third_party/sddl-shim"] {
            XCTAssertTrue(n.contains(needle), "Notices are missing: \(needle)")
        }
        XCTAssertFalse(n.contains("[LGPL] applies to"), "An LGPL module is linked again.")
    }

    func testNoticesFileMentionsRcloneItsLicenseAndTheFork() throws {
        let n = try repoText("THIRD_PARTY_NOTICES.txt")
        XCTAssertTrue(n.contains("github.com/rclone/rclone (Enter Space fork)"))
        XCTAssertTrue(n.contains("Nick Craig-Wood"))
        XCTAssertTrue(n.contains("Permission is hereby granted, free of charge"))
        let bundled = try repoText("EnterSpaceShared/Legal/ThirdPartyNotices.txt")
        XCTAssertEqual(n, bundled)
    }
}
