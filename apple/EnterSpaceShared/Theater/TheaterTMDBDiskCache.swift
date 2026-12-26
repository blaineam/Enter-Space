//
//  TheaterTMDBDiskCache.swift
//  EnterSpaceShared
//
//  Persistent on-disk cache for TMDB *API JSON* (movie details, TV details,
//  season/episode lists, search pages) so Theater keeps working fully offline
//  for months at a time. The requirement: refresh the library once every ~6
//  months and every shelf, detail sheet, and episode list still renders with
//  the network off.
//
//  DESIGN
//  ------
//  `TheaterCachingTMDBTransport` is a decorator over any `TMDBTransport`
//  (production wraps `URLSessionTMDBTransport`; `TheaterLibrary` installs it
//  as its default transport). For GET requests against api.themoviedb.org it:
//    1. serves a disk hit younger than the TTL (~180 days) WITHOUT touching
//       the network,
//    2. otherwise hits the network and persists any 2xx JSON body,
//    3. on ANY failure (offline, DNS, HTTP 4xx/5xx) falls back to the cached
//       body regardless of age — offline always serves the cache.
//  Image-CDN traffic (image.tmdb.org) passes straight through: `ArtworkCache`
//  is already the encrypted disk layer for artwork bytes.
//
//  Storage matches ArtworkCache's idiom exactly: AES-GCM sealed ".enc" files
//  in the app-group caches directory, atomic writes, undecryptable files
//  self-heal by deletion, and the key is HKDF-derived from the STABLE
//  never-rolling theater KEK with a cache-specific info string (so this
//  cache's key never equals the artwork cache's).
//
//  The cache key is SHA256 of the endpoint path + sorted query WITHOUT the
//  api_key/authorization material, so credentials never influence (or leak
//  into) file names and a key rotation doesn't orphan the cache.
//
//  Everything is explicitly `nonisolated`/actor because the tvOS target
//  builds with SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor.
//

import Foundation
import CryptoKit

// MARK: - Key provider

/// HKDF over the stable theater KEK with a TMDB-cache-specific info string.
/// Mirrors `StableArtworkKeyProvider` (same KEK tier, different subkey).
nonisolated public struct StableTMDBCacheKeyProvider: ArtworkKeyProvider {
    public init() {}

    public func artworkKey() async throws -> SymmetricKey {
        // StableLocalDBKEK is MainActor-adjacent on tvOS — hop for the read.
        let kek = await MainActor.run { StableLocalDBKEK.value(for: .theaterArtwork) }
        guard let seed = Data(base64Encoded: kek) ?? kek.data(using: .utf8), !seed.isEmpty else {
            throw ArtworkCacheError.keyUnavailable
        }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: seed),
            info: Data("enter-space-theater-tmdb-json-v1".utf8),
            outputByteCount: 32
        )
    }
}

// MARK: - Disk store

/// Encrypted-at-rest store of TMDB JSON bodies, keyed by request fingerprint.
/// Each file is a sealed `Envelope { storedAt, body }` so age survives file-
/// attribute-mangling backups and the serve-stale decision is self-contained.
public actor TheaterTMDBResponseStore {

    /// One cached response: the raw JSON body + when it was stored.
    public struct Entry: Sendable {
        public var body: Data
        public var storedAt: Date

        public func age(now: Date = Date()) -> TimeInterval {
            max(0, now.timeIntervalSince(storedAt))
        }
    }

    private struct Envelope: Codable {
        var storedAt: Double
        var body: Data
    }

    private let directory: URL
    private let keyProvider: ArtworkKeyProvider
    private var cachedKey: SymmetricKey?
    /// True once key derivation failed — the store degrades to a no-op
    /// instead of re-deriving on every request.
    private var keyUnavailable = false

    /// - Parameters:
    ///   - directory: override for tests; production uses the app-group
    ///     caches directory so every target shares one payload pool.
    ///   - keyProvider: override for tests (`FixedArtworkKeyProvider`).
    public init(directory: URL? = nil,
                keyProvider: ArtworkKeyProvider = StableTMDBCacheKeyProvider()) {
        self.directory = directory ?? Self.defaultDirectory()
        self.keyProvider = keyProvider
    }

    static func defaultDirectory() -> URL {
        #if os(tvOS)
        return TVStorage.url(.tmdbResponses)
        #else
        let base: URL
        if let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id) {
            base = group.appendingPathComponent("Library/Caches", isDirectory: true)
        } else {
            base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
        }
        return base.appendingPathComponent("TheaterTMDBCache", isDirectory: true)
        #endif
    }

    private func fileURL(forKey key: String) -> URL {
        directory.appendingPathComponent(key + ".enc")
    }

    private func encryptionKey() async -> SymmetricKey? {
        if let cachedKey { return cachedKey }
        if keyUnavailable { return nil }
        guard let key = try? await keyProvider.artworkKey() else {
            keyUnavailable = true
            return nil
        }
        cachedKey = key
        return key
    }

    /// The cached entry for a fingerprint, or nil on miss. Undecryptable
    /// files are deleted so they re-fetch cleanly (ArtworkCache policy).
    public func entry(forKey key: String) async -> Entry? {
        let url = fileURL(forKey: key)
        guard let sealed = try? Data(contentsOf: url) else { return nil }
        guard let cryptoKey = await encryptionKey(),
              let box = try? AES.GCM.SealedBox(combined: sealed),
              let plain = try? AES.GCM.open(box, using: cryptoKey),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: plain) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return Entry(body: envelope.body,
                     storedAt: Date(timeIntervalSinceReferenceDate: envelope.storedAt))
    }

    /// Seal + persist a fresh response body. Best-effort: a failed write
    /// never fails the request that produced the body.
    public func store(_ body: Data, forKey key: String) async {
        guard let cryptoKey = await encryptionKey() else { return }
        let envelope = Envelope(storedAt: Date().timeIntervalSinceReferenceDate, body: body)
        guard let plain = try? JSONEncoder().encode(envelope),
              let sealed = try? AES.GCM.seal(plain, using: cryptoKey).combined else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? sealed.write(to: fileURL(forKey: key), options: .atomic)
    }

    /// Total encrypted bytes on disk (for the storage-management UI).
    public func diskUsage() -> Int64 {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return contents.reduce(0) { total, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + Int64(size)
        }
    }

    public func purgeAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}

