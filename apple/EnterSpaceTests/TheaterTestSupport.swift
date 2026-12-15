//
//  TheaterTestSupport.swift
//  EnterSpaceTests
//
//  Shared rig for the Theater library / root / detail tests: an in-memory
//  source listing, a canned TMDB transport (counts requests), and a
//  `TheaterLibrary` wired to throwaway defaults, a throwaway artwork cache and
//  watch store, with the rclone-backed remote cache switched off.
//

import XCTest
import CryptoKit
@testable import EnterSpace

/// In-memory source folder: the listing the scanner walks plus the .nfo bodies.
final class TheaterFakeListing: TheaterSourceListing, @unchecked Sendable {
    private let lock = NSLock()
    private var _entries: [TheaterListingEntry]
    private var files: [String: Data]
    private var _failure: Error?
    private var _listCalls = 0

    init(entries: [TheaterListingEntry], files: [String: String] = [:]) {
        self._entries = entries
        self.files = files.mapValues { Data($0.utf8) }
    }

    var listCalls: Int { lock.lock(); defer { lock.unlock() }; return _listCalls }
    var entries: [TheaterListingEntry] { lock.lock(); defer { lock.unlock() }; return _entries }

    func setEntries(_ entries: [TheaterListingEntry]) { lock.lock(); _entries = entries; lock.unlock() }
    func setFailure(_ error: Error?) { lock.lock(); _failure = error; lock.unlock() }

    private func snapshot() throws -> [TheaterListingEntry] {
        lock.lock(); defer { lock.unlock() }
        _listCalls += 1
        if let _failure { throw _failure }
        return _entries
    }

    func listRecursive(remote: String, path: String) async throws -> [TheaterListingEntry] {
        try snapshot()
    }

    /// Reads arrive remote-root-relative ("<source>/<listed path>");
    /// fixtures are keyed by the listed (source-relative) path.
    private func file(_ path: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return files.first(where: { path == $0.key || path.hasSuffix("/" + $0.key) })?.value
    }

    func readFile(remote: String, path: String, maximumSize: Int64) async throws -> Data {
        guard let data = file(path) else { throw URLError(.fileDoesNotExist) }
        return data
    }
}

/// TMDB transport answering from a path → JSON table. Unknown paths fail like
/// an unreachable server. Records every request path.
final class TheaterCannedTransport: TMDBTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var routes: [(contains: String, json: String)] = []
    private var _paths: [String] = []

    func route(_ pathContains: String, _ json: String) {
        lock.lock(); routes.insert((pathContains, json), at: 0); lock.unlock()
    }

    var requestedPaths: [String] { lock.lock(); defer { lock.unlock() }; return _paths }
    func requestCount(containing fragment: String) -> Int { requestedPaths.filter { $0.contains(fragment) }.count }

    private func answer(_ request: URLRequest) -> String? {
        lock.lock(); defer { lock.unlock() }
        let path = request.url?.path ?? ""
        _paths.append(path)
        return routes.first { path.contains($0.contains) }?.json
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let json = answer(request) else { throw URLError(.cannotConnectToHost) }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(json.utf8), response)
    }
}

enum TheaterJSON {
    static func movie(id: Int, title: String, year: Int, genres: [(Int, String)] = [(18, "Drama")],
                      poster: String? = "/poster.jpg", backdrop: String? = "/backdrop.jpg") -> String {
        let g = genres.map { "{\"id\":\($0.0),\"name\":\"\($0.1)\"}" }.joined(separator: ",")
        let p = poster.map { "\"\($0)\"" } ?? "null"
        let b = backdrop.map { "\"\($0)\"" } ?? "null"
        return """
        {"id":\(id),"title":"\(title)","release_date":"\(year)-06-01","overview":"About \(title).",
         "tagline":"Tagline for \(title)","runtime":125,"poster_path":\(p),"backdrop_path":\(b),
         "genres":[\(g)],
         "credits":{"cast":[{"id":1,"name":"First Actor","character":"Lead","order":0,"profile_path":"/a.jpg"},
                            {"id":2,"name":"Second Actor","character":"Support","order":1,"profile_path":null}],"crew":[]}}
        """
    }

