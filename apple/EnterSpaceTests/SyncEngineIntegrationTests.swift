//
//  SyncEngineIntegrationTests.swift
//  EnterSpaceTests
//
//  The REAL sync engine — `ScheduledSyncManager.executeSyncManually` →
//  `executeSync` → the RC job it builds → `pollSyncProgress` → the persisted
//  run status — driven end to end against two disposable `rclone serve webdav`
//  backends. Nothing is mocked between the manager and rclone.
//
//  HOW IT IS HERMETIC
//  ------------------
//  `Scripts/sync-engine-qa.sh` (Soren suite `sync-engine`) sets everything up
//  OUTSIDE this process and runs ONLY this class:
//    * two temp directories, each served by its own `rclone serve webdav` on
//      127.0.0.1 — the "source" and "destination" storage;
//    * a temp rclone.conf naming them `qa_src` / `qa_dst` (webdav, the way the
//      app reaches a real service) plus `qa_src_disk` / `qa_dst_disk` (alias
//      straight onto the directories — the GROUND TRUTH the assertions read,
//      never the path the sync wrote through);
//    * an `rclone rcd` built from the Enter Space fork, on 127.0.0.1:47811,
//      `--rc-no-auth`, its config/cache/bisync workdir all inside the temp root.
//  The test host is an ISOLATED identity: bundle id
//  com.blainemiller.ReSpace.syncqa, ES_FSKIT_TEST (so the App Group is the
//  throwaway …fskittest group, never the production one), ad-hoc signed with no
//  keychain groups. `Rclone.qaRcUrlOverride` routes every RC call the manager
//  makes to the QA daemon and keeps the keychain out of it entirely.
//
//  SAFETY: the class SKIPS unless it is running in that identity AND the QA
//  daemon answers. In the ordinary macos-unit / ios-unit runs (production
//  bundle id) it never touches ScheduledSyncManager at all. The owner's
//  rclone.conf, remotes and saved syncs are unreachable from this identity.
//
//  WHAT IT PINS
//    initial sync, incremental changes, deletions (sync vs copy — absence at
//    the source is a deletion ONLY for a mirror), bisync both-sides changes,
//    bisync conflicts (no data loss), the bisync mass-deletion rail (an emptied
//    side must not wipe the other: absence ≠ deletion), and interruption +
//    resume (a cancelled run leaves no partial files once re-run).
//    Plus the job shapes and rails around them: move (the source empties
//    only once transferred), the single-file job and its "Save as" name,
//    filters + per-sync flags (excluded files never land, --delete-excluded
//    removes them), version history (replaced and deleted files land in the
//    run's dated snapshot), the size-limit sweep (only timestamp-named
//    snapshots are ever purged — another sync's folder is not), a missing
//    remote source and an unplugged local source (both refused, destination
//    untouched), scheduled triggers (limiter path; a trigger that finds the
//    sync in flight is dropped), one-shot bisync flags, a local-folder
//    source, and the file-change fast path (only the changed files move).
//

#if os(macOS)
import XCTest
@testable import EnterSpace

@MainActor
final class SyncEngineIntegrationTests: XCTestCase {

    nonisolated static let qaRC = URL(string: "http://127.0.0.1:47811/")!

    private var manager: ScheduledSyncManager { ScheduledSyncManager.shared }
    private var created: [ScheduledSync] = []
    /// Local folders made for local-source cases (inside this identity's own container).
    private var localDirs: [URL] = []
    /// Per-test root inside both backends, so tests never see each other's files.
    private var root = ""

    override func setUp() async throws {
        try await super.setUp()
        guard ESAppGroup.isFSKitTestVariant,
              Bundle.main.bundleIdentifier?.hasSuffix(".syncqa") == true else {
            throw XCTSkip("sync-engine QA runs only in the isolated .syncqa identity — see Scripts/sync-engine-qa.sh")
        }
        guard (try? await rc("core/version", [:])) != nil else {
            throw XCTSkip("no QA rclone rcd on \(Self.qaRC) — run Scripts/sync-engine-qa.sh")
        }
        Rclone.qaRcUrlOverride = Self.qaRC
        _ = try? await rc("core/bwlimit", ["rate": "off"])
        root = "t-\(name.filter { $0.isLetter || $0.isNumber })-\(UUID().uuidString.prefix(8))"
        // Both ends exist, as they do when the owner picks two folders (bisync
        // refuses to start on a missing root — that is rclone's rule, not ours).
        for side in ["src", "dst"] { _ = try await rc("operations/mkdir", ["fs": disk(side), "remote": root]) }
    }

    override func tearDown() async throws {
        for sync in created {
            if let task = manager.runningTaskForTesting(sync.id) { task.cancel(); _ = await task.value }
            manager.deleteScheduledSync(sync)
        }
        created = []
        for dir in localDirs { try? FileManager.default.removeItem(at: dir) }
        localDirs = []
        if Rclone.qaRcUrlOverride != nil {
            _ = try? await rc("core/bwlimit", ["rate": "off"])
        }
        Rclone.qaRcUrlOverride = nil
        try await super.tearDown()
    }

    // MARK: - Cases

    func testInitialThenIncrementalSync() async throws {
        try await put("src", "a.txt", "alpha")
        try await put("src", "nested/deeper/b.txt", "bravo")
        try await put("src", "Cafe\u{301}/n\u{303}.txt", "NFD names must survive")   // NFD bytes, like a Mac writes them
        try await put("src", "big.bin", String(repeating: "x", count: 256 * 1024))

        let sync = try add(.sync)
        try await run(sync, expect: .completed)
        try await assertTreesEqual()

        // Incremental: edit, add, delete at the source.
        try await put("src", "a.txt", "alpha v2 — longer")
        try await put("src", "nested/new.txt", "new")
        try await deleteFile("src", "nested/deeper/b.txt")
        try await run(sync, expect: .completed)
        try await assertTreesEqual()
        let dst = try await tree("dst")
        XCTAssertEqual(dst["a.txt"]?.size, Int64("alpha v2 — longer".utf8.count))
        XCTAssertNil(dst["nested/deeper/b.txt"], "a mirror propagates a source deletion")

        let stored = try XCTUnwrap(manager.scheduledSyncs.first { $0.id == sync.id })
        XCTAssertNotNil(stored.lastRunDate)
        XCTAssertNil(stored.lastRunError)
    }

    func testCopyNeverDeletesAtTheDestination() async throws {
        try await put("src", "keep.txt", "one")
        try await put("src", "goes-away-at-source.txt", "two")
        let sync = try add(.copy)
        try await run(sync, expect: .completed)
        try await deleteFile("src", "goes-away-at-source.txt")
        try await put("dst", "only-at-destination.txt", "three")
        try await run(sync, expect: .completed)

        let dst = try await tree("dst")
        XCTAssertNotNil(dst["goes-away-at-source.txt"], "copy: absence at the source is NOT a deletion")
        XCTAssertNotNil(dst["only-at-destination.txt"], "copy never removes destination-only files")
        XCTAssertNotNil(dst["keep.txt"])
    }

    func testSyncRemovesDestinationOnlyFiles() async throws {
        try await put("src", "a.txt", "a")
        try await put("dst", "stray.txt", "should be removed by a mirror")
        let sync = try add(.sync)
        try await run(sync, expect: .completed)
        try await assertTreesEqual()
    }

