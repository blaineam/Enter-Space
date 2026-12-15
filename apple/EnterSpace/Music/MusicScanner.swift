//
//  MusicScanner.swift
//  Enter Space
//
//  Turns one chosen remote folder into `MusicTrack` rows: list it, keep the
//  audio files, and read each new or changed file's embedded tags through a
//  few ranged reads (`MusicTagReader`). Files whose size and modified time
//  match the existing index are carried over untouched, so a rescan of an
//  unchanged library costs one listing and no reads.
//
//  The listing and the byte source are injected (production: rclone; tests:
//  in-memory), which keeps the whole scan unit-testable.
//

import Foundation

nonisolated struct MusicSource: Codable, Equatable, Identifiable, Hashable, Sendable {
    var remote: String
    var path: String

    var id: String { remote + "\u{1F}" + path }

    var displayName: String {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.isEmpty ? remote : "\(remote) › \(trimmed)"
    }

    func contains(_ track: MusicTrack) -> Bool {
        containsPath(track.path, onRemote: track.remote)
    }

    func containsPath(_ candidate: String, onRemote candidateRemote: String) -> Bool {
        guard candidateRemote == remote else { return false }
        let root = MusicScanner.normalize(path)
        return root.isEmpty || candidate == root || candidate.hasPrefix(root + "/")
    }
}

/// A `.m3u` / `.m3u8` found while listing a music folder.
nonisolated struct MusicPlaylistFile: Equatable, Sendable {
    var remote: String
    /// Path from the remote root.
    var path: String
    var version: String

    var folder: String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    var name: String { path.split(separator: "/").last.map(String.init) ?? path }
}

nonisolated struct MusicScanner: Sendable {
    typealias ByteSourceFactory = @Sendable (_ remote: String, _ path: String, _ size: Int64) -> MusicByteSource

    let listing: TheaterSourceListing
    let byteSource: ByteSourceFactory
    /// Tag reads in flight at once. Kept low: the reads share the in-process
    /// range limiter with playback.
    var concurrentReads = 2

    static func normalize(_ path: String) -> String {
        path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func join(_ root: String, _ relative: String) -> String {
        let base = normalize(root)
        return base.isEmpty ? relative : base + "/" + relative
    }

    /// Scans `source`. `known` holds the tracks already indexed, by id.
    /// `progress` reports (songs handled, songs found) and may be called from
    /// any thread.
    /// `playlistFiles` receives the playlist files the listing turned up
    /// (the hidden `.enterspace` folder is never looked into).
    func scan(source: MusicSource, known: [String: MusicTrack],
              playlistFiles: (@Sendable ([MusicPlaylistFile]) -> Void)? = nil,
              progress: @escaping @Sendable (_ done: Int, _ total: Int) -> Void) async throws -> [MusicTrack] {
        let entries = try await listing.listRecursive(remote: source.remote, path: source.path)
            .filter { !$0.path.split(separator: "/").contains { $0.hasPrefix(".") } }
        if let playlistFiles {
            playlistFiles(entries.filter { !$0.isDirectory && $0.size > 0 && M3UPlaylist.isPlaylistFile($0.name) }.map {
                MusicPlaylistFile(remote: source.remote, path: Self.join(source.path, $0.path),
                                  version: MusicTrack.version(size: $0.size, modified: $0.modified))
            })
        }
        let files = entries.filter { !$0.isDirectory && $0.size > 0 && MusicFormats.isMusicFile($0.name) }
        let total = files.count
        progress(0, total)

        var results: [MusicTrack] = []
        results.reserveCapacity(total)
        var toRead: [TheaterListingEntry] = []
        for file in files {
            let fullPath = Self.join(source.path, file.path)
            let id = MusicTrack.makeID(remote: source.remote, path: fullPath)
            if let existing = known[id], existing.tagsRead,
               existing.version == MusicTrack.version(size: file.size, modified: file.modified) {
                results.append(existing)
            } else {
                toRead.append(file)
            }
        }
        progress(results.count, total)

        let remote = source.remote, root = source.path
        let factory = byteSource
        let carried = results.count
        var done = 0
        try await withThrowingTaskGroup(of: MusicTrack.self) { group in
            var iterator = toRead.makeIterator()
            func addNext() {
                guard let file = iterator.next() else { return }
                group.addTask {
                    try Task.checkCancellation()
                    let fullPath = Self.join(root, file.path)
                    var tags: MusicTags?
                    do {
                        tags = try await MusicTagReader.read(factory(remote, fullPath, file.size))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // Unreachable right now: index it by name, read it again next scan.
                        tags = nil
                    }
                    return Self.makeTrack(remote: remote, fullPath: fullPath, relativePath: file.path,
                                          size: file.size, modified: file.modified, tags: tags)
                }
            }
            for _ in 0..<max(1, concurrentReads) { addNext() }
            while let track = try await group.next() {
                results.append(track)
                done += 1
                progress(carried + done, total)
                addNext()
            }
        }
        return results
    }

    /// Combines what the tags say with what the path implies. `tags == nil`
    /// means they could not be fetched at all.
    static func makeTrack(remote: String, fullPath: String, relativePath: String,
                          size: Int64, modified: Date?, tags: MusicTags?) -> MusicTrack {
        let guess = MusicPathFallback.guess(relativePath: relativePath)
        let read = tags ?? MusicTags()
        // A file with real tags keeps its own numbering; the file name only
        // supplies numbers when the title also had to come from it.
        let titleFromTags = read.title != nil
        return MusicTrack(
            id: MusicTrack.makeID(remote: remote, path: fullPath),
            remote: remote,
            path: fullPath,
            title: read.title ?? guess.title,
            artist: read.artist ?? read.albumArtist ?? guess.artist,
            album: read.album ?? guess.album,
            albumArtist: read.albumArtist,
            genre: read.genre,
            trackNumber: read.trackNumber ?? (titleFromTags ? nil : guess.trackNumber),
            discNumber: read.discNumber ?? guess.discNumber,
            year: read.year,
            duration: read.duration,
            isCompilation: read.isCompilation,
            size: size,
            modified: modified,
            artworkOffset: read.artwork?.offset,
            artworkLength: read.artwork?.length,
            tagsRead: tags != nil)
    }
}