// MARK: - Caching transport

/// `TMDBTransport` decorator adding the disk layer described in the header.
/// Drop-in: `TMDBClient(transport: TheaterCachingTMDBTransport())`.
nonisolated public struct TheaterCachingTMDBTransport: TMDBTransport {

    /// ~6 months — the "refresh once every 6 months, use offline forever
    /// in between" contract. Entries older than this re-validate against
    /// the network when it's reachable, but still serve when it isn't.
    public static let defaultTTL: TimeInterval = 180 * 24 * 60 * 60

    private let wrapped: TMDBTransport
    private let store: TheaterTMDBResponseStore
    private let ttl: TimeInterval

    public init(wrapping wrapped: TMDBTransport = URLSessionTMDBTransport(),
                store: TheaterTMDBResponseStore = TheaterTMDBResponseStore(),
                ttl: TimeInterval = TheaterCachingTMDBTransport.defaultTTL) {
        self.wrapped = wrapped
        self.store = store
        self.ttl = ttl
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, Self.isCacheable(request) else {
            return try await wrapped.data(for: request)
        }
        let key = Self.cacheKey(for: url)

        // 1) Fresh disk hit — no network at all.
        if let hit = await store.entry(forKey: key), hit.age() < ttl {
            return (hit.body, Self.syntheticOK(for: url))
        }

        // 2) Network, persisting success.
        do {
            let (data, response) = try await wrapped.data(for: request)
            if let http = response as? HTTPURLResponse,
               !(200...299).contains(http.statusCode) {
                // Rate-limited / server error / revoked key: prefer any
                // cached body (however old) over surfacing the failure.
                if let stale = await store.entry(forKey: key) {
                    return (stale.body, Self.syntheticOK(for: url))
                }
                return (data, response)
            }
            await store.store(data, forKey: key)
            return (data, response)
        } catch {
            // 3) Offline (or any transport error): always serve the cache.
            if let stale = await store.entry(forKey: key) {
                return (stale.body, Self.syntheticOK(for: url))
            }
            throw error
        }
    }

    // MARK: Internals

    /// Only GETs against the TMDB *API* host are cached; the image CDN goes
    /// through untouched (ArtworkCache owns image bytes).
    static func isCacheable(_ request: URLRequest) -> Bool {
        guard request.httpMethod == nil || request.httpMethod?.uppercased() == "GET" else {
            return false
        }
        return request.url?.host == "api.themoviedb.org"
    }

    /// SHA256(path?sortedQuery) with credential material stripped, hex-encoded.
    static func cacheKey(for url: URL) -> String {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = (components?.queryItems ?? [])
            .filter { $0.name.lowercased() != "api_key" }
            .sorted { $0.name < $1.name }
            .map { "\($0.name)=\($0.value ?? "")" }
            .joined(separator: "&")
        let raw = (components?.path ?? url.path) + "?" + query
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Response handed to callers when a body comes off disk — `TMDBClient`
    /// only checks for a 2xx status before decoding.
    static func syntheticOK(for url: URL) -> URLResponse {
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "application/json;charset=utf-8"])
            ?? URLResponse(url: url, mimeType: "application/json",
                           expectedContentLength: -1, textEncodingName: "utf-8")
    }
}
