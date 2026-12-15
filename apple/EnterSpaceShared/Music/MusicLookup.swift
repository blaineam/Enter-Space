//
//  MusicLookup.swift
//  EnterSpaceShared
//
//  Optional online lookup of album tags. Enter Space is only a client here:
//  every provider is called with the USER'S OWN key (or none where the service
//  needs none), nothing is baked in, and lookup never gates anything — tags can
//  always be typed by hand. Same shape as `TMDBClient`: a transport seam so tests
//  run on canned JSON, and a rate gate so a library pass can't hammer a service.
//
//  Providers
//    - MusicBrainz: no key; one request a second; needs a meaningful User-Agent.
//    - Discogs: the user's personal access token (Discogs → Settings →
//      Developers), sent as `Authorization: Discogs token=…`.
//
//  What a lookup returns is a `MusicAlbumMatch`; `MusicMatchAligner` lines its
//  tracks up with the files the user has, and only then does anything get
//  written (see MusicTagEdit). Nothing here touches a file.
//

import Foundation

// MARK: - Models

nonisolated public enum MusicLookupProvider: String, CaseIterable, Codable, Sendable {
    case musicBrainz
    case discogs

    public var displayName: String {
        switch self {
        case .musicBrainz: return "MusicBrainz"
        case .discogs: return "Discogs"
        }
    }

    /// Whether the user has to supply a key for this service.
    public var needsKey: Bool { self == .discogs }
}

nonisolated public struct MusicMatchTrack: Hashable, Codable, Sendable {
    public var disc: Int
    public var number: Int
    public var title: String
    public var artist: String?

    public init(disc: Int = 1, number: Int, title: String, artist: String? = nil) {
        self.disc = disc
        self.number = number
        self.title = title
        self.artist = artist
    }
}

/// One candidate release from a service, enough to tag an album with.
nonisolated public struct MusicAlbumMatch: Hashable, Identifiable, Codable, Sendable {
    public var provider: MusicLookupProvider
    public var providerID: String
    public var title: String
    public var albumArtist: String
    public var year: Int?
    public var genre: String?
    public var label: String?
    public var tracks: [MusicMatchTrack]
    public var artworkURL: URL?

    public var id: String { provider.rawValue + ":" + providerID }

    public init(provider: MusicLookupProvider, providerID: String, title: String,
                albumArtist: String, year: Int? = nil, genre: String? = nil,
                label: String? = nil, tracks: [MusicMatchTrack] = [], artworkURL: URL? = nil) {
        self.provider = provider
        self.providerID = providerID
        self.title = title
        self.albumArtist = albumArtist
        self.year = year
        self.genre = genre
        self.label = label
        self.tracks = tracks
        self.artworkURL = artworkURL
    }
}

nonisolated public enum MusicLookupError: LocalizedError, Equatable {
    case missingKey(MusicLookupProvider)
    case badURL
    case http(status: Int)
    case decoding(String)

    public var errorDescription: String? {
        switch self {
        case .missingKey(let provider):
            return "No \(provider.displayName) key is set. Paste your own key in Music settings, or enter the tags by hand."
        case .badURL: return "Could not build the lookup request."
        case .http(let status): return "The lookup service answered HTTP \(status)."
        case .decoding(let detail): return "Could not read the lookup answer: \(detail)"
        }
    }
}

// MARK: - Key storage

nonisolated public enum MusicLookupConfiguration {

    public static let discogsTokenDefaultsKey = "musicLookupDiscogsToken"
    public static let discogsTokenKeychainKey = "enter-space-music-discogs-token"
    public static let providerDefaultsKey = "musicLookupProvider"

    /// The App Group these settings live in. The disposable test variant has its own group; a
    /// literal production id here made it read and write the real one.
    #if ES_FSKIT_TEST
    private static let groupSuite = "group.com.blainemiller.ReSpace.fskittest"
    #else
    private static let groupSuite = "group.com.blainemiller.ReSpace"
    #endif

    /// The user's own Discogs token. Same two tiers as the TMDB key: the
    /// synchronizable iCloud Keychain first, then app-group defaults.
    public static var discogsToken: String? {
        get {
            if let raw = KeychainManager.shared
                .getStringSynchronizable(forKey: discogsTokenKeychainKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return raw
            }
            let raw = UserDefaults(suiteName: groupSuite)?
                .string(forKey: discogsTokenDefaultsKey)
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmed?.isEmpty ?? true) ? nil : trimmed
        }
        set {
            let defaults = UserDefaults(suiteName: groupSuite)
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty {
                defaults?.set(trimmed, forKey: discogsTokenDefaultsKey)
                KeychainManager.shared.setStringSynchronizable(trimmed, forKey: discogsTokenKeychainKey)
            } else {
                defaults?.removeObject(forKey: discogsTokenDefaultsKey)
                KeychainManager.shared.deleteSynchronizable(forKey: discogsTokenKeychainKey)
            }
        }
    }

    public static var provider: MusicLookupProvider {
        get {
            let raw = UserDefaults(suiteName: groupSuite)?
                .string(forKey: providerDefaultsKey)
            return raw.flatMap(MusicLookupProvider.init(rawValue:)) ?? .musicBrainz
        }
        set {
            UserDefaults(suiteName: groupSuite)?
                .set(newValue.rawValue, forKey: providerDefaultsKey)
        }
    }
}

