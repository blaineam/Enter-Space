//
//  ExternalEditSessionTests.swift
//  EnterSpaceTests
//
//  "Open In…" for remote files: saves made by another app to the working copy
//  must reach the remote exactly once per save, a foreign remote change must
//  block the upload, and working copies must not be left behind.
//

import XCTest
@testable import EnterSpace

private final class FakeBackend: ExternalEditBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var _remote: ExternalEditRemoteInfo?
    private var _uploads: [(path: String, data: Data)] = []
    private var _failNext = false
    private var counter = 0

    init(modTime: String? = "t0") { _remote = modTime.map { ExternalEditRemoteInfo(modTime: $0, size: 0) } }

    var uploads: [(path: String, data: Data)] { lock.withLock { _uploads } }
    func setRemote(modTime: String?) { lock.withLock { _remote = modTime.map { ExternalEditRemoteInfo(modTime: $0, size: 0) } } }
    func failNextUpload() { lock.withLock { _failNext = true } }

    func stat(remote: String, path: String) async throws -> ExternalEditRemoteInfo? { lock.withLock { _remote } }

    func upload(localURL: URL, remote: String, path: String) async throws {
        let data = try Data(contentsOf: localURL)
        try lock.withLock {
            if _failNext { _failNext = false; throw NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "boom"]) }
            _uploads.append((path, data))
            if path == "dir/file.txt" { counter += 1; _remote = ExternalEditRemoteInfo(modTime: "up\(counter)", size: Int64(data.count)) }
        }
    }
}

