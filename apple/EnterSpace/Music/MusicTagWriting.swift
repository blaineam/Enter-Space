//
//  MusicTagWriting.swift
//  EnterSpace
//
//  Writes tags into a music file, using the same Lathe writers Sami uses:
//  ID3v2 for MP3, iTunes atoms for M4A/MP4. Local files only — getting a file
//  down and the result back up safely is `MusicFileSwap`'s job.
//
//  An edit carries only the fields the user chose to change; everything else in
//  the file (and anything Lathe has no name for) is kept as it was read.
//

import Foundation
import LatheMeta

nonisolated struct MusicTagEdit: Equatable, Sendable {
    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var genre: String?
    var year: Int?
    var trackNumber: Int?
    var trackCount: Int?
    var discNumber: Int?
    var discCount: Int?
    /// Encoded image bytes (JPEG or PNG), embedded as the cover.
    var artwork: Data?
    /// External ids, e.g. `["musicbrainz": "…"]`.
    var identifiers: [String: String] = [:]

    var isEmpty: Bool { self == MusicTagEdit() }

    /// The edit that makes a file match one track of a looked-up release.
    static func from(match: MusicAlbumMatch, track: MusicMatchTrack, artwork: Data? = nil) -> MusicTagEdit {
        var edit = MusicTagEdit()
        edit.title = track.title
        edit.artist = track.artist ?? match.albumArtist
        edit.album = match.title
        edit.albumArtist = match.albumArtist
        edit.genre = match.genre
        edit.year = match.year
        edit.trackNumber = track.number
        edit.trackCount = match.tracks.filter { $0.disc == track.disc }.count
        edit.discNumber = track.disc
        edit.discCount = Set(match.tracks.map(\.disc)).count
        edit.artwork = artwork
        edit.identifiers[match.provider.rawValue] = match.providerID
        return edit
    }
}

nonisolated enum MusicTagWriter {

    enum WriteError: LocalizedError {
        case unsupportedFormat(String)
        var errorDescription: String? {
            switch self {
            case .unsupportedFormat(let ext):
                return "Tags can be written to MP3 and M4A files; .\(ext) is not supported yet."
            }
        }
    }

    static let writableExtensions: Set<String> = ["mp3", "m4a", "mp4", "m4b"]

    static func canWrite(_ path: String) -> Bool {
        writableExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// Folds `edit` into `existing`: a field the edit names replaces the file's;
    /// a field it leaves nil is kept.
    static func merged(_ existing: MediaMetadata, with edit: MusicTagEdit) -> MediaMetadata {
        var meta = existing
        if let title = edit.title { meta.title = title }
        if let artist = edit.artist { meta.creators = [artist] }
        if let genre = edit.genre { meta.genre = genre }
        if let year = edit.year {
            let calendar = Calendar(identifier: .gregorian)
            // Keep a fuller date already in the file when it is in the same year.
            if let current = meta.date,
               calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: current).year == year {
                // unchanged
            } else {
                var parts = DateComponents()
                parts.year = year
                parts.month = 1
                parts.day = 1
                parts.timeZone = TimeZone(identifier: "UTC")
                meta.date = calendar.date(from: parts)
            }
        }
        var track = meta.track ?? TrackInfo()
        if let album = edit.album { track.albumName = album }
        if let albumArtist = edit.albumArtist { track.albumArtist = albumArtist }
        if let number = edit.trackNumber { track.trackNumber = number }
        if let count = edit.trackCount { track.trackCount = count }
        if let disc = edit.discNumber { track.discNumber = disc }
        if let count = edit.discCount { track.discCount = count }
        if track != TrackInfo() { meta.track = track }
        if let data = edit.artwork, let art = Artwork(sniffing: data) { meta.artwork = [art] }
        for (key, value) in edit.identifiers { meta.identifiers[key] = value }
        return meta
    }

    /// Writes `source` to `destination` with the edit applied. `source` is never
    /// changed.
    static func apply(_ edit: MusicTagEdit, from source: URL, to destination: URL) async throws {
        guard writableExtensions.contains(source.pathExtension.lowercased()) else {
            throw WriteError.unsupportedFormat(source.pathExtension)
        }
        let existing = try await MetadataReader().read(source)
        let result = merged(existing, with: edit)
        try await MetadataWriter().write(result, to: source, writingTo: destination)
    }
}
