//
//  UnifiedRecoveryIndexTests.swift
//  EnterSpaceTests
//
//  The cross-destination recovery layer. Like `PointInTimeResolverTests`, these
//  tests ARE the specification — each one pins a way the per-destination Time
//  Portal failed to answer the question a user actually has:
//
//    - three syncs protect the same home folder and there was no way to see
//      them together → `testThreeDestinationsProtectingOneSourceMerge`
//    - each destination records a DIFFERENT tree-relative path for the same
//      file, so a naive fan-out returns "not backed up"
//      → `testDifferentSourceRootsResolveTheSameFile`
//    - `/Users/alex` is not a prefix-parent of `/Users/alexander`
//      → `testPrefixMatchRespectsComponentBoundaries`
//    - one destination only started keeping history in June, and nothing said
//      so → `testShallowDestinationCoverageIsStated`
//    - a file deleted since the instant exists in no live tree anywhere and was
//      invisible → `testDeletedFileAppearsWithEveryDestinationThatHasIt`
//    - picking a copy to restore from was manual, and a wrong pick restores
//      DIFFERENT CONTENT → `testFreshestCopyWins`, `testUnreachableDestinationLoses`,
//      `testPrunedCopyIsNeverRecommended`, `testAuthoritativeBeatsInferred`
//    - "why this one?" had no answer at all → `testRecommendationExposesReasoning`
//
//  The second wave pins the NAVIGATION, after the first cut of the unified
//  screen answered the question with a picker of sync roots and a wall of
//  caveats ("i kind of just wanted to be able to browse it like it was a folder
//  tree matching my macs filesystem"):
//
//    - four syncs over one home folder became four top-level choices
//      → `testBrowseRootsCollapseEverySourceInsideTheHomeFolder`
//    - the only sync being rooted three levels down turned the ENTRY POINT into
//      `/Users/…/Mobile Documents`
//      → `testBrowseRootIsTheHomeFolderEvenWhenNothingIsRootedThere`,
//        `testBrowsingAboveEverySyncRootWalksDownToIt`
//    - a remote-rooted tree cannot live under `/Users` and must stay reachable
//      → `testTreesOutsideTheHomeFolderStayTheirOwnRoots`
//    - standing above every sync root left the scrubber with no stops on it
//      → `testTimelineReachesRunsFromSyncsRootedBelow`
//    - every caveat rendered at full volume read as "this tool does not work"
//      → `testCoverageIsAFootnoteUntilEveryDestinationFallsShort`,
//        `testASyncRootedBelowIsNotCountedAsAbleToAnswer`
//
//  Everything runs against a real `BackupCatalog` in a temp directory with a
//  fixed-string KEK. No network, no rclone, no main actor, no UI.
//

import XCTest
@testable import EnterSpace

final class UnifiedRecoveryIndexTests: XCTestCase {

    private var tempDir: URL!
    private let kek: EncryptedSQLiteKEKSource = .rotatingPassword { "unified-recovery-test-password" }

    private let epoch = Date(timeIntervalSince1970: 1_770_000_000)
    private func day(_ n: Int) -> Date { epoch.addingTimeInterval(TimeInterval(n) * 86_400) }

    /// The instant every scenario asks about.
    private var asOf: Date { day(10) }

    private let home = "/Users/alexander"

    /// The owner's real shape: one source, three independent destinations.
    private let strongholdID = UUID()
    private let fortifiedID = UUID()
    private let pcloudID = UUID()

    private var catalog: BackupCatalog!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("UnifiedRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        catalog = try BackupCatalog(at: tempDir.appendingPathComponent("catalog.sqlite"), kekSource: kek)
    }

