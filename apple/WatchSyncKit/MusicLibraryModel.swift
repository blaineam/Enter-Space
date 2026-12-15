//
//  MusicLibraryModel.swift
//  Enter Space
//
//  The Music library's value model and its grouping rules: flat track rows in,
//  Artists / Albums / Songs out. Foundation-only and free of I/O so the same
//  rules run in the iPhone and Mac app (over the scanned index) and on Apple
//  Watch (over the synced audio manifest), and are unit-tested directly.
//
//  Lives in WatchSyncKit because that folder is the one compiled into both the
//  app and the watch targets.
//

import Foundation

// MARK: - Track

nonisolated struct MusicTrack: Codable, Hashable, Identifiable, Sendable {
    /// Remote name and path from the remote root, joined by U+001F.
    var id: String
    var remote: String
    var path: String

    var title: String
    var artist: String?
    var album: String?
    var albumArtist: String?
    var genre: String?
    var trackNumber: Int?
    var discNumber: Int?
    var year: Int?
    /// Seconds.
    var duration: Double?
    var isCompilation: Bool = false

    var size: Int64 = 0
    var modified: Date?
    /// Byte range of the embedded cover inside the file, when it has one.
    var artworkOffset: Int64?
    var artworkLength: Int?
    /// False when the tags could not be fetched and the fields come from the
    /// file and folder names; such a song is read again on the next scan.
    var tagsRead: Bool = true

    static func makeID(remote: String, path: String) -> String { remote + "\u{1F}" + path }

    /// The folder holding the file ("" at the remote root).
    var folder: String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    var fileName: String { path.split(separator: "/").last.map(String.init) ?? path }

    /// Changes whenever the remote file does; an unchanged version means the
    /// tags need not be read again.
    var version: String { MusicTrack.version(size: size, modified: modified) }

    static func version(size: Int64, modified: Date?) -> String {
        "\(size)|\(Int64((modified?.timeIntervalSince1970 ?? 0).rounded()))"
    }

    var hasArtwork: Bool { artworkOffset != nil && (artworkLength ?? 0) > 0 }
}

// MARK: - Album / Artist

nonisolated struct MusicAlbum: Hashable, Identifiable, Sendable {
    var id: String
    var title: String
    /// The album artist shown under the title.
    var artist: String
    var artistID: String
    var year: Int?
    /// Disc, then track, then title order.
    var tracks: [MusicTrack]

    var duration: Double { tracks.reduce(0) { $0 + ($1.duration ?? 0) } }
    var discCount: Int { Set(tracks.map { $0.discNumber ?? 1 }).count }
    /// The first track that carries a cover.
    var artworkTrack: MusicTrack? { tracks.first(where: \.hasArtwork) }
}

nonisolated struct MusicArtist: Hashable, Identifiable, Sendable {
    var id: String
    var name: String
    /// Oldest first; undated albums last, by title.
    var albums: [MusicAlbum]

    var trackCount: Int { albums.reduce(0) { $0 + $1.tracks.count } }
}

// MARK: - Grouped library

nonisolated struct MusicLibraryIndex: Sendable {
    /// By title.
    var songs: [MusicTrack] = []
    /// By title.
    var albums: [MusicAlbum] = []
    /// By name.
    var artists: [MusicArtist] = []

    static let empty = MusicLibraryIndex()

    var isEmpty: Bool { songs.isEmpty }

    func album(id: String) -> MusicAlbum? { albums.first { $0.id == id } }
    func artist(id: String) -> MusicArtist? { artists.first { $0.id == id } }
    func album(containing track: MusicTrack) -> MusicAlbum? {
        albums.first { $0.tracks.contains { $0.id == track.id } }
    }

    /// Case- and diacritic-insensitive match on title, artist and album.
    func search(_ query: String) -> MusicLibraryIndex {
        let needle = MusicLibraryGrouping.normalized(query)
        guard !needle.isEmpty else { return self }
        func hit(_ text: String?) -> Bool {
            guard let text else { return false }
            return MusicLibraryGrouping.normalized(text).contains(needle)
        }
        var result = MusicLibraryIndex()
        result.songs = songs.filter { hit($0.title) || hit($0.artist) || hit($0.album) }
        result.albums = albums.filter { hit($0.title) || hit($0.artist) }
        result.artists = artists.filter { hit($0.name) }
        return result
    }
}

// MARK: - Grouping

