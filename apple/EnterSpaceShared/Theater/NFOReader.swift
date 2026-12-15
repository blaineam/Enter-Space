//
//  NFOReader.swift
//  EnterSpaceShared
//
//  Parses Kodi/Jellyfin .nfo XML (<movie>, <tvshow>, <episodedetails>)
//  into NFOMetadata. Real-world .nfo files are hostile: trailing junk
//  after the XML (Kodi allows a bare IMDB URL appended), multiple
//  concatenated <episodedetails> roots for multi-episode files, wrong
//  encodings, or no XML at all (just a URL). The reader is defensive at
//  every step and degrades to id-scraping from raw text before giving up.
//

import Foundation

/// Metadata extracted from one .nfo document.
nonisolated public struct NFOMetadata: Equatable, Sendable {

    public enum Kind: String, Sendable {
        case movie
        case tvshow
        case episode        // <episodedetails>
    }

    public var kind: Kind
    public var title: String?
    public var sortTitle: String?
    public var year: Int?
    public var plot: String?
    public var genres: [String]
    /// All <uniqueid type="…"> values keyed by lowercased type, plus the
    /// legacy <id>/<imdbid>/<tmdbid> elements folded in.
    public var uniqueIDs: [String: String]
    /// Episode-only fields.
    public var season: Int?
    public var episode: Int?
    /// Artwork URLs/paths from <thumb> (poster/banner/…) and <fanart>.
    public var posterRefs: [String]
    public var fanartRefs: [String]

    /// Convenience accessors for the two ids the Theater pipeline uses.
    public var imdbID: String? { uniqueIDs["imdb"] }
    public var tmdbID: Int? { uniqueIDs["tmdb"].flatMap(Int.init) }

    public init(kind: Kind, title: String? = nil, sortTitle: String? = nil,
                year: Int? = nil, plot: String? = nil, genres: [String] = [],
                uniqueIDs: [String: String] = [:], season: Int? = nil,
                episode: Int? = nil, posterRefs: [String] = [], fanartRefs: [String] = []) {
        self.kind = kind
        self.title = title
        self.sortTitle = sortTitle
        self.year = year
        self.plot = plot
        self.genres = genres
        self.uniqueIDs = uniqueIDs
        self.season = season
        self.episode = episode
        self.posterRefs = posterRefs
        self.fanartRefs = fanartRefs
    }
}

