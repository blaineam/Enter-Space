//
//  TheaterSearch.swift
//  Enter Space
//
//  Cheap, local matcher over the resolved Theater library. Shared by the
//  iOS/macOS Theater window search and the tvOS Search tab — it computes over
//  the already-published `TheaterLibrary.shelves` (no network, no TMDB
//  round-trips), so a query is just string work over a few hundred entries.
//
//  Matching: case- and diacritic-insensitive token PREFIX match on the entry
//  title, release year, and genre names (recovered from the per-genre
//  shelves — the TMDB id→name map is private to TheaterLibrary, but every
//  genre that earned a shelf carries its name as the shelf title). Every
//  query token must match somewhere: "star 1977" finds Star Wars (1977),
//  "come" finds everything on the Comedy shelf.
//

import Foundation

struct TheaterSearchMatcher {

    /// The searchable pool: every entry that appears on any shelf, deduped by
    /// id (an entry usually sits on several shelves), first-seen order kept.
    private let pool: [TheaterEntry]
    /// entry.id → normalized searchable tokens (title words + year + genres).
    private let searchTokens: [String: [String]]

    init(shelves: [TheaterShelf]) {
        var pool: [TheaterEntry] = []
        var seen = Set<String>()
        var genreNames: [String: Set<String>] = [:]   // entry.id → genre names

        for shelf in shelves {
            let isGenreShelf = shelf.id.hasPrefix("genre-")
            for entry in shelf.entries {
                if seen.insert(entry.id).inserted { pool.append(entry) }
                if isGenreShelf { genreNames[entry.id, default: []].insert(shelf.title) }
            }
        }
        self.pool = pool

        var tokens: [String: [String]] = [:]
        tokens.reserveCapacity(pool.count)
        for entry in pool {
            var entryTokens = Self.tokenize(entry.title)
            if let year = entry.year { entryTokens.append(String(year)) }
            for genre in genreNames[entry.id] ?? [] {
                entryTokens.append(contentsOf: Self.tokenize(genre))
            }
            tokens[entry.id] = entryTokens
        }
        self.searchTokens = tokens
    }

    /// Entries where EVERY query token prefix-matches some entry token.
    /// Empty/whitespace-only queries return no matches (callers show the
    /// browse UI instead).
    func matches(_ query: String) -> [TheaterEntry] {
        let queryTokens = Self.tokenize(query)
        guard !queryTokens.isEmpty else { return [] }
        return pool.filter { entry in
            guard let entryTokens = searchTokens[entry.id] else { return false }
            return queryTokens.allSatisfy { queryToken in
                entryTokens.contains { $0.hasPrefix(queryToken) }
            }
        }
    }

    /// Lowercased, diacritic-folded, split on non-alphanumerics.
    static func tokenize(_ string: String) -> [String] {
        string
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}
