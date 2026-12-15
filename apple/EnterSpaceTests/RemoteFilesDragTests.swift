//
//  RemoteFilesDragTests.swift
//  EnterSpaceTests
//
//  Drag and drop inside the remote file browser: which dropped rows actually
//  move, the server-side move / cross-remote copy an in-app drop performs, and
//  the folder export a drag out to Finder runs (rclone sync/copy into a temp
//  folder). Hermetic temp remotes through the app's RC request layer.
//

import XCTest
@testable import EnterSpace

final class RemoteFilesDragTests: HermeticRCTestCase {

    private var folder = ""

    override func setUp() async throws {
        try await super.setUp()
        folder = harness.uniqueFolder("drag")
        RemoteFiles.nativeTransportOverride = false
        await MainActor.run { FileCopyManager.shared.clearAll() }
    }

    override func tearDown() async throws {
        RemoteFiles.nativeTransportOverride = nil
        await MainActor.run { FileCopyManager.shared.clearAll() }
        try await super.tearDown()
    }

    private func payload(from remote: String, _ items: [(path: String, dir: Bool)]) -> RemoteFilesView.InternalDragPayload {
        .init(sourceRemote: remote, items: items.map {
            .init(path: $0.path, name: ($0.path as NSString).lastPathComponent, isDir: $0.dir, size: 3)
        })
    }

    // MARK: - Performing

    @MainActor
    private func drop(_ p: RemoteFilesView.InternalDragPayload, into remote: String, dir: String) async -> [String] {
        let movable = RemoteFilesTransfers.movableDropItems(payload: p, intoRemote: remote, intoDirPath: dir)
        return await withCheckedContinuation { cont in
            RemoteFilesTransfers.performInternalDrop(payload: p, items: movable, intoRemote: remote, intoDirPath: dir) {
                cont.resume(returning: $0)
            }
        }
    }

