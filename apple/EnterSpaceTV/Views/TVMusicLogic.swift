//
//  TVMusicLogic.swift
//  EnterSpaceTV
//
//  The Music tab's rules that need no view: what each section is called, how
//  times and counts read, and which state the tab is in. Unit-tested directly.
//

import Foundation

nonisolated enum TVMusicSection: String, CaseIterable, Identifiable, Sendable {
    case albums, artists, songs, playlists

    var id: String { rawValue }

    var title: String {
        switch self {
        case .albums: return String(localized: "Albums")
        case .artists: return String(localized: "Artists")
        case .songs: return String(localized: "Songs")
        case .playlists: return String(localized: "Playlists")
        }
    }
}

/// Where a card in the Music tab leads.
nonisolated enum TVMusicRoute: Hashable, Sendable {
    case album(id: String)
    case artist(id: String)
    /// A playlist made on any of the user's devices, or found as a file.
    case playlist(id: String)
    /// An automatic playlist (Most Played…).
    case smartPlaylist(id: String)
}

nonisolated enum TVMusicLogic {

    /// What the Music tab shows in place of the library.
    enum Placeholder: Equatable {
        /// Songs are listed: no placeholder.
        case none
        /// The saved index is still being read.
        case loading
        /// No folder has been chosen on any device.
        case noFolders
        /// Folders are chosen and their songs are being read.
        case scanning(message: String)
        /// The last scan failed.
        case failed(message: String)
        /// Folders are chosen but hold no music.
        case empty
    }

    static func placeholder(hasSongs: Bool, hasLoaded: Bool, hasSources: Bool,
                            isScanning: Bool, scanMessage: String, scanFailed: Bool) -> Placeholder {
        if hasSongs { return .none }
        if !hasLoaded { return .loading }
        if !hasSources { return .noFolders }
        if isScanning { return .scanning(message: scanMessage) }
        if scanFailed, !scanMessage.isEmpty { return .failed(message: scanMessage) }
        return .empty
    }

    /// The TV reads the songs itself only when it has folders and no index
    /// (first run, or tvOS cleared its cache). Otherwise it waits to be asked.
    static func shouldScanOnAppear(hasLoaded: Bool, hasSources: Bool, hasSongs: Bool, isScanning: Bool) -> Bool {
        hasLoaded && hasSources && !hasSongs && !isScanning
    }

    /// "3:05", "1:02:03"; "--:--" when unknown.
    static func time(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "--:--" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600, minutes = (total % 3600) / 60, secs = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, secs) }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// 0...1 through the song.
    static func progress(current: Double, duration: Double) -> Double {
        guard duration.isFinite, duration > 0, current.isFinite else { return 0 }
        return min(1, max(0, current / duration))
    }

    /// Where a skip of `delta` seconds lands, kept inside the song.
    static func seekTarget(current: Double, delta: Double, duration: Double) -> Double {
        let upper = duration.isFinite && duration > 0 ? duration : .greatestFiniteMagnitude
        return min(upper, max(0, current + delta))
    }

    /// A playlist may list a song twice; the song list shows (and queues) it
    /// once, at its first position.
    static func uniqueTracks(_ tracks: [MusicTrack]) -> [MusicTrack] {
        var seen: Set<String> = []
        return tracks.filter { seen.insert($0.id).inserted }
    }

    static func songCount(_ count: Int) -> String {
        count == 1 ? String(localized: "1 song") : String(localized: "\(count) songs")
    }

    static func albumCount(_ count: Int) -> String {
        count == 1 ? String(localized: "1 album") : String(localized: "\(count) albums")
    }

    /// "Harbor Lights · 2019"
    static func albumSubtitle(_ album: MusicAlbum) -> String {
        guard let year = album.year else { return album.artist }
        return "\(album.artist) · \(String(year))"
    }

    /// "5 songs · 21 min"
    static func albumDetail(_ album: MusicAlbum) -> String {
        let songs = songCount(album.tracks.count)
        let minutes = Int((album.duration / 60).rounded())
        guard minutes > 0 else { return songs }
        return "\(songs) · " + String(localized: "\(minutes) min")
    }

    /// "2 albums · 9 songs"
    static func artistSubtitle(_ artist: MusicArtist) -> String {
        "\(albumCount(artist.albums.count)) · \(songCount(artist.trackCount))"
    }

    /// "Harbor Lights — Low Tide", with whichever parts are known.
    static func songSubtitle(_ track: MusicTrack) -> String {
        [track.artist, track.album]
            .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " — ")
    }

    /// The position of `current` in `queue`, as "3 of 12".
    static func queuePosition(of current: MusicTrack?, in queue: [MusicTrack]) -> String? {
        guard let current, let index = queue.firstIndex(where: { $0.id == current.id }) else { return nil }
        return String(localized: "\(index + 1) of \(queue.count)")
    }
}
