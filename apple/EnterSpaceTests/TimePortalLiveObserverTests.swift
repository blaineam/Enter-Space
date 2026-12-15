//
//  TimePortalLiveObserverTests.swift
//  EnterSpaceTests
//
//  The part of Time Portal that looks at a destination directly. Exercised
//  against a destination on the local filesystem, which takes the same shape
//  of answer as a remote one: tree-relative paths, one level or a subtree.
//

import XCTest
@testable import EnterSpace

final class TimePortalLiveObserverTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-observer-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let media = root.appendingPathComponent("Music/Media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try "a".write(to: media.appendingPathComponent("a.m4a"), atomically: true, encoding: .utf8)
        try "bb".write(to: root.appendingPathComponent("Music/sentinel"), atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func target(_ relative: String) -> UnifiedRecoveryIndex.LiveObservationTarget {
        .init(syncID: UUID(), destinationFs: root.path, relativePath: relative)
    }

    func testLevelListsDirectChildrenWithTreeRelativePaths() async throws {
        let found = await TimePortalLiveObserver.level(target("Music"))
        let entries = try XCTUnwrap(found)
        let byPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0) })
        XCTAssertEqual(Set(byPath.keys), ["Music/Media", "Music/sentinel"])
        XCTAssertEqual(byPath["Music/Media"]?.isDirectory, true)
        XCTAssertEqual(byPath["Music/sentinel"]?.size, 2)
    }

    func testSubtreeWalksEverythingUnderAFolder() async throws {
        let found = await TimePortalLiveObserver.subtree(target("Music"), isDirectory: true)
        let observation = try XCTUnwrap(found)
        XCTAssertTrue(observation.complete)
        XCTAssertEqual(Set(observation.entries.map(\.path)), ["Music/Media/a.m4a", "Music/sentinel"])
    }

    func testSubtreeOfAFileIsThatFileAlone() async throws {
        let found = await TimePortalLiveObserver.subtree(target("Music/sentinel"), isDirectory: false)
        let observation = try XCTUnwrap(found)
        XCTAssertEqual(observation.entries.map(\.path), ["Music/sentinel"])
    }

    func testAMissingFolderIsNoObservationNotAnEmptyOne() async {
        let level = await TimePortalLiveObserver.level(target("Nope"))
        XCTAssertNil(level)
        let subtree = await TimePortalLiveObserver.subtree(target("Nope"), isDirectory: true)
        XCTAssertNil(subtree, "an empty answer would read as ‘nothing there’")
    }

    func testModTimesParseWithAndWithoutFractionalSeconds() {
        XCTAssertEqual(TimePortalLiveObserver.parseModTime("2026-11-07T16:49:00Z"),
                       TimePortalLiveObserver.parseModTime("2026-11-07T16:49:00.000Z"))
        XCTAssertEqual(TimePortalLiveObserver.parseModTime("garbage"), .distantPast,
                       "never ‘now’: that would hide an old file from every earlier instant")
    }
}
