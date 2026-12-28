//
//  BackupCatalogTests.swift
//  EnterSpaceTests
//
//  The catalog is the substrate the whole recovery story stands on, so these
//  tests care about the guarantees rather than the SQL:
//    - `record` is one transaction and idempotent on runID,
//    - `earliestVersionAfter` returns the EARLIEST displacement (restoring the
//      latest one silently hands the user the wrong bytes),
//    - `knownChildPaths` unions the level across ALL runs, including paths that
//      exist in no live tree,
//    - directories are synthesised, so a subtree is reachable from the root,
//    - `markPruned` keeps the row and flips presence — it never goes silent,
//    - `compact` refuses to drop a run that is the only record of a path,
//    - everything survives a close/reopen, encrypted at rest.
//
//  Runs against per-test temp directories with a fixed-string KEK provider, so
//  no Keychain, no App Group container, no network — same pattern as
//  OfflinePinTests / WatchSyncTests.
//

import XCTest
import SQLite3
@testable import EnterSpace

final class BackupCatalogTests: XCTestCase {

    private var tempDir: URL!
    private let kek: EncryptedSQLiteKEKSource = .rotatingPassword { "backup-catalog-test-password" }

    /// A fixed epoch so every assertion in the file talks about the same clock.
    private let day0 = Date(timeIntervalSince1970: 1_770_000_000)
    private func day(_ n: Int) -> Date { day0.addingTimeInterval(TimeInterval(n) * 86_400) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BackupCatalogTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makeCatalog(named name: String = "catalog.sqlite") throws -> BackupCatalog {
        try BackupCatalog(at: tempDir.appendingPathComponent(name), kekSource: kek)
    }

    private func entry(_ path: String, size: Int64 = 100, mod: Date,
                       presence: BackupManifest.Presence = .present) -> BackupManifest.Entry {
        BackupManifest.Entry(path: path, size: size, modTime: mod, presence: presence)
    }

    private func manifest(
        syncID: UUID,
        runID: UUID = UUID(),
        started: Date,
        finished: Date,
        backupDirFs: String? = nil,
        live: [BackupManifest.Entry] = [],
        versioned: [BackupManifest.Entry] = [],
        coverage: BackupManifest.TreeCoverage = .full,
        outcome: BackupManifest.Outcome = .completed
    ) -> BackupManifest {
        BackupManifest(
            runID: runID, syncID: syncID, syncName: "Home → B2",
            startedAt: started, finishedAt: finished,
            sourceFs: "/Users/me", destinationFs: "b2:Backup/Home",
            backupDirFs: backupDirFs, outcome: outcome,
            stats: BackupManifest.Stats(filesTransferred: 1),
            versionedEntries: versioned, liveEntries: live, treeCoverage: coverage)
    }

    /// `sqlite3_bind_blob` with the lifetime dance done once.
    private func bind(_ stmt: OpaquePointer?, _ index: Int32, _ data: Data) {
        _ = data.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
        }
    }

    // MARK: - Recording

    func testRecordAndReadBackARun() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        let m = manifest(syncID: syncID, started: day(0), finished: day(1),
                         backupDirFs: "b2:.versions/r1",
                         live: [entry("a.txt", mod: day(0)), entry("docs/b.txt", mod: day(0))],
                         versioned: [entry("old.txt", mod: day(0))])
        XCTAssertTrue(catalog.record(m))

