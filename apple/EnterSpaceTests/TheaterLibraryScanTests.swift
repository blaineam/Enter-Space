//
//  TheaterLibraryScanTests.swift
//  EnterSpaceTests
//
//  The Theater library view-model end to end over an in-memory source folder
//  and a canned TMDB: source management and persistence, the scan state
//  machine, shelf building (recent / continue / suggested / movies / shows /
//  genres), prior-match reuse on rescans, "Fix match" overrides, resume
//  selection and the persisted-library restore. Every store is a throwaway
//  suite; the rclone-backed remote cache is switched off.
//

import XCTest
@testable import EnterSpace

@MainActor
final class TheaterLibraryScanTests: XCTestCase {

    private var rig: TheaterTestRig!

    override func setUp() async throws {
        try await super.setUp()
        let dead = try XCTUnwrap(HermeticRclone.freeLoopbackPort())
        Rclone.qaRcUrlOverride = URL(string: "http://127.0.0.1:\(dead)/")
        rig = TheaterTestRig(listing: TheaterTestRig.standardListing())
    }

    override func tearDown() async throws {
        await rig.library.awaitScan()
        rig.tearDown()
        rig = nil
        Rclone.qaRcUrlOverride = nil
        try await super.tearDown()
    }

    private func entry(titled title: String) throws -> TheaterEntry {
        try XCTUnwrap(rig.library.shelves.flatMap(\.entries).first { $0.title == title }, title)
    }

    /// Watch-store and offline-store observers deliver on the main run loop.
    private func drain() async {
        ViewHost.spin(0.03)
        await Task.yield()
    }

    private func shelf(_ id: String) -> TheaterShelf? { rig.library.shelves.first { $0.id == id } }

    // MARK: Sources

    func testSourcesAreAddedOnceRemovedAndPersisted() async {
        let library = rig.library!
        XCTAssertTrue(library.sources.isEmpty)
        XCTAssertEqual(library.scanGate, .noSources)
        library.addSource(remote: "nas", path: "Movies")
        library.addSource(remote: "nas", path: "Movies")
        library.addSource(remote: "nas:", path: "/TV/")
        XCTAssertEqual(library.sources.count, 2, "the same remote + path is one source")
        XCTAssertEqual(library.scanGate, .ready)
        XCTAssertEqual(library.sources.map(\.displayName), ["nas/Movies", "nas/TV"])

        await rig.relaunch()
        XCTAssertEqual(rig.library.sources.count, 2, "sources survive a relaunch")
        let first = rig.library.sources[0]
        rig.library.removeSource(first)
        XCTAssertEqual(rig.library.sources.count, 1)
        await rig.relaunch()
        XCTAssertEqual(rig.library.sources.count, 1)
    }

    func testTheaterSourceDisplayNames() {
        XCTAssertEqual(TheaterSource(remote: "nas:", path: "").displayName, "nas")
        XCTAssertEqual(TheaterSource(remote: "nas", path: "/").displayName, "nas")
        XCTAssertEqual(TheaterSource(remote: "nas", path: "/a/b/").displayName, "nas/a/b")
        XCTAssertNotEqual(TheaterSource(remote: "a", path: "b/c").id, TheaterSource(remote: "a/b", path: "c").id)
    }

    // MARK: Scanning

    func testScanWithNoSourcesSaysSo() async {
        rig.library.scanAll()
        await rig.library.awaitScan()
        XCTAssertEqual(rig.library.phase, .failed("Add a folder first."))
        XCTAssertTrue(rig.library.scanProgress.isError)
        XCTAssertFalse(rig.library.scanProgress.isActive)
        XCTAssertFalse(rig.library.isBusy)
        XCTAssertFalse(rig.library.hasScannedOnce)
    }