    func testBisyncPropagatesBothSides() async throws {
        try await put("src", "from-1.txt", "path1")
        try await put("dst", "from-2.txt", "path2")
        for i in 1...3 { try await put("src", "steady-\(i).txt", "unchanged \(i)") }
        let sync = try add(.bisync)
        try await run(sync, expect: .completed)        // first run = --resync
        XCTAssertTrue(manager.scheduledSyncs.first { $0.id == sync.id }?.bisyncInitialized == true,
                      "a successful first bisync marks the pair initialised (no --resync next time)")
        try await assertTreesEqual()

        try await put("src", "later-1.txt", "new on path1")
        try await put("dst", "later-2.txt", "new on path2")
        try await deleteFile("dst", "from-1.txt")
        try await run(sync, expect: .completed)
        let one = try await tree("src"), two = try await tree("dst")
        XCTAssertEqual(Set(one.keys), Set(two.keys))
        XCTAssertNotNil(one["later-2.txt"])
        XCTAssertNotNil(two["later-1.txt"])
        XCTAssertNil(one["from-1.txt"], "a deletion recorded on path2 since the last run propagates")
    }

    func testBisyncConflictKeepsBothVersions() async throws {
        try await put("src", "doc.txt", "base")
        // Untouched neighbours: bisync refuses a run where EVERY file changed
        // ("Safety abort: all files were changed") — a lone conflicted file
        // would trip that rail instead of the conflict path under test.
        for i in 1...3 { try await put("src", "steady-\(i).txt", "unchanged \(i)") }
        let sync = try add(.bisync)
        try await run(sync, expect: .completed)

        try await put("src", "doc.txt", "edited on path1")
        // rclone compares modtimes with a 1s window; make path2's edit strictly newer.
        try await Task.sleep(nanoseconds: 1_200_000_000)
        try await put("dst", "doc.txt", "edited on path2 (newer)")
        try await run(sync, expect: .completed)

        let one = try await tree("src"), two = try await tree("dst")
        let winner1 = try await cat("src", "doc.txt"), winner2 = try await cat("dst", "doc.txt")
        XCTAssertEqual(winner1, "edited on path2 (newer)", "conflictResolve .newer: the newer edit wins")
        XCTAssertEqual(winner2, "edited on path2 (newer)")
        // The losing edit must still exist somewhere (as a conflict copy) — never silently dropped.
        var loserFound = false
        for (side, files) in [("src", one), ("dst", two)] {
            for path in files.keys where path != "doc.txt" && path.hasPrefix("doc.") {
                if try await cat(side, path) == "edited on path1" { loserFound = true }
            }
        }
        XCTAssertTrue(loserFound, "the losing side's edit is kept as a conflict copy; got \(one.keys.sorted()) / \(two.keys.sorted())")
    }

    func testBisyncRefusesToMirrorAnEmptiedSide() async throws {
        for i in 1...4 { try await put("src", "f\(i).txt", "file \(i)") }
        let sync = try add(.bisync)
        try await run(sync, expect: .completed)
        // Every file vanishes from path2 — a wiped/unmounted/half-restored
        // destination looks exactly like this. Absence is not deletion: the
        // run must refuse rather than delete everything on path1.
        for i in 1...4 { try await deleteFile("dst", "f\(i).txt") }
        try await run(sync, expect: .failed)
        let one = try await tree("src")
        XCTAssertEqual(one.count, 4, "path1 must survive an emptied path2 (bisync max-delete rail)")
        XCTAssertNotNil(manager.scheduledSyncs.first { $0.id == sync.id }?.lastRunError)
    }

