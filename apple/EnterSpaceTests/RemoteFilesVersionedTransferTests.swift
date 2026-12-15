//
//  RemoteFilesVersionedTransferTests.swift
//  EnterSpaceTests
//
//  The versioned variants of RemoteFiles' write operations: with versioning on
//  for the destination remote, an overwrite keeps the replaced file under
//  `<top folder>/<backup dir>/<timestamp>/…`. Directory moves and copies, the
//  string-path copy and the RC upload each build that backup directory their
//  own way, so each gets its own check, with the default pattern and with a
//  custom one. Hermetic temp remotes; versioning config in throwaway stores.
//

import XCTest
@testable import EnterSpace

final class RemoteFilesVersionedTransferTests: HermeticRCTestCase {

    private var folder = ""
    private var stores: TestSharedStores!

    override func setUp() async throws {
        try await super.setUp()
        folder = harness.uniqueFolder("ver")
        stores = TestSharedStores()
        RemoteFiles.nativeTransportOverride = false
    }

    override func tearDown() async throws {
        RemoteFiles.nativeTransportOverride = nil
        stores?.uninstall()
        try await super.tearDown()
    }

    private func call(_ body: (@escaping (Error?) -> Void) -> Void) async -> Error? {
        await withCheckedContinuation { cont in body { cont.resume(returning: $0) } }
    }

    private func enable(_ remote: String, pattern: String? = nil) {
        var config = RemoteVersioningConfig(remoteName: remote, enabled: true)
        if let pattern { config.backupDirPattern = pattern }
        SharedData.setVersioningConfig(config)
    }

    /// Every path under `base` (relative), for finding the timestamped backup.
    private func tree(_ base: URL) -> [String] {
        (try? FileManager.default.subpathsOfDirectory(atPath: base.path)) ?? []
    }

    private func backups(in base: URL, ending suffix: String) -> [String] {
        tree(base).filter { $0.contains("-versioning/") && $0.hasSuffix(suffix) }
    }

    // MARK: - rename (move)

    func testMovingADirectoryOverAnExistingOneKeepsTheReplacedFiles() async throws {
        enable("qa_local")
        try harness.writeLocal("\(folder)/new/f.txt", "brand new contents")
        try harness.writeLocal("\(folder)/dst/f.txt", "old")
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "\(folder)/new",
                               dstRemote: "qa_local", dstPath: "\(folder)/dst", completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/dst/f.txt"), "brand new contents")
        let kept = backups(in: harness.localDir.appendingPathComponent(folder), ending: "f.txt")
        XCTAssertFalse(kept.isEmpty, "the replaced file is kept: \(tree(harness.localDir.appendingPathComponent(folder)))")
        XCTAssertEqual(kept.first.flatMap { harness.readLocal("\(folder)/\($0)") }, "old")
    }

    func testMovingAFileUsesTheConfiguredBackupDirectoryPattern() async throws {
        enable("qa_local", pattern: "_history-<folder>")
        try harness.writeLocal("\(folder)/in.txt", "fresh and much longer")
        try harness.writeLocal("\(folder)/out.txt", "stale")
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "\(folder)/in.txt",
                               dstRemote: "qa_local", dstPath: "\(folder)/out.txt", completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/out.txt"), "fresh and much longer")
        let kept = tree(harness.localDir.appendingPathComponent(folder)).filter { $0.hasPrefix("_history-\(folder)/") && $0.hasSuffix("out.txt") }
        XCTAssertFalse(kept.isEmpty, "custom pattern is honoured: \(tree(harness.localDir))")
    }

    // MARK: - copy

