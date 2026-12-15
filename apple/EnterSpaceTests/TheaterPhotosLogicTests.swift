//
//  TheaterPhotosLogicTests.swift
//  EnterSpaceTests
//
//  Pure logic behind Theater (watch store, play queue ordering, entry labels)
//  and Photos Library (path matching, pending-scan hints, multi-select model).
//  Every store is a throwaway suite / in-memory KVS (TestSharedStores).
//

import XCTest
@testable import EnterSpace

@MainActor
final class TheaterWatchStoreTests: XCTestCase {

    private var stores: TestSharedStores!
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        stores = TestSharedStores()
        suite = "com.blainemiller.ReSpace.theater-tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }
    override func tearDown() {
        stores.uninstall()
        defaults.removePersistentDomain(forName: suite)
    }

    func testStableIDs() {
        XCTAssertEqual(TheaterWatchStore.movieID(tmdbID: 603, remote: "R", path: "p"), "movie:tmdb:603")
        XCTAssertEqual(TheaterWatchStore.movieID(tmdbID: nil, remote: "R", path: "a/b.mkv"), "movie:file:R\u{1F}a/b.mkv")
        XCTAssertEqual(TheaterWatchStore.movieID(tmdbID: nil, remote: nil, path: nil), "movie:file:\u{1F}")
        XCTAssertEqual(TheaterWatchStore.episodeID(tmdbID: 5, season: 2, episode: 3, remote: "R", fullPath: "x"), "ep:tmdb:5:S02E03")
        XCTAssertEqual(TheaterWatchStore.episodeID(tmdbID: 5, season: nil, episode: 3, remote: "R", fullPath: "x"), "ep:file:R\u{1F}x")
    }

    func testTimeLabel() {
        XCTAssertEqual(TheaterWatchStore.timeLabel(for: 0), "0:00")
        XCTAssertEqual(TheaterWatchStore.timeLabel(for: 75), "1:15")
        XCTAssertEqual(TheaterWatchStore.timeLabel(for: 3_725), "1:02:05")
        XCTAssertEqual(TheaterWatchStore.timeLabel(for: -9), "0:00")
    }

    func testRecordResumeAndFinishedThresholds() {
        let s = TheaterWatchStore(defaults: defaults)
        s.record(id: "m", position: 3, duration: 1000)
        XCTAssertNil(s.resumePosition(for: "m"), "under the minimum resume seconds")
        s.record(id: "m", position: 30, duration: 1000)
        XCTAssertEqual(s.resumePosition(for: "m"), 30)
        XCTAssertNil(s.promptResumePosition(for: "m"), "under the prompt threshold")
        s.record(id: "m", position: 300, duration: 1000)
        XCTAssertEqual(s.promptResumePosition(for: "m"), 300)
        XCTAssertEqual(s.record(for: "m")?.progressFraction ?? 0, 0.3, accuracy: 1e-9)
        s.record(id: "m", position: 950, duration: 1000)
        XCTAssertTrue(s.record(for: "m")!.finished)
        XCTAssertNil(s.resumePosition(for: "m"), "never resume into the credits")
        // Once finished, an earlier scrub does not un-finish it.
        s.record(id: "m", position: 10, duration: 1000)
        XCTAssertTrue(s.record(for: "m")!.finished)
    }

    func testRecordRejectsBadPositionsAndKeepsKnownDuration() {
        let s = TheaterWatchStore(defaults: defaults)
        s.record(id: "x", position: .nan, duration: 10)
        s.record(id: "x", position: -1, duration: 10)
        XCTAssertNil(s.record(for: "x"))
        s.record(id: "x", position: 20, duration: 100)
        s.record(id: "x", position: 40, duration: 0)
        XCTAssertEqual(s.record(for: "x")?.durationSeconds, 100, "unknown duration falls back to the stored one")
    }

    func testInProgressShelfOrderingAndFilters() {
        let s = TheaterWatchStore(defaults: defaults)
        s.record(id: "old", position: 100, duration: 1000)
        s.record(id: "done", position: 990, duration: 1000)
        s.record(id: "tiny", position: 2, duration: 1000)
        s.record(id: "nodur", position: 60, duration: 0)
        s.record(id: "new", position: 200, duration: 1000)
        let ids = s.inProgress().map(\.id)
        XCTAssertEqual(ids.first, "new")
        XCTAssertEqual(Set(ids), ["old", "new", "nodur"])
    }

