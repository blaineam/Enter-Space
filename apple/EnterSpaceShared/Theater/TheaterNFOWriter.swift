//
//  TheaterNFOWriter.swift
//  EnterSpaceShared
//
//  Builds Kodi-style .nfo files from TMDB data, the same dialect `NFOReader`
//  reads and Plex, Jellyfin and Kodi understand. An NFO beside the file is the
//  record of a correction for video: it is small, it survives a library rebuild
//  (the scanner reads it with confidence 1.0), and writing it never means
//  re-uploading a multi-gigabyte file. Pure string building; committing it to a
//  remote is `TheaterNFOPublisher`'s job.
//

import Foundation

nonisolated public enum TheaterNFOWriter {

    /// How many cast members an NFO lists.
    static let castLimit = 12

    // MARK: Documents

    public static func movie(_ details: TMDBMovieDetails) -> String {
        var x = XML()
        x.open("movie")
        x.text("title", details.title)
        x.text("originaltitle", details.originalTitle, unlessEqualTo: details.title)
        x.text("year", details.year.map(String.init))
        x.text("premiered", details.releaseDate)
        x.text("plot", details.overview)
        x.text("tagline", details.tagline)
        x.text("runtime", details.runtime.flatMap { $0 > 0 ? String($0) : nil })
        for genre in details.genres ?? [] { x.text("genre", genre.name) }
        x.uniqueID("tmdb", String(details.id), isDefault: true)
        x.uniqueID("imdb", details.imdbId)
        cast(details.credits, into: &x)
        x.close("movie")
        return x.finish()
    }

    public static func tvShow(_ details: TMDBTVDetails) -> String {
        var x = XML()
        x.open("tvshow")
        x.text("title", details.name)
        x.text("originaltitle", details.originalName, unlessEqualTo: details.name)
        x.text("year", details.year.map(String.init))
        x.text("premiered", details.firstAirDate)
        x.text("plot", details.overview)
        x.text("tagline", details.tagline)
        for genre in details.genres ?? [] { x.text("genre", genre.name) }
        x.uniqueID("tmdb", String(details.id), isDefault: true)
        cast(details.credits, into: &x)
        x.close("tvshow")
        return x.finish()
    }

    /// One episode, with the show's TMDB id so the file stays tied to its show.
    /// `lastEpisode` makes a multi-episode file (one rip holding S01E01-E02):
    /// Kodi's convention is one `<episodedetails>` per episode in one file.
    public static func episodes(_ episodes: [TMDBEpisode], showTitle: String?, showID: Int?) -> String {
        var x = XML()
        for episode in episodes {
            x.open("episodedetails")
            x.text("title", episode.name)
            x.text("showtitle", showTitle)
            x.text("season", episode.seasonNumber.map(String.init))
            x.text("episode", episode.episodeNumber.map(String.init))
            x.text("plot", episode.overview)
            x.text("aired", episode.airDate)
            x.text("runtime", episode.runtime.flatMap { $0 > 0 ? String($0) : nil })
            x.uniqueID("tmdb", String(episode.id), isDefault: true)
            if let showID { x.text("tmdbshowid", String(showID)) }
            x.close("episodedetails")
        }
        return x.finish()
    }

    private static func cast(_ credits: TMDBCredits?, into x: inout XML) {
        for member in (credits?.cast ?? []).sorted(by: { ($0.order ?? .max) < ($1.order ?? .max) }).prefix(castLimit) {
            x.open("actor")
            x.text("name", member.name)
            x.text("role", member.character)
            x.close("actor")
        }
        for member in (credits?.crew ?? []) where member.job == "Director" { x.text("director", member.name) }
    }

    // MARK: Where the files go

    /// `Movie (1999).mkv` → `Movie (1999).nfo`, beside it.
    public static func sidecarPath(forMediaAt path: String) -> String {
        let ns = path as NSString
        return ns.deletingPathExtension + ".nfo"
    }

    /// The folder a `tvshow.nfo` belongs in: the show's folder, i.e. the
    /// episode's folder, or its parent when that is "Season N" / "Specials".
    public static func showFolder(forEpisodeAt path: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        let name = (folder as NSString).lastPathComponent.lowercased()
        let isSeason = name.hasPrefix("season") || name.hasPrefix("series") || name == "specials"
            || name.range(of: #"^s\d{1,2}$"#, options: .regularExpression) != nil
        return isSeason ? (folder as NSString).deletingLastPathComponent : folder
    }

    public static func showNFOPath(forEpisodeAt path: String) -> String {
        let folder = showFolder(forEpisodeAt: path)
        return folder.isEmpty ? "tvshow.nfo" : folder + "/tvshow.nfo"
    }

    // MARK: XML

    private struct XML {
        private var body = ""
        private var depth = 0

        private mutating func line(_ text: String) {
            body += String(repeating: "  ", count: depth) + text + "\n"
        }
        mutating func open(_ name: String) { line("<\(name)>"); depth += 1 }
        mutating func close(_ name: String) { depth -= 1; line("</\(name)>") }
        mutating func text(_ name: String, _ value: String?) {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return }
            line("<\(name)>\(Self.escape(value))</\(name)>")
        }
        mutating func text(_ name: String, _ value: String?, unlessEqualTo other: String) {
            guard let value, value != other else { return }
            text(name, value)
        }
        mutating func uniqueID(_ type: String, _ value: String?, isDefault: Bool = false) {
            guard let value, !value.isEmpty else { return }
            line("<uniqueid type=\"\(type)\"\(isDefault ? " default=\"true\"" : "")>\(Self.escape(value))</uniqueid>")
        }
        func finish() -> String {
            "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n" + body
        }

        /// XML 1.0 text: the five entities, and control characters dropped.
        static func escape(_ text: String) -> String {
            var out = ""
            for scalar in text.unicodeScalars {
                switch scalar {
                case "&": out += "&amp;"
                case "<": out += "&lt;"
                case ">": out += "&gt;"
                case "\"": out += "&quot;"
                case "'": out += "&apos;"
                default:
                    if scalar.value >= 0x20 || scalar == "\n" || scalar == "\t" || scalar == "\r" { out.unicodeScalars.append(scalar) }
                }
            }
            return out
        }
    }
}
