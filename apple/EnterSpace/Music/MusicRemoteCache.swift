//
//  MusicRemoteCache.swift
//  Enter Space
//
//  The Music library's adoption of the `.enterspace/` remote slice cache
//  (`RemoteSliceCache`, namespace "music"), the same mechanism Photos and
//  Theater use: after a scan the library publishes its songs, playlists and
//  album covers to a hidden `.enterspace/music/` folder inside each music
//  folder, and every device pulls and merges it. A second device then shows
//  the whole library after one listing — no tags to read, no covers to fetch.
//
//  LAYOUT (per music folder): <folder>/.enterspace/music/
//      manifest.json   MusicCacheManifest
//      manifest.meta   {schemaVersion, generation} probe
//      thumbs/<id>.jpg album covers, keyed by the digest of the album id
//
//  Everything in the manifest is relative to the music folder: remotes carry
//  different names on different devices, so each device rebuilds full paths
//  and track ids against its own.
//

import CryptoKit
import Foundation

nonisolated enum MusicCacheSchema {
    static let version = 1
    static let namespace = "music"
}

/// A song as published: `MusicTrack` minus everything device-specific.
nonisolated struct MusicCacheTrack: Codable, Sendable {
    /// Path below the music folder.
    var path: String
    var title: String
    var artist: String?
    var album: String?
    var albumArtist: String?
    var genre: String?
    var trackNumber: Int?
    var discNumber: Int?
    var year: Int?
    var duration: Double?
    var isCompilation: Bool?
    var size: Int64
    var modified: Double?
    var artworkOffset: Int64?
    var artworkLength: Int?
}

nonisolated struct MusicCachePlaylist: Codable, Sendable {
    var id: String
    var name: String
    /// Paths below the music folder. Songs that live in another music folder
    /// are not listed here.
    var tracks: [String]
    var modified: Double
    var isDeleted: Bool?
}

nonisolated struct MusicCacheManifest: Codable, Sendable {
    var schemaVersion: Int
    var generation: Int64
    var publishedAt: Date
    var tracks: [MusicCacheTrack]
    var playlists: [MusicCachePlaylist]
}

/// Default-on switch for the Music publish/pull, beside Theater's. The global
/// "Sync Library Index to Storage Locations" switch turns all of them off.
nonisolated enum MusicRemoteCachePreferences {
    private static let key = "musicRemoteCacheEnabled"
    private static var defaults: UserDefaults { UserDefaults(suiteName: ESAppGroup.id) ?? .standard }

    static var enabled: Bool {
        get { defaults.object(forKey: key) == nil ? true : defaults.bool(forKey: key) }
        set { defaults.set(newValue, forKey: key) }
    }
}

/// Supplies an album cover JPEG for publishing, by album id.
nonisolated private struct MusicCoverThumbnailSource: RemoteThumbnailSource {
    let cover: @Sendable (_ albumID: String) async -> Data?

    func thumbnailJPEG(itemID: String, remote: String, path: String) async -> Data? {
        await cover(path)
    }
}

