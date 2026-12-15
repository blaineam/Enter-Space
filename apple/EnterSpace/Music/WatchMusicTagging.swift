//
//  WatchMusicTagging.swift
//  Enter Space
//
//  Reads a song's embedded tags and cover from the local original while it is
//  being prepared for Apple Watch. The watch receives a re-encoded AAC copy
//  that keeps neither, so they travel in the sealed sync manifest instead and
//  the watch can sort its music by artist and album.
//

import Foundation

enum WatchMusicTagging {
    /// Longest edge of the cover sent to the watch, in pixels (matches the
    /// photo and video posters already carried in the manifest).
    static let coverPixels = 160
    /// Embedded covers larger than this are left behind.
    static let coverByteLimit = 16 * 1024 * 1024

    /// Never throws: a song whose tags cannot be read still syncs, and the
    /// watch files it by name.
    static func read(_ file: URL) async -> (tags: WatchMusicTags?, cover: Data?) {
        let size = ((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { return (nil, nil) }
        let source = MusicByteSource(size: size) { offset, length in
            try bytes(of: file, offset: offset, length: length)
        }
        guard let read = try? await MusicTagReader.read(source) else { return (nil, nil) }

        var tags: WatchMusicTags?
        if read.title != nil || read.artist != nil || read.album != nil || read.albumArtist != nil {
            tags = WatchMusicTags(
                title: read.title, artist: read.artist, album: read.album, albumArtist: read.albumArtist,
                trackNumber: read.trackNumber, discNumber: read.discNumber, year: read.year,
                isCompilation: read.isCompilation ? true : nil)
        }
        var cover: Data?
        if let range = read.artwork, range.length <= coverByteLimit,
           let raw = try? bytes(of: file, offset: range.offset, length: range.length), raw.count == range.length {
            cover = MusicLibrary.thumbnail(raw, pixels: coverPixels)?.1
        }
        return (tags, cover)
    }

    private static func bytes(of file: URL, offset: Int64, length: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(max(offset, 0)))
        return try handle.read(upToCount: length) ?? Data()
    }
}
