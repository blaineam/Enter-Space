//
//  HelpAndFeedbackTests.swift
//  EnterSpaceTests
//
//  The guided bug/feature mail and the Help topic table. The mail must reach a
//  real mailbox (a hard-coded per-app alias once bounced silently) and carry
//  the diagnostics that make a report actionable; the Help topics are catalog
//  keys, so a duplicate or empty one breaks navigation or localization.
//

import XCTest
@testable import EnterSpace

@MainActor
final class HelpAndFeedbackTests: XCTestCase {

    private func parts(_ kind: EnterSpaceFeedback.Kind) throws -> (address: String, subject: String, body: String) {
        let url = try XCTUnwrap(EnterSpaceFeedback.mailtoURL(kind: kind))
        XCTAssertEqual(url.scheme, "mailto")
        let comps = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = comps.queryItems ?? []
        return (comps.path,
                items.first { $0.name == "subject" }?.value ?? "",
                items.first { $0.name == "body" }?.value ?? "")
    }

    func testBugReportGoesToTheSuiteInboxWithDiagnostics() throws {
        let m = try parts(.bug)
        XCTAssertEqual(m.address, EnterSpaceFeedback.supportEmail)
        XCTAssertNotEqual(m.address, "enter-space@wemiller.com", "that alias was never a real mailbox")
        XCTAssertEqual(m.subject, "Enter Space — Bug Report")
        XCTAssertTrue(m.body.contains("Steps to reproduce:"))
        XCTAssertTrue(m.body.contains("App version: "))
        XCTAssertTrue(m.body.contains("Device: "))
    }

    func testFeatureSuggestionHasItsOwnTemplate() throws {
        let m = try parts(.feature)
        XCTAssertEqual(m.address, EnterSpaceFeedback.supportEmail)
        XCTAssertEqual(m.subject, "Enter Space — Feature Suggestion")
        XCTAssertTrue(m.body.contains("What I'd like to be able to do:"))
        XCTAssertFalse(m.body.contains("Steps to reproduce:"))
    }

    func testReservedQueryCharactersAreEscapedSoTheBodyCannotTruncate() throws {
        let url = try XCTUnwrap(EnterSpaceFeedback.mailtoURL(kind: .bug))
        let raw = url.absoluteString
        // Exactly one query: a stray '&', '=' or '?' in the body would split it.
        XCTAssertEqual(raw.filter { $0 == "?" }.count, 1)
        XCTAssertEqual(raw.components(separatedBy: "&").count, 2, "subject and body only")
        XCTAssertFalse(raw.contains(" "))
        XCTAssertFalse(raw.contains("\n"))
    }

    func testHelpTopicsAreUniqueAndComplete() {
        let topics = HelpView.HelpTopic.allCases
        XCTAssertEqual(topics.count, 17)
        XCTAssertEqual(Set(topics.map(\.rawValue)).count, topics.count, "raw values are catalog keys")
        XCTAssertEqual(Set(topics.map(\.icon)).count, topics.count, "each topic has its own glyph")
        for t in topics {
            XCTAssertFalse(t.rawValue.isEmpty)
            XCTAssertFalse(t.icon.isEmpty)
        }
        XCTAssertEqual(topics.first, .gettingStarted)
        XCTAssertEqual(topics.last, .legal)
    }

    func testHelpTopicsRoundTripThroughTheirRawValue() {
        for t in HelpView.HelpTopic.allCases {
            XCTAssertEqual(HelpView.HelpTopic(rawValue: t.rawValue), t)
        }
        XCTAssertNil(HelpView.HelpTopic(rawValue: "No Such Topic"))
    }
}
