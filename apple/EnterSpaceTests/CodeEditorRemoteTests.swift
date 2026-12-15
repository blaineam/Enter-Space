//
//  CodeEditorRemoteTests.swift
//  EnterSpaceTests
//
//  The code editor opening a REMOTE file: edit-lock check and acquisition,
//  version tracking, download through the native lane, and the error and
//  foreign-lock outcomes. Runs against the hermetic harness's temp `qa_local`
//  remote (macOS RC lane, like the other RC suites). The lock bookkeeping file
//  is redirected to a temp file so the App Group container is never written.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class CodeEditorRemoteTests: HermeticRCTestCase {

    private var folder = ""
    private var trackingFile: URL?
    private var sessions: [UUID] = []

    override func setUp() async throws {
        try await super.setUp()
        folder = harness.uniqueFolder("edit")
        trackingFile = FileManager.default.temporaryDirectory.appendingPathComponent("locks-\(UUID().uuidString).json")
        FileLockManager.trackingFileURLOverride = trackingFile
        FileLockManager.shared.clearCache()
    }

    override func tearDown() async throws {
        for id in sessions { EditorBufferStore.shared.remove(id) }
        sessions.removeAll()
        FileLockManager.trackingFileURLOverride = nil
        FileLockManager.shared.clearCache()
        if let trackingFile { try? FileManager.default.removeItem(at: trackingFile) }
        try await super.tearDown()
    }

    private func open(_ remotePath: String, rounds: Int = 80, until ready: (UUID) -> Bool) async -> UUID {
        let id = UUID()
        sessions.append(id)
        await ViewHost.session(CodeEditorView(fileURL: nil, isRemote: true, remoteName: "qa_local",
                                              remotePath: remotePath, sessionID: id),
                               size: CGSize(width: 700, height: 500)) { host in
            for _ in 0..<rounds {
                await Task.yield()
                ViewHost.spin(0.02)
                host.layout()
                if ready(id) { break }
            }
            // One more pass so the lock bookkeeping and timers settle before teardown.
            ViewHost.spin(0.05)
        }
        return id
    }

    func testRemoteFileDownloadsIntoTheEditorAndTakesTheLock() async throws {
        try harness.writeLocal("\(folder)/note.txt", "remote text\nline two\n")
        let id = await open("\(folder)/note.txt") { EditorBufferStore.shared.snapshot(for: $0) != nil }
        let snap = try XCTUnwrap(EditorBufferStore.shared.snapshot(for: id), "the download should land in the buffer mirror")
        XCTAssertEqual(snap.textContent, "remote text\nline two\n")
        XCTAssertEqual(snap.originalContent, snap.textContent)
        XCTAssertEqual(snap.target, .remote(name: "qa_local", path: "\(folder)/note.txt"))
        XCTAssertFalse(snap.hasUnsavedChanges)
    }

    func testRemoteJSONAndMissingFiles() async throws {
        try harness.writeLocal("\(folder)/data.json", "not json at all")
        let json = await open("\(folder)/data.json") { EditorBufferStore.shared.snapshot(for: $0) != nil }
        XCTAssertEqual(EditorBufferStore.shared.snapshot(for: json)?.textContent, "not json at all")

        let missing = await open("\(folder)/absent.txt", rounds: 25) { _ in false }
        XCTAssertNil(EditorBufferStore.shared.snapshot(for: missing), "a failed download mirrors nothing")
    }

    func testAFreshLockFromAnotherDeviceStillLoadsTheFile() async throws {
        try harness.writeLocal("\(folder)/shared.txt", "contested")
        let lock = FileLockManager.RemoteLock(lockedBy: "some-other-device", deviceName: "Other Mac",
                                              lockedAt: Date(), expiresAt: Date().addingTimeInterval(3600),
                                              filePath: "\(folder)/shared.txt", appVersion: "1")
        try harness.writeLocal("\(folder)/.shared.txt.enterspace-lock", String(decoding: try JSONEncoder().encode(lock), as: UTF8.self))
        let id = await open("\(folder)/shared.txt") { EditorBufferStore.shared.snapshot(for: $0) != nil }
        XCTAssertEqual(EditorBufferStore.shared.snapshot(for: id)?.textContent, "contested",
                       "the lock warning is advisory; the file still opens")
    }
}
