//
//  ScheduledSyncRequestShapeTests.swift
//  EnterSpaceTests
//
//  What the engine actually ASKS rclone to do. performSync turns a
//  ScheduledSync into one RC request (endpoint, srcFs/dstFs or path1/path2,
//  `_config`, `_filter`, bisync switches). Those decisions are the heart of
//  the app's safety story - a mirror that forgets `DeleteExcluded`, a bisync
//  that does not resync on its first run, a backup dir inside the destination -
//  so each is pinned here by reading the request off a scripted loopback RC
//  server. Nothing is transferred.
//

import XCTest
@testable import EnterSpace

final class ScheduledSyncRequestShapeTests: SyncEngineRunCase {

    override class var wantsHermetic: Bool { false }

    /// The destination Fs a non-bisync job sends: iOS pins upload chunking on the backend.
    private var expectedDst: String {
        #if os(iOS)
        return "qa_other,chunk_size=\(ScheduledSyncManager.iOSUploadChunkSize),upload_concurrency=1:backup"
        #else
        return "qa_other:backup"
        #endif
    }

    private func arm() {
        for endpoint in ["sync/copy", "sync/sync", "sync/move", "sync/bisync"] {
            stub.on(endpoint, json: ["jobid": 11])
        }
        stub.on("operations/copyfile", json: ["jobid": 12])
        stub.on("operations/movefile", json: ["jobid": 12])
        stub.on("job/status", json: ["finished": true, "success": true, "error": "", "id": 11])
    }

    private func body(_ endpoint: String) throws -> [String: Any] {
        try XCTUnwrap(stub.requests(to: endpoint).first?.body, "no \(endpoint) request was sent")
    }

    private func runShaped(_ type: ScheduledSync.SyncType,
                           configure: (inout ScheduledSync) -> Void = { _ in }) async throws -> ScheduledSync {
        arm()
        let sync = makeSync(type) {
            $0.sourcePath = "docs"
            $0.destinationPath = "backup"
            configure(&$0)
        }
        _ = try await run(sync)
        return sync
    }

    // MARK: - Endpoint and Fs strings

    func testEachSyncTypeUsesItsOwnRcloneCommand() async throws {
        for (type, endpoint) in [(ScheduledSync.SyncType.copy, "sync/copy"),
                                 (.sync, "sync/sync"), (.move, "sync/move")] {
            _ = try await runShaped(type)
            let request = try body(endpoint)
            XCTAssertEqual(request["srcFs"] as? String, "qa_local:docs")
            XCTAssertEqual(request["dstFs"] as? String, expectedDst)
            XCTAssertEqual(request["_async"] as? Bool, true)
        }
    }

    #if os(macOS)
    // iOS refuses a local source without a security-scoped bookmark, by design.
    func testLocalEndpointsArePassedAsPlainPaths() async throws {
        arm()
        let sync = makeSync(.copy) {
            $0.sourceRemote = nil
            $0.sourcePath = NSTemporaryDirectory()
            $0.destinationRemote = nil
            $0.destinationPath = NSTemporaryDirectory()
        }
        _ = try await run(sync)
        let request = try body("sync/copy")
        XCTAssertEqual(request["srcFs"] as? String, NSTemporaryDirectory())
        XCTAssertEqual(request["dstFs"] as? String, NSTemporaryDirectory())
    }
    #endif

    func testSingleFileJobUsesCopyfileAndNamesTheFile() async throws {
        arm()
        let sync = makeSync(.copy) {
            $0.sourcePath = "docs/report.txt"
            $0.sourceIsFile = true
            $0.destinationPath = "backup"
            $0.singleFileDestinationName = "renamed.txt"
            $0.filters = [SyncFilter(type: .exclude, pattern: "*.tmp")]
        }
        _ = try await run(sync)
        XCTAssertEqual(stub.callCount("sync/copy"), 0)
        let request = try body("operations/copyfile")
        XCTAssertEqual(request["srcRemote"] as? String, "report.txt")
        XCTAssertEqual(request["dstRemote"] as? String, "renamed.txt")
        XCTAssertNil(request["_filter"], "operations/copyfile ignores filters, so none are sent")
    }

    func testSingleFileMoveUsesMovefile() async throws {
        arm()
        let sync = makeSync(.move) {
            $0.sourcePath = "docs/report.txt"
            $0.sourceIsFile = true
        }
        _ = try await run(sync)
        XCTAssertEqual(stub.callCount("operations/movefile"), 1)
    }

    // MARK: - _config