    func testFullScanBuildsEveryShelf() async throws {
        await rig.scan()
        let library = rig.library!
        XCTAssertEqual(library.phase, .idle)
        XCTAssertTrue(library.hasScannedOnce)
        XCTAssertFalse(library.scanProgress.isActive)

        let ids = library.shelves.map(\.id)
        XCTAssertEqual(Array(ids.prefix(3)), ["recent", "movies", "shows"], ids.joined(separator: ","))
        XCTAssertTrue(ids.contains("genre-18"), "Drama is carried by 3+ titles: \(ids)")
        XCTAssertEqual(library.shelves.first { $0.id == "genre-18" }?.title, "Drama")
        XCTAssertFalse(ids.contains("continue"), "nothing watched yet")
        XCTAssertFalse(ids.contains("suggested"))

        // Movies: NFO-identified, search-identified and file-only entries all exist.
        let movies = try XCTUnwrap(shelf("movies")).entries
        XCTAssertEqual(movies.map(\.title).sorted(), ["Fight Club", "Heat", "Obscure Home Video", "Seven"])
        let fightClub = try entry(titled: "Fight Club")
        XCTAssertEqual(fightClub.tmdbID, 550)
        XCTAssertEqual(fightClub.year, 1999)
        XCTAssertEqual(fightClub.posterPath, "/poster.jpg")
        XCTAssertEqual(fightClub.path, "Library/Fight Club (1999)/Fight Club (1999).mkv",
                       "Play paths are remote-root relative: source path + scanned path")
        XCTAssertEqual(fightClub.overridePath, "Fight Club (1999)/Fight Club (1999).mkv")
        XCTAssertEqual(fightClub.fileSize, 2_000_000_000)
        XCTAssertEqual(fightClub.genreIDs, [18, 53])
        XCTAssertEqual(try entry(titled: "Heat").tmdbID, 949, "found by search")
        let obscure = try entry(titled: "Obscure Home Video")
        XCTAssertNil(obscure.tmdbID, "no confident TMDB match: stays a file-based entry")
        XCTAssertEqual(obscure.year, 2003)

        // Shows aggregate their episode files.
        let show = try XCTUnwrap(shelf("shows")).entries.first
        XCTAssertEqual(show?.title, "Breaking Bad")
        XCTAssertEqual(show?.kind, .show)
        XCTAssertEqual(show?.episodeFiles.count, 3)
        XCTAssertEqual(show?.episodeFiles.compactMap(\.season).sorted(), [1, 1, 2])
        XCTAssertEqual(show?.episodeFiles.first?.remote, "media")
        XCTAssertTrue(show?.episodeFiles.allSatisfy { $0.fullPath.hasPrefix("Library/Breaking Bad/") } ?? false)

        // Recently Added: newest file first (the show's newest episode, day 7).
        XCTAssertEqual(try XCTUnwrap(shelf("recent")).entries.first?.title, "Breaking Bad")
        XCTAssertNotNil(library.featured?.backdropPath, "the hero is a backdrop-bearing entry")
        XCTAssertTrue(library.hasUnresolvedEntries)

        let hits = rig.transport.requestCount(containing: "/search/movie")
        XCTAssertGreaterThan(hits, 0)
    }

    func testRescanReusesPriorMatchesUnlessForced() async throws {
        await rig.scan()
        let searches = rig.transport.requestCount(containing: "/search/movie")
        let listCalls = rig.listing.listCalls

        rig.library.scanAll()
        await rig.library.awaitScan()
        XCTAssertEqual(rig.listing.listCalls, listCalls + 1)
        let reusedSearches = rig.transport.requestCount(containing: "/search/movie") - searches
        XCTAssertEqual(reusedSearches, 1, "only the still-unmatched file is searched again; Heat reuses its id")
        XCTAssertEqual(try entry(titled: "Heat").tmdbID, 949)

        let beforeForced = rig.transport.requestCount(containing: "/search/movie")
        rig.library.scanAll(forceResolve: true)
        await rig.library.awaitScan()
        XCTAssertEqual(rig.transport.requestCount(containing: "/search/movie") - beforeForced, 2,
                       "an explicit rescan re-identifies every unresolved-by-NFO file")
    }