nonisolated enum MusicLibraryGrouping {
    static let unknownArtist = "Unknown Artist"
    static let unknownAlbum = "Unknown Album"
    static let variousArtists = "Various Artists"

    /// Folds case, diacritics and runs of whitespace so "Beyoncé" and
    /// "beyonce " land in the same group.
    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// Sort key that ignores a leading article, so "The Beatles" files under B.
    static func sortKey(_ text: String) -> String {
        let folded = normalized(text)
        for article in ["the ", "a ", "an "] where folded.hasPrefix(article) && folded.count > article.count {
            return String(folded.dropFirst(article.count))
        }
        return folded
    }

    static func ordered(_ a: String, _ b: String) -> Bool {
        let left = sortKey(a), right = sortKey(b)
        let result = left.compare(right, options: [.numeric])
        return result == .orderedSame ? a < b : result == .orderedAscending
    }

    static func build(_ tracks: [MusicTrack]) -> MusicLibraryIndex {
        guard !tracks.isEmpty else { return .empty }

        // 1. Decide each track's album artist.
        //
        // A tagged album artist always wins. Without one, the tracks that share
        // an album title inside one folder are looked at together: a flagged
        // compilation, or a set where no single artist has more than half the
        // tracks, is "Various Artists"; otherwise the majority artist owns the
        // album, so one guest track ("feat. …") cannot split it in two.
        var untagged: [String: [Int]] = [:]
        for (index, track) in tracks.enumerated() where clean(track.albumArtist) == nil {
            let key = normalized(track.folder) + "\u{1}" + normalized(clean(track.album) ?? unknownAlbum)
            untagged[key, default: []].append(index)
        }
        var albumArtists = tracks.map { clean($0.albumArtist) ?? "" }
        for indices in untagged.values {
            var counts: [String: (name: String, count: Int)] = [:]
            var compilation = false
            for index in indices {
                if tracks[index].isCompilation { compilation = true }
                let name = clean(tracks[index].artist) ?? unknownArtist
                let key = normalized(name)
                counts[key] = (counts[key]?.name ?? name, (counts[key]?.count ?? 0) + 1)
            }
            let top = counts.values.max { $0.count == $1.count ? $0.name > $1.name : $0.count < $1.count }
            let resolved: String
            if compilation {
                resolved = variousArtists
            } else if counts.count == 1 || (top.map { $0.count * 2 > indices.count } ?? false) {
                resolved = top?.name ?? unknownArtist
            } else {
                resolved = variousArtists
            }
            for index in indices { albumArtists[index] = resolved }
        }

        // 2. Group into albums by (album artist, album title).
        struct Bucket { var title: String; var artist: String; var tracks: [MusicTrack] }
        var buckets: [String: Bucket] = [:]
        var bucketOrder: [String] = []
        for (index, track) in tracks.enumerated() {
            let title = clean(track.album) ?? unknownAlbum
            let artist = albumArtists[index].isEmpty ? unknownArtist : albumArtists[index]
            let key = normalized(artist) + "\u{1}" + normalized(title)
            if buckets[key] == nil {
                buckets[key] = Bucket(title: title, artist: artist, tracks: [])
                bucketOrder.append(key)
            }
            buckets[key]?.tracks.append(track)
        }

        var albums: [MusicAlbum] = bucketOrder.compactMap { key in
            guard let bucket = buckets[key] else { return nil }
            let sorted = bucket.tracks.sorted(by: albumOrder)
            let years = sorted.compactMap(\.year)
            return MusicAlbum(id: key, title: bucket.title, artist: bucket.artist,
                              artistID: normalized(bucket.artist),
                              year: years.isEmpty ? nil : mostCommon(years),
                              tracks: sorted)
        }
        albums.sort { ordered($0.title, $1.title) || ($0.title == $1.title && ordered($0.artist, $1.artist)) }

        // 3. Artists are album artists.
        var byArtist: [String: MusicArtist] = [:]
        for album in albums {
            byArtist[album.artistID, default: MusicArtist(id: album.artistID, name: album.artist, albums: [])]
                .albums.append(album)
        }
        var artists = byArtist.values.map { artist -> MusicArtist in
            var artist = artist
            artist.albums.sort { left, right in
                switch (left.year, right.year) {
                case let (a?, b?) where a != b: return a < b
                case (_?, nil): return true
                case (nil, _?): return false
                default: return ordered(left.title, right.title)
                }
            }
            return artist
        }
        artists.sort { ordered($0.name, $1.name) }

        var index = MusicLibraryIndex()
        index.songs = tracks.sorted { ordered($0.title, $1.title) || ($0.title == $1.title && $0.id < $1.id) }
        index.albums = albums
        index.artists = artists
        return index
    }

    /// Disc, then track number (unnumbered last), then title.
    static func albumOrder(_ a: MusicTrack, _ b: MusicTrack) -> Bool {
        let discA = a.discNumber ?? 1, discB = b.discNumber ?? 1
        if discA != discB { return discA < discB }
        switch (a.trackNumber, b.trackNumber) {
        case let (x?, y?) where x != y: return x < y
        case (_?, nil): return true
        case (nil, _?): return false
        default:
            if a.title != b.title { return ordered(a.title, b.title) }
            return a.id < b.id
        }
    }

    private static func clean(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func mostCommon(_ values: [Int]) -> Int? {
        var counts: [Int: Int] = [:]
        for value in values { counts[value, default: 0] += 1 }
        return counts.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }?.key
    }
}

