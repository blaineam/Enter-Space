//
//  CodeEditorHostingTests.swift
//  EnterSpaceTests
//
//  Hosts CodeEditorView in an offscreen window over temp files so the load
//  paths, the error views, the draft auto-restore and the git "files changed
//  on disk" reload actually run. The editor mirrors its buffer into
//  EditorBufferStore under the session id it is given, which is what these
//  tests read back. Local files only: the remote path takes file locks and
//  talks to the shared rclone instance, which tests must not touch.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class CodeEditorHostingTests: XCTestCase {

    private var dir: URL!
    private var sessions: [UUID] = []
    private let drafts = DraftManager.shared

    override func setUp() async throws {
        dir = MediaFixtures.tempDir("editor-host")
    }

    override func tearDown() async throws {
        for id in sessions { EditorBufferStore.shared.remove(id) }
        sessions.removeAll()
        try? FileManager.default.removeItem(at: dir)
    }

    private func newSession() -> UUID {
        let id = UUID()
        sessions.append(id)
        return id
    }

    private func write(_ name: String, _ text: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func pump(_ host: ViewHost, rounds: Int = 12) async {
        for _ in 0..<rounds {
            await Task.yield()
            ViewHost.spin(0.01)
            host.layout()
        }
    }

    // MARK: Loading

    func testLocalFileLoadsIntoTheBufferMirror() async throws {
        let url = try write("main.swift", "let answer = 42\nprint(answer)\n")
        let id = newSession()
        await ViewHost.session(CodeEditorView(fileURL: url, sessionID: id), size: CGSize(width: 700, height: 500)) { host in
            await pump(host)
            XCTAssertGreaterThan(host.renderedViewCount, 3)
        }
        let snap = try XCTUnwrap(EditorBufferStore.shared.snapshot(for: id))
        XCTAssertEqual(snap.textContent, "let answer = 42\nprint(answer)\n")
        XCTAssertEqual(snap.originalContent, snap.textContent)
        XCTAssertFalse(snap.hasUnsavedChanges)
        XCTAssertEqual(snap.target, .local(url))
    }

    func testJSONFileLoadsWithoutHangingOnNonJSONContent() async throws {
        let url = try write("blob.json", "SGVsbG8gd29ybGQ=")
        let id = newSession()
        await ViewHost.session(CodeEditorView(fileURL: url, sessionID: id), size: CGSize(width: 700, height: 500)) { host in
            await pump(host)
        }
        XCTAssertEqual(EditorBufferStore.shared.snapshot(for: id)?.textContent, "SGVsbG8gd29ybGQ=")
    }

    func testMissingNonUTF8AndURLlessFilesShowTheErrorView() async throws {
        let bad = dir.appendingPathComponent("binary.dat")
        try Data([0xFF, 0xFE, 0xFD, 0x80]).write(to: bad)
        let cases: [(URL?, String)] = [
            (dir.appendingPathComponent("absent.txt"), "missing"),
            (bad, "not utf-8"),
            (nil, "no url"),
        ]
        for (url, label) in cases {
            let id = newSession()
            await ViewHost.session(CodeEditorView(fileURL: url, sessionID: id), size: CGSize(width: 500, height: 400)) { host in
                await pump(host, rounds: 4)
                XCTAssertGreaterThan(host.renderedViewCount, 1, label)
            }
            XCTAssertNil(EditorBufferStore.shared.snapshot(for: id), "\(label): nothing is mirrored for a failed load")
        }
    }

    func testRemoteTargetsWithoutAConfigurationFailFast() async {
        let id = newSession()
        await ViewHost.session(CodeEditorView(fileURL: nil, isRemote: true, remoteName: nil, remotePath: nil, sessionID: id),
                               size: CGSize(width: 500, height: 400)) { host in
            await pump(host, rounds: 4)
            XCTAssertGreaterThan(host.renderedViewCount, 1)
        }
        XCTAssertNil(EditorBufferStore.shared.snapshot(for: id))
    }

    // MARK: Git reload notification

    func testGitRestoreOfThisFileReloadsACleanBuffer() async throws {
        let url = try write("tracked.txt", "before")
        let id = newSession()
        await ViewHost.session(CodeEditorView(fileURL: url, sessionID: id), size: CGSize(width: 700, height: 500)) { host in
            await pump(host)
            XCTAssertEqual(EditorBufferStore.shared.snapshot(for: id)?.textContent, "before")

            try? "after discard".write(to: url, atomically: true, encoding: .utf8)
            // A path list that does not include this file is ignored …
            NotificationCenter.default.post(name: .gitFilesRestored, object: nil,
                                            userInfo: ["paths": [dir.appendingPathComponent("other.txt").path]])
            await pump(host, rounds: 4)
            XCTAssertEqual(EditorBufferStore.shared.snapshot(for: id)?.textContent, "before")

            // … as is a notification with neither paths nor a workdir …
            NotificationCenter.default.post(name: .gitFilesRestored, object: nil, userInfo: ["x": 1])
            NotificationCenter.default.post(name: .gitFilesRestored, object: nil)
            await pump(host, rounds: 4)
            XCTAssertEqual(EditorBufferStore.shared.snapshot(for: id)?.textContent, "before")

            // … but listing this file reloads it from disk.
            NotificationCenter.default.post(name: .gitFilesRestored, object: nil,
                                            userInfo: ["paths": [url.path]])
            await pump(host)
            XCTAssertEqual(EditorBufferStore.shared.snapshot(for: id)?.textContent, "after discard")
        }
    }

    func testGitRestoreByWorkdirReloadsFilesInsideIt() async throws {
        let url = try write("inside.txt", "v1")
        let id = newSession()
        await ViewHost.session(CodeEditorView(fileURL: url, sessionID: id), size: CGSize(width: 700, height: 500)) { host in
            await pump(host)
            try? "v2 after checkout".write(to: url, atomically: true, encoding: .utf8)
            NotificationCenter.default.post(name: .gitFilesRestored, object: nil,
                                            userInfo: ["workdir": "/somewhere/else"])
            await pump(host, rounds: 4)
            XCTAssertEqual(EditorBufferStore.shared.snapshot(for: id)?.textContent, "v1", "a different workdir is ignored")
            NotificationCenter.default.post(name: .gitFilesRestored, object: nil,
                                            userInfo: ["workdir": dir.path])
            await pump(host)
            XCTAssertEqual(EditorBufferStore.shared.snapshot(for: id)?.textContent, "v2 after checkout")
        }
    }

    // MARK: Drafts

    func testAnUnsavedDraftNewerThanTheFileIsRestoredSilently() async throws {
        let url = try write("draft-target.txt", "on disk")
        // The file on disk is an hour old; the draft is from now.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: url.path)
        let saved = try XCTUnwrap(drafts.saveDraft(content: "unsaved edits from last session", for: url))
        defer { drafts.deleteAllDrafts(for: url); drafts.deleteDraft(at: saved) }
        let id = newSession()
        await ViewHost.session(CodeEditorView(fileURL: url, sessionID: id), size: CGSize(width: 700, height: 500)) { host in
            await pump(host, rounds: 20)
        }
        let snap = try XCTUnwrap(EditorBufferStore.shared.snapshot(for: id))
        XCTAssertEqual(snap.textContent, "unsaved edits from last session")
        XCTAssertEqual(snap.originalContent, "on disk")
        XCTAssertTrue(snap.hasUnsavedChanges)
    }

    func testAnOlderDraftOnlyPromptsAndLeavesTheBufferAlone() async throws {
        let url = try write("fresh.txt", "newer on disk")
        // Draft first, then the file is touched "later" (+1h): the draft is stale.
        let saved = try XCTUnwrap(drafts.saveDraft(content: "stale draft", for: url))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: url.path)
        defer { drafts.deleteAllDrafts(for: url); drafts.deleteDraft(at: saved) }
        let id = newSession()
        await ViewHost.session(CodeEditorView(fileURL: url, sessionID: id), size: CGSize(width: 700, height: 500)) { host in
            await pump(host, rounds: 20)
        }
        let snap = try XCTUnwrap(EditorBufferStore.shared.snapshot(for: id))
        XCTAssertEqual(snap.textContent, "newer on disk", "a stale draft must never overwrite newer disk content unprompted")
        XCTAssertFalse(snap.hasUnsavedChanges)
    }

    func testPreviewableAndMarkdownFilesHost() async throws {
        for name in ["page.html", "readme.md", "icon.svg", "plain.log"] {
            let url = try write(name, "# heading\n<p>x</p>\n")
            let id = newSession()
            await ViewHost.session(CodeEditorView(fileURL: url, sessionID: id), size: CGSize(width: 700, height: 500)) { host in
                await pump(host, rounds: 6)
                XCTAssertGreaterThan(host.renderedViewCount, 3, name)
            }
            XCTAssertNotNil(EditorBufferStore.shared.snapshot(for: id), name)
        }
    }
}