    func testMarkFinishedAndClear() {
        let s = TheaterWatchStore(defaults: defaults)
        s.record(id: "a", position: 10, duration: 200)
        s.markFinished(id: "a")
        XCTAssertEqual(s.record(for: "a")?.positionSeconds, 200)
        XCTAssertTrue(s.record(for: "a")!.finished)
        s.markFinished(id: "never-seen")
        XCTAssertTrue(s.record(for: "never-seen")!.finished)
        s.clear(id: "a")
        XCTAssertNil(s.resumePosition(for: "a"))
        XCTAssertEqual(s.record(for: "a")?.positionSeconds, 0)
        XCTAssertEqual(s.record(for: "a")?.finished, false)
        // The reset survives a relaunch that merges the iCloud copy back in.
        XCTAssertEqual(TheaterWatchStore(defaults: defaults).record(for: "a")?.positionSeconds, 0)
    }

    func testRecordsPersistAcrossInstancesAndRoamViaKVS() {
        let s = TheaterWatchStore(defaults: defaults)
        s.record(id: "p", position: 50, duration: 500)
        let again = TheaterWatchStore(defaults: defaults)
        XCTAssertEqual(again.record(for: "p")?.positionSeconds, 50)

        // A different device (empty defaults) picks the record up from KVS.
        let other = UserDefaults(suiteName: "com.blainemiller.ReSpace.theater-tests.\(UUID().uuidString)")!
        let phone = TheaterWatchStore(defaults: other)
        XCTAssertEqual(phone.record(for: "p")?.positionSeconds, 50)
    }

    func testCloudMergeKeepsNewestAndBadDefaultsBytesAreIgnored() {
        defaults.set(Data("garbage".utf8), forKey: "theaterWatchRecords")
        defaults.set(Data("garbage".utf8), forKey: "theaterPlaybackPreferences")
        let s = TheaterWatchStore(defaults: defaults)
        XCTAssertTrue(s.records.isEmpty)
        XCTAssertTrue(s.playbackPreferences.isEmpty)
        let nilStore = TheaterWatchStore(defaults: nil)
        nilStore.record(id: "z", position: 9, duration: 90)
        XCTAssertNotNil(nilStore.record(for: "z"))
        nilStore.recordPlaybackPreferences(TheaterPlaybackPreferences(), scope: "s")
    }

    // MARK: Resume survives a changed metadata id (7.5.1 regression)

    func testWatchIDsAddTheFileKeyAndOnlyOnce() {
        let movie = TheaterPlayItem(id: "movie:tmdb:603", remote: "NAS", fullPath: "Movies/m.mkv",
                                    title: "M", season: nil, episode: nil)
        XCTAssertEqual(movie.watchIDs, ["movie:tmdb:603", "movie:file:NAS\u{1F}Movies/m.mkv"])
        let unmatched = TheaterPlayItem(id: "movie:file:NAS\u{1F}Movies/m.mkv", remote: "NAS",
                                        fullPath: "Movies/m.mkv", title: "M", season: nil, episode: nil)
        XCTAssertEqual(unmatched.watchIDs, ["movie:file:NAS\u{1F}Movies/m.mkv"])
        let ep = TheaterPlayItem(id: "ep:tmdb:5:S01E02", remote: "NAS", fullPath: "TV/S/e2.mkv",
                                 title: "S", season: 1, episode: 2)
        XCTAssertEqual(ep.watchIDs, ["ep:tmdb:5:S01E02", "ep:file:NAS\u{1F}TV/S/e2.mkv"])
    }

    /// A title watched while matched to one TMDB id, then re-scanned under
    /// another (an .nfo read from one mirror copy and not the other), must
    /// still offer Resume at the saved time.
    func testResumeFollowsTheFileWhenTheTMDBIDChanges() {
        let s = TheaterWatchStore(defaults: defaults)
        let before = TheaterPlayItem(id: "movie:tmdb:111", remote: "NAS", fullPath: "Movies/m.mkv",
                                     title: "M", season: nil, episode: nil)
        s.record(ids: before.watchIDs, position: 1_800, duration: 6_000)
        var after = before
        after.id = "movie:tmdb:222"
        XCTAssertEqual(s.promptResumePosition(for: after.watchIDs), 1_800)
        var unmatched = before
        unmatched.id = "movie:file:NAS\u{1F}Movies/m.mkv"
        XCTAssertEqual(s.promptResumePosition(for: unmatched.watchIDs), 1_800)
        // Finishing under the new id finishes every alias.
        s.markFinished(ids: after.watchIDs)
        XCTAssertNil(s.resumePosition(for: before.watchIDs))
    }