    func testAFinalScanDropsTitlesThatLeftTheFolder() async throws {
        await rig.scan()
        XCTAssertNotNil(try? entry(titled: "Seven"))
        rig.listing.setEntries(rig.listing.entries.filter { !$0.path.hasPrefix("Seven (1995)") })
        rig.library.scanAll()
        await rig.library.awaitScan()
        XCTAssertNil(rig.library.shelves.flatMap(\.entries).first { $0.title == "Seven" })
        XCTAssertNotNil(rig.library.shelves.flatMap(\.entries).first { $0.title == "Fight Club" })
    }

    func testAListingFailureIsReportedWithTheSourceName() async {
        rig.listing.setFailure(URLError(.notConnectedToInternet))
        await rig.scan()
        guard case .failed(let message) = rig.library.phase else { return XCTFail("expected a failure, got \(rig.library.phase)") }
        XCTAssertTrue(message.hasPrefix("Scan failed for media/Library"), message)
        XCTAssertTrue(rig.library.scanProgress.isError)
        XCTAssertFalse(rig.library.hasScannedOnce)

        // Recovers on the next scan.
        rig.listing.setFailure(nil)
        rig.library.scanAll()
        await rig.library.awaitScan()
        XCTAssertEqual(rig.library.phase, .idle)
        XCTAssertTrue(rig.library.hasScannedOnce)
    }

    func testAutoScanHonoursTheCooldownAndEmptySources() async {
        rig.library.autoScanIfNeeded()
        await rig.library.awaitScan()
        XCTAssertEqual(rig.listing.listCalls, 0, "no sources, no scan, and no 'add a folder' error either")
        XCTAssertEqual(rig.library.phase, .idle)

        await rig.scan()
        let after = rig.listing.listCalls
        rig.library.autoScanIfNeeded()
        await rig.library.awaitScan()
        XCTAssertEqual(rig.listing.listCalls, after, "a fresh library is not rescanned inside the cooldown")
    }

    func testTheLibrarySurvivesARelaunch() async throws {
        await rig.scan()
        let ids = rig.library.shelves.map(\.id)
        await rig.relaunch()
        XCTAssertTrue(rig.library.hasScannedOnce, "a restored library skips the first-run auto scan")
        XCTAssertEqual(rig.library.shelves.map(\.id), ids)
        XCTAssertEqual(rig.library.sources.count, 1)
        let listCalls = rig.listing.listCalls
        rig.library.autoScanIfNeeded()
        await rig.library.awaitScan()
        XCTAssertEqual(rig.listing.listCalls, listCalls, "the persisted scan date gates the auto rescan")
    }

    // MARK: Watch state

    func testWatchProgressBuildsContinueWatchingAndSuggestions() async throws {
        await rig.scan()
        let fightClub = try entry(titled: "Fight Club")
        let id = TheaterWatchStore.movieID(tmdbID: fightClub.tmdbID, remote: fightClub.remote, path: fightClub.path)
        rig.watchStore.record(id: id, position: 3_000, duration: 8_000)
        await drain()

        let resumed = try XCTUnwrap(shelf("continue"), "watching rebuilds the shelves live")
        XCTAssertEqual(resumed.entries.map(\.title), ["Fight Club"])
        XCTAssertEqual(rig.library.shelves.first?.id, "recent")
        XCTAssertEqual(rig.library.inProgress.map(\.title), ["Fight Club"])
        let suggested = try XCTUnwrap(shelf("suggested"), "shared genres suggest other unwatched titles").entries
        XCTAssertFalse(suggested.contains { $0.id == fightClub.id }, "a watched title is never suggested")
        XCTAssertTrue(suggested.contains { $0.title == "Seven" }, "Seven shares Drama + Thriller with the watched title")

        // Finishing it takes it off Continue Watching.
        rig.watchStore.markFinished(id: id)
        await drain()
        XCTAssertNil(shelf("continue"))
    }