    func testInterruptedSyncResumesCleanly() async throws {
        for i in 1...3 { try await put("src", "chunk\(i).bin", String(repeating: Character("\(i)"), count: 768 * 1024)) }
        _ = try await rc("core/bwlimit", ["rate": "128K"])
        let sync = try add(.sync)
        manager.executeSyncManually(sync)
        // Wait (bounded) until bytes are actually moving, then pull the plug.
        let started = Date()
        var moving = false
        while Date().timeIntervalSince(started) < 30 {
            if let stats = try? await rc("core/stats", ["group": sync.name]),
               (stats["bytes"] as? NSNumber)?.int64Value ?? 0 > 0 { moving = true; break }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertTrue(moving, "the throttled sync never started transferring")
        try await manager.cancelSync(sync)
        if let task = manager.runningTaskForTesting(sync.id) { _ = await task.value }
        let afterCancel = manager.scheduledSyncs.first { $0.id == sync.id }?.lastRunStatus
        XCTAssertNotEqual(afterCancel, .completed, "a cancelled run must not be recorded as completed")

        // job/stopgroup only cancels the rclone job's context: a throttled
        // upload notices a couple of seconds later and then records its
        // "context canceled" error in the stats group of the same name. Resume
        // only once the old job has unwound, or that error lands in the new
        // run and rclone refuses to delete ("not deleting files as there were
        // IO errors").
        var unwound = false
        let waitStart = Date()
        while Date().timeIntervalSince(waitStart) < 60 {
            let jobs = try await rc("job/list", [:])
            var stillRunning = false
            for id in (jobs["runningIds"] as? [NSNumber] ?? []) {
                let status = try await rc("job/status", ["jobid": id.intValue])
                if status["group"] as? String == sync.name, status["finished"] as? Bool != true { stillRunning = true }
            }
            if !stillRunning { unwound = true; break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(unwound, "the cancelled rclone job never unwound")

        _ = try await rc("core/bwlimit", ["rate": "off"])
        try await run(sync, expect: .completed)
        try await assertTreesEqual()   // byte-identical, and no stray partial files on either side
    }


    func testMoveEmptiesTheSourceOnlyOnceTransferred() async throws {
        try await put("src", "m1.txt", "one")
        try await put("src", "sub/m2.txt", "two")
        let sync = try add(.move)
        try await run(sync, expect: .completed)

        let src = try await tree("src"), dst = try await tree("dst")
        XCTAssertTrue(src.isEmpty, "a move leaves nothing behind at the source: \(src.keys.sorted())")
        XCTAssertEqual(Set(dst.keys), ["m1.txt", "sub/m2.txt"])
        let observed1 = try await cat("dst", "sub/m2.txt")
        XCTAssertEqual(observed1, "two")
        let execution = try XCTUnwrap(manager.recentExecutions.first { $0.syncId == sync.id })
        XCTAssertEqual(execution.status, .completed)
        XCTAssertEqual(execution.triggeredBy, .manual)
        XCTAssertNotNil(execution.endDate, "the history row is closed out")
    }

    func testSingleFileJobCopiesOneFileUnderItsSaveAsName() async throws {
        try await put("src", "docs/report.txt", "the one file")
        try await put("src", "docs/neighbour.txt", "must not travel")
        var sync = ScheduledSync(
            name: "QA \(root) single", sourcePath: "\(root)/docs/report.txt", sourceRemote: "qa_src",
            destinationPath: root, destinationRemote: "qa_dst", syncType: .copy, triggers: [],
            notifyOnSuccess: false, notifyOnFailure: false)
        sync.sourceIsFile = true
        sync.singleFileDestinationName = "Report (backup).txt"
        manager.addScheduledSync(sync)
        created.append(sync)

        try await run(sync, expect: .completed)
        let dst = try await tree("dst")
        XCTAssertEqual(Set(dst.keys), ["Report (backup).txt"], "one file, under its Save-as name, nothing else")
        let observed2 = try await cat("dst", "Report (backup).txt")
        XCTAssertEqual(observed2, "the one file")
    }

    func testFiltersAndPerSyncFlagsShapeTheTransfer() async throws {
        try await put("src", "keep.txt", "small and wanted")
        try await put("src", "scratch.tmp", "excluded by pattern")
        try await put("src", "cache/c.txt", "excluded subtree")
        try await put("src", "big.bin", String(repeating: "b", count: 4096))
        try await put("dst", "scratch.tmp", "excluded — and --delete-excluded removes it")
        try await put("dst", "stray.txt", "destination-only: a mirror removes it")

        var sync = ScheduledSync(
            name: "QA \(root) filters", sourcePath: root, sourceRemote: "qa_src",
            destinationPath: root, destinationRemote: "qa_dst", syncType: .sync, triggers: [],
            notifyOnSuccess: false, notifyOnFailure: false,
            filters: [SyncFilter(type: .exclude, pattern: "*.tmp"), SyncFilter(type: .exclude, pattern: "cache/**")],
            maxSize: "1K")
        sync.deleteExcluded = true
        sync.useSizeOnly = true
        sync.ignoreChecksum = true
        sync.useFastList = true
        sync.tpsLimit = 50
        sync.lowLevelRetries = 2
        sync.modifyWindow = ""
        manager.addScheduledSync(sync)
        created.append(sync)

        try await run(sync, expect: .completed)
        let dst = try await tree("dst")
        XCTAssertEqual(Set(dst.keys), ["keep.txt"], "\(dst.keys.sorted())")
        let src = try await tree("src")
        XCTAssertEqual(src.count, 4, "filters never touch the source")
    }

    func testVersionHistoryKeepsReplacedAndDeletedFilesInTheRunsSnapshot() async throws {
        try await put("src", "a.txt", "version one")
        try await put("src", "b.txt", "about to be deleted")
        try await put("src", "c.txt", "unchanged")
        let versions = "\(root)-versions"
        var sync = ScheduledSync(
            name: "QA \(root) versions", sourcePath: root, sourceRemote: "qa_src",
            destinationPath: root, destinationRemote: "qa_dst", syncType: .sync, triggers: [],
            notifyOnSuccess: false, notifyOnFailure: false,
            backupDirEnabled: true, backupDirPath: versions)
        sync.applyDefaultExcludes = false
        manager.addScheduledSync(sync)
        created.append(sync)
        try await run(sync, expect: .completed)
        let observed3 = try await tree("dst", at: versions)
        XCTAssertTrue(observed3.isEmpty, "a first run displaces nothing")

        try await put("src", "a.txt", "version two — longer")
        try await deleteFile("src", "b.txt")
        try await run(sync, expect: .completed)

        let snapshots = try await tree("dst", at: versions)
        let names = Set(snapshots.keys)
        XCTAssertEqual(names.count, 2, "\(names.sorted())")
        let replaced = try XCTUnwrap(names.first { $0.hasSuffix("/a.txt") })
        let deleted = try XCTUnwrap(names.first { $0.hasSuffix("/b.txt") })
        let stamp = String(replaced.dropLast("/a.txt".count))
        XCTAssertEqual(stamp, String(deleted.dropLast("/b.txt".count)), "one run, one snapshot directory")
        XCTAssertTrue(ScheduledSyncManager.isTimestampDirName(stamp, primaryFormat: sync.backupDirDateFormat), stamp)
        XCTAssertEqual(snapshots[replaced]?.size, Int64("version one".utf8.count), "the snapshot holds the OLD bytes")
        let observed4 = try await cat("dst", "a.txt")
        XCTAssertEqual(observed4, "version two — longer")
        let observed5 = try await tree("dst")
        XCTAssertNil(observed5["b.txt"])
    }

    func testTheSizeLimitSweepPurgesOnlyTimestampSnapshots() async throws {
        let versions = "\(root)-versions"
        try await putRaw("dst", "\(versions)/2020-01-01_00-00-00/old.txt", String(repeating: "o", count: 200))
        try await putRaw("dst", "\(versions)/Other Sync/keep.txt", "another sync's namespaced versions")
        try await put("src", "a.txt", "alpha")

        var sync = ScheduledSync(
            name: "QA \(root) sweep", sourcePath: root, sourceRemote: "qa_src",
            destinationPath: root, destinationRemote: "qa_dst", syncType: .sync, triggers: [],
            notifyOnSuccess: false, notifyOnFailure: false,
            backupDirEnabled: true, backupDirPath: versions, backupDirSizeLimit: "1B")
        sync.applyDefaultExcludes = false
        manager.addScheduledSync(sync)
        created.append(sync)

        // The run sweeps BEFORE it transfers.
        try await run(sync, expect: .completed)
        var left = try await tree("dst", at: versions)
        XCTAssertNil(left["2020-01-01_00-00-00/old.txt"], "an over-limit snapshot is purged")
        XCTAssertNotNil(left["Other Sync/keep.txt"], "a folder that is not a snapshot is never size-swept")
        let observed6 = try await tree("dst")
        XCTAssertNotNil(observed6["a.txt"])

        // And on demand, outside a run (the settings-tightened path).
        try await putRaw("dst", "\(versions)/2021-06-01_12-00-00/older.txt", String(repeating: "p", count: 50))
        await manager.enforceRetentionNow(for: sync)
        left = try await tree("dst", at: versions)
        XCTAssertNil(left["2021-06-01_12-00-00/older.txt"])
        XCTAssertNotNil(left["Other Sync/keep.txt"])

        // Under the limit, nothing goes.
        var roomy = sync
        roomy.backupDirSizeLimit = "1G"
        try await putRaw("dst", "\(versions)/2022-02-02_02-02-02/fine.txt", "small")
        await manager.enforceRetentionNow(for: roomy)
        let observed7 = try await tree("dst", at: versions)
        XCTAssertNotNil(observed7["2022-02-02_02-02-02/fine.txt"])
    }

    func testAMissingRemoteSourceFailsAndLeavesTheDestinationAlone() async throws {
        try await put("dst", "precious.txt", "must survive")
        let sync = ScheduledSync(
            name: "QA \(root) missing", sourcePath: "\(root)/not-there", sourceRemote: "qa_src",
            destinationPath: root, destinationRemote: "qa_dst", syncType: .sync, triggers: [],
            notifyOnSuccess: false, notifyOnFailure: false)
        manager.addScheduledSync(sync)
        created.append(sync)
        try await run(sync, expect: .failed)
        let observed8 = try await tree("dst")
        XCTAssertNotNil(observed8["precious.txt"], "a mirror of nothing must not empty the destination")
        let stored = try XCTUnwrap(manager.scheduledSyncs.first { $0.id == sync.id })
        XCTAssertNotNil(stored.lastRunError)
        XCTAssertGreaterThanOrEqual(stored.failureStreak.consecutiveFailures, 1)
    }

    /// The unplugged-drive signature: a local source path that does not exist.
    /// The delete guard refuses before any job is submitted.
    func testAnUnreachableLocalSourceIsRefusedBeforeAnyJobRuns() async throws {
        try await put("dst", "precious.txt", "must survive")
        let sync = ScheduledSync(
            name: "QA \(root) unplugged", sourcePath: "/Volumes/ESQA-Unplugged-\(UUID().uuidString)", sourceRemote: nil,
            destinationPath: root, destinationRemote: "qa_dst", syncType: .sync, triggers: [],
            notifyOnSuccess: false, notifyOnFailure: false)
        manager.addScheduledSync(sync)
        created.append(sync)
        try await run(sync, expect: .failed)
        let observed9 = try await tree("dst")
        XCTAssertNotNil(observed9["precious.txt"])
        let reason = try XCTUnwrap(manager.scheduledSyncs.first { $0.id == sync.id }?.lastRunError)
        XCTAssertFalse(reason.isEmpty)
        let execution = try XCTUnwrap(manager.recentExecutions.first { $0.syncId == sync.id })
        XCTAssertEqual(execution.status, .failed)
        XCTAssertEqual(execution.filesTransferred, 0)
    }

    func testAScheduledTriggerRunsAndADuplicateWhileInFlightIsDropped() async throws {
        let savedBattery = SharedData.skipScheduledSyncsOnBatteryPower
        let savedNetwork = SharedData.skipScheduledSyncsOnExpensiveNetwork
        SharedData.skipScheduledSyncsOnBatteryPower = false
        SharedData.skipScheduledSyncsOnExpensiveNetwork = false
        defer {
            SharedData.skipScheduledSyncsOnBatteryPower = savedBattery
            SharedData.skipScheduledSyncsOnExpensiveNetwork = savedNetwork
        }
        let schedule = SyncTrigger.timeInterval(hours: 24, minutes: 0, name: "QA daily")
        try await put("src", "scheduled.txt", "via the limiter")
        let sync = try add(.sync)

        // Already in flight: a scheduled trigger is a duplicate and must not run.
        manager.markScheduledSyncInFlight(sync.id)
        manager.executeSyncWithTrigger(sync, trigger: schedule)
        try await awaitInstalledRun(sync)
        let observed10 = try await tree("dst")
        XCTAssertTrue(observed10.isEmpty, "a duplicate scheduled trigger copied files")
        XCTAssertNil(manager.scheduledSyncs.first { $0.id == sync.id }?.lastRunStatus)
        manager.clearScheduledSyncInFlight(sync.id)

        manager.executeSyncWithTrigger(sync, trigger: schedule)
        try await awaitInstalledRun(sync)
        XCTAssertEqual(manager.scheduledSyncs.first { $0.id == sync.id }?.lastRunStatus, .completed)
        XCTAssertFalse(manager.isScheduledSyncInFlight(sync.id), "the gate is released when the run ends")
        try await assertTreesEqual()
        let execution = try XCTUnwrap(manager.recentExecutions.first { $0.syncId == sync.id })
        XCTAssertEqual(execution.triggeredBy, schedule)
    }

    /// "Check only", "Resync" and "Force BiSync" each change the ONE run they
    /// are for, and are cleared afterwards. The UI hands the manager the sync
    /// as listed (flag off); the run must still see the flag it just set.
    func testOneShotBisyncFlagsChangeTheRunTheyAreFor() async throws {
        for i in 1...5 { try await put("src", "f\(i).txt", "file \(i)") }
        let sync = try add(.bisync)
        try await run(sync, expect: .completed)
        func stored() throws -> ScheduledSync { try XCTUnwrap(manager.scheduledSyncs.first { $0.id == sync.id }) }
        let listed = try stored()   // what the row in ScheduledSyncView holds: every one-shot flag off

        // Check only: compares the pair's listings and transfers nothing.
        try await put("src", "new-on-1.txt", "waits for a real run")
        manager.runBiSyncCheckOnly(listed)
        try await awaitInstalledRun(sync)
        do { let now = try stored(); XCTAssertEqual(now.lastRunStatus, .completed, now.lastRunError ?? "") }
        XCTAssertFalse(try stored().bisyncCheckSyncOnly, "one-shot: cleared by its run")
        let observed11 = try await tree("dst")
        XCTAssertNil(observed11["new-on-1.txt"], "a check-only run must not transfer")

        // Resync: rebuilds the pair from the union — a file deleted on path2
        // since the last run comes BACK instead of being deleted on path1.
        try await deleteFile("dst", "f1.txt")
        manager.runBiSyncWithResync(listed)
        try await awaitInstalledRun(sync)
        do { let now = try stored(); XCTAssertEqual(now.lastRunStatus, .completed, now.lastRunError ?? "") }
        XCTAssertFalse(try stored().bisyncResync)
        let observed12 = try await tree("src")
        XCTAssertNotNil(observed12["f1.txt"], "resync never propagates a deletion")
        let observed13 = try await tree("dst")
        XCTAssertNotNil(observed13["f1.txt"], "resync restores path2 from path1")
        let observed14 = try await tree("dst")
        XCTAssertNotNil(observed14["new-on-1.txt"])

        // Force: deleting 4 of 6 on path2 trips the 50% max-delete rail; a
        // forced run is the owner saying "yes, really".
        for name in ["f1.txt", "f2.txt", "f3.txt", "f4.txt"] { try await deleteFile("dst", name) }
        manager.runBiSyncWithForce(listed)
        try await awaitInstalledRun(sync)
        do { let now = try stored(); XCTAssertEqual(now.lastRunStatus, .completed, now.lastRunError ?? "") }
        XCTAssertFalse(try stored().bisyncForce)
        let observed15 = try await tree("src")
        XCTAssertEqual(Set(observed15.keys), ["f5.txt", "new-on-1.txt"])

        // The one-shot entry points refuse a sync of the wrong type.
        let copy = try add(.copy)
        manager.runBiSyncWithForce(copy)
        manager.runBiSyncCheckOnly(copy)
        manager.runBiSyncWithResync(copy)
        manager.runPhotosBackupWithForce(copy)
        XCTAssertNil(manager.runningTaskForTesting(copy.id), "nothing launched for a non-bisync sync")
    }

    func testALocalFolderSourceMirrorsToTheRemote() async throws {
        let local = try makeLocalSource()
        try writeLocal(local, "top.txt", "top")
        try writeLocal(local, "nested/inner.txt", "inner")
        let sync = ScheduledSync(
            name: "QA \(root) local", sourcePath: local.path, sourceRemote: nil,
            destinationPath: root, destinationRemote: "qa_dst", syncType: .copy, triggers: [],
            notifyOnSuccess: false, notifyOnFailure: false)
        manager.addScheduledSync(sync)
        created.append(sync)
        try await run(sync, expect: .completed)
        let dst = try await tree("dst")
        XCTAssertEqual(Set(dst.keys), ["top.txt", "nested/inner.txt"])
        let observed16 = try await cat("dst", "nested/inner.txt")
        XCTAssertEqual(observed16, "inner")
    }

    /// Follow-once: a symlink pointing OUTSIDE the source is pre-scanned,
    /// backed up under the destination's `__external_symlink_targets__/<hash>`
    /// after the main run, and recorded in a local manifest. A target that is
    /// reinstallable system software is recorded as skipped, never copied.
    func testFollowOnceBacksUpExternalSymlinkTargetsAndSkipsSystemSoftware() async throws {
        let local = try makeLocalSource()
        try writeLocal(local, "inside.txt", "in the source tree")
        let outside = try makeLocalSource()
        try writeLocal(outside, "linked-dir/payload.txt", "reached through a symlink")
        try writeLocal(outside, "linked-file.txt", "a single linked file")
        let fm = FileManager.default
        try fm.createSymbolicLink(at: local.appendingPathComponent("dir-link"),
                                  withDestinationURL: outside.appendingPathComponent("linked-dir"))
        try fm.createSymbolicLink(at: local.appendingPathComponent("file-link"),
                                  withDestinationURL: outside.appendingPathComponent("linked-file.txt"))
        try fm.createSymbolicLink(at: local.appendingPathComponent("system-link"),
                                  withDestinationURL: URL(fileURLWithPath: "/System/Library/Fonts"))

        var sync = ScheduledSync(
            name: "QA \(root) follow-once", sourcePath: local.path, sourceRemote: nil,
            destinationPath: root, destinationRemote: "qa_dst", syncType: .copy, triggers: [],
            notifyOnSuccess: false, notifyOnFailure: false)
        sync.followExternalSymlinks = true
        // The pre-scan walks the folder the owner GRANTED, so it needs the bookmark a folder picker would store.
        sync.sourceBookmarkData = try local.bookmarkData(options: .withSecurityScope,
                                                         includingResourceValuesForKeys: nil, relativeTo: nil)
        manager.addScheduledSync(sync)
        created.append(sync)
        try await run(sync, expect: .completed)

        let dst = try await tree("dst")
        XCTAssertNotNil(dst["inside.txt"])
        let linked = dst.keys.filter { $0.hasPrefix("__external_symlink_targets__/") }
        XCTAssertTrue(linked.contains { $0.hasSuffix("/payload.txt") }, "directory target backed up: \(dst.keys.sorted())")
        XCTAssertTrue(linked.contains { $0.hasSuffix("/linked-file.txt") }, "file target backed up: \(dst.keys.sorted())")
        XCTAssertFalse(dst.keys.contains { $0.contains("Fonts") || $0.hasSuffix(".ttc") },
                       "system software is never pulled into a backup")

        // The manifest (best-effort local metadata) names all three, and says why one was skipped.
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let file = support.appendingPathComponent("Enter Space/external_symlinks/\(sync.id.uuidString).json")
        let data = try XCTUnwrap(try? Data(contentsOf: file), "no follow-once manifest at \(file.path)")
        try? fm.removeItem(at: file)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entries = try XCTUnwrap(json["entries"] as? [[String: Any]])
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries.filter { $0["skipped"] != nil }.count, 1)
        XCTAssertEqual(entries.filter { ($0["backupSubdir"] as? String)?.hasPrefix("__external_symlink_targets__/") == true }.count, 2)
    }

    /// A file macOS refuses to read is a boundary, not a failure: the run
    /// still completes, everything readable lands, and the refusal is counted
    /// as access-denied rather than as an error.
    func testAnUnreadableFileDoesNotFailTheRun() async throws {
        let local = try makeLocalSource()
        try writeLocal(local, "readable.txt", "fine")
        try writeLocal(local, "locked.txt", "no read permission")
        let locked = local.appendingPathComponent("locked.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }

        let sync = ScheduledSync(
            name: "QA \(root) unreadable", sourcePath: local.path, sourceRemote: nil,
            destinationPath: root, destinationRemote: "qa_dst", syncType: .copy, triggers: [],
            notifyOnSuccess: false, notifyOnFailure: false)
        manager.addScheduledSync(sync)
        created.append(sync)
        try await run(sync, expect: .completed)

        let dst = try await tree("dst")
        XCTAssertEqual(Set(dst.keys), ["readable.txt"], "\(dst.keys.sorted())")
        let stored = try XCTUnwrap(manager.scheduledSyncs.first { $0.id == sync.id })
        XCTAssertEqual(stored.lastRunStatus, .completed, stored.lastRunError ?? "")
        let execution = try XCTUnwrap(manager.recentExecutions.first { $0.syncId == sync.id })
        XCTAssertEqual(execution.status, .completed)
    }

    /// A run that holds the in-flight gate past the ceiling has hung somewhere
    /// the poll loop does not reach: the reaper cancels it, closes its history
    /// row as interrupted and frees the gate so the next trigger can run. A
    /// run that merely started is left alone.
    func testTheReaperReleasesAWedgedRunAndLeavesAFreshOneAlone() async throws {
        let wedged = try add(.sync)
        let fresh = ScheduledSync(
            name: "QA \(root) fresh", sourcePath: root, sourceRemote: "qa_src",
            destinationPath: root, destinationRemote: "qa_dst", syncType: .copy, triggers: [],
            notifyOnSuccess: false, notifyOnFailure: false)
        manager.addScheduledSync(fresh)
        created.append(fresh)

        let now = Date()
        manager.markScheduledSyncInFlight(wedged.id, startedAt: now.addingTimeInterval(-(ScheduledSyncManager.staleInFlightCeiling + 60)))
        manager.markScheduledSyncInFlight(fresh.id, startedAt: now.addingTimeInterval(-60))
        manager.reapStaleInFlightSyncs(now: now)

        XCTAssertFalse(manager.isScheduledSyncInFlight(wedged.id), "the wedged run's gate is released")
        XCTAssertTrue(manager.isScheduledSyncInFlight(fresh.id), "a run that just started is not reaped")
        manager.clearScheduledSyncInFlight(fresh.id)
        let stored = try XCTUnwrap(manager.scheduledSyncs.first { $0.id == wedged.id })
        XCTAssertEqual(stored.lastRunStatus, .interrupted)
        XCTAssertNotNil(stored.lastRunError)
        XCTAssertNil(manager.scheduledSyncs.first { $0.id == fresh.id }?.lastRunStatus)
    }

    /// Shrinking the version-history size limit enforces it immediately on
    /// save, not at the next run: the over-limit snapshot disappears, another
    /// folder is untouched.
    func testTighteningTheVersionLimitOnSavePurgesImmediately() async throws {
        let versions = "\(root)-versions"
        try await putRaw("dst", "\(versions)/2020-01-01_00-00-00/old.txt", String(repeating: "o", count: 200))
        try await putRaw("dst", "\(versions)/Other Sync/keep.txt", "not a snapshot")
        var sync = ScheduledSync(
            name: "QA \(root) tighten", sourcePath: root, sourceRemote: "qa_src",
            destinationPath: root, destinationRemote: "qa_dst", syncType: .sync, triggers: [],
            notifyOnSuccess: false, notifyOnFailure: false,
            backupDirEnabled: true, backupDirPath: versions, backupDirSizeLimit: "1G")
        sync.applyDefaultExcludes = false
        manager.addScheduledSync(sync)
        created.append(sync)

        var tightened = sync
        tightened.backupDirSizeLimit = "1B"
        manager.updateScheduledSync(tightened)

        // The sweep is a detached task kicked off by the save; wait (bounded) for its effect.
        var left = try await tree("dst", at: versions)
        let deadline = Date().addingTimeInterval(30)
        while left["2020-01-01_00-00-00/old.txt"] != nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 200_000_000)
            left = try await tree("dst", at: versions)
        }
        XCTAssertNil(left["2020-01-01_00-00-00/old.txt"], "saving a tighter limit enforces it now")
        XCTAssertNotNil(left["Other Sync/keep.txt"])
    }

    /// The FSEvents fast path, with the change list a debounced watcher would
    /// deliver: only the changed files move, filters still apply (rclone's
    /// copyfile ignores `_filter`, so the app applies them), and a file that
    /// vanished at the source is removed at the destination of a mirror.
    func testTheFileChangePathCopiesOnlyTheChangedFiles() async throws {
        let local = try makeLocalSource()
        try writeLocal(local, "changed.txt", "edited")
        try writeLocal(local, "deep/also-changed.txt", "edited too")
        try writeLocal(local, "untouched.txt", "not in the change list")
        try writeLocal(local, "ignored.tmp", "excluded by the sync's filter")
        try await put("dst", "removed.txt", "deleted locally since the last run")

        let sync = ScheduledSync(
            name: "QA \(root) fsevents", sourcePath: local.path, sourceRemote: nil,
            destinationPath: root, destinationRemote: "qa_dst", syncType: .sync, triggers: [.fileChange],
            notifyOnSuccess: false, notifyOnFailure: false,
            filters: [SyncFilter(type: .exclude, pattern: "*.tmp")])
        manager.addScheduledSync(sync)
        created.append(sync)

        let changed = ["changed.txt", "deep/also-changed.txt", "ignored.tmp", "removed.txt"]
            .map { local.appendingPathComponent($0).path }
        await manager.runChangedPathsForTesting(sync, changedPaths: changed + ["/elsewhere/outside.txt"],
                                                watchedLocalPath: local.path)

        let dst = try await tree("dst")
        XCTAssertEqual(Set(dst.keys), ["changed.txt", "deep/also-changed.txt"], "\(dst.keys.sorted())")
        let stored = try XCTUnwrap(manager.scheduledSyncs.first { $0.id == sync.id })
        XCTAssertEqual(stored.lastRunStatus, .completed)
        XCTAssertFalse(manager.isScheduledSyncInFlight(sync.id))
        let execution = try XCTUnwrap(manager.recentExecutions.first { $0.syncId == sync.id })
        XCTAssertEqual(execution.triggeredBy, .fileChange)
        XCTAssertEqual(execution.filesTransferred, 2)
        XCTAssertEqual(execution.errors, 0)
    }

    /// A copy-type watcher never deletes at the destination, and a changed
    /// file that cannot be batched (it vanished) is retried per file without
    /// failing the run.
    func testTheFileChangePathOnACopyNeverDeletes() async throws {
        let local = try makeLocalSource()
        try writeLocal(local, "new.txt", "new")
        try await put("dst", "gone-locally.txt", "a copy keeps it")
        let sync = ScheduledSync(
            name: "QA \(root) fsevents copy", sourcePath: local.path, sourceRemote: nil,
            destinationPath: root, destinationRemote: "qa_dst", syncType: .copy, triggers: [.fileChange],
            notifyOnSuccess: false, notifyOnFailure: false)
        manager.addScheduledSync(sync)
        created.append(sync)
        await manager.runChangedPathsForTesting(
            sync, changedPaths: [local.appendingPathComponent("new.txt").path,
                                 local.appendingPathComponent("gone-locally.txt").path],
            watchedLocalPath: local.path + "/")
        let dst = try await tree("dst")
        XCTAssertEqual(Set(dst.keys), ["new.txt", "gone-locally.txt"])
        XCTAssertEqual(manager.scheduledSyncs.first { $0.id == sync.id }?.lastRunStatus, .completed)
    }

    /// Bisync is not the fast path's business: it falls back to a full run.
    func testTheFileChangePathFallsBackToAFullRunForBisync() async throws {
        try await put("src", "x.txt", "x")
        let sync = try add(.bisync)
        await manager.runChangedPathsForTesting(sync, changedPaths: ["/irrelevant"], watchedLocalPath: "/")
        let stored = try XCTUnwrap(manager.scheduledSyncs.first { $0.id == sync.id })
        XCTAssertEqual(stored.lastRunStatus, .completed, stored.lastRunError ?? "")
        XCTAssertTrue(stored.bisyncInitialized)
        try await assertTreesEqual()
    }

    // MARK: - Integrity reports (SyncIntegrityService against the real engine)

    func testIntegrityCheckIsCleanAfterASync() async throws {
        try await put("src", "a.txt", "alpha")
        try await put("src", "nested/b.txt", "bravo")
        let sync = try add(.copy)
        try await run(sync, expect: .completed)

        let reportMaybe = await SyncIntegrityService.shared.verify(sync)
        let report = try XCTUnwrap(reportMaybe)
        XCTAssertNil(report.failure, "check failed: \(report.failure ?? "")")
        XCTAssertTrue(report.isClean, "a fresh sync must verify clean: \(report.issues.map(\.path))")
        XCTAssertNotNil(report.finishedAt)
    }

    func testIntegrityCheckFindsMissingAndDifferentAndRepairsThem() async throws {
        try await put("src", "gone.txt", "will vanish at the destination")
        try await put("src", "changed.txt", "original contents")
        try await put("src", "fine/ok.txt", "untouched")
        let sync = try add(.copy)
        try await run(sync, expect: .completed)

        // Damage the destination behind the sync's back; add a destination-only file,
        // which a one-way check must NOT report.
        try await deleteFile("dst", "gone.txt")
        try await put("dst", "changed.txt", "corrupted and longer than the original")
        try await put("dst", "only-at-destination.txt", "extra")

        let service = SyncIntegrityService.shared
        let reportMaybe = await service.verify(sync)
        let report = try XCTUnwrap(reportMaybe)
        XCTAssertNil(report.failure, "check failed: \(report.failure ?? "")")
        let byPath = Dictionary(uniqueKeysWithValues: report.issues.map { ($0.path, $0.kind) })
        XCTAssertEqual(byPath["gone.txt"], .missing)
        XCTAssertEqual(byPath["changed.txt"], .contentMismatch)
        XCTAssertNil(byPath["fine/ok.txt"], "an intact file is not a finding")
        XCTAssertNil(byPath["only-at-destination.txt"], "extra files at the destination are not 'missing'")
        XCTAssertEqual(report.issues.count, 2)

        // A check changes nothing.
        let afterCheck = try await tree("dst")
        XCTAssertNil(afterCheck["gone.txt"], "verify must not repair")
        XCTAssertEqual(afterCheck["changed.txt"]?.size, Int64("corrupted and longer than the original".utf8.count))

        await service.repair(reportID: report.id)
        let repaired = try XCTUnwrap(service.reports.first { $0.id == report.id })
        XCTAssertEqual(repaired.repairState, .finished)
        XCTAssertTrue(repaired.issues.allSatisfy(\.repaired), "repair reported success it did not have: \(repaired.issues)")
        let dst = try await tree("dst"), src = try await tree("src")
        for (path, entry) in src { XCTAssertEqual(dst[path], entry, "\(path) not restored") }
        XCTAssertNotNil(dst["only-at-destination.txt"], "repair never deletes")

        // And a second look agrees.
        let againMaybe = await service.verify(sync)
        let again = try XCTUnwrap(againMaybe)
        XCTAssertTrue(again.isClean)
    }

    func testIntegrityCheckRespectsTheSyncsFilters() async throws {
        try await put("src", "keep.txt", "k")
        try await put("src", "skip.tmp", "excluded by the sync's filter")
        var sync = try add(.copy)
        sync.filters = [SyncFilter(type: .exclude, pattern: "*.tmp")]
        manager.updateScheduledSync(sync)
        try await run(sync, expect: .completed)

        let current = try XCTUnwrap(manager.scheduledSyncs.first { $0.id == sync.id })
        let reportMaybe = await SyncIntegrityService.shared.verify(current)
        let report = try XCTUnwrap(reportMaybe)
        XCTAssertTrue(report.isClean, "a file the sync excludes must not be reported missing: \(report.issues.map(\.path))")
    }

    func testMoveAndBisyncAreRefusedNotFaked() async throws {
        let move = try add(.move), bisync = try add(.bisync)
        let svc = SyncIntegrityService.shared
        let moveReport = await svc.verify(move)
        let bisyncReport = await svc.verify(bisync)
        XCTAssertNil(moveReport)
        XCTAssertNil(bisyncReport)
    }

    func testScheduledIntegrityCheckRunsWhenDueAndAutoRepairs() async throws {
        try await put("src", "a.txt", "alpha")
        try await put("src", "b.txt", "bravo")
        let sync = try add(.copy)
        try await run(sync, expect: .completed)
        try await deleteFile("dst", "b.txt")

        // Due: interval 24h, last check 25h ago, auto-repair on.
        manager.updateMaintenance(syncID: sync.id) {
            $0.integrityCheckEveryHours = 24
            $0.autoRepair = true
            $0.lastIntegrityCheckAt = Date().addingTimeInterval(-25 * 3600)
        }
        let service = SyncIntegrityService.shared
        let before = service.reports(for: sync.id).count
        await service.runDue()

        let reports = service.reports(for: sync.id)
        XCTAssertEqual(reports.count, before + 1, "a due check must run exactly once")
        let report = try XCTUnwrap(reports.first)
        XCTAssertTrue(report.wasScheduled)
        XCTAssertEqual(report.issues.map(\.path), ["b.txt"])
        XCTAssertEqual(report.repairState, .finished, "autoRepair was on")
        XCTAssertTrue(report.isClean)
        try await assertTreesEqual()

        // Stamped, so the next tick does nothing.
        let stored = try XCTUnwrap(manager.scheduledSyncs.first { $0.id == sync.id })
        XCTAssertNotNil(stored.maintenance.lastIntegrityCheckAt)
        XCTAssertFalse(stored.maintenance.integrityCheckDue())
        await service.runDue()
        XCTAssertEqual(service.reports(for: sync.id).count, before + 1, "not due again until the interval passes")
    }

    func testNotDueAndOffSchedulesDoNothing() async throws {
        try await put("src", "a.txt", "alpha")
        let sync = try add(.copy)
        try await run(sync, expect: .completed)
        let service = SyncIntegrityService.shared
        let before = service.reports(for: sync.id).count

        await service.runDue()                                   // maintenance off (default)
        manager.updateMaintenance(syncID: sync.id) {
            $0.integrityCheckEveryHours = 24
            $0.lastIntegrityCheckAt = Date().addingTimeInterval(-3600)   // checked an hour ago
        }
        await service.runDue()
        XCTAssertEqual(service.reports(for: sync.id).count, before)
    }

    /// Collects progress updates from the engine's callback thread.
    private final class ProgressLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [IntegrityProgress] = []
        func add(_ p: IntegrityProgress) { lock.lock(); items.append(p); lock.unlock() }
        var all: [IntegrityProgress] { lock.lock(); defer { lock.unlock() }; return items }
    }