    func testNewestAliasWins() {
        let s = TheaterWatchStore(defaults: defaults)
        s.record(id: "movie:tmdb:1", position: 500, duration: 6_000)
        s.record(id: "movie:file:R\u{1F}p", position: 2_000, duration: 6_000)
        XCTAssertEqual(s.resumePosition(for: ["movie:tmdb:1", "movie:file:R\u{1F}p"]), 2_000)
    }

    /// Two devices share one KVS key. A device that saves a position must not
    /// erase a newer position another device already pushed.
    func testPushDoesNotEraseAnotherDevicesNewerRecord() {
        let tvDefaults = UserDefaults(suiteName: "com.blainemiller.ReSpace.theater-tests.\(UUID().uuidString)")!
        let phoneDefaults = UserDefaults(suiteName: "com.blainemiller.ReSpace.theater-tests.\(UUID().uuidString)")!
        let phone = TheaterWatchStore(defaults: phoneDefaults)   // launched, has merged nothing yet
        let tv = TheaterWatchStore(defaults: tvDefaults)
        tv.record(id: "movie:tmdb:7", position: 3_000, duration: 6_000)
        // The phone saves something else before any change notice reaches it.
        phone.record(id: "movie:tmdb:8", position: 100, duration: 6_000)
        // A third device (or the phone after relaunch) still sees the TV's position.
        let mac = TheaterWatchStore(defaults: UserDefaults(suiteName: "com.blainemiller.ReSpace.theater-tests.\(UUID().uuidString)")!)
        XCTAssertEqual(mac.resumePosition(for: "movie:tmdb:7"), 3_000)
        XCTAssertEqual(mac.resumePosition(for: "movie:tmdb:8"), 100)
        XCTAssertEqual(phone.resumePosition(for: "movie:tmdb:7"), 3_000)
    }

    func testPlaybackPreferencesScopeAndGlobalFallback() {
        let s = TheaterWatchStore(defaults: defaults)
        XCTAssertNil(s.resolvedPlaybackPreferences(scope: "series:tmdb:1"))
        var p = TheaterPlaybackPreferences()
        p.audioLanguage = "ja"
        p.legibleOff = true
        p.rate = 1.5
        s.recordPlaybackPreferences(p, scope: "series:tmdb:1")
        XCTAssertEqual(s.resolvedPlaybackPreferences(scope: "series:tmdb:1")?.audioLanguage, "ja")
        // Another show with no preference of its own inherits the last choice.
        let inherited = s.resolvedPlaybackPreferences(scope: "movie:tmdb:9")
        XCTAssertEqual(inherited?.rate, 1.5)
        XCTAssertEqual(inherited?.legibleOff, true)
        // Survives a relaunch.
        let again = TheaterWatchStore(defaults: defaults)
        XCTAssertEqual(again.resolvedPlaybackPreferences(scope: "series:tmdb:1")?.audioLanguage, "ja")
    }
}

final class TheaterPlayQueueTests: XCTestCase {

    private func ep(_ s: Int?, _ e: Int?, _ path: String) -> TheaterEpisodeFile {
        TheaterEpisodeFile(season: s, episode: e, remote: "R", fullPath: path, fileSize: nil)
    }

    private func show(_ files: [TheaterEpisodeFile], tmdb: Int? = 42) -> TheaterEntry {
        TheaterEntry(id: "show", kind: .show, title: "Show", year: 2020, tmdbID: tmdb, posterPath: nil,
                     backdropPath: nil, genreIDs: [], remote: nil, path: nil, overridePath: nil,
                     episodeFiles: files, modified: nil, fileSize: nil)
    }

    func testQueueOrdersSeasonsEpisodesSpecialsLastUnnumberedLast() {
        let q = theaterEpisodeQueue(for: show([
            ep(0, 1, "special"), ep(2, 1, "s2e1"), ep(1, 2, "s1e2"), ep(nil, nil, "mystery"),
            ep(1, 1, "s1e1"), ep(1, nil, "s1-unnumbered"),
        ]))
        XCTAssertEqual(q.map(\.fullPath), ["s1e1", "s1e2", "s1-unnumbered", "s2e1", "special", "mystery"])
        XCTAssertEqual(q.first?.episodeCode, "S01E01")
        XCTAssertEqual(q.first?.id, "ep:tmdb:42:S01E01")
        XCTAssertNil(q.last?.episodeCode)
    }