    static func show(id: Int, name: String, year: Int, seasons: Int, genres: [(Int, String)] = [(18, "Drama")]) -> String {
        let g = genres.map { "{\"id\":\($0.0),\"name\":\"\($0.1)\"}" }.joined(separator: ",")
        return """
        {"id":\(id),"name":"\(name)","first_air_date":"\(year)-01-20","overview":"About \(name).",
         "tagline":"Tagline for \(name)","number_of_seasons":\(seasons),"poster_path":"/show-poster.jpg",
         "backdrop_path":"/show-backdrop.jpg","genres":[\(g)],
         "credits":{"cast":[{"id":3,"name":"Show Actor","character":"Host","order":0,"profile_path":"/s.jpg"}],"crew":[]}}
        """
    }

    static func season(_ number: Int, episodes: Int) -> String {
        let eps = (1...max(1, episodes)).map {
            "{\"id\":\(number * 100 + $0),\"episode_number\":\($0),\"season_number\":\(number),\"name\":\"Episode \($0)\",\"overview\":\"Plot \($0).\",\"still_path\":\"/still\($0).jpg\"}"
        }.joined(separator: ",")
        return "{\"id\":\(number),\"name\":\"Season \(number)\",\"season_number\":\(number),\"episodes\":[\(eps)]}"
    }

    static func search(movies: [(Int, String, Int)]) -> String {
        let r = movies.map { "{\"id\":\($0.0),\"title\":\"\($0.1)\",\"release_date\":\"\($0.2)-01-01\",\"popularity\":50}" }.joined(separator: ",")
        return "{\"page\":1,\"results\":[\(r)],\"total_pages\":1,\"total_results\":\(movies.count)}"
    }

    static let emptySearch = "{\"page\":1,\"results\":[],\"total_pages\":1,\"total_results\":0}"

    static func nfo(movieID: Int, title: String, year: Int) -> String {
        "<movie><title>\(title)</title><year>\(year)</year><uniqueid type=\"tmdb\" default=\"true\">\(movieID)</uniqueid></movie>"
    }

    static func showNFO(id: Int, title: String, year: Int) -> String {
        "<tvshow><title>\(title)</title><premiered>\(year)-01-20</premiered><uniqueid type=\"tmdb\" default=\"true\">\(id)</uniqueid></tvshow>"
    }
}

/// One isolated Theater library plus everything it persists to.
@MainActor
final class TheaterTestRig {
    let stores = TestSharedStores()
    let suiteName = "theater-rig-\(UUID().uuidString)"
    let defaults: UserDefaults
    let watchStore: TheaterWatchStore
    let transport = TheaterCannedTransport()
    let overrides = InMemoryMatchOverrideStore()
    let listing: TheaterFakeListing
    let artworkDirectory: URL
    private(set) var library: TheaterLibrary!

    init(listing: TheaterFakeListing, standardRoutes: Bool = true) {
        self.listing = listing
        defaults = UserDefaults(suiteName: suiteName)!
        watchStore = TheaterWatchStore(defaults: defaults)
        artworkDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("theater-art-\(UUID().uuidString.prefix(8))", isDirectory: true)
        if standardRoutes { Self.addStandardRoutes(to: transport) }
        library = makeLibrary()
    }

    /// A fresh library over the SAME persisted defaults/watch store — what a relaunch builds.
    func makeLibrary() -> TheaterLibrary {
        let client = TMDBClient(transport: transport,
                                gate: TMDBRequestGate(maxConcurrent: 4, minSpacing: .zero),
                                apiKeyProvider: { "test-key" })
        let cache = ArtworkCache(directory: artworkDirectory,
                                 keyProvider: FixedArtworkKeyProvider(key: SymmetricKey(size: .bits256)))
        return TheaterLibrary(listing: listing, transport: transport, overrides: overrides,
                              tmdbClient: client, artworkCache: cache, defaults: defaults,
                              watchStore: watchStore, remoteCacheDisabled: true)
    }

