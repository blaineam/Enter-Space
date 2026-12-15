//
//  TheaterTMDBClientTests.swift
//  EnterSpaceTests
//
//  TMDBClient tests over canned JSON fixtures — the network is never
//  touched. Covers request building (v3 key vs v4 token), decoding of
//  real-shaped search/details/season payloads, image URL tiers, error
//  mapping, and the rate gate's concurrency + spacing contract.
//

import XCTest
@testable import EnterSpace

// MARK: - Canned transport

/// Returns fixtures keyed by URL-path substring; records every request.
private final class CannedTMDBTransport: TMDBTransport, @unchecked Sendable {
    struct Recorded {
        let request: URLRequest
        let start: TimeInterval
    }

    private let lock = NSLock()
    private var routes: [(pathContains: String, data: Data, status: Int)] = []
    private(set) var recorded: [Recorded] = []
    private var activeCount = 0
    private(set) var maxObservedConcurrency = 0
    var perRequestDelay: TimeInterval = 0

    func route(pathContains: String, json: String, status: Int = 200) {
        lock.lock(); defer { lock.unlock() }
        routes.append((pathContains, Data(json.utf8), status))
    }

    /// Synchronous helpers keep NSLock use out of the async context
    /// (async-unavailable in Swift 6 mode).
    private func noteStart(_ request: URLRequest) {
        lock.lock(); defer { lock.unlock() }
        recorded.append(Recorded(request: request, start: ProcessInfo.processInfo.systemUptime))
        activeCount += 1
        maxObservedConcurrency = max(maxObservedConcurrency, activeCount)
    }

    private func noteEnd(_ request: URLRequest) -> (data: Data, status: Int)? {
        lock.lock(); defer { lock.unlock() }
        activeCount -= 1
        guard let match = routes.first(where: { request.url?.path.contains($0.pathContains) ?? false }) else {
            return nil
        }
        return (match.data, match.status)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        noteStart(request)

        if perRequestDelay > 0 {
            try? await Task.sleep(nanoseconds: UInt64(perRequestDelay * 1_000_000_000))
        }

        guard let match = noteEnd(request) else {
            throw URLError(.unsupportedURL)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: match.status,
                                       httpVersion: nil, headerFields: nil)!
        return (match.data, response)
    }
}

// MARK: - Fixtures (real-shaped TMDB v3 payloads)

private enum TMDBFixtures {
    static let movieSearch = """
    {
      "page": 1,
      "results": [
        {
          "adult": false,
          "backdrop_path": "/hZkgoQYus5vegHoetLkCJzb17zJ.jpg",
          "genre_ids": [18, 53, 35],
          "id": 550,
          "original_language": "en",
          "original_title": "Fight Club",
          "overview": "A ticking-time-bomb insomniac and a slippery soap salesman channel primal male aggression.",
          "popularity": 61.416,
          "poster_path": "/pB8BM7pdSp6B6Ih7QZ4DrQ3PmJK.jpg",
          "release_date": "1999-10-15",
          "title": "Fight Club",
          "video": false,
          "vote_average": 8.433,
          "vote_count": 26280
        },
        {
          "adult": false,
          "backdrop_path": null,
          "genre_ids": [99],
          "id": 14476,
          "original_title": "Fight Club Members Only",
          "overview": "Two brothers run an illegal fight club.",
          "popularity": 3.1,
          "poster_path": null,
          "release_date": "2006-02-17",
          "title": "Fight Club Members Only",
          "vote_average": 4.2,
          "vote_count": 12
        }
      ],
      "total_pages": 1,
      "total_results": 2
    }
    """

    static let tvSearch = """
    {
      "page": 1,
      "results": [
        {
          "adult": false,
          "backdrop_path": "/tsRy63Mu5cu8etL1X7ZLyf7UP1M.jpg",
          "genre_ids": [18, 80],
          "id": 1396,
          "origin_country": ["US"],
          "original_language": "en",
          "original_name": "Breaking Bad",
          "overview": "A high school chemistry teacher diagnosed with inoperable lung cancer.",
          "popularity": 245.802,
          "poster_path": "/ggFHVNu6YYI5L9pCfOacjizRGt.jpg",
          "first_air_date": "2008-01-20",
          "name": "Breaking Bad",
          "vote_average": 8.9,
          "vote_count": 12310
        }
      ],
      "total_pages": 1,
      "total_results": 1
    }
    """