    func testConfigOverridesFollowTheSyncSettings() async throws {
        _ = try await runShaped(.copy) {
            $0.modifyWindow = "2s"
            $0.useFastList = true
            $0.useSizeOnly = true
            $0.ignoreChecksum = true
            $0.tpsLimit = 7
            $0.lowLevelRetries = 4
        }
        let config = try XCTUnwrap(try body("sync/copy")["_config"] as? [String: Any])
        XCTAssertEqual(config["ModifyWindow"] as? String, "2s")
        XCTAssertEqual(config["UseListR"] as? Bool, true)
        XCTAssertEqual(config["SizeOnly"] as? Bool, true)
        XCTAssertEqual(config["IgnoreChecksum"] as? Bool, true)
        XCTAssertEqual(config["TPSLimit"] as? Double, 7)
        XCTAssertEqual(config["LowLevelRetries"] as? Int, 4)
        XCTAssertEqual(config["NoCheckDest"] as? Bool, false)
        XCTAssertNotNil(config["ListCutoff"])
    }

    func testDefaultsSendNoOptionalSwitches() async throws {
        _ = try await runShaped(.copy) { $0.modifyWindow = "" }
        let config = try XCTUnwrap(try body("sync/copy")["_config"] as? [String: Any])
        XCTAssertNil(config["ModifyWindow"])
        XCTAssertNil(config["SizeOnly"])
        XCTAssertNil(config["IgnoreChecksum"])
        XCTAssertNil(config["TPSLimit"])
        XCTAssertNil(config["LowLevelRetries"])
        XCTAssertNil(config["OneFileSystem"])
        XCTAssertEqual(config["UseListR"] as? Bool, false)
    }

    // MARK: - _filter

    func testFiltersAgeAndSizeLimitsTravelInTheFilterObject() async throws {
        _ = try await runShaped(.copy) {
            $0.filters = [SyncFilter(type: .exclude, pattern: "*.tmp"), SyncFilter(type: .include, pattern: "*.txt")]
            $0.maxAge = "30d"
            $0.minAge = "1h"
            $0.maxSize = "100M"
            $0.minSize = "1k"
        }
        let filter = try XCTUnwrap(try body("sync/copy")["_filter"] as? [String: Any])
        XCTAssertEqual(filter["MaxAge"] as? String, "30d")
        XCTAssertEqual(filter["MinAge"] as? String, "1h")
        XCTAssertEqual(filter["MaxSize"] as? String, "100M")
        XCTAssertEqual(filter["MinSize"] as? String, "1k")
        let rules = try XCTUnwrap(filter["FilterRule"] as? [String])
        XCTAssertTrue(rules.contains("- *.tmp"), "\(rules)")
        XCTAssertTrue(rules.contains("+ *.txt"), "\(rules)")
    }

    func testBuiltInExcludesAreInjectedUnlessTheSyncOptsOut() async throws {
        _ = try await runShaped(.copy) { $0.applyDefaultExcludes = true }
        let withDefaults = (try body("sync/copy")["_filter"] as? [String: Any])?["FilterRule"] as? [String] ?? []
        XCTAssertFalse(withDefaults.isEmpty, "built-in excludes ride on every run")
    }

    func testDeleteExcludedIsAFilterOptionAndOnlyForDeletingSyncTypes() async throws {
        _ = try await runShaped(.sync) { $0.deleteExcluded = true }
        let mirror = try XCTUnwrap(try body("sync/sync")["_filter"] as? [String: Any])
        XCTAssertEqual(mirror["DeleteExcluded"] as? Bool, true)

        _ = try await runShaped(.copy) { $0.deleteExcluded = true }
        let copyFilter = try body("sync/copy")["_filter"] as? [String: Any]
        XCTAssertNil(copyFilter?["DeleteExcluded"], "a copy never deletes, so the flag is not sent")
    }

    // MARK: - Backup directory

    func testBackupDirIsDatedAndOutsideTheDestination() async throws {
        _ = try await runShaped(.sync) {
            $0.backupDirEnabled = true
            $0.backupDirPath = ".versions"
            $0.backupDirUseDateSuffix = true
        }
        let config = try XCTUnwrap(try body("sync/sync")["_config"] as? [String: Any])
        let backupDir = try XCTUnwrap(config["BackupDir"] as? String)
        XCTAssertTrue(backupDir.hasPrefix("qa_other:.versions/"), backupDir)
        XCTAssertTrue(ScheduledSyncManager.isTimestampDirName(String(backupDir.dropFirst("qa_other:.versions/".count)),
                                                              primaryFormat: "yyyy-MM-dd_HH-mm-ss"),
                      "the suffix is a timestamp the size-limit sweep will recognise: \(backupDir)")
    }

