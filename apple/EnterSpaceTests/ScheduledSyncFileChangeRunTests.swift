//
//  ScheduledSyncFileChangeRunTests.swift
//  EnterSpaceTests
//
//  The file-change path (executeSyncForChangedPaths): what the FSEvents watcher
//  hands the manager after its debounce, turned into rclone RC calls. Driven
//  through the manager's own `runChangedPathsForTesting` hook against a
//  scripted loopback RC server, with real temp files for the changed paths.
//
//  What this pins: the `--files-from` batch (relative paths, the watched root
//  as the source Fs, the sync's group), pruning by the sync's own filters and
//  the built-in excludes, paths outside the watched folder, the per-file
//  fallback when a batch is refused, deletions mirrored only by mirror syncs,
//  and how macOS refusals / vanished files / real failures are counted.
//

import XCTest
@testable import EnterSpace

@MainActor
final class ScheduledSyncFileChangeRunTests: SyncEngineRunCase {

    override class var wantsHermetic: Bool { false }

    private var watched: URL!
    /// Contents of every `--files-from` list at the moment its sync/copy arrived
    /// (the manager deletes the list file right after the call).
    private let lists = ListRecorder()

    final class ListRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [[String]] = []
        func add(_ lines: [String]) { lock.lock(); all.append(lines); lock.unlock() }
        var value: [[String]] { lock.lock(); defer { lock.unlock() }; return all }
    }

    override func setUp() async throws {
        try await super.setUp()
        watched = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-fc-watch-\(UUID().uuidString.prefix(8))", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        let recorder = lists
        stub.on("operations/list", json: ["list": [Any]()])
        stub.on("sync/copy") { request, _ in
            if let filter = request.body["_filter"] as? [String: Any],
               let files = filter["FilesFrom"] as? [String], let first = files.first,
               let text = try? String(contentsOfFile: first, encoding: .utf8) {
                recorder.add(text.split(separator: "\n").map(String.init))
            }
            return .init()
        }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: watched)
        try await super.tearDown()
    }

    private func file(_ rel: String, _ text: String = "data") throws -> String {
        let url = watched.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url.path
    }

    private func watchedSync(_ type: ScheduledSync.SyncType = .copy,
                             configure: (inout ScheduledSync) -> Void = { _ in }) -> ScheduledSync {
        makeSync(type) {
            $0.sourceRemote = nil
            $0.sourcePath = watched.path
            $0.destinationRemote = "nas"
            $0.destinationPath = "backup/docs"
            $0.triggers = [.fileChange]
            configure(&$0)
        }
    }

    @discardableResult
    private func runBatch(_ sync: ScheduledSync, _ paths: [String]) async throws -> SyncExecution {
        let seen = executionIDs(of: sync)
        await manager.runChangedPathsForTesting(sync, changedPaths: paths, watchedLocalPath: watched.path)
        return try XCTUnwrap(lastExecution(of: sync, excluding: seen), "no execution was recorded")
    }

    // MARK: - Batched copy

    func testChangedFilesGoOutInOneFilesFromBatch() async throws {
        let a = try file("a.txt"), b = try file("nested/b.txt"), c = try file("nested/deep/c.txt")
        let sync = watchedSync()

        let execution = try await runBatch(sync, [a, b, c])

        XCTAssertEqual(stub.callCount("sync/copy"), 1)
        XCTAssertEqual(stub.callCount("operations/copyfile"), 0)
        XCTAssertEqual(lists.value.first.map(Set.init), ["a.txt", "nested/b.txt", "nested/deep/c.txt"])
        let body = try XCTUnwrap(stub.requests(to: "sync/copy").first?.body)
        XCTAssertEqual(body["srcFs"] as? String, watched.path + "/")
        XCTAssertEqual(body["dstFs"] as? String, "nas:backup/docs")
        XCTAssertEqual(body["_group"] as? String, sync.name)
        XCTAssertEqual(execution.status, .completed)
        XCTAssertEqual(execution.filesTransferred, 3)
        XCTAssertEqual(execution.triggeredBy, .fileChange)
        XCTAssertEqual(execution.errors, 0)
        XCTAssertFalse(manager.isScheduledSyncInFlight(sync.id), "the in-flight gate is released")
        XCTAssertFalse(manager.activeExecutions.contains { $0.syncId == sync.id })
    }

    func testWatchedRootWithTrailingSlashAndEmptyDestinationPath() async throws {
        let a = try file("a.txt")
        let sync = watchedSync { $0.destinationPath = "" }
        await manager.runChangedPathsForTesting(sync, changedPaths: [a], watchedLocalPath: watched.path + "/")
        let body = try XCTUnwrap(stub.requests(to: "sync/copy").first?.body)
        XCTAssertEqual(body["dstFs"] as? String, "nas:")
        XCTAssertEqual(body["srcFs"] as? String, watched.path + "/")
    }

    func testPathsOutsideTheWatchedFolderAndTheFolderItselfAreIgnored() async throws {
        let inside = try file("keep.txt")
        let execution = try await runBatch(watchedSync(), [inside, "/elsewhere/other.txt", watched.path + "/"])
        XCTAssertEqual(lists.value.first, ["keep.txt"])
        XCTAssertEqual(execution.filesTransferred, 1)
    }

    func testSyncFiltersAndBuiltInExcludesPruneTheBatch() async throws {
        let keep = try file("keep.txt")
        let tmp = try file("scratch.tmp")
        let ds = try file(".DS_Store")
        let sync = watchedSync {
            $0.filters = [SyncFilter(type: .exclude, pattern: "*.tmp")]
            $0.applyDefaultExcludes = true
        }
        _ = try await runBatch(sync, [keep, tmp, ds])
        let sent = Set(lists.value.first ?? [])
        XCTAssertTrue(sent.contains("keep.txt"))
        XCTAssertFalse(sent.contains("scratch.tmp"), "the sync's own exclude applies to watcher batches")
        XCTAssertFalse(sent.contains(".DS_Store"), "built-in excludes apply to watcher batches")
    }

    func testABatchOfNothingButExcludedFilesMakesNoRCCall() async throws {
        let tmp = try file("scratch.tmp")
        let sync = watchedSync { $0.filters = [SyncFilter(type: .exclude, pattern: "*.tmp")] }
        let execution = try await runBatch(sync, [tmp])
        XCTAssertEqual(stub.callCount("sync/copy"), 0)
        XCTAssertEqual(execution.filesTransferred, 0)
        XCTAssertEqual(execution.status, .completed)
    }

    func testLargeChangeSetIsSplitIntoBoundedBatches() async throws {
        var paths: [String] = []
        for i in 0..<520 { paths.append(try file("bulk/f\(i).txt", "x")) }
        let execution = try await runBatch(watchedSync(), paths)
        XCTAssertEqual(stub.callCount("sync/copy"), 2, "500 files per sync/copy job")
        XCTAssertEqual(lists.value.map(\.count).sorted(), [20, 500])
        XCTAssertEqual(execution.filesTransferred, 520)
    }

    // MARK: - Fallback to per-file copies

    func testRefusedBatchFallsBackToOneCopyfilePerFile() async throws {
        stub.on("sync/copy", json: ["error": "boom", "status": 500], status: 500)
        let a = try file("a.txt"), b = try file("sub/b.txt")
        let execution = try await runBatch(watchedSync(), [a, b])
        XCTAssertEqual(stub.callCount("sync/copy"), 1)
        let copies = stub.requests(to: "operations/copyfile")
        XCTAssertEqual(copies.count, 2)
        let byName = Dictionary(uniqueKeysWithValues: copies.map { ($0.body["srcRemote"] as! String, $0.body) })
        XCTAssertEqual(byName["a.txt"]?["dstFs"] as? String, "nas:backup/docs")
        XCTAssertEqual(byName["b.txt"]?["dstFs"] as? String, "nas:backup/docs/sub", "the subfolder is kept at the destination")
        XCTAssertEqual(byName["b.txt"]?["srcFs"] as? String, watched.appendingPathComponent("sub").path)
        XCTAssertEqual(execution.filesTransferred, 2)
        XCTAssertEqual(execution.status, .completed)
    }

    func testPerFileFailuresAreClassifiedRefusalsAndVanishedFilesAreNotErrors() async throws {
        stub.on("sync/copy", json: ["error": "boom"], status: 500)
        let denied = try file("denied.txt"), gone = try file("gone.txt"), bad = try file("bad.txt")
        stub.on("operations/copyfile") { request, _ in
            switch request.body["srcRemote"] as? String {
            case "denied.txt": return .init(["error": "open: operation not permitted"], status: 500)
            case "gone.txt": return .init(["error": "object not found"], status: 500)
            default: return .init(["error": "connection reset by peer"], status: 500)
            }
        }
        let sync = watchedSync()
        let execution = try await runBatch(sync, [denied, gone, bad])
        XCTAssertEqual(execution.errors, 1, "only the connection reset is a real failure")
        XCTAssertEqual(execution.status, .failed)
        XCTAssertEqual(execution.filesTransferred, 0)
    }

    func testFilterRefusalFromRcloneIsNotAnError() async throws {
        stub.on("sync/copy", json: ["error": "boom"], status: 500)
        let f = try file("filtered.txt")
        stub.on("operations/copyfile", json: ["error": "file didn't match file filter"], status: 500)
        let execution = try await runBatch(watchedSync(), [f])
        XCTAssertEqual(execution.errors, 0)
        XCTAssertEqual(execution.status, .completed)
    }

    func testDeletedFilesAreMirroredOnlyByAMirrorSync() async throws {
        let ghost = watched.appendingPathComponent("removed/old.txt").path   // never created: it vanished
        let mirror = watchedSync(.sync)
        _ = try await runBatch(mirror, [ghost])
        let deletes = stub.requests(to: "operations/deletefile")
        XCTAssertEqual(deletes.count, 1)
        XCTAssertEqual(deletes.first?.body["remote"] as? String, "old.txt")
        XCTAssertEqual(deletes.first?.body["fs"] as? String, "nas:backup/docs/removed")

        let before = stub.callCount("operations/deletefile")
        manager.scheduledSyncs.removeAll { $0.id == mirror.id }
        _ = try await runBatch(watchedSync(.copy), [ghost])
        XCTAssertEqual(stub.callCount("operations/deletefile"), before, "copy never deletes at the destination")
    }

    func testAFailedDeleteIsNotCountedAsAnError() async throws {
        stub.on("operations/deletefile", json: ["error": "directory not found"], status: 500)
        let ghost = watched.appendingPathComponent("old.txt").path
        let execution = try await runBatch(watchedSync(.sync), [ghost])
        XCTAssertEqual(execution.errors, 0)
        XCTAssertEqual(execution.status, .completed)
    }

    func testWatcherCopiesCarryTheSyncsConcurrencyAndChecksumSettings() async throws {
        let f = try file("a.txt")
        let sync = watchedSync { $0.ignoreChecksum = true }
        _ = try await runBatch(sync, [f])
        let config = stub.requests(to: "sync/copy").first?.body["_config"] as? [String: Any]
        XCTAssertEqual(config?["IgnoreChecksum"] as? Bool, true)
    }

    // MARK: - Routing

    func testSyncTypesWithoutAWatcherPathFallBackToAFullRun() async throws {
        // A move sync (and any remote-source sync) cannot be driven file by file:
        // the change list is dropped and the whole sync runs instead.
        stub.on("sync/move", json: ["jobid": 3])
        stub.on("job/status", json: ["finished": true, "success": true, "error": "", "id": 3])
        let sync = watchedSync(.move)
        _ = try await runBatch(sync, [try file("a.txt")])
        XCTAssertEqual(stub.callCount("sync/copy"), 0)
        XCTAssertEqual(lastExecution(of: sync)?.triggeredBy, .fileChange)
    }

    // MARK: - Version history

    private func versioned(_ type: ScheduledSync.SyncType = .sync,
                           configure: (inout ScheduledSync) -> Void = { _ in }) -> ScheduledSync {
        watchedSync(type) {
            $0.backupDirEnabled = true
            $0.backupDirPath = ".previous-versions"
            $0.backupDirUseDateSuffix = true
            $0.backupDirDateFormat = "yyyy-MM-dd_HH-mm-ss"
            configure(&$0)
        }
    }

    private func backupDirs(_ endpoint: String) -> [String?] {
        stub.requests(to: endpoint).map { ($0.body["_config"] as? [String: Any])?["BackupDir"] as? String }
    }

    func testCopiedFilesSaveTheOldCopyInTheHoursFolder() async throws {
        let a = try file("nested/a.txt")
        try await runBatch(versioned(), [a])

        let dir = try XCTUnwrap(backupDirs("sync/copy").first ?? nil)
        XCTAssertTrue(dir.hasPrefix("nas:.previous-versions/"), dir)
        XCTAssertTrue(dir.hasSuffix("-00-00"), "one folder per hour, got \(dir)")
    }

    func testADeletedFileIsMovedIntoVersionHistoryNotDeleted() async throws {
        let gone = watched.appendingPathComponent("nested/gone.txt").path
        try await runBatch(versioned(), [gone])

        XCTAssertTrue(stub.requests(to: "operations/deletefile").isEmpty)
        let move = try XCTUnwrap(stub.requests(to: "operations/movefile").first)
        XCTAssertEqual(move.body["srcFs"] as? String, "nas:backup/docs/nested")
        XCTAssertEqual(move.body["srcRemote"] as? String, "gone.txt")
        XCTAssertTrue((move.body["dstFs"] as? String)?.hasSuffix("-00-00/nested") == true)
    }

    // MARK: - Where versions go

    private func plan(format: String = "yyyy-MM-dd_HH-mm-ss") throws -> FileChangeVersioning {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let started = try XCTUnwrap(calendar.date(from: DateComponents(
            year: 2026, month: 3, day: 4, hour: 17, minute: 40, second: 9)))
        return try XCTUnwrap(FileChangeVersioning(
            sync: versioned { $0.backupDirDateFormat = format },
            runStartedAt: started, calendar: calendar))
    }

    func testAFileAlreadySavedThisHourIsNotSavedOverItsFirstCopy() throws {
        let p = try plan()
        XCTAssertEqual(p.hourFs, "nas:.previous-versions/2026-03-04_17-00-00")
        let parts = p.copyPlan(["new", "seen"], held: ["seen"], path: { $0 })
        XCTAssertEqual(parts.map(\.backupDir), [p.hourFs, nil])
        XCTAssertEqual(parts.map(\.files), [["new"], ["seen"]])
    }

    func testADeletionNeverOverwritesTheHoursCopy() throws {
        let p = try plan()
        XCTAssertEqual(p.deletionDir(for: "new", held: ["seen"]), p.hourFs)
        XCTAssertEqual(p.deletionDir(for: "seen", held: ["seen"]), "nas:.previous-versions/2026-03-04_17-40-09")
        XCTAssertEqual(p.deletionDir(for: "new", held: nil), p.runFs, "an unreadable folder is never written over")
    }

    func testADayOnlyDateFormatStillGetsARunFolderOfItsOwn() throws {
        let p = try plan(format: "yyyy-MM-dd")
        XCTAssertEqual(p.hourFs, "nas:.previous-versions/2026-03-04")
        XCTAssertNotEqual(p.runFs, p.hourFs)
    }

    func testAMinuteDateFormatStillSeparatesRunsWithinAMinute() throws {
        let p = try plan(format: "yyyy-MM-dd_HH-mm")
        XCTAssertEqual(p.runFs, "nas:.previous-versions/2026-03-04_17-40-09")
    }

    // MARK: - Run records

    /// "No folder" in a record reads as "version history was off", and an
    /// uncounted deletion leaves the file looking live.
    func testARunRecordNamesItsFolderWhenNothingWasSavedAndCountsDeletions() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-fc-catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let catalog = try BackupCatalog(at: dir.appendingPathComponent("catalog.sqlite"),
                                        kekSource: .rotatingPassword { "file-change-run-test-password" })
        BackupRunRecorder.catalogOverrideForTesting = catalog
        defer {
            BackupRunRecorder.catalogOverrideForTesting = nil
            try? FileManager.default.removeItem(at: dir)
        }
        let sync = versioned()

        try await runBatch(sync, [watched.appendingPathComponent("gone.txt").path])

        let run = try XCTUnwrap(catalog.latestRun(syncID: sync.id))
        XCTAssertNotNil(run.backupDirFs)
        XCTAssertFalse(run.mayHaveUnrecordedVersions)
        XCTAssertEqual(run.stats.filesDeleted, 1)
    }

    func testTheDeleteBudgetStopsAtEitherCap() {
        var byCount = FileChangeDeleteBudget(maxFiles: 2, maxBytes: nil)
        XCTAssertEqual([byCount.take(size: 1), byCount.take(size: 1), byCount.take(size: 1)], [true, true, false])
        var bySize = FileChangeDeleteBudget(maxFiles: nil, maxBytes: 10)
        XCTAssertEqual([bySize.take(size: 8), bySize.take(size: 3), bySize.take(size: 2)], [true, false, true])
    }
}
