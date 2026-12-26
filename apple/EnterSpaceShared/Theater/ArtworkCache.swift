//
//  ArtworkCache.swift
//  EnterSpaceShared
//
//  Encrypted-at-rest disk cache for TMDB artwork, matching the discipline
//  of the existing thumbnail caches (EncryptedCacheManager /
//  DiskThumbnailCache): AES-GCM sealed ".enc" files, atomic writes, and a
//  key that comes from the STABLE never-rolling KEK tier — NOT from the
//  rotating RC-server password — so posters stay readable while the app
//  is locked (the StableLocalDBKEK lesson). The AES key is HKDF-derived
//  from the KEK with a Theater-specific info string, so this cache's key
//  never equals any other subsystem's.
//
//  Cache key = TMDB image path + size tier, hashed to a filename — the
//  same artwork at w342 and original are distinct entries.
//
//  Platform-neutral: returns Data (and a CGImage via ImageIO), never
//  UIImage/NSImage, so iOS/macOS/tvOS all consume it directly.
//

import Foundation
import CryptoKit
#if os(tvOS)
import os
#endif
#if canImport(ImageIO)
import ImageIO
#endif

// MARK: - Key provider seam

/// Async because the production provider reads the stable KEK through
/// subsystems that are MainActor-isolated in the tvOS target.
nonisolated public protocol ArtworkKeyProvider: Sendable {
    func artworkKey() async throws -> SymmetricKey
}

nonisolated public enum ArtworkCacheError: LocalizedError {
    case keyUnavailable
    case encryptionFailed

    public var errorDescription: String? {
        switch self {
        case .keyUnavailable:    return "Artwork cache encryption key unavailable."
        case .encryptionFailed:  return "Failed to encrypt artwork data."
        }
    }
}

/// Production provider: HKDF over the stable theater-artwork KEK.
nonisolated public struct StableArtworkKeyProvider: ArtworkKeyProvider {
    public init() {}

    public func artworkKey() async throws -> SymmetricKey {
        // StableLocalDBKEK (and the keychain plumbing under it) is
        // MainActor-isolated on tvOS — hop over for the read.
        let kek = await MainActor.run { StableLocalDBKEK.value(for: .theaterArtwork) }
        guard let seed = Data(base64Encoded: kek) ?? kek.data(using: .utf8), !seed.isEmpty else {
            throw ArtworkCacheError.keyUnavailable
        }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: seed),
            info: Data("enter-space-theater-artwork-v1".utf8),
            outputByteCount: 32
        )
    }
}

/// Test/preview provider with a caller-supplied key. Never persists.
nonisolated public struct FixedArtworkKeyProvider: ArtworkKeyProvider {
    private let key: SymmetricKey

    public init(key: SymmetricKey) { self.key = key }

    public func artworkKey() async throws -> SymmetricKey { key }
}

// MARK: - Cache