    override func tearDownWithError() throws {
        catalog?.close()
        catalog = nil
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    // MARK: - Fixture

    private func entry(_ path: String, size: Int64 = 100, mod: Date) -> BackupManifest.Entry {
        BackupManifest.Entry(path: path, size: size, modTime: mod, presence: .present)
    }

    private func record(
        syncID: UUID, syncName: String, sourceFs: String, destinationFs: String,
        started: Date, finished: Date, backupDirFs: String?,
        live: [BackupManifest.Entry], versioned: [BackupManifest.Entry] = [],
        coverage: BackupManifest.TreeCoverage = .full
    ) {
        let manifest = BackupManifest(
            runID: UUID(), syncID: syncID, syncName: syncName,
            startedAt: started, finishedAt: finished,
            sourceFs: sourceFs, destinationFs: destinationFs,
            backupDirFs: backupDirFs, outcome: .completed,
            stats: BackupManifest.Stats(filesTransferred: 1),
            versionedEntries: versioned, liveEntries: live, treeCoverage: coverage)
        XCTAssertTrue(catalog.record(manifest))
    }

    /// Everything probes as `.unknown` unless a test says otherwise — the real
    /// probe stats the filesystem, which a unit test must not depend on.
    private func index(reachability: @escaping (String) -> DestinationReachability = { _ in .unknown })
    -> UnifiedRecoveryIndex {
        UnifiedRecoveryIndex(catalog: catalog, reachability: reachability)
    }

    /// The canonical multi-destination history.
    ///
    ///   Stronghold  local drive,  runs day 1 … day 12, full version history
    ///   Fortified   remote,       runs day 8 … day 12  (SHALLOW — starts late)
    ///   PCloud      remote,       runs day 1 … day 12, version history OFF
    ///
    /// All three are rooted at `/Users/alexander`, so
    /// `Documents/Taxes/2024.pdf` is the same tree-relative path in each. The
    /// differing-roots case gets its own fixture.
    private func buildThreeDestinations() {
        let files = [
            entry("Documents/Taxes/2024.pdf", size: 1000, mod: day(0)),
            entry("Documents/notes.txt", size: 20, mod: day(0)),
            entry("Documents/gone.txt", size: 30, mod: day(0)),
        ]

        // Stronghold — a local external drive, complete history.
        record(syncID: strongholdID, syncName: "Stronghold",
               sourceFs: home, destinationFs: "/Volumes/Stronghold/Home",
               started: day(0), finished: day(1),
               backupDirFs: "/Volumes/Stronghold/.versions/d1", live: files)
        record(syncID: strongholdID, syncName: "Stronghold",
               sourceFs: home, destinationFs: "/Volumes/Stronghold/Home",
               started: day(11), finished: day(12),
               backupDirFs: "/Volumes/Stronghold/.versions/d12",
               live: [entry("Documents/Taxes/2024.pdf", size: 1000, mod: day(0)),
                      entry("Documents/notes.txt", size: 21, mod: day(11))],
               versioned: [entry("Documents/notes.txt", size: 20, mod: day(0)),
                           entry("Documents/gone.txt", size: 30, mod: day(0))])

        // Fortified — only starts on day 8. Anything before that is not
        // catalogued here, and the UI has to say so rather than implying the
        // same depth as Stronghold.
        record(syncID: fortifiedID, syncName: "Fortified",
               sourceFs: home, destinationFs: "b2:Fortified/Home",
               started: day(8), finished: day(9),
               backupDirFs: "b2:Fortified/.versions/d9", live: files)
        record(syncID: fortifiedID, syncName: "Fortified",
               sourceFs: home, destinationFs: "b2:Fortified/Home",
               started: day(11), finished: day(12),
               backupDirFs: "b2:Fortified/.versions/d12",
               live: [entry("Documents/Taxes/2024.pdf", size: 1000, mod: day(0)),
                      entry("Documents/notes.txt", size: 21, mod: day(11))],
               versioned: [entry("Documents/notes.txt", size: 20, mod: day(0)),
                           entry("Documents/gone.txt", size: 30, mod: day(0))])

        // PCloud — no backup dir at all, so the "nothing displaced it" inference
        // is not sound and every reconstruction from it is `.uncertain`.
        record(syncID: pcloudID, syncName: "PCloud Syncs",
               sourceFs: home, destinationFs: "pcloud:Home",
               started: day(0), finished: day(1),
               backupDirFs: nil, live: files)
        record(syncID: pcloudID, syncName: "PCloud Syncs",
               sourceFs: home, destinationFs: "pcloud:Home",
               started: day(11), finished: day(12),
               backupDirFs: nil,
               live: [entry("Documents/Taxes/2024.pdf", size: 1000, mod: day(0)),
                      entry("Documents/notes.txt", size: 21, mod: day(11))])
    }

    // MARK: - Path arithmetic

    /// `/Users/alex` must NOT be treated as covering `/Users/alexander`. A
    /// bare `hasPrefix` says it does, and the resulting listing would show one
    /// account's files under another's.
    func testPrefixMatchRespectsComponentBoundaries() {
        XCTAssertFalse(UnifiedRecoveryPath.covers("/Users/alex", "/Users/alexander"))
        XCTAssertTrue(UnifiedRecoveryPath.covers("/Users/alex", "/Users/alex/Docs"))
        XCTAssertTrue(UnifiedRecoveryPath.covers("/Users/alex", "/Users/alex"))
        XCTAssertNil(UnifiedRecoveryPath.relative(of: "/Users/alexander", under: "/Users/alex"))
        XCTAssertEqual(UnifiedRecoveryPath.relative(of: "/Users/alex/Docs/a.txt", under: "/Users/alex"),
                       "Docs/a.txt")
        XCTAssertEqual(UnifiedRecoveryPath.relative(of: "/Users/alex", under: "/Users/alex"), "")
    }

    /// A remote root's boundary is its colon, not a slash — `b2:` is the whole
    /// remote and everything on it is inside.
    func testRemoteRootBoundary() {
        XCTAssertTrue(UnifiedRecoveryPath.covers("b2:", "b2:Backup/Home"))
        XCTAssertEqual(UnifiedRecoveryPath.relative(of: "b2:Backup/Home", under: "b2:"), "Backup/Home")
        XCTAssertEqual(UnifiedRecoveryPath.join("b2:", "Backup/Home"), "b2:Backup/Home")
        XCTAssertEqual(UnifiedRecoveryPath.join("/Users/me", "Documents/a.txt"), "/Users/me/Documents/a.txt")
        // Trailing slashes must not create a second, different root.
        XCTAssertEqual(UnifiedRecoveryPath.normalize("/Users/me/"), "/Users/me")
        XCTAssertEqual(UnifiedRecoveryPath.normalize("/"), "/")
    }

    func testParentStopsAtSourceRoot() {
        XCTAssertEqual(UnifiedRecoveryPath.parent(of: "/Users/me/Documents/Taxes", stopAt: "/Users/me"),
                       "/Users/me/Documents")
        XCTAssertEqual(UnifiedRecoveryPath.parent(of: "/Users/me/Documents", stopAt: "/Users/me"),
                       "/Users/me")
        // Nothing above the root: no destination has anything to say up there.
        XCTAssertNil(UnifiedRecoveryPath.parent(of: "/Users/me", stopAt: "/Users/me"))
    }

    // MARK: - Discovery

    /// THE feature. Three syncs, one source, one merged view.
    func testThreeDestinationsProtectingOneSourceMerge() throws {
        buildThreeDestinations()
        let sources = index().protectedSources()

        XCTAssertEqual(sources.count, 1, "Three syncs sharing a source are ONE protected tree")
        let source = try XCTUnwrap(sources.first)
        XCTAssertEqual(source.sourceFs, home)
        XCTAssertEqual(source.destinations.count, 3)
        XCTAssertEqual(Set(source.destinations.map(\.syncName)),
                       ["Stronghold", "Fortified", "PCloud Syncs"])
    }

    func testDestinationsProtectingAPathAreAllThree() {
        buildThreeDestinations()
        let protecting = index().destinations(protecting: "\(home)/Documents/Taxes/2024.pdf")
        XCTAssertEqual(protecting.count, 3)
    }

    /// A sync rooted somewhere else entirely must not be dragged in.
    func testUnrelatedSourceIsNotConsulted() {
        buildThreeDestinations()
        record(syncID: UUID(), syncName: "Photos Offsite",
               sourceFs: "/Volumes/Media/Photos", destinationFs: "b2:Photos",
               started: day(0), finished: day(1),
               backupDirFs: nil, live: [entry("2024/a.jpg", mod: day(0))])

        XCTAssertEqual(index().protectedSources().count, 2)
        XCTAssertEqual(index().destinations(protecting: "\(home)/Documents").count, 3)
    }

    /// Two syncs at DIFFERENT roots record different tree-relative paths for the
    /// same file. Handing one sync the other's path silently returns "no rows",
    /// which reads as "not backed up" — the trap this layer exists to close.
    func testDifferentSourceRootsResolveTheSameFile() {
        let wideID = UUID(), narrowID = UUID()
        record(syncID: wideID, syncName: "Whole Home", sourceFs: home,
               destinationFs: "b2:Wide", started: day(0), finished: day(1),
               backupDirFs: "b2:Wide/.v/d1",
               live: [entry("Documents/Taxes/2024.pdf", size: 111, mod: day(0))])
        record(syncID: narrowID, syncName: "Documents Only",
               sourceFs: "\(home)/Documents",
               destinationFs: "b2:Narrow", started: day(0), finished: day(1),
               backupDirFs: "b2:Narrow/.v/d1",
               live: [entry("Taxes/2024.pdf", size: 111, mod: day(0))])

        let copies = index().copies(sourcePath: "\(home)/Documents/Taxes/2024.pdf", asOf: asOf)
        XCTAssertEqual(copies.count, 2, "Both destinations hold this file, under different tree paths")
        XCTAssertEqual(Set(copies.map(\.treeRelativePath)),
                       ["Documents/Taxes/2024.pdf", "Taxes/2024.pdf"])
    }

    /// A destination rooted BELOW the folder being browsed protects part of the
    /// subtree. It must show up as a partial protector rather than making the
    /// folder look unprotected.
    func testNestedDestinationAppearsAsPartialProtector() {
        record(syncID: UUID(), syncName: "Documents Only",
               sourceFs: "\(home)/Documents", destinationFs: "b2:Narrow",
               started: day(0), finished: day(1), backupDirFs: "b2:Narrow/.v/d1",
               live: [entry("Taxes/2024.pdf", size: 111, mod: day(0))])

        let listing = index().listing(sourceDirectory: home, asOf: asOf)
        let documents = listing.items.first { $0.name == "Documents" }
        XCTAssertNotNil(documents, "A deeper sync must not make its parent folder invisible")
        XCTAssertEqual(documents?.partialProtectors.first?.syncName, "Documents Only")
        XCTAssertTrue(documents?.isDirectory == true)
    }

    // MARK: - Coverage honesty

    /// Fortified starts on day 8. Asking about day 5 must produce a stated
    /// limit, not a quietly shallower answer presented as equal.
    func testShallowDestinationCoverageIsStated() {
        buildThreeDestinations()
        let listing = index().listing(sourceDirectory: "\(home)/Documents", asOf: day(5))

        let fortified = listing.destinations.first { $0.syncName == "Fortified" }
        XCTAssertNotNil(fortified)
        XCTAssertFalse(fortified?.coverage.reaches(back: day(5)) ?? true)
        XCTAssertTrue(fortified?.coverage.reaches(back: day(9)) ?? false)

        let warning = listing.warnings.first { $0.destinationName == "Fortified" }
        XCTAssertNotNil(warning, "A destination that cannot reach the instant must say so")

        // Stronghold reaches back fine, so it must NOT be warned about for depth.
        let stronghold = listing.destinations.first { $0.syncName == "Stronghold" }
        XCTAssertTrue(stronghold?.coverage.reaches(back: day(5)) ?? false)
    }

    /// PCloud never had a backup dir. That is a real, permanent limitation of
    /// that copy and it belongs in the coverage summary.
    func testVersionHistoryGapIsReported() {
        buildThreeDestinations()
        let pcloud = index().allDestinations.first { $0.syncName == "PCloud Syncs" }
        XCTAssertNotNil(pcloud)
        XCTAssertFalse(pcloud?.coverage.versionHistoryEverEnabled ?? true)
        XCTAssertTrue(pcloud?.coverage.hasVersionHistoryGap ?? false)
        XCTAssertTrue(pcloud?.coverage.summary.contains("never switched on") ?? false)
    }

    /// An empty catalog must report "no data", never a confident empty listing.
    func testEmptyCatalogReportsNoData() {
        let listing = index().listing(sourceDirectory: home, asOf: asOf)
        XCTAssertFalse(listing.hasCatalogData)
        XCTAssertTrue(listing.items.isEmpty)
        XCTAssertTrue(index().protectedSources().isEmpty)
    }

    // MARK: - Listing

    /// A destination WITHOUT version history cannot produce a past instant once
    /// the file has changed — and the row has to say so for that destination
    /// rather than dropping it, because "PCloud doesn't have this version" and
    /// "this file isn't backed up" are wildly different answers.
    func testDestinationWithoutVersionHistoryCannotProduceButIsNotDropped() throws {
        buildThreeDestinations()
        let listing = index().listing(sourceDirectory: "\(home)/Documents", asOf: asOf)
        XCTAssertTrue(listing.hasCatalogData)

        XCTAssertNotNil(listing.items.first { $0.name == "Taxes" },
                        "The Taxes folder must survive as a directory row")

        let notes = try XCTUnwrap(listing.items.first { $0.name == "notes.txt" })
        // Day 12 replaced it, so Stronghold and Fortified each serve the
        // displaced day-0 version. PCloud saw the file before day 10 but kept
        // no backup dir, so all it has is the day-11 rewrite.
        XCTAssertEqual(Set(notes.copies.filter(\.isRestorable).map(\.destinationName)),
                       ["Stronghold", "Fortified"])
        let pcloud = try XCTUnwrap(notes.copies.first { $0.destinationName == "PCloud Syncs" })
        XCTAssertEqual(pcloud.state, .unknown)
        XCTAssertNil(pcloud.contentFs, "the rewrite is not the day-10 content")
        XCTAssertNotEqual(notes.recommendation?.syncID, pcloud.syncID)
        XCTAssertFalse(notes.isUnrecoverable)
        XCTAssertEqual(notes.copies.first { $0.destinationName == "Stronghold" }?.size, 20)
        XCTAssertEqual(notes.copies.first { $0.destinationName == "Stronghold" }?.state, .modifiedSince)
    }

    /// A file nothing ever touched resolves from all three — including the
    /// destination with no version history, whose answer is correct but only
    /// `.uncertain`, and must be labelled as such rather than blended in.
    func testUntouchedFileResolvesEverywhereWithHonestConfidence() throws {
        buildThreeDestinations()
        let listing = index().listing(sourceDirectory: "\(home)/Documents/Taxes", asOf: asOf)
        let pdf = try XCTUnwrap(listing.items.first { $0.name == "2024.pdf" })
        XCTAssertEqual(pdf.copies.count, 3)
        XCTAssertEqual(pdf.copies.first { $0.destinationName == "PCloud Syncs" }?.confidence, .uncertain)
        XCTAssertEqual(pdf.copies.first { $0.destinationName == "Stronghold" }?.confidence, .inferred)
    }

    /// The single most important behaviour: a file deleted since the instant
    /// exists in NO live tree, so a destination-first browser cannot show it at
    /// all. It must appear here, from every destination that caught it.
    func testDeletedFileAppearsWithEveryDestinationThatHasIt() {
        buildThreeDestinations()
        let listing = index().listing(sourceDirectory: "\(home)/Documents", asOf: asOf)

        let gone = listing.items.first { $0.name == "gone.txt" }
        XCTAssertNotNil(gone, "A file deleted since the instant MUST still be listed")
        // Stronghold and Fortified both captured it on the way out; PCloud had
        // no backup dir, so it has nothing to give.
        let holders = Set((gone?.copies ?? []).map(\.destinationName))
        XCTAssertTrue(holders.contains("Stronghold"))
        XCTAssertTrue(holders.contains("Fortified"))
        XCTAssertEqual(gone?.copies.first { $0.destinationName == "Stronghold" }?.state, .deletedSince)
        XCTAssertTrue(gone?.recommendation != nil, "A deleted file with a captured version is recoverable")
    }

    /// Every path is one ROW with N copies, not N rows. Anything else and the
    /// screen is just three Time Portals stacked vertically.
    func testMergeIsBySourcePathNotByDestination() {
        buildThreeDestinations()
        let listing = index().listing(sourceDirectory: "\(home)/Documents", asOf: asOf)
        let names = listing.items.map(\.name)
        XCTAssertEqual(names.count, Set(names).count, "One row per path, regardless of destination count")
    }

    // MARK: - Recommendation

    private func copy(
        _ name: String, mod: Date, restorable: Bool = true,
        reachability: DestinationReachability = .unknown,
        confidence: ResolvedItem.Confidence = .authoritative,
        local: Bool = false,
        state: ResolvedItem.State = .unchangedSince
    ) -> UnifiedRecoveryCopy {
        UnifiedRecoveryCopy(
            syncID: UUID(), destinationName: name,
            destinationFs: local ? "/Volumes/\(name)" : "\(name):Home",
            destinationIsLocal: local, reachability: reachability,
            treeRelativePath: "Documents/a.txt", isDirectory: false,
            size: 10, modTime: mod, state: state, confidence: confidence,
            contentFs: restorable ? "\(name):Home/Documents/a.txt" : nil)
    }

    /// Freshest at-or-before the instant. Restoring the older copy silently
    /// gives back DIFFERENT CONTENT, which is worse than restoring nothing.
    func testFreshestCopyWins() {
        let stale = copy("Stale", mod: day(3))
        let fresh = copy("Fresh", mod: day(9))
        let recommendation = UnifiedRecoveryIndex.recommend([stale, fresh])
        XCTAssertEqual(recommendation?.destinationName, "Fresh")
        XCTAssertEqual(recommendation?.rejections.first?.destinationName, "Stale")
        XCTAssertTrue(recommendation?.rejections.first?.reason.contains("older") ?? false)
    }

    /// A drive we KNOW is unplugged cannot restore anything today, so it loses
    /// to a reachable copy even when its content is fresher.
    func testUnreachableDestinationLoses() {
        let offline = copy("Offline", mod: day(9), reachability: .unreachable, local: true)
        let online = copy("Online", mod: day(8), reachability: .reachable)
        let recommendation = UnifiedRecoveryIndex.recommend([offline, online])
        XCTAssertEqual(recommendation?.destinationName, "Online")
        XCTAssertTrue(recommendation?.rejections.first?.reason.contains("not currently available") ?? false)
    }

    /// `.unknown` is not a penalty — an unprobed remote must not lose to a
    /// mounted drive on a technicality when its content is better.
    func testUnknownReachabilityIsNotPenalised() {
        let unprobed = copy("Remote", mod: day(9), reachability: .unknown)
        let mounted = copy("Drive", mod: day(3), reachability: .reachable, local: true)
        XCTAssertEqual(UnifiedRecoveryIndex.recommend([unprobed, mounted])?.destinationName, "Remote")
    }

    /// A copy the catalog knows about but cannot produce is never the answer,
    /// no matter how fresh it looks.
    func testPrunedCopyIsNeverRecommended() {
        let pruned = copy("Pruned", mod: day(9), restorable: false, state: .prunedUnavailable)
        let usable = copy("Usable", mod: day(4))
        let recommendation = UnifiedRecoveryIndex.recommend([pruned, usable])
        XCTAssertEqual(recommendation?.destinationName, "Usable")
        XCTAssertTrue(recommendation?.rejections.first?.reason.contains("retention") ?? false)
    }

    /// Nothing producible is a real answer and must come back as nil, so the UI
    /// can say "we know this existed and nobody can give it back" instead of
    /// rendering an absence.
    func testNoProducibleCopyYieldsNoRecommendation() {
        let a = copy("A", mod: day(9), restorable: false, state: .prunedUnavailable)
        let b = copy("B", mod: day(9), restorable: false, state: .unknown)
        XCTAssertNil(UnifiedRecoveryIndex.recommend([a, b]))
        XCTAssertNil(UnifiedRecoveryIndex.recommend([]))
    }

    /// Same content, different provenance: a manifest-attested copy beats one
    /// derived by the "nothing displaced it" inference.
    func testAuthoritativeBeatsInferred() {
        let attested = copy("Attested", mod: day(5), confidence: .authoritative)
        let guessed = copy("Guessed", mod: day(5), confidence: .uncertain)
        let recommendation = UnifiedRecoveryIndex.recommend([guessed, attested])
        XCTAssertEqual(recommendation?.destinationName, "Attested")
        XCTAssertTrue(recommendation?.rejections.first?.reason.contains("uncertain") ?? false)
    }

    /// All else equal, restoring from a local drive needs no network.
    func testLocalWinsTheFinalTieBreak() {
        let remote = copy("Remote", mod: day(5))
        let drive = copy("Drive", mod: day(5), local: true)
        XCTAssertEqual(UnifiedRecoveryIndex.recommend([remote, drive])?.destinationName, "Drive")
    }

    /// A ranking with no visible reasoning is an opaque badge, and the stakes
    /// here are "did I get my tax return back or a different tax return".
    func testRecommendationExposesReasoning() {
        let winner = copy("Winner", mod: day(9), reachability: .reachable)
        let loser = copy("Loser", mod: day(2), reachability: .reachable)
        let recommendation = UnifiedRecoveryIndex.recommend([winner, loser])
        XCTAssertFalse(recommendation?.reasons.isEmpty ?? true, "The winner must carry its reasons")
        XCTAssertEqual(recommendation?.rejections.count, 1)
        XCTAssertFalse(recommendation?.rejections.first?.reason.isEmpty ?? true,
                       "Every loser must carry the concrete rung it lost on")
    }

    /// The ranking is stable — two runs must never disagree about which copy to
    /// restore from, or the recommendation is worthless.
    func testRankingIsDeterministic() {
        let a = copy("Alpha", mod: day(5))
        let b = copy("Bravo", mod: day(5))
        let first = UnifiedRecoveryIndex.ranked([a, b]).map(\.destinationName)
        let second = UnifiedRecoveryIndex.ranked([b, a]).map(\.destinationName)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first, ["Alpha", "Bravo"])
    }

