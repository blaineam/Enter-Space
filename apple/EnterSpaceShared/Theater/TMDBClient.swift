//
//  TMDBClient.swift
//  EnterSpaceShared
//
//  Thin async client for the TMDB v3 API: movie/TV search, details (with
//  credits), season/episode data, and image URL building. NO baked-in API
//  key — the user pastes their own (free tier + attribution), mirroring
//  the Google-credentials pattern: stored in the app-group UserDefaults
//  so every target reads the same value. All requests go through the
//  `TMDBTransport` seam so tests run on canned JSON and never touch the
//  network, and through a rate gate (max 4 concurrent, 250 ms between
//  request launches) so a library scan can't hammer the free tier.
//

import Foundation

// MARK: - Configuration

nonisolated public enum TheaterConfiguration {

    /// LEGACY app-group defaults key (read once for migration, then removed).
    /// The key is a user-supplied TMDB credential.
    /// Accepts either a v3 key (hex string, sent as ?api_key=) or a v4
    /// read access token (JWT starting "eyJ", sent as a Bearer header).
    public static let tmdbAPIKeyDefaultsKey = "theaterTMDBAPIKey"

    /// Keychain account for the SYNCHRONIZABLE iCloud Keychain copy of the
    /// key (team-prefixed access group — the only kind that replicates via
    /// iCloud Keychain; see KeychainManager.setStringSynchronizable). This
    /// is what makes a factory-fresh Apple TV standalone: a key set on any
    /// iPhone/Mac arrives here with no app-side roaming required.
    public static let tmdbAPIKeyKeychainKey = "enter-space-theater-tmdb-key"

    /// The key lives ONLY in the synchronizable iCloud Keychain item. It is never
    /// written to app-group defaults or iCloud KVS (plaintext stores). A value a
    /// previous version left in defaults is moved into the Keychain on first read
    /// and removed from defaults.
    public static var tmdbAPIKey: String? {
        get {
            if let keychainRaw = KeychainManager.shared
                .getStringSynchronizable(forKey: tmdbAPIKeyKeychainKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !keychainRaw.isEmpty {
                migrateLegacyPlaintextKeyIfPresent(keychainHasKey: true)
                return keychainRaw
            }
            return migrateLegacyPlaintextKeyIfPresent(keychainHasKey: false)
        }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty {
                KeychainManager.shared.setStringSynchronizable(
                    trimmed, forKey: tmdbAPIKeyKeychainKey)
            } else {
                KeychainManager.shared.deleteSynchronizable(forKey: tmdbAPIKeyKeychainKey)
            }
            TheaterDefaults.group?.removeObject(forKey: tmdbAPIKeyDefaultsKey)
        }
    }

    /// Moves a pre-Keychain plaintext key out of app-group defaults. Defaults is
    /// only cleared once the Keychain demonstrably holds the key. Returns the
    /// legacy value when the Keychain had none (so reads keep working even if the
    /// Keychain write is refused).
    @discardableResult
    static func migrateLegacyPlaintextKeyIfPresent(keychainHasKey: Bool) -> String? {
        guard let raw = TheaterDefaults.group?.string(forKey: tmdbAPIKeyDefaultsKey) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if keychainHasKey || trimmed.isEmpty {
            TheaterDefaults.group?.removeObject(forKey: tmdbAPIKeyDefaultsKey)
            return nil
        }
        KeychainManager.shared.setStringSynchronizable(trimmed, forKey: tmdbAPIKeyKeychainKey)
        let stored = KeychainManager.shared.getStringSynchronizable(forKey: tmdbAPIKeyKeychainKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if stored == trimmed {
            TheaterDefaults.group?.removeObject(forKey: tmdbAPIKeyDefaultsKey)
        }
        return trimmed
    }

    /// Required attribution wherever TMDB data/artwork is shown.
    public static let tmdbAttribution =
        "This product uses the TMDB API but is not endorsed or certified by TMDB."
}

// MARK: - Transport seam

/// Abstract network layer. Production uses URLSession; tests inject a
/// canned-fixture transport so nothing ever leaves the process.
nonisolated public protocol TMDBTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

nonisolated public struct URLSessionTMDBTransport: TMDBTransport {
    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.httpAdditionalHeaders = ["Accept": "application/json"]
        self.session = URLSession(configuration: config)
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

// MARK: - Rate gate

/// Admission control for TMDB calls: at most `maxConcurrent` in flight,
/// and successive request LAUNCHES spaced `minSpacing` apart (the old
/// 4-req/s courtesy limit). Callers `admit()` before the request and
/// `exit()` in a defer after it.
public actor TMDBRequestGate {

    private let maxConcurrent: Int
    private let minSpacing: Duration
    private var active = 0
    private var lastLaunch: ContinuousClock.Instant?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(maxConcurrent: Int = 4, minSpacing: Duration = .milliseconds(250)) {
        self.maxConcurrent = maxConcurrent
        self.minSpacing = minSpacing
    }

    public func admit() async {
        while active >= maxConcurrent {
            await withCheckedContinuation { waiters.append($0) }
        }
        active += 1
        // Reserve this request's launch slot, then sleep up to it. The
        // reservation is made BEFORE sleeping so concurrent admits stack
        // their slots 250 ms apart instead of all launching together.
        let now = ContinuousClock.now
        let launch: ContinuousClock.Instant
        if let last = lastLaunch, last + minSpacing > now {
            launch = last + minSpacing
        } else {
            launch = now
        }
        lastLaunch = launch
        if launch > now {
            try? await Task.sleep(until: launch, clock: .continuous)
        }
    }

    public func exit() {
        active -= 1
        if !waiters.isEmpty {
            waiters.removeFirst().resume()
        }
    }
}

// MARK: - Errors

nonisolated public enum TMDBError: LocalizedError, Equatable {
    case missingAPIKey
    case badURL
    case http(status: Int)
    case decoding(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "No TMDB API key configured. Paste your key in Theater settings."
        case .badURL:
            return "Could not build TMDB request URL."
        case .http(let status):
            return "TMDB request failed with HTTP \(status)."
        case .decoding(let detail):
            return "Failed to decode TMDB response: \(detail)"
        }
    }
}

// MARK: - Client

nonisolated public final class TMDBClient: Sendable {

    private let transport: TMDBTransport
    private let gate: TMDBRequestGate
    private let apiKeyProvider: @Sendable () -> String?

    public init(transport: TMDBTransport = URLSessionTMDBTransport(),
                gate: TMDBRequestGate = TMDBRequestGate(),
                apiKeyProvider: @escaping @Sendable () -> String? = { TheaterConfiguration.tmdbAPIKey }) {
        self.transport = transport
        self.gate = gate
        self.apiKeyProvider = apiKeyProvider
    }

    private static let apiBase = "https://api.themoviedb.org/3"

    // MARK: Search

    public func searchMovies(query: String, year: Int? = nil) async throws -> [TMDBMovieSummary] {
        var items = [URLQueryItem(name: "query", value: query),
                     URLQueryItem(name: "include_adult", value: "false")]
        if let year { items.append(URLQueryItem(name: "primary_release_year", value: String(year))) }
        let page: TMDBPage<TMDBMovieSummary> = try await get("/search/movie", query: items)
        return page.results
    }

    public func searchTVShows(query: String, firstAirYear: Int? = nil) async throws -> [TMDBTVSummary] {
        var items = [URLQueryItem(name: "query", value: query),
                     URLQueryItem(name: "include_adult", value: "false")]
        if let firstAirYear { items.append(URLQueryItem(name: "first_air_date_year", value: String(firstAirYear))) }
        let page: TMDBPage<TMDBTVSummary> = try await get("/search/tv", query: items)
        return page.results
    }

    // MARK: Details

    public func movieDetails(id: Int) async throws -> TMDBMovieDetails {
        try await get("/movie/\(id)", query: [URLQueryItem(name: "append_to_response", value: "credits")])
    }

    public func tvDetails(id: Int) async throws -> TMDBTVDetails {
        try await get("/tv/\(id)", query: [URLQueryItem(name: "append_to_response", value: "credits")])
    }

    /// Season payload includes every episode's name/overview/still/air date.
    public func season(showID: Int, seasonNumber: Int) async throws -> TMDBSeason {
        try await get("/tv/\(showID)/season/\(seasonNumber)", query: [])
    }

    // MARK: Images

    /// Documented size tiers, hardcoded per the design plan (the
    /// /configuration endpoint is stable enough that a round-trip per
    /// launch buys nothing): w342 for shelf posters, w780 for backdrops /
    /// detail posters, original for full-screen art.
    public enum ImageSize: String, CaseIterable, Sendable {
        case w342
        case w780
        case original
    }

    private static let imageBase = "https://image.tmdb.org/t/p/"

    /// Build a CDN URL for a TMDB image path like "/kqjL17yufvn9OVLyXYpvtyrFfak.jpg".
    public static func imageURL(path: String, size: ImageSize) -> URL? {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard !trimmed.isEmpty else { return nil }
        return URL(string: imageBase + size.rawValue + "/" + trimmed)
    }

    // MARK: Request plumbing

    /// Build the request for an endpoint — factored out (and internal) so
    /// tests can assert key placement without a transport round-trip.
    func makeRequest(path: String, query: [URLQueryItem]) throws -> URLRequest {
        guard let key = apiKeyProvider() else { throw TMDBError.missingAPIKey }
        guard var components = URLComponents(string: Self.apiBase + path) else { throw TMDBError.badURL }

        var items = query
        let isV4Token = key.hasPrefix("eyJ")   // v4 read tokens are JWTs
        if !isV4Token {
            items.append(URLQueryItem(name: "api_key", value: key))
        }
        components.queryItems = items.isEmpty ? nil : items
        guard let url = components.url else { throw TMDBError.badURL }

        var request = URLRequest(url: url)
        if isV4Token {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem]) async throws -> T {
        let request = try makeRequest(path: path, query: query)

        await gate.admit()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.data(for: request)
            await gate.exit()
        } catch {
            await gate.exit()
            throw error
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw TMDBError.http(status: http.statusCode)
        }

        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(T.self, from: data)
        } catch {
            throw TMDBError.decoding(String(describing: error))
        }
    }
}