// MARK: - Client

nonisolated public protocol MusicLookupService: Sendable {
    var provider: MusicLookupProvider { get }
    /// Candidate releases for an album, best guess first, tracklists included.
    func search(album: String, artist: String?, limit: Int) async throws -> [MusicAlbumMatch]
}

nonisolated public struct MusicBrainzService: MusicLookupService {

    public let provider = MusicLookupProvider.musicBrainz
    private let transport: TMDBTransport
    private let gate: TMDBRequestGate
    private let userAgent: String

    /// MusicBrainz asks for one request a second and a User-Agent that says who
    /// is calling, so the gate is one at a time, a second apart.
    public init(transport: TMDBTransport = URLSessionTMDBTransport(),
                gate: TMDBRequestGate = TMDBRequestGate(maxConcurrent: 1, minSpacing: .seconds(1)),
                userAgent: String = "EnterSpace/1.0 ( https://apps.apple.com/app/enter-space )") {
        self.transport = transport
        self.gate = gate
        self.userAgent = userAgent
    }

    public func search(album: String, artist: String?, limit: Int = 5) async throws -> [MusicAlbumMatch] {
        var query = "release:\"\(Self.escaped(album))\""
        if let artist, !artist.isEmpty { query += " AND artist:\"\(Self.escaped(artist))\"" }
        let found: Search = try await get("/ws/2/release/", [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "limit", value: String(limit)),
        ])
        var matches: [MusicAlbumMatch] = []
        for release in found.releases.prefix(limit) {
            let detail: Release = try await get("/ws/2/release/\(release.id)", [
                URLQueryItem(name: "inc", value: "recordings+artist-credits+genres+labels"),
                URLQueryItem(name: "fmt", value: "json"),
            ])
            matches.append(detail.match())
        }
        return matches
    }

    static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func get<T: Decodable>(_ path: String, _ items: [URLQueryItem]) async throws -> T {
        guard var components = URLComponents(string: "https://musicbrainz.org" + path) else {
            throw MusicLookupError.badURL
        }
        components.queryItems = items
        guard let url = components.url else { throw MusicLookupError.badURL }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await MusicLookupHTTP.decode(request, transport: transport, gate: gate)
    }

    // Wire types — only what is read.
    struct Search: Decodable { let releases: [Hit] }
    struct Hit: Decodable { let id: String }
    struct Credit: Decodable { let name: String? }
    struct Release: Decodable {
        let id: String
        let title: String
        let date: String?
        let artistCredit: [Credit]?
        let genres: [Genre]?
        let labelInfo: [LabelInfo]?
        let media: [Medium]?

        enum CodingKeys: String, CodingKey {
            case id, title, date, genres, media
            case artistCredit = "artist-credit"
            case labelInfo = "label-info"
        }
        struct Genre: Decodable { let name: String; let count: Int? }
        struct LabelInfo: Decodable { let label: Label?; struct Label: Decodable { let name: String? } }
        struct Medium: Decodable {
            let position: Int?
            let tracks: [Track]?
            struct Track: Decodable {
                let position: Int?
                let title: String
                let artistCredit: [Credit]?
                enum CodingKeys: String, CodingKey { case position, title; case artistCredit = "artist-credit" }
            }
        }

        func match() -> MusicAlbumMatch {
            let artist = (artistCredit ?? []).compactMap(\.name).joined(separator: ", ")
            var tracks: [MusicMatchTrack] = []
            for (index, medium) in (media ?? []).enumerated() {
                let disc = medium.position ?? index + 1
                for (offset, track) in (medium.tracks ?? []).enumerated() {
                    let credit = (track.artistCredit ?? []).compactMap(\.name).joined(separator: ", ")
                    tracks.append(MusicMatchTrack(
                        disc: disc, number: track.position ?? offset + 1, title: track.title,
                        artist: credit.isEmpty || credit == artist ? nil : credit))
                }
            }
            let topGenre = (genres ?? []).max { ($0.count ?? 0) < ($1.count ?? 0) }?.name
            return MusicAlbumMatch(
                provider: .musicBrainz, providerID: id, title: title,
                albumArtist: artist, year: MusicLookupHTTP.year(from: date),
                genre: topGenre.map(MusicLookupHTTP.titleCased),
                label: labelInfo?.compactMap { $0.label?.name }.first,
                tracks: tracks,
                // Cover Art Archive: the front cover of this release, 500 px.
                artworkURL: URL(string: "https://coverartarchive.org/release/\(id)/front-500"))
        }
    }
}

