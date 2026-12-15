//
//  TheaterViewsHostingTests.swift
//  EnterSpaceTests
//
//  The Theater root, hero, welcome, add-folder, detail and fix-match screens
//  hosted off-screen over a library scanned from an in-memory folder and a
//  canned TMDB (see TheaterTestRig). The player is never presented, and the
//  rclone RC is pointed at a closed port so frame-grab posters fail fast.
//

import XCTest
import SwiftUI
@testable import EnterSpace

@MainActor
final class TheaterViewsHostingTests: XCTestCase {

    private var rig: TheaterTestRig!
    private var rcloneManager: RcloneManager!

    override func setUp() async throws {
        try await super.setUp()
        let dead = try XCTUnwrap(HermeticRclone.freeLoopbackPort())
        Rclone.qaRcUrlOverride = URL(string: "http://127.0.0.1:\(dead)/")
        rig = TheaterTestRig(listing: TheaterTestRig.standardListing())
        rcloneManager = RcloneManager()
    }

    override func tearDown() async throws {
        await rig.library.awaitScan()
        rig.tearDown()
        rig = nil
        rcloneManager = nil
        Rclone.qaRcUrlOverride = nil
        try await super.tearDown()
    }

    // MARK: Helpers

    private func render<V: View>(_ view: V, size: CGSize = CGSize(width: 900, height: 800),
                                 passes: Int = 16) async -> Hosted<V> {
        let host = hosted(view, size: size)
        for _ in 0..<passes {
            await Task.yield()
            host.layout()
        }
        return host
    }

    private func entry(titled title: String) throws -> TheaterEntry {
        try XCTUnwrap(rig.library.shelves.flatMap(\.entries).first { $0.title == title }, title)
    }

    private func detail(_ entry: TheaterEntry, played: ((Int, TimeInterval?) -> Void)? = nil) -> some View {
        TheaterDetailView(entry: entry) { queue, index, startAt in played?(queue.count, startAt) }
            .environmentObject(rig.library)
    }

    // MARK: Root view

    func testRootViewAcrossItsStates() async throws {
        // 1. Nothing linked: the welcome / add-a-folder onboarding.
        var host = await render(TheaterRootView(library: rig.library).environmentObject(rcloneManager))
        XCTAssertTrue(host.didRender)
        host.tearDown()

        // 2. A linked source that has not scanned yet (the view kicks the scan itself).
        rig.library.addSource(remote: "media", path: "Library")
        host = await render(TheaterRootView(library: rig.library).environmentObject(rcloneManager))
        XCTAssertTrue(host.didRender)
        await rig.library.awaitScan()
        for _ in 0..<8 { await Task.yield(); host.layout() }
        XCTAssertTrue(rig.library.hasScannedOnce, "opening Theater with a stale library scans it")
        host.tearDown()

        // 3. A scanned library: hero + shelves.
        host = await render(TheaterRootView(library: rig.library).environmentObject(rcloneManager))
        XCTAssertGreaterThan(host.hostedViewCount, 5, "the hero and every shelf's cards rendered")
        host.tearDown()

        // 4. With Continue Watching.
        let fightClub = try entry(titled: "Fight Club")
        rig.watchStore.record(id: TheaterWatchStore.movieID(tmdbID: 550, remote: fightClub.remote, path: fightClub.path),
                              position: 2_000, duration: 8_000)
        ViewHost.spin(0.03)
        host = await render(TheaterRootView(library: rig.library).environmentObject(rcloneManager))
        XCTAssertNotNil(rig.library.shelves.first { $0.id == "continue" })
        XCTAssertTrue(host.didRender)
        host.tearDown()
    }

    func testRootViewShowsTheScanProgressAndErrorBars() async throws {
        rig.library.addSource(remote: "media", path: "Library")
        // A failing scan leaves the error bar up.
        rig.listing.setFailure(URLError(.notConnectedToInternet))
        rig.library.scanAll()
        await rig.library.awaitScan()
        XCTAssertTrue(rig.library.scanProgress.isError)
        let host = await render(TheaterRootView(library: rig.library).environmentObject(rcloneManager))
        XCTAssertTrue(host.didRender)
        host.tearDown()
    }

    func testRootViewWithAnEmptyLibraryExplainsItself() async throws {
        let empty = TheaterTestRig(listing: TheaterFakeListing(entries: []))
        defer { empty.tearDown() }
        await empty.scan()
        XCTAssertTrue(empty.library.shelves.isEmpty)
        let host = await render(TheaterRootView(library: empty.library).environmentObject(rcloneManager))
        XCTAssertTrue(host.didRender)
        host.tearDown()
    }

    func testHeroWelcomeAndAddFolderSheet() async throws {
        await rig.scan()
        let entry = try self.entry(titled: "Fight Club")
        var taps = 0
        let hero = await render(TheaterHeroView(entry: entry) { taps += 1 }.environmentObject(rig.library))
        XCTAssertTrue(hero.didRender)
        hero.tearDown()

        var key = ""
        let welcome = await render(TheaterWelcomeView(apiKey: Binding(get: { key }, set: { key = $0 }),
                                                     onSave: {}, onSkip: {}))
        XCTAssertTrue(welcome.didRender)
        welcome.tearDown()

        rcloneManager.remotes = [Self.remote("nas", type: "sftp"), Self.remote("cloud", type: "s3")]
        let sheet = await render(TheaterAddSourceSheet { _, _ in }.environmentObject(rcloneManager))
        XCTAssertTrue(sheet.didRender)
        sheet.tearDown()

        let none = await render(TheaterAddSourceSheet { _, _ in }.environmentObject(RcloneManager()))
        XCTAssertTrue(none.didRender)
        none.tearDown()
    }