    static let movieDetails = """
    {
      "adult": false,
      "backdrop_path": "/hZkgoQYus5vegHoetLkCJzb17zJ.jpg",
      "budget": 63000000,
      "genres": [
        { "id": 18, "name": "Drama" },
        { "id": 53, "name": "Thriller" }
      ],
      "id": 550,
      "imdb_id": "tt0137523",
      "original_title": "Fight Club",
      "overview": "A ticking-time-bomb insomniac.",
      "popularity": 61.416,
      "poster_path": "/pB8BM7pdSp6B6Ih7QZ4DrQ3PmJK.jpg",
      "release_date": "1999-10-15",
      "runtime": 139,
      "tagline": "Mischief. Mayhem. Soap.",
      "title": "Fight Club",
      "vote_average": 8.433,
      "credits": {
        "cast": [
          {
            "adult": false,
            "cast_id": 4,
            "character": "The Narrator",
            "credit_id": "52fe4250c3a36847f80149f3",
            "id": 819,
            "known_for_department": "Acting",
            "name": "Edward Norton",
            "order": 0,
            "popularity": 26.99,
            "profile_path": "/8nytsqL59SFJTVYVrN72k6qkGgJ.jpg"
          },
          {
            "character": "Tyler Durden",
            "id": 287,
            "name": "Brad Pitt",
            "order": 1,
            "profile_path": "/cckcYc2v0yh1tc9QjRelptcOBko.jpg"
          }
        ],
        "crew": [
          {
            "department": "Directing",
            "id": 7467,
            "job": "Director",
            "name": "David Fincher",
            "profile_path": "/tpEczFclQZeKAiCeKZZ0adRvtfz.jpg"
          }
        ]
      }
    }
    """

    static let tvDetails = """
    {
      "backdrop_path": "/tsRy63Mu5cu8etL1X7ZLyf7UP1M.jpg",
      "first_air_date": "2008-01-20",
      "genres": [{ "id": 18, "name": "Drama" }],
      "id": 1396,
      "last_air_date": "2013-09-29",
      "name": "Breaking Bad",
      "number_of_episodes": 62,
      "number_of_seasons": 5,
      "original_name": "Breaking Bad",
      "overview": "A high school chemistry teacher.",
      "popularity": 245.802,
      "poster_path": "/ggFHVNu6YYI5L9pCfOacjizRGt.jpg",
      "tagline": "Remember my name",
      "vote_average": 8.9,
      "credits": { "cast": [], "crew": [] }
    }
    """

    static let season = """
    {
      "_id": "52542282760ee31328001a7b",
      "air_date": "2008-01-20",
      "episodes": [
        {
          "air_date": "2008-01-20",
          "episode_number": 1,
          "episode_type": "standard",
          "id": 62085,
          "name": "Pilot",
          "overview": "A high school chemistry teacher learns he has cancer.",
          "runtime": 58,
          "season_number": 1,
          "show_id": 1396,
          "still_path": "/ydlY3iPfeOAvu8gVqrxPoMvzNCn.jpg",
          "vote_average": 8.2
        },
        {
          "air_date": "2008-01-27",
          "episode_number": 2,
          "id": 62086,
          "name": "Cat's in the Bag...",
          "overview": "Walt and Jesse attempt to tie up loose ends.",
          "runtime": 48,
          "season_number": 1,
          "still_path": "/tjDNvbokPLtEnpFyFPyXMOd6Zr1.jpg",
          "vote_average": 8.1
        }
      ],
      "id": 3572,
      "name": "Season 1",
      "overview": "",
      "poster_path": "/1BP4xYv9ZG4ZVHkL7ocOziBbSYH.jpg",
      "season_number": 1
    }
    """
}

// MARK: - Tests

final class TheaterTMDBClientTests: XCTestCase {

    private func makeClient(transport: CannedTMDBTransport,
                            key: String = "abc123def456",
                            gate: TMDBRequestGate = TMDBRequestGate(maxConcurrent: 4, minSpacing: .zero))
    -> TMDBClient {
        TMDBClient(transport: transport, gate: gate, apiKeyProvider: { key })
    }

    // MARK: Request building

