//
//  MusicPlaylistFormats.swift
//  Enter Space
//
//  The two playlist file formats the Music library speaks, as pure parsing
//  and writing with no knowledge of the library itself:
//
//  - M3U / M3U8 (extended M3U): the near-universal plain-text playlist. Read
//    from anywhere, and the only format written, so a playlist made here opens
//    in VLC, foobar2000, Navidrome, Jellyfin, Plex, Rockbox and the like.
//  - iTunes Library XML: what Apple's Music app exports (File > Library >
//    Export Library…, or Export Playlist… as XML). Read only.
//
//  Both yield `MusicPlaylistEntry` values — a file location plus whatever the
//  file says about the song — which the library then matches to its own tracks.
//
//  `nonisolated` throughout: this folder also compiles into the tvOS target,
//  whose default isolation is the main actor.
//

import Foundation

/// One song as a playlist file describes it.
nonisolated struct MusicPlaylistEntry: Equatable, Sendable {
    /// The location as written, with "/" separators and percent-escapes
    /// decoded: relative ("../Artist/Album/01.mp3") or absolute.
    var path: String
    var title: String?
    var artist: String?
    var album: String?
    /// Seconds.
    var duration: Double?

    init(path: String, title: String? = nil, artist: String? = nil, album: String? = nil, duration: Double? = nil) {
        self.path = path
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
    }
}

nonisolated struct MusicImportedPlaylist: Equatable, Sendable {
    var name: String
    var entries: [MusicPlaylistEntry]
}

// MARK: - M3U

