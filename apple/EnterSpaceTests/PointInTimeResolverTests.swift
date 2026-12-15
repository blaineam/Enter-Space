//
//  PointInTimeResolverTests.swift
//  EnterSpaceTests
//
//  The reconstruction engine. These tests ARE the specification — every one of
//  them corresponds to a way the old Time Portal lied to the user:
//
//    - a file copied once and never touched appeared in NO backup directory, so
//      browsing "June 1" showed nothing → `testUnmodifiedFileResolvesToLiveCopy`
//    - a file edited since June 1 showed its CURRENT contents, because the UI
//      read the live tree → `testModifiedFileResolvesToSnapshotNotLive`
//    - a file DELETED since June 1 was invisible everywhere, since it exists in
//      no live tree at all → `testDeletedFileStillAppearsInListing`, the single
//      most important behaviour in this file
//    - a file created after June 1 was shown as if it had always been there →
//      `testFileCreatedAfterInstantIsAbsent`
//    - a version removed by retention was silently omitted, which reads as
//      "never backed up" → `testPrunedVersionIsReportedNotDropped`
//    - three edits since June 1 restored the LAST version, not the one that was
//      actually live on June 1 → `testEarliestSnapshotAfterInstantWins`
//    - an inference made while version history was off was presented with the
//      same confidence as a manifest fact → `testGapInVersionHistoryIsUncertain`
//    - an unbuilt catalog rendered as an empty backup → `testEmptyCatalogReportsNoData`
//
//  Everything runs against a real `BackupCatalog` in a temp directory with a
//  fixed-string KEK. No network, no rclone, no main actor.
//

import XCTest
@testable import EnterSpace

final class PointInTimeResolverTests: XCTestCase {

    private var tempDir: URL!
    private let kek: EncryptedSQLiteKEKSource = .rotatingPassword { "point-in-time-test-password" }

    private let epoch = Date(timeIntervalSince1970: 1_770_000_000)
    private func day(_ n: Int) -> Date { epoch.addingTimeInterval(TimeInterval(n) * 86_400) }

    private let syncID = UUID()
    private let destinationFs = "b2:Backup/Home"

    /// The instant every scenario asks about.
    private var asOf: Date { day(2) }

    private var catalog: BackupCatalog!
    private var resolver: PointInTimeResolver!