    @MainActor
    func testADropWithinOneRemoteMovesTheItems() async throws {
        try harness.writeLocal("\(folder)/src/one.txt", "1")
        try harness.writeLocal("\(folder)/src/tree/two.txt", "2")
        try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent("\(folder)/dest"), withIntermediateDirectories: true)
        let p = payload(from: "qa_local", [("\(folder)/src/one.txt", false), ("\(folder)/src/tree", true)])
        let failures = await drop(p, into: "qa_local", dir: "/\(folder)/dest")
        XCTAssertEqual(failures, [])
        XCTAssertEqual(harness.readLocal("\(folder)/dest/one.txt"), "1")
        XCTAssertEqual(harness.readLocal("\(folder)/dest/tree/two.txt"), "2")
        XCTAssertFalse(harness.localExists("\(folder)/src/one.txt"))
        XCTAssertEqual(FileCopyManager.shared.operations(forContext: "qa_local").count, 2)
    }

    @MainActor
    func testADropIntoTheRemoteRootUsesTheBareName() async throws {
        try harness.writeLocal("\(folder)/deep/lift.txt", "up")
        let p = payload(from: "qa_local", [("\(folder)/deep/lift.txt", false)])
        let failures = await drop(p, into: "qa_local", dir: "/")
        XCTAssertEqual(failures, [])
        XCTAssertEqual(harness.readLocal("lift.txt"), "up")
        try? FileManager.default.removeItem(at: harness.localDir.appendingPathComponent("lift.txt"))
    }

    @MainActor
    func testADropFromAnotherRemoteCopiesAndLeavesTheOriginal() async throws {
        try harness.writeLocal("\(folder)/from/a.txt", "A", in: harness.otherDir)
        let p = payload(from: "qa_other", [("\(folder)/from/a.txt", false)])
        let failures = await drop(p, into: "qa_local", dir: "/\(folder)/into")
        XCTAssertEqual(failures, [])
        XCTAssertEqual(harness.readLocal("\(folder)/into/a.txt"), "A")
        XCTAssertEqual(harness.readLocal("\(folder)/from/a.txt", in: harness.otherDir), "A", "a cross-remote drop copies")
    }

    @MainActor
    func testFailuresAreReportedByNameAndMarkedInTheTransferList() async throws {
        try harness.writeLocal("\(folder)/ok/real.txt", "r", in: harness.otherDir)
        let p = payload(from: "qa_other", [("\(folder)/ok/real.txt", false), ("\(folder)/ok/ghost.txt", false)])
        let failures = await drop(p, into: "qa_local", dir: "/\(folder)/into")
        XCTAssertEqual(failures, ["ghost.txt"])
        XCTAssertEqual(harness.readLocal("\(folder)/into/real.txt"), "r")
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(FileCopyManager.shared.failedOperationsCount(forContext: "qa_local"), 1)
    }

    // MARK: - Folder export (drag out)

    func testSyncCopyDirectoryDownloadsAFolderTree() async throws {
        try harness.writeLocal("\(folder)/export/top.txt", "top")
        try harness.writeLocal("\(folder)/export/inner/leaf.txt", "leaf")
        try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent("\(folder)/export/empty"), withIntermediateDirectories: true)
        let dest = harness.scratchDir.appendingPathComponent("export-\(folder)", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let error = await RemoteFilesView.syncCopyDirectory(remote: "qa_local", remotePath: "\(folder)/export", to: dest, password: "")
        XCTAssertNil(error)
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("top.txt"), encoding: .utf8), "top")
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("inner/leaf.txt"), encoding: .utf8), "leaf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("empty").path), "empty folders are kept")
    }

    func testSyncCopyDirectoryReturnsRcloneTheErrorText() async throws {
        let dest = harness.scratchDir.appendingPathComponent("export-bad-\(folder)", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let error = await RemoteFilesView.syncCopyDirectory(remote: "no_such_remote", remotePath: "x", to: dest, password: "")
        XCTAssertNotNil(error)
        XCTAssertFalse(error?.isEmpty ?? true)
    }

    @MainActor
    func testDownloadDirectoryToTempReturnsTheFolderAndCompletesTheRow() async throws {
        let dirName = "pack-\(folder)"
        try harness.writeLocal("\(folder)/\(dirName)/a.txt", "a")
        let file = RemoteFile(path: "/\(folder)/\(dirName)", name: dirName, size: 1, mimeType: "inode/directory",
                              modTime: "2026-01-01T00:00:00Z", isDir: true)
        let opId = FileCopyManager.shared.addPasteOperation(contextId: "qa_local", sourcePath: file.path, sourceRemote: "qa_local",
                                                            destinationPath: "Drag Export", destinationRemote: nil,
                                                            fileName: dirName, isDirectory: true, totalBytes: 1)
        let url = await RemoteFilesView.downloadDirectoryToTemp(remote: "qa_local", file: file, password: "",
                                                                progress: Progress(totalUnitCount: 100), operationId: opId)
        let folderURL = try XCTUnwrap(url)
        defer { try? FileManager.default.removeItem(at: folderURL) }
        XCTAssertEqual(try String(contentsOf: folderURL.appendingPathComponent("a.txt"), encoding: .utf8), "a")
        XCTAssertEqual(FileCopyManager.shared.operations.first { $0.id == opId }?.status, .completed)
    }

    @MainActor
    func testDownloadDirectoryToTempOfAMissingRemoteFailsTheRow() async {
        let file = RemoteFile(path: "/nope", name: "nope-\(folder)", size: 0, mimeType: "inode/directory",
                              modTime: "2026-01-01T00:00:00Z", isDir: true)
        let opId = FileCopyManager.shared.addPasteOperation(contextId: "x", sourcePath: "nope", sourceRemote: "no_such_remote",
                                                            destinationPath: "Drag Export", destinationRemote: nil,
                                                            fileName: file.name, isDirectory: true, totalBytes: 0)
        let url = await RemoteFilesView.downloadDirectoryToTemp(remote: "no_such_remote", file: file, password: "",
                                                                progress: Progress(totalUnitCount: 100), operationId: opId)
        XCTAssertNil(url)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(FileCopyManager.shared.operations.first { $0.id == opId }?.status, .failed)
    }

    @MainActor
    private func export(_ files: [RemoteFile], remote: String = "qa_local", name: String) async -> (URL?, Error?) {
        await withCheckedContinuation { cont in
            RemoteFilesTransfers.exportMultiple(files: files, remote: remote, folderName: name, rcBaseURL: harness.rcURL,
                                                password: "", totalSize: files.reduce(0) { $0 + $1.size }) {
                cont.resume(returning: ($0, $1))
            }
        }
    }

    private func row(_ path: String, dir: Bool = false) -> RemoteFile {
        RemoteFile(path: path, name: (path as NSString).lastPathComponent, size: 4, mimeType: "",
                   modTime: "2026-01-01T00:00:00Z", isDir: dir)
    }

    @MainActor
    func testExportingSeveralRowsBuildsOneFolderWithTheFoldersContents() async throws {
        try harness.writeLocal("\(folder)/exp/sub/nested.txt", "nested")
        try harness.writeLocal("\(folder)/exp/sub/deep/leaf.txt", "leaf")
        try harness.writeLocal("\(folder)/exp/single.txt", "single")
        let (url, error) = await export([row("\(folder)/exp/sub", dir: true), row("\(folder)/exp/single.txt")],
                                        name: "qa_local - exp-\(folder)")
        let out = try XCTUnwrap(url, "export failed: \(String(describing: error))")
        defer { try? FileManager.default.removeItem(at: out) }
        XCTAssertTrue(out.lastPathComponent.hasPrefix("qa_local - exp-\(folder)-"), out.lastPathComponent)
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("sub/nested.txt"), encoding: .utf8), "nested")
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("sub/deep/leaf.txt"), encoding: .utf8), "leaf")
        for _ in 0..<5 { await Task.yield() }
        XCTAssertFalse(FileCopyManager.shared.operations.contains { $0.status == .failed })
    }

    @MainActor
    func testExportingOnlyUnreachableRowsReportsTheFailure() async {
        let (url, error) = await export([row("nope/folder", dir: true)], remote: "no_such_remote", name: "qa-fail-\(folder)")
        XCTAssertNil(url)
        XCTAssertNotNil(error)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(FileCopyManager.shared.operations.contains { $0.status == .failed })
    }

    @MainActor
    func testDraggingAFolderOutExportsItThroughTheDeferredProvider() async throws {
        let dirName = "dragout-\(folder)"
        try harness.writeLocal("\(folder)/\(dirName)/doc.txt", "dragged")
        let file = RemoteFile(path: "/\(folder)/\(dirName)", name: dirName, size: 7, mimeType: "inode/directory",
                              modTime: "2026-01-01T00:00:00Z", isDir: true)
        let exported: (URL?, Bool, Error?) = await withCheckedContinuation { cont in
            _ = RemoteFilesView.deferredFileDownload(remote: "qa_local", file: file, rcBaseURL: harness.rcURL,
                                                     password: "") { cont.resume(returning: ($0, $1, $2)) }
        }
        let url = try XCTUnwrap(exported.0, "export failed: \(String(describing: exported.2))")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertFalse(exported.1, "a copy, not a move")
        XCTAssertEqual(try String(contentsOf: url.appendingPathComponent("doc.txt"), encoding: .utf8), "dragged")
    }

    @MainActor
    func testDraggingAFolderOutFromAnUnknownRemoteReportsTheFailure() async {
        let file = RemoteFile(path: "/x", name: "x-\(folder)", size: 0, mimeType: "inode/directory",
                              modTime: "2026-01-01T00:00:00Z", isDir: true)
        let exported: (URL?, Bool, Error?) = await withCheckedContinuation { cont in
            _ = RemoteFilesView.deferredFileDownload(remote: "no_such_remote", file: file, rcBaseURL: harness.rcURL,
                                                     password: "") { cont.resume(returning: ($0, $1, $2)) }
        }
        XCTAssertNil(exported.0)
        XCTAssertEqual((exported.2 as NSError?)?.domain, "DragDrop")
    }
}