nonisolated public enum NFOReader {

    /// Parse the first (usually only) document in the file.
    public static func read(_ data: Data) -> NFOMetadata? {
        readAll(data).first
    }

    public static func read(_ string: String) -> NFOMetadata? {
        readAll(Data(string.utf8)).first
    }

    /// Parse EVERY document in the file. Multi-episode files ship one .nfo
    /// with several concatenated <episodedetails> roots — invalid XML as a
    /// whole, so each root block is extracted and parsed on its own.
    public static func readAll(_ data: Data) -> [NFOMetadata] {
        guard !data.isEmpty, data.count <= maxNFOBytes else { return [] }
        guard let text = decodeText(data) else { return [] }

        var results: [NFOMetadata] = []
        for block in xmlBlocks(in: text) {
            if let parsed = parseXMLBlock(block) {
                results.append(parsed)
            }
        }
        if !results.isEmpty { return results }

        // No parseable XML — fall back to scraping ids out of raw text
        // ("https://www.imdb.com/title/tt0137523/"-style stub files).
        if let scraped = scrapeIDs(from: text) {
            return [scraped]
        }
        return []
    }

    /// Sanity cap — .nfo files are a few KB; anything huge is mislabeled.
    private static let maxNFOBytes = 4 * 1024 * 1024

    // MARK: - Text decoding

    /// UTF-8 first (with or without BOM), then Latin-1 which cannot fail —
    /// old scrapers wrote windows-1252-ish files regardless of the header.
    private static func decodeText(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        return String(data: data, encoding: .isoLatin1)
    }

    // MARK: - Root-block extraction

    private static let rootElements = ["movie", "tvshow", "episodedetails"]

    /// Slice out each `<root>…</root>` block so trailing junk and
    /// concatenated documents don't sink the XML parser.
    private static func xmlBlocks(in text: String) -> [String] {
        var blocks: [String] = []
        let lower = text.lowercased()
        for root in rootElements {
            var search = lower.startIndex
            while let openRange = lower.range(of: "<\(root)", range: search..<lower.endIndex) {
                // Reject partial-name hits like "<movieset"; the next char
                // must close or space-off the tag name.
                let afterName = openRange.upperBound
                if afterName < lower.endIndex {
                    let c = lower[afterName]
                    guard c == ">" || c == " " || c == "/" || c == "\t" || c == "\n" || c == "\r" else {
                        search = afterName
                        continue
                    }
                }
                guard let closeRange = lower.range(of: "</\(root)>", range: openRange.upperBound..<lower.endIndex) else {
                    break
                }
                blocks.append(String(text[openRange.lowerBound..<closeRange.upperBound]))
                search = closeRange.upperBound
            }
        }
        return blocks
    }

    // MARK: - XML parsing

    private static func parseXMLBlock(_ block: String) -> NFOMetadata? {
        let parser = XMLParser(data: Data(block.utf8))
        let delegate = NFOParserDelegate()
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false   // no XXE, no network
        guard parser.parse() || delegate.sawRootElement else {
            // Parser failed before even identifying a root → try scraping.
            return scrapeIDs(from: block)
        }
        return delegate.buildMetadata() ?? scrapeIDs(from: block)
    }

    // MARK: - Raw-text id scraping

    /// Pull imdb tt-ids and themoviedb.org ids out of arbitrary text.
    /// Kind is unknowable here — the scanner decides from tree position —
    /// so the URL shape picks tvshow vs movie when it can.
    private static func scrapeIDs(from text: String) -> NFOMetadata? {
        var ids: [String: String] = [:]
        var kind = NFOMetadata.Kind.movie

        if let range = text.range(of: #"tt\d{6,10}"#, options: .regularExpression) {
            ids["imdb"] = String(text[range])
        }
        if let range = text.range(of: #"themoviedb\.org/(movie|tv)/(\d+)"#, options: .regularExpression) {
            let url = String(text[range])
            if let idRange = url.range(of: #"\d+$"#, options: .regularExpression) {
                ids["tmdb"] = String(url[idRange])
            }
            if url.contains("/tv/") { kind = .tvshow }
        }
        guard !ids.isEmpty else { return nil }
        return NFOMetadata(kind: kind, uniqueIDs: ids)
    }
}

// MARK: - Parser delegate