    /// Run IDs kept so assertions can name the run an item came from.
    private var run1 = UUID(), run2 = UUID(), run3 = UUID(), run4 = UUID()

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PointInTimeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        catalog = try BackupCatalog(at: tempDir.appendingPathComponent("catalog.sqlite"), kekSource: kek)
        resolver = PointInTimeResolver(catalog: catalog)
    }

    override func tearDownWithError() throws {
        catalog?.close()
        catalog = nil
        resolver = nil
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    // MARK: - Fixture

    private func entry(_ path: String, size: Int64 = 100, mod: Date) -> BackupManifest.Entry {
        BackupManifest.Entry(path: path, size: size, modTime: mod, presence: .present)
    }

    private func record(
        runID: UUID, started: Date, finished: Date,
        backupDirFs: String?,
        live: [BackupManifest.Entry],
        versioned: [BackupManifest.Entry] = [],
        coverage: BackupManifest.TreeCoverage = .full,
        versionedComplete: Bool? = true
    ) {
        let manifest = BackupManifest(
            runID: runID, syncID: syncID, syncName: "Home → B2",
            startedAt: started, finishedAt: finished,
            sourceFs: "/Users/me", destinationFs: destinationFs,
            backupDirFs: backupDirFs, outcome: .completed,
            stats: BackupManifest.Stats(filesTransferred: 1),
            versionedEntries: versioned, versionedComplete: backupDirFs == nil ? nil : versionedComplete,
            liveEntries: live, treeCoverage: coverage)
        XCTAssertTrue(catalog.record(manifest))
    }

    /// The canonical history every test in this file reasons about.
    ///
    ///   day 1  run1  everything exists, untouched since day 0
    ///   ── asOf = day 2 ──────────────────────────────────────────────
    ///   day 3  run2  edited.txt + multi.txt replaced; created.txt appears
    ///   day 4  run3  deleted.txt removed; multi.txt replaced again
    ///   day 5  run4  pruned.txt removed (its snapshot is later pruned)
    ///
    /// `unchanged.txt` and `docs/report.pdf` are never touched — the case that
    /// used to show nothing at all.
    private func buildCanonicalHistory() {
        record(runID: run1, started: day(0), finished: day(1),
               backupDirFs: "b2:.versions/d1",
               live: [entry("unchanged.txt", size: 10, mod: day(0)),
                      entry("edited.txt", size: 20, mod: day(0)),
                      entry("deleted.txt", size: 30, mod: day(0)),
                      entry("pruned.txt", size: 40, mod: day(0)),
                      entry("multi.txt", size: 50, mod: day(0)),
                      entry("docs/report.pdf", size: 60, mod: day(0))])

        record(runID: run2, started: day(2).addingTimeInterval(3600), finished: day(3),
               backupDirFs: "b2:.versions/d3",
               live: [entry("unchanged.txt", size: 10, mod: day(0)),
                      entry("edited.txt", size: 21, mod: day(3)),
                      entry("deleted.txt", size: 30, mod: day(0)),
                      entry("pruned.txt", size: 40, mod: day(0)),
                      entry("multi.txt", size: 51, mod: day(3)),
                      entry("created.txt", size: 70, mod: day(3)),
                      entry("docs/report.pdf", size: 60, mod: day(0))],
               versioned: [entry("edited.txt", size: 20, mod: day(0)),
                           entry("multi.txt", size: 50, mod: day(0))])

        record(runID: run3, started: day(3).addingTimeInterval(3600), finished: day(4),
               backupDirFs: "b2:.versions/d4",
               live: [entry("unchanged.txt", size: 10, mod: day(0)),
                      entry("edited.txt", size: 21, mod: day(3)),
                      entry("pruned.txt", size: 40, mod: day(0)),
                      entry("multi.txt", size: 52, mod: day(4)),
                      entry("created.txt", size: 70, mod: day(3)),
                      entry("docs/report.pdf", size: 60, mod: day(0))],
               versioned: [entry("deleted.txt", size: 30, mod: day(0)),
                           entry("multi.txt", size: 51, mod: day(3))])

        record(runID: run4, started: day(4).addingTimeInterval(3600), finished: day(5),
               backupDirFs: "b2:.versions/d5",
               live: [entry("unchanged.txt", size: 10, mod: day(0)),
                      entry("edited.txt", size: 21, mod: day(3)),
                      entry("multi.txt", size: 52, mod: day(4)),
                      entry("created.txt", size: 70, mod: day(3)),
                      entry("docs/report.pdf", size: 60, mod: day(0))],
               versioned: [entry("pruned.txt", size: 40, mod: day(0))])
    }

    private func listingItems(_ directory: String = "") -> [String: ResolvedItem] {
        let listing = resolver.listing(syncID: syncID, directoryPath: directory, asOf: asOf)
        return Dictionary(uniqueKeysWithValues: listing.items.map { ($0.path, $0) })
    }

    // MARK: - Rule 2: nothing displaced it → the live copy is the content

    func testUnmodifiedFileResolvesToLiveCopy() throws {
        buildCanonicalHistory()
        let item = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "unchanged.txt", asOf: asOf))
        XCTAssertEqual(item.state, .unchangedSince)
        XCTAssertEqual(item.contentFs, "b2:Backup/Home/unchanged.txt")
        XCTAssertEqual(item.size, 10)
        XCTAssertEqual(item.modTime, day(0))
        XCTAssertEqual(item.confidence, .inferred,
                       "Version history was continuously on, so the inference is sound")
        if case .liveDestination = item.origin {} else {
            XCTFail("Expected the live destination as the origin, got \(item.origin)")
        }
    }

    // MARK: - Rule 1: something displaced it → the snapshot is the content

    func testModifiedFileResolvesToSnapshotNotLive() throws {
        buildCanonicalHistory()
        let item = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "edited.txt", asOf: asOf))
        XCTAssertEqual(item.state, .modifiedSince)
        XCTAssertEqual(item.contentFs, "b2:.versions/d3/edited.txt")
        XCTAssertNotEqual(item.contentFs, "b2:Backup/Home/edited.txt",
                          "Restoring the LIVE copy would hand the user the post-edit file")
        XCTAssertEqual(item.size, 20, "The size as of the instant, not the current size")
        XCTAssertEqual(item.modTime, day(0))
        XCTAssertEqual(item.confidence, .authoritative)
        XCTAssertEqual(item.origin, .snapshot(runID: run2, capturedAt: day(3)))
    }

    func testEarliestSnapshotAfterInstantWins() throws {
        buildCanonicalHistory()
        // multi.txt was displaced twice after `asOf` (day 3 and day 4). Only the
        // FIRST displacement carries the bytes that were live at day 2.
        let item = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "multi.txt", asOf: asOf))
        XCTAssertEqual(item.contentFs, "b2:.versions/d3/multi.txt")
        XCTAssertEqual(item.size, 50)
        XCTAssertEqual(item.modTime, day(0))
        XCTAssertEqual(item.origin, .snapshot(runID: run2, capturedAt: day(3)))

        // …and asking about a LATER instant walks forward to the next one.
        let later = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "multi.txt", asOf: day(3).addingTimeInterval(60)))
        XCTAssertEqual(later.contentFs, "b2:.versions/d4/multi.txt")
        XCTAssertEqual(later.size, 51)
    }

    // MARK: - The regression that matters most

    func testDeletedFileStillAppearsInListing() throws {
        buildCanonicalHistory()
        let items = listingItems()
        let deleted = try XCTUnwrap(items["deleted.txt"],
                                    "A file deleted after the instant exists in NO live tree — if the "
                                    + "listing is built from live entries it vanishes, which is the bug")
        XCTAssertEqual(deleted.state, .deletedSince)
        XCTAssertEqual(deleted.contentFs, "b2:.versions/d4/deleted.txt")
        XCTAssertEqual(deleted.size, 30)
        XCTAssertEqual(deleted.confidence, .authoritative)
        XCTAssertEqual(deleted.origin, .snapshot(runID: run3, capturedAt: day(4)))
    }

    /// The run that removed the file is the newest one, and it finished at a
    /// time with a fraction of a second, as every real run does. A run
    /// summary's finish time comes back without the fraction, so comparing it
    /// to the displacement's own timestamp put the run a hair BEFORE its own
    /// displacement and the deletion read as "changed, uncertain".
    func testDeletionByTheNewestRunIsProvenByThatRunsOwnFullListing() throws {
        record(runID: run1, started: day(0), finished: day(1).addingTimeInterval(0.25),
               backupDirFs: "b2:.versions/d1",
               live: [entry("kept.txt", size: 10, mod: day(0)),
                      entry("deleted.txt", size: 30, mod: day(0))])
        record(runID: run2, started: day(2).addingTimeInterval(3600), finished: day(3).addingTimeInterval(0.75),
               backupDirFs: "b2:.versions/d3",
               live: [entry("kept.txt", size: 10, mod: day(0))],
               versioned: [entry("deleted.txt", size: 30, mod: day(0))])
        let item = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "deleted.txt", asOf: asOf))
        XCTAssertEqual(item.state, .deletedSince)
        XCTAssertEqual(item.confidence, .authoritative)
        XCTAssertEqual(item.contentFs, "b2:.versions/d3/deleted.txt")
    }

    func testDeletedFileResolvesDirectlyToo() throws {
        buildCanonicalHistory()
        let item = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "deleted.txt", asOf: asOf))
        XCTAssertEqual(item.state, .deletedSince)
    }

    func testDeletedFileIsGoneOnceTheInstantIsAfterTheDeletion() {
        buildCanonicalHistory()
        // Asking about day 4.5 — after the run that deleted it — must NOT show it.
        XCTAssertNil(resolver.resolve(syncID: syncID, path: "deleted.txt",
                                      asOf: day(4).addingTimeInterval(3600)))
    }

    // MARK: - Files that did not exist yet

    func testFileCreatedAfterInstantIsAbsent() {
        buildCanonicalHistory()
        XCTAssertNil(resolver.resolve(syncID: syncID, path: "created.txt", asOf: asOf),
                     "Its live modTime is after the instant and nothing captured a prior version")
        XCTAssertNil(listingItems()["created.txt"])
    }

    func testFileCreatedAfterInstantAppearsOnceTheInstantIsLaterThanItsModTime() throws {
        buildCanonicalHistory()
        let item = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "created.txt",
                                                  asOf: day(3).addingTimeInterval(60)))
        XCTAssertEqual(item.state, .unchangedSince)
    }

    // MARK: - Pruned content: reported, never dropped

    func testPrunedVersionIsReportedNotDropped() throws {
        buildCanonicalHistory()
        // Retention removes the day-5 snapshot, which held the only copy of
        // pruned.txt as it stood at the instant.
        XCTAssertEqual(catalog.markPruned(syncID: syncID, snapshotFs: "b2:.versions/d5", prunedAt: day(9)), 1)

        let item = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "pruned.txt", asOf: asOf))
        XCTAssertEqual(item.state, .prunedUnavailable)
        XCTAssertNil(item.contentFs, "There are no bytes to point at")
        XCTAssertEqual(item.confidence, .authoritative,
                       "We know exactly what was here and that it is gone")

        let listed = try XCTUnwrap(listingItems()["pruned.txt"],
                                   "Omitting a pruned path reads to the user as 'never backed up'")
        XCTAssertEqual(listed.state, .prunedUnavailable)
    }

    func testPrunedPathIsSurfacedInTheRestorePlanAsUnavailable() throws {
        buildCanonicalHistory()
        _ = catalog.markPruned(syncID: syncID, snapshotFs: "b2:.versions/d5", prunedAt: day(9))
        let plan = resolver.restorePlan(syncID: syncID, path: "", asOf: asOf, recursive: true)
        XCTAssertTrue(plan.unavailable.contains { $0.path == "pruned.txt" },
                      "A restore that silently skips files is the failure this subsystem exists to end")
        XCTAssertFalse(plan.steps.contains { $0.relativeDestinationPath == "pruned.txt" })
    }

    // MARK: - Confidence

    func testGapInVersionHistoryIsUncertain() throws {
        // Same shape as the canonical history, except run3 ran with version
        // history OFF. A modification during that run would have left no trace,
        // so "nothing displaced it" stops proving "unchanged since".
        record(runID: run1, started: day(0), finished: day(1),
               backupDirFs: "b2:.versions/d1",
               live: [entry("unchanged.txt", size: 10, mod: day(0))])
        record(runID: run2, started: day(2).addingTimeInterval(3600), finished: day(3),
               backupDirFs: "b2:.versions/d3",
               live: [entry("unchanged.txt", size: 10, mod: day(0))])
        record(runID: run3, started: day(3).addingTimeInterval(3600), finished: day(4),
               backupDirFs: nil,
               live: [entry("unchanged.txt", size: 10, mod: day(0))])

        let item = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "unchanged.txt", asOf: asOf))
        XCTAssertEqual(item.state, .unchangedSince)
        XCTAssertEqual(item.confidence, .uncertain,
                       "Must NOT claim `.inferred` — the inference is unsound across the gap")

        let listing = resolver.listing(syncID: syncID, directoryPath: "", asOf: asOf)
        guard case .degraded(let reason) = listing.coverage else {
            return XCTFail("Expected degraded coverage, got \(listing.coverage)")
        }
        XCTAssertFalse(reason.isEmpty, "The banner copy is user-facing and must say something")
    }

    /// A listing that was cut short says nothing about versions. With every
    /// version recorded, "nothing displaced it" still holds. The view itself
    /// can be short, because no whole listing was taken since the instant.
    func testPartialListingDegradesTheViewButNotARecordedFile() throws {
        record(runID: run1, started: day(0), finished: day(1),
               backupDirFs: "b2:.versions/d1",
               live: [entry("unchanged.txt", size: 10, mod: day(0))])
        record(runID: run2, started: day(2).addingTimeInterval(3600), finished: day(3),
               backupDirFs: "b2:.versions/d3",
               live: [entry("unchanged.txt", size: 10, mod: day(0))],
               coverage: .partial)

        let item = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "unchanged.txt", asOf: asOf))
        XCTAssertEqual(item.confidence, .inferred)
        if case .degraded = resolver.listing(syncID: syncID, directoryPath: "", asOf: asOf).coverage {} else {
            XCTFail("A run that never finished listing the destination must degrade coverage")
        }
    }

    // MARK: - Version records decide confidence

    private func buildCarriedHistory(versionedComplete: Bool?) {
        record(runID: run1, started: day(0), finished: day(1),
               backupDirFs: "b2:.versions/d1",
               live: [entry("same.txt", mod: day(0)), entry("old.txt", size: 1, mod: day(0))])
        record(runID: run2, started: day(2).addingTimeInterval(3600), finished: day(3),
               backupDirFs: "b2:.versions/d3",
               live: [entry("same.txt", mod: day(0))],
               versioned: [entry("old.txt", size: 1, mod: day(0))],
               coverage: .partial, versionedComplete: versionedComplete)
        record(runID: run3, started: day(3).addingTimeInterval(3600), finished: day(4),
               backupDirFs: "b2:.versions/d4", live: [entry("same.txt", mod: day(0))])
    }

    func testARunThatLostVersionsLeavesAMarkAndAWarning() throws {
        buildCarriedHistory(versionedComplete: false)
        let listing = resolver.listing(syncID: syncID, directoryPath: "", asOf: asOf)
        XCTAssertEqual(listing.items.first { $0.path == "same.txt" }?.confidence, .uncertain)
        guard case .degraded = listing.coverage else { return XCTFail("expected a warning") }
    }

    func testRecordedVersionsNeedNoMarkAndNoWarning() throws {
        buildCarriedHistory(versionedComplete: true)
        let listing = resolver.listing(syncID: syncID, directoryPath: "", asOf: asOf)
        XCTAssertEqual(listing.coverage, .complete)
        XCTAssertFalse(listing.items.contains { $0.confidence == .uncertain })
    }

    func testRunsRecordedBeforeCompletenessWasStoredAreTrusted() {
        buildCarriedHistory(versionedComplete: nil)
        XCTAssertEqual(resolver.listing(syncID: syncID, directoryPath: "", asOf: asOf).coverage, .complete)
    }

    func testOlderRunWithDeletionsAndNoSavedVersionsIsNotTrusted() {
        var summary = BackupRunSummary(
            runID: UUID(), syncID: syncID, syncName: "s", startedAt: day(0), finishedAt: day(1),
            sourceFs: "/s", destinationFs: destinationFs, backupDirFs: "b2:.versions/d",
            outcome: .completed, treeCoverage: .full,
            stats: BackupManifest.Stats(filesDeleted: 3),
            versionedEntryCount: 0, liveEntryCount: 0)
        XCTAssertTrue(summary.mayHaveUnrecordedVersions)
        summary.versionedComplete = true
        XCTAssertFalse(summary.mayHaveUnrecordedVersions)
    }

    func testCompletenessSurvivesTheManifestCopy() throws {
        let manifest = BackupManifest(
            syncID: syncID, syncName: "s", startedAt: day(0), finishedAt: day(1),
            sourceFs: "/s", destinationFs: destinationFs, backupDirFs: "b2:.versions/d",
            outcome: .completed, versionedComplete: false)
        let decoded = BackupManifestCodec.decode(try BackupManifestCodec.encode(manifest))
        XCTAssertEqual(decoded?.versionedComplete, false)
    }

    func testOnlyAMissingFolderCountsAsNothingSaved() {
        func error(_ text: String) -> Error {
            NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
        }
        XCTAssertTrue(BackupRunRecorder.isMissingDirectory(error("failed to list backup contents: directory not found")))
        XCTAssertFalse(BackupRunRecorder.isMissingDirectory(error("failed to list backup contents: connection reset")))
    }

    // MARK: - A listing that was cut short proves nothing about what it missed
    //
    // The shape below is a real machine's home backup: the destination is big
    // enough that the live listing stops (entry cap / time budget) before it
    // reaches `Music/`, on every run after the first. Each test is one way
    // that silence used to be read as "gone".

    /// Day 1 lists everything. Days 3 and 4 are cut short and reach only
    /// `Library/…`; the Music library's database is rewritten before each, so
    /// each displaces a version.
    private func buildTruncatedListingHistory() {
        record(runID: run1, started: day(0), finished: day(1),
               backupDirFs: "b2:.versions/d1",
               live: [entry("Library/prefs.plist", size: 10, mod: day(0)),
                      entry("Music/Library.musicdb", size: 20, mod: day(0)),
                      entry("Music/sentinel", size: 8, mod: day(0))])
        record(runID: run2, started: day(2).addingTimeInterval(3600), finished: day(3),
               backupDirFs: "b2:.versions/d3",
               live: [entry("Library/prefs.plist", size: 10, mod: day(0))],
               versioned: [entry("Music/Library.musicdb", size: 20, mod: day(0))],
               coverage: .partial)
        record(runID: run3, started: day(3).addingTimeInterval(3600), finished: day(4),
               backupDirFs: "b2:.versions/d4",
               live: [entry("Library/prefs.plist", size: 10, mod: day(0))],
               versioned: [entry("Music/Library.musicdb", size: 21, mod: day(3))],
               coverage: .partial)
    }

    func testFileRewrittenPastATruncatedListingIsNotCalledDeleted() throws {
        buildTruncatedListingHistory()
        let item = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "Music/Library.musicdb", asOf: asOf))
        XCTAssertEqual(item.state, .modifiedSince,
                       "No run that listed the whole destination failed to see it, so nothing "
                       + "says it was deleted — it was replaced, and the listing never got that far")
        XCTAssertEqual(item.confidence, .inferred, "…and the saved bytes are not in doubt")
        XCTAssertEqual(item.contentFs, "b2:.versions/d3/Music/Library.musicdb",
                       "the content at T is the displaced version either way")
    }

    func testUntouchedFilePastATruncatedListingIsStillRecoverable() throws {
        buildTruncatedListingHistory()
        let item = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "Music/sentinel", asOf: asOf))
        XCTAssertEqual(item.state, .unchangedSince,
                       "A truncated listing that never reached this file must not turn its "
                       + "only copy into ‘Can’t be recovered’")
        XCTAssertEqual(item.confidence, .inferred, "every run recorded what it displaced")
        XCTAssertEqual(item.contentFs, "b2:Backup/Home/Music/sentinel")
    }

    func testFolderPastATruncatedListingIsNotCalledDeleted() throws {
        buildTruncatedListingHistory()
        let folder = try XCTUnwrap(listingItems()["Music"])
        XCTAssertTrue(folder.isDirectory)
        XCTAssertEqual(folder.state, .unchangedSince)

        let plan = resolver.restorePlan(syncID: syncID, path: "Music", asOf: asOf, recursive: true)
        XCTAssertEqual(Set(plan.steps.map(\.relativeDestinationPath)), ["Library.musicdb", "sentinel"])
        XCTAssertTrue(plan.unavailable.isEmpty, "everything under it can be produced")
    }

    func testAFullListingAfterwardsStillProvesADeletion() throws {
        buildTruncatedListingHistory()
        // A later run gets all the way through and sees neither Music file.
        record(runID: run4, started: day(4).addingTimeInterval(3600), finished: day(5),
               backupDirFs: "b2:.versions/d5",
               live: [entry("Library/prefs.plist", size: 10, mod: day(0))])

        let db = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "Music/Library.musicdb", asOf: asOf))
        XCTAssertEqual(db.state, .deletedSince)
        XCTAssertEqual(db.confidence, .authoritative)

        let sentinel = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "Music/sentinel", asOf: asOf))
        XCTAssertEqual(sentinel.state, .unknown,
                       "gone from a full listing with no version captured: known about, not producible")
    }

    // MARK: - Files the catalog never recorded at all
    //
    // Past the point where the listing stops, a file that never changes is
    // never sighted and never displaced: no row of any kind. Only the
    // destination knows it exists, so the caller looks there and hands the
    // result in.

    private func live(_ path: String, size: Int64 = 100, mod: Date, dir: Bool = false) -> LiveDestinationEntry {
        LiveDestinationEntry(path: path, isDirectory: dir, size: size, modTime: mod)
    }

    func testOnlyAnIncompletePictureAsksForALookAtTheDestination() {
        XCTAssertFalse(resolver.needsLiveObservation(syncID: syncID), "no runs: nothing to supplement")
        buildCanonicalHistory()
        XCTAssertFalse(resolver.needsLiveObservation(syncID: syncID),
                       "a complete listing needs no network round trip")
        record(runID: UUID(), started: day(6), finished: day(7), backupDirFs: "b2:.versions/d7",
               live: [entry("unchanged.txt", size: 10, mod: day(0))], coverage: .partial)
        XCTAssertTrue(resolver.needsLiveObservation(syncID: syncID))
    }

    func testFileTheCatalogNeverRecordedAppearsFromTheLiveListing() throws {
        buildTruncatedListingHistory()
        let listing = resolver.listing(
            syncID: syncID, directoryPath: "Music", asOf: asOf,
            live: [live("Music/song.m4a", size: 5_000, mod: day(0)),
                   live("Music/added-later.m4a", mod: day(3)),
                   live("Music/Media", mod: day(0), dir: true),
                   live("Music/sentinel", size: 8, mod: day(0)),
                   live("Elsewhere/not-this-level.txt", mod: day(0))])
        let items = Dictionary(uniqueKeysWithValues: listing.items.map { ($0.path, $0) })

        let song = try XCTUnwrap(items["Music/song.m4a"], "in the backup, in no catalog row — must be shown")
        XCTAssertEqual(song.state, .unchangedSince)
        XCTAssertEqual(song.confidence, .uncertain, "no manifest attests to it")
        XCTAssertEqual(song.contentFs, "b2:Backup/Home/Music/song.m4a")
        XCTAssertEqual(song.size, 5_000)

        XCTAssertNil(items["Music/added-later.m4a"], "written after the instant: it was not there then")
        XCTAssertEqual(items["Music/Media"]?.isDirectory, true, "an unrecorded folder is browsable")
        XCTAssertNil(items["Elsewhere/not-this-level.txt"])
        XCTAssertEqual(listing.items.filter { $0.path == "Music/sentinel" }.count, 1, "no duplicate rows")
        XCTAssertEqual(items["Music/Library.musicdb"]?.contentFs, "b2:.versions/d3/Music/Library.musicdb",
                       "a recorded version still wins over the live copy")
    }

    func testFolderRestorePlanIncludesFilesTheCatalogNeverRecorded() {
        buildTruncatedListingHistory()
        let observation = LiveDestinationObservation(
            entries: [live("Music/Library.musicdb", size: 22, mod: day(4)),
                      live("Music/sentinel", size: 8, mod: day(0)),
                      live("Music/Media/a.m4a", size: 1_000, mod: day(0)),
                      live("Music/Media/b.m4a", size: 2_000, mod: day(0)),
                      live("Music/Media/new.m4a", size: 3_000, mod: day(4)),
                      live("Music/.enterspace/manifests/x.json", mod: day(0))],
            complete: true)

        let without = resolver.restorePlan(syncID: syncID, path: "Music", asOf: asOf, recursive: true)
        XCTAssertEqual(without.steps.count, 2, "the catalog alone knows two files — this was the gap")

        let plan = resolver.restorePlan(syncID: syncID, path: "Music", asOf: asOf, recursive: true,
                                        live: observation)
        let bySource = Dictionary(uniqueKeysWithValues: plan.steps.map { ($0.relativeDestinationPath, $0.sourceFs) })
        XCTAssertEqual(Set(bySource.keys), ["Library.musicdb", "sentinel", "Media/a.m4a", "Media/b.m4a"])
        XCTAssertEqual(bySource["Media/a.m4a"], "b2:Backup/Home/Music/Media/a.m4a")
        XCTAssertEqual(bySource["Library.musicdb"], "b2:.versions/d3/Music/Library.musicdb",
                       "the version that was there at the instant, not today's file")
        XCTAssertEqual(plan.totalBytes, 20 + 8 + 1_000 + 2_000)
        XCTAssertTrue(plan.unavailable.isEmpty)
    }

    func testIncompleteLookAtTheDestinationIsReportedInThePlan() {
        buildTruncatedListingHistory()
        let plan = resolver.restorePlan(
            syncID: syncID, path: "Music", asOf: asOf, recursive: true,
            live: LiveDestinationObservation(entries: [live("Music/Media/a.m4a", mod: day(0))], complete: false))
        XCTAssertEqual(plan.steps.count, 3)
        XCTAssertEqual(plan.unavailable.map(\.path), ["Music"],
                       "a plan that may be short must say so before anything is restored")
    }

    func testSingleFileTheCatalogNeverRecordedCanBeRestored() {
        buildTruncatedListingHistory()
        let plan = resolver.restorePlan(
            syncID: syncID, path: "Music/Media/a.m4a", asOf: asOf, recursive: false,
            live: LiveDestinationObservation(entries: [live("Music/Media/a.m4a", size: 1_000, mod: day(0))],
                                             complete: true))
        XCTAssertEqual(plan.steps.map(\.relativeDestinationPath), ["a.m4a"])
        XCTAssertEqual(plan.steps.first?.sourceFs, "b2:Backup/Home/Music/Media/a.m4a")
    }

    func testInstantBeforeTheCatalogStartsIsDegraded() {
        buildCanonicalHistory()
        let listing = resolver.listing(syncID: syncID, directoryPath: "", asOf: epoch.addingTimeInterval(-86_400))
        if case .degraded = listing.coverage {} else {
            XCTFail("History that does not reach the requested instant must say so, not imply completeness")
        }
    }

    func testContinuousHistoryReportsCompleteCoverage() {
        buildCanonicalHistory()
        XCTAssertEqual(resolver.listing(syncID: syncID, directoryPath: "", asOf: asOf).coverage, .complete)
    }

    // MARK: - Empty catalog

    func testEmptyCatalogReportsNoData() {
        let listing = resolver.listing(syncID: syncID, directoryPath: "", asOf: asOf)
        XCTAssertEqual(listing.coverage, .noData,
                       "An unbuilt catalog is not an empty backup — reporting `.complete` with zero "
                       + "items is precisely how users concluded their backups were empty")
        XCTAssertTrue(listing.items.isEmpty)
        XCTAssertNil(resolver.resolve(syncID: syncID, path: "anything.txt", asOf: asOf))
        XCTAssertTrue(resolver.timelinePoints(syncID: syncID).isEmpty)
        XCTAssertTrue(resolver.history(syncID: syncID, path: "anything.txt").isEmpty)
        XCTAssertTrue(resolver.restorePlan(syncID: syncID, path: "", asOf: asOf, recursive: true).steps.isEmpty)
    }

    // MARK: - Listings

    func testListingContainsExactlyTheFilesThatExistedAtTheInstant() {
        buildCanonicalHistory()
        let listing = resolver.listing(syncID: syncID, directoryPath: "", asOf: asOf)
        XCTAssertEqual(Set(listing.items.map(\.path)),
                       ["docs", "unchanged.txt", "edited.txt", "deleted.txt", "pruned.txt", "multi.txt"])
        XCTAssertFalse(listing.items.contains { $0.path == "created.txt" })
    }

    func testListingSortsDirectoriesFirst() {
        buildCanonicalHistory()
        let listing = resolver.listing(syncID: syncID, directoryPath: "", asOf: asOf)
        XCTAssertEqual(listing.items.first?.path, "docs")
        XCTAssertEqual(listing.items.first?.isDirectory, true)
    }

    func testNestedListingResolvesThroughDirectories() throws {
        buildCanonicalHistory()
        let listing = resolver.listing(syncID: syncID, directoryPath: "docs", asOf: asOf)
        XCTAssertEqual(listing.items.map(\.path), ["docs/report.pdf"])
        XCTAssertEqual(listing.items.first?.state, .unchangedSince)
        XCTAssertEqual(try XCTUnwrap(listing.items.first).name, "report.pdf")
    }

    func testDirectoryCreatedAfterInstantIsAbsent() {
        record(runID: run1, started: day(0), finished: day(1),
               backupDirFs: "b2:.versions/d1",
               live: [entry("old.txt", size: 10, mod: day(0))])
        record(runID: run2, started: day(2).addingTimeInterval(3600), finished: day(3),
               backupDirFs: "b2:.versions/d3",
               live: [entry("old.txt", size: 10, mod: day(0)),
                      entry("brandnew/file.txt", size: 10, mod: day(3))])

        let paths = resolver.listing(syncID: syncID, directoryPath: "", asOf: asOf).items.map(\.path)
        XCTAssertEqual(paths, ["old.txt"], "A folder whose every file postdates the instant did not exist")
    }

    func testDirectoryDeletedAfterInstantIsStillListed() throws {
        record(runID: run1, started: day(0), finished: day(1),
               backupDirFs: "b2:.versions/d1",
               live: [entry("keep.txt", size: 10, mod: day(0)),
                      entry("goneFolder/inside.txt", size: 10, mod: day(0))])
        record(runID: run2, started: day(3).addingTimeInterval(3600), finished: day(4),
               backupDirFs: "b2:.versions/d4",
               live: [entry("keep.txt", size: 10, mod: day(0))],
               versioned: [entry("goneFolder/inside.txt", size: 10, mod: day(0))])

        let items = listingItems()
        let folder = try XCTUnwrap(items["goneFolder"], "A folder deleted after the instant must still show")
        XCTAssertTrue(folder.isDirectory)
        XCTAssertEqual(folder.state, .deletedSince)

        let inside = resolver.listing(syncID: syncID, directoryPath: "goneFolder", asOf: asOf)
        XCTAssertEqual(inside.items.map(\.path), ["goneFolder/inside.txt"])
        XCTAssertEqual(inside.items.first?.contentFs, "b2:.versions/d4/goneFolder/inside.txt")
    }

    // MARK: - Run boundaries, folders and the version graph

    /// Real runs finish at fractional seconds. The run summary loses the
    /// fraction (ISO 8601) while entry rows keep it, so picking a run on the
    /// timeline must still include what THAT run did.
    func testPickingARunOnTheTimelineShowsTheStateThatRunLeftBehind() throws {
        record(runID: run1, started: day(0), finished: day(1).addingTimeInterval(0.4),
               backupDirFs: "b2:.versions/d1",
               live: [entry("a.txt", size: 1, mod: day(0)), entry("gone.txt", mod: day(0))])
        record(runID: run2, started: day(2), finished: day(3).addingTimeInterval(0.7),
               backupDirFs: "b2:.versions/d3",
               live: [entry("a.txt", size: 2, mod: day(2))],
               versioned: [entry("a.txt", size: 1, mod: day(0)), entry("gone.txt", mod: day(0))])

        let points = resolver.timelinePoints(syncID: syncID)
        let afterSecond = resolver.listing(syncID: syncID, directoryPath: "", asOf: points[0])
        XCTAssertEqual(afterSecond.items.map(\.path), ["a.txt"])
        XCTAssertEqual(afterSecond.items.first?.size, 2)

        let afterFirst = resolver.listing(syncID: syncID, directoryPath: "", asOf: points[1])
        XCTAssertEqual(afterFirst.items.map(\.path), ["a.txt", "gone.txt"])
        XCTAssertEqual(afterFirst.items.first?.size, 1)
    }

    /// A busy folder: hundreds of long-dead files get looked at before the survivor.
    private func buildChurnedFolderHistory(survivor: String) {
        let churn = (0..<(PointInTimeResolver.directoryProbeBudget + 50)).map {
            entry(String(format: "Apps/z-build/%04d.o", $0), mod: day(0))
        }
        record(runID: run1, started: day(0), finished: day(0).addingTimeInterval(60),
               backupDirFs: "b2:.versions/d0", live: churn + [entry(survivor, mod: day(0))])
        record(runID: run2, started: day(1), finished: day(1).addingTimeInterval(60),
               backupDirFs: "b2:.versions/d1", live: [entry(survivor, mod: day(0))],
               versioned: churn)
    }

    func testChurnedFolderWithASurvivingFileIsRecoverable() throws {
        buildChurnedFolderHistory(survivor: "Apps/a-source/main.swift")
        let apps = try XCTUnwrap(listingItems()["Apps"])
        XCTAssertEqual(apps.state, .unchangedSince)
    }

    /// Running out of probe budget means "not checked", never "no bytes".
    func testUnverifiedFolderIsNeverReportedUnrecoverable() throws {
        // More dead files than both passes together will look at.
        let churn = (0..<(PointInTimeResolver.directoryProbeBudget * 2 + 50)).map {
            entry(String(format: "Apps/%04d.o", $0), mod: day(0))
        }
        record(runID: run1, started: day(0), finished: day(0).addingTimeInterval(60),
               backupDirFs: "b2:.versions/d0", live: churn)
        record(runID: run2, started: day(1), finished: day(1).addingTimeInterval(60),
               backupDirFs: "b2:.versions/d1", live: [], versioned: churn)
        let apps = try XCTUnwrap(listingItems()["Apps"])
        XCTAssertNotEqual(apps.state, .unknown)
        XCTAssertNotEqual(apps.state, .prunedUnavailable)
        XCTAssertEqual(apps.confidence, .uncertain)
    }

    func testFileAddedAfterTheInstantAndLaterEditedIsAbsent() {
        record(runID: run1, started: day(0), finished: day(1),
               backupDirFs: "b2:.versions/d1", live: [entry("a.txt", mod: day(0))])
        record(runID: run2, started: day(3), finished: day(4),
               backupDirFs: "b2:.versions/d4",
               live: [entry("a.txt", mod: day(0)), entry("new.txt", size: 2, mod: day(4))],
               versioned: [entry("new.txt", size: 1, mod: day(3))])
        XCTAssertNil(resolver.resolve(syncID: syncID, path: "new.txt", asOf: day(2)))
    }

    func testFileChangedWithoutACapturedVersionIsReportedNotDropped() throws {
        record(runID: run1, started: day(0), finished: day(1),
               backupDirFs: nil, live: [entry("a.txt", size: 1, mod: day(0))])
        record(runID: run2, started: day(3), finished: day(4),
               backupDirFs: nil, live: [entry("a.txt", size: 2, mod: day(3))])
        let item = try XCTUnwrap(resolver.resolve(syncID: syncID, path: "a.txt", asOf: day(2)))
        XCTAssertEqual(item.state, .unknown)
        XCTAssertNil(item.contentFs)
    }

    /// A run that moved files carries the previous tree forward, so the carried
    /// rows still name what that very run displaced.
    func testCarriedForwardRowDoesNotResurrectADisplacedFile() {
        record(runID: run1, started: day(0), finished: day(1),
               backupDirFs: "b2:.versions/d1", live: [entry("del.txt", mod: day(0))])
        record(runID: run2, started: day(2), finished: day(3),
               backupDirFs: "b2:.versions/d3", live: [entry("del.txt", mod: day(0))],
               versioned: [entry("del.txt", mod: day(0))], coverage: .partial)
        let item = resolver.resolve(syncID: syncID, path: "del.txt", asOf: day(3))
        XCTAssertNil(item?.contentFs, "the live path no longer holds these bytes")
    }

    // MARK: - Timeline and history

    func testTimelinePointsAreRunBoundariesNewestFirst() {
        buildCanonicalHistory()
        XCTAssertEqual(resolver.timelinePoints(syncID: syncID), [day(5), day(4), day(3), day(1)])
    }

    func testHistoryListsEveryRecordedVersionNewestFirst() {
        buildCanonicalHistory()
        let history = resolver.history(syncID: syncID, path: "multi.txt")
        XCTAssertEqual(history.count, 6, "4 live sightings + 2 displaced versions")
        XCTAssertEqual(history.first?.state, .unchangedSince)
        XCTAssertTrue(history.contains { $0.contentFs == "b2:.versions/d3/multi.txt" })
        XCTAssertTrue(history.contains { $0.contentFs == "b2:.versions/d4/multi.txt" })
    }

    func testHistoryMarksPrunedVersionsWithoutContent() throws {
        buildCanonicalHistory()
        _ = catalog.markPruned(syncID: syncID, snapshotFs: "b2:.versions/d5", prunedAt: day(9))
        let history = resolver.history(syncID: syncID, path: "pruned.txt")
        let prunedRow = try XCTUnwrap(history.first { $0.state == .prunedUnavailable })
        XCTAssertNil(prunedRow.contentFs)
    }

    // MARK: - Restore plans

    func testRestorePlanForASingleFileHasOneStep() {
        buildCanonicalHistory()
        let plan = resolver.restorePlan(syncID: syncID, path: "edited.txt", asOf: asOf, recursive: false)
        XCTAssertEqual(plan.steps.count, 1)
        XCTAssertEqual(plan.steps.first?.sourceFs, "b2:.versions/d3/edited.txt")
        XCTAssertEqual(plan.steps.first?.relativeDestinationPath, "edited.txt")
        XCTAssertEqual(plan.totalBytes, 20)
        XCTAssertTrue(plan.unavailable.isEmpty)
    }

    func testRecursiveRestorePlanCoversTheWholeTreeAsOfTheInstant() {
        buildCanonicalHistory()
        let plan = resolver.restorePlan(syncID: syncID, path: "", asOf: asOf, recursive: true)
        let restored = Set(plan.steps.map(\.relativeDestinationPath))
        XCTAssertEqual(restored, ["unchanged.txt", "edited.txt", "deleted.txt",
                                  "pruned.txt", "multi.txt", "docs/report.pdf"])
        XCTAssertFalse(restored.contains("created.txt"))
        XCTAssertEqual(plan.totalBytes, 10 + 20 + 30 + 40 + 50 + 60)
    }

    func testNonRecursiveRestorePlanStaysAtOneLevel() {
        buildCanonicalHistory()
        let plan = resolver.restorePlan(syncID: syncID, path: "", asOf: asOf, recursive: false)
        XCTAssertFalse(plan.steps.contains { $0.relativeDestinationPath.contains("/") })
        XCTAssertEqual(plan.steps.count, 5)
    }

    func testRestorePlanPathsAreRelativeToTheChosenRoot() {
        buildCanonicalHistory()
        let plan = resolver.restorePlan(syncID: syncID, path: "docs", asOf: asOf, recursive: true)
        XCTAssertEqual(plan.steps.map(\.relativeDestinationPath), ["report.pdf"])
    }

    func testRestorePlanForAnUnknownPathIsEmptyNotACrash() {
        buildCanonicalHistory()
        let plan = resolver.restorePlan(syncID: syncID, path: "nope/never.txt", asOf: asOf, recursive: true)
        XCTAssertTrue(plan.steps.isEmpty)
        XCTAssertTrue(plan.unavailable.isEmpty)
        XCTAssertEqual(plan.totalBytes, 0)
    }
}