// MARK: - Response models

/// Date-ish fields stay raw Strings — TMDB ships "", nulls, and partial
/// dates freely; the `year` accessors take the safe prefix.

nonisolated public struct TMDBPage<Result: Decodable & Sendable>: Decodable, Sendable {
    public var page: Int?
    public var results: [Result]
    public var totalResults: Int?
    public var totalPages: Int?
}

nonisolated public struct TMDBMovieSummary: Decodable, Equatable, Sendable {
    public var id: Int
    public var title: String
    public var originalTitle: String?
    public var releaseDate: String?
    public var overview: String?
    public var posterPath: String?
    public var backdropPath: String?
    public var popularity: Double?
    public var voteAverage: Double?
    public var genreIds: [Int]?

    public var year: Int? {
        guard let releaseDate, releaseDate.count >= 4 else { return nil }
        return Int(releaseDate.prefix(4))
    }
}

nonisolated public struct TMDBTVSummary: Decodable, Equatable, Sendable {
    public var id: Int
    public var name: String
    public var originalName: String?
    public var firstAirDate: String?
    public var overview: String?
    public var posterPath: String?
    public var backdropPath: String?
    public var popularity: Double?
    public var voteAverage: Double?
    public var genreIds: [Int]?

    public var year: Int? {
        guard let firstAirDate, firstAirDate.count >= 4 else { return nil }
        return Int(firstAirDate.prefix(4))
    }
}