    // MARK: - Timeline and restore plans

    /// The scrubber offers the UNION of run boundaries: a run at ANY
    /// destination is a moment the reconstruction can change.
    func testTimelineIsTheUnionAcrossDestinations() {
        buildThreeDestinations()
        let points = index().timelinePoints(sourcePath: "\(home)/Documents")
        XCTAssertEqual(Set(points), [day(1), day(9), day(12)])
        XCTAssertEqual(points, points.sorted(by: >), "Newest first")
    }

    /// A plan is built against the CHOSEN destination's own tree path, and it
    /// is available before any bytes move.
    func testRestorePlanIsPerChosenDestination() throws {
        buildThreeDestinations()
        let idx = index()
        let stronghold = try XCTUnwrap(idx.allDestinations.first { $0.syncName == "Stronghold" })
        let plan = try XCTUnwrap(idx.restorePlan(sourcePath: "\(home)/Documents/notes.txt",
                                                 asOf: asOf, from: stronghold, recursive: false))
        XCTAssertEqual(plan.steps.count, 1)
        XCTAssertTrue(plan.steps[0].sourceFs.hasPrefix("/Volumes/Stronghold/"),
                      "The plan must pull from the destination the user chose, got \(plan.steps[0].sourceFs)")

        let fortified = try XCTUnwrap(idx.allDestinations.first { $0.syncName == "Fortified" })
        let other = try XCTUnwrap(idx.restorePlan(sourcePath: "\(home)/Documents/notes.txt",
                                                  asOf: asOf, from: fortified, recursive: false))
        XCTAssertTrue(other.steps[0].sourceFs.hasPrefix("b2:Fortified/"))
    }

