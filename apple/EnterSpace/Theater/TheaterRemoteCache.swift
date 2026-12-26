//
//  TheaterRemoteCache.swift
//  Enter Space
//
//  Theater's adoption of the generic `.enterspace/` remote slice cache
//  (`RemoteSliceCache`, namespace "theater"): after a successful scan the
//  resolved library (entries + genre names + featured pick) is published to
//  a hidden `.enterspace/theater/` folder on every linked source, and every
//  device pulls + merges those manifests on `TheaterLibrary` init — so an
//  Apple TV (which benefits most: no keyboard for a TMDB key, slow scans)
//  renders the library a Mac scanned with zero rescanning and, thanks to the
//  published poster/backdrop thumbs, zero TMDB traffic.
//
//  LAYOUT (per source): <sourcePath>/.enterspace/theater/
//      manifest.json   TheaterCacheManifest (the FULL resolved pool — merge
//                      on pull unions by entry id, newer file-modified wins)
//      manifest.meta   {schemaVersion, generation} probe
//      thumbs/<id>.jpg poster (w342) + backdrop (w780) JPEGs, keyed by
//                      SHA256(tmdbPath|size) so names stay path-safe
//
//  Thumb publishing rides `ArtworkCache` fetch-through (the publisher
//  downloads any missing artwork from the TMDB CDN once); the pull side
//  seeds the SAME ArtworkCache so `TheaterPosterCard`/`TVTheaterPoster`
//  render pulled artwork without ever building a CDN URL.
//
//  Compiled into the iOS/macOS app AND the EnterSpaceTV target (membership
//  exception). Types are explicitly `nonisolated` where they must run off
//  the main actor — the tvOS target builds with
//  SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor.
//

import Foundation
import CryptoKit

// MARK: - Schema

/// Version + on-remote naming constants, kept in a `nonisolated` namespace so
/// the facade (nonisolated) can read them under tvOS's MainActor default.
nonisolated enum TheaterCacheSchema {
    /// Bump when `TheaterCacheManifest`'s shape changes incompatibly; pulls
    /// skip manifests stamped with a NEWER schema (published by a newer app).
    static let version = 1
    /// The on-remote namespace: `<sourcePath>/.enterspace/theater/`.
    static let namespace = "theater"
}

// MARK: - Manifest

/// The published slice body: the full resolved entry pool plus the shelf
/// metadata (`genreNames`, featured pick) a fresh device needs to rebuild
/// shelves without any TMDB round-trip. Left at default isolation because it
/// embeds `TheaterEntry` — encode/decode happens on the main actor inside
/// `TheaterLibrary`, which owns the pool anyway.
nonisolated struct TheaterCacheManifest: Codable {
    var schemaVersion: Int
    /// Stable hash of the (sorted, deterministically-encoded) entry pool —
    /// mirrors a scan generation so unchanged libraries publish/pull as no-ops.
    var generation: Int64
    var publishedAt: Date
    var entries: [TheaterEntry]
    /// TMDB genre id → display name, for the per-genre shelves.
    var genreNames: [Int: String]
    /// Entry id of the publisher's featured hero (a hint; the pull side only
    /// uses it when it has no featured pick of its own).
    var featuredID: String?
}

// MARK: - Preferences

/// Theater-scoped enablement for the `.enterspace/` publish/pull, parallel to
/// (and additive with) `RemoteIndexCachePreferences`: the global toggle kills
/// both features, this one just Theater. Default ON. App-group suite opened
/// directly so nonisolated code can read it on any target.
nonisolated enum TheaterRemoteCachePreferences {
    private static let key = "theaterRemoteCacheEnabled"

    private static var defaults: UserDefaults {
        UserDefaults(suiteName: ESAppGroup.id) ?? .standard
    }

    static var enabled: Bool {
        get {
            let d = defaults
            if d.object(forKey: key) == nil { return true } // default ON
            return d.bool(forKey: key)
        }
        set { defaults.set(newValue, forKey: key) }
    }
}

// MARK: - Artwork references