    func testFileCheckCountsFirstThenReportsAgainstAFinalTotal() async throws {
        for i in 1...12 { try await put("src", "dir\(i % 3)/f\(i).txt", "content \(i)") }
        let sync = try add(.copy)
        try await run(sync, expect: .completed)
        UserDefaults.standard.removeObject(forKey: "integrity.lastItemCount.\(sync.id.uuidString)")

        let log = ProgressLog()
        let current = try XCTUnwrap(manager.scheduledSyncs.first { $0.id == sync.id })
        let found = try await SyncIntegrityService.verifyFiles(current) { log.add($0) }
        XCTAssertEqual(found.issues.count, 0)

        let updates = log.all
        XCTAssertFalse(updates.isEmpty)
        XCTAssertEqual(updates.first?.phase, "Counting files", "the count comes before the compare")
        for p in updates where !p.totalIsFinal {
            XCTAssertNil(p.fraction, "a percentage was shown before the total was final: \(p)")
            XCTAssertNil(p.remaining)
        }
        let compare = updates.filter { $0.phase == "Comparing files" }
        for p in compare {
            XCTAssertTrue(p.totalIsFinal)
            XCTAssertEqual(p.total, 12, "the total is the source's real file count, not a counter that grows")
            XCTAssertLessThanOrEqual(p.done, p.total)
        }
        XCTAssertEqual(IntegrityTotalsCache.get(sync.id), 12, "cached for the next run's estimate")
    }

