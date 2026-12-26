//
//  TVTheaterContinueWatchingTests.swift
//  EnterSpaceTVTests
//
//  Continue Watching for TV shows: it follows the episode watched last,
//  moves on once that one is done, and plays from that spot. Same throwaway
//  stores as the scan tests; no network and no TMDB.
//

import XCTest
import SwiftUI
@testable import EnterSpaceTV

private final class ContinueKVS: LocalOnlyKVS {}

/// Folders by "remote/path". A folder listed in `failures` throws instead.
private nonisolated final class ShowFolders: TheaterSourceListing, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: [String]] = [:]
    private var failures: [String: String] = [:]

    func set(_ folder: String, _ names: [String]) {
        lock.lock(); defer { lock.unlock() }
        files[folder] = names
        failures[folder] = nil
    }

    func fail(_ folder: String, _ message: String) {
        lock.lock(); defer { lock.unlock() }
        failures[folder] = message
    }

    private func contents(_ folder: String) throws -> [String] {
        lock.lock(); defer { lock.unlock() }
        if let message = failures[folder] {
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
        return files[folder] ?? []
    }

    func listRecursive(remote: String, path: String) async throws -> [TheaterListingEntry] {
        try contents("\(remote)/\(path)").map { TheaterListingEntry(path: $0, size: 1_000) }
    }

    func readFile(remote: String, path: String, maximumSize: Int64) async throws -> Data { Data() }
}

private nonisolated struct Offline: TMDBTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        throw URLError(.notConnectedToInternet)
    }
}

@MainActor
final class TVTheaterContinueWatchingTests: XCTestCase {