/// One TMDB image the cache publishes/seeds: the CDN-relative path plus the
/// size tier the UI renders it at (posters w342, backdrops w780).
nonisolated struct TheaterArtworkRef: Sendable, Hashable {
    var path: String
    var size: TMDBClient.ImageSize

    /// The remote thumb file name stem — SHA256(path|size) hex, so arbitrary
    /// TMDB paths become path-safe, collision-free names.
    var thumbID: String {
        let digest = SHA256.hash(data: Data((path + "|" + size.rawValue).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Round-trips through `RemoteCacheThumbRef.path` (an opaque string to
    /// the core) so the publish-side thumbnail source knows what to render.
    var encodedSourcePath: String { path + "\u{1F}" + size.rawValue }

    static func decode(sourcePath: String) -> TheaterArtworkRef? {
        let parts = sourcePath.components(separatedBy: "\u{1F}")
        guard parts.count == 2, let size = TMDBClient.ImageSize(rawValue: parts[1]) else {
            return nil
        }
        return TheaterArtworkRef(path: parts[0], size: size)
    }
}

// MARK: - Publish-side thumbnail source

/// Yields poster/backdrop JPEGs for the core to upload, straight out of the
/// encrypted `ArtworkCache` — fetch-through, so artwork the publisher never
/// happened to render is downloaded from the TMDB CDN once and cached.
nonisolated private struct TheaterArtworkThumbnailSource: RemoteThumbnailSource {
    let artworkCache: ArtworkCache
    let transport: TMDBTransport

    func thumbnailJPEG(itemID: String, remote: String, path: String) async -> Data? {
        guard let ref = TheaterArtworkRef.decode(sourcePath: path) else { return nil }
        return try? await artworkCache.fetch(path: ref.path, size: ref.size,
                                             transport: transport)
    }
}

// MARK: - Facade

/// Thin Theater facade over `RemoteSliceCache` (the pattern documented on the
/// Photos `RemoteIndexCache` wrapper). `TheaterLibrary` owns one instance,
/// builds slices / merges manifests on the main actor, and hands this type
/// only Sendable primitives.
nonisolated struct TheaterRemoteCache: Sendable {

    private let core: RemoteSliceCache
    private let artworkCache: ArtworkCache

    /// - Parameters:
    ///   - mirrorKey: encrypts the LOCAL mirror of pulled thumbs at rest
    ///     (`resolveMirrorKey()`); the remote copies are plaintext v2 layout.
    ///   - artworkCache: the shared Theater artwork cache — publish source
    ///     and pull-seed destination.
    ///   - tmdbTransport: fetch-through transport for artwork the publisher
    ///     hasn't rendered yet.
    ///   - transport: rclone seam, injectable for tests.
    init(mirrorKey: SymmetricKey,
         artworkCache: ArtworkCache,
         tmdbTransport: TMDBTransport,
         transport: RemoteIndexTransport = RcloneRemoteIndexTransport()) {
        self.artworkCache = artworkCache
        let mirror = RemoteThumbnailMirror(
            directory: Self.mirrorDirectory(),
            crypto: RemoteCacheCrypto(key: mirrorKey))
        self.core = RemoteSliceCache(
            namespace: TheaterCacheSchema.namespace,
            schemaVersion: TheaterCacheSchema.version,
            transport: transport,
            thumbnailSource: TheaterArtworkThumbnailSource(
                artworkCache: artworkCache, transport: tmdbTransport),
            mirror: mirror)
    }

    /// Theater's own mirror directory — never shared with the Photos mirror
    /// (different namespace, different key).
    static func mirrorDirectory() -> URL {
        #if os(tvOS)
        return TVStorage.url(.theaterThumbs)
        #else
        let base: URL
        if let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id) {
            base = group.appendingPathComponent("Library/Caches", isDirectory: true)
        } else {
            base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
        }
        return base.appendingPathComponent("TheaterRemoteThumbs", isDirectory: true)
        #endif
    }

    /// HKDF subkey (off the stable, never-rolling theater KEK) for the local
    /// thumb mirror. nil only when the KEK is unreadable — callers treat that
    /// as "remote cache unavailable this launch", never as cause to regenerate.
    static func resolveMirrorKey() async -> SymmetricKey? {
        let kek = await MainActor.run { StableLocalDBKEK.value(for: .theaterArtwork) }
        guard let seed = Data(base64Encoded: kek) ?? kek.data(using: .utf8), !seed.isEmpty else {
            return nil
        }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: seed),
            info: Data("enter-space-theater-remote-mirror-v1".utf8),
            outputByteCount: 32
        )
    }

    // MARK: Publish / pull / seed

    /// Debounced publish of a pre-built slice to one source's
    /// `.enterspace/theater/` folder. The slice is snapshotted by the caller
    /// (on the main actor) so no Theater state is touched off-actor.
    /// `mode: .light` (the mid-scan heartbeat) uploads manifest + meta only —
    /// artwork thumbs and GC wait for the final `.full` publish.
    func schedulePublish(sourceKey: String, remote: String, sourcePath: String,
                         slice: RemoteCacheSlice,
                         mode: RemoteCachePublishMode = .full) async {
        guard TheaterRemoteCachePreferences.enabled else { return }
        await core.schedulePublish(sourceKey: sourceKey, remote: remote,
                                   sourcePath: sourcePath, mode: mode) { slice }
    }

    /// Pull one source's manifest (if any) and hand the plaintext JSON body
    /// to `apply` (which decodes + merges on the main actor). Graceful no-op
    /// when the folder is absent or the generation was already merged.
    @discardableResult
    func pull(sourceKey: String, remote: String, sourcePath: String,
              apply: @Sendable (Data) async throws -> (merged: Int, generation: Int64)) async -> Int {
        guard TheaterRemoteCachePreferences.enabled else { return 0 }
        return await core.pull(sourceKey: sourceKey, remote: remote,
                               sourcePath: sourcePath, apply: apply)
    }

    /// Pull-side artwork seeding: for every referenced poster/backdrop not
    /// already in `ArtworkCache`, download the published thumb and store it
    /// under its TMDB path+size — after this, the poster views render with
    /// zero TMDB traffic. Best-effort, cancellable, skips are cheap.
    func seedArtwork(_ refs: [TheaterArtworkRef], remote: String, sourcePath: String) async {
        guard TheaterRemoteCachePreferences.enabled else { return }
        for ref in refs {
            if Task.isCancelled { return }
            if await artworkCache.data(forPath: ref.path, size: ref.size) != nil { continue }
            guard let jpeg = await core.thumbnail(
                stableID: ref.thumbID, remote: remote, sourcePath: sourcePath) else { continue }
            try? await artworkCache.store(jpeg, forPath: ref.path, size: ref.size)
        }
    }
}