    /// Asking a destination for a path it does not protect is a call-site
    /// error, not a silent empty plan that reads as "nothing to restore".
    func testRestorePlanForUnprotectedPathIsNil() {
        buildThreeDestinations()
        let idx = index()
        guard let stronghold = idx.allDestinations.first(where: { $0.syncName == "Stronghold" }) else {
            return XCTFail("Missing fixture destination")
        }
        XCTAssertNil(idx.restorePlan(sourcePath: "/Volumes/Elsewhere/x.txt",
                                     asOf: asOf, from: stronghold, recursive: false))
    }

    /// Cross-destination file history: three columns of the same file's life,
    /// which is the only way to see that one destination stopped capturing it.
    func testHistorySpansDestinations() {
        buildThreeDestinations()
        let history = index().history(sourcePath: "\(home)/Documents/notes.txt")
        XCTAssertEqual(history.count, 3)
        for (destination, versions) in history {
            XCTAssertFalse(versions.isEmpty, "\(destination.syncName) should know this file")
        }
    }

    // MARK: - Browse roots
    //
    // The navigation model. `protectedSources()` is a fact about the BACKUPS
    // and, shown directly, becomes a picker of sync roots — the user has to
    // know which sync's root a file falls under before they can go looking for
    // it, which on a recovery screen is exactly the knowledge they have lost.
    // `browseRoots` turns the same facts into the tree they recognise.