nonisolated public struct DiscogsService: MusicLookupService {

    public let provider = MusicLookupProvider.discogs
    private let transport: TMDBTransport
    private let gate: TMDBRequestGate
    private let tokenProvider: @Sendable () -> String?
    private let userAgent: String

    public init(transport: TMDBTransport = URLSessionTMDBTransport(),
                gate: TMDBRequestGate = TMDBRequestGate(maxConcurrent: 1, minSpacing: .seconds(1)),
                userAgent: String = "EnterSpace/1.0",
                tokenProvider: @escaping @Sendable () -> String? = { MusicLookupConfiguration.discogsToken }) {
        self.transport = transport
        self.gate = gate
        self.userAgent = userAgent
        self.tokenProvider = tokenProvider
    }

    public func search(album: String, artist: String?, limit: Int = 5) async throws -> [MusicAlbumMatch] {
        guard tokenProvider() != nil else { throw MusicLookupError.missingKey(.discogs) }
        var items = [
            URLQueryItem(name: "type", value: "release"),
            URLQueryItem(name: "release_title", value: album),
            URLQueryItem(name: "per_page", value: String(limit)),
        ]
        if let artist, !artist.isEmpty { items.append(URLQueryItem(name: "artist", value: artist)) }
        let found: Search = try await get("/database/search", items)
        var matches: [MusicAlbumMatch] = []
        for hit in found.results.prefix(limit) {
            let detail: Release = try await get("/releases/\(hit.id)", [])
            matches.append(detail.match())
        }
        return matches
    }

    private func get<T: Decodable>(_ path: String, _ items: [URLQueryItem]) async throws -> T {
        guard let token = tokenProvider() else { throw MusicLookupError.missingKey(.discogs) }
        guard var components = URLComponents(string: "https://api.discogs.com" + path) else {
            throw MusicLookupError.badURL
        }
        components.queryItems = items.isEmpty ? nil : items
        guard let url = components.url else { throw MusicLookupError.badURL }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Discogs token=\(token)", forHTTPHeaderField: "Authorization")
        return try await MusicLookupHTTP.decode(request, transport: transport, gate: gate)
    }

    struct Search: Decodable { let results: [Hit] }
    struct Hit: Decodable { let id: Int }
    struct Release: Decodable {
        let id: Int
        let title: String
        let year: Int?
        let artists: [Artist]?
        let genres: [String]?
        let styles: [String]?
        let labels: [Label]?
        let tracklist: [Entry]?
        let images: [Image]?
        struct Artist: Decodable { let name: String }
        struct Label: Decodable { let name: String }
        struct Entry: Decodable {
            let position: String
            let title: String
            let type_: String?
            let artists: [Artist]?
            enum CodingKeys: String, CodingKey { case position, title, artists; case type_ = "type_" }
        }
        struct Image: Decodable { let type: String?; let uri: String? }

        func match() -> MusicAlbumMatch {
            let artist = Self.clean((artists ?? []).map(\.name).joined(separator: ", "))
            var tracks: [MusicMatchTrack] = []
            var next = 1
            for entry in tracklist ?? [] where (entry.type_ ?? "track") == "track" {
                let (disc, number) = Self.parse(position: entry.position, fallback: next)
                next = number + 1
                let credit = Self.clean((entry.artists ?? []).map(\.name).joined(separator: ", "))
                tracks.append(MusicMatchTrack(
                    disc: disc, number: number, title: entry.title,
                    artist: credit.isEmpty || credit == artist ? nil : credit))
            }
            let cover = images?.first { $0.type == "primary" }?.uri ?? images?.first?.uri
            return MusicAlbumMatch(
                provider: .discogs, providerID: String(id), title: title,
                albumArtist: artist, year: (year ?? 0) > 0 ? year : nil,
                genre: genres?.first, label: labels?.first?.name, tracks: tracks,
                artworkURL: cover.flatMap(URL.init(string:)))
        }

        /// Discogs spells a position "3", "1-3" (disc-track) or "A1" (vinyl side).
        /// Vinyl sides carry no disc, so those number by order.
        static func parse(position: String, fallback: Int) -> (disc: Int, number: Int) {
            let parts = position.split(separator: "-")
            if parts.count == 2, let disc = Int(parts[0]), let number = Int(parts[1]) { return (disc, number) }
            if let number = Int(position) { return (1, number) }
            return (1, fallback)
        }

        /// Discogs disambiguates same-named artists as "Name (2)".
        static func clean(_ name: String) -> String {
            name.replacingOccurrences(of: #" \(\d+\)"#, with: "", options: .regularExpression)
        }
    }
}

nonisolated enum MusicLookupHTTP {
    static func decode<T: Decodable>(_ request: URLRequest, transport: TMDBTransport,
                                     gate: TMDBRequestGate) async throws -> T {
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
            throw MusicLookupError.http(status: http.statusCode)
        }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw MusicLookupError.decoding(String(describing: error)) }
    }

    static func year(from date: String?) -> Int? {
        guard let date, date.count >= 4, let year = Int(date.prefix(4)), year > 0 else { return nil }
        return year
    }

    static func titleCased(_ text: String) -> String {
        text.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}