    /// A real relaunch happens long after the cache write this waits for. Without
    /// the wait the new library can read the snapshot before it (seen under load).
    func relaunch() async {
        await library.awaitPersistedLibrary()
        library = makeLibrary()
    }

    func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: artworkDirectory)
        stores.uninstall()
    }

    /// Movies 550 / 551 (Drama), Heat 949 (searchable), show 1396 with 2 seasons.
    static func addStandardRoutes(to transport: TheaterCannedTransport) {
        transport.route("/search/movie", TheaterJSON.search(movies: [(949, "Heat", 1995)]))
        transport.route("/search/tv", TheaterJSON.emptySearch)
        transport.route("/movie/550", TheaterJSON.movie(id: 550, title: "Fight Club", year: 1999,
                                                         genres: [(18, "Drama"), (53, "Thriller")]))
        transport.route("/movie/551", TheaterJSON.movie(id: 551, title: "Seven", year: 1995,
                                                         genres: [(18, "Drama"), (53, "Thriller")]))
        transport.route("/movie/949", TheaterJSON.movie(id: 949, title: "Heat", year: 1995,
                                                         genres: [(80, "Crime"), (18, "Drama")]))
        // Later routes win, so the season routes go after the show they extend.
        transport.route("/tv/1396", TheaterJSON.show(id: 1396, name: "Breaking Bad", year: 2008, seasons: 2))
        transport.route("/tv/1396/season/1", TheaterJSON.season(1, episodes: 2))
        transport.route("/tv/1396/season/2", TheaterJSON.season(2, episodes: 1))
    }

    /// A library of two NFO-identified movies, one search-identified movie, one
    /// file-only movie and a two-season show.
    static func standardListing() -> TheaterFakeListing {
        let t = Date(timeIntervalSince1970: 1_780_000_000)
        func day(_ n: Int) -> Date { t.addingTimeInterval(Double(n) * 86_400) }
        return TheaterFakeListing(
            entries: [
                TheaterListingEntry(path: "Fight Club (1999)", isDirectory: true),
                TheaterListingEntry(path: "Fight Club (1999)/Fight Club (1999).mkv", size: 2_000_000_000, modified: day(4)),
                TheaterListingEntry(path: "Fight Club (1999)/Fight Club (1999).nfo", size: 100),
                TheaterListingEntry(path: "Seven (1995)/Seven (1995).mkv", size: 1_500_000_000, modified: day(3)),
                TheaterListingEntry(path: "Seven (1995)/Seven (1995).nfo", size: 100),
                TheaterListingEntry(path: "Heat (1995).mkv", size: 3_000_000_000, modified: day(2)),
                TheaterListingEntry(path: "Obscure.Home.Video.2003.mkv", size: 700_000_000, modified: day(1)),
                TheaterListingEntry(path: "Breaking Bad/tvshow.nfo", size: 100),
                TheaterListingEntry(path: "Breaking Bad/Season 01/Breaking Bad - S01E01 - Pilot.mkv", size: 400_000_000, modified: day(5)),
                TheaterListingEntry(path: "Breaking Bad/Season 01/Breaking Bad - S01E02 - Cat.mkv", size: 410_000_000, modified: day(6)),
                TheaterListingEntry(path: "Breaking Bad/Season 02/Breaking Bad - S02E01 - Seven Thirty-Seven.mkv", size: 420_000_000, modified: day(7)),
            ],
            files: [
                "Fight Club (1999)/Fight Club (1999).nfo": TheaterJSON.nfo(movieID: 550, title: "Fight Club", year: 1999),
                "Seven (1995)/Seven (1995).nfo": TheaterJSON.nfo(movieID: 551, title: "Seven", year: 1995),
                "Breaking Bad/tvshow.nfo": TheaterJSON.showNFO(id: 1396, title: "Breaking Bad", year: 2008),
            ])
    }

    /// Link the source and run one full scan to completion.
    func scan(forceResolve: Bool = false) async {
        if library.sources.isEmpty { library.addSource(remote: "media", path: "Library") }
        library.scanAll(forceResolve: forceResolve)
        await library.awaitScan()
    }
}
