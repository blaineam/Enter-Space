//
//  ShareScopeRetainerTests.swift
//  EnterSpaceTests
//
//  A folder handed in by the Share Extension keeps its sandbox scope only while
//  something still needs it. These pin the reference counting and the
//  longest-ancestor lookup the editor and gallery rely on, plus the
//  `enterspace://` entry-point URL gate in front of ShareEntryDispatcher.
//

import XCTest
@testable import EnterSpace

@MainActor
final class ShareScopeRetainerTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShareScopeRetainerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // Balance anything a failed assertion left retained.
        for _ in 0..<4 { ShareScopeRetainer.shared.release(root) }
        for name in ["a", "a/b", "ab"] {
            for _ in 0..<4 { ShareScopeRetainer.shared.release(root.appendingPathComponent(name)) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    private func dir(_ name: String) throws -> URL {
        let u = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    func testRetainedFolderIsFoundForItselfAndItsDescendants() throws {
        let folder = try dir("a")
        ShareScopeRetainer.shared.retain(folder)
        let r = ShareScopeRetainer.shared
        XCTAssertEqual(r.ancestorRetained(for: folder.path)?.standardizedFileURL.path,
                       folder.standardizedFileURL.path)
        XCTAssertEqual(r.ancestorRetained(for: folder.appendingPathComponent("x/y.txt").path)?.standardizedFileURL.path,
                       folder.standardizedFileURL.path)
    }

    func testSiblingWithSharedPrefixIsNotAnAncestor() throws {
        let folder = try dir("a")
        let sibling = try dir("ab")
        ShareScopeRetainer.shared.retain(folder)
        XCTAssertNil(ShareScopeRetainer.shared.ancestorRetained(for: sibling.path),
                     "/…/a must not claim /…/ab")
    }

    func testLongestRetainedAncestorWins() throws {
        let outer = try dir("a")
        let inner = try dir("a/b")
        ShareScopeRetainer.shared.retain(outer)
        ShareScopeRetainer.shared.retain(inner)
        let found = ShareScopeRetainer.shared.ancestorRetained(for: inner.appendingPathComponent("f.txt").path)
        XCTAssertEqual(found?.standardizedFileURL.path, inner.standardizedFileURL.path)
    }

    func testScopeDropsOnlyWhenEveryRetainIsReleased() throws {
        let folder = try dir("a")
        let r = ShareScopeRetainer.shared
        r.retain(folder)
        r.retain(folder)
        r.release(folder)
        XCTAssertNotNil(r.ancestorRetained(for: folder.path), "one holder is still open")
        r.release(folder)
        XCTAssertNil(r.ancestorRetained(for: folder.path), "last release drops the entry")
    }

    func testReleasingAnUnretainedURLIsANoOp() throws {
        let folder = try dir("a")
        ShareScopeRetainer.shared.release(folder)
        XCTAssertNil(ShareScopeRetainer.shared.ancestorRetained(for: folder.path))
    }

    // MARK: URL gate

    func testHandleURLRejectsOtherSchemesAndUnknownHosts() {
        XCTAssertFalse(ShareEntryDispatcher.handleURL(URL(string: "https://open-editor?path=/x")!))
        XCTAssertFalse(ShareEntryDispatcher.handleURL(URL(string: "enterspace://not-a-share-host?path=/x")!))
        XCTAssertFalse(ShareEntryDispatcher.handleURL(URL(string: "enterspace:///no-host")!))
    }

    func testHandleURLRecognizesAShareHostButNeedsAPath() {
        for host in ["open-editor", "open-gallery", "open-gallery-folder", "add-folder"] {
            XCTAssertTrue(ShareEntryDispatcher.handleURL(URL(string: "enterspace://\(host)")!),
                          "\(host) is recognised (claimed) even when it carries no path to act on")
            XCTAssertTrue(ShareEntryDispatcher.handleURL(URL(string: "enterspace://\(host)?other=1")!))
        }
    }

    func testSecureDropEnvelopeTargetsAreCodableAndHashable() throws {
        let t = ShareSecureDropWindowTarget(url: URL(fileURLWithPath: "/tmp/a b.txt"), isDirectory: false)
        let back = try JSONDecoder().decode(ShareSecureDropWindowTarget.self, from: JSONEncoder().encode(t))
        XCTAssertEqual(back, t)
        XCTAssertEqual(Set([t, back]).count, 1)
        XCTAssertNotEqual(ShareEntryEditorTarget(url: t.url), ShareEntryEditorTarget(url: t.url),
                          "each editor target gets a fresh identity so SwiftUI re-presents it")
    }
}