    func testCopyingADirectoryOverAnExistingOneKeepsTheReplacedFiles() async throws {
        enable("qa_other")
        try harness.writeLocal("\(folder)/tree/a.txt", "new a, longer")
        try harness.writeLocal("\(folder)/tree/a.txt", "old a", in: harness.otherDir)
        let error = await call {
            RemoteFiles.copy(srcRemote: "qa_local", srcPath: URL(fileURLWithPath: "/\(folder)/tree"),
                             dstRemote: "qa_other", dstPath: URL(fileURLWithPath: "/\(folder)/tree"), completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/tree/a.txt", in: harness.otherDir), "new a, longer")
        XCTAssertFalse(backups(in: harness.otherDir, ending: "a.txt").isEmpty, "\(tree(harness.otherDir))")
    }

    func testCopyingWithStringPathsKeepsTheReplacedFileAndFolder() async throws {
        enable("qa_other")
        try harness.writeLocal("\(folder)/one.txt", "new one, longer")
        try harness.writeLocal("\(folder)/one.txt", "old one", in: harness.otherDir)
        let fileError = await call {
            RemoteFiles.copyWithStringPaths(srcRemote: "qa_local", srcPath: "\(folder)/one.txt",
                                            dstRemote: "qa_other", dstPath: "\(folder)/one.txt", completion: $0)
        }
        XCTAssertNil(fileError)
        XCTAssertEqual(harness.readLocal("\(folder)/one.txt", in: harness.otherDir), "new one, longer")
        XCTAssertFalse(backups(in: harness.otherDir, ending: "one.txt").isEmpty)

        try harness.writeLocal("\(folder)/d/x.txt", "new x, longer")
        try harness.writeLocal("\(folder)/d/x.txt", "old x", in: harness.otherDir)
        let dirError = await call {
            RemoteFiles.copyWithStringPaths(srcRemote: "qa_local", srcPath: "\(folder)/d",
                                            dstRemote: "qa_other", dstPath: "\(folder)/d", completion: $0)
        }
        XCTAssertNil(dirError)
        XCTAssertEqual(harness.readLocal("\(folder)/d/x.txt", in: harness.otherDir), "new x, longer")
        XCTAssertFalse(backups(in: harness.otherDir, ending: "x.txt").isEmpty)
    }

    // MARK: - upload

    func testUploadingOverAnExistingFileKeepsTheOldVersion() async throws {
        enable("qa_local")
        try harness.writeLocal("\(folder)/doc.txt", "v1")
        let source = try harness.writeLocal("up-\(folder).txt", "v2 is longer", in: harness.scratchDir)
        let error = await call {
            RemoteFiles.upload(remote: "qa_local", path: "/\(folder)/doc.txt", source: source,
                               progress: Progress(totalUnitCount: 2), preserveSource: true, completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/doc.txt"), "v2 is longer")
        let kept = backups(in: harness.localDir.appendingPathComponent(folder), ending: "doc.txt")
        XCTAssertFalse(kept.isEmpty, "\(tree(harness.localDir.appendingPathComponent(folder)))")
        XCTAssertEqual(kept.first.flatMap { harness.readLocal("\(folder)/\($0)") }, "v1")
    }

    func testUploadingFromInsideTheTempDirectoryStagesAndConsumesTheFile() async throws {
        // A source already inside the writable temp directory is used in
        // place; without `preserveSource` it is removed once uploaded.
        let tmp = try XCTUnwrap(getWritableTempDirectory())
        let staged = tmp.appendingPathComponent("staged-\(folder).txt")
        try Data("staged bytes".utf8).write(to: staged)
        defer { try? FileManager.default.removeItem(at: staged) }
        let progress = Progress(totalUnitCount: 12)
        let error = await call {
            RemoteFiles.upload(remote: "qa_local", path: "/\(folder)/sub/staged-\(folder).txt", source: staged,
                               progress: progress, completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/sub/staged-\(folder).txt"), "staged bytes")
        XCTAssertEqual(progress.localizedDescription, "Upload complete")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path), "the consumed import is cleaned up")
    }

    func testUploadingACopyOutsideTheTempDirectoryLeavesTheOriginal() async throws {
        let source = try harness.writeLocal("keep-\(folder).txt", "original", in: harness.scratchDir)
        let error = await call {
            RemoteFiles.upload(remote: "qa_local", path: "\(folder)/keep.txt", source: source,
                               progress: Progress(totalUnitCount: 8), completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/keep.txt"), "original")
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "original")
    }

    func testUploadToAnUnknownRemoteReportsCannotSynchronize() async throws {
        let source = try harness.writeLocal("nowhere-\(folder).txt", "x", in: harness.scratchDir)
        let error = await call {
            RemoteFiles.upload(remote: "no_such_remote", path: "/\(folder)/x.txt", source: source,
                               progress: Progress(totalUnitCount: 1), preserveSource: true, completion: $0)
        }
        XCTAssertNotNil(error)
    }
}