    func testQueueTieBreaksByPathAndFallsBackToFileIDsWithoutTMDB() {
        let q = theaterEpisodeQueue(for: show([ep(1, 1, "b.mkv"), ep(1, 1, "a.mkv")], tmdb: nil))
        XCTAssertEqual(q.map(\.fullPath), ["a.mkv", "b.mkv"])
        XCTAssertTrue(q[0].id.hasPrefix("ep:file:"))
    }

    func testPreferenceScopeGroupsSeriesAndKeepsMovies() {
        let tmdb = TheaterPlayItem(id: "ep:tmdb:77:S01E02", remote: "R", fullPath: "p", title: "T", season: 1, episode: 2)
        XCTAssertEqual(tmdb.preferenceScope, "series:tmdb:77")
        let file = TheaterPlayItem(id: "ep:file:R\u{1F}p", remote: "R", fullPath: "p", title: "Show", season: nil, episode: nil)
        XCTAssertEqual(file.preferenceScope, "series:file:R\u{1F}Show")
        let movie = TheaterPlayItem(id: "movie:tmdb:5", remote: "R", fullPath: "p", title: "M", season: nil, episode: nil)
        XCTAssertEqual(movie.preferenceScope, "movie:tmdb:5")
    }

    func testMovieItemNeedsRemoteAndPath() {
        var e = TheaterEntry(id: "m", kind: .movie, title: "Movie", year: nil, tmdbID: 9, posterPath: nil,
                             backdropPath: nil, genreIDs: [], remote: "R", path: "dir/m.mkv", overridePath: nil,
                             episodeFiles: [], modified: nil, fileSize: nil)
        let item = TheaterPlayItem.movie(from: e)
        XCTAssertEqual(item?.id, "movie:tmdb:9")
        XCTAssertEqual(item?.fullPath, "dir/m.mkv")
        e.path = nil
        XCTAssertNil(TheaterPlayItem.movie(from: e))
    }

    func testEntryAndEpisodeLabels() {
        var e = show([])
        XCTAssertNil(e.fileDurationText)
        XCTAssertNil(e.fileResolutionText)
        e.duration = 6_180
        e.width = 1920; e.height = 1080
        XCTAssertEqual(e.fileDurationText, "1h 43m")
        XCTAssertEqual(e.fileResolutionText, "1920 × 1080")
        e.duration = 600
        XCTAssertEqual(e.fileDurationText, "10m")
        e.width = 0
        XCTAssertNil(e.fileResolutionText)
        let f = ep(1, 1, "Show/Season 1/e1.mkv")
        XCTAssertEqual(f.folderPath, "Show/Season 1")
        XCTAssertEqual(f.fileName, "e1.mkv")
        XCTAssertEqual(f.id, "R\u{1F}Show/Season 1/e1.mkv")
    }
}

// MARK: - Photos Library logic

final class PhotosPathMatchTests: XCTestCase {

    func testNormalizeTrimsSlashes() {
        XCTAssertEqual(PhotosPathMatch.normalizedPath("//a/b//"), "a/b")
        XCTAssertEqual(PhotosPathMatch.normalizedPath("/"), "")
        XCTAssertEqual(PhotosPathMatch.normalizedPath("a"), "a")
    }

    func testPrefixIsComponentAwareAndEmptyRootMatchesAll() {
        XCTAssertTrue(PhotosPathMatch.hasPathPrefix("Photos/2024/a.jpg", "Photos"))
        XCTAssertTrue(PhotosPathMatch.hasPathPrefix("/Photos/", "Photos"))
        XCTAssertFalse(PhotosPathMatch.hasPathPrefix("Photos2/a.jpg", "Photos"), "sibling with a shared name prefix")
        XCTAssertTrue(PhotosPathMatch.hasPathPrefix("anything", ""))
        XCTAssertTrue(PhotosPathMatch.hasPathPrefix("anything", "/"))
    }

