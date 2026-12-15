//
//  MediaNameParser.swift
//  EnterSpaceShared
//
//  Filename/dirname → candidate identification for the Theater scanner.
//  Handles library-style names ("Title (2009).mkv", "Show - S01E04 - Name"),
//  scene-style names ("Title.2009.1080p.x265-GRP"), 1x04 notation, anime
//  bare-number episodes ("Show - 04"), multi-episode files (S01E01-E02),
//  and specials (S00). Pure string work — no I/O, no platform frameworks.
//
//  Heuristics (documented so the tests read as a spec):
//    * Dots and underscores are treated as spaces ("dots-as-spaces" scene
//      convention). Real dots in titles ("S.W.A.T.") flatten too — TMDB
//      search is tolerant of that, and the year anchors the match.
//    * A movie year is a (19|20)xx token. A "(2009)"/"[2009]" wrapped year
//      always wins; otherwise the LAST bare year token with a non-empty
//      prefix is used, so "Blade Runner 2049 2017" → year 2017, and
//      "1917 2019" → title "1917", year 2019.
//    * Everything from the first known quality/source/codec token onward
//      is stripped ("1080p", "BluRay", "x265", "WEB-DL", "DDP5.1", …).
//    * Edition tags (Director's Cut, Extended, Remastered, IMAX, …) are
//      captured into `edition` and removed from the title.
//    * Episode markers are tried most-specific-first: SxxEyy runs
//      (incl. E01E02 / E01-E02 / E01-02 multi), NxNN, "Season X Episode Y",
//      bare "Exx"/"Ep xx", anime " - 04", and leading "04 - Name" inside a
//      season directory. A 4-digit dash-number in 1900–2099 is a year, not
//      an episode ("Show - 2010" ≠ episode 2010).
//    * `directoryHints` are ancestor directory names NEAREST FIRST
//      (["Season 01", "Breaking Bad (2008)"]). They fill in season, show
//      title, and year that the filename itself lacks.
//

import Foundation