nonisolated struct MusicRemoteCache: Sendable {
    private let core: RemoteSliceCache

    /// - Parameters:
    ///   - mirrorKey: encrypts the local mirror of pulled covers at rest.
    ///   - cover: the publisher's cover for an album id (nil when it has none).
    init(mirrorKey: SymmetricKey,
         mirrorDirectory: URL = MusicRemoteCache.defaultMirrorDirectory(),
         transport: RemoteIndexTransport = RcloneRemoteIndexTransport(),
         cover: @escaping @Sendable (_ albumID: String) async -> Data?) {
        let mirror = RemoteThumbnailMirror(directory: mirrorDirectory, crypto: RemoteCacheCrypto(key: mirrorKey))
        core = RemoteSliceCache(namespace: MusicCacheSchema.namespace, schemaVersion: MusicCacheSchema.version,
                                transport: transport,
                                thumbnailSource: MusicCoverThumbnailSource(cover: cover), mirror: mirror)
    }

    static func defaultMirrorDirectory() -> URL {
        #if os(tvOS)
        return TVStorage.url(.musicThumbs)
        #else
        let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)?
            .appendingPathComponent("Library/Caches", isDirectory: true)
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("MusicRemoteThumbs", isDirectory: true)
        #endif
    }

    /// HKDF subkey off the stable music-index key. Nil when that key cannot be
    /// read: the remote cache is simply unavailable this launch.
    static func resolveMirrorKey() async -> SymmetricKey? {
        let kek = await MainActor.run { StableLocalDBKEK.value(for: .musicIndex) }
        guard let seed = Data(base64Encoded: kek) ?? kek.data(using: .utf8), !seed.isEmpty else { return nil }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: seed),
                                      info: Data("enter-space-music-remote-mirror-v1".utf8), outputByteCount: 32)
    }

    static func thumbID(forAlbum albumID: String) -> String { MusicIndexStore.digest(albumID) }

    // MARK: Publish / pull

    func schedulePublish(source: MusicSource, slice: RemoteCacheSlice) async {
        guard MusicRemoteCachePreferences.enabled else { return }
        await core.schedulePublish(sourceKey: source.id, remote: source.remote, sourcePath: source.path) { slice }
    }

    /// Immediate publish (tests, and nothing else: scans use the debounced one).
    func publishNow(source: MusicSource, slice: RemoteCacheSlice) async {
        guard MusicRemoteCachePreferences.enabled else { return }
        await core.publishNow(sourceKey: source.id, remote: source.remote, sourcePath: source.path) { slice }
    }

    @discardableResult
    func pull(source: MusicSource,
              apply: @Sendable (Data) async throws -> (merged: Int, generation: Int64)) async -> Int {
        guard MusicRemoteCachePreferences.enabled else { return 0 }
        return await core.pull(sourceKey: source.id, remote: source.remote, sourcePath: source.path, apply: apply)
    }

    /// A published cover, from the local mirror or the remote.
    func cover(forAlbum albumID: String, source: MusicSource) async -> Data? {
        guard MusicRemoteCachePreferences.enabled else { return nil }
        return await core.thumbnail(stableID: Self.thumbID(forAlbum: albumID),
                                    remote: source.remote, sourcePath: source.path)
    }

    // MARK: Manifest <-> library

    /// Builds the slice for one music folder. Pure, so it can run off the main actor.
    static func makeSlice(source: MusicSource, tracks: [MusicTrack], playlists: [MusicPlaylist],
                          albums: [MusicAlbum]) -> RemoteCacheSlice? {
        let root = MusicScanner.normalize(source.path)
        func relative(_ path: String) -> String? {
            if root.isEmpty { return path }
            guard path.hasPrefix(root + "/") else { return nil }
            return String(path.dropFirst(root.count + 1))
        }
        var relativeByID: [String: String] = [:]
        var published: [MusicCacheTrack] = []
        for track in tracks.sorted(by: { $0.path < $1.path }) where track.tagsRead {
            guard let path = relative(track.path) else { continue }
            relativeByID[track.id] = path
            published.append(MusicCacheTrack(
                path: path, title: track.title, artist: track.artist, album: track.album,
                albumArtist: track.albumArtist, genre: track.genre, trackNumber: track.trackNumber,
                discNumber: track.discNumber, year: track.year, duration: track.duration,
                isCompilation: track.isCompilation ? true : nil, size: track.size,
                modified: track.modified?.timeIntervalSince1970,
                artworkOffset: track.artworkOffset, artworkLength: track.artworkLength))
        }
        // An app-made playlist rides with the folder its first song lives in.
        var lists: [MusicCachePlaylist] = []
        for playlist in playlists.sorted(by: { $0.id < $1.id }) where playlist.isEditable {
            if !playlist.isDeleted {
                guard let first = playlist.trackIDs.first, relativeByID[first] != nil else { continue }
            }
            lists.append(MusicCachePlaylist(
                id: playlist.id, name: playlist.name,
                tracks: playlist.isDeleted ? [] : playlist.trackIDs.compactMap { relativeByID[$0] },
                modified: playlist.modified.timeIntervalSince1970,
                isDeleted: playlist.isDeleted ? true : nil))
        }

        // The generation is a hash of the content, so an unchanged library
        // publishes (and pulls) as a no-op.
        var hasher = SHA256()
        for track in published {
            // Every tag a Fix Tags edit can change is part of the hash, or an edit
            // that touched only the genre, year, numbers or cover would leave the
            // generation as it was and the user's other devices would not pull it.
            hasher.update(data: Data("\(track.path)|\(track.size)|\(track.modified ?? 0)|\(track.title)|\(track.artist ?? "")|\(track.album ?? "")|\(track.albumArtist ?? "")|\(track.genre ?? "")|\(track.year ?? 0)|\(track.trackNumber ?? 0)|\(track.discNumber ?? 0)|\(track.artworkLength ?? 0)\n".utf8))
        }
        for list in lists {
            hasher.update(data: Data("P|\(list.id)|\(list.name)|\(list.modified)|\(list.isDeleted ?? false)|\(list.tracks.joined(separator: "\u{1}"))\n".utf8))
        }
        let digest = Array(hasher.finalize().prefix(8))
        let generation = digest.reduce(Int64(0)) { ($0 << 8) | Int64($1) } & Int64.max

        let manifest = MusicCacheManifest(schemaVersion: MusicCacheSchema.version, generation: generation,
                                          publishedAt: Date(), tracks: published, playlists: lists)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let body = try? encoder.encode(manifest) else { return nil }
        let inSource = Set(relativeByID.keys)
        let thumbs = albums
            .filter { album in album.tracks.contains { inSource.contains($0.id) && $0.hasArtwork } }
            .map { RemoteCacheThumbRef(id: thumbID(forAlbum: $0.id), remote: source.remote, path: $0.id) }
        return RemoteCacheSlice(generation: generation, isEmpty: published.isEmpty && lists.isEmpty,
                                body: body, thumbs: thumbs)
    }

    /// A published song as a track of `source` on this device.
    static func track(from cached: MusicCacheTrack, source: MusicSource) -> MusicTrack {
        let path = MusicScanner.join(source.path, cached.path)
        return MusicTrack(
            id: MusicTrack.makeID(remote: source.remote, path: path), remote: source.remote, path: path,
            title: cached.title, artist: cached.artist, album: cached.album, albumArtist: cached.albumArtist,
            genre: cached.genre, trackNumber: cached.trackNumber, discNumber: cached.discNumber,
            year: cached.year, duration: cached.duration, isCompilation: cached.isCompilation ?? false,
            size: cached.size, modified: cached.modified.map { Date(timeIntervalSince1970: $0) },
            artworkOffset: cached.artworkOffset, artworkLength: cached.artworkLength, tagsRead: true)
    }

    static func playlist(from cached: MusicCachePlaylist, source: MusicSource) -> MusicPlaylist {
        MusicPlaylist(
            id: cached.id, name: cached.name,
            trackIDs: cached.tracks.map {
                MusicTrack.makeID(remote: source.remote, path: MusicScanner.join(source.path, $0))
            },
            modified: Date(timeIntervalSince1970: cached.modified), isDeleted: cached.isDeleted ?? false)
    }
}