// MARK: - Path fallback

/// What a file's location says about it when its tags do not:
/// `Artist/Album/03 - Title.mp3`, with an optional `Disc 2` level.
nonisolated enum MusicPathFallback {
    struct Guess: Equatable {
        var title: String
        var artist: String?
        var album: String?
        var trackNumber: Int?
        var discNumber: Int?
    }

    /// `relativePath` is the file's path below the chosen music folder.
    static func guess(relativePath: String) -> Guess {
        var components = relativePath.split(separator: "/").map(String.init)
        let file = components.popLast() ?? relativePath
        var stem = file
        if let dot = stem.lastIndex(of: "."), dot != stem.startIndex { stem = String(stem[..<dot]) }
        stem = stem.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)

        var guess = Guess(title: stem.isEmpty ? file : stem)
        if let numbered = leadingNumbers(stem) {
            guess.discNumber = numbered.disc
            guess.trackNumber = numbered.track
            guess.title = numbered.rest
        }

        if let last = components.last, let disc = discFolderNumber(last) {
            if guess.discNumber == nil { guess.discNumber = disc }
            components.removeLast()
        }
        if let album = components.popLast() { guess.album = album }
        if let artist = components.popLast() { guess.artist = artist }
        return guess
    }

    /// "03 Title", "03 - Title", "03. Title", "2-03 Title" → numbers + rest.
    static func leadingNumbers(_ stem: String) -> (disc: Int?, track: Int, rest: String)? {
        let characters = Array(stem)
        var i = 0
        func digits() -> Int? {
            let start = i
            while i < characters.count, characters[i].isASCII, characters[i].isNumber, i - start < 3 { i += 1 }
            guard i > start else { return nil }
            return Int(String(characters[start..<i]))
        }
        guard let first = digits() else { return nil }
        var disc: Int?
        var track = first
        if i < characters.count, characters[i] == "-" || characters[i] == ".",
           i + 1 < characters.count, characters[i + 1].isASCII, characters[i + 1].isNumber, first < 10 {
            let mark = i
            i += 1
            if let second = digits() {
                disc = first
                track = second
            } else {
                i = mark
            }
        }
        // A separator must follow, or the digits are part of the title ("1979").
        guard i < characters.count, characters[i] == " " || characters[i] == "-" || characters[i] == "." else { return nil }
        while i < characters.count, characters[i] == " " || characters[i] == "-" || characters[i] == "." { i += 1 }
        let rest = String(characters[i...]).trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty, track > 0 else { return nil }
        return (disc, track, rest)
    }

    /// "CD1", "Disc 2", "disk_3" → the number.
    static func discFolderNumber(_ name: String) -> Int? {
        let lowered = name.lowercased()
        for prefix in ["disc", "disk", "cd"] where lowered.hasPrefix(prefix) {
            let rest = lowered.dropFirst(prefix.count).trimmingCharacters(in: CharacterSet(charactersIn: " _-"))
            if let number = Int(rest), number > 0, number < 100 { return number }
        }
        return nil
    }
}

// MARK: - Formats