    func testSecondCheckShowsLastCountAsAnEstimateWhileCounting() async throws {
        for i in 1...5 { try await put("src", "g\(i).txt", "x\(i)") }
        let sync = try add(.copy)
        try await run(sync, expect: .completed)
        let current = try XCTUnwrap(manager.scheduledSyncs.first { $0.id == sync.id })
        _ = try await SyncIntegrityService.verifyFiles(current) { _ in }          // primes the cache

        let log = ProgressLog()
        _ = try await SyncIntegrityService.verifyFiles(current) { log.add($0) }
        let counting = try XCTUnwrap(log.all.first { $0.phase == "Counting files" })
        XCTAssertEqual(counting.estimate, 5)
        XCTAssertEqual(counting.estimateLine, "About 5 files last time")
        XCTAssertNil(counting.fraction)
    }

    func testCancellingACheckLeavesNoReportAndNothingBusy() async throws {
        for i in 1...40 { try await put("src", "c\(i).txt", "c\(i)") }
        let sync = try add(.copy)
        try await run(sync, expect: .completed)
        let current = try XCTUnwrap(manager.scheduledSyncs.first { $0.id == sync.id })
        let service = SyncIntegrityService.shared
        let before = service.reports(for: sync.id).count

        let task = Task { await service.verify(current) }
        var waited = 0
        while !service.isBusy(sync.id), waited < 200 { try await Task.sleep(nanoseconds: 5_000_000); waited += 1 }
        service.cancel(sync.id)
        let result = await task.value

        XCTAssertFalse(service.isBusy(sync.id), "cancel must release the sync")
        XCTAssertFalse(service.isCancelling(sync.id))
        if result == nil {
            XCTAssertEqual(service.reports(for: sync.id).count, before, "a cancelled check files no report")
        }
        // And the sync can be checked again straight away.
        let again = await service.verify(current)
        XCTAssertNotNil(again)
        XCTAssertTrue(again?.isClean ?? false)
    }