public actor ArtworkCache {

    private let directory: URL
    private let keyProvider: ArtworkKeyProvider
    /// Derived once per cache instance — the KEK never rolls.
    private var cachedKey: SymmetricKey?
    /// Decrypted-bytes memory layer so shelf scrolling doesn't re-decrypt.
    private let memory = NSCache<NSString, NSData>()

    /// - Parameters:
    ///   - directory: override for tests; production uses the app-group
    ///     caches directory so all targets share one artwork pool.
    ///   - keyProvider: override for tests (FixedArtworkKeyProvider).
    public init(directory: URL? = nil, keyProvider: ArtworkKeyProvider = StableArtworkKeyProvider()) {
        self.directory = directory ?? Self.defaultDirectory()
        self.keyProvider = keyProvider
        memory.totalCostLimit = 64 * 1024 * 1024
    }

    static func defaultDirectory() -> URL {
        #if os(tvOS)
        return TVStorage.url(.artwork)
        #else
        let base: URL
        if let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: ESAppGroup.id) {
            base = group.appendingPathComponent("Library/Caches", isDirectory: true)
        } else {
            base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
        }
        return base.appendingPathComponent("TheaterArtwork", isDirectory: true)
        #endif
    }

    // MARK: Keys → filenames

    /// SHA256(path | size) as hex + ".enc" — opaque on disk, collision-free
    /// across sizes of the same image.
    nonisolated static func fileName(forPath tmdbPath: String, size: TMDBClient.ImageSize) -> String {
        let key = tmdbPath + "|" + size.rawValue
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".enc"
    }

    private func fileURL(forPath tmdbPath: String, size: TMDBClient.ImageSize) -> URL {
        directory.appendingPathComponent(Self.fileName(forPath: tmdbPath, size: size))
    }

    private func encryptionKey() async throws -> SymmetricKey {
        if let cachedKey { return cachedKey }
        let key = try await keyProvider.artworkKey()
        cachedKey = key
        return key
    }

    // MARK: Store / load

    /// Seal and persist artwork bytes. Atomic write, like every other
    /// encrypted cache in the app. On tvOS the memory cache is filled first,
    /// so a failed save still leaves the picture for this run.
    public func store(_ data: Data, forPath tmdbPath: String, size: TMDBClient.ImageSize) async throws {
        #if os(tvOS)
        memory.setObject(data as NSData, forKey: memoryKey(tmdbPath, size), cost: data.count)
        do {
            try await persist(data, forPath: tmdbPath, size: size)
        } catch {
            Self.noteSaveFailure(error)
            throw error
        }
        #else
        try await persist(data, forPath: tmdbPath, size: size)
        memory.setObject(data as NSData, forKey: memoryKey(tmdbPath, size), cost: data.count)
        #endif
    }

    private func persist(_ data: Data, forPath tmdbPath: String, size: TMDBClient.ImageSize) async throws {
        let key = try await encryptionKey()
        let sealed = try AES.GCM.seal(data, using: key)
        guard let combined = sealed.combined else { throw ArtworkCacheError.encryptionFailed }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try combined.write(to: fileURL(forPath: tmdbPath, size: size), options: .atomic)
    }

    #if os(tvOS)
    private static let saveFailureLogged = OSAllocatedUnfairLock(initialState: false)

    /// Once per launch, the error code only.
    private static func noteSaveFailure(_ error: Error) {
        let first = saveFailureLogged.withLock { logged in
            defer { logged = true }
            return !logged
        }
        if first { tvEvidenceLog("[Artwork] save failed code=\((error as NSError).code)") }
    }
    #endif

    /// Decrypted artwork bytes, or nil on miss. Undecryptable files (key
    /// changed, corruption) are deleted so they re-fetch cleanly instead
    /// of erroring forever — same policy as EncryptedCacheManager.
    public func data(forPath tmdbPath: String, size: TMDBClient.ImageSize) async -> Data? {
        if let cached = memory.object(forKey: memoryKey(tmdbPath, size)) {
            return cached as Data
        }
        let url = fileURL(forPath: tmdbPath, size: size)
        guard let sealed = try? Data(contentsOf: url) else { return nil }
        guard let key = try? await encryptionKey(),
              let box = try? AES.GCM.SealedBox(combined: sealed),
              let plain = try? AES.GCM.open(box, using: key) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        memory.setObject(plain as NSData, forKey: memoryKey(tmdbPath, size), cost: plain.count)
        return plain
    }

    #if canImport(ImageIO)
    /// Decode straight to a CGImage — platform-neutral; callers wrap it in
    /// Image(decorative:)/UIImage/NSImage themselves.
    public func cgImage(forPath tmdbPath: String, size: TMDBClient.ImageSize) async -> CGImage? {
        guard let data = await data(forPath: tmdbPath, size: size),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
    #endif

    /// Fetch-through: cache hit, else download via the transport (tests
    /// inject canned bytes), seal, persist, return.
    public func fetch(path tmdbPath: String, size: TMDBClient.ImageSize,
                      transport: TMDBTransport) async throws -> Data {
        if let cached = await data(forPath: tmdbPath, size: size) { return cached }
        guard let url = TMDBClient.imageURL(path: tmdbPath, size: size) else {
            throw TMDBError.badURL
        }
        let (data, response) = try await transport.data(for: URLRequest(url: url))
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw TMDBError.http(status: http.statusCode)
        }
        #if os(tvOS)
        // The download is good whether or not it could be saved.
        try? await store(data, forPath: tmdbPath, size: size)
        #else
        try await store(data, forPath: tmdbPath, size: size)
        #endif
        return data
    }

    // MARK: Maintenance

    public func remove(forPath tmdbPath: String, size: TMDBClient.ImageSize) {
        memory.removeObject(forKey: memoryKey(tmdbPath, size))
        try? FileManager.default.removeItem(at: fileURL(forPath: tmdbPath, size: size))
    }

    public func purgeAll() {
        memory.removeAllObjects()
        try? FileManager.default.removeItem(at: directory)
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

    private func memoryKey(_ tmdbPath: String, _ size: TMDBClient.ImageSize) -> NSString {
        (tmdbPath + "|" + size.rawValue) as NSString
    }
}