    /// Four syncs, three of them rooted at the home folder and one deeper. ONE
    /// tree, not four — and not "3 destinations" versus "1 destination" as
    /// separate top-level choices.
    func testBrowseRootsCollapseEverySourceInsideTheHomeFolder() throws {
        buildThreeDestinations()
        record(syncID: UUID(), syncName: "Documents Only",
               sourceFs: "\(home)/Documents", destinationFs: "b2:Narrow",
               started: day(0), finished: day(1), backupDirFs: "b2:Narrow/.v/d1",
               live: [entry("Taxes/2024.pdf", size: 111, mod: day(0))])

        let roots = index().browseRoots(homeDirectory: home)
        XCTAssertEqual(roots.count, 1, "Four syncs over one home folder are ONE tree to browse")
        let root = try XCTUnwrap(roots.first)
        XCTAssertEqual(root.path, home)
        XCTAssertTrue(root.isHome)
        XCTAssertEqual(root.displayName, "Home")
        XCTAssertEqual(root.destinations.count, 4,
                       "A root carries everything protecting anything at or below it")
    }

    /// Nothing is rooted at the home folder itself — the only sync protects
    /// `~/Library/Mobile Documents`. Browsing still starts at Home, and the
    /// intermediate directories come through on the way down. This is the case
    /// that used to produce a picker entry reading
    /// `/Users/…/Mobile Documents — 3 destinations`.
    func testBrowseRootIsTheHomeFolderEvenWhenNothingIsRootedThere() throws {
        record(syncID: UUID(), syncName: "iCloud — Ark",
               sourceFs: "\(home)/Library/Mobile Documents", destinationFs: "b2:Ark",
               started: day(0), finished: day(1), backupDirFs: "b2:Ark/.v/d1",
               live: [entry("com~apple~CloudDocs/a.txt", size: 12, mod: day(0))])

        let roots = index().browseRoots(homeDirectory: home)
        XCTAssertEqual(roots.map(\.path), [home])
        XCTAssertTrue(roots.first?.isHome ?? false)
    }

    /// Trees that genuinely cannot share a root keep their own — a
    /// remote-rooted source has no place under `/Users`, and neither does an
    /// external volume. Home sorts first because that is where a person looks.
    func testTreesOutsideTheHomeFolderStayTheirOwnRoots() {
        buildThreeDestinations()
        record(syncID: UUID(), syncName: "Docker", sourceFs: "FORTRESS:Docker",
               destinationFs: "b2:Docker", started: day(0), finished: day(1),
               backupDirFs: nil, live: [entry("compose.yml", mod: day(0))])
        record(syncID: UUID(), syncName: "Media", sourceFs: "/Volumes/Media/Photos",
               destinationFs: "b2:Photos", started: day(0), finished: day(1),
               backupDirFs: nil, live: [entry("2024/a.jpg", mod: day(0))])

        let roots = index().browseRoots(homeDirectory: home)
        XCTAssertEqual(roots.count, 3)
        XCTAssertEqual(roots.first?.path, home)
        XCTAssertTrue(roots.first?.isHome ?? false)
        XCTAssertEqual(Set(roots.dropFirst().map(\.path)),
                       ["FORTRESS:Docker", "/Volumes/Media/Photos"])
        // Named as the user would name them, not as an fs string dump.
        XCTAssertEqual(Set(roots.dropFirst().map(\.displayName)),
                       ["FORTRESS:Docker", "Photos"])
    }

    /// Without a home folder to anchor on, every maximal protected source is
    /// its own root. Nothing is invented and nothing is lost.
    func testBrowseRootsWithoutAHomeFolderAreTheProtectedSourcesThemselves() {
        buildThreeDestinations()
        let roots = index().browseRoots(homeDirectory: nil)
        XCTAssertEqual(roots.map(\.path), [home])
        XCTAssertFalse(roots.first?.isHome ?? true)
    }

    func testBrowseRootsAreEmptyWithoutACatalogedRun() {
        XCTAssertTrue(index().browseRoots(homeDirectory: home).isEmpty)
    }

    // MARK: - Browsing above every sync root

    /// The walk down from Home to a sync rooted three levels deeper. Each
    /// intermediate directory has to appear, or the tree the user is promised
    /// dead-ends one click in.
    func testBrowsingAboveEverySyncRootWalksDownToIt() throws {
        record(syncID: UUID(), syncName: "iCloud — Ark",
               sourceFs: "\(home)/Library/Mobile Documents", destinationFs: "b2:Ark",
               started: day(0), finished: day(1), backupDirFs: "b2:Ark/.v/d1",
               live: [entry("com~apple~CloudDocs/a.txt", size: 12, mod: day(0))])

        let atHome = index().listing(sourceDirectory: home, asOf: asOf)
        XCTAssertTrue(atHome.hasCatalogData, "Something below IS catalogued — this is not an empty tree")
        XCTAssertEqual(atHome.items.map(\.name), ["Library"])
        XCTAssertTrue(atHome.items.first?.isDirectory ?? false)
        XCTAssertTrue(atHome.consultedDestinations.isEmpty,
                      "Nothing is rooted at or above the home folder, so nothing was queried here")

        let atLibrary = index().listing(sourceDirectory: "\(home)/Library", asOf: asOf)
        XCTAssertEqual(atLibrary.items.map(\.name), ["Mobile Documents"])

        let atMobileDocuments = index().listing(
            sourceDirectory: "\(home)/Library/Mobile Documents", asOf: asOf)
        XCTAssertEqual(atMobileDocuments.items.map(\.name), ["com~apple~CloudDocs"])
        XCTAssertEqual(atMobileDocuments.consultedDestinations.map(\.syncName), ["iCloud — Ark"])
    }

