//
//  BackupRunRecorderTests.swift
//  EnterSpaceTests
//
//  The recorder end to end — `begin` / `finish` / `abort` /
//  `rebuildCatalogFromDestination` — against a LOCAL destination in a temp
//  directory and a throwaway catalog, so every byte it writes is ours:
//
//    * the live tree is enumerated from disk (hidden files, i.e. our own
//      `.enterspace/` bookkeeping, are not backup content);
//    * a run that moved nothing inside the refresh window carries the
//      previous tree forward instead of re-walking the destination, and a
//      carried tree behind a run that DID move files is never `.full`;
//    * a destination that has gone missing, or that comes back empty after
//      holding files, is recorded `.partial` — never as a complete listing
//      of an empty destination (the chain that produced zero-entry runs);
//    * the dated backup dir is recorded as the run's versioned half;
//    * an aborted run still leaves a row and a manifest copy;
//    * the manifest copies at the destination rebuild a fresh catalog.
//
//  `BackupRunRecorder.catalogOverrideForTesting` keeps all of it off the
//  shared App Group catalog — the macos-unit host is the production
//  identity, and the owner's real catalog must never see a test run.
//

import XCTest
@testable import EnterSpace

@MainActor
final class BackupRunRecorderTests: XCTestCase {

    private let kek: EncryptedSQLiteKEKSource = .rotatingPassword { "backup-run-recorder-test-password" }
    private var tempDir: URL!
    private var destination: URL!
    private var catalog: BackupCatalog!
    private let recorder = BackupRunRecorder.shared
    /// Recent on purpose: the catalog's retention pass (detached, after every
    /// recorded run) drops run summaries older than 90 days, and a fixed epoch
    /// would age these runs out from under the assertions.
    private let t0 = Date().addingTimeInterval(-2 * 86_400)

    override func setUp() async throws {
        try await super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BackupRunRecorderTests-\(UUID().uuidString)", isDirectory: true)
        destination = tempDir.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        catalog = try BackupCatalog(at: tempDir.appendingPathComponent("catalog.sqlite"), kekSource: kek)
        BackupRunRecorder.catalogOverrideForTesting = catalog
        XCTAssertTrue(BackupRunRecorder.catalog() === catalog, "the recorder must not reach the shared catalog")
    }

    override func tearDown() async throws {
        BackupRunRecorder.catalogOverrideForTesting = nil
        catalog = nil
        try? FileManager.default.removeItem(at: tempDir)
        try await super.tearDown()
    }

    // MARK: - Hermeticity

    /// A run can finish after a test's teardown cleared the override, because the
    /// manager closes a run out from a detached task. It must not fall through to
    /// the owner's real App Group catalog.
    func testATestHostNeverOpensTheRealCatalog() {
        BackupRunRecorder.catalogOverrideForTesting = nil
        XCTAssertNil(BackupRunRecorder.catalog())
    }

    // MARK: - Retention coalescing

    /// Backups finishing together used to start one detached sweep EACH, all
    /// queued on the catalog's single lock. Requests that arrive while a pass
    /// runs must collapse into one more pass, not one each.
    func testOverlappingRetentionRequestsCollapseIntoOneExtraPass() async throws {
        let before = recorder.retentionPassesStarted
        for _ in 0..<12 { recorder.enforceCatalogRetention(catalog: catalog, syncID: UUID()) }
        let deadline = Date().addingTimeInterval(30)
        while recorder.retentionPassActive && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(recorder.retentionPassActive, "the pass must finish")
        let started = recorder.retentionPassesStarted - before
        XCTAssertGreaterThanOrEqual(started, 1)
        XCTAssertLessThanOrEqual(started, 2, "12 overlapping requests must cost at most one extra pass, got \(started)")
    }

    // MARK: - Helpers

