//
//  TheaterScannerTests.swift
//  EnterSpaceTests
//
//  TheaterScanner over an in-memory fake listing (zero I/O): .nfo-first
//  identification, parser fallback, extras/sample filtering, show
//  grouping, resolve() with override pinning, and the documented
//  confidence-scoring contract.
//

import XCTest
@testable import EnterSpace

// MARK: - Fake listing

private struct FakeListing: TheaterSourceListing {
    var entries: [TheaterListingEntry]
    var files: [String: Data]

    func listRecursive(remote: String, path: String) async throws -> [TheaterListingEntry] {
        entries
    }

    func readFile(remote: String, path: String, maximumSize: Int64) async throws -> Data {
        // Reads arrive remote-root-relative ("<source>/<listed path>");
        // fixtures are keyed by the listed (source-relative) path.
        guard let data = files.first(where: { path == $0.key || path.hasSuffix("/" + $0.key) })?.value
        else { throw URLError(.fileDoesNotExist) }
        return data
    }
}

/// Transport that fails the test if anything touches it.
private struct ExplodingTransport: TMDBTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        XCTFail("Transport must not be hit: \(request.url?.absoluteString ?? "?")")
        throw URLError(.badURL)
    }
}

private final class SearchOnlyTransport: TMDBTransport, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var requestCount = 0
    let movieJSON: String?
    let tvJSON: String?

    init(movieJSON: String? = nil, tvJSON: String? = nil) {
        self.movieJSON = movieJSON
        self.tvJSON = tvJSON
    }

    /// Sync helper — NSLock is async-unavailable in Swift 6 mode.
    private func bumpRequestCount() {
        lock.lock(); defer { lock.unlock() }
        requestCount += 1
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        bumpRequestCount()
        let path = request.url?.path ?? ""
        let body: String
        if path.contains("/search/movie"), let movieJSON {
            body = movieJSON
        } else if path.contains("/search/tv"), let tvJSON {
            body = tvJSON
        } else {
            body = #"{"page":1,"results":[],"total_pages":1,"total_results":0}"#
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                       httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

// MARK: - Tests

final class TheaterScannerTests: XCTestCase {

    private func makeClient(_ transport: TMDBTransport) -> TMDBClient {
        TMDBClient(transport: transport,
                   gate: TMDBRequestGate(maxConcurrent: 4, minSpacing: .zero),
                   apiKeyProvider: { "test-key" })
    }

    // MARK: Scan — movies

    func testMovieScanNFOFirstThenParser() async throws {
        let inceptionNFO = """
        <movie>
            <title>Inception</title>
            <year>2010</year>
            <uniqueid type="tmdb" default="true">27205</uniqueid>
        </movie>
        """
        let listing = FakeListing(
            entries: [
                TheaterListingEntry(path: "Inception (2010)", isDirectory: true),
                TheaterListingEntry(path: "Inception (2010)/Inception (2010).mkv", size: 4_000_000_000),
                TheaterListingEntry(path: "Inception (2010)/Inception (2010).nfo", size: 900),
                TheaterListingEntry(path: "Avatar.2009.1080p.BluRay.x264-GRP.mkv", size: 3_000_000_000),
            ],
            files: ["Inception (2010)/Inception (2010).nfo": Data(inceptionNFO.utf8)]
        )

        let result = try await TheaterScanner(listing: listing).scan(remote: "media", path: "Movies")
        XCTAssertEqual(result.items.count, 2)

        let inception = try XCTUnwrap(result.items.first { $0.path.contains("Inception") })
        XCTAssertEqual(inception.kind, .movie)
        // .nfo id is authoritative — pre-resolved at full confidence.
        XCTAssertEqual(inception.match.tmdbID, 27205)
        XCTAssertEqual(inception.match.confidence, 1.0)
        XCTAssertFalse(inception.match.needsResolution)
        XCTAssertEqual(inception.nfo?.title, "Inception")

        let avatar = try XCTUnwrap(result.items.first { $0.path.contains("Avatar") })
        XCTAssertEqual(avatar.match.candidate.title, "Avatar")
        XCTAssertEqual(avatar.match.candidate.year, 2009)
        XCTAssertTrue(avatar.match.needsResolution)
        XCTAssertEqual(result.unresolved.map(\.path), [avatar.path])
    }

    func testMovieNFOInDirectoryAppliesToGenericFilename() async throws {
        let nfo = """
        <movie><title>Alien</title><year>1979</year>
        <uniqueid type="tmdb" default="true">348</uniqueid></movie>
        """
        let listing = FakeListing(
            entries: [
                TheaterListingEntry(path: "Alien (1979)/movie.mkv", size: 1),
                TheaterListingEntry(path: "Alien (1979)/movie.nfo", size: 1),
            ],
            files: ["Alien (1979)/movie.nfo": Data(nfo.utf8)]
        )
        let result = try await TheaterScanner(listing: listing).scan(remote: "media", path: "Movies")
        let item = try XCTUnwrap(result.items.first)
        XCTAssertEqual(item.match.candidate.title, "Alien")
        XCTAssertEqual(item.match.candidate.year, 1979)
        XCTAssertEqual(item.match.tmdbID, 348)
    }

    func testExtrasAndSamplesAreSkipped() async throws {
        let listing = FakeListing(
            entries: [
                TheaterListingEntry(path: "Up (2009)/Up (2009).mkv", size: 1),
                TheaterListingEntry(path: "Up (2009)/sample.mkv", size: 1),
                TheaterListingEntry(path: "Up (2009)/Up (2009)-trailer.mkv", size: 1),
                TheaterListingEntry(path: "Up (2009)/Extras/making-of.mkv", size: 1),
                TheaterListingEntry(path: "Up (2009)/poster.jpg", size: 1),   // not video
            ],
            files: [:]
        )
        let result = try await TheaterScanner(listing: listing).scan(remote: "media", path: "Movies")
        XCTAssertEqual(result.items.map(\.path), ["Up (2009)/Up (2009).mkv"])
    }

    // MARK: Scan — TV

    func testTVScanWithShowNFOAndEpisodeNFO() async throws {
        let tvshowNFO = """
        <tvshow>
            <title>Breaking Bad</title>
            <premiered>2008-01-20</premiered>
            <uniqueid type="tmdb" default="true">1396</uniqueid>
        </tvshow>
        """
        let episodeNFO = """
        <episodedetails>
            <title>Gray Matter</title>
            <season>1</season>
            <episode>5</episode>
        </episodedetails>
        """
        let listing = FakeListing(
            entries: [
                TheaterListingEntry(path: "Breaking Bad/tvshow.nfo", size: 1),
                TheaterListingEntry(path: "Breaking Bad/Season 01/Breaking Bad - S01E04 - Cancer Man.mkv", size: 1),
                TheaterListingEntry(path: "Breaking Bad/Season 01/Breaking Bad - S01E05 - Gray Matter.mkv", size: 1),
                TheaterListingEntry(path: "Breaking Bad/Season 01/Breaking Bad - S01E05 - Gray Matter.nfo", size: 1),
            ],
            files: [
                "Breaking Bad/tvshow.nfo": Data(tvshowNFO.utf8),
                "Breaking Bad/Season 01/Breaking Bad - S01E05 - Gray Matter.nfo": Data(episodeNFO.utf8),
            ]
        )

        let result = try await TheaterScanner(listing: listing).scan(remote: "media", path: "TV")
        XCTAssertEqual(result.items.count, 2)

        // Every episode inherits the show's tmdb id from tvshow.nfo.
        for item in result.items {
            XCTAssertEqual(item.kind, .episode)
            XCTAssertEqual(item.match.tmdbID, 1396, item.path)
            XCTAssertEqual(item.match.confidence, 1.0, item.path)
            XCTAssertEqual(item.match.candidate.title, "Breaking Bad", item.path)
            XCTAssertEqual(item.match.candidate.year, 2008, item.path)
        }

        // Episode .nfo refines season/episode/name.
        let e5 = try XCTUnwrap(result.items.first { $0.path.contains("E05") })
        XCTAssertEqual(e5.match.candidate.season, 1)
        XCTAssertEqual(e5.match.candidate.episodes, [5])
        XCTAssertEqual(e5.match.candidate.episodeTitle, "Gray Matter")

        // One show bucket, keyed to the tvshow.nfo directory.
        XCTAssertEqual(result.shows.count, 1)
        let show = try XCTUnwrap(result.shows.first)
        XCTAssertEqual(show.title, "Breaking Bad")
        XCTAssertEqual(show.tmdbID, 1396)
        XCTAssertEqual(show.year, 2008)
        XCTAssertEqual(show.episodeIDs.count, 2)
    }

    func testFlatEpisodesGroupByTitle() async throws {
        let listing = FakeListing(
            entries: [
                TheaterListingEntry(path: "Firefly - 1x04 - Shindig.mkv", size: 1),
                TheaterListingEntry(path: "Firefly - 1x05 - Safe.mkv", size: 1),
                TheaterListingEntry(path: "Other Show - S01E01.mkv", size: 1),
            ],
            files: [:]
        )
        let result = try await TheaterScanner(listing: listing).scan(remote: "media", path: "TV")
        XCTAssertEqual(result.items.count, 3)
        XCTAssertEqual(result.shows.count, 2)
        let firefly = try XCTUnwrap(result.shows.first { $0.title == "Firefly" })
        XCTAssertEqual(firefly.episodeIDs.count, 2)
        XCTAssertNil(firefly.tmdbID)
        // All flat episodes still need TMDB resolution.
        XCTAssertEqual(result.unresolved.count, 3)
    }

    // MARK: Resolve

    private let carrieSearch = """
    {
      "page": 1,
      "results": [
        {
          "id": 7340,
          "title": "Carrie",
          "release_date": "1976-11-03",
          "popularity": 25.0,
          "poster_path": "/1976.jpg",
          "vote_average": 7.3
        },
        {
          "id": 133805,
          "title": "Carrie",
          "release_date": "2013-10-17",
          "popularity": 40.0,
          "poster_path": "/2013.jpg",
          "vote_average": 6.0
        }
      ],
      "total_pages": 1,
      "total_results": 2
    }
    """

    private func movieItem(title: String, year: Int?, path: String = "Movies/x.mkv") -> TheaterItem {
        let candidate = MediaNameParser.Candidate(kind: .movie, title: title, year: year)
        return TheaterItem(remote: "media", path: path, size: 1, kind: .movie,
                           match: TheaterMatch(candidate: candidate))
    }

    /// Exact-year match must beat higher popularity AND identical title —
    /// the documented "exact-year > fuzzy title distance" contract.
    func testResolvePrefersExactYearOverPopularity() async throws {
        let scanner = TheaterScanner(listing: FakeListing(entries: [], files: [:]))
        let client = makeClient(SearchOnlyTransport(movieJSON: carrieSearch))

        let match1976 = try await scanner.resolve(item: movieItem(title: "Carrie", year: 1976), using: client)
        XCTAssertEqual(match1976.tmdbID, 7340)
        XCTAssertEqual(match1976.confidence, 1.0, accuracy: 0.0001)

        let match2013 = try await scanner.resolve(item: movieItem(title: "Carrie", year: 2013), using: client)
        XCTAssertEqual(match2013.tmdbID, 133805)

        // Unknown year → both score the same neutral year, popularity breaks
        // the tie toward the 2013 remake.
        let matchNoYear = try await scanner.resolve(item: movieItem(title: "Carrie", year: nil), using: client)
        XCTAssertEqual(matchNoYear.tmdbID, 133805)
        XCTAssertEqual(matchNoYear.userOverride, false)
    }

    func testResolveFuzzyTitleAndDiacritics() async throws {
        let leonSearch = """
        {
          "page": 1,
          "results": [
            {
              "id": 101,
              "title": "Léon: The Professional",
              "release_date": "1994-09-14",
              "popularity": 30.0
            }
          ],
          "total_pages": 1,
          "total_results": 1
        }
        """
        let scanner = TheaterScanner(listing: FakeListing(entries: [], files: [:]))
        let client = makeClient(SearchOnlyTransport(movieJSON: leonSearch))

        let match = try await scanner.resolve(
            item: movieItem(title: "Leon The Professional", year: 1994), using: client)
        XCTAssertEqual(match.tmdbID, 101)
        XCTAssertGreaterThanOrEqual(match.confidence, 0.9)
    }

    func testResolveRejectsGarbageTitleMatches() async throws {
        let unrelated = """
        {
          "page": 1,
          "results": [
            { "id": 999, "title": "Completely Different Film", "release_date": "2001-01-01", "popularity": 90.0 }
          ],
          "total_pages": 1,
          "total_results": 1
        }
        """
        let scanner = TheaterScanner(listing: FakeListing(entries: [], files: [:]))
        let client = makeClient(SearchOnlyTransport(movieJSON: unrelated))

        let match = try await scanner.resolve(item: movieItem(title: "Zzyzx", year: 2001), using: client)
        XCTAssertNil(match.tmdbID, "Below-threshold title similarity must stay unresolved")
    }

    func testResolveHonorsPinnedOverrideWithoutNetwork() async throws {
        let scanner = TheaterScanner(listing: FakeListing(entries: [], files: [:]))
        let overrides = InMemoryMatchOverrideStore()
        overrides.setPinnedOverride(TheaterMatchOverride(tmdbID: 42, kind: .movie),
                                    remote: "media", path: "Movies/x.mkv")

        // ExplodingTransport fails the test on ANY request.
        let client = makeClient(ExplodingTransport())
        let match = try await scanner.resolve(item: movieItem(title: "Whatever", year: nil),
                                              using: client, overrides: overrides)
        XCTAssertEqual(match.tmdbID, 42)
        XCTAssertEqual(match.confidence, 1.0)
        XCTAssertTrue(match.userOverride)
    }

    func testResolveShortCircuitsAlreadyResolved() async throws {
        let scanner = TheaterScanner(listing: FakeListing(entries: [], files: [:]))
        var item = movieItem(title: "Inception", year: 2010)
        item.match.tmdbID = 27205
        item.match.confidence = 1.0

        let match = try await scanner.resolve(item: item, using: makeClient(ExplodingTransport()))
        XCTAssertEqual(match.tmdbID, 27205)
    }

    func testResolveEpisodeSearchesTV() async throws {
        let tvSearch = """
        {
          "page": 1,
          "results": [
            { "id": 1396, "name": "Breaking Bad", "first_air_date": "2008-01-20", "popularity": 245.8 }
          ],
          "total_pages": 1,
          "total_results": 1
        }
        """
        let scanner = TheaterScanner(listing: FakeListing(entries: [], files: [:]))
        let transport = SearchOnlyTransport(tvJSON: tvSearch)
        let client = makeClient(transport)

        let candidate = MediaNameParser.Candidate(kind: .episode, title: "Breaking Bad",
                                                  year: 2008, season: 1, episodes: [4])
        let item = TheaterItem(remote: "media", path: "TV/bb.mkv", size: 1, kind: .episode,
                               match: TheaterMatch(candidate: candidate))
        let match = try await scanner.resolve(item: item, using: client)
        XCTAssertEqual(match.tmdbID, 1396)
        XCTAssertEqual(transport.requestCount, 1)
    }

    // MARK: Scoring unit contract

    func testMatchScoreOrdering() {
        // Exact year, slightly-worse title beats wrong year, perfect title.
        let exactYear = TheaterScanner.matchScore(candidateTitle: "Carrie", candidateYear: 1976,
                                                  resultTitle: "Carrie!", resultYear: 1976, popularity: 1)
        let wrongYear = TheaterScanner.matchScore(candidateTitle: "Carrie", candidateYear: 1976,
                                                  resultTitle: "Carrie", resultYear: 2013, popularity: 99)
        XCTAssertGreaterThan(exactYear, wrongYear)

        // Off-by-one year ranks between exact and wrong.
        let offByOne = TheaterScanner.matchScore(candidateTitle: "Carrie", candidateYear: 1976,
                                                 resultTitle: "Carrie", resultYear: 1977, popularity: 1)
        XCTAssertGreaterThan(exactYear, offByOne)
        XCTAssertGreaterThan(offByOne, wrongYear)

        // Popularity only breaks full ties.
        let popular = TheaterScanner.matchScore(candidateTitle: "A", candidateYear: nil,
                                                resultTitle: "A", resultYear: 2000, popularity: 10)
        let obscure = TheaterScanner.matchScore(candidateTitle: "A", candidateYear: nil,
                                                resultTitle: "A", resultYear: 1990, popularity: 1)
        XCTAssertGreaterThan(popular, obscure)
    }

    func testTitleSimilarity() {
        XCTAssertEqual(TheaterScanner.titleSimilarity("The Matrix", "The Matrix"), 1.0)
        XCTAssertEqual(TheaterScanner.titleSimilarity("the matrix", "The MATRIX"), 1.0)
        XCTAssertEqual(TheaterScanner.titleSimilarity("Léon: The Professional",
                                                      "Leon The Professional"), 1.0)
        XCTAssertGreaterThan(TheaterScanner.titleSimilarity("The Matrix", "Matrix"), 0.5)
        XCTAssertLessThan(TheaterScanner.titleSimilarity("Zzyzx", "Completely Different Film"), 0.35)
        XCTAssertEqual(TheaterScanner.titleSimilarity("", ""), 1.0)
        XCTAssertEqual(TheaterScanner.titleSimilarity("Something", ""), 0.0)
    }
}