    private static func remote(_ name: String, type: String) -> Remote {
        var r = try! JSONDecoder().decode(Remote.self, from: Data("{\"type\":\"\(type)\"}".utf8))
        r.name = name
        return r
    }

    // MARK: Detail

    func testDetailForAResolvedMovie() async throws {
        await rig.scan()
        let movie = try entry(titled: "Fight Club")
        let host = await render(detail(movie), passes: 30)
        XCTAssertGreaterThan(host.hostedViewCount, 10)
        XCTAssertGreaterThan(rig.transport.requestCount(containing: "/movie/550"), 0, "the detail payload loaded")
        host.tearDown()
    }

    func testDetailForAMovieWithSavedProgressAndOfflineState() async throws {
        await rig.scan()
        let movie = try entry(titled: "Seven")
        rig.watchStore.record(id: TheaterWatchStore.movieID(tmdbID: movie.tmdbID, remote: movie.remote, path: movie.path),
                              position: 1_800, duration: 7_000)
        let host = await render(detail(movie), passes: 30)
        XCTAssertTrue(host.didRender)
        host.tearDown()
    }

    func testDetailForAnUnresolvedMovieShowsFileFacts() async throws {
        await rig.scan()
        var obscure = try entry(titled: "Obscure Home Video")
        obscure.duration = 5_400
        obscure.width = 1280
        obscure.height = 720
        let host = await render(detail(obscure), passes: 30)
        XCTAssertTrue(host.didRender)
        host.tearDown()
        XCTAssertEqual(rig.transport.requestCount(containing: "/movie/0"), 0, "no TMDB id, no detail fetch")
    }

    func testDetailForAShowLoadsSeasonsAndEpisodes() async throws {
        await rig.scan()
        let show = try entry(titled: "Breaking Bad")
        let host = await render(detail(show), passes: 40)
        XCTAssertGreaterThan(host.hostedViewCount, 10)
        XCTAssertGreaterThan(rig.transport.requestCount(containing: "/tv/1396"), 0)
        XCTAssertGreaterThan(rig.transport.requestCount(containing: "/season/1"), 0,
                             "the first season opens expanded and loads its episode list")
        host.tearDown()
    }

    func testDetailForAnUnresolvedShowFallsBackToScannedEpisodes() async throws {
        await rig.scan()
        var show = try entry(titled: "Breaking Bad")
        show.tmdbID = nil
        show.posterPath = nil
        show.backdropPath = nil
        show.episodeFiles.append(TheaterEpisodeFile(season: 0, episode: 1, remote: "media",
                                                    fullPath: "Library/Breaking Bad/Specials/S00E01.mkv", fileSize: 1))
        show.episodeFiles.append(TheaterEpisodeFile(season: nil, episode: nil, remote: "media",
                                                    fullPath: "Library/Breaking Bad/extra.mkv", fileSize: nil))
        let host = await render(detail(show), passes: 30)
        XCTAssertTrue(host.didRender)
        host.tearDown()
    }

    func testDetailWhenTMDBIsUnreachableStillRenders() async throws {
        await rig.scan()
        let movie = try entry(titled: "Fight Club")
        let offline = TheaterTestRig(listing: rig.listing, standardRoutes: false)
        defer { offline.tearDown() }
        let host = await render(TheaterDetailView(entry: movie) { _, _, _ in }.environmentObject(offline.library), passes: 30)
        XCTAssertTrue(host.didRender)
        host.tearDown()
    }

    // MARK: Fix match

    func testFixMatchSheetForMoviesAndShows() async throws {
        await rig.scan()
        let movie = try entry(titled: "Fight Club")
        var picked: [Int] = []
        var host = await render(TheaterFixMatchSheet(entry: movie) { id, _ in picked.append(id) }
            .environmentObject(rig.library), passes: 30)
        XCTAssertTrue(host.didRender)
        host.tearDown()

        let show = try entry(titled: "Breaking Bad")
        host = await render(TheaterFixMatchSheet(entry: show) { id, _ in picked.append(id) }
            .environmentObject(rig.library), passes: 30)
        XCTAssertTrue(host.didRender)
        host.tearDown()
        XCTAssertTrue(picked.isEmpty, "rendering never picks a match")
    }

    // MARK: Playback request

    func testPlaybackRequestKeepsItsQueueAndStart() throws {
        let item = TheaterPlayItem(id: "a", remote: "r", fullPath: "p.mkv", title: "A")
        let request = TheaterPlaybackRequest(queue: [item], startIndex: 0)
        XCTAssertNil(request.startAt)
        let resumed = TheaterPlaybackRequest(queue: [item], startIndex: 0, startAt: 42)
        XCTAssertEqual(resumed.startAt, 42)
        XCTAssertNotEqual(request.id, resumed.id)
    }
}

private extension Hosted {
    /// Count of views/elements the hosting tree built — a coarse "this rendered a lot" signal.
    var hostedViewCount: Int {
        #if os(macOS)
        func count(_ v: NSView) -> Int { 1 + v.subviews.reduce(0) { $0 + count($1) } }
        return count(hostingView)
        #else
        func count(_ v: UIView) -> Int { 1 + v.subviews.reduce(0) { $0 + count($1) } }
        return count(controller.view)
        #endif
    }
}