    func testBackupDirSizeLimitSweepsOldestSnapshotsBeforeTheRun() async throws {
        arm()
        let old = "2026-01-01_00-00-00", mid = "2026-02-01_00-00-00", new = "2026-03-01_00-00-00"
        stub.on("operations/list") { _, _ in
            .init(["list": [
                ["Name": new, "Path": new, "IsDir": true],
                ["Name": old, "Path": old, "IsDir": true],
                ["Name": mid, "Path": mid, "IsDir": true],
                ["Name": "notes", "Path": "notes", "IsDir": true],        // not a snapshot: never swept
                ["Name": "a.txt", "Path": "a.txt", "IsDir": false],
            ] as [[String: Any]]] as [String: Any])
        }
        stub.on("operations/size") { _, _ in .init(["bytes": 600, "count": 3]) }
        let sync = makeSync(.sync) {
            $0.sourcePath = "docs"
            $0.destinationPath = "backup"
            $0.backupDirEnabled = true
            $0.backupDirPath = ".versions"
            $0.backupDirSizeLimit = "1K"          // 3 x 600 B = 1800 B: the oldest must go, then it fits
        }
        _ = try await run(sync)
        let purged = stub.requests(to: "operations/purge").compactMap { $0.body["fs"] as? String }
        XCTAssertEqual(purged, ["qa_other:.versions/\(old)", "qa_other:.versions/\(mid)"], "oldest first, until the rest fits the limit")
        XCTAssertEqual(stub.callCount("operations/size"), 3, "non-snapshot folders are never measured")
    }

    func testEnforceRetentionNowSweepsWithoutARun() async throws {
        let a = "2026-01-01_00-00-00", b = "2026-02-01_00-00-00"
        stub.on("operations/list") { _, _ in
            .init(["list": [["Name": b, "Path": b, "IsDir": true], ["Name": a, "Path": a, "IsDir": true]]
                   as [[String: Any]]] as [String: Any])
        }
        stub.on("operations/size") { _, _ in .init(["bytes": 900]) }
        stub.on("operations/purge", json: [:])
        let sync = makeSync(.sync) {
            $0.backupDirEnabled = true
            $0.backupDirPath = "bk"
            $0.backupDirSizeLimit = "1K"
        }
        await manager.enforceRetentionNow(for: sync)
        XCTAssertEqual(stub.requests(to: "operations/purge").compactMap { $0.body["fs"] as? String },
                       ["qa_other:bk/\(a)"])

        let off = makeSync(.sync) { $0.backupDirEnabled = false }
        let before = stub.callCount("operations/list")
        await manager.enforceRetentionNow(for: off)
        XCTAssertEqual(stub.callCount("operations/list"), before, "no backup dir: nothing to sweep")
    }

    func testSweepKeepsGoingWhenAPurgeFailsAndToleratesAnUnreadableListing() async throws {
        let a = "2026-01-01_00-00-00", b = "2026-02-01_00-00-00"
        stub.on("operations/list") { _, _ in
            .init(["list": [["Name": a, "Path": a, "IsDir": true], ["Name": b, "Path": b, "IsDir": true]]
                   as [[String: Any]]] as [String: Any])
        }
        stub.on("operations/size") { _, _ in .init(["bytes": 900]) }
        stub.on("operations/purge", json: ["error": "denied"], status: 500)
        let sync = makeSync(.sync) { $0.backupDirEnabled = true; $0.backupDirPath = "bk"; $0.backupDirSizeLimit = "1B" }
        await manager.enforceRetentionNow(for: sync)
        XCTAssertEqual(stub.callCount("operations/purge"), 2, "a failed purge does not stop the sweep")

        stub.on("operations/list", json: ["unexpected": true])
        await manager.enforceRetentionNow(for: sync)
        stub.on("operations/list", json: [:], status: 500)
        await manager.enforceRetentionNow(for: sync)
    }

    // MARK: - Bisync

    func testFirstBisyncRunResyncsAndSendsTheSafetyRails() async throws {
        _ = try await runShaped(.bisync)
        let request = try body("sync/bisync")
        XCTAssertEqual(request["path1"] as? String, "qa_local:docs")
        XCTAssertEqual(request["path2"] as? String, "qa_other:backup")
        XCTAssertEqual(request["resync"] as? Bool, true, "an uninitialised pair is resynced, never merged blind")
        XCTAssertEqual(request["checkSync"] as? String, "true")
        XCTAssertEqual(request["conflictResolve"] as? String, ScheduledSync.BiSyncConflictResolve.newer.rawValue)
        XCTAssertEqual(request["maxDelete"] as? Int, ScheduledSyncManager.bisyncDefaultMaxDelete,
                       "the RC handler's zero default would abort on the first deletion")
        XCTAssertNil(request["force"])
        XCTAssertNil(request["srcFs"])
    }