    func testEpisodeProgressResumesTheShowAtThatEpisode() async throws {
        await rig.scan()
        let show = try entry(titled: "Breaking Bad")
        let queue = theaterEpisodeQueue(for: show)
        XCTAssertEqual(queue.count, 3)
        XCTAssertEqual(rig.library.resumeIndex(in: queue), 0, "nothing watched: start at the beginning")

        rig.watchStore.record(id: queue[1].id, position: 600, duration: 2_700)
        await drain()
        XCTAssertEqual(rig.library.resumeIndex(in: queue), 1, "the in-progress episode")
        XCTAssertEqual(shelf("continue")?.entries.map(\.title), ["Breaking Bad"], "one card per show")

        rig.watchStore.markFinished(id: queue[0].id)
        rig.watchStore.markFinished(id: queue[1].id)
        XCTAssertEqual(rig.library.resumeIndex(in: queue), 2, "first not-yet-finished episode")
        rig.watchStore.markFinished(id: queue[2].id)
        XCTAssertEqual(rig.library.resumeIndex(in: queue), 0, "everything watched: start over")
    }

    func testSequelsAreSuggestedBecauseOfTheirTitle() async throws {
        let t = Date(timeIntervalSince1970: 1_780_000_000)
        let listing = TheaterFakeListing(entries: [
            TheaterListingEntry(path: "Toy Story (1995).mkv", size: 1, modified: t),
            TheaterListingEntry(path: "Toy Story 2 (1999).mkv", size: 1, modified: t),
            TheaterListingEntry(path: "Unrelated Picture (2001).mkv", size: 1, modified: t),
        ])
        let local = TheaterTestRig(listing: listing, standardRoutes: false)
        defer { local.tearDown() }
        local.transport.route("/search/movie", TheaterJSON.emptySearch)
        await local.scan()
        let toyStory = try XCTUnwrap(local.library.shelves.flatMap(\.entries).first { $0.title == "Toy Story" })
        local.watchStore.record(id: TheaterWatchStore.movieID(tmdbID: nil, remote: toyStory.remote, path: toyStory.path),
                                position: 100, duration: 6_000)
        ViewHost.spin(0.03)
        await Task.yield()
        let suggested = try XCTUnwrap(local.library.shelves.first { $0.id == "suggested" }).entries
        XCTAssertEqual(suggested.first?.title, "Toy Story 2", "same-franchise titles rank first")
    }

    // MARK: Fix match

    func testFixMatchPinsTheOverrideAndRewritesTheEntry() async throws {
        // Without the library's own copy of Seven: shelves show one card per
        // TMDB id, so with both files matched to 551 either could be the card.
        rig.listing.setEntries(rig.listing.entries.filter { !$0.path.hasPrefix("Seven (1995)") })
        await rig.scan()
        let obscure = try entry(titled: "Obscure Home Video")
        await rig.library.applyOverride(for: obscure, tmdbID: 551, kind: .movie)

        let fixed = try XCTUnwrap(rig.library.shelves.flatMap(\.entries).first { $0.id == obscure.id })
        XCTAssertEqual(fixed.tmdbID, 551)
        XCTAssertEqual(fixed.title, "Seven")
        XCTAssertEqual(fixed.posterPath, "/poster.jpg")
        let pinned = try XCTUnwrap(rig.overrides.pinnedOverride(remote: "media", path: obscure.overridePath ?? ""))
        XCTAssertEqual(pinned.tmdbID, 551)

        // The correction survives a relaunch and a rescan.
        await rig.relaunch()
        XCTAssertEqual(rig.library.shelves.flatMap(\.entries).first { $0.id == obscure.id }?.tmdbID, 551)
        rig.library.scanAll()
        await rig.library.awaitScan()
        XCTAssertEqual(rig.library.shelves.flatMap(\.entries).first { $0.id == obscure.id }?.tmdbID, 551,
                       "a pinned override wins over the scanner's own guess")
    }