    private func makeSync(backupDir: String? = nil) -> ScheduledSync {
        ScheduledSync(name: "Recorder \(UUID().uuidString.prefix(6))",
                      sourcePath: "/Users/x/Documents", sourceRemote: nil,
                      destinationPath: destination.path, destinationRemote: nil,
                      syncType: .sync, triggers: [],
                      backupDirEnabled: backupDir != nil, backupDirPath: backupDir)
    }

    private func write(_ relative: String, _ content: String = "x", under root: URL? = nil) throws {
        let url = (root ?? destination).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url)
    }

    @discardableResult
    private func finish(_ sync: ScheduledSync, at start: Date, transferred: Int = 0,
                        outcome: BackupManifest.Outcome = .completed) async -> BackupRunSummary? {
        let runID = recorder.begin(sync: sync, startedAt: start)
        await recorder.finish(runID: runID, sync: sync, startedAt: start,
                              finishedAt: start.addingTimeInterval(60), outcome: outcome,
                              stats: BackupManifest.Stats(filesTransferred: transferred))
        return catalog.latestRun(syncID: sync.id)
    }

    /// `finish`, then the run it recorded (XCTUnwrap's autoclosure can't await).
    @discardableResult
    private func finishRun(_ sync: ScheduledSync, at start: Date, transferred: Int = 0,
                           outcome: BackupManifest.Outcome = .completed,
                           file: StaticString = #filePath, line: UInt = #line) async throws -> BackupRunSummary {
        let run = await finish(sync, at: start, transferred: transferred, outcome: outcome)
        return try XCTUnwrap(run, "no run recorded", file: file, line: line)
    }

    private func manifestCopies(for sync: ScheduledSync) -> [String] {
        let dir = destination.appendingPathComponent(BackupManifestCodec.destinationDirectory(syncID: sync.id))
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    // MARK: - Live tree

    func testFirstRunEnumeratesTheLocalDestinationAndSkipsHiddenFiles() async throws {
        try write("a.txt", "alpha")
        try write("nested/deeper/b.txt", "bravo!")
        try write(".DS_Store")
        try write(".enterspace/manifests/old.json.deflate")
        let sync = makeSync()

        let run = try await finishRun(sync, at: t0, transferred: 2)
        XCTAssertEqual(run.outcome, .completed)
        XCTAssertEqual(run.treeCoverage, .full)
        XCTAssertEqual(run.liveEntryCount, 2)
        XCTAssertEqual(run.stats.filesTransferred, 2)
        XCTAssertEqual(run.destinationFs, destination.path)
        XCTAssertNil(run.backupDirFs)
        XCTAssertEqual(recorder.lastLiveTreeSource, .enumerated(entries: 2, complete: true))

        let live = catalog.allEntries(runID: run.runID, kind: .live)
        XCTAssertEqual(Set(live.map(\.path)), ["a.txt", "nested/deeper/b.txt"])
        XCTAssertEqual(live.first { $0.path == "nested/deeper/b.txt" }?.size, 6)

        // And the portable half: a manifest copy at the destination that decodes to this run.
        let copies = manifestCopies(for: sync)
        XCTAssertEqual(copies, [BackupManifestCodec.destinationFileName(runID: run.runID)])
        let data = try Data(contentsOf: destination
            .appendingPathComponent(BackupManifestCodec.destinationPath(syncID: sync.id, runID: run.runID)))
        let decoded = try XCTUnwrap(BackupManifestCodec.decode(data))
        XCTAssertEqual(decoded.runID, run.runID)
        XCTAssertEqual(decoded.liveEntries.count, 2)
    }

    func testAQuietRunInsideTheRefreshWindowCarriesTheTreeForward() async throws {
        try write("a.txt")
        try write("b.txt")
        let sync = makeSync()
        let first = try await finishRun(sync, at: t0)

        // A new file appears, but nothing transferred and the tree is fresh:
        // the recorder must NOT re-walk (it would see 3).
        try write("c.txt")
        let second = try await finishRun(sync, at: t0.addingTimeInterval(3600))
        XCTAssertNotEqual(second.runID, first.runID)
        XCTAssertEqual(recorder.lastLiveTreeSource, .carriedForward(from: first.runID, rows: 2))
        XCTAssertEqual(second.liveEntryCount, 2)
        XCTAssertEqual(second.treeCoverage, .full, "an unchanged destination inherits the source run's coverage")
    }

    func testACarriedTreeBehindATransferringRunIsOnlyPartial() async throws {
        try write("a.txt")
        let sync = makeSync()
        let first = try await finishRun(sync, at: t0)
        let second = try await finishRun(sync, at: t0.addingTimeInterval(600), transferred: 5)
        XCTAssertEqual(recorder.lastLiveTreeSource, .carriedForward(from: first.runID, rows: 1))
        XCTAssertEqual(second.treeCoverage, .partial,
                       "this run changed the destination, so the carried picture is provably behind it")
    }

    func testAStaleTreeIsReEnumerated() async throws {
        try write("a.txt")
        let sync = makeSync()
        try await finishRun(sync, at: t0)
        try write("b.txt")
        let later = t0.addingTimeInterval(BackupRunRecorder.liveTreeRefreshInterval + 120)
        let second = try await finishRun(sync, at: later)
        XCTAssertEqual(recorder.lastLiveTreeSource, .enumerated(entries: 2, complete: true))
        XCTAssertEqual(second.liveEntryCount, 2)
        XCTAssertEqual(second.treeCoverage, .full)
    }

    /// The defect this subsystem exists to catch: a destination that listed
    /// files yesterday and lists nothing today is a listing that failed, not
    /// an empty backup.
    func testAnEmptyListingAfterAPopulatedOneIsPartialNotFull() async throws {
        try write("a.txt")
        try write("b.txt")
        let sync = makeSync()
        try await finishRun(sync, at: t0)
        for name in ["a.txt", "b.txt"] {
            try FileManager.default.removeItem(at: destination.appendingPathComponent(name))
        }
        let later = t0.addingTimeInterval(BackupRunRecorder.liveTreeRefreshInterval + 120)
        let second = try await finishRun(sync, at: later)
        XCTAssertEqual(recorder.lastLiveTreeSource, .enumerated(entries: 0, complete: true))
        XCTAssertEqual(second.liveEntryCount, 0)
        XCTAssertEqual(second.treeCoverage, .partial)
    }

    /// A destination that has never held anything really is empty.
    func testAnEmptyFirstListingIsAFullListing() async throws {
        let sync = makeSync()
        let run = try await finishRun(sync, at: t0)
        XCTAssertEqual(run.treeCoverage, .full)
        XCTAssertEqual(run.liveEntryCount, 0)
    }

    /// An unplugged drive: the root is simply gone. `FileManager.enumerator`
    /// would happily enumerate nothing; the recorder must say "incomplete".
    func testAMissingLocalDestinationIsRecordedAsPartial() async throws {
        try FileManager.default.removeItem(at: destination)
        let sync = makeSync()
        let run = try await finishRun(sync, at: t0, outcome: .failed)
        XCTAssertEqual(recorder.lastLiveTreeSource, .enumerated(entries: 0, complete: false))
        XCTAssertEqual(run.treeCoverage, .partial)
        XCTAssertEqual(run.outcome, .failed)
    }

    // MARK: - Versioned half

    func testTheDatedBackupDirIsRecordedAsTheVersionedHalf() async throws {
        let versions = tempDir.appendingPathComponent("Versions", isDirectory: true).path
        let sync = makeSync(backupDir: versions)
        try write("a.txt", "current")

        // What rclone's --backup-dir would have left for THIS run's instant.
        let dated = try XCTUnwrap(sync.getFullBackupDirPath(forDate: t0))
        try write("a.txt", "the replaced version", under: URL(fileURLWithPath: dated))
        try write("gone/deleted.txt", "the deleted file", under: URL(fileURLWithPath: dated))
        // A different instant's snapshot is not this run's.
        let other = try XCTUnwrap(sync.getFullBackupDirPath(forDate: t0.addingTimeInterval(-86_400)))
        try write("old.txt", under: URL(fileURLWithPath: other))

        let run = try await finishRun(sync, at: t0, transferred: 1)
        XCTAssertEqual(run.backupDirFs, dated)
        XCTAssertEqual(run.versionedEntryCount, 2)
        let versioned = catalog.allEntries(runID: run.runID, kind: .versioned)
        XCTAssertEqual(Set(versioned.map(\.path)), ["a.txt", "gone/deleted.txt"])
    }

    // MARK: - Aborted runs

    func testAnAbortedRunLeavesARowAndAManifestCopy() async throws {
        try write("a.txt")
        let sync = makeSync()
        await recorder.abort(sync: sync, startedAt: t0, reason: "Backup stopped for safety: the source is empty")

        let run = try XCTUnwrap(catalog.latestRun(syncID: sync.id))
        XCTAssertEqual(run.outcome, .aborted)
        XCTAssertEqual(run.treeCoverage, .none, "an aborted run took no listing")
        XCTAssertEqual(run.liveEntryCount, 0)
        XCTAssertEqual(run.stats.abortReason, "Backup stopped for safety: the source is empty")
        XCTAssertEqual(manifestCopies(for: sync).count, 1)
    }

    /// An aborted run is not a tree to inherit: the next run enumerates.
    func testARunAfterAnAbortStillEnumerates() async throws {
        try write("a.txt")
        let sync = makeSync()
        await recorder.abort(sync: sync, startedAt: t0, reason: "Cancelled.")
        await finish(sync, at: t0.addingTimeInterval(60))
        XCTAssertEqual(recorder.lastLiveTreeSource, .enumerated(entries: 1, complete: true))
        // `abort` stamps its finish time from the real clock, so it sorts after
        // the fixed-date run; pick the completed one explicitly.
        let run = try XCTUnwrap(catalog.runs(syncID: sync.id).first { $0.outcome == .completed })
        XCTAssertEqual(run.treeCoverage, .full)
    }

    /// `aborted` outcome through `finish` never walks the destination.
    func testFinishWithAnAbortedOutcomeTakesNoListing() async throws {
        try write("a.txt")
        let sync = makeSync()
        let run = try await finishRun(sync, at: t0, outcome: .aborted)
        XCTAssertEqual(run.treeCoverage, .none)
        XCTAssertEqual(run.liveEntryCount, 0)
    }

    // MARK: - begin / finish bookkeeping

    /// A run ID the recorder has forgotten (crash, or evicted from the
    /// bounded in-flight map) still closes out: the backup dir is re-derived
    /// from the run's start instant, which is the same string rclone used.
    func testForgottenRunIDsStillRecordTheSameBackupDir() async throws {
        let versions = tempDir.appendingPathComponent("Versions", isDirectory: true).path
        let sync = makeSync(backupDir: versions)
        let firstID = recorder.begin(sync: sync, startedAt: t0)
        // Push the first entry out of the 64-entry in-flight map.
        for i in 1...70 { _ = recorder.begin(sync: sync, startedAt: t0.addingTimeInterval(TimeInterval(i))) }

        await recorder.finish(runID: firstID, sync: sync, startedAt: t0,
                              finishedAt: t0.addingTimeInterval(5), outcome: .completed,
                              stats: BackupManifest.Stats())
        let run = try XCTUnwrap(catalog.latestRun(syncID: sync.id))
        XCTAssertEqual(run.backupDirFs, sync.backupDirFsString(forDate: t0))

        // An unknown ID behaves the same.
        await recorder.finish(runID: UUID(), sync: sync, startedAt: t0.addingTimeInterval(100),
                              finishedAt: t0.addingTimeInterval(160), outcome: .completed,
                              stats: BackupManifest.Stats())
        XCTAssertEqual(catalog.runs(syncID: sync.id).count, 2)
    }

    // MARK: - Portability

    /// A fresh Mac: the catalog is empty, the destination holds years of
    /// manifest copies. Rebuild reads them back; anything that is not a
    /// manifest copy is ignored.
    func testTheDestinationsManifestCopiesRebuildAFreshCatalog() async throws {
        try write("a.txt")
        let sync = makeSync()
        try await finishRun(sync, at: t0)
        try await finishRun(sync, at: t0.addingTimeInterval(3600), transferred: 1)
        await recorder.abort(sync: sync, startedAt: t0.addingTimeInterval(7200), reason: "Cancelled.")
        let copiesDir = destination.appendingPathComponent(BackupManifestCodec.destinationDirectory(syncID: sync.id))
        try Data("not a manifest".utf8).write(to: copiesDir.appendingPathComponent("notes.txt"))
        try Data("garbage".utf8).write(to: copiesDir.appendingPathComponent("\(UUID().uuidString).json.deflate"))

        let fresh = try BackupCatalog(at: tempDir.appendingPathComponent("fresh.sqlite"), kekSource: kek)
        BackupRunRecorder.catalogOverrideForTesting = fresh
        let imported = await recorder.rebuildCatalogFromDestination(sync: sync)
        XCTAssertEqual(imported, 3, "two finished runs and one abort; the stray files are skipped")
        XCTAssertEqual(fresh.runs(syncID: sync.id).count, 3)
        XCTAssertEqual(Set(fresh.runs(syncID: sync.id).map(\.runID)), Set(catalog.runs(syncID: sync.id).map(\.runID)))
    }

    /// The launch-time repair must not re-write history the catalog already
    /// holds. `record` replaces a run wholesale, so re-importing every manifest
    /// of a long history pinned the main thread in SQLite (a beachball at ~97%
    /// CPU and several GB). Runs already recorded are skipped, not re-imported.
    func testRebuildSkipsRunsTheCatalogAlreadyHolds() async throws {
        try write("a.txt")
        let sync = makeSync()
        try await finishRun(sync, at: t0)
        try await finishRun(sync, at: t0.addingTimeInterval(3600), transferred: 1)
        XCTAssertEqual(catalog.runs(syncID: sync.id).count, 2)

        // Same catalog the runs were recorded into: nothing new to import.
        let imported = await recorder.rebuildCatalogFromDestination(sync: sync)
        XCTAssertEqual(imported, 0, "both runs are already in the catalog")
        XCTAssertEqual(catalog.runs(syncID: sync.id).count, 2)

        // A catalog missing one of them imports exactly that one.
        let partial = try BackupCatalog(at: tempDir.appendingPathComponent("partial.sqlite"), kekSource: kek)
        let first = try XCTUnwrap(catalog.runs(syncID: sync.id).min { $0.startedAt < $1.startedAt })
        let dir = destination.appendingPathComponent(BackupManifestCodec.destinationDirectory(syncID: sync.id))
        let data = try Data(contentsOf: dir.appendingPathComponent(BackupManifestCodec.destinationFileName(runID: first.runID)))
        XCTAssertTrue(partial.record(try XCTUnwrap(BackupManifestCodec.decode(data))))
        BackupRunRecorder.catalogOverrideForTesting = partial
        let rest = await recorder.rebuildCatalogFromDestination(sync: sync)
        XCTAssertEqual(rest, 1, "only the run the catalog lacked")
        XCTAssertEqual(partial.runs(syncID: sync.id).count, 2)
    }

    /// Before the own-state rule, each `sync` moved the previous runs'
    /// manifests into its dated backup dir, so the destination held only the
    /// newest. A rebuild must find the displaced ones and put them back.
    func testRebuildRecoversManifestsDisplacedIntoTheBackupDirs() async throws {
        let versions = tempDir.appendingPathComponent("Versions", isDirectory: true).path
        let sync = makeSync(backupDir: versions)
        try write("a.txt")
        try await finishRun(sync, at: t0)
        try await finishRun(sync, at: t0.addingTimeInterval(3600), transferred: 1)
        try await finishRun(sync, at: t0.addingTimeInterval(7200), transferred: 1)
        XCTAssertEqual(manifestCopies(for: sync).count, 3)

        // What the bug did: the 2nd run displaced run 1's copy, the 3rd run run 2's.
        let fm = FileManager.default
        let copies = destination.appendingPathComponent(BackupManifestCodec.destinationDirectory(syncID: sync.id))
        let names = manifestCopies(for: sync)
        let byRun = Dictionary(uniqueKeysWithValues: catalog.runs(syncID: sync.id).map {
            (BackupManifestCodec.destinationFileName(runID: $0.runID), $0.startedAt) })
        // The catalog keeps whole seconds, so pick the newest by maximum, not
        // by comparing against the fractional instants the runs started at.
        let newest = try XCTUnwrap(byRun.max { $0.value < $1.value }?.key)
        for name in names {
            let started = try XCTUnwrap(byRun[name])
            guard name != newest else { continue } // the newest record stays
            let displacedBy = started.addingTimeInterval(3600)
            let dated = try XCTUnwrap(sync.getFullBackupDirPath(forDate: displacedBy))
            let target = URL(fileURLWithPath: dated)
                .appendingPathComponent(BackupManifestCodec.destinationDirectory(syncID: sync.id))
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try fm.moveItem(at: copies.appendingPathComponent(name), to: target.appendingPathComponent(name))
        }
        XCTAssertEqual(manifestCopies(for: sync).count, 1, "the destination as the bug left it")

        let fresh = try BackupCatalog(at: tempDir.appendingPathComponent("fresh.sqlite"), kekSource: kek)
        BackupRunRecorder.catalogOverrideForTesting = fresh
        let imported = await recorder.rebuildCatalogFromDestination(sync: sync)
        XCTAssertEqual(imported, 3, "all three runs, two of them recovered from version history")
        XCTAssertEqual(manifestCopies(for: sync).count, 3, "copies are put back at the destination")
    }

    /// `--delete-excluded` still displaces our files (rclone has no protect
    /// rule). The run that did it puts them back when it finishes.
    func testAFinishingRunRecoversManifestsItDisplaced() async throws {
        let versions = tempDir.appendingPathComponent("Versions", isDirectory: true).path
        let sync = makeSync(backupDir: versions)
        try write("a.txt")
        try await finishRun(sync, at: t0)
        let name = try XCTUnwrap(manifestCopies(for: sync).first)
        let start = t0.addingTimeInterval(3600)
        let dated = try XCTUnwrap(sync.getFullBackupDirPath(forDate: start))
        let fm = FileManager.default
        let target = URL(fileURLWithPath: dated).appendingPathComponent(BackupManifestCodec.destinationDirectory(syncID: sync.id))
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try fm.moveItem(at: destination.appendingPathComponent(BackupManifestCodec.destinationDirectory(syncID: sync.id))
                            .appendingPathComponent(name), to: target.appendingPathComponent(name))

        try await finishRun(sync, at: start, transferred: 1)
        XCTAssertEqual(manifestCopies(for: sync).count, 2, "the displaced copy is back, beside the new run's")
        XCTAssertTrue(fm.fileExists(atPath: target.appendingPathComponent(name).path), "copied, never moved")
    }

    /// The automatic repair at launch: once per sync, puts displaced records
    /// back, imports what the catalog lacks, and is not repeated. A
    /// destination that can't be reached is left for a later launch.
    func testLaunchRepairRunsOncePerSyncAndWaitsForAnUnreachableDestination() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "BackupRunRecorderTests-\(UUID().uuidString)"))
        recorder.repairDefaults = defaults
        defer { recorder.repairDefaults = .standard }
        let versions = tempDir.appendingPathComponent("Versions", isDirectory: true).path
        let sync = makeSync(backupDir: versions)
        try write("a.txt")
        try await finishRun(sync, at: t0)
        try await finishRun(sync, at: t0.addingTimeInterval(3600), transferred: 1)

        // Displace the older record, as the bug did.
        let fm = FileManager.default
        let copies = destination.appendingPathComponent(BackupManifestCodec.destinationDirectory(syncID: sync.id))
        let oldest = try XCTUnwrap(catalog.runs(syncID: sync.id).min { $0.startedAt < $1.startedAt })
        let name = BackupManifestCodec.destinationFileName(runID: oldest.runID)
        let dated = try XCTUnwrap(sync.getFullBackupDirPath(forDate: t0.addingTimeInterval(3600)))
        let target = URL(fileURLWithPath: dated).appendingPathComponent(BackupManifestCodec.destinationDirectory(syncID: sync.id))
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try fm.moveItem(at: copies.appendingPathComponent(name), to: target.appendingPathComponent(name))

        // A destination that isn't there (an unplugged drive): wait, don't mark done.
        var unplugged = makeSync(backupDir: versions)
        unplugged.destinationPath = tempDir.appendingPathComponent("NotMounted").path

        let fresh = try BackupCatalog(at: tempDir.appendingPathComponent("fresh.sqlite"), kekSource: kek)
        BackupRunRecorder.catalogOverrideForTesting = fresh
        let imported = await recorder.repairDisplacedHistoryIfNeeded(syncs: [sync, unplugged])
        XCTAssertEqual(imported, 2, "both runs, one recovered from version history, reach a fresh catalog")
        XCTAssertEqual(manifestCopies(for: sync).count, 2, "the displaced record is back at the destination")
        XCTAssertTrue(defaults.bool(forKey: BackupRunRecorder.historyRepairKey(sync.id)))
        XCTAssertFalse(defaults.bool(forKey: BackupRunRecorder.historyRepairKey(unplugged.id)),
                       "an unreachable destination is retried on a later launch")

        // Once done, a launch does nothing more for it.
        try fm.removeItem(at: copies.appendingPathComponent(name))
        let again = await recorder.repairDisplacedHistoryIfNeeded(syncs: [sync])
        XCTAssertEqual(again, 0)
        XCTAssertEqual(manifestCopies(for: sync).count, 1, "not repeated once marked done")
    }

    func testRebuildOfADestinationWithNoHistoryImportsNothing() async {
        let sync = makeSync()
        let imported = await recorder.rebuildCatalogFromDestination(sync: sync)
        XCTAssertEqual(imported, 0)
        XCTAssertTrue(catalog.runs(syncID: sync.id).isEmpty)
    }

    // MARK: - fs strings

    func testFsStringsForLocalAndRemoteEnds() {
        var sync = makeSync(backupDir: ".previous-versions")
        sync.sourceRemote = "pcloud"
        sync.sourcePath = "Photos"
        sync.destinationRemote = "nas"
        sync.destinationPath = "Backup/Photos"
        XCTAssertEqual(sync.sourceFsString, "pcloud:Photos")
        XCTAssertEqual(sync.destinationFsString, "nas:Backup/Photos")
        XCTAssertEqual(sync.backupDirBaseFsString, "nas:.previous-versions")
        let dated = sync.backupDirFsString(forDate: t0)
        XCTAssertEqual(dated, "nas:" + (sync.getFullBackupDirPath(forDate: t0) ?? "?"))

        sync.backupDirEnabled = false
        XCTAssertNil(sync.backupDirFsString(forDate: t0))
        XCTAssertNil(sync.backupDirBaseFsString)
    }
}