/// Collects only the elements the Theater pipeline needs; unknown elements
/// pass through untouched. Depth-tracked so nested structures (<fanart>
/// wrapping <thumb>, actor blocks with their own <name>) don't pollute the
/// top-level fields.
nonisolated private final class NFOParserDelegate: NSObject, XMLParserDelegate {

    private(set) var sawRootElement = false

    private var rootKind: NFOMetadata.Kind?
    private var depth = 0
    private var text = ""
    private var currentAttributes: [String: String] = [:]
    private var insideFanart = false
    /// Depth of container elements whose CHILDREN must not be read as
    /// top-level fields (actor, ratings, set, …).
    private var opaqueContainerDepth: Int?

    private var title: String?
    private var sortTitle: String?
    private var year: Int?
    private var premiered: String?
    private var plot: String?
    private var genres: [String] = []
    private var uniqueIDs: [String: String] = [:]
    private var season: Int?
    private var episode: Int?
    private var posterRefs: [String] = []
    private var fanartRefs: [String] = []

    /// Containers whose descendants carry same-named fields we must skip
    /// (an <actor> has <name>, a <set> has <title>, <ratings> has values).
    private static let opaqueContainers: Set<String> = [
        "actor", "ratings", "set", "resume", "streamdetails", "fileinfo", "episodeguide",
    ]

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        depth += 1
        let name = elementName.lowercased()

        if depth == 1 {
            switch name {
            case "movie": rootKind = .movie
            case "tvshow": rootKind = .tvshow
            case "episodedetails": rootKind = .episode
            default: break
            }
            sawRootElement = rootKind != nil
        }

        if opaqueContainerDepth == nil, Self.opaqueContainers.contains(name) {
            opaqueContainerDepth = depth
        }
        if name == "fanart" { insideFanart = true }

        text = ""
        currentAttributes = attributeDict
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text += String(data: CDATABlock, encoding: .utf8) ?? ""
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        defer {
            depth -= 1
            text = ""
            currentAttributes = [:]
        }
        let name = elementName.lowercased()
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if let opaque = opaqueContainerDepth {
            if depth == opaque { opaqueContainerDepth = nil }
            return   // ignore everything inside opaque containers
        }
        if name == "fanart" { insideFanart = false; return }

        // <thumb> can appear at top level (posters) or inside <fanart>.
        if name == "thumb" {
            guard !value.isEmpty else { return }
            if insideFanart {
                fanartRefs.append(value)
            } else {
                // aspect attr distinguishes poster/banner/landscape; only
                // poster-ish (or untagged) refs feed the poster list.
                let aspect = currentAttributes["aspect"]?.lowercased()
                if aspect == nil || aspect == "poster" {
                    posterRefs.append(value)
                }
            }
            return
        }

        // Only read scalar fields at depth 2 (direct children of the root).
        guard depth == 2 else { return }

        switch name {
        case "title":
            if title == nil, !value.isEmpty { title = value }
        case "sorttitle":
            if sortTitle == nil, !value.isEmpty { sortTitle = value }
        case "year":
            if year == nil { year = Int(value) }
        case "premiered", "aired":
            if premiered == nil, !value.isEmpty { premiered = value }
        case "plot":
            if plot == nil, !value.isEmpty { plot = value }
        case "genre":
            // Kodi writes one <genre> per value; some scrapers write
            // "Action / Adventure" in a single element.
            let parts = value.split(separator: "/").map {
                $0.trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty }
            genres.append(contentsOf: parts)
        case "uniqueid":
            let type = (currentAttributes["type"] ?? "unknown").lowercased()
            if !value.isEmpty, uniqueIDs[type] == nil || currentAttributes["default"] == "true" {
                uniqueIDs[type] = value
            }
        case "id":
            // Legacy element: tt-prefixed means imdb, bare digits mean the
            // scraper's native id (assume tmdb only if none set later).
            if !value.isEmpty {
                if value.hasPrefix("tt") {
                    if uniqueIDs["imdb"] == nil { uniqueIDs["imdb"] = value }
                } else if uniqueIDs["legacy"] == nil {
                    uniqueIDs["legacy"] = value
                }
            }
        case "imdbid", "imdb_id":
            if !value.isEmpty, uniqueIDs["imdb"] == nil { uniqueIDs["imdb"] = value }
        case "tmdbid", "tmdb_id":
            if !value.isEmpty, uniqueIDs["tmdb"] == nil { uniqueIDs["tmdb"] = value }
        case "season":
            if season == nil { season = Int(value) }
        case "episode":
            if episode == nil { episode = Int(value) }
        default:
            break
        }
    }

    func buildMetadata() -> NFOMetadata? {
        guard let kind = rootKind else { return nil }
        // Year: explicit <year> wins; else the premiered/aired date's
        // leading yyyy.
        var resolvedYear = year
        if resolvedYear == nil, let premiered, premiered.count >= 4 {
            resolvedYear = Int(premiered.prefix(4))
        }
        return NFOMetadata(kind: kind, title: title, sortTitle: sortTitle,
                           year: resolvedYear, plot: plot, genres: genres,
                           uniqueIDs: uniqueIDs, season: season, episode: episode,
                           posterRefs: posterRefs, fanartRefs: fanartRefs)
    }
}