    /// The scrubber must not go blank the moment the user stands above a sync's
    /// root — which, now that browsing starts at Home, is the FIRST thing they
    /// see. Runs from syncs rooted below are real stops.
    func testTimelineReachesRunsFromSyncsRootedBelow() {
        record(syncID: UUID(), syncName: "Documents Only",
               sourceFs: "\(home)/Documents", destinationFs: "b2:Narrow",
               started: day(0), finished: day(1), backupDirFs: "b2:Narrow/.v/d1",
               live: [entry("Taxes/2024.pdf", size: 111, mod: day(0))])

        let idx = index()
        XCTAssertTrue(idx.destinations(protecting: home).isEmpty,
                      "Nothing PROTECTS the home folder in this fixture")
        XCTAssertEqual(idx.destinations(relevantTo: home).map(\.syncName), ["Documents Only"])
        XCTAssertEqual(idx.timelinePoints(sourcePath: home), [day(1)],
                       "A run below the folder in view is still a moment the tree changes")
    }

    // MARK: - Coverage, proportionally

    /// The line between a footnote and a banner.
    ///
    /// "Two of my three destinations can't reach back to May, but the third can
    /// and it's what you're looking at" is a footnote. Rendering it as loudly as
    /// "nothing here can answer" is what made the first version of this screen
    /// read as an admission that the tool does not work.
    func testCoverageIsAFootnoteUntilEveryDestinationFallsShort() {
        let a = RecoveryDestination(syncID: UUID(), syncName: "A", sourceFs: home,
                                    destinationFs: "b2:A")
        let b = RecoveryDestination(syncID: UUID(), syncName: "B", sourceFs: home,
                                    destinationFs: "b2:B")

        let oneShort = listing(destinations: [a, b], warnings: [a])
        XCTAssertEqual(oneShort.consultedDestinations.count, 2)
        XCTAssertFalse(oneShort.isAnswerUnreliable,
                       "One of two falling short is a footnote — B is still answering")

        let bothShort = listing(destinations: [a, b], warnings: [a, b])
        XCTAssertTrue(bothShort.isAnswerUnreliable,
                      "Nothing left that can answer — this is the case that earns a banner")
    }

    /// A sync rooted BELOW the folder in view contributes the child row on the
    /// way down to its own root, but it was never queried about this level and
    /// cannot be warned about for it. Counting it as able to answer would make
    /// "the only destination here has a gap" look like "one of two", which is
    /// the one direction this subsystem is not allowed to be wrong in.
    func testASyncRootedBelowIsNotCountedAsAbleToAnswer() {
        let wide = RecoveryDestination(syncID: UUID(), syncName: "Whole Home",
                                       sourceFs: home, destinationFs: "b2:Wide")
        let narrow = RecoveryDestination(syncID: UUID(), syncName: "Taxes Only",
                                         sourceFs: "\(home)/Documents/Taxes",
                                         destinationFs: "b2:Narrow")

        let level = listing(destinations: [wide, narrow], warnings: [wide])
        XCTAssertEqual(level.consultedDestinations.map(\.syncName), ["Whole Home"])
        XCTAssertTrue(level.isAnswerUnreliable)
    }

    /// A folder that only PASSES THROUGH to a deeper sync has nothing to be
    /// unreliable about — nothing was asked of anything here.
    func testPassThroughFolderIsNeverFlaggedUnreliable() {
        let narrow = RecoveryDestination(syncID: UUID(), syncName: "Taxes Only",
                                         sourceFs: "\(home)/Documents/Taxes",
                                         destinationFs: "b2:Narrow")
        let level = listing(destinations: [narrow], warnings: [])
        XCTAssertTrue(level.consultedDestinations.isEmpty)
        XCTAssertFalse(level.isAnswerUnreliable)
    }

    // MARK: - Finder's home folder
    //
    // The third wave. The owner asked for the home folder to LOOK like the one
    // in Finder, knowing it is not what the filesystem says:
    //
    //     "id like it if it created a virtual alias for the users Documents and
    //      Downloads folder and labeled the magical clouddocs path iCloud Drive
    //      as an alias at the root too... i know filesystem wise thats not super
    //      accurate but it mimics the user experience on a mac in finder"
    //
    // Which makes the load-bearing test in this section not any of the ones that
    // check a label, but `testAliasRowsCarryTheRealRestorePathUntouched`: a
    // prettier name that changed which bytes came back would be a far worse
    // failure than an ugly one.

    /// The home folder as a Mac with Desktop & Documents Folders sync presents
    /// it in a backup: `Documents` and `Downloads` are NOT children of home,
    /// they are inside the iCloud Drive container.
    private var iCloudDriveContainer: String {
        "\(home)/\(RecoveryDisplayName.iCloudDriveRelativePath)"
    }

    private func buildFirmlinkedHome(alsoRealAtHome: Bool = false) {
        var files = [
            entry("\(RecoveryDisplayName.iCloudDriveRelativePath)/Documents/Taxes/2024.pdf",
                  size: 1000, mod: day(0)),
            entry("\(RecoveryDisplayName.iCloudDriveRelativePath)/Downloads/installer.dmg",
                  size: 2000, mod: day(0)),
            entry("Pictures/holiday.jpg", size: 300, mod: day(0)),
        ]
        if alsoRealAtHome {
            files.append(entry("Documents/local-only.txt", size: 10, mod: day(0)))
            files.append(entry("Downloads/local-only.dmg", size: 11, mod: day(0)))
        }
        record(syncID: strongholdID, syncName: "Stronghold",
               sourceFs: home, destinationFs: "/Volumes/Stronghold/Home",
               started: day(0), finished: day(1),
               backupDirFs: "/Volumes/Stronghold/.versions/d1", live: files)
    }