    // MARK: - Photos Backup destination reading (crypt remote over loopback webdav)

    /// A Photos-shaped backup (years / months / days, sidecars, Edits folders, Live
    /// motion, NFD and upper-case names) on a CRYPT remote: the destination scan must
    /// see every file at its true size and every sidecar, so a healthy backup cannot
    /// read as missing.
    private func writePhotosFixture(count: Int, into base: String) async throws -> [String: Int64] {
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent("photos-fixture-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: stage) }
        var expected: [String: Int64] = [:]            // normalized key → size (media only)
        let fm = FileManager.default
        for i in 0..<count {
            let year = 2019 + i % 5, month = 1 + (i / 5) % 12, day = 1 + (i / 60) % 28
            let folder = String(format: "%04d/%02d/%02d", year, month, day)
            var stem = String(format: "IMG_%05d", i)
            if i % 97 == 0 { stem = "Cafe\u{301}_\(i)" }                 // NFD on disk, like a Mac
            let ext = i % 3 == 0 ? "HEIC" : "JPG"
            let dir = stage.appendingPathComponent(folder)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let size = 5 + i % 40
            try Data(repeating: 0x41, count: size).write(to: dir.appendingPathComponent("\(stem).\(ext)"))
            try Data("{}".utf8).write(to: dir.appendingPathComponent("\(stem).json"))
            expected[DestinationKey.normalize("\(folder)/\(stem).\(ext)")] = Int64(size)
            if i % 7 == 0 {
                try Data(repeating: 0x42, count: 9).write(to: dir.appendingPathComponent("\(stem).MOV"))
                expected[DestinationKey.normalize("\(folder)/\(stem).MOV")] = 9
            }
            if i % 11 == 0 {
                let edits = dir.appendingPathComponent("\(stem) Edits")
                try fm.createDirectory(at: edits, withIntermediateDirectories: true)
                try Data(repeating: 0x43, count: 12).write(to: edits.appendingPathComponent("FullSizeRender.\(ext)"))
                expected[DestinationKey.normalize("\(folder)/\(stem) Edits/FullSizeRender.\(ext)")] = 12
            }
        }
        _ = try await rc("sync/copy", ["srcFs": stage.path, "dstFs": "qa_crypt:\(base)",
                                  "_config": ["Transfers": 8, "Checkers": 8]], timeout: 900)
        return expected
    }

    func testPhotosDestinationScanSeesAHealthyCryptBackupExactly() async throws {
        let base = "photos-\(UUID().uuidString.prefix(6))/Photos — Stronghold"
        let expected = try await writePhotosFixture(count: 700, into: base)
        let manager = PhotosBackupManager.shared

        let foundScan = await manager.scanRemoteDestinationFiles(remote: "qa_crypt", path: base)
        let found = try XCTUnwrap(foundScan)
        let media = found.filter { !DestinationSidecarKey.isMarker($0.key) }
        XCTAssertEqual(Set(media.keys), Set(expected.keys), "scan and the written backup disagree on which files exist")
        for (key, size) in expected { XCTAssertEqual(media[key]?.fileSize, size, "size of \(key)") }
        let sidecars = found.keys.filter(DestinationSidecarKey.isMarker)
        XCTAssertEqual(sidecars.count, 700, "every sidecar is seen")
        // Lookup spelled the way PhotoKit spells it (NFC) finds the NFD-written file.
        let probe = DestinationKey.normalize("2019/01/01/Caf\u{E9}_0.HEIC")
        XCTAssertNotNil(found[probe], "NFC lookup must find an NFD-written name")

        // The month-scoped read (used to re-check repaired items) agrees with the full scan.
        let months = ["2019/01", "2021/06", "2023/12", "2030/01"]      // last one does not exist
        let scopedScan = await manager.scanRemoteMonths(remote: "qa_crypt", path: base, months: months)
        let scoped = try XCTUnwrap(scopedScan)
        let want = found.filter { key, _ in
            let k = key.hasPrefix(DestinationSidecarKey.prefix) ? String(key.dropFirst(DestinationSidecarKey.prefix.count)) : key
            return months.contains { k.hasPrefix($0.lowercased() + "/") }
        }
        XCTAssertEqual(Set(scoped.keys), Set(want.keys))
        XCTAssertFalse(scoped.isEmpty)

        // Break exactly three things; a read of the backup reflects exactly those.
        let victim = try XCTUnwrap(media.values.first { $0.relativePath.hasSuffix("IMG_00001.JPG") })
        _ = try await rc("operations/deletefile", ["fs": "qa_crypt:\(base)", "remote": victim.relativePath])
        let againScan = await manager.scanRemoteDestinationFiles(remote: "qa_crypt", path: base)
        let again = try XCTUnwrap(againScan)
        XCTAssertEqual(Set(again.keys).symmetricDifference(Set(found.keys)).count, 1)
        XCTAssertNil(again[DestinationKey.normalize(victim.relativePath)])
    }

    func testPhotosDestinationScanFailsLoudlyInsteadOfReadingAnUnreadableYearAsEmpty() async throws {
        // A remote that does not exist cannot be read: the scan must say so (nil), never return
        // an empty backup that would make every photo look missing.
        let result = await PhotosBackupManager.shared.scanRemoteDestinationFiles(remote: "qa_no_such_remote", path: "x")
        XCTAssertNil(result)
    }

    // MARK: - Driving the manager

    private func add(_ type: ScheduledSync.SyncType) throws -> ScheduledSync {
        let sync = ScheduledSync(
            name: "QA \(root) \(type.rawValue)",
            sourcePath: root, sourceRemote: "qa_src",
            destinationPath: root, destinationRemote: "qa_dst",
            syncType: type, triggers: [],
            notifyOnSuccess: false, notifyOnFailure: false)
        manager.addScheduledSync(sync)
        created.append(sync)
        return sync
    }

    /// Runs the sync through the real manager and waits (bounded) for the run's Task.
    private func run(_ sync: ScheduledSync, expect: ScheduledSync.SyncStatus,
                     timeout: TimeInterval = 120, file: StaticString = #filePath, line: UInt = #line) async throws {
        // Run the CURRENT stored copy: the manager flips flags (bisyncInitialized…) between runs.
        let current = manager.scheduledSyncs.first { $0.id == sync.id } ?? sync
        manager.executeSyncManually(current)
        let task = try XCTUnwrap(manager.runningTaskForTesting(sync.id), "no Task installed for the run", file: file, line: line)
        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await task.value; return true }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if !finished {
            task.cancel()
            XCTFail("sync '\(sync.name)' did not finish within \(Int(timeout))s", file: file, line: line)
            return
        }
        let stored = manager.scheduledSyncs.first { $0.id == sync.id }
        XCTAssertEqual(stored?.lastRunStatus, expect,
                       "run ended \(String(describing: stored?.lastRunStatus)): \(stored?.lastRunError ?? "")",
                       file: file, line: line)
    }