    func testV3KeyGoesInQueryString() async throws {
        let transport = CannedTMDBTransport()
        transport.route(pathContains: "/search/movie", json: TMDBFixtures.movieSearch)
        let client = makeClient(transport: transport)

        _ = try await client.searchMovies(query: "Fight Club", year: 1999)

        let url = try XCTUnwrap(transport.recorded.first?.request.url)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.path, "/3/search/movie")
        let items = components.queryItems ?? []
        XCTAssertEqual(items.first { $0.name == "query" }?.value, "Fight Club")
        XCTAssertEqual(items.first { $0.name == "primary_release_year" }?.value, "1999")
        XCTAssertEqual(items.first { $0.name == "api_key" }?.value, "abc123def456")
        XCTAssertNil(transport.recorded.first?.request.value(forHTTPHeaderField: "Authorization"))
    }

    func testV4TokenGoesInAuthorizationHeader() async throws {
        let transport = CannedTMDBTransport()
        transport.route(pathContains: "/search/movie", json: TMDBFixtures.movieSearch)
        let client = makeClient(transport: transport, key: "eyJhbGciOiJIUzI1NiJ9.fake.token")

        _ = try await client.searchMovies(query: "Fight Club")

        let request = try XCTUnwrap(transport.recorded.first?.request)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                       "Bearer eyJhbGciOiJIUzI1NiJ9.fake.token")
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
        XCTAssertNil(components?.queryItems?.first { $0.name == "api_key" })
    }

    func testMissingAPIKeyThrows() async {
        let transport = CannedTMDBTransport()
        let client = TMDBClient(transport: transport,
                                gate: TMDBRequestGate(maxConcurrent: 4, minSpacing: .zero),
                                apiKeyProvider: { nil })
        do {
            _ = try await client.searchMovies(query: "Anything")
            XCTFail("Expected missingAPIKey")
        } catch let error as TMDBError {
            XCTAssertEqual(error, .missingAPIKey)
        } catch {
            XCTFail("Wrong error: \(error)")
        }
        XCTAssertTrue(transport.recorded.isEmpty, "Must not hit the transport without a key")
    }

    // MARK: Decoding

    func testSearchMoviesDecodes() async throws {
        let transport = CannedTMDBTransport()
        transport.route(pathContains: "/search/movie", json: TMDBFixtures.movieSearch)
        let client = makeClient(transport: transport)

        let results = try await client.searchMovies(query: "Fight Club")
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].id, 550)
        XCTAssertEqual(results[0].title, "Fight Club")
        XCTAssertEqual(results[0].year, 1999)
        XCTAssertEqual(results[0].posterPath, "/pB8BM7pdSp6B6Ih7QZ4DrQ3PmJK.jpg")
        XCTAssertEqual(results[0].popularity ?? 0, 61.416, accuracy: 0.001)
        // Null poster/backdrop decode as nil, not a crash.
        XCTAssertNil(results[1].posterPath)
        XCTAssertNil(results[1].backdropPath)
    }

    func testSearchTVDecodes() async throws {
        let transport = CannedTMDBTransport()
        transport.route(pathContains: "/search/tv", json: TMDBFixtures.tvSearch)
        let client = makeClient(transport: transport)

        let results = try await client.searchTVShows(query: "Breaking Bad", firstAirYear: 2008)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].id, 1396)
        XCTAssertEqual(results[0].name, "Breaking Bad")
        XCTAssertEqual(results[0].year, 2008)

        let url = try XCTUnwrap(transport.recorded.first?.request.url)
        XCTAssertTrue(url.query?.contains("first_air_date_year=2008") ?? false)
    }

    func testMovieDetailsDecodesCredits() async throws {
        let transport = CannedTMDBTransport()
        transport.route(pathContains: "/movie/550", json: TMDBFixtures.movieDetails)
        let client = makeClient(transport: transport)

        let details = try await client.movieDetails(id: 550)
        XCTAssertEqual(details.title, "Fight Club")
        XCTAssertEqual(details.runtime, 139)
        XCTAssertEqual(details.imdbId, "tt0137523")
        XCTAssertEqual(details.genres?.map(\.name), ["Drama", "Thriller"])
        XCTAssertEqual(details.credits?.cast?.count, 2)
        XCTAssertEqual(details.credits?.cast?.first?.name, "Edward Norton")
        XCTAssertEqual(details.credits?.cast?.first?.character, "The Narrator")
        XCTAssertEqual(details.credits?.crew?.first?.job, "Director")

        // append_to_response=credits must ride along.
        let url = try XCTUnwrap(transport.recorded.first?.request.url)
        XCTAssertTrue(url.query?.contains("append_to_response=credits") ?? false)
    }

    func testTVDetailsDecodes() async throws {
        let transport = CannedTMDBTransport()
        transport.route(pathContains: "/tv/1396", json: TMDBFixtures.tvDetails)
        let client = makeClient(transport: transport)

        let details = try await client.tvDetails(id: 1396)
        XCTAssertEqual(details.name, "Breaking Bad")
        XCTAssertEqual(details.numberOfSeasons, 5)
        XCTAssertEqual(details.numberOfEpisodes, 62)
        XCTAssertEqual(details.year, 2008)
    }

    func testSeasonDecodesEpisodes() async throws {
        let transport = CannedTMDBTransport()
        transport.route(pathContains: "/tv/1396/season/1", json: TMDBFixtures.season)
        let client = makeClient(transport: transport)

        let season = try await client.season(showID: 1396, seasonNumber: 1)
        XCTAssertEqual(season.seasonNumber, 1)
        XCTAssertEqual(season.episodes?.count, 2)
        XCTAssertEqual(season.episodes?.first?.name, "Pilot")
        XCTAssertEqual(season.episodes?.first?.episodeNumber, 1)
        XCTAssertEqual(season.episodes?.first?.stillPath, "/ydlY3iPfeOAvu8gVqrxPoMvzNCn.jpg")
    }

    // MARK: Errors

    func testHTTPErrorSurfaces() async {
        let transport = CannedTMDBTransport()
        transport.route(pathContains: "/search/movie", json: #"{"status_code":7}"#, status: 401)
        let client = makeClient(transport: transport)

        do {
            _ = try await client.searchMovies(query: "Anything")
            XCTFail("Expected http error")
        } catch let error as TMDBError {
            XCTAssertEqual(error, .http(status: 401))
        } catch {
            XCTFail("Wrong error: \(error)")
        }
    }

    func testGarbageJSONMapsToDecodingError() async {
        let transport = CannedTMDBTransport()
        transport.route(pathContains: "/search/movie", json: "not json at all")
        let client = makeClient(transport: transport)

        do {
            _ = try await client.searchMovies(query: "Anything")
            XCTFail("Expected decoding error")
        } catch let error as TMDBError {
            if case .decoding = error { } else { XCTFail("Wrong TMDBError: \(error)") }
        } catch {
            XCTFail("Wrong error: \(error)")
        }
    }

    // MARK: Image URLs

    func testImageURLTiers() {
        let path = "/pB8BM7pdSp6B6Ih7QZ4DrQ3PmJK.jpg"
        XCTAssertEqual(TMDBClient.imageURL(path: path, size: .w342)?.absoluteString,
                       "https://image.tmdb.org/t/p/w342/pB8BM7pdSp6B6Ih7QZ4DrQ3PmJK.jpg")
        XCTAssertEqual(TMDBClient.imageURL(path: path, size: .w780)?.absoluteString,
                       "https://image.tmdb.org/t/p/w780/pB8BM7pdSp6B6Ih7QZ4DrQ3PmJK.jpg")
        XCTAssertEqual(TMDBClient.imageURL(path: path, size: .original)?.absoluteString,
                       "https://image.tmdb.org/t/p/original/pB8BM7pdSp6B6Ih7QZ4DrQ3PmJK.jpg")
        // With or without the leading slash.
        XCTAssertEqual(TMDBClient.imageURL(path: "poster.jpg", size: .w342)?.absoluteString,
                       "https://image.tmdb.org/t/p/w342/poster.jpg")
        XCTAssertNil(TMDBClient.imageURL(path: "", size: .w342))
    }

    // MARK: Rate gate

    func testRateGateLimitsConcurrencyAndSpacesLaunches() async throws {
        let transport = CannedTMDBTransport()
        transport.route(pathContains: "/search/movie", json: TMDBFixtures.movieSearch)
        transport.perRequestDelay = 0.3   // hold slots so concurrency accumulates

        let gate = TMDBRequestGate(maxConcurrent: 4, minSpacing: .milliseconds(50))
        let client = makeClient(transport: transport, gate: gate)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask { _ = try await client.searchMovies(query: "Fight Club") }
            }
            try await group.waitForAll()
        }

        XCTAssertEqual(transport.recorded.count, 8)
        XCTAssertLessThanOrEqual(transport.maxObservedConcurrency, 4)

        // Successive request launches must be >= ~50ms apart (allow timer
        // jitter down to 30ms so CI machines don't flake).
        let starts = transport.recorded.map(\.start).sorted()
        for (earlier, later) in zip(starts, starts.dropFirst()) {
            XCTAssertGreaterThanOrEqual(later - earlier, 0.03,
                                        "Launches spaced too tightly: \(later - earlier)s")
        }
    }
}