    /// The firmlinked case. Nothing named `Documents` is a child of home in the
    /// backup, so browsing home would dead-end at `Library` — three clicks from
    /// the folder the user is actually looking for, past a directory called
    /// `com~apple~CloudDocs`.
    func testDocumentsAndDownloadsAppearAsAliasesWhenTheyLiveInICloudDrive() throws {
        buildFirmlinkedHome()

        let level = index().listing(sourceDirectory: home, asOf: asOf, homeDirectory: home)
        XCTAssertEqual(level.items.map(\.displayName),
                       ["Documents", "Downloads", "iCloud Drive", "Library", "Pictures"],
                       "Finder's home folder, in Finder's order")

        let documents = try XCTUnwrap(level.items.first { $0.displayName == "Documents" })
        XCTAssertTrue(documents.isAlias)
        XCTAssertEqual(documents.sourcePath, "\(iCloudDriveContainer)/Documents")

        let downloads = try XCTUnwrap(level.items.first { $0.displayName == "Downloads" })
        XCTAssertTrue(downloads.isAlias)
        XCTAssertEqual(downloads.sourcePath, "\(iCloudDriveContainer)/Downloads")

        let drive = try XCTUnwrap(level.items.first { $0.displayName == "iCloud Drive" })
        XCTAssertTrue(drive.isAlias)
        XCTAssertEqual(drive.sourcePath, iCloudDriveContainer)

        // The real folders are still reachable by walking the tree. Finder shows
        // the sidebar aliases AND the real folders inside iCloud Drive, and a
        // folder that exists in the backup but cannot be reached by navigation
        // is a worse outcome than a familiar echo.
        XCTAssertEqual(level.items.first { $0.displayName == "Library" }?.isAlias, false)
        let insideDrive = index().listing(sourceDirectory: iCloudDriveContainer, asOf: asOf)
        XCTAssertEqual(insideDrive.items.map(\.name), ["Documents", "Downloads"])
        XCTAssertEqual(insideDrive.items.map(\.isAlias), [false, false])
    }

    /// No Desktop & Documents sync: `~/Documents` and the container's
    /// `Documents` are genuinely different folders. The plain row is the whole
    /// answer, and a second row of the same name at the same level would be a
    /// duplicate rather than a convenience.
    func testNoAliasWhenDocumentsIsAlreadyARealChildOfHome() throws {
        buildFirmlinkedHome(alsoRealAtHome: true)

        let level = index().listing(sourceDirectory: home, asOf: asOf, homeDirectory: home)
        XCTAssertEqual(level.items.filter { $0.displayName == "Documents" }.count, 1)
        XCTAssertEqual(level.items.filter { $0.displayName == "Downloads" }.count, 1)

        let documents = try XCTUnwrap(level.items.first { $0.displayName == "Documents" })
        XCTAssertFalse(documents.isAlias, "A real child of home is not an alias to anything")
        XCTAssertEqual(documents.sourcePath, "\(home)/Documents")

        let downloads = try XCTUnwrap(level.items.first { $0.displayName == "Downloads" })
        XCTAssertFalse(downloads.isAlias)
        XCTAssertEqual(downloads.sourcePath, "\(home)/Downloads")

        // iCloud Drive is hoisted either way — it is never a child of home, so
        // it can never collide with one.
        XCTAssertEqual(level.items.first { $0.displayName == "iCloud Drive" }?.isAlias, true)
    }

    /// THE test of this feature. Everything a restore reads — the source path,
    /// each copy's tree-relative path and `contentFs`, and the resulting
    /// `RestorePlan` — is byte-identical on the alias row and on the real row it
    /// was cloned from. Only `isAlias` differs.
    func testAliasRowsCarryTheRealRestorePathUntouched() throws {
        buildFirmlinkedHome()

        let atHome = index().listing(sourceDirectory: home, asOf: asOf, homeDirectory: home)
        let alias = try XCTUnwrap(atHome.items.first { $0.displayName == "Documents" })
        let real = try XCTUnwrap(
            index().listing(sourceDirectory: iCloudDriveContainer, asOf: asOf)
                .items.first { $0.name == "Documents" })

        XCTAssertTrue(alias.isAlias)
        XCTAssertFalse(real.isAlias)
        XCTAssertEqual(alias.sourcePath, real.sourcePath)
        XCTAssertEqual(alias.name, real.name, "`name` stays the real component; only `displayName` prettifies")
        XCTAssertEqual(alias.copies.map(\.treeRelativePath), real.copies.map(\.treeRelativePath))
        XCTAssertEqual(alias.copies.map(\.contentFs), real.copies.map(\.contentFs))
        XCTAssertEqual(alias.copies, real.copies)
        XCTAssertEqual(alias.recommendation, real.recommendation)

        // And the plan itself, which is what actually moves bytes.
        let idx = index()
        let destination = try XCTUnwrap(idx.destinations(protecting: alias.sourcePath).first)
        let aliasPlan = try XCTUnwrap(idx.restorePlan(sourcePath: alias.sourcePath, asOf: asOf,
                                                      from: destination, recursive: true))
        let realPlan = try XCTUnwrap(idx.restorePlan(sourcePath: real.sourcePath, asOf: asOf,
                                                     from: destination, recursive: true))
        XCTAssertEqual(aliasPlan, realPlan)
        XCTAssertEqual(aliasPlan.steps.map(\.relativeDestinationPath), ["Taxes/2024.pdf"])
        XCTAssertFalse(aliasPlan.steps.contains { $0.sourceFs.contains("iCloud Drive") },
                       "A display label must never reach a path that moves bytes")

        // The pretty name is not a path anything looks up.
        XCTAssertTrue(alias.sourcePath.contains(RecoveryDisplayName.iCloudDriveComponent))
        XCTAssertFalse(alias.sourcePath.contains(RecoveryDisplayName.iCloudDriveLabel))
        XCTAssertTrue(UnifiedRecoveryPath.covers(home, alias.sourcePath))
    }

    /// The display mapping itself: one component, a whole path, a row and a
    /// browse root. Paths keep their separators, their leading slash and any
    /// `remote:` prefix — this is a relabelling, not a rewrite.
    func testICloudDriveContainerIsLabelledTheWayFinderLabelsIt() throws {
        XCTAssertEqual(RecoveryDisplayName.component("com~apple~CloudDocs"), "iCloud Drive")
        XCTAssertEqual(RecoveryDisplayName.component("Documents"), "Documents")
        XCTAssertEqual(RecoveryDisplayName.path(iCloudDriveContainer),
                       "\(home)/Library/Mobile Documents/iCloud Drive")
        XCTAssertEqual(RecoveryDisplayName.path("\(iCloudDriveContainer)/Taxes/2024.pdf"),
                       "\(home)/Library/Mobile Documents/iCloud Drive/Taxes/2024.pdf")
        XCTAssertEqual(RecoveryDisplayName.path("b2:Ark/com~apple~CloudDocs"), "b2:Ark/iCloud Drive")
        XCTAssertEqual(RecoveryDisplayName.path("/Users/me/Documents"), "/Users/me/Documents")

        // On the row: displayed one way, keyed the other.
        buildFirmlinkedHome()
        let level = index().listing(
            sourceDirectory: "\(home)/\(RecoveryDisplayName.ubiquityContainerRelativePath)", asOf: asOf)
        let drive = try XCTUnwrap(level.items.first)
        XCTAssertEqual(drive.displayName, "iCloud Drive")
        XCTAssertEqual(drive.name, RecoveryDisplayName.iCloudDriveComponent)
        XCTAssertEqual(drive.sourcePath, iCloudDriveContainer)
    }