nonisolated enum M3UPlaylist {
    static let fileExtensions: Set<String> = ["m3u", "m3u8"]

    static func isPlaylistFile(_ name: String) -> Bool {
        guard !name.hasPrefix("."), let dot = name.lastIndex(of: ".") else { return false }
        return fileExtensions.contains(name[name.index(after: dot)...].lowercased())
    }

    /// `.m3u8` is UTF-8 by definition; a plain `.m3u` is whatever its author's
    /// machine used, so fall back to Latin-1 when it is not valid UTF-8.
    static func decode(_ data: Data) -> String {
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        return String(data: bytes, encoding: .utf8) ?? String(data: bytes, encoding: .isoLatin1) ?? ""
    }

    static func parse(_ data: Data) -> [MusicPlaylistEntry] { parse(decode(data)) }

    static func parse(_ text: String) -> [MusicPlaylistEntry] {
        var entries: [MusicPlaylistEntry] = []
        var pending: (duration: Double?, artist: String?, title: String?)?
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#") {
                if line.uppercased().hasPrefix("#EXTINF:") {
                    pending = parseInfo(String(line.dropFirst(8)))
                }
                continue
            }
            guard let path = normalizeLocation(line) else { pending = nil; continue }
            entries.append(MusicPlaylistEntry(path: path, title: pending?.title, artist: pending?.artist,
                                              duration: pending?.duration))
            pending = nil
        }
        return entries
    }

    /// "#EXTINF:215,Artist - Title" (attributes before the comma are ignored).
    private static func parseInfo(_ body: String) -> (duration: Double?, artist: String?, title: String?) {
        guard let comma = body.firstIndex(of: ",") else { return (nil, nil, nil) }
        let head = body[..<comma].split(separator: " ").first.map(String.init) ?? ""
        let seconds = Double(head).flatMap { $0 > 0 ? $0 : nil }
        let display = body[body.index(after: comma)...].trimmingCharacters(in: .whitespaces)
        guard !display.isEmpty else { return (seconds, nil, nil) }
        if let dash = display.range(of: " - ") {
            let artist = display[..<dash.lowerBound].trimmingCharacters(in: .whitespaces)
            let title = display[dash.upperBound...].trimmingCharacters(in: .whitespaces)
            if !artist.isEmpty, !title.isEmpty { return (seconds, artist, title) }
        }
        return (seconds, nil, display)
    }

    /// File URLs, Windows separators and drive letters become plain
    /// "/"-separated paths. Network streams are not library songs: nil.
    static func normalizeLocation(_ raw: String) -> String? {
        var location = raw
        let lowered = location.lowercased()
        if lowered.hasPrefix("file://") {
            guard let url = URL(string: location) else { return nil }
            location = url.path
        } else if let scheme = lowered.range(of: "://"), lowered[..<scheme.lowerBound].allSatisfy({ $0.isLetter }) {
            return nil
        }
        location = location.replacingOccurrences(of: "\\", with: "/")
        // "C:/Music/…" → "/Music/…"
        let characters = Array(location)
        if characters.count > 2, characters[0].isLetter, characters[1] == ":", characters[2] == "/" {
            location = String(characters[2...])
        }
        while location.contains("//") { location = location.replacingOccurrences(of: "//", with: "/") }
        return location.isEmpty ? nil : location
    }

    /// Writes an extended M3U8. Paths are taken as given (the caller makes
    /// them relative to where the file will live).
    static func serialize(_ entries: [MusicPlaylistEntry]) -> String {
        var lines = ["#EXTM3U"]
        for entry in entries {
            let seconds = entry.duration.map { Int($0.rounded()) } ?? -1
            let display = [entry.artist, entry.title].compactMap { $0 }.joined(separator: " - ")
                .replacingOccurrences(of: "\n", with: " ")
            if !display.isEmpty { lines.append("#EXTINF:\(seconds),\(display)") }
            lines.append(entry.path)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// `path` as seen from `folder`, both "/"-separated and on the same remote:
    /// ("Music/Rock/a.mp3", from "Music/Playlists") → "../Rock/a.mp3".
    static func relativePath(of path: String, fromFolder folder: String) -> String {
        let target = path.split(separator: "/").map(String.init)
        let base = folder.split(separator: "/").map(String.init)
        var shared = 0
        while shared < min(target.count - 1, base.count), target[shared] == base[shared] { shared += 1 }
        let ups = Array(repeating: "..", count: base.count - shared)
        return (ups + target[shared...]).joined(separator: "/")
    }

    /// Resolves a relative entry against the playlist file's folder,
    /// collapsing "." and "..". Absolute entries come back unchanged.
    static func resolve(_ entryPath: String, relativeToFolder folder: String) -> String {
        guard !entryPath.hasPrefix("/") else { return entryPath }
        var parts = folder.split(separator: "/").map(String.init)
        for component in entryPath.split(separator: "/") {
            switch component {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(String(component))
            }
        }
        return parts.joined(separator: "/")
    }
}

// MARK: - iTunes Library XML

nonisolated enum ITunesLibraryXML {
    /// The user's own playlists in an exported library (or single-playlist)
    /// file. The built-in lists — Library, Music, Downloaded, folders — are
    /// left out. Returns nil when the data is not an iTunes library plist.
    static func playlists(from data: Data) -> [MusicImportedPlaylist]? {
        guard let root = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let tracks = root["Tracks"] as? [String: Any],
              let lists = root["Playlists"] as? [[String: Any]] else { return nil }

        var entriesByID: [Int: MusicPlaylistEntry] = [:]
        for (key, value) in tracks {
            guard let id = Int(key), let track = value as? [String: Any] else { continue }
            guard let location = track["Location"] as? String,
                  let path = M3UPlaylist.normalizeLocation(location) else { continue }
            let milliseconds = (track["Total Time"] as? NSNumber)?.doubleValue
            entriesByID[id] = MusicPlaylistEntry(
                path: path,
                title: track["Name"] as? String,
                artist: (track["Artist"] as? String) ?? (track["Album Artist"] as? String),
                album: track["Album"] as? String,
                duration: milliseconds.map { $0 / 1000 })
        }

        var result: [MusicImportedPlaylist] = []
        for list in lists {
            guard let name = list["Name"] as? String, !name.isEmpty else { continue }
            if list["Master"] as? Bool == true || list["Folder"] as? Bool == true { continue }
            if list["Distinguished Kind"] != nil { continue }
            let items = (list["Playlist Items"] as? [[String: Any]]) ?? []
            let entries = items.compactMap { item -> MusicPlaylistEntry? in
                guard let id = (item["Track ID"] as? NSNumber)?.intValue else { return nil }
                return entriesByID[id]
            }
            guard !entries.isEmpty else { continue }
            result.append(MusicImportedPlaylist(name: name, entries: entries))
        }
        return result
    }
}
