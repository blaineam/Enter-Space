//
//  ShareInboxModelTests.swift
//  EnterSpaceTests
//
//  The share extension and the host app are separate processes that talk
//  through JSON in the App Group, and each carries its OWN copy of the action
//  types (the extension cannot link SharedData). The raw values and Codable
//  shape are the wire format, so drift between the two copies silently drops
//  queued shares. The queue itself (App Group defaults) is deliberately not
//  touched here.
//

import XCTest
@testable import EnterSpace

final class ShareInboxModelTests: XCTestCase {

    private let expected: [(SharedData.PendingShareActionKind, String)] = [
        (.openInCodeEditor, "openInCodeEditor"),
        (.openInMediaGallery, "openInMediaGallery"),
        (.openMediaGalleryFolder, "openMediaGalleryFolder"),
        (.addFolderBookmark, "addFolderBookmark"),
        (.saveToRemote, "saveToRemote"),
        (.secureDropSend, "secureDropSend"),
        (.openInTimePortal, "openInTimePortal"),
    ]

    func testActionKindRawValuesAreTheWireFormat() {
        for (kind, raw) in expected {
            XCTAssertEqual(kind.rawValue, raw)
            XCTAssertEqual(SharedData.PendingShareActionKind(rawValue: raw), kind)
        }
        XCTAssertNil(SharedData.PendingShareActionKind(rawValue: "somethingNew"),
                     "an unknown kind from a newer extension must fail to decode, not map to another action")
    }

    /// The extension's copy lives in EnterSpaceShare/ShareInbox.swift. Parse its
    /// source so a case added on one side only fails here instead of in the field.
    func testHostAndExtensionDeclareTheSameActionKinds() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = repo.appendingPathComponent("EnterSpaceShare/ShareInbox.swift")
        // Reads the source tree, which the QA VM guest does not have (it only runs the built tests).
        try XCTSkipUnless(FileManager.default.fileExists(atPath: source.path),
                          "source tree not available here (QA VM guest)")
        let text = try String(contentsOf: source, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "enum PendingShareActionKind"))
        let body = text[start.upperBound...]
        let end = try XCTUnwrap(body.range(of: "public struct PendingShareAction"))
        let declared = body[..<end.lowerBound]
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("case ") }
            .map { String($0.dropFirst(5)) }
        XCTAssertEqual(Set(declared), Set(expected.map(\.1)))
        XCTAssertEqual(declared.count, expected.count)
    }

    func testPendingActionRoundTripsThroughJSON() throws {
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        let a = SharedData.PendingShareAction(kind: .openInTimePortal, localPath: "/Users/me/Docs/a b.txt",
                                              bookmarkBase64: "QUJD", displayName: "a b.txt",
                                              isDirectory: false, createdAt: when)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .secondsSince1970
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .secondsSince1970
        XCTAssertEqual(try dec.decode(SharedData.PendingShareAction.self, from: enc.encode(a)), a)
    }

    func testPendingActionDefaultsToNoBookmark() {
        let a = SharedData.PendingShareAction(kind: .saveToRemote, localPath: "/tmp/x", displayName: "x", isDirectory: true)
        XCTAssertNil(a.bookmarkBase64, "no bookmark means an inbox copy the host owns and cleans up")
        XCTAssertTrue(a.isDirectory)
    }

    func testWidgetSnapshotFileNamesAreDistinct() {
        let names = [WidgetSharing.File.photo, .storage, .bandwidth, .sync].map(\.rawValue)
        XCTAssertEqual(Set(names).count, 4, "one JSON per widget so a write never rewrites another's bytes")
        XCTAssertTrue(names.allSatisfy { $0.hasSuffix(".json") })
    }
}
