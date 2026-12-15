//
//  MusicPlaylists.swift
//  Enter Space
//
//  Playlists in the Music library, and the matching that turns a playlist
//  file's entries (paths written on some other machine, or just titles) into
//  songs the library actually has.
//
//  Two kinds of playlist share one type:
//  - made in the app: editable, stored in the encrypted index, published with
//    the library to the source's `.enterspace/music/` folder so the user's
//    other devices get them, and optionally saved as `.m3u8` for other apps;
//  - found as `.m3u` / `.m3u8` files inside a music folder: read-only, re-read
//    whenever the file changes.
//

import Foundation

nonisolated struct MusicPlaylist: Codable, Identifiable, Hashable, Sendable {
    struct FileOrigin: Codable, Hashable, Sendable {
        var remote: String
        /// Path from the remote root.
        var path: String
        /// "size|modified" of the file when it was read.
        var version: String
    }

    var id: String
    var name: String
    /// Library track ids, in play order.
    var trackIDs: [String]
    var modified: Date
    /// A deleted playlist is kept as a tombstone so the deletion reaches the
    /// user's other devices instead of the playlist coming back from them.
    var isDeleted = false
    /// Set for a playlist read from a file in a music folder.
    var file: FileOrigin?
    /// Where "Save to Music Folder" last wrote this playlist.
    var exportedTo: FileOrigin?

    var isEditable: Bool { file == nil }

    static func fileID(remote: String, path: String) -> String {
        "file:" + MusicIndexStore.digest(remote + "\u{1F}" + path)
    }
}

/// Finds the library song a playlist entry means.
nonisolated struct MusicPlaylistMatcher: Sendable {
    private let byID: [String: MusicTrack]
    /// Lower-cased, composed "remote\u{1F}path" → track, for paths that differ
    /// only in case or Unicode form from what the remote lists.
    private let byFoldedLocation: [String: MusicTrack]
    private let byFileName: [String: [MusicTrack]]
    private let byTitleArtist: [String: [MusicTrack]]
    private let byTitle: [String: [MusicTrack]]

    init(tracks: [MusicTrack]) {
        var byID: [String: MusicTrack] = [:]
        var byLocation: [String: MusicTrack] = [:]
        var byFileName: [String: [MusicTrack]] = [:]
        var byTitleArtist: [String: [MusicTrack]] = [:]
        var byTitle: [String: [MusicTrack]] = [:]
        for track in tracks {
            byID[track.id] = track
            byLocation[Self.fold(track.remote + "\u{1F}" + track.path)] = track
            byFileName[Self.fold(track.fileName), default: []].append(track)
            let title = MusicLibraryGrouping.normalized(track.title)
            byTitle[title, default: []].append(track)
            if let artist = track.artist {
                byTitleArtist[title + "\u{1}" + MusicLibraryGrouping.normalized(artist), default: []].append(track)
            }
        }
        self.byID = byID
        self.byFoldedLocation = byLocation
        self.byFileName = byFileName
        self.byTitleArtist = byTitleArtist
        self.byTitle = byTitle
    }

    private static func fold(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased()
    }

    func track(id: String) -> MusicTrack? { byID[id] }

    /// - Parameters:
    ///   - remote, folder: where the playlist file lives, when it lives on a
    ///     remote (relative entries resolve against it). Nil for a file
    ///     imported from somewhere else.
    func match(_ entry: MusicPlaylistEntry, remote: String? = nil, folder: String? = nil) -> MusicTrack? {
        // 1. The path itself, resolved against the playlist's own folder.
        if let remote, let folder {
            let resolved = M3UPlaylist.resolve(entry.path, relativeToFolder: folder)
            let trimmed = resolved.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if let track = byID[MusicTrack.makeID(remote: remote, path: trimmed)] { return track }
            if let track = byFoldedLocation[Self.fold(remote + "\u{1F}" + trimmed)] { return track }
        }

        // 2. The longest tail of the path that one song alone shares:
        //    "/Volumes/Old Disk/Music/Artist/Album/01 Song.mp3" still names
        //    "…/Artist/Album/01 Song.mp3" after the library moved.
        let components = entry.path.split(separator: "/").map { Self.fold(String($0)) }
        if let name = components.last, let candidates = byFileName[name], !candidates.isEmpty {
            var best: [MusicTrack] = []
            var bestDepth = 0
            for candidate in candidates {
                let theirs = candidate.path.split(separator: "/").map { Self.fold(String($0)) }
                var depth = 0
                while depth < min(components.count, theirs.count),
                      components[components.count - 1 - depth] == theirs[theirs.count - 1 - depth] { depth += 1 }
                if depth > bestDepth { best = [candidate]; bestDepth = depth }
                else if depth == bestDepth { best.append(candidate) }
            }
            if best.count == 1 { return best[0] }
        }

        // 3. What the playlist says about the song.
        if let title = entry.title.map(MusicLibraryGrouping.normalized), !title.isEmpty {
            if let artist = entry.artist.map(MusicLibraryGrouping.normalized), !artist.isEmpty,
               let hits = byTitleArtist[title + "\u{1}" + artist] {
                if hits.count == 1 { return hits[0] }
                if let album = entry.album.map(MusicLibraryGrouping.normalized),
                   let exact = hits.first(where: { MusicLibraryGrouping.normalized($0.album ?? "") == album }) {
                    return exact
                }
                return hits.first
            }
            if let hits = byTitle[title], hits.count == 1 { return hits[0] }
        }
        return nil
    }

    func match(_ entries: [MusicPlaylistEntry], remote: String? = nil, folder: String? = nil) -> [MusicTrack] {
        entries.compactMap { match($0, remote: remote, folder: folder) }
    }
}

nonisolated enum MusicPlaylistNaming {
    /// A file name safe on every backend.
    static func fileName(for name: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = name.components(separatedBy: illegal).joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return (cleaned.isEmpty ? "Playlist" : cleaned) + ".m3u8"
    }

    /// "Road Trip.m3u8" → "Road Trip".
    static func displayName(forFile name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return name }
        return String(name[..<dot])
    }

    /// `name`, or "name 2", "name 3"… when it is taken.
    static func unique(_ name: String, among existing: [String]) -> String {
        let taken = Set(existing.map { MusicLibraryGrouping.normalized($0) })
        guard taken.contains(MusicLibraryGrouping.normalized(name)) else { return name }
        var suffix = 2
        while taken.contains(MusicLibraryGrouping.normalized("\(name) \(suffix)")) { suffix += 1 }
        return "\(name) \(suffix)"
    }
}
