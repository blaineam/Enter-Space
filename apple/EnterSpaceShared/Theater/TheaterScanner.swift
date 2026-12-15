//
//  TheaterScanner.swift
//  EnterSpaceShared
//
//  Walks a linked movie/TV source folder listing and produces identified
//  TheaterItems. Identification order (per the design plan):
//    1. Existing Kodi/Jellyfin .nfo files — same-stem "<video>.nfo", then
//       "movie.nfo" in the file's directory; "tvshow.nfo" in an ancestor
//       directory contributes show-level ids. An .nfo-declared tmdb id is
//       authoritative (confidence 1.0, no search round-trip needed).
//    2. MediaNameParser on the filename + ancestor directory names.
//  Matches still lacking a TMDB id go through `resolve(item:using:)`,
//  which honors the user's pinned overrides before ever searching.
//
//  The listing is abstracted behind `TheaterSourceListing` (the same
//  index-core discipline as the rest of the plan) so tests drive the
//  scanner with a fake tree and zero I/O. Production adapts the normal
//  rclone recursive-lsjson layer, so crypt remotes are transparent.
//
//  Confidence scoring (documented contract, see `matchConfidence`):
//    * titleSimilarity = 1 − levenshtein(a, b) / max(len) over folded
//      strings (case/diacritic-insensitive, punctuation collapsed).
//    * yearScore: exact match 1.0 · off-by-one 0.7 · candidate year
//      unknown 0.5 · known but wrong 0.1.
//    * Ranking is (yearScore, titleSimilarity, popularity) DESC — an
//      exact-year result outranks a fuzzy-title-closer result with the
//      wrong year, which keeps remakes (Carrie 1976 vs 2013) honest.
//    * Reported confidence = 0.75·titleSimilarity + 0.25·yearScore.
//    * Results below 0.35 title similarity are rejected outright.
//

import Foundation

// MARK: - Listing seam

/// One entry from a recursive listing of the scanned source folder.
nonisolated public struct TheaterListingEntry: Equatable, Sendable {
    /// Path relative to the scanned root, "/"-separated.
    public var path: String
    public var size: Int64
    public var isDirectory: Bool
    public var modified: Date?

    public var name: String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    public init(path: String, size: Int64 = 0, isDirectory: Bool = false, modified: Date? = nil) {
        self.path = path
        self.size = size
        self.isDirectory = isDirectory
        self.modified = modified
    }
}

/// Abstract source-folder access. Production adapts rclone's recursive
/// lsjson + ranged reads; tests use an in-memory fake.
nonisolated public protocol TheaterSourceListing: Sendable {
    /// Every file/directory under `path`, paths relative to `path`.
    func listRecursive(remote: String, path: String) async throws -> [TheaterListingEntry]
    /// Read a small file (an .nfo) in full. `path` is relative to the REMOTE
    /// root (source folder + listed path), like every other read in the app.
    /// `maximumSize` guards against mislabeled monsters on metered backends.
    func readFile(remote: String, path: String, maximumSize: Int64) async throws -> Data
}

// MARK: - Scan result

nonisolated public struct TheaterScanResult: Sendable {
    public var items: [TheaterItem]
    public var shows: [TheaterShow]

    /// Items still needing a TMDB search round-trip.
    public var unresolved: [TheaterItem] { items.filter { $0.match.needsResolution } }
}

// MARK: - Scanner