    func testOverlapsIsSymmetricAndRemoteScoped() {
        XCTAssertTrue(PhotosPathMatch.overlaps(writeRemote: "R", writePath: "Photos", sourceRemote: "R", sourcePath: "Photos/2024"))
        XCTAssertTrue(PhotosPathMatch.overlaps(writeRemote: "R", writePath: "Photos/2024", sourceRemote: "R", sourcePath: "Photos"))
        XCTAssertFalse(PhotosPathMatch.overlaps(writeRemote: "R", writePath: "A", sourceRemote: "R", sourcePath: "B"))
        XCTAssertFalse(PhotosPathMatch.overlaps(writeRemote: "Q", writePath: "A", sourceRemote: "R", sourcePath: "A"))
        XCTAssertFalse(PhotosPathMatch.overlaps(writeRemote: nil, writePath: "A", sourceRemote: "R", sourcePath: "A"), "a local destination never overlaps a remote")
    }
}

final class PhotosPendingScanTests: XCTestCase {
    private var stores: TestSharedStores!
    override func setUp() { stores = TestSharedStores() }
    override func tearDown() { stores.uninstall() }

    func testRecordNormalizesDedupesAndDrainEmpties() {
        XCTAssertTrue(PhotosPendingScan.drain().isEmpty)
        PhotosPendingScan.record(remote: "R", path: "/a/b/")
        PhotosPendingScan.record(remote: "R", path: "a/b")
        PhotosPendingScan.record(remote: nil, path: "local")
        let hints = PhotosPendingScan.drain()
        XCTAssertEqual(hints, [.init(remote: "R", path: "a/b"), .init(remote: nil, path: "local")])
        XCTAssertTrue(PhotosPendingScan.drain().isEmpty)
    }

    func testHintsAreCappedKeepingNewest() {
        for i in 0..<70 { PhotosPendingScan.record(remote: "R", path: "p\(i)") }
        let hints = PhotosPendingScan.drain()
        XCTAssertEqual(hints.count, 64)
        XCTAssertEqual(hints.first?.path, "p6")
        XCTAssertEqual(hints.last?.path, "p69")
    }
}

#if !os(tvOS)
@MainActor
final class PhotosSelectionModelTests: XCTestCase {

    private func items(_ n: Int) -> [MediaIndexItem] {
        (0..<n).map { MediaIndexItem(id: "i\($0)", remote: "R", path: "p/\($0).jpg", kind: .photo, size: 1) }
    }

    func testToggleSelectOnlyAndClear() {
        let m = PhotosSelectionModel()
        let all = items(5)
        m.updateOrder(all)
        XCTAssertFalse(m.hasSelection)
        m.toggle(all[1]); m.toggle(all[3])
        XCTAssertEqual(m.count, 2)
        XCTAssertTrue(m.isSelected("i1"))
        m.toggle(all[1])
        XCTAssertFalse(m.isSelected("i1"))
        m.selectOnly(all[4])
        XCTAssertEqual(m.selected, ["i4"])
        m.clear()
        XCTAssertFalse(m.hasSelection)
    }

    func testExtendSelectsInclusiveRangeFromAnchorBothDirections() {
        let m = PhotosSelectionModel()
        let all = items(8)
        m.updateOrder(all)
        m.selectOnly(all[2])
        m.extend(to: all[5])
        XCTAssertEqual(m.selected, ["i2", "i3", "i4", "i5"])
        m.selectOnly(all[6])
        m.extend(to: all[4])
        XCTAssertEqual(m.selected, ["i4", "i5", "i6"])
        XCTAssertEqual(m.selectedItems.map(\.id), ["i4", "i5", "i6"], "selectedItems follow display order")
    }

    func testExtendWithoutAnchorOrUnknownItemJustAddsIt() {
        let m = PhotosSelectionModel()
        m.updateOrder(items(3))
        m.extend(to: MediaIndexItem(id: "ghost", remote: "R", path: "g.jpg", kind: .photo, size: 1))
        XCTAssertEqual(m.selected, ["ghost"])
    }

    func testSelectAllAndRemove() {
        let m = PhotosSelectionModel()
        m.updateOrder(items(4))
        m.selectAll()
        XCTAssertEqual(m.count, 4)
        m.remove(ids: ["i0", "i1", "nope"])
        XCTAssertEqual(m.selected, ["i2", "i3"])
    }

    func testDuplicateIDsInOrderDoNotCrash() {
        let m = PhotosSelectionModel()
        var all = items(3); all.append(all[0])
        m.updateOrder(all)
        m.selectOnly(all[0]); m.extend(to: all[2])
        XCTAssertEqual(m.selected, ["i0", "i1", "i2"])
    }
}
#endif