        let runs = catalog.runs(syncID: syncID)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?.runID, m.runID)
        XCTAssertEqual(runs.first?.liveEntryCount, 2)
        XCTAssertEqual(runs.first?.versionedEntryCount, 1)
        XCTAssertEqual(runs.first?.treeCoverage, .full)
        XCTAssertEqual(catalog.knownSyncIDs(), [syncID])
    }

    func testRecordIsIdempotentOnRunID() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        let runID = UUID()
        XCTAssertTrue(catalog.record(manifest(syncID: syncID, runID: runID, started: day(0), finished: day(1),
                                              live: [entry("a.txt", mod: day(0)), entry("b.txt", mod: day(0))])))
        // Re-record the SAME run with fewer entries — as a rebuild from a
        // partially-pruned destination would. The old rows must not linger.
        XCTAssertTrue(catalog.record(manifest(syncID: syncID, runID: runID, started: day(0), finished: day(1),
                                              live: [entry("a.txt", mod: day(0))])))

        XCTAssertEqual(catalog.runs(syncID: syncID).count, 1)
        XCTAssertEqual(catalog.allEntries(runID: runID, kind: .live).count, 1)
        XCTAssertTrue(catalog.versions(syncID: syncID, path: "b.txt").isEmpty)
    }

    func testRunsAreNewestFirstAndLimitable() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        for index in 1...5 {
            _ = catalog.record(manifest(syncID: syncID, started: day(index - 1), finished: day(index)))
        }
        let all = catalog.runs(syncID: syncID)
        XCTAssertEqual(all.count, 5)
        XCTAssertEqual(all.map(\.finishedAt), (1...5).reversed().map { day($0) })
        XCTAssertEqual(catalog.runs(syncID: syncID, limit: 2).count, 2)
        XCTAssertEqual(catalog.latestRun(syncID: syncID)?.finishedAt, day(5))
    }

    func testTwoSyncsDoNotSeeEachOther() throws {
        let catalog = try makeCatalog()
        let syncA = UUID()
        let syncB = UUID()
        _ = catalog.record(manifest(syncID: syncA, started: day(0), finished: day(1),
                                    live: [entry("a.txt", mod: day(0))]))
        _ = catalog.record(manifest(syncID: syncB, started: day(0), finished: day(1),
                                    live: [entry("b.txt", mod: day(0))]))
        XCTAssertEqual(catalog.knownChildPaths(syncID: syncA, directoryPath: ""), ["a.txt"])
        XCTAssertEqual(catalog.knownChildPaths(syncID: syncB, directoryPath: ""), ["b.txt"])
        XCTAssertEqual(catalog.knownSyncIDs().count, 2)
    }

    // MARK: - Content location

    func testContentFsIsPrecomputedForBothKinds() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    backupDirFs: "b2:.versions/2026-01-01",
                                    live: [entry("docs/a.txt", mod: day(0))],
                                    versioned: [entry("docs/a.txt", mod: day(0))]))
        let versions = catalog.versions(syncID: syncID, path: "docs/a.txt")
        XCTAssertEqual(versions.count, 2)
        XCTAssertEqual(versions.first(where: { $0.kind == .live })?.contentFs, "b2:Backup/Home/docs/a.txt")
        XCTAssertEqual(versions.first(where: { $0.kind == .versioned })?.contentFs,
                       "b2:.versions/2026-01-01/docs/a.txt")
    }

    // MARK: - The overlay primitive

    func testEarliestVersionAfterPicksTheEarliestNotTheLatest() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        // Three displacements of the same path, days 3/5/7.
        _ = catalog.record(manifest(syncID: syncID, started: day(2), finished: day(3),
                                    backupDirFs: "b2:.versions/d3",
                                    versioned: [entry("notes.txt", size: 30, mod: day(0))]))
        _ = catalog.record(manifest(syncID: syncID, started: day(4), finished: day(5),
                                    backupDirFs: "b2:.versions/d5",
                                    versioned: [entry("notes.txt", size: 50, mod: day(3))]))
        _ = catalog.record(manifest(syncID: syncID, started: day(6), finished: day(7),
                                    backupDirFs: "b2:.versions/d7",
                                    versioned: [entry("notes.txt", size: 70, mod: day(5))]))

        let atDay2 = catalog.earliestVersionAfter(syncID: syncID, path: "notes.txt", date: day(2))
        XCTAssertEqual(atDay2?.contentFs, "b2:.versions/d3/notes.txt")
        XCTAssertEqual(atDay2?.size, 30)

        let atDay4 = catalog.earliestVersionAfter(syncID: syncID, path: "notes.txt", date: day(4))
        XCTAssertEqual(atDay4?.contentFs, "b2:.versions/d5/notes.txt")

        // Nothing displaced it after the last run.
        XCTAssertNil(catalog.earliestVersionAfter(syncID: syncID, path: "notes.txt", date: day(8)))
    }

    func testEarliestVersionAfterIgnoresLiveRows() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    live: [entry("a.txt", mod: day(0))]))
        XCTAssertNil(catalog.earliestVersionAfter(syncID: syncID, path: "a.txt", date: day(0)),
                     "A live sighting is not a displacement")
    }

    // MARK: - Browsing

    func testChildrenOfOneRunAreOneLevelDeep() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        let runID = UUID()
        _ = catalog.record(manifest(syncID: syncID, runID: runID, started: day(0), finished: day(1),
                                    live: [entry("root.txt", mod: day(0)),
                                           entry("docs/a.txt", mod: day(0)),
                                           entry("docs/deep/b.txt", mod: day(0))]))
        XCTAssertEqual(catalog.children(runID: runID, kind: .live, directoryPath: "").map(\.path),
                       ["root.txt"])
        XCTAssertEqual(catalog.children(runID: runID, kind: .live, directoryPath: "docs").map(\.path),
                       ["docs/a.txt"])
        XCTAssertEqual(catalog.children(runID: runID, kind: .live, directoryPath: "docs/deep").map(\.path),
                       ["docs/deep/b.txt"])
    }

    func testKnownChildrenSynthesisesDirectories() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    live: [entry("docs/deep/b.txt", mod: day(0))]))
        let root = catalog.knownChildren(syncID: syncID, directoryPath: "")
        XCTAssertEqual(root, [CatalogChild(path: "docs", isDirectory: true)])
        XCTAssertEqual(catalog.knownChildren(syncID: syncID, directoryPath: "docs"),
                       [CatalogChild(path: "docs/deep", isDirectory: true)])
        XCTAssertEqual(catalog.knownChildren(syncID: syncID, directoryPath: "docs/deep"),
                       [CatalogChild(path: "docs/deep/b.txt", isDirectory: false)])
    }

    func testKnownChildPathsUnionsAcrossRunsIncludingVanishedFiles() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        // Run 1 saw `gone.txt`; run 2 did not, and only its snapshot holds it.
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    live: [entry("kept.txt", mod: day(0)), entry("gone.txt", mod: day(0))]))
        _ = catalog.record(manifest(syncID: syncID, started: day(2), finished: day(3),
                                    backupDirFs: "b2:.versions/d3",
                                    live: [entry("kept.txt", mod: day(0))],
                                    versioned: [entry("gone.txt", mod: day(0))]))
        XCTAssertEqual(catalog.knownChildPaths(syncID: syncID, directoryPath: "").sorted(),
                       ["gone.txt", "kept.txt"])
    }

    func testKnownChildPathsToleratesLeadingAndTrailingSlashes() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    live: [entry("docs/a.txt", mod: day(0))]))
        XCTAssertEqual(catalog.knownChildPaths(syncID: syncID, directoryPath: "/docs/"), ["docs/a.txt"])
    }

    // MARK: - Pruning

    func testMarkPrunedFlipsPresenceAndKeepsTheRow() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    backupDirFs: "b2:.versions/d1",
                                    versioned: [entry("gone.txt", mod: day(0))]))
        _ = catalog.record(manifest(syncID: syncID, started: day(2), finished: day(3),
                                    backupDirFs: "b2:.versions/d3",
                                    versioned: [entry("other.txt", mod: day(2))]))

        XCTAssertEqual(catalog.markPruned(syncID: syncID, snapshotFs: "b2:.versions/d1", prunedAt: day(9)), 1)

        let pruned = catalog.versions(syncID: syncID, path: "gone.txt")
        XCTAssertEqual(pruned.count, 1, "The row must survive — going silent is the bug")
        XCTAssertEqual(pruned.first?.presence, .prunedByRetention)

        // Only the named snapshot was touched.
        XCTAssertEqual(catalog.versions(syncID: syncID, path: "other.txt").first?.presence, .present)
    }

    func testMarkPrunedIsIdempotent() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    backupDirFs: "b2:.versions/d1",
                                    versioned: [entry("gone.txt", mod: day(0))]))
        XCTAssertEqual(catalog.markPruned(syncID: syncID, snapshotFs: "b2:.versions/d1", prunedAt: day(9)), 1)
        XCTAssertEqual(catalog.markPruned(syncID: syncID, snapshotFs: "b2:.versions/d1", prunedAt: day(9)), 0)
    }

    // MARK: - Maintenance

    func testForgetDropsEverythingForOneSyncOnly() throws {
        let catalog = try makeCatalog()
        let doomed = UUID()
        let survivor = UUID()
        _ = catalog.record(manifest(syncID: doomed, started: day(0), finished: day(1),
                                    live: [entry("a/b.txt", mod: day(0))]))
        _ = catalog.record(manifest(syncID: survivor, started: day(0), finished: day(1),
                                    live: [entry("c/d.txt", mod: day(0))]))

        catalog.forget(syncID: doomed)

        XCTAssertTrue(catalog.runs(syncID: doomed).isEmpty)
        XCTAssertTrue(catalog.knownChildPaths(syncID: doomed, directoryPath: "").isEmpty)
        XCTAssertEqual(catalog.knownSyncIDs(), [survivor])
        XCTAssertEqual(catalog.knownChildPaths(syncID: survivor, directoryPath: ""), ["c"])
    }

    func testCompactKeepsMinimumRunsAndAlwaysTheOldest() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        for index in 1...6 {
            _ = catalog.record(manifest(syncID: syncID, started: day(index - 1), finished: day(index)))
        }
        _ = catalog.compact(syncID: syncID, olderThan: day(100), minimumRuns: 3)

        // FOUR, not three: the newest three by `minimumRuns`, PLUS the oldest,
        // which compaction never drops so that
        // `UnifiedRecoveryIndex.earliestRunAt` — "history only goes back to X"
        // — cannot silently move forward.
        let remaining = catalog.runs(syncID: syncID)
        XCTAssertEqual(remaining.count, 4)
        XCTAssertEqual(remaining.last?.finishedAt, day(1),
                       "the oldest run must survive so coverage stays truthful")
        XCTAssertEqual(remaining.first?.finishedAt, day(6))
    }

    func testCompactNeverDropsARunThatStillHoldsAVersionRecord() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        // Every run here holds a versioned entry. The old rule dropped a run
        // whenever ANY other run had a row for the same path — including a
        // merely `.live` row, which is different content — and that is how a
        // point-in-time restore ends up handing back today's bytes for a date
        // in May. The rule now is structural: a run with rows is never dropped.
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    backupDirFs: "b2:.versions/d1",
                                    versioned: [entry("unique.txt", mod: day(0))]))
        for index in 2...5 {
            _ = catalog.record(manifest(syncID: syncID, started: day(index - 1), finished: day(index),
                                        backupDirFs: "b2:.versions/d\(index)",
                                        versioned: [entry("churn.txt", mod: day(index - 1))]))
        }

        XCTAssertEqual(catalog.compact(syncID: syncID, olderThan: day(100), minimumRuns: 1), 0,
                       "no run here is empty, so none may be dropped")
        XCTAssertFalse(catalog.versions(syncID: syncID, path: "unique.txt").isEmpty,
                       "compact must never erase the only record of a path")
        XCTAssertEqual(catalog.versions(syncID: syncID, path: "churn.txt").count, 4,
                       "every displacement of a churning path is its own content")
    }

    func testCompactDropsRunsThatRecordedNothing() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        // Runs with no entries at all — an aborted or wholly no-op backup.
        // These are the only runs compaction is allowed to remove.
        for index in 1...6 {
            _ = catalog.record(manifest(syncID: syncID, started: day(index - 1), finished: day(index)))
        }
        XCTAssertEqual(catalog.compact(syncID: syncID, olderThan: day(100), minimumRuns: 1), 4)
        XCTAssertEqual(catalog.runs(syncID: syncID).count, 2)
    }

    func testStatisticsReportRowsAndBytes() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    live: [entry("a.txt", mod: day(0)), entry("b.txt", mod: day(0))]))
        let stats = catalog.statistics()
        XCTAssertEqual(stats.runs, 1)
        XCTAssertEqual(stats.entries, 2)
        XCTAssertGreaterThan(stats.bytes, 0)
    }

    func testStorageReportSeparatesLiveFromVersionedAndCountsFreeSpace() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    backupDirFs: "b2:.versions/d1",
                                    live: [entry("a.txt", mod: day(0)), entry("docs/b.txt", mod: day(0))],
                                    versioned: [entry("old.txt", mod: day(0))]))
        let report = catalog.storageReport()
        XCTAssertEqual(report.runs, 1)
        XCTAssertEqual(report.entries, 3)
        XCTAssertEqual(report.liveEntries, 2)
        XCTAssertEqual(report.versionedEntries, 1)
        XCTAssertEqual(report.directories, 1)          // "docs"
        XCTAssertGreaterThan(report.bytes, 0)
        XCTAssertGreaterThanOrEqual(report.freeBytes, 0)
        XCTAssertGreaterThan(report.bytesPerEntry, 0)
        XCTAssertFalse(report.summary.isEmpty)
    }

    // MARK: - Durability

    func testDataSurvivesCloseAndReopen() throws {
        let syncID = UUID()
        let url = tempDir.appendingPathComponent("reopen.sqlite")
        do {
            let catalog = try BackupCatalog(at: url, kekSource: kek)
            _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                        backupDirFs: "b2:.versions/d1",
                                        live: [entry("docs/a.txt", mod: day(0))],
                                        versioned: [entry("docs/old.txt", mod: day(0))]))
            catalog.close()
        }
        let reopened = try BackupCatalog(at: url, kekSource: kek)
        XCTAssertEqual(reopened.runs(syncID: syncID).count, 1)
        XCTAssertEqual(reopened.knownChildPaths(syncID: syncID, directoryPath: "docs").sorted(),
                       ["docs/a.txt", "docs/old.txt"])
    }

    func testPathsAreNotStoredInTheClear() throws {
        let syncID = UUID()
        let url = tempDir.appendingPathComponent("encrypted.sqlite")
        let catalog = try BackupCatalog(at: url, kekSource: kek)
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    live: [entry("Documents/VerySecretFileName.txt", mod: day(0))]))
        catalog.close()

        // Check the WAL and shm too — a "no plaintext on disk" claim that only
        // looks at the main database file is not a claim about the disk.
        for suffix in ["", "-wal", "-shm"] {
            let candidate = URL(fileURLWithPath: url.path + suffix)
            guard let raw = try? Data(contentsOf: candidate) else { continue }
            XCTAssertNil(raw.range(of: Data("VerySecretFileName".utf8)),
                         "Paths must live inside the sealed payload, never in a clear column (\(candidate.lastPathComponent))")
        }
    }

    // MARK: - Retention
    //
    // The catalog grew to 1.53 GB (plus a 114 MB WAL) over seven runs because
    // every run re-photographs the whole live tree and nothing ever called
    // `compact`. These tests pin the two halves of the fix: that retention
    // actually collapses the duplication, and that it does not buy the space
    // back by making the catalog lie.

    /// Ten runs of an unchanging tree must cost one tree, not ten.
    func testRetentionCollapsesRepeatedLiveTreesToOne() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        let tree = [entry("a.txt", mod: day(0)),
                    entry("docs/b.txt", mod: day(0)),
                    entry("docs/deep/c.txt", mod: day(0))]
        for index in 1...10 {
            _ = catalog.record(manifest(syncID: syncID, started: day(index - 1), finished: day(index),
                                        live: tree))
        }
        XCTAssertEqual(catalog.storageReport().entries, 30)

        let outcome = catalog.enforceRetention(syncID: syncID, now: day(11))
        XCTAssertEqual(outcome.liveEntriesThinned, 27)

        let after = catalog.storageReport()
        XCTAssertEqual(after.entries, 3, "one live tree survives, not ten")
        XCTAssertEqual(after.directories, 2, "`docs` and `docs/deep`, once each")

        // …and the tree is still fully browsable from the root.
        XCTAssertEqual(catalog.knownChildren(syncID: syncID, directoryPath: ""),
                       [CatalogChild(path: "a.txt", isDirectory: false),
                        CatalogChild(path: "docs", isDirectory: true)])
        XCTAssertEqual(catalog.knownChildren(syncID: syncID, directoryPath: "docs/deep"),
                       [CatalogChild(path: "docs/deep/c.txt", isDirectory: false)])
        let newest = try XCTUnwrap(catalog.latestRun(syncID: syncID))
        XCTAssertEqual(catalog.allEntries(runID: newest.runID, kind: .live).count, 3,
                       "the newest run stays dense — carry-forward reads it")
    }

    /// A file that vanished from the tree survives thinning as the LAST
    /// sighting of its path, which is what `PointInTimeResolver` rule 3 and
    /// `BackupVerification`'s "a path that no longer exists live" sample both
    /// depend on.
    func testRetentionKeepsTheLastSightingOfAVanishedFile() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    live: [entry("kept.txt", mod: day(0)),
                                           entry("gone.txt", mod: day(0))]))
        for index in 2...6 {
            _ = catalog.record(manifest(syncID: syncID, started: day(index - 1), finished: day(index),
                                        live: [entry("kept.txt", mod: day(0))]))
        }

        _ = catalog.enforceRetention(syncID: syncID, now: day(7))

        let gone = catalog.versions(syncID: syncID, path: "gone.txt")
        XCTAssertEqual(gone.count, 1, "the last sighting must survive")
        XCTAssertEqual(gone.first?.capturedAt, day(1))
        XCTAssertEqual(gone.first?.contentFs, "b2:Backup/Home/gone.txt",
                       "contentFs must be reconstructed from the run it belongs to")
        XCTAssertEqual(catalog.versions(syncID: syncID, path: "kept.txt").count, 1)
        XCTAssertTrue(catalog.knownChildPaths(syncID: syncID, directoryPath: "").contains("gone.txt"))
    }

    /// THE hard constraint: compaction may not turn a known-pruned version into
    /// an absence. Retention runs after `markPruned`, over and over, and the
    /// tombstone still has to resolve as `.prunedUnavailable`.
    func testRetentionNeverErasesAPrunedVersionRecord() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        // Day 1: notes.txt is live. Day 3: it is replaced, so the old copy is
        // parked in a dated snapshot. Days 4-20: nothing else happens.
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    live: [entry("notes.txt", size: 10, mod: day(0))]))
        _ = catalog.record(manifest(syncID: syncID, started: day(2), finished: day(3),
                                    backupDirFs: "b2:.versions/d3",
                                    live: [entry("notes.txt", size: 20, mod: day(2))],
                                    versioned: [entry("notes.txt", size: 10, mod: day(0))]))
        for index in 4...20 {
            _ = catalog.record(manifest(syncID: syncID, started: day(index - 1), finished: day(index),
                                        live: [entry("notes.txt", size: 20, mod: day(2))]))
        }

        // Retention deletes the dated snapshot at the destination and tells the
        // catalog BEFORE the bytes go.
        XCTAssertEqual(catalog.markPruned(syncID: syncID, snapshotFs: "b2:.versions/d3",
                                          prunedAt: day(21)), 1)

        // Now compact hard — well past every age threshold, minimum of one.
        _ = catalog.enforceRetention(
            syncID: syncID, now: day(1_000),
            policy: BackupCatalog.RetentionPolicy(
                denseLiveRuns: 1, runSummaryAge: 0, minimumRuns: 1, maximumRuns: 1,
                vanishedSightingAge: 0))

        let versioned = catalog.versions(syncID: syncID, path: "notes.txt")
            .filter { $0.kind == .versioned }
        XCTAssertEqual(versioned.count, 1, "the version record must survive compaction")
        XCTAssertEqual(versioned.first?.presence, .prunedByRetention)

        // And the resolver must still SAY so, rather than showing nothing or
        // — much worse — offering today's 20-byte copy as the day-2 content.
        let resolver = PointInTimeResolver(catalog: catalog)
        let resolved = resolver.resolve(syncID: syncID, path: "notes.txt", asOf: day(2))
        XCTAssertEqual(resolved?.state, .prunedUnavailable)
        XCTAssertEqual(resolved?.size, 10)
        XCTAssertNil(resolved?.contentFs)

        let plan = resolver.restorePlan(syncID: syncID, path: "notes.txt", asOf: day(2), recursive: false)
        XCTAssertTrue(plan.steps.isEmpty)
        XCTAssertEqual(plan.unavailable.count, 1)
    }

    /// Coverage reporting must keep the same answer after retention as before:
    /// `earliestRunAt` drives the "history only goes back to X" line, and a
    /// compaction that quietly moved it forward would be a lie in the exact
    /// place a user is deciding whether to give up.
    func testRetentionKeepsCoverageReportingTruthful() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        for index in 1...30 {
            _ = catalog.record(manifest(syncID: syncID, started: day(index - 1), finished: day(index),
                                        live: [entry("a.txt", mod: day(0))]))
        }
        let before = UnifiedRecoveryIndex(catalog: catalog, reachability: { _ in .unknown })
            .allDestinations.first?.coverage

        _ = catalog.enforceRetention(
            syncID: syncID, now: day(1_000),
            policy: BackupCatalog.RetentionPolicy(
                denseLiveRuns: 1, runSummaryAge: 0, minimumRuns: 1, maximumRuns: 1,
                vanishedSightingAge: 0))

        let after = UnifiedRecoveryIndex(catalog: catalog, reachability: { _ in .unknown })
            .allDestinations.first?.coverage
        XCTAssertNotNil(after)
        XCTAssertEqual(after?.earliestRunAt, before?.earliestRunAt)
        XCTAssertEqual(after?.earliestRunAt, day(0), "the first run's start instant")
        XCTAssertEqual(after?.latestRunAt, before?.latestRunAt)
        XCTAssertTrue(after?.reaches(back: day(0)) == true)
        XCTAssertEqual(after?.warning(asOf: day(5)), before?.warning(asOf: day(5)),
                       "no new warning may appear just because the catalog shrank")
        XCTAssertEqual(after?.hasPartialTreeRun, before?.hasPartialTreeRun)
        XCTAssertEqual(after?.versionHistoryEverEnabled, before?.versionHistoryEverEnabled)
    }

    func testRetentionIsIdempotentAndCheapOnASettledCatalog() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        for index in 1...5 {
            _ = catalog.record(manifest(syncID: syncID, started: day(index - 1), finished: day(index),
                                        live: [entry("a.txt", mod: day(0))]))
        }
        XCTAssertTrue(catalog.enforceRetention(syncID: syncID, now: day(6)).didWork)
        let second = catalog.enforceRetention(syncID: syncID, now: day(6))
        XCTAssertFalse(second.didWork, "a settled catalog must do no work")
    }

    func testRetentionOnAnEmptyOrUnknownSyncIsANoOp() throws {
        let catalog = try makeCatalog()
        XCTAssertFalse(catalog.enforceRetention(syncID: UUID()).didWork)
    }

    // MARK: - Retention, against the shape that actually defeated it
    //
    // The first version of this policy shipped as working and thinned exactly
    // zero rows on a real 1.73 GB catalog. It was covered by
    // `testRetentionCollapsesRepeatedLiveTreesToOne` — ten runs of ONE sync —
    // which passes just as happily against the broken policy as against the
    // fixed one, because the shape it builds is not the shape that failed.
    //
    // The real machine, measured with sqlite3 on a copy of the live database:
    //
    //     8 syncs, 12 runs.  Runs per sync: 3, 2, 2, 1, 1, 1, 1, 1.
    //     3 of the 12 runs recorded ZERO entry rows.
    //     1,110,159 live rows; last sightings 1,065,219; superseded 44,940.
    //     Every one of those 44,940 belongs to a sync that had not recorded a
    //     run since the retention build shipped.
    //
    // The tests below build THAT: several syncs, a handful of runs each, one
    // covering a large tree, some runs empty, and the thinnable one idle.

    /// A sync with a handful of runs each, several syncs, one big tree.
    /// Returns the sync IDs, biggest first.
    @discardableResult
    private func recordRealWorldShape(
        into catalog: BackupCatalog, bigTreeSize: Int = 800
    ) -> [UUID] {
        let bigTree = (0..<bigTreeSize).map {
            entry("home/folder\($0 % 40)/file\($0).txt", mod: day(0))
        }
        let smallTree = (0..<20).map { entry("docs/file\($0).txt", mod: day(0)) }

        // Sync A — an entire home folder, THREE runs of the same tree. This is
        // the only sync with anything to thin, and it is deliberately the one
        // that does not run again afterwards.
        let a = UUID()
        for index in 1...3 {
            _ = catalog.record(manifest(syncID: a, started: day(index - 1), finished: day(index),
                                        live: bigTree))
        }
        // Sync B — two runs, second one empty (a run that found nothing to do).
        let b = UUID()
        _ = catalog.record(manifest(syncID: b, started: day(0), finished: day(1), live: smallTree))
        _ = catalog.record(manifest(syncID: b, started: day(2), finished: day(3), live: []))
        // Sync C — two runs of the same small tree.
        let c = UUID()
        for index in 1...2 {
            _ = catalog.record(manifest(syncID: c, started: day(index - 1), finished: day(index),
                                        live: smallTree))
        }
        // Syncs D, E, F — one run each, nothing thinnable, ever.
        var singles: [UUID] = []
        for _ in 0..<3 {
            let id = UUID()
            singles.append(id)
            _ = catalog.record(manifest(syncID: id, started: day(0), finished: day(1),
                                        live: smallTree))
        }
        return [a, b, c] + singles
    }

    /// THE REGRESSION. Retention used to run only for the sync that had just
    /// recorded, so the sync holding 100% of the duplication — which had not
    /// run since — was never looked at. Six syncs, and the thinnable one is
    /// idle: the sweep has to find it anyway.
    func testRetentionSweepsSyncsThatDidNotJustRun() throws {
        let catalog = try makeCatalog()
        let syncs = recordRealWorldShape(into: catalog)
        let big = syncs[0]

        // 3 runs x 800 + (20 + 0) + (2 x 20) + 3 x 20 = 2,520
        XCTAssertEqual(catalog.storageReport().entries, 2_520)

        // Per-sync retention for a DIFFERENT sync leaves the duplication in
        // place — this is precisely the old behaviour, pinned so the fix
        // cannot silently regress to it.
        let scoped = catalog.enforceRetention(syncID: syncs.last!, now: day(10))
        XCTAssertEqual(scoped.liveEntriesThinned, 0)
        XCTAssertEqual(catalog.storageReport().entries, 2_520,
                       "per-sync scoping cannot reach an idle sync's duplication")

        // The sweep does.
        let swept = catalog.enforceRetention(now: day(10))
        XCTAssertEqual(swept.syncsVisited, 6)
        XCTAssertEqual(swept.liveEntriesThinned, 1_600 + 20,
                       "two redundant copies of the big tree, plus one of the small one")
        XCTAssertEqual(catalog.storageReport().entries, 900,
                       "one live tree per sync: 800 + 20 + 20 + 3 x 20")
        XCTAssertEqual(catalog.allEntries(runID: try XCTUnwrap(catalog.latestRun(syncID: big)).runID,
                                          kind: .live).count, 800,
                       "the newest run stays dense — carry-forward reads it")
    }

    /// The bound has to hold as runs accumulate, not just once. Ten more runs
    /// across the same six syncs must not move the floor.
    func testRetentionBoundsThisUsersShapeAcrossManyMoreRuns() throws {
        let catalog = try makeCatalog()
        let syncs = recordRealWorldShape(into: catalog)
        _ = catalog.enforceRetention(now: day(10))
        let floor = catalog.storageReport().entries
        XCTAssertEqual(floor, 900)

        let bigTree = (0..<800).map { entry("home/folder\($0 % 40)/file\($0).txt", mod: day(0)) }
        let smallTree = (0..<20).map { entry("docs/file\($0).txt", mod: day(0)) }
        for index in 11...20 {
            for (offset, sync) in syncs.enumerated() {
                _ = catalog.record(manifest(syncID: sync, started: day(index - 1), finished: day(index),
                                            live: offset == 0 ? bigTree : smallTree))
            }
            _ = catalog.enforceRetention(now: day(index))
        }

        XCTAssertEqual(catalog.storageReport().entries, floor,
                       "ten more runs across six syncs must cost nothing — "
                       + "growth is O(files), not O(files x runs)")
        XCTAssertLessThanOrEqual(catalog.storageReport().directories, 41 + 5,
                                 "directories are bounded the same way")
    }

    /// "Dense" must mean the newest run that CARRIES A TREE, not the newest by
    /// clock. 3 of the 12 runs on the real machine recorded no entries at all,
    /// and one of them is the newest run of its sync — so a by-clock rule
    /// protects an empty run and leaves the sync's only tree exposed.
    func testDenseProtectionFollowsTheTreeNotTheClock() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        let tree = (0..<50).map { entry("docs/file\($0).txt", mod: day(0)) }
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1), live: tree))
        // Newest run by clock, and it holds nothing.
        _ = catalog.record(manifest(syncID: syncID, started: day(2), finished: day(3), live: []))

        // Age everything out as hard as the policy allows.
        _ = catalog.enforceRetention(
            syncID: syncID, now: day(1_000),
            policy: BackupCatalog.RetentionPolicy(
                denseLiveRuns: 1, runSummaryAge: 0, minimumRuns: 1, maximumRuns: 1,
                vanishedSightingAge: 1))

        XCTAssertEqual(catalog.storageReport().liveEntries, 50,
                       "the tree lives in the older run; expiring it would leave "
                       + "the sync with no tree at all")
        XCTAssertEqual(catalog.knownChildPaths(syncID: syncID, directoryPath: "docs").count, 50)
    }

    /// Retention must not COUNT every run's live rows. A beachballing Mac
    /// (33 GB, swapping) was sampled with 3,871 of 3,928 lock-holder samples in
    /// `liveRowCount(runID:)` from `protectedSet`. Results must be identical to
    /// the count-everything version: the tree lives in the OLDEST run under a
    /// pile of newer empty ones, and `syncsWithThinnableHistory` still sees a
    /// second tree-bearing run.
    func testProtectedSetFindsTheTreeUnderManyNewerEmptyRunsOnALargeRun() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        let tree = (0..<20_000).map { entry("big/file\($0).dat", mod: day(0)) }
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1), live: tree))
        for n in 1...40 {
            _ = catalog.record(manifest(syncID: syncID, started: day(2 * n), finished: day(2 * n + 1), live: []))
        }
        let policy = BackupCatalog.RetentionPolicy(
            denseLiveRuns: 1, runSummaryAge: 100_000 * 86_400, minimumRuns: 1, maximumRuns: 500,
            vanishedSightingAge: 1)
        let started = Date()
        let outcome = catalog.enforceRetention(syncID: syncID, now: day(5_000), policy: policy)
        XCTAssertLessThan(Date().timeIntervalSince(started), 30)
        XCTAssertEqual(catalog.storageReport().liveEntries, 20_000,
                       "the only tree sits in the oldest run and must stay protected")
        XCTAssertEqual(outcome.syncsWithThinnableHistory, 0, "one tree-bearing run is nothing to thin")
        XCTAssertEqual(outcome.liveEntriesRemaining, 20_000)
    }

    /// Two tree-bearing runs: the newest is dense, the older is thinnable, and
    /// the early-stopping scan must still report that.
    func testProtectedSetStillReportsThinnableHistoryWithTwoTrees() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        let tree = (0..<30).map { entry("d/f\($0).txt", mod: day(0)) }
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1), live: tree))
        _ = catalog.record(manifest(syncID: syncID, started: day(2), finished: day(3), live: []))
        _ = catalog.record(manifest(syncID: syncID, started: day(4), finished: day(5), live: tree))
        _ = catalog.record(manifest(syncID: syncID, started: day(6), finished: day(7), live: []))
        let first = catalog.enforceRetention(syncID: syncID, now: day(10), policy: .standard)
        XCTAssertEqual(first.syncsWithThinnableHistory, 1)
        XCTAssertEqual(catalog.storageReport().liveEntries, 30,
                       "superseded copy thinned, newest tree kept")
    }

    /// The sweep after a recorded run visits only syncs that changed — plus a
    /// full sweep on the first call and every `fullSweepInterval` — and each
    /// visited sync gets exactly `enforceRetention(syncID:)`.
    func testRetentionIfNeededVisitsOnlyChangedSyncsBetweenFullSweeps() throws {
        let catalog = try makeCatalog()
        let a = UUID(), b = UUID()
        let tree = (0..<10).map { entry("d/f\($0).txt", mod: day(0)) }
        for s in [a, b] {
            _ = catalog.record(manifest(syncID: s, started: day(0), finished: day(1), live: tree))
            _ = catalog.record(manifest(syncID: s, started: day(2), finished: day(3), live: tree))
        }
        let first = catalog.enforceRetentionIfNeeded(now: day(10))
        XCTAssertEqual(first.syncsVisited, 2, "the first sweep of a process visits every sync")

        let none = catalog.enforceRetentionIfNeeded(now: day(10).addingTimeInterval(60))
        XCTAssertEqual(none.syncsVisited, 0, "nothing recorded, no time passed: nothing to visit")

        _ = catalog.record(manifest(syncID: a, started: day(4), finished: day(5), live: tree))
        let one = catalog.enforceRetentionIfNeeded(now: day(10).addingTimeInterval(120))
        XCTAssertEqual(one.syncsVisited, 1, "only the sync that recorded a run")

        let later = catalog.enforceRetentionIfNeeded(now: day(10).addingTimeInterval(7 * 3_600))
        XCTAssertEqual(later.syncsVisited, 2, "age rules need a periodic full sweep")
    }

    /// `minimumRuns` has to be reachable for a sync with a handful of runs.
    /// At 8 — the shipped value — `compact`'s `all.count > minimumRuns` guard
    /// could not be satisfied by ANY sync on the real machine, whose busiest
    /// sync has three runs.
    func testMinimumRunsIsReachableForASyncWithAHandfulOfRuns() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        // Three runs, the middle one empty — exactly the busiest real sync.
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    live: [entry("a.txt", mod: day(0))]))
        _ = catalog.record(manifest(syncID: syncID, started: day(2), finished: day(3), live: []))
        _ = catalog.record(manifest(syncID: syncID, started: day(4), finished: day(5),
                                    live: [entry("a.txt", mod: day(0))]))

        let shipped = BackupCatalog.RetentionPolicy(
            denseLiveRuns: 1, runSummaryAge: 90 * 86_400, minimumRuns: 8, maximumRuns: 500,
            vanishedSightingAge: 0)
        XCTAssertEqual(catalog.enforceRetention(syncID: syncID, now: day(500), policy: shipped).runsDropped, 0,
                       "minimumRuns = 8 against a 3-run sync is not conservative, it is inert")

        XCTAssertEqual(BackupCatalog.RetentionPolicy.standard.minimumRuns, 2)
        let dropped = catalog.enforceRetention(
            syncID: syncID, now: day(500), policy: .standard).runsDropped
        XCTAssertEqual(dropped, 0, "still inside the 90-day window")

        // Past the window, the empty middle run goes and the newest and oldest
        // both stay — which is what keeps `earliestRunAt` honest.
        let old = catalog.enforceRetention(syncID: syncID, now: day(500),
                                           policy: BackupCatalog.RetentionPolicy(
                                            denseLiveRuns: 1, runSummaryAge: 0,
                                            minimumRuns: 1, maximumRuns: 500,
                                            vanishedSightingAge: 0))
        XCTAssertEqual(old.runsDropped, 1)
        XCTAssertEqual(catalog.runs(syncID: syncID).count, 2)
        XCTAssertEqual(catalog.runs(syncID: syncID).last?.startedAt, day(0),
                       "the oldest run is never dropped")
    }

    /// A sighting only counts as "vanished" once a run that listed the WHOLE
    /// destination has failed to see it. A newer tree that was cut short never
    /// reached the path, and expiring on its say-so erases the only record of
    /// a file that is still sitting at the destination.
    func testSightingsMissedByATruncatedListingNeverExpire() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    live: [entry("Library/a.plist", mod: day(0)),
                                           entry("Music/song.m4a", mod: day(0))]))
        // Cut short before it reached Music/.
        _ = catalog.record(manifest(syncID: syncID, started: day(1), finished: day(2),
                                    live: [entry("Library/a.plist", mod: day(0))],
                                    coverage: .partial))

        let outcome = catalog.enforceRetention(syncID: syncID, now: day(500))
        XCTAssertEqual(outcome.vanishedSightingsExpired, 0)
        XCTAssertEqual(catalog.versions(syncID: syncID, path: "Music/song.m4a").count, 1)

        // Once a full listing really does not see it, the ordinary rule applies.
        _ = catalog.record(manifest(syncID: syncID, started: day(500), finished: day(501),
                                    live: [entry("Library/a.plist", mod: day(0))]))
        XCTAssertEqual(catalog.enforceRetention(syncID: syncID, now: day(700)).vanishedSightingsExpired, 1)
        XCTAssertTrue(catalog.versions(syncID: syncID, path: "Music/song.m4a").isEmpty)
    }

    /// The rule that bounds the catalog over years: a last sighting of a path
    /// that vanished expires eventually. The three exemptions must hold.
    func testVanishedSightingsExpireButNeverAVersionedRecord() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        // Day 1: three files. `gone.txt` vanishes, `displaced.txt` is replaced
        // (so it gets a `.versioned` row), `kept.txt` stays live throughout.
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    live: [entry("kept.txt", mod: day(0)),
                                           entry("gone.txt", mod: day(0)),
                                           entry("displaced.txt", size: 10, mod: day(0))]))
        _ = catalog.record(manifest(syncID: syncID, started: day(1), finished: day(2),
                                    backupDirFs: "b2:.versions/d2",
                                    live: [entry("kept.txt", mod: day(0))],
                                    versioned: [entry("displaced.txt", size: 10, mod: day(0))]))
        _ = catalog.record(manifest(syncID: syncID, started: day(3), finished: day(4),
                                    live: [entry("kept.txt", mod: day(0))]))

        // Inside the window nothing expires — this is the same guarantee
        // `testRetentionKeepsTheLastSightingOfAVanishedFile` pins.
        _ = catalog.enforceRetention(syncID: syncID, now: day(10))
        XCTAssertEqual(catalog.versions(syncID: syncID, path: "gone.txt").count, 1)

        // Past 90 days it does.
        let outcome = catalog.enforceRetention(syncID: syncID, now: day(200))
        XCTAssertEqual(outcome.vanishedSightingsExpired, 1)
        XCTAssertTrue(catalog.versions(syncID: syncID, path: "gone.txt").isEmpty)

        // The oldest run's SUMMARY survives regardless — that is what
        // `earliestRunAt` reads, and it is the invariant that must hold.
        XCTAssertEqual(catalog.runs(syncID: syncID).last?.startedAt, day(0))

        // …but never the versioned record, nor the live row paired with it,
        // and never the still-live file.
        let displaced = catalog.versions(syncID: syncID, path: "displaced.txt")
        XCTAssertEqual(displaced.filter { $0.kind == .versioned }.count, 1)
        XCTAssertEqual(displaced.filter { $0.kind == .live }.count, 1,
                       "rule 1 pairs the version with a live sighting; keep both")
        XCTAssertEqual(catalog.versions(syncID: syncID, path: "kept.txt").count, 1)

        // And the resolver still tells the truth about the displaced file.
        let resolver = PointInTimeResolver(catalog: catalog)
        XCTAssertEqual(resolver.resolve(syncID: syncID, path: "displaced.txt", asOf: day(1))?.size, 10)
    }

    /// A retention pass that does nothing must still SAY so, and say why. An
    /// absent log line is what let a policy that never fired ship as working.
    func testRetentionOutcomeAlwaysExplainsItself() throws {
        let catalog = try makeCatalog()
        XCTAssertTrue(catalog.enforceRetention(now: day(1)).summary.contains("no syncs in catalog"))

        let syncID = UUID()
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    live: [entry("a.txt", mod: day(0))]))
        let single = catalog.enforceRetention(now: day(2))
        XCTAssertFalse(single.didWork)
        XCTAssertEqual(single.liveEntriesRemaining, 1)
        XCTAssertTrue(single.summary.contains("one-tree-per-sync floor"),
                      "unexpected: \(single.summary)")

        _ = catalog.record(manifest(syncID: syncID, started: day(2), finished: day(3),
                                    live: [entry("a.txt", mod: day(0))]))
        let worked = catalog.enforceRetention(now: day(4))
        XCTAssertTrue(worked.didWork)
        XCTAssertEqual(worked.liveEntriesRemaining, 1)
        XCTAssertTrue(worked.summary.contains("thinned 1 superseded live entries"),
                      "unexpected: \(worked.summary)")
    }

    /// The measured end-to-end claim, on the shape that failed: rows come out
    /// AND the file gets smaller. "Zero KB reclaimable" beside a growing file
    /// was the symptom; a non-empty freelist that then drains is the proof.
    func testSweepThenReclaimActuallyShrinksTheFile() throws {
        let catalog = try makeCatalog(named: "shrink.sqlite")
        recordRealWorldShape(into: catalog, bigTreeSize: 2_000)

        let before = catalog.storageReport()
        XCTAssertEqual(before.freeBytes, 0, "nothing deleted yet, so nothing is reclaimable")

        let outcome = catalog.enforceRetention(now: day(10))
        XCTAssertGreaterThan(outcome.liveEntriesThinned, 4_000)

        let thinned = catalog.storageReport()
        XCTAssertGreaterThan(thinned.freeBytes, 0,
                             "deleted rows must land on the freelist — a freelist of zero "
                             + "beside a large file means no row was ever deleted")

        XCTAssertTrue(catalog.reclaimSpace())
        let after = catalog.storageReport()
        XCTAssertLessThan(after.bytes, before.bytes)
        XCTAssertEqual(after.freeBytes, 0, "and the freelist drains")
    }

    // MARK: - Space reclamation

    /// Deleting rows does not shrink a SQLite file. This is the step that does.
    func testReclaimSpaceReturnsFreePagesToTheFilesystem() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        // Enough rows that the freelist after thinning is measurable in pages.
        let tree = (0..<400).map { entry("folder\($0 % 20)/file\($0).txt", mod: day(0)) }
        for index in 1...6 {
            _ = catalog.record(manifest(syncID: syncID, started: day(index - 1), finished: day(index),
                                        live: tree))
        }
        _ = catalog.enforceRetention(syncID: syncID, now: day(7))

        let before = catalog.storageReport()
        XCTAssertEqual(before.entries, 400)

        XCTAssertTrue(catalog.reclaimSpace())

        let after = catalog.storageReport()
        XCTAssertEqual(after.entries, 400, "reclaiming space must not lose rows")
        XCTAssertEqual(after.freeBytes, 0, "the freelist must be handed back")
        XCTAssertLessThan(after.bytes, before.bytes)

        // Still fully readable afterwards.
        XCTAssertEqual(catalog.knownChildren(syncID: syncID, directoryPath: "").count, 20)
    }

    // MARK: - Payload format compatibility
    //
    // There is a 1.5 GB catalog on the author's machine full of format-1 rows.
    // Shrinking the payload is worthless if it orphans them, so these tests
    // forge a legacy row by hand — same file, same DEK, original JSON shape —
    // and require every read path to keep working.

    /// Write a format-1 (whole-`CatalogVersion`-as-JSON) entry row directly,
    /// exactly as builds before the compact payload did.
    private func insertLegacyRow(_ version: CatalogVersion, at url: URL, snapshotFs: String?) throws {
        let store = try EncryptedSQLiteStore(at: url, schema: "", kekSource: kek)
        defer { store.close() }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let sealed = try XCTUnwrap(store.encrypt(try encoder.encode(version)))

        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(store.handleForTesting, """
            INSERT OR REPLACE INTO entries
              (run_id, sync_id, kind, path_hash, parent_hash, snapshot_hash, captured_at, pruned_at, payload)
            VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)
            """, -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        // Legacy PAYLOAD, current KEY COLUMNS: what this forges is the sealed
        // blob's shape, which is what the compatibility story is about. The
        // clear keys are whatever the file being written uses, and a file
        // created by `BackupCatalog` today uses blobs.
        bind(stmt, 1, BackupCatalog.uuidKeyData(version.runID))
        bind(stmt, 2, BackupCatalog.uuidKeyData(version.syncID))
        sqlite3_bind_text(stmt, 3, version.kind.rawValue, -1, ENC_SQLITE_TRANSIENT)
        bind(stmt, 4, BackupCatalog.pathDigestData(version.path))
        bind(stmt, 5, BackupCatalog.pathDigestData(BackupCatalog.parentPath(of: version.path)))
        if let snapshotFs {
            bind(stmt, 6, BackupCatalog.pathDigestData(snapshotFs))
        } else {
            sqlite3_bind_null(stmt, 6)
        }
        sqlite3_bind_double(stmt, 7, version.capturedAt.timeIntervalSince1970)
        _ = sealed.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 8, raw.baseAddress, Int32(raw.count), ENC_SQLITE_TRANSIENT)
        }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
    }

    func testLegacyPayloadRowsStillDecodeAlongsideCompactOnes() throws {
        let url = tempDir.appendingPathComponent("mixed.sqlite")
        let syncID = UUID()
        let legacyRunID = UUID()

        do {
            let catalog = try BackupCatalog(at: url, kekSource: kek)
            // A modern run, written the current way…
            _ = catalog.record(manifest(syncID: syncID, started: day(4), finished: day(5),
                                        live: [entry("modern.txt", size: 5, mod: day(4))]))
            // …plus the run summary the legacy row will hang off.
            _ = catalog.record(manifest(syncID: syncID, runID: legacyRunID,
                                        started: day(0), finished: day(1),
                                        backupDirFs: "b2:.versions/d1"))
            catalog.close()
        }

        try insertLegacyRow(CatalogVersion(
            runID: legacyRunID, syncID: syncID, kind: .versioned,
            path: "docs/legacy.txt", size: 99, modTime: day(0),
            hash: "abc", hashKind: "md5", presence: .present,
            contentFs: "b2:.versions/d1/docs/legacy.txt", capturedAt: day(1)),
            at: url, snapshotFs: "b2:.versions/d1")

        let reopened = try BackupCatalog(at: url, kekSource: kek)
        let legacy = try XCTUnwrap(reopened.versions(syncID: syncID, path: "docs/legacy.txt").first)
        XCTAssertEqual(legacy.size, 99)
        XCTAssertEqual(legacy.hash, "abc")
        XCTAssertEqual(legacy.hashKind, "md5")
        XCTAssertEqual(legacy.kind, .versioned)
        XCTAssertEqual(legacy.contentFs, "b2:.versions/d1/docs/legacy.txt")
        XCTAssertEqual(legacy.capturedAt, day(1))

        // The compact row beside it decodes too, with its contentFs rebuilt.
        XCTAssertEqual(reopened.versions(syncID: syncID, path: "modern.txt").first?.contentFs,
                       "b2:Backup/Home/modern.txt")

        // Both are visible to the overlay primitive and to browsing.
        XCTAssertEqual(reopened.earliestVersionAfter(syncID: syncID, path: "docs/legacy.txt",
                                                     date: day(0))?.size, 99)
        XCTAssertTrue(reopened.knownChildPaths(syncID: syncID, directoryPath: "docs")
                        .contains("docs/legacy.txt"))
    }

    func testMarkPrunedUpgradesLegacyPayloadsInPlace() throws {
        let url = tempDir.appendingPathComponent("upgrade.sqlite")
        let syncID = UUID()
        let runID = UUID()

        do {
            let catalog = try BackupCatalog(at: url, kekSource: kek)
            _ = catalog.record(manifest(syncID: syncID, runID: runID, started: day(0), finished: day(1),
                                        backupDirFs: "b2:.versions/d1"))
            catalog.close()
        }
        try insertLegacyRow(CatalogVersion(
            runID: runID, syncID: syncID, kind: .versioned,
            path: "old.txt", size: 7, modTime: day(0),
            hash: nil, hashKind: nil, presence: .present,
            contentFs: "b2:.versions/d1/old.txt", capturedAt: day(1)),
            at: url, snapshotFs: "b2:.versions/d1")

        let catalog = try BackupCatalog(at: url, kekSource: kek)
        XCTAssertEqual(catalog.markPruned(syncID: syncID, snapshotFs: "b2:.versions/d1",
                                          prunedAt: day(9)), 1)

        let rewritten = try XCTUnwrap(catalog.versions(syncID: syncID, path: "old.txt").first)
        XCTAssertEqual(rewritten.presence, .prunedByRetention)
        XCTAssertEqual(rewritten.size, 7)
        XCTAssertEqual(rewritten.contentFs, "b2:.versions/d1/old.txt",
                       "the rebuilt content location must match what the legacy row stored")
        // Idempotent afterwards, i.e. the upgraded row is found the same way.
        XCTAssertEqual(catalog.markPruned(syncID: syncID, snapshotFs: "b2:.versions/d1",
                                          prunedAt: day(9)), 0)
    }

    /// The measured reason the payload format changed, as a regression guard.
    ///
    /// On the real catalog the sealed payload averaged 659 bytes per entry, on
    /// a table whose average path is ~186 characters (deep `Library/Containers`
    /// paths in a home-folder backup). Most of that was field names repeated
    /// per row, two UUIDs already present as clear columns, and `contentFs` —
    /// a SECOND copy of the path. This asserts the new form is less than half
    /// the old one for a representative row, so a future field added back
    /// carelessly shows up as a failing test rather than as another gigabyte.
    func testCompactPayloadIsSubstantiallySmallerThanTheLegacyForm() throws {
        let url = tempDir.appendingPathComponent("payloadsize.sqlite")
        let syncID = UUID()
        let runID = UUID()
        // A path of the length the real catalog actually carries.
        let path = "Library/Containers/com.example.app/Data/Documents/"
            + String(repeating: "segment/", count: 15) + "file.txt"

        do {
            let catalog = try BackupCatalog(at: url, kekSource: kek)
            _ = catalog.record(manifest(syncID: syncID, runID: runID,
                                        started: day(0), finished: day(1),
                                        live: [entry(path, size: 123_456, mod: day(0))]))
            catalog.close()
        }

        let store = try EncryptedSQLiteStore(at: url, schema: "", kekSource: kek)
        defer { store.close() }

        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(
            store.handleForTesting, "SELECT LENGTH(payload) FROM entries WHERE run_id = ?",
            -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, BackupCatalog.uuidKeyData(runID))
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        let sealedSize = Int(sqlite3_column_int64(stmt, 0))

        // What the same row would have cost in the original format.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let legacy = CatalogVersion(
            runID: runID, syncID: syncID, kind: .live, path: path,
            size: 123_456, modTime: day(0), hash: nil, hashKind: nil,
            presence: .present,
            contentFs: BackupFs.appending("b2:Backup/Home", path),
            capturedAt: day(1))
        // +28 for the AES-GCM nonce and tag the sealed form carries.
        let legacySize = try encoder.encode(legacy).count + 28

        XCTAssertLessThan(sealedSize * 2, legacySize,
                          "compact payload \(sealedSize) B vs legacy \(legacySize) B")

        // …and the row still round-trips to exactly the same value.
        let reopened = try BackupCatalog(at: url, kekSource: kek)
        let version = try XCTUnwrap(reopened.versions(syncID: syncID, path: path).first)
        XCTAssertEqual(version.path, path)
        XCTAssertEqual(version.size, 123_456)
        XCTAssertEqual(version.modTime, day(0))
        XCTAssertEqual(version.capturedAt, day(1))
        XCTAssertEqual(version.contentFs, legacy.contentFs)
        XCTAssertEqual(version.presence, .present)
    }

    // MARK: - Carry-forward
    //
    // Measured on the real catalog: sync 5907B6FD's NEWEST run held ZERO entry
    // rows while its predecessor held 6,965, and 17 of 30 recorded runs held
    // nothing at all. The recorder chose its carry-forward source with
    // `latestRun` — newest BY CLOCK — so it inherited whichever run happened
    // to be last, recorded the emptiness as a tree, and handed the next run an
    // empty tree to inherit in turn. Retention had already learned to say
    // "newest run CARRYING A TREE" and that is the only reason the real 6,965
    // rows survived. These tests pin the same rule at the place that causes it.

    func testCarryForwardCopiesANonEmptyPredecessorTree() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        let tree = (0..<40).map { entry("docs/file\($0).txt", size: Int64($0), mod: day(0)) }
        let runID = UUID()
        XCTAssertTrue(catalog.record(manifest(syncID: syncID, runID: runID,
                                              started: day(0), finished: day(1), live: tree)))

        let source = try XCTUnwrap(catalog.latestRunCarryingLiveTree(syncID: syncID))
        XCTAssertEqual(source.runID, runID)

        let carried = BackupRunRecorder.carryForwardLiveTree(catalog: catalog, source: source)
        XCTAssertEqual(carried.entries.count, 40)
        XCTAssertEqual(carried.coverage, .full, "coverage is inherited, never invented")
        XCTAssertEqual(carried.source, .carriedForward(from: runID, rows: 40))
        XCTAssertEqual(Set(carried.entries.map(\.path)), Set(tree.map(\.path)))
        XCTAssertEqual(carried.entries.first { $0.path == "docs/file7.txt" }?.size, 7)
    }

    /// The failure the whole fix is about: nothing came back, and the run we
    /// copied from says there was something to copy. That must NOT be recorded
    /// as coverage — not `.none` ("no listing was taken"), not `.full` ("the
    /// destination is empty") — and it must be reportable without reading a log.
    func testCarryForwardFromAnUnavailableTreeIsReportedNotRecordedAsCoverage() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        let runID = UUID()
        _ = catalog.record(manifest(syncID: syncID, runID: runID, started: day(0), finished: day(1),
                                    live: (0..<25).map { entry("docs/f\($0).txt", mod: day(0)) }))

        let source = try XCTUnwrap(catalog.latestRunCarryingLiveTree(syncID: syncID))
        XCTAssertEqual(catalog.liveEntryRowCount(runID: runID), 25)

        // Take the rows away underneath it, exactly as a retention pass that
        // thinned the wrong run would.
        catalog.forget(syncID: syncID)
        XCTAssertEqual(catalog.liveEntryRowCount(runID: runID), 0)

        let carried = BackupRunRecorder.carryForwardLiveTree(catalog: catalog, source: source)
        XCTAssertTrue(carried.entries.isEmpty)
        XCTAssertEqual(carried.source, .carryForwardFailed(from: runID, expected: 0))
        XCTAssertEqual(carried.coverage, .partial,
                       "a copy that produced nothing is not evidence that the tree is empty")
        XCTAssertNotEqual(carried.coverage, .none)
        XCTAssertNotEqual(carried.coverage, .full)
    }

    /// `latestRun` is newest by clock and `latestRunCarryingLiveTree` is newest
    /// by tree, and on the real machine they disagree most of the time.
    func testCarrySourceIsTheNewestRunWithATreeNotTheNewestByClock() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        let treeRun = UUID()
        _ = catalog.record(manifest(syncID: syncID, runID: treeRun, started: day(0), finished: day(1),
                                    live: (0..<12).map { entry("a/\($0).txt", mod: day(0)) }))
        // Three runs of the kind that fills a real catalog: aborted, failed
        // before listing, enumeration came back empty.
        for index in 2...4 {
            _ = catalog.record(manifest(syncID: syncID, started: day(index), finished: day(index + 1),
                                        live: [], coverage: .none, outcome: .aborted))
        }

        XCTAssertNotEqual(catalog.latestRun(syncID: syncID)?.runID, treeRun,
                          "newest by clock is one of the empty runs")
        XCTAssertEqual(catalog.latestRunCarryingLiveTree(syncID: syncID)?.runID, treeRun)

        let source = try XCTUnwrap(catalog.latestRunCarryingLiveTree(syncID: syncID))
        XCTAssertEqual(BackupRunRecorder.carryForwardLiveTree(catalog: catalog, source: source)
                        .entries.count, 12,
                       "the tree that exists must be the one that is carried")
    }

    func testLatestRunCarryingLiveTreeIsNilWhenNoRunHasATree() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1), live: []))
        XCTAssertNotNil(catalog.latestRun(syncID: syncID))
        XCTAssertNil(catalog.latestRunCarryingLiveTree(syncID: syncID),
                     "nil means 'nothing to carry', which the caller must not read as 'empty'")
    }

    // MARK: - BLOB key column migration

    /// Rewrite a catalog file into the shape a build before the BLOB schema
    /// wrote it: 36-character UUID text, 64-character hex digests, `''` as the
    /// live-row snapshot sentinel, and the old partial-index predicate.
    ///
    /// Built by rewriting a real catalog rather than by hand-assembling one,
    /// so the legacy fixture and the modern one are the SAME rows — which is
    /// what makes "answers identically" a meaningful assertion.
    private func rewriteAsLegacyKeyColumns(
        at url: URL, uuids: [UUID], paths: [String], snapshotFsList: [String]
    ) throws {
        let store = try EncryptedSQLiteStore(at: url, schema: "", kekSource: kek)
        defer { store.close() }

        func run(_ sql: String, text: String, blob: Data) {
            var stmt: OpaquePointer?
            XCTAssertEqual(sqlite3_prepare_v2(store.handleForTesting, sql, -1, &stmt, nil), SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, text, -1, ENC_SQLITE_TRANSIENT)
            bind(stmt, 2, blob)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }

        for id in uuids {
            let key = BackupCatalog.uuidKeyData(id)
            for table in ["runs", "entries", "dirs"] {
                run("UPDATE \(table) SET run_id = ? WHERE run_id = ?", text: id.uuidString, blob: key)
                run("UPDATE \(table) SET sync_id = ? WHERE sync_id = ?", text: id.uuidString, blob: key)
            }
        }
        for path in paths {
            let hex = BackupCatalog.pathDigest(path)
            let key = BackupCatalog.pathDigestData(path)
            for table in ["entries", "dirs"] {
                run("UPDATE \(table) SET path_hash = ? WHERE path_hash = ?", text: hex, blob: key)
                run("UPDATE \(table) SET parent_hash = ? WHERE parent_hash = ?", text: hex, blob: key)
            }
        }
        for fs in snapshotFsList {
            run("UPDATE entries SET snapshot_hash = ? WHERE snapshot_hash = ?",
                text: BackupCatalog.pathDigest(fs), blob: BackupCatalog.pathDigestData(fs))
        }

        XCTAssertEqual(sqlite3_exec(store.handleForTesting, """
            UPDATE entries SET snapshot_hash = '' WHERE snapshot_hash IS NULL;
            DROP INDEX IF EXISTS idx_entries_snapshot_live_excluded;
            CREATE INDEX idx_entries_snapshot_live_excluded
                ON entries(sync_id, snapshot_hash) WHERE snapshot_hash <> '';
            DELETE FROM meta WHERE k = 'catalog_key_encoding';
            """, nil, nil, nil), SQLITE_OK)
    }

    /// Every path that ends up in a `path_hash` or `parent_hash` column for a
    /// set of entry paths: the files, their synthesised ancestor directories,
    /// and `""` for anything sitting at the tree root.
    private func keyedPaths(_ entryPaths: [String]) -> [String] {
        var out: Set<String> = [""]
        for path in entryPaths {
            out.insert(path)
            out.insert(BackupCatalog.parentPath(of: path))
            for directory in BackupCatalog.ancestorDirectories(of: path) {
                out.insert(directory)
                out.insert(BackupCatalog.parentPath(of: directory))
            }
        }
        return Array(out)
    }

    /// Everything a caller can ask a catalog, in one comparable value.
    private struct CatalogAnswers: Equatable {
        var runIDs: [UUID]
        var liveEntryPaths: [String]
        var rootChildren: [String]
        var docsChildren: [String]
        var docsChildrenOfRun: [String]
        var versionsOfDisplaced: [String]
        var earliest: [String]
        var resolverListing: [String]
        var resolverHistory: [String]
        var coverageEarliestRun: Date?
    }

    private func answers(from catalog: BackupCatalog, syncID: UUID, runID: UUID) -> CatalogAnswers {
        let resolver = PointInTimeResolver(catalog: catalog)
        return CatalogAnswers(
            runIDs: catalog.runs(syncID: syncID).map(\.runID),
            liveEntryPaths: catalog.allEntries(runID: runID, kind: .live).map(\.path).sorted(),
            rootChildren: catalog.knownChildren(syncID: syncID, directoryPath: "")
                .map { "\($0.path)|\($0.isDirectory)" },
            docsChildren: catalog.knownChildPaths(syncID: syncID, directoryPath: "docs"),
            docsChildrenOfRun: catalog.children(runID: runID, kind: .live, directoryPath: "docs")
                .map { "\($0.path)|\($0.size)|\($0.contentFs)" },
            versionsOfDisplaced: catalog.versions(syncID: syncID, path: "docs/displaced.txt")
                .map { "\($0.kind.rawValue)|\($0.size)|\($0.presence.rawValue)|\($0.contentFs)" },
            earliest: [day(0), day(1), day(3)].map {
                catalog.earliestVersionAfter(syncID: syncID, path: "docs/displaced.txt", date: $0)
                    .map { "\($0.size)@\($0.capturedAt.timeIntervalSince1970)" } ?? "nil"
            },
            resolverListing: resolver.listing(syncID: syncID, directoryPath: "docs", asOf: day(2))
                .items.map { "\($0.path)|\($0.state.rawValue)|\($0.size)" },
            resolverHistory: resolver.history(syncID: syncID, path: "docs/displaced.txt")
                .map { "\($0.state.rawValue)|\($0.size)" },
            coverageEarliestRun: UnifiedRecoveryIndex(catalog: catalog, reachability: { _ in .unknown })
                .allDestinations.first?.coverage.earliestRunAt)
    }

    /// A catalog with the shapes that matter: nested directories, a live tree,
    /// a displaced version in a dated snapshot, and two runs.
    private func seedMigrationFixture(at url: URL) throws -> (syncID: UUID, liveRun: UUID,
                                                              versionRun: UUID, paths: [String],
                                                              snapshotFs: String) {
        let syncID = UUID()
        let versionRun = UUID()
        let liveRun = UUID()
        let snapshotFs = "b2:.versions/2026-06-01"
        let live = ["a.txt", "docs/displaced.txt", "docs/keep.txt", "docs/deep/nested/leaf.txt"]

        let catalog = try BackupCatalog(at: url, kekSource: kek)
        XCTAssertTrue(catalog.record(manifest(
            syncID: syncID, runID: versionRun, started: day(0), finished: day(1),
            backupDirFs: snapshotFs,
            live: live.map { entry($0, size: 10, mod: day(0)) },
            versioned: [entry("docs/displaced.txt", size: 99, mod: day(0))])))
        XCTAssertTrue(catalog.record(manifest(
            syncID: syncID, runID: liveRun, started: day(2), finished: day(3),
            live: live.map { entry($0, size: 20, mod: day(2)) })))
        catalog.close()
        return (syncID, liveRun, versionRun, live, snapshotFs)
    }

    /// The load-bearing migration test: a REAL legacy-shaped file, the answers
    /// it gives before the conversion, and the identical answers afterwards.
    func testMigratedCatalogAnswersIdenticallyToALegacyOne() throws {
        let url = tempDir.appendingPathComponent("migrate.sqlite")
        let fixture = try seedMigrationFixture(at: url)
        try rewriteAsLegacyKeyColumns(
            at: url,
            uuids: [fixture.syncID, fixture.liveRun, fixture.versionRun],
            paths: keyedPaths(fixture.paths),
            snapshotFsList: [fixture.snapshotFs])

        let legacy = try BackupCatalog(at: url, kekSource: kek)
        let before = answers(from: legacy, syncID: fixture.syncID, runID: fixture.liveRun)
        XCTAssertEqual(before.liveEntryPaths.count, 4, "the legacy fixture has to be readable at all")
        XCTAssertFalse(before.versionsOfDisplaced.isEmpty)

        let outcome = legacy.migrateKeyColumnsToBlobIfNeeded(chunkSize: 3)
        XCTAssertTrue(outcome.completed, outcome.summary)
        XCTAssertFalse(outcome.alreadyMigrated)
        XCTAssertEqual(outcome.runsCopied, 2)

        // Same object, same connection: the swap flipped the encoding under it.
        XCTAssertEqual(answers(from: legacy, syncID: fixture.syncID, runID: fixture.liveRun), before)

        // …and after a close/reopen, which is where the encoding is detected
        // from the file rather than remembered.
        legacy.close()
        let reopened = try BackupCatalog(at: url, kekSource: kek)
        XCTAssertEqual(answers(from: reopened, syncID: fixture.syncID, runID: fixture.liveRun), before)

        // markPruned still finds its rows, and still flips presence in place.
        XCTAssertEqual(reopened.markPruned(syncID: fixture.syncID, snapshotFs: fixture.snapshotFs,
                                           prunedAt: day(9)), 1)
        let pruned = try XCTUnwrap(reopened.versions(syncID: fixture.syncID, path: "docs/displaced.txt")
                                    .first { $0.kind == .versioned })
        XCTAssertEqual(pruned.presence, .prunedByRetention)
        XCTAssertEqual(pruned.contentFs, "b2:.versions/2026-06-01/docs/displaced.txt")

        // And the keys really are 16-byte blobs now.
        let store = try EncryptedSQLiteStore(at: url, schema: "", kekSource: kek)
        defer { store.close() }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(store.handleForTesting,
            "SELECT typeof(run_id), length(run_id), typeof(path_hash), length(path_hash) FROM entries LIMIT 1",
            -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(String(cString: sqlite3_column_text(stmt, 0)), "blob")
        XCTAssertEqual(sqlite3_column_int(stmt, 1), 16)
        XCTAssertEqual(String(cString: sqlite3_column_text(stmt, 2)), "blob")
        XCTAssertEqual(sqlite3_column_int(stmt, 3), 16)
    }

    /// Interrupt it, run it again, run it a third time on an already-converted
    /// file. None of those may lose or duplicate a row.
    func testKeyColumnMigrationIsIdempotentAndResumable() throws {
        let url = tempDir.appendingPathComponent("resume.sqlite")
        let fixture = try seedMigrationFixture(at: url)
        try rewriteAsLegacyKeyColumns(
            at: url,
            uuids: [fixture.syncID, fixture.liveRun, fixture.versionRun],
            paths: keyedPaths(fixture.paths),
            snapshotFsList: [fixture.snapshotFs])

        let catalog = try BackupCatalog(at: url, kekSource: kek)
        let before = catalog.storageReport()
        let expected = answers(from: catalog, syncID: fixture.syncID, runID: fixture.liveRun)

        // A pass with no time left copies nothing and swaps nothing — the
        // catalog is still fully readable in its legacy shape.
        let cut = catalog.migrateKeyColumnsToBlobIfNeeded(chunkSize: 2, budget: -1)
        XCTAssertFalse(cut.completed)
        XCTAssertNotNil(cut.refusal)
        XCTAssertEqual(answers(from: catalog, syncID: fixture.syncID, runID: fixture.liveRun), expected,
                       "an abandoned migration must leave the source tables authoritative")

        XCTAssertTrue(catalog.migrateKeyColumnsToBlobIfNeeded(chunkSize: 2).completed)

        let again = catalog.migrateKeyColumnsToBlobIfNeeded()
        XCTAssertTrue(again.alreadyMigrated)
        XCTAssertFalse(again.completed)
        XCTAssertEqual(again.entriesCopied, 0)

        let after = catalog.storageReport()
        XCTAssertEqual(after.entries, before.entries, "no row may be lost or duplicated")
        XCTAssertEqual(after.directories, before.directories)
        XCTAssertEqual(after.runs, before.runs)
        XCTAssertEqual(after.versionedEntries, before.versionedEntries)
        XCTAssertEqual(answers(from: catalog, syncID: fixture.syncID, runID: fixture.liveRun), expected)

        // Reopening finds the marker rather than re-detecting a legacy file.
        catalog.close()
        let reopened = try BackupCatalog(at: url, kekSource: kek)
        XCTAssertTrue(reopened.migrateKeyColumnsToBlobIfNeeded().alreadyMigrated)
    }

    /// The migration keeps writing possible, so the swap has to reconcile what
    /// changed behind it: rows added, rows deleted, rows re-sealed in place.
    func testMigrationSwapReconcilesRowsWrittenWhileItRan() throws {
        let url = tempDir.appendingPathComponent("concurrent.sqlite")
        let fixture = try seedMigrationFixture(at: url)
        try rewriteAsLegacyKeyColumns(
            at: url,
            uuids: [fixture.syncID, fixture.liveRun, fixture.versionRun],
            paths: keyedPaths(fixture.paths),
            snapshotFsList: [fixture.snapshotFs])

        let catalog = try BackupCatalog(at: url, kekSource: kek)
        // Stage the chunks but stop before the swap.
        XCTAssertFalse(catalog.migrateKeyColumnsToBlobIfNeeded(chunkSize: 2, budget: -1).completed)

        // Now write, in the legacy shape, exactly the things the swap has to
        // notice: a brand-new run, a run re-recorded SMALLER (which deletes
        // rows and then reinserts the survivors onto the rowids the delete
        // just freed — the reuse the reconcile has to see through), and a
        // payload re-sealed in place.
        let lateRun = UUID()
        XCTAssertTrue(catalog.record(manifest(
            syncID: fixture.syncID, runID: lateRun, started: day(4), finished: day(5),
            live: [entry("docs/late.txt", size: 7, mod: day(4))])))
        XCTAssertTrue(catalog.record(manifest(
            syncID: fixture.syncID, runID: fixture.liveRun, started: day(2), finished: day(3),
            live: [entry("a.txt", size: 33, mod: day(2)),
                   entry("docs/keep.txt", size: 33, mod: day(2))])))
        XCTAssertEqual(catalog.markPruned(syncID: fixture.syncID, snapshotFs: fixture.snapshotFs,
                                          prunedAt: day(9)), 1)
        let expected = answers(from: catalog, syncID: fixture.syncID, runID: fixture.liveRun)
        XCTAssertEqual(expected.liveEntryPaths, ["a.txt", "docs/keep.txt"])

        XCTAssertTrue(catalog.migrateKeyColumnsToBlobIfNeeded().completed)

        XCTAssertEqual(answers(from: catalog, syncID: fixture.syncID, runID: fixture.liveRun), expected)
        XCTAssertEqual(catalog.allEntries(runID: lateRun, kind: .live).map(\.path), ["docs/late.txt"],
                       "a run recorded after the chunk pass must survive the swap")
        XCTAssertEqual(catalog.versions(syncID: fixture.syncID, path: "docs/displaced.txt")
                        .first { $0.kind == .versioned }?.presence, .prunedByRetention,
                       "a payload re-sealed after it was staged must not be rolled back")
        // Nothing left to prune, i.e. the re-sealed row is genuinely the one
        // the migrated table holds.
        XCTAssertEqual(catalog.markPruned(syncID: fixture.syncID, snapshotFs: fixture.snapshotFs,
                                          prunedAt: day(9)), 0)
    }

    /// A fresh catalog is born in the BLOB shape and needs no migration.
    func testFreshCatalogIsAlreadyInTheBlobShape() throws {
        let catalog = try makeCatalog()
        XCTAssertTrue(catalog.migrateKeyColumnsToBlobIfNeeded().alreadyMigrated)
        let syncID = UUID()
        _ = catalog.record(manifest(syncID: syncID, started: day(0), finished: day(1),
                                    live: [entry("a.txt", mod: day(0))]))
        XCTAssertEqual(catalog.knownChildPaths(syncID: syncID, directoryPath: ""), ["a.txt"])
        XCTAssertTrue(catalog.migrateKeyColumnsToBlobIfNeeded().alreadyMigrated)
    }

    /// Truncating the hex of a SHA-256 must be the same 16 bytes as hashing
    /// and truncating — otherwise the migration would silently re-key every
    /// row and orphan the whole catalog.
    func testLegacyHexTruncationMatchesTheBlobDigest() throws {
        for path in ["", "a.txt", "docs/deep/nested/leaf.txt", "Ünïcode/påth.txt"] {
            XCTAssertEqual(BackupCatalog.digestKey(fromLegacyHex: BackupCatalog.pathDigest(path)),
                           BackupCatalog.pathDigestData(path), path)
        }
        XCTAssertEqual(BackupCatalog.pathDigestData("a.txt").count, 16)
        XCTAssertNil(BackupCatalog.digestKey(fromLegacyHex: ""))
        XCTAssertNil(BackupCatalog.digestKey(fromLegacyHex: "not hex at all, not even close!!"))
    }

    func testEmptyCatalogAnswersEverythingWithoutCrashing() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        XCTAssertTrue(catalog.runs(syncID: syncID).isEmpty)
        XCTAssertNil(catalog.latestRun(syncID: syncID))
        XCTAssertTrue(catalog.versions(syncID: syncID, path: "a.txt").isEmpty)
        XCTAssertTrue(catalog.knownChildPaths(syncID: syncID, directoryPath: "").isEmpty)
        XCTAssertNil(catalog.earliestVersionAfter(syncID: syncID, path: "a.txt", date: day(0)))
        XCTAssertEqual(catalog.compact(syncID: syncID, olderThan: day(0), minimumRuns: 1), 0)
        XCTAssertEqual(catalog.markPruned(syncID: syncID, snapshotFs: "b2:nope", prunedAt: day(0)), 0)
        catalog.forget(syncID: syncID)
    }

    // MARK: - The live-tree walk must not monopolise the shared rclone queue
    //
    // Every rclone call in the app shares ONE serial Go queue, and a whole-tree
    // enumeration holds it for minutes. Forcing one after every run that moved
    // a file meant it was held almost continuously: the merge check, which
    // needs six small listings, waited fifteen minutes and never got a turn.

    private func stats(transferred: Int = 0) -> BackupManifest.Stats {
        BackupManifest.Stats(filesTransferred: transferred, filesDeleted: 0,
                             filesChecked: 0, bytesTransferred: 0, errors: 0)
    }

    private func summary(coverage: BackupManifest.TreeCoverage,
                         finished: Date) -> BackupRunSummary {
        BackupRunSummary(
            runID: UUID(), syncID: UUID(), syncName: "s",
            startedAt: finished.addingTimeInterval(-60), finishedAt: finished,
            sourceFs: "/src", destinationFs: "R:dst", backupDirFs: nil,
            outcome: .completed, treeCoverage: coverage,
            stats: stats(), versionedEntryCount: 0, liveEntryCount: 40)
    }

    func testTransferNoLongerForcesAFullReWalk() {
        let now = Date()
        XCTAssertFalse(
            BackupRunRecorder.shouldEnumerateLiveTree(
                stats: stats(transferred: 40),
                outcome: .completed,
                treeSource: summary(coverage: .full, finished: now),
                now: now),
            "a recent tree is carried; moving files is not a reason to re-walk")
    }

    func testStaleTreeIsStillRefreshed() {
        let now = Date()
        let old = summary(coverage: .full,
                          finished: now.addingTimeInterval(-BackupRunRecorder.liveTreeRefreshInterval - 60))
        XCTAssertTrue(
            BackupRunRecorder.shouldEnumerateLiveTree(
                stats: stats(), outcome: .completed, treeSource: old, now: now))
    }

    func testCarriedPartialTreeIsStillCarryable() {
        // A run that moved files records `.partial`. If that disqualified the
        // tree the forced walk would return by the back door — once per
        // transferring run, which is exactly what was removed.
        let now = Date()
        XCTAssertFalse(
            BackupRunRecorder.shouldEnumerateLiveTree(
                stats: stats(transferred: 1),
                outcome: .completed,
                treeSource: summary(coverage: .partial, finished: now),
                now: now))
    }

    func testNoTreeAtAllStillEnumerates() {
        let now = Date()
        XCTAssertTrue(
            BackupRunRecorder.shouldEnumerateLiveTree(
                stats: stats(), outcome: .completed, treeSource: nil, now: now))
        XCTAssertTrue(
            BackupRunRecorder.shouldEnumerateLiveTree(
                stats: stats(), outcome: .completed,
                treeSource: summary(coverage: .none, finished: now), now: now))
    }

    func testTreeCarriedAcrossATransferIsNotCalledFull() throws {
        let catalog = try makeCatalog()
        let syncID = UUID()
        let tree = (0..<10).map { entry("docs/f\($0)", size: 1, mod: day(0)) }
        let runID = UUID()
        XCTAssertTrue(catalog.record(manifest(syncID: syncID, runID: runID,
                                              started: day(0), finished: day(1), live: tree)))
        let source = try XCTUnwrap(catalog.latestRunCarryingLiveTree(syncID: syncID))

        let honest = BackupRunRecorder.carryForwardLiveTree(
            catalog: catalog, source: source, knownStale: true)
        XCTAssertEqual(honest.entries.count, 10, "the rows are still carried")
        XCTAssertEqual(honest.coverage, .partial,
                       "the destination moved under it — it may not claim .full")
    }

}