    /// Waits (bounded) for the Task a launch installed for `sync`, whatever triggered it.
    private func awaitInstalledRun(_ sync: ScheduledSync, timeout: TimeInterval = 120,
                                   file: StaticString = #filePath, line: UInt = #line) async throws {
        let task = try XCTUnwrap(manager.runningTaskForTesting(sync.id), "no Task installed for the run", file: file, line: line)
        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await task.value; return true }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1e9)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if !finished {
            task.cancel()
            XCTFail("run of '\(sync.name)' did not finish within \(Int(timeout))s", file: file, line: line)
        }
    }

    /// A local source folder inside this identity's own container (the QA
    /// daemon is not sandboxed, so it reads it directly).
    private func makeLocalSource() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("esqa-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        localDirs.append(url)
        return url
    }

    private func writeLocal(_ base: URL, _ relative: String, _ content: String) throws {
        let url = base.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    // MARK: - Ground truth (alias remotes straight onto the served directories)

    private func disk(_ side: String) -> String { side == "src" ? "qa_src_disk:" : "qa_dst_disk:" }

    private func put(_ side: String, _ path: String, _ content: String) async throws {
        let full = "\(root)/\(path)"
        let dir = (full as NSString).deletingLastPathComponent
        _ = try await rc("operations/mkdir", ["fs": disk(side), "remote": dir])
        try await upload(fs: disk(side) + dir, name: (full as NSString).lastPathComponent, data: Data(content.utf8))
    }

    /// Like `put`, but `path` is relative to the backend root rather than this test's root.
    private func putRaw(_ side: String, _ path: String, _ content: String) async throws {
        let dir = (path as NSString).deletingLastPathComponent
        _ = try await rc("operations/mkdir", ["fs": disk(side), "remote": dir])
        try await upload(fs: disk(side) + dir, name: (path as NSString).lastPathComponent, data: Data(content.utf8))
    }

    private func deleteFile(_ side: String, _ path: String) async throws {
        _ = try await rc("operations/deletefile", ["fs": disk(side), "remote": "\(root)/\(path)"])
    }

    private func cat(_ side: String, _ path: String) async throws -> String {
        // rcd --rc-serve: GET /[remote:path]/file returns the bytes.
        let escaped = "[\(disk(side))]/\(root)/\(path)".addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
        let (data, response) = try await URLSession.shared.data(from: URL(string: escaped, relativeTo: Self.qaRC)!)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "GET \(escaped)")
        return String(decoding: data, as: UTF8.self)
    }

    struct Entry: Equatable { let size: Int64; let md5: String? }

    /// Recursive listing of one side: relative path → size + md5, files only.
    private func tree(_ side: String) async throws -> [String: Entry] {
        try await tree(side, at: root)
    }

    /// Recursive listing under `base` (relative to the backend root); empty when it doesn't exist.
    private func tree(_ side: String, at base: String) async throws -> [String: Entry] {
        let root = base
        let out: [String: Any]
        do {
            out = try await rc("operations/list", [
                "fs": disk(side), "remote": root,
                "opt": ["recurse": true, "filesOnly": true, "showHash": true, "hashTypes": ["md5"]],
            ])
        } catch let error as NSError where "\(error.localizedDescription)".contains("directory not found") {
            return [:]
        }
        var result: [String: Entry] = [:]
        for item in out["list"] as? [[String: Any]] ?? [] {
            guard let path = item["Path"] as? String else { continue }
            let rel = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
            result[rel] = Entry(size: (item["Size"] as? NSNumber)?.int64Value ?? -1,
                                md5: (item["Hashes"] as? [String: String])?["md5"])
        }
        return result
    }

    private func assertTreesEqual(file: StaticString = #filePath, line: UInt = #line) async throws {
        let a = try await tree("src"), b = try await tree("dst")
        XCTAssertFalse(a.isEmpty, "source side is empty — fixture never landed", file: file, line: line)
        XCTAssertEqual(a, b, "source and destination differ:\n src \(a.keys.sorted())\n dst \(b.keys.sorted())", file: file, line: line)
        XCTAssertTrue(b.keys.allSatisfy { !$0.hasSuffix(".partial") }, "stray partial upload left behind", file: file, line: line)
    }

    // MARK: - RC plumbing (the QA daemon, not the app's own server)

    @discardableResult
    private func rc(_ endpoint: String, _ body: [String: Any], timeout: TimeInterval = 30) async throws -> [String: Any] {
        var request = URLRequest(url: Self.qaRC.appendingPathComponent(endpoint))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "SyncEngineQA", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "\(endpoint): \(json["error"] ?? String(decoding: data, as: UTF8.self))"])
        }
        return json
    }

    /// `operations/uploadfile` — multipart upload straight into a directory Fs.
    private func upload(fs: String, name: String, data: Data) async throws {
        var comps = URLComponents(url: Self.qaRC.appendingPathComponent("operations/uploadfile"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "fs", value: fs), URLQueryItem(name: "remote", value: "")]
        var request = URLRequest(url: comps.url!)
        request.httpMethod = "POST"
        let boundary = "esqa-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file0\"; filename=\"\(name)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body
        let (respData, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "SyncEngineQA", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "uploadfile \(fs)\(name): \(String(decoding: respData, as: UTF8.self))"])
        }
    }
}
#endif