nonisolated public enum MediaNameParser {

    // MARK: - Candidate

    /// The parser's best local guess for one file, before TMDB resolution.
    public struct Candidate: Codable, Equatable, Sendable {
        public var kind: TheaterMediaKind
        /// Movie title, or show title for episodes. Cleaned: separators
        /// normalized, quality/edition tags stripped.
        public var title: String
        /// Release year for movies; show year for episodes when present
        /// ("Fargo (2014) - S01E01", "Doctor.Who.2005.S04E12").
        public var year: Int?
        /// Season number. 0 = specials. nil = unknown (anime absolute
        /// numbering) — resolvers should treat nil as season 1 by default.
        public var season: Int?
        /// One or more episode numbers (multi-episode files carry several).
        /// Empty for movies.
        public var episodes: [Int]
        /// Episode name when the filename carried one ("… - S01E04 - Name").
        public var episodeTitle: String?
        /// Edition tag for movies ("Director's Cut", "Extended", …).
        public var edition: String?
        /// Disc number for a rip of a whole season-set disc ("Season 1
        /// Disc 2", "S01D02", ".../Season 1/Disc 2/title.mp4"). Such a file
        /// holds several episodes back to back and carries no episode
        /// numbers; the library works out which ones from the disc order
        /// and the running times (TheaterDiscLayout). 0 = a disc whose number
        /// the name lost ("SHOW_SEASON_1_DIS").
        public var disc: Int?
        /// Where this file falls among several files of the same disc: the
        /// ripper's title number ("Title3") or the side ("S2D1A" = 1, "B" =
        /// 2). nil for a file that is the whole disc.
        public var part: Int?

        /// Specials (Kodi convention: season 00).
        public var isSpecial: Bool { season == 0 }

        public init(kind: TheaterMediaKind, title: String, year: Int? = nil,
                    season: Int? = nil, episodes: [Int] = [],
                    episodeTitle: String? = nil, edition: String? = nil,
                    disc: Int? = nil, part: Int? = nil) {
            self.kind = kind
            self.title = title
            self.year = year
            self.season = season
            self.episodes = episodes
            self.episodeTitle = episodeTitle
            self.edition = edition
            self.disc = disc
            self.part = part
        }
    }

    // MARK: - Public entry

    /// Parse a media filename into a candidate.
    /// - Parameters:
    ///   - filename: last path component, extension included.
    ///   - directoryHints: ancestor directory names, NEAREST parent first.
    /// - Returns: nil when nothing identifiable remains (e.g. "1080p.mkv"
    ///   with no directory context).
    public static func parse(filename: String, directoryHints: [String] = []) -> Candidate? {
        // Hidden files (".mkv", "._AppleDouble.mkv") are never media —
        // and NSString treats the leading dot as "no extension", which
        // would otherwise leave the extension itself as a "title".
        guard !filename.hasPrefix(".") else { return nil }
        var stem = stripKnownExtension(from: filename)

        // Capture year/edition hiding inside [brackets] before stripping
        // them ("Movie [1994] [Extended].mkv", "[SubsPlease] Show - 04").
        let bracketYear = yearToken(in: bracketContents(of: stem).joined(separator: " "))
        let bracketEdition = editionTag(in: bracketContents(of: stem).joined(separator: " "))
        stem = removeBrackets(from: stem)

        // Normalize separators once, before any pattern matching.
        stem = normalizeSeparators(stem)

        if let episode = parseEpisode(stem: stem, directoryHints: directoryHints) {
            return episode
        }
        return parseMovie(stem: stem, directoryHints: directoryHints,
                          bracketYear: bracketYear, bracketEdition: bracketEdition)
    }

    // MARK: - Movies

    private static func parseMovie(stem: String, directoryHints: [String],
                                   bracketYear: Int?, bracketEdition: String?) -> Candidate? {
        var working = stem
        var year: Int? = bracketYear
        var edition: String? = bracketEdition

        // "(2009)"-wrapped year wins outright; parens got normalized to
        // " ( 2009 ) "-free form already? No — normalizeSeparators keeps
        // parens. Match "(1968)" first, then fall back to bare tokens.
        if let (y, range) = parenthesizedYear(in: working) {
            year = y
            working = String(working[..<range.lowerBound]) + " " + String(working[range.upperBound...])
        } else if year == nil, let (y, range) = lastBareYear(in: working) {
            year = y
            // Title is everything before the year token; the tail is tags.
            working = String(working[..<range.lowerBound])
        }

        // Edition: search the FULL stem (editions usually live in the
        // release-tag tail, after the year: "…1999.REMASTERED.2160p").
        // Guard: a leading edition word is part of the title, not a tag
        // ("Uncut Gems", "Extended Family") — require text before it.
        if edition == nil, let (tag, range) = editionTagWithRange(in: stem),
           !stem[..<range.lowerBound].trimmingCharacters(in: separatorTrimSet).isEmpty {
            edition = tag
        }
        // And strip it from the surviving title text when it sits there
        // ("Interstellar (2014) Director's Cut" → "Interstellar").
        if let (_, range) = editionTagWithRange(in: working),
           !working[..<range.lowerBound].trimmingCharacters(in: separatorTrimSet).isEmpty {
            working = String(working[..<range.lowerBound]) + " " + String(working[range.upperBound...])
        }

        // Cut everything from the first quality/source/codec token on.
        working = cutQualityTags(from: working)

        var title = finalizeTitle(working)

        // Generic container names ("movie", "film") or nothing left →
        // borrow the parent directory ("Alien (1979)/movie.mkv").
        if title.isEmpty || genericFileStems.contains(title.lowercased()) {
            if let hint = directoryHints.first {
                let hintStem = normalizeSeparators(removeBrackets(from: hint))
                var hintWorking = hintStem
                if let (y, range) = parenthesizedYear(in: hintWorking) {
                    if year == nil { year = y }
                    hintWorking = String(hintWorking[..<range.lowerBound])
                } else if year == nil, let (y, range) = lastBareYear(in: hintWorking) {
                    year = y
                    hintWorking = String(hintWorking[..<range.lowerBound])
                }
                if let (tag, range) = editionTagWithRange(in: hintWorking),
                   !hintWorking[..<range.lowerBound].trimmingCharacters(in: separatorTrimSet).isEmpty {
                    if edition == nil { edition = tag }
                    hintWorking = String(hintWorking[..<range.lowerBound]) + " " + String(hintWorking[range.upperBound...])
                }
                let hintTitle = finalizeTitle(cutQualityTags(from: hintWorking))
                if !hintTitle.isEmpty { title = hintTitle }
            }
        }

        guard !title.isEmpty else { return nil }
        return Candidate(kind: .movie, title: title, year: year, edition: edition)
    }

    // MARK: - Episodes

    private struct EpisodeMarker {
        var season: Int?
        var episodes: [Int]
        /// Range of the whole marker inside the stem.
        var range: Range<String.Index>
    }

    private static func parseEpisode(stem: String, directoryHints: [String]) -> Candidate? {
        let seasonHint = seasonFromHints(directoryHints)

        var marker = sxxEyyMarker(in: stem)
            ?? nxnnMarker(in: stem)
            ?? seasonEpisodeWordsMarker(in: stem)

        // A whole season-set disc: no episode numbers, so it must be caught
        // before the looser markers below read "Disc 2" as episode 2.
        if marker == nil, let disc = parseDisc(stem: stem, directoryHints: directoryHints) {
            return disc
        }

        // Bare "E04"/"Ep 04" needs a season directory to disambiguate from
        // random numbers; anime " - 04" stands on its own.
        if marker == nil, seasonHint != nil {
            marker = bareEpisodeMarker(in: stem)
        }
        if marker == nil {
            marker = animeDashNumberMarker(in: stem)
        }
        if marker == nil, seasonHint != nil {
            marker = leadingNumberMarker(in: stem)
        }

        guard var found = marker, !found.episodes.isEmpty else { return nil }
        if found.season == nil { found.season = seasonHint }

        // Show title = prefix before the marker; may carry the show year.
        var prefix = String(stem[..<found.range.lowerBound])
        var year: Int?
        if let (y, range) = parenthesizedYear(in: prefix) {
            year = y
            prefix = String(prefix[..<range.lowerBound])
        } else if let (y, range) = trailingBareYear(in: prefix) {
            year = y
            prefix = String(prefix[..<range.lowerBound])
        }
        var title = finalizeTitle(cutQualityTags(from: prefix))
        // "Scrubs Season 5 - S05E10": the season is in the marker already.
        let seasonTail = replaceAll(#"(?i)[ ._-]+(?:season|series)[ ._-]*\d{1,2}$"#, in: title, with: "")
        if !seasonTail.isEmpty { title = finalizeTitle(seasonTail) }

        // Episode name = suffix after the marker, minus quality tags.
        var suffix = String(stem[found.range.upperBound...])
        suffix = cutQualityTags(from: suffix)
        let episodeTitle = finalizeTitle(suffix)

        // Filename had no show name ("S02E05.mkv", "04 - Name.mkv") —
        // walk the hints past any season directory to the show directory.
        if title.isEmpty {
            if let showHint = showDirectoryHint(directoryHints) {
                var hintStem = normalizeSeparators(removeBrackets(from: showHint))
                if let (y, range) = parenthesizedYear(in: hintStem) {
                    if year == nil { year = y }
                    hintStem = String(hintStem[..<range.lowerBound])
                } else if let (y, range) = trailingBareYear(in: hintStem) {
                    if year == nil { year = y }
                    hintStem = String(hintStem[..<range.lowerBound])
                }
                title = finalizeTitle(cutQualityTags(from: hintStem))
            }
        }

        guard !title.isEmpty else { return nil }
        return Candidate(kind: .episode, title: title, year: year,
                         season: found.season, episodes: found.episodes,
                         episodeTitle: episodeTitle.isEmpty ? nil : episodeTitle)
    }

    // MARK: - Season-set discs

    /// A disc of a season set. "D" numbers a disc the way "E" numbers an
    /// episode, and the spelling is loose: "S01D02", "S1D2", "S1 D2",
    /// "S01 - Disc 2", "Season 1 Disc 02", "Season1Disc1", "Show S1 Disk2",
    /// "DVD 2" / "BD 2" with the season beside it or on a folder, or a "Disc
    /// 2" folder inside a season folder. A name with a season and no episode
    /// or disc at all ("Show Season 1.mp4") is the whole season: disc 1.
    ///
    /// Rippers add their own bits around that, all handled here:
    /// - a running disc count in front ("D19_SHOW_S6_D3"): not the disc;
    /// - a disc number cut off by a short volume label ("SHOW_SEASON_1_DIS"):
    ///   a disc of that season whose number isn't known (`disc` 0);
    /// - one file per title of the disc ("S1D2 Title3", "S2D1A"/"S2D1B"):
    ///   the title number or letter orders the files within the disc (`part`);
    /// - the episode named after the disc ("S4_D1 Ep. 5 Name", "S1_DISC1
    ///   Mr. Big"): one episode, by its number or else by its name;
    /// - a bonus disc ("S12_BONUS"): extras, listed with the season.
    private static func parseDisc(stem rawStem: String, directoryHints: [String]) -> Candidate? {
        // Not inside a word ("R2-D2" has its own SxxEyy marker, checked first).
        // "Season 1" may be spaced; a bare "S" sits right on its number
        // ("S1", "S01") and never follows an apostrophe ("Ocean's 11").
        let seasonPart = #"(?<![a-z0-9'’])(?:season[ ._-]*|s)(\d{1,2})"#
        let discPart = #"(?:dis[ck]|dvd|bd|d)[ ._-]*(\d{1,2})(?![0-9])"#
        var stem = rawStem
        // A ripper's running disc count in front of the real name.
        if let lead = firstMatch(#"(?i)^d\d{1,3} +"#, in: stem),
           firstMatch("(?i)" + seasonPart, in: String(stem[lead.range.upperBound...])) != nil {
            stem = String(stem[lead.range.upperBound...])
        }
        var season: Int?
        var disc: Int?
        var cut: String.Index?
        var after: String.Index?
        if let m = firstMatch("(?i)" + seasonPart + "[ ._-]*" + discPart, in: stem) {
            season = Int(m.group(1, in: stem) ?? "")
            disc = Int(m.group(2, in: stem) ?? "")
            cut = m.range.lowerBound
            after = m.range.upperBound
        } else if let m = firstMatch("(?i)" + seasonPart + #"[ ._-]*(?:bonu|bonus|extras?|special features)(?![0-9])"#, in: stem) {
            // A bonus disc: extras, nothing to split.
            season = Int(m.group(1, in: stem) ?? "")
            let title = discTitle(prefix: String(stem[..<m.range.lowerBound]), hints: directoryHints)
            guard let season, let title else { return nil }
            return Candidate(kind: .episode, title: title.title, year: title.year, season: season,
                             episodes: [], episodeTitle: "Bonus")
        } else if let m = firstMatch("(?i)" + seasonPart + #"[ ._-]*dis[ck]?(?![a-z0-9])"#, in: stem) {
            // "SHOW_SEASON_1_DIS" / "Show S5 Disc": the label ran out before
            // the disc number. A disc of the season, number unknown.
            season = Int(m.group(1, in: stem) ?? "")
            disc = 0
            cut = m.range.lowerBound
            after = m.range.upperBound
        } else if let m = firstMatch(#"(?i)(?<![a-z0-9])(?:dis[ck]|dvd|bd|d)[ ._-]*(\d{1,2})(?![0-9])"#, in: stem) {
            // A bare "D2" counts too: a season is still required (on the
            // name or a folder), so "R2-D2" outside a show stays a title.
            disc = Int(m.group(1, in: stem) ?? "")
            cut = m.range.lowerBound
            after = m.range.upperBound
            if let s = firstMatch("(?i)" + seasonPart + #"(?![0-9])"#, in: stem),
               s.range.lowerBound < m.range.lowerBound {
                season = Int(s.group(1, in: stem) ?? "")
                cut = s.range.lowerBound
            }
        } else if let m = firstMatch("(?i)" + seasonPart + #"(?![0-9])[ ._-]*$"#, in: stem) {
            // "Show Season 1" / "Show S01" with nothing after: one file
            // holding the whole season.
            season = Int(m.group(1, in: stem) ?? "")
            disc = 1
            cut = m.range.lowerBound
        }
        var hints = directoryHints
        if disc == nil {
            // The disc number lives on the folder ("Season 1/Disc 2/t00.mp4").
            guard let folder = hints.first,
                  let m = firstMatch(#"(?i)^(?:dis[ck]|dvd|bd|d)[ ._-]*(\d{1,2})$"#, in: normalizeSeparators(folder))
            else { return nil }
            disc = Int(m.group(1, in: normalizeSeparators(folder)) ?? "")
            hints.removeFirst()
            cut = stem.startIndex   // the file name is a ripper's title name
        }
        guard let disc, disc >= 0 else { return nil }
        if season == nil { season = seasonFromHints(hints) }
        guard let season else { return nil }   // a disc of what? not a season set

        guard let title = discTitle(prefix: String(stem[..<(cut ?? stem.startIndex)]), hints: hints)
        else { return nil }

        // What follows the disc: a title number or side letter, an episode
        // number, or an episode name.
        var part: Int?
        var rest = after.map { String(stem[$0...]) } ?? ""
        if let side = firstMatch(#"(?i)^([ab])(?![a-z0-9])"#, in: rest) {
            // "S2D1A", "S2D1B": the two halves of a disc, in order.
            part = (side.group(1, in: rest)?.lowercased() == "a") ? 1 : 2
            rest = String(rest[side.range.upperBound...])
        }
        if let ep = firstMatch(#"(?i)^[ ._-]*(?:erp|ep|episode)[ .]*(\d{1,3})(?![0-9])"#, in: rest),
           let number = Int(ep.group(1, in: rest) ?? ""), number > 0 {
            // "S4_D1 Ep. 5 Name": the episode itself; the disc no longer matters.
            let name = finalizeTitle(cutQualityTags(from: String(rest[ep.range.upperBound...])))
            return Candidate(kind: .episode, title: title.title, year: title.year, season: season,
                             episodes: [number], episodeTitle: name.isEmpty ? nil : name)
        }
        if let t = firstMatch(#"(?i)(?<![a-z])title[ ._-]*(\d{1,3})(?![0-9])"#, in: rest) {
            part = Int(t.group(1, in: rest) ?? "")
            rest = String(rest[..<t.range.lowerBound]) + " " + String(rest[t.range.upperBound...])
        }
        // A ripper's date stamp ("2023 12 7") isn't a name.
        rest = replaceAll(#"(?<![0-9])(?:19|20)\d{2} \d{1,2} \d{1,2}(?![0-9])"#, in: rest, with: " ")
        var name = finalizeTitle(cutQualityTags(from: rest))
        // A title-numbered rip has no episode name, just ripper tags
        // ("Disc1_DES.Title10"); a name is words, not one short tag.
        if part != nil || name.range(of: #"[A-Za-z]{4}|[A-Za-z]+ +[A-Za-z]+"#, options: .regularExpression) == nil {
            name = ""
        }
        return Candidate(kind: .episode, title: title.title, year: title.year, season: season,
                         episodes: [], episodeTitle: name.isEmpty ? nil : name,
                         disc: disc, part: part)
    }

    /// The show title in front of a disc marker, or from the show folder
    /// when the name has none.
    private static func discTitle(prefix rawPrefix: String, hints: [String]) -> (title: String, year: Int?)? {
        var prefix = rawPrefix
        var year: Int?
        if let (y, range) = parenthesizedYear(in: prefix) {
            year = y
            prefix = String(prefix[..<range.lowerBound])
        } else if let (y, range) = trailingBareYear(in: prefix) {
            year = y
            prefix = String(prefix[..<range.lowerBound])
        }
        var title = finalizeTitle(cutQualityTags(from: prefix))
        if title.isEmpty, let showHint = showDirectoryHint(hints) {
            var hintStem = normalizeSeparators(removeBrackets(from: showHint))
            if let (y, range) = parenthesizedYear(in: hintStem) {
                if year == nil { year = y }
                hintStem = String(hintStem[..<range.lowerBound])
            } else if let (y, range) = trailingBareYear(in: hintStem) {
                if year == nil { year = y }
                hintStem = String(hintStem[..<range.lowerBound])
            }
            title = finalizeTitle(cutQualityTags(from: hintStem))
        }
        return title.isEmpty ? nil : (title, year)
    }

    /// SxxEyy and its multi-episode runs: S01E01, S01E01E02, S01E01-E02,
    /// S01E01-02, S01E01-S01E02. Season may be 1–4 digits (daily shows use
    /// S2024E15).
    private static func sxxEyyMarker(in stem: String) -> EpisodeMarker? {
        guard let match = firstMatch(#"(?i)\bS(\d{1,4})[ ._-]?E(\d{1,3})"#, in: stem) else { return nil }
        guard let season = Int(match.group(1, in: stem) ?? ""),
              let first = Int(match.group(2, in: stem) ?? "") else { return nil }

        var episodes = [first]
        var end = match.range.upperBound

        // Extend across continuation markers: E02, -E02, -02 (but never a
        // resolution like -720p), or a full -S01E02 repeat.
        while true {
            let rest = String(stem[end...])
            if let cont = firstMatch(#"(?i)^[ ._-]{0,3}(?:S\d{1,4})?[ ._-]?E(\d{1,3})"#, in: rest),
               cont.range.lowerBound == rest.startIndex,
               let ep = Int(cont.group(1, in: rest) ?? "") {
                episodes.append(ep)
                end = stem.index(end, offsetBy: rest.distance(from: rest.startIndex, to: cont.range.upperBound))
                continue
            }
            if let cont = firstMatch(#"^-(\d{1,3})(?![0-9pi])"#, in: rest),
               cont.range.lowerBound == rest.startIndex,
               let ep = Int(cont.group(1, in: rest) ?? ""),
               ep > episodes.last ?? 0 {
                episodes.append(ep)
                end = stem.index(end, offsetBy: rest.distance(from: rest.startIndex, to: cont.range.upperBound))
                continue
            }
            break
        }

        return EpisodeMarker(season: season, episodes: episodes,
                             range: match.range.lowerBound..<end)
    }

    /// 1x04 notation, with 1x04-1x05 / 1x04-05 continuations.
    private static func nxnnMarker(in stem: String) -> EpisodeMarker? {
        guard let match = firstMatch(#"(?i)\b(\d{1,2})x(\d{2,3})\b"#, in: stem) else { return nil }
        guard let season = Int(match.group(1, in: stem) ?? ""),
              let first = Int(match.group(2, in: stem) ?? "") else { return nil }

        var episodes = [first]
        var end = match.range.upperBound
        while true {
            let rest = String(stem[end...])
            if let cont = firstMatch(#"(?i)^[ ._-]{0,3}(?:\d{1,2}x)?(\d{2,3})(?![0-9pi])"#, in: rest),
               cont.range.lowerBound == rest.startIndex,
               let ep = Int(cont.group(1, in: rest) ?? ""),
               ep > episodes.last ?? 0 {
                episodes.append(ep)
                end = stem.index(end, offsetBy: rest.distance(from: rest.startIndex, to: cont.range.upperBound))
                continue
            }
            break
        }
        return EpisodeMarker(season: season, episodes: episodes,
                             range: match.range.lowerBound..<end)
    }

    /// "Season 3 Episode 8" spelled out.
    private static func seasonEpisodeWordsMarker(in stem: String) -> EpisodeMarker? {
        guard let match = firstMatch(#"(?i)\bseason[ ._]?(\d{1,2})[ ._,-]*episode[ ._]?(\d{1,3})\b"#, in: stem),
              let season = Int(match.group(1, in: stem) ?? ""),
              let episode = Int(match.group(2, in: stem) ?? "") else { return nil }
        return EpisodeMarker(season: season, episodes: [episode], range: match.range)
    }

    /// Bare "E04" / "Ep 04" / "Episode 4" — only trusted when a season
    /// directory hint already told us this is a show tree.
    private static func bareEpisodeMarker(in stem: String) -> EpisodeMarker? {
        guard let match = firstMatch(#"(?i)\b(?:episode|ep|e)[ ._]?(\d{1,3})\b"#, in: stem),
              let episode = Int(match.group(1, in: stem) ?? "") else { return nil }
        return EpisodeMarker(season: nil, episodes: [episode], range: match.range)
    }

    /// Anime absolute numbering: "Show - 04", "Show - 04v2", "Show - 1071".
    /// Takes the LAST dash-number group so "Show - Part Two - 05" still
    /// finds 05. A 4-digit number in 1900–2099 is treated as a year, not
    /// an episode. Season stays nil (unknown absolute numbering).
    private static func animeDashNumberMarker(in stem: String) -> EpisodeMarker? {
        let matches = allMatches(#"(?<=[ ._])-[ ._]+(\d{1,4})(?:v\d)?(?=[ ._(]|$)"#, in: stem)
        for match in matches.reversed() {
            guard let value = Int(match.group(1, in: stem) ?? "") else { continue }
            if (1900...2099).contains(value) { continue }   // that's a year
            return EpisodeMarker(season: nil, episodes: [value], range: match.range)
        }
        return nil
    }

    /// "04 - The Naming.mkv" inside a season directory.
    private static func leadingNumberMarker(in stem: String) -> EpisodeMarker? {
        guard let match = firstMatch(#"^(\d{1,3})[ ._-]+"#, in: stem),
              let episode = Int(match.group(1, in: stem) ?? "") else { return nil }
        return EpisodeMarker(season: nil, episodes: [episode], range: match.range)
    }

    // MARK: - Directory hints

    /// Season number from the nearest hint that looks like a season folder:
    /// "Season 01", "Season.2", "S01", "Specials" (→ 0).
    private static func seasonFromHints(_ hints: [String]) -> Int? {
        for hint in hints {
            if let match = firstMatch(#"(?i)^season[ ._]?(\d{1,3})$"#, in: hint),
               let n = Int(match.group(1, in: hint) ?? "") {
                return n
            }
            if let match = firstMatch(#"(?i)^s(\d{1,2})$"#, in: hint),
               let n = Int(match.group(1, in: hint) ?? "") {
                return n
            }
            if firstMatch(#"(?i)^specials?$"#, in: hint) != nil {
                return 0
            }
        }
        return nil
    }

    /// The show directory: the first hint that is NOT a season folder.
    private static func showDirectoryHint(_ hints: [String]) -> String? {
        for hint in hints {
            if firstMatch(#"(?i)^(season[ ._]?\d{1,3}|s\d{1,2}|specials?)$"#, in: hint) != nil { continue }
            return hint
        }
        return nil
    }

    // MARK: - Years

    private static func parenthesizedYear(in text: String) -> (Int, Range<String.Index>)? {
        guard let match = firstMatch(#"\(\s*((?:19|20)\d{2})\s*\)"#, in: text),
              let year = Int(match.group(1, in: text) ?? "") else { return nil }
        return (year, match.range)
    }

    /// Last bare (19|20)xx token that has a non-empty prefix and isn't part
    /// of a longer number or a resolution ("1080p").
    private static func lastBareYear(in text: String) -> (Int, Range<String.Index>)? {
        let matches = allMatches(#"(?<![0-9])((?:19|20)\d{2})(?![0-9pix])"#, in: text)
        for match in matches.reversed() {
            let prefix = text[..<match.range.lowerBound].trimmingCharacters(in: separatorTrimSet)
            guard !prefix.isEmpty, let year = Int(match.group(1, in: text) ?? "") else { continue }
            return (year, match.range)
        }
        return nil
    }

    /// A year only counts for a show prefix when it's the TRAILING token
    /// ("Doctor Who 2005 - S04E12"), so "The 4400 S01E01" keeps its title.
    private static func trailingBareYear(in text: String) -> (Int, Range<String.Index>)? {
        guard let (year, range) = lastBareYear(in: text) else { return nil }
        let tail = text[range.upperBound...].trimmingCharacters(in: separatorTrimSet)
        guard tail.isEmpty else { return nil }
        return (year, range)
    }

    /// First year token anywhere (used for bracket contents like "[1994]").
    private static func yearToken(in text: String) -> Int? {
        guard let match = firstMatch(#"(?<![0-9])((?:19|20)\d{2})(?![0-9pix])"#, in: text) else { return nil }
        return Int(match.group(1, in: text) ?? "")
    }

    // MARK: - Editions

    private static let editionPattern =
        #"(?i)\b(director'?s[ .]cut|extended([ .](cut|edition))?|unrated|remastered|"# +
        #"theatrical([ .]cut)?|ultimate[ .](cut|edition)|imax([ .]enhanced)?|criterion([ .](collection|edition))?|"# +
        #"special[ .]edition|final[ .]cut|uncut|open[ .]matte|(\d{2}th[ .])?anniversary[ .]edition)\b"#

    /// Canonicalized edition tag ("directors cut" → "Director's Cut").
    private static func editionTag(in text: String) -> String? {
        editionTagWithRange(in: text)?.0
    }

    private static func editionTagWithRange(in text: String) -> (String, Range<String.Index>)? {
        guard let match = firstMatch(editionPattern, in: text) else { return nil }
        let raw = String(text[match.range])
            .replacingOccurrences(of: ".", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return (canonicalEdition(raw), match.range)
    }

    private static func canonicalEdition(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.hasPrefix("director") { return "Director's Cut" }
        if lower.hasPrefix("extended") { return "Extended" }
        if lower == "unrated" { return "Unrated" }
        if lower == "remastered" { return "Remastered" }
        if lower.hasPrefix("theatrical") { return "Theatrical Cut" }
        if lower.hasPrefix("ultimate") { return "Ultimate Edition" }
        if lower.hasPrefix("imax") { return "IMAX" }
        if lower.hasPrefix("criterion") { return "Criterion" }
        if lower == "special edition" { return "Special Edition" }
        if lower == "final cut" { return "Final Cut" }
        if lower == "uncut" { return "Uncut" }
        if lower == "open matte" { return "Open Matte" }
        if lower.hasSuffix("anniversary edition") { return raw.capitalized }
        return raw.capitalized
    }

    // MARK: - Quality tag stripping

    /// Tokens that mark "everything from here on is release metadata".
    /// Matched on word boundaries, case-insensitive. Bare "web" is
    /// deliberately absent (real titles contain it); web-dl/webrip cover
    /// the scene forms, and a year token usually precedes bare WEB anyway.
    private static let qualityTokens: Set<String> = [
        // resolution
        "480p", "576p", "720p", "1080p", "1080i", "2160p", "4320p", "4k", "uhd",
        // source
        "bluray", "blu-ray", "bdrip", "brrip", "bdremux", "remux", "webrip",
        "web-dl", "webdl", "hdtv", "dvdrip", "dvd", "dvd5", "dvd9", "hddvd",
        "hdrip", "telesync", "screener", "dvdscr", "r5", "vhsrip", "tvrip",
        // codec
        "x264", "x265", "h264", "h265", "h.264", "h.265", "hevc", "avc",
        "av1", "xvid", "divx", "vp9", "mpeg2",
        // audio
        "aac", "aac2", "ac3", "eac3", "dts", "dts-hd", "dtshd", "truehd",
        "atmos", "ddp", "ddp5", "dd5", "dd2", "flac", "mp3", "opus",
        "2ch", "6ch", "5.1", "7.1", "2.0",
        // flags & misc
        "proper", "repack", "internal", "limited", "readnfo", "subbed",
        "dubbed", "multi", "dual", "10bit", "8bit", "hdr", "hdr10", "hdr10+",
        "dovi", "dv", "sdr", "hybrid", "complete", "hc", "sub", "vostfr",
        // languages that show up as scene tags
        "japanese", "french", "german", "korean", "italian", "spanish",
        "swedish", "norwegian", "danish", "truefrench", "hindi", "russian",
    ]

    /// Truncate at the first quality token. Tokens are split on spaces
    /// (separators were normalized already) — "DDP5 1" style fragments fall
    /// away with the truncation.
    private static func cutQualityTags(from text: String) -> String {
        let tokens = text.split(separator: " ", omittingEmptySubsequences: true)
        var kept: [Substring] = []
        for token in tokens {
            let key = token.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "-()"))
            if qualityTokens.contains(key) { break }
            kept.append(token)
        }
        return kept.joined(separator: " ")
    }

    // MARK: - Normalization helpers

    private static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "wmv", "flv", "webm", "ts", "m2ts",
        "mts", "mpg", "mpeg", "ogm", "ogv", "divx", "vob", "3gp", "iso", "strm",
    ]

    /// Generic stems that carry no title information on their own.
    private static let genericFileStems: Set<String> = ["movie", "film", "video", "feature"]

    private static let separatorTrimSet = CharacterSet(charactersIn: " ._-–—")

    /// Strip the extension only when it's a known media extension —
    /// "Show - 04" without extension must survive untouched, and dotted
    /// titles must not lose their last word.
    private static func stripKnownExtension(from filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        guard videoExtensions.contains(ext) else { return filename }
        return (filename as NSString).deletingPathExtension
    }

    /// Contents of every [bracketed] segment.
    private static func bracketContents(of text: String) -> [String] {
        allMatches(#"\[([^\]]*)\]"#, in: text).compactMap { $0.group(1, in: text) }
    }

    private static func removeBrackets(from text: String) -> String {
        replaceAll(#"\[[^\]]*\]"#, in: text, with: " ")
    }

    /// Dots/underscores → spaces, collapse runs, trim. Keeps parens and
    /// dashes — they carry structure the markers need.
    private static func normalizeSeparators(_ text: String) -> String {
        var result = text
        result = result.replacingOccurrences(of: "_", with: " ")
        // Dots are separators EXCEPT inside decimal audio tags (5.1, 7.1)
        // — those die with the quality cut anyway, so flatten all of them.
        result = result.replacingOccurrences(of: ".", with: " ")
        result = replaceAll(#"\s{2,}"#, in: result, with: " ")
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// Final trim for a title fragment: dangling separators, empty parens,
    /// collapsed whitespace. Interior dashes with spaces around them are
    /// kept only when they join words ("Frieren - Beyond Journey's End").
    private static func finalizeTitle(_ text: String) -> String {
        var result = text
        result = replaceAll(#"\(\s*\)"#, in: result, with: " ")
        result = replaceAll(#"\s{2,}"#, in: result, with: " ")
        result = result.trimmingCharacters(in: separatorTrimSet)
        return result
    }

    // MARK: - Tiny regex utilities (NSRegularExpression, cached)

    private struct RegexMatch {
        let range: Range<String.Index>
        let groups: [Range<String.Index>?]

        func group(_ index: Int, in text: String) -> String? {
            guard index < groups.count, let r = groups[index] else { return nil }
            return String(text[r])
        }
    }

    private static let regexCacheLock = NSLock()
    private static var regexCache: [String: NSRegularExpression] = [:]

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        regexCacheLock.lock()
        defer { regexCacheLock.unlock() }
        if let cached = regexCache[pattern] { return cached }
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        regexCache[pattern] = re
        return re
    }

    private static func firstMatch(_ pattern: String, in text: String) -> RegexMatch? {
        guard let re = regex(pattern) else { return nil }
        let ns = NSRange(text.startIndex..., in: text)
        guard let m = re.firstMatch(in: text, range: ns) else { return nil }
        return convert(m, in: text)
    }

    private static func allMatches(_ pattern: String, in text: String) -> [RegexMatch] {
        guard let re = regex(pattern) else { return [] }
        let ns = NSRange(text.startIndex..., in: text)
        return re.matches(in: text, range: ns).compactMap { convert($0, in: text) }
    }

    private static func replaceAll(_ pattern: String, in text: String, with template: String) -> String {
        guard let re = regex(pattern) else { return text }
        let ns = NSRange(text.startIndex..., in: text)
        return re.stringByReplacingMatches(in: text, range: ns, withTemplate: template)
    }

    private static func convert(_ result: NSTextCheckingResult, in text: String) -> RegexMatch? {
        guard let whole = Range(result.range, in: text) else { return nil }
        var groups: [Range<String.Index>?] = []
        for i in 0..<result.numberOfRanges {
            groups.append(Range(result.range(at: i), in: text))
        }
        return RegexMatch(range: whole, groups: groups)
    }
}