nonisolated enum MusicFormats {
    /// Extensions the scanner indexes. Tags are read from MP3, MP4-family,
    /// FLAC and Ogg files; the rest are listed by file and folder name.
    static let extensions: Set<String> = [
        "mp3", "m4a", "m4b", "aac", "alac", "flac", "ogg", "oga", "opus", "wav", "aiff", "aif", "caf",
    ]

    static func isMusicFile(_ name: String) -> Bool {
        guard !name.hasPrefix("."), let dot = name.lastIndex(of: ".") else { return false }
        return extensions.contains(name[name.index(after: dot)...].lowercased())
    }
}

// MARK: - Apple Watch

#if !os(tvOS)
extension MusicTrack {
    /// A synced watch song as a library track. Its id is the manifest entry's
    /// id, so a grouped track maps straight back to the entry to play.
    init(watchEntry entry: WatchManifestEntry) {
        let guess = MusicPathFallback.guess(relativePath: entry.relativePath ?? entry.name)
        let tags = entry.music
        let taggedTitle = tags?.title.flatMap { $0.isEmpty ? nil : $0 }
        self.init(
            id: entry.id,
            remote: entry.remote,
            path: entry.path,
            title: taggedTitle ?? guess.title,
            artist: tags?.artist ?? tags?.albumArtist ?? guess.artist,
            album: tags?.album ?? guess.album,
            albumArtist: tags?.albumArtist,
            genre: nil,
            trackNumber: tags?.trackNumber ?? (taggedTitle != nil ? nil : guess.trackNumber),
            discNumber: tags?.discNumber ?? guess.discNumber,
            year: tags?.year,
            duration: entry.durationSeconds,
            isCompilation: tags?.isCompilation ?? false,
            size: entry.originalBytes,
            modified: entry.sourceModified.map { Date(timeIntervalSince1970: $0) },
            tagsRead: tags != nil)
    }
}

/// The watch's music library: the synced audio items grouped like the phone's,
/// with the way back from a grouped track to the item the player needs.
nonisolated struct WatchMusicLibrary: Sendable {
    let index: MusicLibraryIndex
    private let entriesByID: [String: WatchManifestEntry]

    init(entries: [WatchManifestEntry]) {
        let audio = entries.filter { $0.kind == .audio }
        var byID: [String: WatchManifestEntry] = [:]
        for entry in audio { byID[entry.id] = entry }
        entriesByID = byID
        index = MusicLibraryGrouping.build(audio.map(MusicTrack.init(watchEntry:)))
    }

    var isEmpty: Bool { index.isEmpty }

    /// The playable items for `tracks`, in the same order.
    func entries(for tracks: [MusicTrack]) -> [WatchManifestEntry] {
        tracks.compactMap { entriesByID[$0.id] }
    }

    func entry(for track: MusicTrack) -> WatchManifestEntry? { entriesByID[track.id] }

    /// The small cover carried by the first of the album's songs that has one.
    func coverData(for album: MusicAlbum) -> Data? {
        for track in album.tracks {
            if let data = entriesByID[track.id]?.thumbnail { return data }
        }
        return nil
    }
}

/// Cuts the phone's playlists down to what is on the watch.
enum WatchMusicPlaylists {
    /// - Parameters:
    ///   - playlists: name and songs of each playlist, in the order to show.
    ///   - entries: the items the manifest is about to list.
    /// A playlist with none of its songs on the watch is left out.
    static func build(_ playlists: [(id: String, name: String, tracks: [MusicTrack], automatic: Bool)],
                      entries: [WatchManifestEntry]) -> [WatchPlaylist] {
        let synced = Set(entries.filter { $0.kind == .audio }.map(\.id))
        return playlists.compactMap { playlist in
            let ids = playlist.tracks
                .map { WatchManifestEntry.itemID(remote: $0.remote, path: $0.path) }
                .filter { synced.contains($0) }
            guard !ids.isEmpty else { return nil }
            return WatchPlaylist(id: playlist.id, name: playlist.name, itemIDs: ids,
                                 isAutomatic: playlist.automatic ? true : nil)
        }
    }

    /// The playable items of a playlist among `entries` (hidden ones the
    /// caller already removed simply drop out), in playlist order.
    static func entries(of playlist: WatchPlaylist, in entries: [WatchManifestEntry]) -> [WatchManifestEntry] {
        var byID: [String: WatchManifestEntry] = [:]
        for entry in entries { byID[entry.id] = entry }
        return playlist.itemIDs.compactMap { byID[$0] }
    }
}
#endif