    private var dir: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private let keychain = KeychainManager.TestKeychainStore()
    private let kvs = ContinueKVS.make()
    private let folders = ShowFolders()
    private let remote = "tvcontinue-\(UUID().uuidString.prefix(8))"
    private let shows = "Shows"

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tv-continue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("server"), withIntermediateDirectories: true)
        suiteName = "tv-continue-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        RcloneWorkingConfig.testDirectory = dir
        Rclone.testConfigPath = dir.appendingPathComponent("server/rclone.conf")
        KeychainManager.testStore = keychain
        ICloudKVSGate.testStoreOverride = kvs
        SharedData.testStoresOverride = (defaults, kvs)
        TheaterBlobStore.testDirectory = dir.appendingPathComponent("blobs", isDirectory: true)
        TheaterDefaults.testGroup = defaults
        Rclone.resetSharedInstanceForTesting()
    }

    override func tearDown() async throws {
        Rclone.resetSharedInstanceForTesting()
        TheaterDefaults.testGroup = nil
        TheaterBlobStore.testDirectory = nil
        SharedData.testStoresOverride = nil
        ICloudKVSGate.testStoreOverride = nil
        KeychainManager.testStore = nil
        Rclone.testConfigPath = nil
        RcloneWorkingConfig.testDirectory = nil
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeLibrary() -> TheaterLibrary {
        TheaterLibrary(listing: folders,
                       transport: Offline(),
                       overrides: AppGroupMatchOverrideStore(defaults: defaults),
                       artworkCache: ArtworkCache(directory: dir.appendingPathComponent("art")),
                       defaults: defaults,
                       watchStore: TheaterWatchStore(defaults: defaults),
                       remoteCacheDisabled: true)
    }

    private func scan(_ library: TheaterLibrary) async {
        library.scanAll()
        await library.awaitScan()
        await library.awaitPersistedLibrary()
    }


    /// A show with two seasons of two episodes and a special, plus a movie.
    private func library() async -> TheaterLibrary {
        folders.set("\(remote)/\(shows)", [
            "Harbor/Season 01/Harbor S01E01.mkv",
            "Harbor/Season 01/Harbor S01E02.mkv",
            "Harbor/Season 03/Harbor S03E01.mkv",
            "Harbor/Season 03/Harbor S03E02.mkv",
            "Harbor/Specials/Harbor S00E01.mkv",
            "Alpha (1999).mkv",
        ])
        let library = makeLibrary()
        library.addSource(remote: remote, path: shows)
        await scan(library)
        return library
    }

    private func show(_ library: TheaterLibrary) throws -> TheaterEntry {
        try XCTUnwrap(library.shelves.flatMap(\.entries).first { $0.kind == .show })
    }

    private func watch(_ item: TheaterPlayItem, _ position: Double, in library: TheaterLibrary) async {
        library.watchStore.record(ids: item.watchIDs, position: position, duration: 1_000)
        // Records are ordered by time.
        try? await Task.sleep(nanoseconds: 20_000_000)
    }

    private func codes(_ queue: [TheaterPlayItem]) -> [String] { queue.compactMap(\.episodeCode) }

    private func continuing(_ library: TheaterLibrary) throws -> (code: String?, at: Double?) {
        let show = try show(library)
        XCTAssertTrue(library.inProgress.contains { $0.id == show.id }, "the show is on the shelf")
        let next = try XCTUnwrap(library.continuation(for: show))
        return (next.queue[next.startIndex].episodeCode, next.startAt)
    }

    func testStartingAtALaterSeasonContinuesFromThere() async throws {
        let library = await library()
        let queue = theaterEpisodeQueue(for: try show(library))
        XCTAssertEqual(codes(queue), ["S01E01", "S01E02", "S03E01", "S03E02", "S00E01"])

        await watch(queue[2], 400, in: library)
        var point = try continuing(library)
        XCTAssertEqual(point.code, "S03E01")
        XCTAssertEqual(point.at, 400)

        await watch(queue[2], 990, in: library)
        point = try continuing(library)
        XCTAssertEqual(point.code, "S03E02", "the next one, not the first unwatched")
        XCTAssertNil(point.at)
        XCTAssertEqual(library.resumeIndex(in: queue), 3)
    }

    func testAnEpisodePlayedToTheEndKeepsTheShowOnTheShelf() async throws {
        let library = await library()
        let queue = theaterEpisodeQueue(for: try show(library))
        library.watchStore.markFinished(ids: queue[0].watchIDs)
        XCTAssertEqual(try continuing(library).code, "S01E02")
    }

    func testAnEarlierHalfWatchedEpisodeDoesNotPullTheShowBack() async throws {
        let library = await library()
        let queue = theaterEpisodeQueue(for: try show(library))
        await watch(queue[0], 300, in: library)
        await watch(queue[2], 990, in: library)
        XCTAssertEqual(try continuing(library).code, "S03E02")
    }

    func testRewatchingAWatchedEpisodeContinuesThere() async throws {
        let library = await library()
        let queue = theaterEpisodeQueue(for: try show(library))
        await watch(queue[0], 990, in: library)
        await watch(queue[2], 990, in: library)

        // Just opened again: still marked watched, but it is where we are.
        await watch(queue[0], 30, in: library)
        XCTAssertEqual(try continuing(library).code, "S01E01")

        await watch(queue[0], 500, in: library)
        let point = try continuing(library)
        XCTAssertEqual(point.code, "S01E01")
        XCTAssertEqual(point.at, 500)
    }

    func testAFewSecondsOfAWatchedEpisodeDoNotMoveThePlace() async throws {
        let library = await library()
        let queue = theaterEpisodeQueue(for: try show(library))
        await watch(queue[0], 990, in: library)
        await watch(queue[2], 400, in: library)
        await watch(queue[0], 3, in: library)
        XCTAssertEqual(try continuing(library).code, "S03E01")
    }

    func testWatchingASpecialDoesNotLoseThePlace() async throws {
        let library = await library()
        let queue = theaterEpisodeQueue(for: try show(library))
        await watch(queue[0], 990, in: library)
        await watch(queue[4], 400, in: library)
        XCTAssertEqual(try continuing(library).code, "S00E01", "partway through the special")
        await watch(queue[4], 990, in: library)
        XCTAssertEqual(try continuing(library).code, "S01E02")
    }

    func testFinishingTheLastEpisodeTakesTheShowOffTheShelf() async throws {
        let library = await library()
        let queue = theaterEpisodeQueue(for: try show(library))
        await watch(queue[3], 990, in: library)
        XCTAssertNil(library.continuation(for: try show(library)), "specials do not follow on")
        XCTAssertTrue(library.inProgress.isEmpty)
    }

    func testTheShelfOrdersShowsAndMoviesByWhenTheyWereWatched() async throws {
        let library = await library()
        let queue = theaterEpisodeQueue(for: try show(library))
        let movie = try XCTUnwrap(library.shelves.flatMap(\.entries).first { $0.kind == .movie })
        let item = try XCTUnwrap(TheaterPlayItem.movie(from: movie))

        await watch(queue[0], 990, in: library)
        await watch(item, 200, in: library)
        XCTAssertEqual(library.inProgress.map(\.kind), [.movie, .show])

        await watch(queue[1], 200, in: library)
        XCTAssertEqual(library.inProgress.map(\.kind), [.show, .movie])
    }

    func testPressingTheCardPlaysFromTheSpot() async throws {
        let library = await library()
        let queue = theaterEpisodeQueue(for: try show(library))
        await watch(queue[2], 400, in: library)

        let session = try XCTUnwrap(TVContinueWatchingCard.session(for: try show(library), in: library))
        XCTAssertEqual(session.startIndex, 2)
        XCTAssertEqual(session.startAt, 400)
        XCTAssertEqual(codes(session.queue), codes(queue))
    }
}