    /// A browse root that IS the container — what happens when the home folder
    /// cannot be determined — is labelled the same way, and its `path` is still
    /// the raw one every subsequent query is made against.
    func testBrowseRootForTheContainerIsLabelledICloudDrive() throws {
        record(syncID: UUID(), syncName: "iCloud — Ark",
               sourceFs: iCloudDriveContainer, destinationFs: "b2:Ark",
               started: day(0), finished: day(1), backupDirFs: "b2:Ark/.v/d1",
               live: [entry("Documents/a.txt", size: 12, mod: day(0))])

        let root = try XCTUnwrap(index().browseRoots(homeDirectory: nil).first)
        XCTAssertEqual(root.displayName, "iCloud Drive")
        XCTAssertEqual(root.path, iCloudDriveContainer)
        XCTAssertFalse(root.isHome)
    }

    /// Aliases are opt-in per listing. Without a home folder — which is also the
    /// sandboxed, `getpwuid`-failed case — every level is exactly what it was
    /// before this feature existed.
    func testNoAliasesWithoutAHomeDirectory() {
        buildFirmlinkedHome()

        let level = index().listing(sourceDirectory: home, asOf: asOf)
        XCTAssertEqual(level.items.map(\.name), ["Library", "Pictures"])
        XCTAssertTrue(level.items.allSatisfy { !$0.isAlias })

        // Explicitly nil, and an empty string, behave identically.
        let nilHome = index().listing(sourceDirectory: home, asOf: asOf, homeDirectory: nil)
        XCTAssertEqual(nilHome.items.map(\.name), ["Library", "Pictures"])
        let emptyHome = index().listing(sourceDirectory: home, asOf: asOf, homeDirectory: "")
        XCTAssertEqual(emptyHome.items.map(\.name), ["Library", "Pictures"])
    }

    /// Aliases are synthesised at the HOME level only. Deeper folders are the
    /// filesystem as recorded, with nothing hoisted into them.
    func testAliasesAreOnlySynthesisedAtTheHomeLevel() {
        buildFirmlinkedHome()
        let level = index().listing(sourceDirectory: "\(home)/Library", asOf: asOf, homeDirectory: home)
        XCTAssertEqual(level.items.map(\.name), ["Mobile Documents"])
        XCTAssertTrue(level.items.allSatisfy { !$0.isAlias })
    }

    /// Nothing catalogued at all: no aliases, no invented rows, and still the
    /// honest "this is not an empty folder" answer.
    func testAliasSynthesisSurvivesAnEmptyCatalog() {
        let level = index().listing(sourceDirectory: home, asOf: asOf, homeDirectory: home)
        XCTAssertTrue(level.items.isEmpty)
        XCTAssertFalse(level.hasCatalogData)
    }

    /// A home folder with no iCloud Drive container in the backup at all. The
    /// alias rows are DETECTED, not assumed — nothing is invented for a Mac that
    /// does not sync its home folder to iCloud.
    func testNoAliasesWhenTheContainerIsNotBackedUp() {
        record(syncID: strongholdID, syncName: "Stronghold",
               sourceFs: home, destinationFs: "/Volumes/Stronghold/Home",
               started: day(0), finished: day(1),
               backupDirFs: "/Volumes/Stronghold/.versions/d1",
               live: [entry("Pictures/holiday.jpg", size: 300, mod: day(0))])

        let level = index().listing(sourceDirectory: home, asOf: asOf, homeDirectory: home)
        XCTAssertEqual(level.items.map(\.name), ["Pictures"])
        XCTAssertTrue(level.items.allSatisfy { !$0.isAlias })
    }

    /// The shape Enter Space's own templates actually produce, which is the one
    /// that matters most: `HomeBackupTemplate` excludes
    /// `Library/Mobile Documents/**` and `ICloudDriveBackupTemplate` roots a
    /// SECOND sync at the container. So the container is not inside any
    /// destination that protects the home folder — it arrives as a sync rooted
    /// below — and the aliases have to be built out of that instead.
    func testFinderShapeWithASeparateICloudDriveSync() throws {
        record(syncID: strongholdID, syncName: "Stronghold",
               sourceFs: home, destinationFs: "/Volumes/Stronghold/Home",
               started: day(0), finished: day(1),
               backupDirFs: "/Volumes/Stronghold/.versions/d1",
               live: [entry("Pictures/holiday.jpg", size: 300, mod: day(0))])
        record(syncID: fortifiedID, syncName: "iCloud — Ark",
               sourceFs: iCloudDriveContainer, destinationFs: "b2:Ark",
               started: day(0), finished: day(1), backupDirFs: "b2:Ark/.v/d1",
               live: [entry("Documents/Taxes/2024.pdf", size: 1000, mod: day(0)),
                      entry("Downloads/installer.dmg", size: 2000, mod: day(0))])

        let level = index().listing(sourceDirectory: home, asOf: asOf, homeDirectory: home)
        XCTAssertEqual(level.items.map(\.displayName),
                       ["Documents", "Downloads", "iCloud Drive", "Library", "Pictures"])

        // The two folders the user came for are restorable straight from the
        // home level — they were cloned from a level the iCloud sync protects.
        let documents = try XCTUnwrap(level.items.first { $0.displayName == "Documents" })
        XCTAssertTrue(documents.isAlias)
        XCTAssertEqual(documents.sourcePath, "\(iCloudDriveContainer)/Documents")
        XCTAssertEqual(documents.copies.map(\.destinationName), ["iCloud — Ark"])
        XCTAssertNotNil(documents.recommendation)

        // iCloud Drive itself is a pass-through row: nothing is rooted at or
        // above `Library/Mobile Documents`, so it has no copies of its own —
        // exactly as the `Library` row it was hoisted out of. Honest, and the
        // same answer the tree gives if you walk down to it by hand.
        let drive = try XCTUnwrap(level.items.first { $0.displayName == "iCloud Drive" })
        XCTAssertTrue(drive.isAlias)
        XCTAssertEqual(drive.sourcePath, iCloudDriveContainer)
        XCTAssertEqual(drive.partialProtectors.map(\.syncName), ["iCloud — Ark"])
    }

    /// Hand-built level, so the footnote-versus-banner rule is pinned on its own
    /// rather than on whichever coverage the resolver happens to compute.
    private func listing(destinations: [RecoveryDestination],
                         warnings: [RecoveryDestination]) -> UnifiedRecoveryListing {
        UnifiedRecoveryListing(
            sourceDirectory: "\(home)/Documents",
            asOf: asOf,
            items: [],
            destinations: destinations,
            warnings: warnings.map {
                UnifiedRecoveryListing.DestinationWarning(
                    syncID: $0.syncID, destinationName: $0.syncName,
                    message: "Only goes back to June.")
            },
            hasCatalogData: true)
    }
}
