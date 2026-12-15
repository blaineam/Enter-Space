//
//  TheaterPlayItem.swift
//  Enter Space
//
//  Play-queue model for the Theater player — the movie / episode item and the
//  ordered-episode-queue builder. Pure logic (no AVKit / UI), split out of the
//  platform-specific player views so it can back the tvOS Theater UI as well as
//  iOS/macOS. `TheaterLibrary.resumeIndex(in:)` also depends on this, so it
//  must be a member of every target the library compiles into (iOS, macOS,
//  tvOS).
//

import Foundation

// MARK: - Play queue

/// One playable entry in a Theater play queue — a movie (single) or an episode
/// (part of a binge queue). Carries everything the player needs to build the
/// stream URL, key the watch store, and label the "Up next" overlay.
struct TheaterPlayItem: Identifiable, Equatable, Hashable, Sendable {
    /// Stable watch-store key (see `TheaterWatchStore.movieID` / `episodeID`).
    var id: String
    var remote: String
    /// Full path relative to the remote root of the streamable file.
    var fullPath: String
    /// Display title for the player / overlay (e.g. show or movie title).
    var title: String
    /// Season / episode for shows (nil for movies). Drives the "SxxEyy" label.
    var season: Int?
    var episode: Int?
    /// When the file holds several episodes, where this one plays (seconds
    /// into the file). The player cuts the file down to this stretch, so
    /// positions, the scrubber and the end all belong to the episode alone.
    var segmentStart: Double? = nil
    var segmentEnd: Double? = nil

    var segment: ClosedRange<Double>? {
        guard let segmentStart, let segmentEnd, segmentEnd > segmentStart else { return nil }
        return segmentStart...segmentEnd
    }

    /// Every watch-store key this item's progress is kept under: `id` (keyed on
    /// TMDB when matched) plus the key of the file itself. A title's TMDB id
    /// can change between scans and between devices — an .nfo read from one
    /// copy of a mirrored folder but not another, a re-match, Fix Match — and
    /// each change used to strand the saved position under the old key, so
    /// Play started without offering Resume. The file key does not move
    /// (mirrors list under the primary folder's coordinates).
    var watchIDs: [String] {
        var fileID = (season != nil || episode != nil || id.hasPrefix("ep:"))
            ? TheaterWatchStore.episodeID(tmdbID: nil, season: nil, episode: nil,
                                          remote: remote, fullPath: fullPath)
            : TheaterWatchStore.movieID(tmdbID: nil, remote: remote, path: fullPath)
        // Episodes sharing one file each keep their own place.
        if let segmentStart { fileID += "\u{1F}@" + String(Int(segmentStart.rounded())) }
        return fileID == id ? [id] : [id, fileID]
    }

    /// Short badge like "S02E05", or nil for movies.
    var episodeCode: String? {
        guard let season, let episode else { return nil }
        return String(format: "S%02dE%02d", season, episode)
    }

    /// Scope key for remembered playback settings
    /// (`TheaterWatchStore.playbackPreferences`). Every episode of one show
    /// maps to the SAME key so audio/subtitle/rate choices carry across the
    /// whole series — resume, binge auto-advance, and later seasons alike.
    /// Movies scope individually on their watch-store id.
    var preferenceScope: String {
        // Watch ids are "ep:tmdb:<show>:SxxEyy" — strip the episode so the
        // show id groups the series.
        if id.hasPrefix("ep:tmdb:") {
            let parts = id.split(separator: ":")
            if parts.count >= 3 { return "series:tmdb:\(parts[2])" }
        }
        // File-keyed episodes: remote + show title, both stable across the
        // queue and across launches for the same library entry.
        if season != nil || episode != nil || id.hasPrefix("ep:") {
            return "series:file:\(remote)\u{1F}\(title)"
        }
        return id
    }
}

/// Build a play queue for a movie (single item).
extension TheaterPlayItem {
    static func movie(from entry: TheaterEntry) -> TheaterPlayItem? {
        guard let remote = entry.remote, let path = entry.path else { return nil }
        return TheaterPlayItem(
            id: TheaterWatchStore.movieID(tmdbID: entry.tmdbID, remote: remote, path: path),
            remote: remote,
            fullPath: path,
            title: entry.title,
            season: nil,
            episode: nil
        )
    }

    static func episode(_ file: TheaterEpisodeFile, showTitle: String, tmdbID: Int?) -> TheaterPlayItem {
        var id = TheaterWatchStore.episodeID(
            tmdbID: tmdbID, season: file.season, episode: file.episode,
            remote: file.remote, fullPath: file.fullPath)
        // File-keyed episodes cut from one file each need their own key.
        if !id.hasPrefix("ep:tmdb:"), let start = file.segmentStart {
            id += "\u{1F}@" + String(Int(start.rounded()))
        }
        return TheaterPlayItem(
            id: id,
            remote: file.remote,
            fullPath: file.fullPath,
            title: showTitle,
            season: file.season,
            episode: file.episode,
            segmentStart: file.segmentStart,
            segmentEnd: file.segmentEnd
        )
    }
}

/// Produce an ordered episode play queue for a show entry, sorted by season
/// then episode. Specials (season 0) are pushed to the end so a normal binge
/// runs S1E1…SnEn and only reaches specials last. Files missing numbering sort
/// last within their bucket.
func theaterEpisodeQueue(for entry: TheaterEntry) -> [TheaterPlayItem] {
    let sorted = entry.episodeFiles.sorted { a, b in
        let sa = normalizedSeason(a.season)
        let sb = normalizedSeason(b.season)
        if sa != sb { return sa < sb }
        let ea = a.episode ?? Int.max
        let eb = b.episode ?? Int.max
        if ea != eb { return ea < eb }
        if a.fullPath != b.fullPath { return a.fullPath < b.fullPath }
        return (a.segmentStart ?? 0) < (b.segmentStart ?? 0)
    }
    return sorted.map { TheaterPlayItem.episode($0, showTitle: entry.title, tmdbID: entry.tmdbID) }
}

/// Treat season 0 (specials) as after all numbered seasons; unknown as last.
private func normalizedSeason(_ season: Int?) -> Int {
    guard let season else { return Int.max - 1 }
    return season == 0 ? Int.max - 2 : season
}