    /// Re-matching a file to a film the library already holds folds it into
    /// that film's card; the detail page must still get the corrected entry.
    func testFixMatchToAFilmAlreadyInTheLibraryReturnsTheCorrectedEntry() async throws {
        await rig.scan()
        let obscure = try entry(titled: "Obscure Home Video")
        let result = await rig.library.applyOverride(for: obscure, tmdbID: 551, kind: .movie)
        let fixed = try XCTUnwrap(result)
        XCTAssertEqual(fixed.id, obscure.id)
        XCTAssertEqual(fixed.tmdbID, 551)
        XCTAssertEqual(fixed.title, "Seven")
        XCTAssertEqual(fixed.posterPath, "/poster.jpg")
        XCTAssertNotNil(fixed.matchPinnedAt)
        let sevens = rig.library.shelves.flatMap(\.entries).filter { $0.kind == .movie && $0.tmdbID == 551 }
        XCTAssertEqual(Set(sevens.map(\.id)).count, 1, "one card per movie")
    }

    /// The file date doesn't change when only its match does, so a peer's
    /// newer Fix Match has to win the merge on its pin date.
    func testAPeersNewerFixMatchWinsTheMergeAndAnOlderOneDoesNot() {
        let modified = Date(timeIntervalSince1970: 1_000)
        let local = TheaterEntry(id: "m", kind: .movie, title: "Wrong", year: 1990, tmdbID: 1,
                                 posterPath: "/wrong.jpg", backdropPath: nil, genreIDs: [1],
                                 remote: "media", path: "Movies/m.mkv", overridePath: "m.mkv",
                                 episodeFiles: [], modified: modified, fileSize: 10)
        var peer = local
        peer.tmdbID = 551; peer.title = "Seven"; peer.year = 1995
        peer.posterPath = "/poster.jpg"; peer.genreIDs = [18, 53]
        peer.matchPinnedAt = Date(timeIntervalSince1970: 2_000)

        let merged = TheaterLibrary.mergedEntry(local: local, incoming: peer)
        XCTAssertEqual(merged.tmdbID, 551)
        XCTAssertEqual(merged.title, "Seven")
        XCTAssertEqual(merged.posterPath, "/poster.jpg")
        XCTAssertEqual(merged.matchPinnedAt, peer.matchPinnedAt)

        // This device fixed it more recently: an older peer pin doesn't undo it.
        var newerLocal = local
        newerLocal.matchPinnedAt = Date(timeIntervalSince1970: 3_000)
        XCTAssertEqual(TheaterLibrary.mergedEntry(local: newerLocal, incoming: peer).tmdbID, 1)
        // No pins anywhere: unchanged newer-file-wins behaviour.
        var unpinnedPeer = peer
        unpinnedPeer.matchPinnedAt = nil
        XCTAssertEqual(TheaterLibrary.mergedEntry(local: local, incoming: unpinnedPeer).tmdbID, 1)
    }

    /// A show is pinned as a whole, ahead of its tvshow.nfo (1396 here), and
    /// the pin holds across a relaunch and a rescan.
    func testFixMatchOnAShowPinsTheWholeShowOverItsNFO() async throws {
        rig.transport.route("/tv/60059", TheaterJSON.show(id: 60059, name: "Better Call Saul", year: 2015, seasons: 1))
        await rig.scan()
        let show = try entry(titled: "Breaking Bad")
        let result = await rig.library.applyOverride(for: show, tmdbID: 60059, kind: .episode)
        let fixed = try XCTUnwrap(result)
        XCTAssertEqual(fixed.id, show.id)
        XCTAssertEqual(fixed.tmdbID, 60059)
        XCTAssertEqual(fixed.title, "Better Call Saul")
        XCTAssertNotNil(fixed.matchPinnedAt)
        XCTAssertEqual(rig.overrides.pinnedOverride(remote: TheaterLibrary.showOverrideRemote, path: show.id)?.tmdbID, 60059)

        await rig.relaunch()
        XCTAssertEqual(rig.library.shelves.flatMap(\.entries).first { $0.id == show.id }?.tmdbID, 60059)
        rig.library.scanAll()
        await rig.library.awaitScan()
        let rescanned = rig.library.shelves.flatMap(\.entries).first { $0.id == show.id }
        XCTAssertEqual(rescanned?.tmdbID, 60059, "the pin wins over tvshow.nfo after a rescan")
        XCTAssertEqual(rescanned?.title, "Better Call Saul")
        // Episodes now key their watch history on the corrected show.
        let queue = theaterEpisodeQueue(for: try XCTUnwrap(rescanned))
        XCTAssertTrue(queue.allSatisfy { $0.id.hasPrefix("ep:tmdb:60059:") })
    }