nonisolated public struct TMDBGenre: Decodable, Equatable, Sendable {
    public var id: Int
    public var name: String
}

nonisolated public struct TMDBCastMember: Decodable, Equatable, Sendable {
    public var id: Int
    public var name: String
    public var character: String?
    public var profilePath: String?
    public var order: Int?
}

nonisolated public struct TMDBCrewMember: Decodable, Equatable, Sendable {
    public var id: Int
    public var name: String
    public var job: String?
    public var department: String?
    public var profilePath: String?
}

nonisolated public struct TMDBCredits: Decodable, Equatable, Sendable {
    public var cast: [TMDBCastMember]?
    public var crew: [TMDBCrewMember]?
}

nonisolated public struct TMDBMovieDetails: Decodable, Equatable, Sendable {
    public var id: Int
    public var title: String
    public var originalTitle: String?
    public var releaseDate: String?
    public var overview: String?
    public var tagline: String?
    public var runtime: Int?
    public var posterPath: String?
    public var backdropPath: String?
    public var popularity: Double?
    public var voteAverage: Double?
    public var genres: [TMDBGenre]?
    public var imdbId: String?
    public var credits: TMDBCredits?

    public var year: Int? {
        guard let releaseDate, releaseDate.count >= 4 else { return nil }
        return Int(releaseDate.prefix(4))
    }
}

nonisolated public struct TMDBTVDetails: Decodable, Equatable, Sendable {
    public var id: Int
    public var name: String
    public var originalName: String?
    public var firstAirDate: String?
    public var lastAirDate: String?
    public var overview: String?
    public var tagline: String?
    public var posterPath: String?
    public var backdropPath: String?
    public var popularity: Double?
    public var voteAverage: Double?
    public var genres: [TMDBGenre]?
    public var numberOfSeasons: Int?
    public var numberOfEpisodes: Int?
    public var credits: TMDBCredits?

    public var year: Int? {
        guard let firstAirDate, firstAirDate.count >= 4 else { return nil }
        return Int(firstAirDate.prefix(4))
    }
}

nonisolated public struct TMDBEpisode: Decodable, Equatable, Sendable {
    public var id: Int
    public var name: String?
    public var overview: String?
    public var seasonNumber: Int?
    public var episodeNumber: Int?
    public var airDate: String?
    public var stillPath: String?
    public var runtime: Int?
    public var voteAverage: Double?
}

nonisolated public struct TMDBSeason: Decodable, Equatable, Sendable {
    public var id: Int
    public var name: String?
    public var overview: String?
    public var seasonNumber: Int?
    public var airDate: String?
    public var posterPath: String?
    public var episodes: [TMDBEpisode]?
}