nonisolated public struct TheaterScanner: Sendable {

    private let listing: TheaterSourceListing
    /// Read cap for .nfo files (they're a few KB in practice).
    private let nfoSizeCap: Int64 = 4 * 1024 * 1024

    public init(listing: TheaterSourceListing) {
        self.listing = listing
    }

    private static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "wmv", "flv", "webm", "ts", "m2ts",
        "mts", "mpg", "mpeg", "ogm", "ogv", "divx", "vob", "3gp", "strm",
    ]

    /// Extras/samples never become library items.
    private static let ignoredNameMarkers = ["sample", "trailer"]
    private static let ignoredDirectories: Set<String> = [
        "extras", "featurettes", "behind the scenes", "deleted scenes",
        "interviews", "trailers", "samples", "other",
    ]

    /// Listed paths are relative to the scanned folder; reads need the path
    /// from the remote root. (Passing the listed path straight through read
    /// `<remote>:<file>.nfo` instead of `<remote>:<folder>/<file>.nfo`, so
    /// .nfo metadata never loaded for any source below the remote root.)
    private func remotePath(_ root: String, _ relative: String) -> String {
        var r = root
        while r.hasPrefix("/") { r.removeFirst() }
        while r.hasSuffix("/") { r.removeLast() }
        var rel = relative
        while rel.hasPrefix("/") { rel.removeFirst() }
        return r.isEmpty ? rel : r + "/" + rel
    }

    // MARK: Scan

    /// Walk one linked source folder and identify everything in it.
    public func scan(remote: String, path: String) async throws -> TheaterScanResult {
        let entries = try await listing.listRecursive(remote: remote, path: path)

        // Index .nfo entries by directory for cheap sibling lookups.
        var nfoByDirectory: [String: [TheaterListingEntry]] = [:]
        for entry in entries where !entry.isDirectory && entry.path.lowercased().hasSuffix(".nfo") {
            nfoByDirectory[directoryOf(entry.path), default: []].append(entry)
        }

        // Parse every tvshow.nfo up front — one read per show directory.
        var showNFOByDirectory: [String: NFOMetadata] = [:]
        for (dir, nfos) in nfoByDirectory {
            guard let showNFO = nfos.first(where: { $0.name.lowercased() == "tvshow.nfo" }) else { continue }
            if let data = try? await listing.readFile(remote: remote, path: remotePath(path, showNFO.path), maximumSize: nfoSizeCap),
               let parsed = NFOReader.read(data), parsed.kind == .tvshow {
                showNFOByDirectory[dir] = parsed
            }
        }

        var items: [TheaterItem] = []
        var showBuckets: [String: TheaterShow] = [:]   // key = show grouping key
        var showOrder: [String] = []

        for entry in entries where !entry.isDirectory {
            let ext = (entry.name as NSString).pathExtension.lowercased()
            guard Self.videoExtensions.contains(ext) else { continue }
            guard !isIgnored(path: entry.path) else { continue }

            let directory = directoryOf(entry.path)
            let hints = directoryHints(for: entry.path)
            let stem = (entry.name as NSString).deletingPathExtension.lowercased()

            // 1. Same-stem .nfo, else movie.nfo in the same directory.
            var fileNFO: NFOMetadata?
            if let nfos = nfoByDirectory[directory] {
                let sameStem = nfos.first { ($0.name as NSString).deletingPathExtension.lowercased() == stem }
                let movieNFO = nfos.first { $0.name.lowercased() == "movie.nfo" }
                if let source = sameStem ?? movieNFO,
                   let data = try? await listing.readFile(remote: remote, path: remotePath(path, source.path), maximumSize: nfoSizeCap) {
                    fileNFO = NFOReader.read(data)
                }
            }

            // 2. tvshow.nfo anywhere up the ancestor chain.
            let showNFO = nearestShowNFO(for: entry.path, in: showNFOByDirectory)

            // Build the candidate: .nfo fields are authoritative, the
            // parser fills whatever the .nfo lacks.
            let parsed = MediaNameParser.parse(filename: entry.name, directoryHints: hints)
            guard let candidate = mergedCandidate(parsed: parsed, nfo: fileNFO, showNFO: showNFO) else {
                continue   // nothing identifiable — skip quietly
            }

            var match = TheaterMatch(candidate: candidate)
            switch candidate.kind {
            case .movie:
                if let tmdb = fileNFO?.tmdbID {
                    match.tmdbID = tmdb
                    match.confidence = 1.0
                }
            case .episode:
                // For episodes the match id is the SHOW id.
                if let tmdb = showNFO?.tmdbID ?? fileNFO.flatMap({ $0.kind == .tvshow ? $0.tmdbID : nil }) {
                    match.tmdbID = tmdb
                    match.confidence = 1.0
                }
            }

            let item = TheaterItem(remote: remote, path: entry.path, size: entry.size,
                                   modified: entry.modified, kind: candidate.kind,
                                   match: match, nfo: fileNFO)
            items.append(item)

            // Group episodes into shows.
            if candidate.kind == .episode {
                let key = showGroupingKey(for: entry.path, candidate: candidate,
                                          showNFODirectories: Set(showNFOByDirectory.keys))
                if showBuckets[key] == nil {
                    let nfo = nearestShowNFO(for: entry.path, in: showNFOByDirectory)
                    showBuckets[key] = TheaterShow(title: nfo?.title ?? candidate.title,
                                                   year: nfo?.year ?? candidate.year,
                                                   tmdbID: nfo?.tmdbID,
                                                   nfo: nfo)
                    showOrder.append(key)
                }
                showBuckets[key]?.episodeIDs.append(item.id)
            }
        }

        let shows = showOrder.compactMap { showBuckets[$0] }
        return TheaterScanResult(items: items, shows: shows)
    }

    // MARK: Resolve

    /// Resolve a scanned item's TMDB identity.
    /// Order: pinned user override → already-resolved id → TMDB search
    /// with title+year (falling back to titleless-year search when the
    /// year'd search returns nothing). See the header for scoring.
    public func resolve(item: TheaterItem, using client: TMDBClient,
                        overrides: MatchOverrideStore? = nil) async throws -> TheaterMatch {
        var match = item.match

        if let pinned = overrides?.pinnedOverride(remote: item.remote, path: item.path) {
            match.tmdbID = pinned.tmdbID
            match.confidence = 1.0
            match.userOverride = true
            return match
        }
        guard match.needsResolution else { return match }

        let candidate = match.candidate
        switch candidate.kind {
        case .movie:
            var results = try await client.searchMovies(query: candidate.title, year: candidate.year)
            if results.isEmpty, candidate.year != nil {
                results = try await client.searchMovies(query: candidate.title, year: nil)
            }
            let scored = results.map { result in
                (result, Self.matchScore(candidateTitle: candidate.title, candidateYear: candidate.year,
                                         resultTitle: result.title, resultYear: result.year,
                                         popularity: result.popularity ?? 0))
            }
            if let best = Self.pickBest(scored) {
                match.tmdbID = best.0.id
                match.confidence = best.1.confidence
            }
        case .episode:
            var results = try await client.searchTVShows(query: candidate.title, firstAirYear: candidate.year)
            if results.isEmpty, candidate.year != nil {
                results = try await client.searchTVShows(query: candidate.title, firstAirYear: nil)
            }
            let scored = results.map { result in
                (result, Self.matchScore(candidateTitle: candidate.title, candidateYear: candidate.year,
                                         resultTitle: result.name, resultYear: result.year,
                                         popularity: result.popularity ?? 0))
            }
            if let best = Self.pickBest(scored) {
                match.tmdbID = best.0.id
                match.confidence = best.1.confidence
            }
        }
        return match
    }

    // MARK: Confidence scoring

    struct MatchScore: Comparable {
        var yearScore: Double
        var titleSimilarity: Double
        var popularity: Double

        /// What the UI shows and TheaterMatch stores.
        var confidence: Double { 0.75 * titleSimilarity + 0.25 * yearScore }

        /// Ranking: exact-year beats fuzzy-title beats popularity.
        static func < (lhs: MatchScore, rhs: MatchScore) -> Bool {
            if lhs.yearScore != rhs.yearScore { return lhs.yearScore < rhs.yearScore }
            if lhs.titleSimilarity != rhs.titleSimilarity { return lhs.titleSimilarity < rhs.titleSimilarity }
            return lhs.popularity < rhs.popularity
        }
    }

    static func matchScore(candidateTitle: String, candidateYear: Int?,
                           resultTitle: String, resultYear: Int?,
                           popularity: Double) -> MatchScore {
        let similarity = titleSimilarity(candidateTitle, resultTitle)
        let yearScore: Double
        switch (candidateYear, resultYear) {
        case let (c?, r?) where c == r:            yearScore = 1.0
        case let (c?, r?) where abs(c - r) == 1:   yearScore = 0.7   // region release dates straddle years
        case (.some, .some):                       yearScore = 0.1
        default:                                   yearScore = 0.5   // unknown year — neutral
        }
        return MatchScore(yearScore: yearScore, titleSimilarity: similarity, popularity: popularity)
    }

    /// Minimum title similarity for a search result to be trusted at all.
    static let minimumTitleSimilarity = 0.35

    private static func pickBest<T>(_ scored: [(T, MatchScore)]) -> (T, MatchScore)? {
        scored
            .filter { $0.1.titleSimilarity >= minimumTitleSimilarity }
            .max { $0.1 < $1.1 }
    }

    /// 1 − normalizedLevenshtein over folded strings.
    static func titleSimilarity(_ a: String, _ b: String) -> Double {
        let fa = fold(a), fb = fold(b)
        if fa.isEmpty || fb.isEmpty { return fa == fb ? 1 : 0 }
        if fa == fb { return 1 }
        let distance = levenshtein(Array(fa), Array(fb))
        return 1.0 - Double(distance) / Double(max(fa.count, fb.count))
    }

    /// Case/diacritic fold + collapse punctuation runs to single spaces,
    /// so "Léon: The Professional" and "leon the professional" meet.
    private static func fold(_ s: String) -> String {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let mapped = folded.map { $0.isLetter || $0.isNumber ? $0 : " " }
        return String(mapped).split(separator: " ").joined(separator: " ")
    }

    private static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let substitution = previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
                current[j] = Swift.min(previous[j] + 1, current[j - 1] + 1, substitution)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    // MARK: Candidate merging

    /// .nfo fields win over parsed fields; the parser fills the gaps.
    /// Returns nil only when neither source produced a title.
    private func mergedCandidate(parsed: MediaNameParser.Candidate?,
                                 nfo: NFOMetadata?,
                                 showNFO: NFOMetadata?) -> MediaNameParser.Candidate? {
        // Kind: an <episodedetails> .nfo or a tvshow.nfo ancestor forces
        // episode; a <movie> .nfo forces movie; else trust the parser.
        var kind: TheaterMediaKind
        if nfo?.kind == .episode || showNFO != nil {
            kind = .episode
        } else if nfo?.kind == .movie {
            kind = .movie
        } else if let parsed {
            kind = parsed.kind
        } else {
            return nil
        }

        switch kind {
        case .movie:
            let title = nfo?.title ?? parsed?.title
            guard let title, !title.isEmpty else { return nil }
            return MediaNameParser.Candidate(kind: .movie, title: title,
                                             year: nfo?.year ?? parsed?.year,
                                             edition: parsed?.edition)
        case .episode:
            // Show title comes from tvshow.nfo > parser; the episode .nfo's
            // <title> is the EPISODE name, not the show.
            let title = showNFO?.title ?? parsed?.title
            guard let title, !title.isEmpty else { return nil }
            return MediaNameParser.Candidate(
                kind: .episode, title: title,
                year: showNFO?.year ?? parsed?.year,
                season: nfo?.season ?? parsed?.season,
                episodes: nfo?.episode.map { [$0] } ?? parsed?.episodes ?? [],
                episodeTitle: (nfo?.kind == .episode ? nfo?.title : nil) ?? parsed?.episodeTitle,
                disc: nfo?.episode == nil ? parsed?.disc : nil,
                part: nfo?.episode == nil ? parsed?.part : nil)
        }
    }

    // MARK: Path helpers

    private func directoryOf(_ path: String) -> String {
        let components = path.split(separator: "/")
        guard components.count > 1 else { return "" }
        return components.dropLast().joined(separator: "/")
    }

    /// Ancestor directory names, nearest parent first — the exact shape
    /// MediaNameParser.directoryHints wants.
    private func directoryHints(for path: String) -> [String] {
        path.split(separator: "/").dropLast().reversed().map(String.init)
    }

    private func isIgnored(path: String) -> Bool {
        let components = path.lowercased().split(separator: "/")
        for dir in components.dropLast() where Self.ignoredDirectories.contains(String(dir)) {
            return true
        }
        let stem = ((components.last.map(String.init) ?? "") as NSString).deletingPathExtension
        for marker in Self.ignoredNameMarkers {
            if stem == marker || stem.hasSuffix("-\(marker)") || stem.hasSuffix(".\(marker)")
                || stem.hasSuffix(" \(marker)") || stem.hasSuffix("_\(marker)") {
                return true
            }
        }
        return false
    }

    /// tvshow.nfo lookup walking up the ancestor chain.
    private func nearestShowNFO(for path: String, in showNFOs: [String: NFOMetadata]) -> NFOMetadata? {
        var dir = directoryOf(path)
        while true {
            if let nfo = showNFOs[dir] { return nfo }
            if dir.isEmpty { return nil }
            dir = directoryOf(dir)
        }
    }

    /// Episodes group by the show directory when a tvshow.nfo pins one;
    /// otherwise by the folded show title + year, so flat layouts still
    /// coalesce.
    private func showGroupingKey(for path: String, candidate: MediaNameParser.Candidate,
                                 showNFODirectories: Set<String>) -> String {
        var dir = directoryOf(path)
        while true {
            if showNFODirectories.contains(dir) { return "dir:" + dir }
            if dir.isEmpty { break }
            dir = directoryOf(dir)
        }
        let year = candidate.year.map(String.init) ?? "?"
        // "The Greatest American Hero S2D3" and "GREATEST AMERICAN HERO
        // S2D4" are one show: a leading "The" doesn't split it.
        var title = Self.fold(candidate.title)
        if title.hasPrefix("the "), title.count > 4 { title.removeFirst(4) }
        return "title:" + title + ":" + year
    }
}