@MainActor
final class ExternalEditSessionTests: XCTestCase {
    private var dir: URL!
    private var file: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ExternalEditTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("file.txt")
        try "original".write(to: file, atomically: false, encoding: .utf8)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private func makeSession(_ backend: FakeBackend, baseline: String? = "t0") -> ExternalEditSession {
        let s = ExternalEditSession(remote: "r", remotePath: "dir/file.txt", workingURL: file,
                                    workingDirectory: dir, baselineModTime: baseline, backend: backend, debounce: 0.15)
        s.start(pollInterval: 0.2)
        return s
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond(), Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    func testNoUploadUntilTheFileIsSaved() async throws {
        let backend = FakeBackend()
        let s = makeSession(backend)
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertTrue(backend.uploads.isEmpty)
        XCTAssertEqual(s.state, .watching)
        await s.stop(removeWorkingCopy: false)
    }

    func testInPlaceSaveIsUploaded() async throws {
        let backend = FakeBackend()
        let s = makeSession(backend)
        try "edited".write(to: file, atomically: false, encoding: .utf8)
        await waitUntil { backend.uploads.count == 1 }
        XCTAssertEqual(backend.uploads.first?.data, Data("edited".utf8))
        XCTAssertEqual(backend.uploads.first?.path, "dir/file.txt")
        await waitUntil { if case .synced = s.state { return true } else { return false } }
        guard case .synced = s.state else { return XCTFail("state \(s.state)") }
        await s.stop(removeWorkingCopy: false)
    }

    func testAtomicReplaceSaveIsUploadedAndSubsequentSavesToo() async throws {
        let backend = FakeBackend()
        let s = makeSession(backend)
        try "v1".write(to: file, atomically: true, encoding: .utf8)
        await waitUntil { backend.uploads.count == 1 }
        try "v2 longer".write(to: file, atomically: true, encoding: .utf8)
        await waitUntil { backend.uploads.count == 2 }
        XCTAssertEqual(backend.uploads.map(\.data), [Data("v1".utf8), Data("v2 longer".utf8)])
        await s.stop(removeWorkingCopy: false)
    }

    func testBurstOfWritesCollapsesToOneUpload() async throws {
        let backend = FakeBackend()
        let s = makeSession(backend)
        for i in 1...5 {
            try String(repeating: "x", count: i * 10).write(to: file, atomically: false, encoding: .utf8)
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        await waitUntil { backend.uploads.count >= 1 }
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(backend.uploads.count, 1)
        XCTAssertEqual(backend.uploads.first?.data.count, 50)
        await s.stop(removeWorkingCopy: false)
    }

    func testForeignRemoteChangeBlocksUploadAsConflict() async throws {
        let backend = FakeBackend()
        let s = makeSession(backend)
        backend.setRemote(modTime: "someone-else")
        try "mine".write(to: file, atomically: false, encoding: .utf8)
        await waitUntil { s.state == .conflict }
        XCTAssertEqual(s.state, .conflict)
        XCTAssertTrue(backend.uploads.isEmpty)
        await s.stop(removeWorkingCopy: false)
    }

    func testConflictOverwriteUploadsToOriginalPath() async throws {
        let backend = FakeBackend()
        let s = makeSession(backend)
        backend.setRemote(modTime: "someone-else")
        try "mine".write(to: file, atomically: false, encoding: .utf8)
        await waitUntil { s.state == .conflict }
        await s.resolveConflict(.overwrite)
        XCTAssertEqual(backend.uploads.map(\.path), ["dir/file.txt"])
        guard case .synced = s.state else { return XCTFail("state \(s.state)") }
        await s.stop(removeWorkingCopy: false)
    }

    func testConflictSaveAsCopyLeavesOriginalAlone() async throws {
        let backend = FakeBackend()
        let s = makeSession(backend)
        s.conflictCopyPath = { "\($0).conflict" }
        backend.setRemote(modTime: "someone-else")
        try "mine".write(to: file, atomically: false, encoding: .utf8)
        await waitUntil { s.state == .conflict }
        await s.resolveConflict(.saveAsCopy)
        XCTAssertEqual(backend.uploads.map(\.path), ["dir/file.txt.conflict"])
        await s.stop(removeWorkingCopy: false)
    }

    func testRemoteDeletedIsReportedNotRecreatedSilently() async throws {
        let backend = FakeBackend()
        let s = makeSession(backend)
        backend.setRemote(modTime: nil)
        try "mine".write(to: file, atomically: false, encoding: .utf8)
        await waitUntil { s.state == .remoteDeleted }
        XCTAssertEqual(s.state, .remoteDeleted)
        XCTAssertTrue(backend.uploads.isEmpty)
        await s.stop(removeWorkingCopy: false)
    }

    func testOwnUploadIsNotMistakenForForeignChange() async throws {
        let backend = FakeBackend()
        let s = makeSession(backend)
        try "one".write(to: file, atomically: false, encoding: .utf8)
        await waitUntil { backend.uploads.count == 1 }
        try "two!".write(to: file, atomically: false, encoding: .utf8)
        await waitUntil { backend.uploads.count == 2 }
        XCTAssertEqual(backend.uploads.count, 2)
        XCTAssertNotEqual(s.state, .conflict)
        await s.stop(removeWorkingCopy: false)
    }

    func testFailedUploadSurfacesAndRetrySucceeds() async throws {
        let backend = FakeBackend()
        let s = makeSession(backend)
        backend.failNextUpload()
        try "edited".write(to: file, atomically: false, encoding: .utf8)
        await waitUntil { if case .failed = s.state { return true } else { return false } }
        guard case .failed(let message) = s.state else { return XCTFail("state \(s.state)") }
        XCTAssertEqual(message, "boom")
        await s.retry()
        XCTAssertEqual(backend.uploads.count, 1)
        guard case .synced = s.state else { return XCTFail("state \(s.state)") }
        await s.stop(removeWorkingCopy: false)
    }

    func testStopRemovesWorkingCopyOnlyWhenEverythingIsSynced() async throws {
        let backend = FakeBackend()
        let s = makeSession(backend)
        try "edited".write(to: file, atomically: false, encoding: .utf8)
        await s.stop() // flushes the pending save, then cleans up
        XCTAssertEqual(backend.uploads.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))

        // Unsyncable edit: keep the user's work.
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "original".write(to: file, atomically: false, encoding: .utf8)
        let b2 = FakeBackend()
        let s2 = makeSession(b2)
        b2.setRemote(modTime: "other")
        try "precious".write(to: file, atomically: false, encoding: .utf8)
        await s2.stop()
        XCTAssertTrue(b2.uploads.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testSweepRemovesOnlyStaleWorkingCopies() throws {
        let root = dir.appendingPathComponent("root")
        let old = root.appendingPathComponent("old"), fresh = root.appendingPathComponent("fresh")
        for d in [old, fresh] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3 * 86400)], ofItemAtPath: old.path)
        let manager = ExternalEditManager(backend: FakeBackend(), rootDirectory: root)
        manager.sweepStaleWorkingCopies()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
    }
}