    func testInitialisedBisyncSendsNoResyncAndHonoursItsOptions() async throws {
        _ = try await runShaped(.bisync) {
            $0.bisyncInitialized = true
            $0.bisyncMaxDelete = 20
            $0.bisyncResilient = true
            $0.bisyncConflictResolve = .path1
            $0.bisyncBackupDir1Enabled = true
            $0.bisyncBackupDir1Path = "qa_local:b1"
            $0.bisyncBackupDir2Enabled = true
            $0.bisyncBackupDir2Path = "qa_other:b2"
        }
        let request = try body("sync/bisync")
        XCTAssertNil(request["resync"])
        XCTAssertEqual(request["maxDelete"] as? Int, 20)
        XCTAssertEqual(request["resilient"] as? Bool, true)
        XCTAssertEqual(request["conflictResolve"] as? String, ScheduledSync.BiSyncConflictResolve.path1.rawValue)
        XCTAssertEqual(request["backupDir1"] as? String, "qa_local:b1")
        XCTAssertEqual(request["backupDir2"] as? String, "qa_other:b2")
    }

    func testOneTimeBisyncFlagsAreSentOnceThenCleared() async throws {
        arm()
        let sync = makeSync(.bisync) { $0.bisyncInitialized = true }

        manager.runBiSyncWithForce(sync)
        await finishRun(of: sync)
        XCTAssertEqual(try body("sync/bisync")["force"] as? Bool, true)
        XCTAssertEqual(stored(sync)?.bisyncForce, false, "force is one-time")

        manager.runBiSyncCheckOnly(sync)
        await finishRun(of: sync)
        XCTAssertEqual(stub.requests(to: "sync/bisync").last?.body["checkSync"] as? String, "only")
        XCTAssertEqual(stored(sync)?.bisyncCheckSyncOnly, false)

        manager.runBiSyncWithResync(sync)
        await finishRun(of: sync)
        XCTAssertEqual(stub.requests(to: "sync/bisync").last?.body["resync"] as? Bool, true)
        XCTAssertEqual(stored(sync)?.bisyncResync, false)

        // Only bisync syncs take these entry points.
        let plain = makeSync(.copy)
        let calls = stub.callCount("sync/bisync")
        manager.runBiSyncWithForce(plain); manager.runBiSyncCheckOnly(plain); manager.runBiSyncWithResync(plain)
        XCTAssertNil(manager.runningTaskForTesting(plain.id))
        XCTAssertEqual(stub.callCount("sync/bisync"), calls)
    }

    private func finishRun(of sync: ScheduledSync) async {
        if let task = manager.runningTaskForTesting(sync.id) { await task.value }
    }

    // MARK: - Launch bookkeeping

    func testIsRunningTracksTheActiveExecution() async throws {
        stub.on("sync/copy", json: ["jobid": 31])
        stub.on("job/status", json: ["finished": false, "success": false, "id": 31, "output": [String: Any]()] as [String: Any])
        let sync = makeSync(.copy)
        XCTAssertFalse(manager.isRunning(syncID: sync.id))
        manager.executeSyncManually(sync)
        let task = try XCTUnwrap(manager.runningTaskForTesting(sync.id))
        for _ in 0..<200 where !manager.isRunning(syncID: sync.id) { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(manager.isRunning(syncID: sync.id))
        try await manager.cancelSync(sync)
        _ = await task.value
        XCTAssertFalse(manager.isRunning(syncID: sync.id))
    }

    func testUpdateMaintenanceMutatesAndPersistsTheStoredSync() async throws {
        let sync = makeSync(.copy)
        manager.updateMaintenance(syncID: sync.id) { $0.lastIntegrityCheckAt = Date(timeIntervalSince1970: 1_780_000_000) }
        XCTAssertEqual(stored(sync)?.maintenance.lastIntegrityCheckAt, Date(timeIntervalSince1970: 1_780_000_000))
        let data = try XCTUnwrap(stores.defaults.data(forKey: ScheduledSyncManager.storageKey))
        let decoded = try JSONDecoder().decode([ScheduledSync].self, from: data)
        XCTAssertEqual(decoded.first { $0.id == sync.id }?.maintenance.lastIntegrityCheckAt, Date(timeIntervalSince1970: 1_780_000_000))
        manager.updateMaintenance(syncID: UUID()) { _ in XCTFail("unknown ids are ignored") }
    }
}
