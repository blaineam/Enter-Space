//
//  RemoteFilesNativeLaneTests.swift
//  EnterSpaceTests
//
//  RemoteFiles' native lane — the File Provider extension's in-process Go
//  calls — for the transfer paths that write scratch and progress files:
//  whole-folder listing through a temp JSONL file, streaming enumeration,
//  upload and download with their progress files, and the read + write +
//  delete cross-remote move.
//
//  iOS simulator only. Those paths write into the process temp directory and
//  the App Group container; in the simulator that is a disposable container,
//  while on the Mac the test host shares the owner's real app container, so
//  the macOS suite leaves them alone. No RC server is involved: the Go
//  library reads the harness's temp config.
//

#if os(iOS)
import XCTest
import FileProvider
@testable import EnterSpace

final class RemoteFilesNativeLaneTests: HermeticRCTestCase {

    override var nativeLaneTestNameMarker: String? { "test" }

    private var folder = ""
    private var stores: TestSharedStores!

    override func setUp() async throws {
        try await super.setUp()
        folder = harness.uniqueFolder("lane")
        stores = TestSharedStores()
        RemoteFiles.nativeTransportOverride = true
    }

    override func tearDown() async throws {
        RemoteFiles.nativeTransportOverride = nil
        stores?.uninstall()
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func call(_ body: (@escaping (Error?) -> Void) -> Void) async -> Error? {
        await withCheckedContinuation { cont in body { cont.resume(returning: $0) } }
    }

    private func load(_ remote: String, _ path: String?) async -> (Error?, [RemoteFile]) {
        await withCheckedContinuation { cont in
            RemoteFiles.load(remote: remote, path: path.map { URL(fileURLWithPath: $0) }) { cont.resume(returning: ($0, $1)) }
        }
    }

    private func code(_ error: Error?) -> NSFileProviderError.Code? { (error as? NSFileProviderError)?.code }

    /// Native upload and download keep their progress files in the App Group
    /// container; without one they report failure up front.
    private var hasGroupContainer: Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) != nil
    }

    private func requireGroupContainer() throws {
        try XCTSkipUnless(hasGroupContainer, "this simulator build has no App Group container")
    }

    // MARK: - Listing

    func testWholeFolderListingGoesThroughTheTempFileAndIsCleanedUp() async throws {
        try harness.writeLocal("\(folder)/a.txt", "aa")
        try harness.writeLocal("\(folder)/sub/b.txt", "b")
        let (error, files) = await load("qa_local", "/\(folder)")
        XCTAssertNil(error)
        XCTAssertEqual(files.map(\.name).sorted(), ["a.txt", "sub"])
        XCTAssertEqual(files.first { $0.name == "a.txt" }?.path, "\(folder)/a.txt")
        XCTAssertEqual(files.first { $0.name == "a.txt" }?.size, 2)
        XCTAssertEqual(files.first { $0.name == "sub" }?.isDir, true)
    }

    func testListingTheRemoteRootUsesTheBareRemoteName() async throws {
        try harness.writeLocal("\(folder)/marker.txt", "m")
        let (error, files) = await load("qa_local", nil)
        XCTAssertNil(error)
        XCTAssertTrue(files.contains { $0.name == folder })
    }

    func testListingAMissingFolderIsNoSuchItem() async {
        let (error, files) = await load("qa_local", "/\(folder)/nope")
        XCTAssertEqual(code(error), .noSuchItem)
        XCTAssertTrue(files.isEmpty)
    }

    func testStreamingEnumerationDeliversBatchesThenTheEndMarker() async throws {
        for i in 0..<5 { try harness.writeLocal("\(folder)/s\(i).txt", "x") }
        let collected: [(Error?, [RemoteFile])] = await withCheckedContinuation { cont in
            nonisolated(unsafe) var seen: [(Error?, [RemoteFile])] = []
            RemoteFiles.loadStreaming(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)")) { error, files in
                seen.append((error, files))
                if files.isEmpty || error != nil { cont.resume(returning: seen) }
            }
        }
        XCTAssertNil(collected.last?.0)
        XCTAssertTrue(collected.last?.1.isEmpty ?? false, "the end marker is an empty batch")
        XCTAssertEqual(collected.dropLast().flatMap { $0.1 }.map(\.name).sorted(), (0..<5).map { "s\($0).txt" })
    }

    func testStreamingAMissingFolderReportsNoSuchItem() async {
        let first: (Error?, [RemoteFile]) = await withCheckedContinuation { cont in
            nonisolated(unsafe) var done = false
            RemoteFiles.loadStreaming(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)/gone")) { error, files in
                guard !done else { return }
                done = true
                cont.resume(returning: (error, files))
            }
        }
        XCTAssertEqual(code(first.0), .noSuchItem)
    }

    // MARK: - Upload

    func testUploadStreamsTheFileAndReportsCompletion() async throws {
        try requireGroupContainer()
        let source = try harness.writeLocal("up-\(folder).bin", "native upload bytes", in: harness.scratchDir)
        let progress = Progress(totalUnitCount: 1)
        let error = await call {
            RemoteFiles.upload(remote: "qa_local", path: "/\(folder)/up.bin", source: source,
                               progress: progress, preserveSource: true, completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/up.bin"), "native upload bytes")
        XCTAssertEqual(progress.localizedDescription, "Upload complete")
        XCTAssertEqual(progress.totalUnitCount, 19, "total follows the source size")
        XCTAssertEqual(progress.completedUnitCount, progress.totalUnitCount)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testUploadOverAnExistingFileKeepsTheOldVersion() async throws {
        try requireGroupContainer()
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "qa_local", enabled: true))
        try harness.writeLocal("\(folder)/doc.txt", "v1")
        let source = try harness.writeLocal("doc-\(folder).txt", "v2 is longer", in: harness.scratchDir)
        let error = await call {
            RemoteFiles.upload(remote: "qa_local", path: "\(folder)/doc.txt", source: source,
                               progress: Progress(totalUnitCount: 1), preserveSource: true, completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/doc.txt"), "v2 is longer")
        let tree = (try? FileManager.default.subpathsOfDirectory(atPath: harness.localDir.appendingPathComponent(folder).path)) ?? []
        XCTAssertTrue(tree.contains { $0.contains("-versioning/") && $0.hasSuffix("doc.txt") }, "\(tree)")
    }

    func testUploadConsumesAnImportFromTheTempDirectory() async throws {
        try requireGroupContainer()
        let tmp = try XCTUnwrap(getWritableTempDirectory())
        let staged = tmp.appendingPathComponent("lane-staged-\(folder).txt")
        try Data("staged".utf8).write(to: staged)
        defer { try? FileManager.default.removeItem(at: staged) }
        let error = await call {
            RemoteFiles.upload(remote: "qa_local", path: "/\(folder)/staged.txt", source: staged,
                               progress: Progress(totalUnitCount: 1), completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/staged.txt"), "staged")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }

    func testUploadOfAMissingFileReportsCannotSynchronize() async throws {
        try requireGroupContainer()
        let error = await call {
            RemoteFiles.upload(remote: "qa_local", path: "/\(folder)/x.bin",
                               source: harness.scratchDir.appendingPathComponent("absent-\(folder)"),
                               progress: Progress(totalUnitCount: 1), preserveSource: true, completion: $0)
        }
        XCTAssertEqual(code(error), .cannotSynchronize)
        XCTAssertFalse(harness.localExists("\(folder)/x.bin"))
    }

    // MARK: - Download

    func testDownloadStreamsTheFileAndMovesItIntoPlace() async throws {
        try requireGroupContainer()
        try harness.writeLocal("\(folder)/dl.txt", "native download")
        let dest = harness.scratchDir.appendingPathComponent("dl-\(folder).txt")
        try Data("older".utf8).write(to: dest)
        let progress = Progress(totalUnitCount: 1)
        let error = await call {
            RemoteFiles.download(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)/dl.txt"),
                                 destination: dest, progress: progress, completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "native download")
        XCTAssertEqual(progress.localizedDescription, "Download complete")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.appendingPathExtension("tmp").path))
    }

    func testDownloadOfAMissingFileIsRetriedThenReportedAsUnreachable() async throws {
        try requireGroupContainer()
        let dest = harness.scratchDir.appendingPathComponent("dl-missing-\(folder).txt")
        let error = await call {
            RemoteFiles.download(remote: "qa_local", path: URL(fileURLWithPath: "/\(folder)/none.txt"),
                                 destination: dest, progress: Progress(totalUnitCount: 1), completion: $0)
        }
        XCTAssertEqual((error as NSError?)?.domain, NSFileProviderErrorDomain)
        XCTAssertEqual((error as NSError?)?.code, NSFileProviderError.Code.serverUnreachable.rawValue,
                       "a missing file is not an auth failure — that verdict would pause the whole domain")
        XCTAssertNotNil((error as NSError?)?.userInfo[NSUnderlyingErrorKey])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dest.path))
    }

    // MARK: - Cross-remote move

    func testCrossRemoteFileMoveCopiesThenDeletesTheSource() async throws {
        try harness.writeLocal("\(folder)/travel.txt", "on the move")
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "\(folder)/travel.txt",
                               dstRemote: "qa_other", dstPath: "\(folder)/arrived.txt", completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/arrived.txt", in: harness.otherDir), "on the move")
        XCTAssertFalse(harness.localExists("\(folder)/travel.txt"))
    }

    func testCrossRemoteFileMoveWithVersioningOnBothEnds() async throws {
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "qa_local", enabled: true))
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "qa_other", enabled: true))
        try harness.writeLocal("\(folder)/t.txt", "new and longer")
        try harness.writeLocal("\(folder)/t.txt", "old", in: harness.otherDir)
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "\(folder)/t.txt",
                               dstRemote: "qa_other", dstPath: "\(folder)/t.txt", completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/t.txt", in: harness.otherDir), "new and longer")
        let kept = (try? FileManager.default.subpathsOfDirectory(atPath: harness.otherDir.path)) ?? []
        XCTAssertTrue(kept.contains { $0.contains("-versioning/") && $0.hasSuffix("t.txt") }, "\(kept)")
        XCTAssertFalse(harness.localExists("\(folder)/t.txt"), "the source is gone after the move")
    }

    func testCrossRemoteMoveOfAMissingSourceIsUnreachable() async {
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "\(folder)/missing.txt",
                               dstRemote: "qa_other", dstPath: "\(folder)/m.txt", completion: $0)
        }
        XCTAssertNotNil(error)
    }

    // MARK: - Same-remote directory move and versioned folder rename

    func testSameRemoteDirectoryMoveWithVersioning() async throws {
        SharedData.setVersioningConfig(RemoteVersioningConfig(remoteName: "qa_local", enabled: true))
        try harness.writeLocal("\(folder)/fromdir/f.txt", "folder content")
        let error = await call {
            RemoteFiles.rename(srcRemote: "qa_local", srcPath: "\(folder)/fromdir",
                               dstRemote: "qa_local", dstPath: "\(folder)/todir", completion: $0)
        }
        XCTAssertNil(error)
        XCTAssertEqual(harness.readLocal("\(folder)/todir/f.txt"), "folder content")
        XCTAssertFalse(harness.localExists("\(folder)/fromdir"))
    }
}
#endif