    /// A show folder can only be matched to a TV show.
    func testFixMatchOnAShowWithAMovieIsIgnored() async throws {
        await rig.scan()
        let show = try entry(titled: "Breaking Bad")
        let result = await rig.library.applyOverride(for: show, tmdbID: 550, kind: .movie)
        XCTAssertNil(result)
        XCTAssertTrue(rig.overrides.allOverrides().isEmpty)
        XCTAssertEqual(try entry(titled: "Breaking Bad").tmdbID, 1396)
    }

    func testFixMatchWithoutALocationDoesNothing() async {
        let orphan = TheaterEntry(id: "x", kind: .movie, title: "Orphan", year: nil, tmdbID: nil,
                                  posterPath: nil, backdropPath: nil, genreIDs: [], remote: nil, path: nil,
                                  overridePath: nil, episodeFiles: [], modified: nil, fileSize: nil)
        await rig.library.applyOverride(for: orphan, tmdbID: 1, kind: .movie)
        XCTAssertTrue(rig.overrides.allOverrides().isEmpty)
        XCTAssertTrue(rig.library.shelves.isEmpty)
    }

    // MARK: Details

    func testDetailFetchesGoThroughTheClient() async throws {
        let movie = try await rig.library.movieDetails(id: 550)
        XCTAssertEqual(movie.title, "Fight Club")
        let show = try await rig.library.tvDetails(id: 1396)
        XCTAssertEqual(show.name, "Breaking Bad")
        let season = try await rig.library.season(showID: 1396, seasonNumber: 1)
        XCTAssertEqual(season.episodes?.count, 2)
        do {
            _ = try await rig.library.movieDetails(id: 9)
            XCTFail("an unreachable id throws")
        } catch {}
    }

    // MARK: Entry value types

    func testEntryFormattingAndFilePaths() {
        var entry = TheaterEntry(id: "e", kind: .movie, title: "T", year: nil, tmdbID: nil, posterPath: nil,
                                 backdropPath: nil, genreIDs: [], remote: "r", path: "A/B/Film.mkv",
                                 overridePath: nil, episodeFiles: [], modified: nil, fileSize: nil)
        XCTAssertNil(entry.fileDurationText)
        XCTAssertNil(entry.fileResolutionText)
        entry.duration = 6_180
        entry.width = 1920
        entry.height = 1080
        XCTAssertEqual(entry.fileDurationText, "1h 43m")
        XCTAssertEqual(entry.fileResolutionText, "1920 × 1080")
        entry.duration = 1_500
        XCTAssertEqual(entry.fileDurationText, "25m")
        entry.duration = 0
        XCTAssertNil(entry.fileDurationText)
        XCTAssertEqual(entry.movieFolderPath, "A/B")
        XCTAssertEqual(entry.movieFileName, "Film.mkv")

        let file = TheaterEpisodeFile(season: 1, episode: 2, remote: "r", fullPath: "Show/S01/e2.mkv", fileSize: 5)
        XCTAssertEqual(file.folderPath, "Show/S01")
        XCTAssertEqual(file.fileName, "e2.mkv")
        XCTAssertEqual(file.id, "r\u{1F}Show/S01/e2.mkv")
    }
}
