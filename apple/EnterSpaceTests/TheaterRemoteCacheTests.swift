//
//  TheaterRemoteCacheTests.swift
//  EnterSpaceTests
//
//  Theater's `.enterspace/theater/` facade: artwork thumb naming, manifest
//  round trip and the pull path against a fake remote. (Nothing here writes
//  the shared thumbnail mirror — only seedArtwork does, and it is left to the
//  device suites.)
//

import XCTest
import CryptoKit
@testable import EnterSpace

final class TheaterRemoteCacheTests: XCTestCase {

    private var dir: URL!
    override func setUp() { dir = MediaFixtures.tempDir("theater-rc") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testThumbIDIsStablePathSafeAndSizeSensitive() {
        let poster = TheaterArtworkRef(path: "/abc/poster.jpg", size: .w342)
        let backdrop = TheaterArtworkRef(path: "/abc/poster.jpg", size: .w780)
        XCTAssertEqual(poster.thumbID, TheaterArtworkRef(path: "/abc/poster.jpg", size: .w342).thumbID)
        XCTAssertNotEqual(poster.thumbID, backdrop.thumbID)
        XCTAssertEqual(poster.thumbID.count, 64)
        XCTAssertNil(poster.thumbID.firstIndex(where: { !$0.isHexDigit }), "hex only, so it is a safe file name")
    }

    func testEncodedSourcePathRoundTripsAndRejectsGarbage() {
        let ref = TheaterArtworkRef(path: "/x/y.jpg", size: .w780)
        XCTAssertEqual(TheaterArtworkRef.decode(sourcePath: ref.encodedSourcePath), ref)
        XCTAssertNil(TheaterArtworkRef.decode(sourcePath: "no-separator"))
        XCTAssertNil(TheaterArtworkRef.decode(sourcePath: "p\u{1F}w1"))
        XCTAssertNil(TheaterArtworkRef.decode(sourcePath: "a\u{1F}b\u{1F}c"))
    }

    func testManifestCodableRoundTrip() throws {
        let entry = TheaterEntry(id: "m", kind: .movie, title: "Movie", year: 1999, tmdbID: 603, posterPath: "/p.jpg",
                                 backdropPath: nil, genreIDs: [28], remote: "R", path: "m.mkv", overridePath: nil,
                                 episodeFiles: [], modified: Date(timeIntervalSince1970: 5), fileSize: 9)
        let m = TheaterCacheManifest(schemaVersion: TheaterCacheSchema.version, generation: 77,
                                     publishedAt: Date(timeIntervalSince1970: 10), entries: [entry],
                                     genreNames: [28: "Action"], featuredID: "m")
        let back = try JSONDecoder().decode(TheaterCacheManifest.self, from: JSONEncoder().encode(m))
        XCTAssertEqual(back.entries, [entry])
        XCTAssertEqual(back.genreNames[28], "Action")
        XCTAssertEqual(back.featuredID, "m")
        XCTAssertEqual(TheaterCacheSchema.namespace, "theater")
    }

    private struct NullTMDB: TMDBTransport {
        func data(for request: URLRequest) async throws -> (Data, URLResponse) { throw URLError(.notConnectedToInternet) }
    }

    func testPullMergesPublishedManifestOnceAndIgnoresAbsentSource() async {
        let remote = "fpmtest-\(UUID().uuidString.prefix(8))"
        let transport = FakeIndexTransport()
        let cache = TheaterRemoteCache(
            mirrorKey: SymmetricKey(size: .bits256),
            artworkCache: ArtworkCache(directory: dir.appendingPathComponent("art"), keyProvider: FixedArtworkKeyProvider(key: SymmetricKey(size: .bits256))),
            tmdbTransport: NullTMDB(), transport: transport)

        let none = await cache.pull(sourceKey: "k", remote: remote, sourcePath: "Movies") { _ in (5, 1) }
        XCTAssertEqual(none, 0)

        transport.seed(remote: remote, path: "Movies/.enterspace/theater/manifest.json", data: Data("{}".utf8))
        transport.seed(remote: remote, path: "Movies/.enterspace/theater/manifest.meta",
                       data: Data(#"{"schemaVersion":1,"generation":12}"#.utf8))
        let got = LockedBox<Data?>(nil)
        let merged = await cache.pull(sourceKey: "k", remote: remote, sourcePath: "Movies") { body in
            got.value = body
            return (3, 12)
        }
        XCTAssertEqual(merged, 3)
        XCTAssertEqual(got.value, Data("{}".utf8))
        let again = await cache.pull(sourceKey: "k", remote: remote, sourcePath: "Movies") { _ in XCTFail("same generation"); return (0, 12) }
        XCTAssertEqual(again, 0)

        // A manifest from a newer app is skipped.
        transport.seed(remote: remote, path: "Movies/.enterspace/theater/manifest.meta",
                       data: Data(#"{"schemaVersion":9,"generation":13}"#.utf8))
        let newer = await cache.pull(sourceKey: "k", remote: remote, sourcePath: "Movies") { _ in XCTFail("newer schema"); return (0, 13) }
        XCTAssertEqual(newer, 0)
    }
}

// MARK: - Offline download request mapping (pure; never touches the shared manager)

final class OfflineRequestMappingTests: XCTestCase {

    private func movie(size: Int64? = 500) -> TheaterEntry {
        TheaterEntry(id: "m", kind: .movie, title: "M", year: nil, tmdbID: nil, posterPath: nil, backdropPath: nil,
                     genreIDs: [], remote: "R", path: "Films/m.mkv", overridePath: nil, episodeFiles: [],
                     modified: nil, fileSize: size)
    }

    func testTheaterIDsFollowTheStableIDConvention() {
        let id = MediaIndexStore.stableID(remote: "R", path: "Films/m.mkv")
        XCTAssertEqual(TheaterOfflineMedia.downloadID(remote: "R", path: "Films/m.mkv"), id)
        XCTAssertEqual(TheaterOfflineMedia.movieDownloadID(for: movie()), id)
        let file = TheaterEpisodeFile(season: 1, episode: 1, remote: "R", fullPath: "Films/m.mkv", fileSize: nil)
        XCTAssertEqual(TheaterOfflineMedia.downloadID(for: file), id)
        let item = TheaterPlayItem(id: "x", remote: "R", fullPath: "Films/m.mkv", title: "T", season: nil, episode: nil)
        XCTAssertEqual(TheaterOfflineMedia.downloadID(for: item), id)
    }

    func testMovieRequestOnlyForMoviesWithAFile() throws {
        let req = try XCTUnwrap(TheaterOfflineMedia.movieRequest(for: movie()))
        XCTAssertEqual(req.kind, "movie")
        XCTAssertEqual(req.expectedBytes, 500)
        XCTAssertEqual(req.path, "Films/m.mkv")
        XCTAssertEqual(try XCTUnwrap(TheaterOfflineMedia.movieRequest(for: movie(size: nil))).expectedBytes, 0, "unknown size stays out of the guard sum")
        XCTAssertEqual(try XCTUnwrap(TheaterOfflineMedia.movieRequest(for: movie(size: -5))).expectedBytes, 0)
        var show = movie(); show.kind = .show
        XCTAssertNil(TheaterOfflineMedia.movieRequest(for: show))
        XCTAssertNil(TheaterOfflineMedia.movieDownloadID(for: show))
        var fileless = movie(); fileless.path = nil
        XCTAssertNil(TheaterOfflineMedia.movieRequest(for: fileless))
    }

    func testEpisodeRequest() {
        let file = TheaterEpisodeFile(season: 2, episode: 3, remote: "R", fullPath: "Show/S02E03.mkv", fileSize: 77)
        let req = TheaterOfflineMedia.request(for: file)
        XCTAssertEqual(req.kind, "episode")
        XCTAssertEqual(req.expectedBytes, 77)
        XCTAssertEqual(req.name, "S02E03.mkv")
        XCTAssertEqual(req.id, TheaterOfflineMedia.downloadID(for: file))
    }

    func testPhotosRequestCarriesCaptureDateAndDuration() {
        let item = MediaIndexItem(id: "abc", remote: "R", path: "P/a.mov", kind: .video, size: 1234,
                                  captureDate: Date(timeIntervalSince1970: 1_000), duration: 12.5)
        let req = PhotosOfflineMedia.request(for: item)
        XCTAssertEqual(req.id, "abc")
        XCTAssertEqual(req.kind, "video")
        XCTAssertEqual(req.expectedBytes, 1234)
        XCTAssertEqual(req.captureTS, 1_000)
        XCTAssertEqual(req.duration, 12.5)
        XCTAssertNil(PhotosOfflineMedia.request(for: MediaIndexItem(id: "z", remote: "R", path: "z.jpg", kind: .photo, size: 1)).captureTS)
    }
}