// MARK: - Aligning a match with the files

/// What the user's files hold for one track, as far as lining up needs.
nonisolated public struct MusicLocalTrack: Hashable, Sendable {
    public var id: String
    public var title: String
    public var number: Int?
    public var disc: Int?

    public init(id: String, title: String, number: Int? = nil, disc: Int? = nil) {
        self.id = id
        self.title = title
        self.number = number
        self.disc = disc
    }
}

/// Decides which looked-up track belongs to which file. A wrong pairing would
/// write one song's name onto another file, so it pairs only what it can defend
/// and leaves the rest for the user.
nonisolated public enum MusicMatchAligner {

    public struct Pair: Hashable, Sendable {
        public var local: MusicLocalTrack
        public var remote: MusicMatchTrack?
        /// 0...1; how sure the pairing is.
        public var confidence: Double
    }

    /// Lowercase, letters and digits only, with "(feat. …)", "[Remastered]"
    /// and the like dropped, so "Song (Remastered 2011)" meets "Song".
    public static func normalized(_ title: String) -> String {
        var text = title.lowercased()
        text = text.replacingOccurrences(of: #"[\(\[][^\)\]]*[\)\]]"#, with: " ", options: .regularExpression)
        text = text.folding(options: [.diacriticInsensitive], locale: nil)
        return text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }

    public static func align(local: [MusicLocalTrack], to match: MusicAlbumMatch) -> [Pair] {
        var free = match.tracks
        var pairs: [Pair] = []
        for track in local {
            let key = normalized(track.title)
            // 1. The same title, which beats any number: files get renumbered.
            if !key.isEmpty, let index = free.firstIndex(where: { normalized($0.title) == key }) {
                let found = free.remove(at: index)
                pairs.append(Pair(local: track, remote: found, confidence: 1))
                continue
            }
            // 2. The same disc and track number, when the title is close.
            if let number = track.number,
               let index = free.firstIndex(where: { $0.number == number && $0.disc == (track.disc ?? 1) }) {
                let similarity = closeness(key, normalized(free[index].title))
                if similarity >= 0.5 {
                    let found = free.remove(at: index)
                    pairs.append(Pair(local: track, remote: found, confidence: 0.6 + 0.4 * similarity))
                    continue
                }
            }
            pairs.append(Pair(local: track, remote: nil, confidence: 0))
        }
        return pairs
    }

    /// 0...1 from the longest common prefix and suffix; cheap and good enough to
    /// tell "Intro" from "Intro (Live)" and not "Intro" from "Outro".
    static func closeness(_ a: String, _ b: String) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if a == b { return 1 }
        let x = Array(a), y = Array(b)
        var prefix = 0
        while prefix < min(x.count, y.count), x[prefix] == y[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(x.count, y.count) - prefix, x[x.count - 1 - suffix] == y[y.count - 1 - suffix] { suffix += 1 }
        return Double(prefix + suffix) / Double(max(x.count, y.count))
    }

    /// Share of local tracks paired, weighted by confidence; the number to show
    /// beside a candidate so the user can see how well a release fits.
    public static func fit(_ pairs: [Pair]) -> Double {
        guard !pairs.isEmpty else { return 0 }
        return pairs.map(\.confidence).reduce(0, +) / Double(pairs.count)
    }
}
