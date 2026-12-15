//
//  OfflineMediaStore.swift
//  EnterSpaceShared
//
//  E2EE-at-rest local store for ORIGINAL media bytes the user explicitly
//  downloads for offline use (Photos Library today; Theater adopts the same
//  store next). One store per NAMESPACE ("photos", "theater"), all sharing
//  the HKDF-derived offline-media subkey
//  (`MediaIndexStore.offlineMediaKey()`, info
//  "enter-space-offline-media-v1").
//
//  LOCATION: Application Support/offline-media/<namespace>/ — deliberately
//  NOT the app group container and marked excluded-from-backup: offline
//  copies can be many GBs and must never ride any sync/backup path. They are
//  a pure re-downloadable cache of remote originals.
//
//  ON-DISK FORMAT (per item, `<stableID>.esoff`):
//      [8]  magic "ESOFFM1\0"
//      [4]  UInt32 BE plaintext chunk size (8 MiB)
//      [8]  UInt64 BE total plaintext length
//      then per chunk: [4] UInt32 BE sealed length + AES-GCM combined box
//      (12-byte nonce + ciphertext + 16-byte tag), AAD-bound to
//      "offline-chunk|<namespace>|<id>|<chunkIndex>" so chunks can't be
//      reordered/transplanted between files.
//  Chunked sealing means a 5 GB video streams through ~8 MB of RAM on both
//  store and read — never 3x-plaintext spikes.
//
//  A small JSON registry (id → remote/path/kind/bytes/dates) is sealed
//  one-shot with the same key next to the blobs. An undecryptable registry
//  or blob self-heals by deletion (the app-wide standard for local caches —
//  everything here is re-downloadable).
//
//  PLAYBACK/SHARE: `fileURL(for:)` decrypts to a per-item scratch file under
//  the system temp dir (reused while it exists) so AVPlayer/share sheets get
//  a plain file; `cleanUpDecryptedScratch()` wipes the whole scratch tree —
//  the `OfflineDownloadManager` initializer calls it so decrypted plaintext
//  never outlives an app launch.
//
//  THEATER ADOPTION SEAM: construct
//  `OfflineMediaStore(namespace: "theater", keyProvider: { await
//  MediaIndexStore.offlineMediaKey() })` plus an `OfflineDownloadManager`
//  over it, then enqueue `OfflineDownloadRequest`s for episode/movie files
//  (id = `MediaIndexItem.stableID(remote:path:)`).
//
//  Compiles on iOS, macOS, AND tvOS (the EnterSpaceTV target builds with
//  SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, hence the explicit
//  `nonisolated` value types — same convention as RemoteIndexCache.swift).
//

#if !FILE_PROVIDER_EXTENSION

import Foundation
import CryptoKit
import os

// MARK: - Registry entry

/// One offline item's registry record — everything the Downloads UI needs to
/// rebuild a browsable `MediaIndexItem` without touching the network.
public nonisolated struct OfflineMediaItem: Codable, Sendable, Identifiable, Hashable {
    /// `MediaIndexItem.stableID(remote:path:)` — SHA-256 of "remote|path".
    public let id: String
    public var remote: String
    public var path: String
    /// `MediaIndexItem.Kind.rawValue` (kept as a raw string so the shared
    /// store never depends on UI-side enums beyond the index core's).
    public var kind: String
    /// Original (plaintext) byte count, as measured while sealing.
    public var size: Int64
    /// Sealed on-disk byte count (header + chunk framing + tags).
    public var storedBytes: Int64
    public var captureTS: Double?
    public var duration: Double?
    public var storedAt: Date

    public var name: String { (path as NSString).lastPathComponent }

    public init(id: String, remote: String, path: String, kind: String,
                size: Int64, storedBytes: Int64, captureTS: Double?,
                duration: Double?, storedAt: Date) {
        self.id = id
        self.remote = remote
        self.path = path
        self.kind = kind
        self.size = size
        self.storedBytes = storedBytes
        self.captureTS = captureTS
        self.duration = duration
        self.storedAt = storedAt
    }
}

public nonisolated enum OfflineMediaError: LocalizedError {
    /// The stable KEK can't be resolved right now (device locked). Retry later;
    /// existing sealed blobs stay untouched.
    case keyUnavailable
    case notStored
    case corruptContainer
    case ioFailure(String)
    /// The file handed to `store()` is not the whole object. Sealing it would
    /// mint a container that decrypts cleanly and plays as a truncated movie,
    /// which is the one failure mode this store must never have.
    case truncatedSource(expected: Int64, actual: Int64)

    public var errorDescription: String? {
        switch self {
        case .keyUnavailable:
            return "The offline-media encryption key isn't available right now. Unlock the device and try again."
        case .notStored:
            return "This item isn't downloaded on this device."
        case .corruptContainer:
            return "The offline copy is damaged and was removed. Download it again."
        case .ioFailure(let what):
            return "Offline storage failed (\(what))."
        case .truncatedSource(let expected, let actual):
            let e = ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)
            let a = ByteCountFormatter.string(fromByteCount: actual, countStyle: .file)
            return String(localized: "The download finished short — \(a) of \(e) arrived — so it wasn't saved. Try again.",
                          comment: "Offline download failure: the transferred file was incomplete and was not stored")
        }
    }
}

// MARK: - Store

public actor OfflineMediaStore {

    public let namespace: String
    private let directory: URL
    private let keyProvider: @Sendable () async -> SymmetricKey?
    private var keyCache: SymmetricKey?
    private var registryCache: [String: OfflineMediaItem]?

    private static let log = os.Logger(subsystem: "com.blaineam.enterspace", category: "OfflineMediaStore")
    /// 8 MiB plaintext per sealed chunk — the streaming unit.
    private static let chunkSize = 8 * 1024 * 1024
    private static let magic = Data("ESOFFM1\0".utf8)
    private static let blobExtension = "esoff"
    private static let registryName = "registry.enc"
    private static let queueLedgerName = "queue.enc"

    /// - Parameters:
    ///   - namespace: scopes the on-disk folder AND the chunk AAD ("photos"
    ///     for the Photos Library; Theater constructs its own with "theater").
    ///   - keyProvider: resolves the AES-GCM key lazily on first use (the
    ///     production key is `MediaIndexStore.offlineMediaKey()`, which is
    ///     main-actor-resolved and can be nil while the device is locked —
    ///     operations then throw `.keyUnavailable` and are safely retried).
    public init(
        namespace: String,
        keyProvider: @escaping @Sendable () async -> SymmetricKey?,
        directory: URL? = nil
    ) {
        self.namespace = namespace
        self.keyProvider = keyProvider
        self.directory = directory ?? Self.defaultDirectory(namespace: namespace)
    }

    /// Convenience for tests / callers that already hold the key.
    public init(namespace: String, key: SymmetricKey, directory: URL? = nil) {
        self.namespace = namespace
        self.keyProvider = { key }
        self.directory = directory ?? Self.defaultDirectory(namespace: namespace)
    }

    /// Application Support/offline-media/<namespace>/ — NOT the app group
    /// (files can be GBs; keep them out of every sync/backup surface).
    ///
    /// tvOS: Application Support is READ-ONLY on real hardware (only
    /// Library/Caches is writable — the simulator is permissive, which hid
    /// this). Downloads on TV are cache-like anyway: purgeable is acceptable
    /// because everything can re-download from the remote.
    public nonisolated static func defaultDirectory(namespace: String) -> URL {
        #if os(tvOS)
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Caches", isDirectory: true)
        #else
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        #endif
        return base
            .appendingPathComponent("offline-media", isDirectory: true)
            .appendingPathComponent(namespace, isDirectory: true)
    }

    /// Root of the decrypt-to-temp scratch tree (all namespaces).
    private nonisolated static var scratchRoot: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("offline-media-decrypted", isDirectory: true)
    }

    /// Wipe every decrypted scratch file. Called on app launch (via
    /// `OfflineDownloadManager.init`) so plaintext copies never outlive a run.
    public nonisolated static func cleanUpDecryptedScratch() {
        try? FileManager.default.removeItem(at: scratchRoot)
    }

    // MARK: - Key / paths

    private func resolveKey() async throws -> SymmetricKey {
        if let keyCache { return keyCache }
        guard let key = await keyProvider() else { throw OfflineMediaError.keyUnavailable }
        keyCache = key
        return key
    }

    private func blobURL(_ id: String) -> URL {
        directory.appendingPathComponent(id).appendingPathExtension(Self.blobExtension)
    }

    private func ensureDirectory() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        // Exclude the whole offline-media tree from backups — it's a large,
        // re-downloadable cache.
        var root = directory.deletingLastPathComponent()
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
    }

    // MARK: - Registry

    private func loadRegistry() async throws -> [String: OfflineMediaItem] {
        if let registryCache { return registryCache }
        let url = directory.appendingPathComponent(Self.registryName)
        guard let sealed = try? Data(contentsOf: url) else {
            registryCache = [:]
            return [:]
        }
        let key = try await resolveKey()
        do {
            let box = try AES.GCM.SealedBox(combined: sealed)
            let plain = try AES.GCM.open(box, using: key, authenticating: Self.registryAAD(namespace: namespace))
            let items = try JSONDecoder().decode([String: OfflineMediaItem].self, from: plain)
            registryCache = items
            return items
        } catch {
            // Undecryptable registry: do NOT wipe the store. Key resolution
            // can fail transiently (device locked, KEK tier lag). Blobs on
            // disk remain recoverable once the real key is available again.
            // Callers see an empty listing this session rather than a
            // permanent silent purge of offline media.
            Self.log.error("offline registry (\(LogRedaction.text(self.namespace), privacy: .public)) unreadable — leaving on-disk store intact (not resetting)")
            registryCache = [:]
            return [:]
        }
    }

    private func saveRegistry(_ registry: [String: OfflineMediaItem]) async throws {
        try ensureDirectory()
        let key = try await resolveKey()
        let plain = try JSONEncoder().encode(registry)
        let box = try AES.GCM.seal(plain, using: key, authenticating: Self.registryAAD(namespace: namespace))
        guard let combined = box.combined else { throw OfflineMediaError.ioFailure("seal registry") }
        try combined.write(to: directory.appendingPathComponent(Self.registryName), options: .atomic)
        registryCache = registry
    }

    private nonisolated static func registryAAD(namespace: String) -> Data {
        Data("offline-registry|\(namespace)".utf8)
    }

    private nonisolated static func chunkAAD(namespace: String, id: String, index: Int) -> Data {
        Data("offline-chunk|\(namespace)|\(id)|\(index)".utf8)
    }

    // MARK: - Store / remove

    /// Seal the plaintext file at `sourceURL` into the store (streamed, 8 MiB
    /// chunks) and register it. The source temp file is DELETED on success.
    ///
    /// `expectedBytes` is the LAST GATE between a partial download and a
    /// registry entry. Pass the length the remote vouched for (the download
    /// path passes `Content-Range`'s total) and a short file is refused with
    /// `.truncatedSource` instead of sealed. Nothing downstream can tell a
    /// truncated container from a whole one — every chunk authenticates, the
    /// declared length in the header would match the truncated body, and it
    /// would play as a movie that simply ends early. So the check has to
    /// happen here, once, on the way in.
    @discardableResult
    public func store(
        id: String, remote: String, path: String, kind: String,
        captureTS: Double? = nil, duration: Double? = nil,
        from sourceURL: URL, expectedBytes: Int64? = nil
    ) async throws -> OfflineMediaItem {
        let key = try await resolveKey()
        var registry = try await loadRegistry()
        try ensureDirectory()

        if let expectedBytes, expectedBytes > 0 {
            let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)
            let actual = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            guard actual == expectedBytes else {
                throw OfflineMediaError.truncatedSource(expected: expectedBytes, actual: actual)
            }
        }

        let dest = blobURL(id)
        let tmp = dest.appendingPathExtension("tmp")
        try? FileManager.default.removeItem(at: tmp)
        let (plainBytes, sealedBytes): (Int64, Int64)
        do {
            (plainBytes, sealedBytes) = try Self.sealFile(
                from: sourceURL, to: tmp, key: key, namespace: namespace, id: id)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
        try? FileManager.default.removeItem(at: sourceURL)

        let item = OfflineMediaItem(
            id: id, remote: remote, path: path, kind: kind,
            size: plainBytes, storedBytes: sealedBytes,
            captureTS: captureTS, duration: duration, storedAt: Date()
        )
        registry[id] = item
        try await saveRegistry(registry)
        Self.log.info("stored offline \(LogRedaction.text(self.namespace), privacy: .public)/\(LogRedaction.text(id), privacy: .public) (\(plainBytes) bytes)")
        return item
    }

    public func remove(_ id: String) async {
        var registry = (try? await loadRegistry()) ?? [:]
        registry.removeValue(forKey: id)
        try? FileManager.default.removeItem(at: blobURL(id))
        try? FileManager.default.removeItem(at: scratchDirectory(for: id))
        try? await saveRegistry(registry)
    }

    public func removeAll() async {
        registryCache = [:]
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.removeItem(
            at: Self.scratchRoot.appendingPathComponent(namespace, isDirectory: true))
    }

    // MARK: - Queries

    public func isStored(_ id: String) async -> Bool {
        guard let registry = try? await loadRegistry(), registry[id] != nil else { return false }
        return FileManager.default.fileExists(atPath: blobURL(id).path)
    }

    /// Every registered item whose blob still exists, newest-stored first.
    public func storedItems() async -> [OfflineMediaItem] {
        guard let registry = try? await loadRegistry() else { return [] }
        return registry.values
            .filter { FileManager.default.fileExists(atPath: blobURL($0.id).path) }
            .sorted { $0.storedAt > $1.storedAt }
    }

    /// Sum of ORIGINAL (plaintext) bytes across stored items — what the user
    /// thinks of as "space used by downloads".
    public func totalBytes() async -> Int64 {
        await storedItems().reduce(0) { $0 + max($1.size, 0) }
    }

    public func bytes(for id: String) async -> Int64? {
        guard let registry = try? await loadRegistry() else { return nil }
        return registry[id]?.size
    }

    // MARK: - Queue ledger (the user's INTENT to download)

    /// The pending-downloads ledger, sealed with the same key and its own AAD.
    ///
    /// A stopped download has to still be sitting in the Downloads list after
    /// a relaunch — that is the whole point of stopping rather than
    /// cancelling — so the intent outlives the process and cannot live only
    /// in `@Published` state. It holds remote names and paths, exactly as
    /// sensitive as the registry beside it, so it gets the same treatment
    /// rather than a plaintext plist.
    ///
    /// Opaque `Data` on purpose: the shape of a queue entry belongs to
    /// `OfflineDownloadManager`, and the store stays a byte vault.
    public func loadQueueLedger() async -> Data? {
        let url = directory.appendingPathComponent(Self.queueLedgerName)
        guard let sealed = try? Data(contentsOf: url) else { return nil }
        guard let key = try? await resolveKey() else { return nil }
        do {
            let box = try AES.GCM.SealedBox(combined: sealed)
            return try AES.GCM.open(box, using: key,
                                    authenticating: Self.queueAAD(namespace: namespace))
        } catch {
            // Same policy as the registry: an unreadable ledger is reported
            // empty for this session, never deleted. Key resolution fails
            // transiently while the device is locked.
            Self.log.error("offline queue ledger (\(LogRedaction.text(self.namespace), privacy: .public)) unreadable — leaving it intact")
            return nil
        }
    }

    public func saveQueueLedger(_ plain: Data) async {
        guard let key = try? await resolveKey() else { return }
        try? ensureDirectory()
        guard let box = try? AES.GCM.seal(plain, using: key,
                                          authenticating: Self.queueAAD(namespace: namespace)),
              let combined = box.combined else { return }
        try? combined.write(to: directory.appendingPathComponent(Self.queueLedgerName),
                            options: .atomic)
    }

    private nonisolated static func queueAAD(namespace: String) -> Data {
        Data("offline-queue|\(namespace)".utf8)
    }

    // MARK: - Debris

    /// Delete `<id>.esoff.tmp` staging files left by a kill mid-seal.
    ///
    /// These were never reachable — `storedItems()` walks the registry and
    /// requires an `<id>.esoff` blob, and the seal only moves `.tmp` into
    /// place once it has written every chunk — so this reclaims space rather
    /// than fixing a correctness hole. Cheap, and it runs once per launch.
    public func sweepStagingDebris() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasSuffix(".\(Self.blobExtension).tmp") {
            try? fm.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    // MARK: - Reads

    /// Full decrypted bytes (images / small files). Streams internally but
    /// accumulates the plaintext — use `fileURL(for:)` for videos.
    public func data(for id: String) async throws -> Data {
        let key = try await resolveKey()
        guard let entry = try await loadRegistry()[id] else { throw OfflineMediaError.notStored }
        var out = Data(capacity: Int(clamping: entry.size))
        try openBlob(id: id, key: key) { chunk in out.append(chunk) }
        return out
    }

    /// Decrypt to a plain scratch file (reused while it exists) so AVPlayer /
    /// share sheets / QuickLook can consume it. Scratch lives under the system
    /// temp dir and is wiped every launch via `cleanUpDecryptedScratch()`.
    public func fileURL(for id: String) async throws -> URL {
        guard let entry = try await loadRegistry()[id] else { throw OfflineMediaError.notStored }
        let dir = scratchDirectory(for: id)
        let dest = dir.appendingPathComponent(entry.name)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
           (attrs[.size] as? NSNumber)?.int64Value == entry.size {
            return dest
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try await export(id, to: dest)
        return dest
    }

    /// Plain (decrypted) size of a stored item.
    public func plainSize(of id: String) async throws -> Int64 {
        guard let entry = try await loadRegistry()[id] else { throw OfflineMediaError.notStored }
        return entry.size
    }

    /// The last chunk decrypted by `readPlain`: byte-range readers walk a
    /// file sequentially in small slices, so keep one chunk instead of
    /// decrypting the same 8 MB again for every slice.
    private var lastPlainChunk: (id: String, index: Int64, data: Data)?

    /// Random-access read of decrypted bytes `[offset, offset + length)`.
    /// Decrypts only the chunks overlapping the range, in memory — no
    /// plaintext ever touches disk (serves byte-range clients like the
    /// CarPlay media server).
    public func readPlain(_ id: String, offset: Int64, length: Int) async throws -> Data {
        let key = try await resolveKey()
        guard let entry = try await loadRegistry()[id] else { throw OfflineMediaError.notStored }
        guard offset >= 0, offset < entry.size, length > 0 else { return Data() }
        guard let input = FileHandle(forReadingAtPath: blobURL(id).path) else { throw OfflineMediaError.notStored }
        defer { try? input.close() }

        guard let head = try input.read(upToCount: 20), head.count == 20, head.prefix(8) == Self.magic else {
            throw OfflineMediaError.corruptContainer
        }
        let headBytes = [UInt8](head)
        let chunkPlain = Int64(readU32(headBytes, at: 8))
        guard chunkPlain > 0 else { throw OfflineMediaError.corruptContainer }
        let storedChunk = 4 + chunkPlain + 28 // length prefix + nonce(12) + tag(16)

        let end = min(entry.size, offset + Int64(length))
        var out = Data()
        for index in (offset / chunkPlain)...((end - 1) / chunkPlain) {
            let plain: Data
            if let cached = lastPlainChunk, cached.id == id, cached.index == index {
                plain = cached.data
            } else {
                try input.seek(toOffset: UInt64(20 + index * storedChunk))
                guard let lenData = try input.read(upToCount: 4), lenData.count == 4 else {
                    throw OfflineMediaError.corruptContainer
                }
                let len = Int(readU32([UInt8](lenData), at: 0))
                guard len > 28, len <= Int(chunkPlain) + 64,
                      let sealed = try input.read(upToCount: len), sealed.count == len else {
                    throw OfflineMediaError.corruptContainer
                }
                plain = try AES.GCM.open(
                    try AES.GCM.SealedBox(combined: sealed), using: key,
                    authenticating: Self.chunkAAD(namespace: namespace, id: id, index: Int(index)))
                lastPlainChunk = (id, index, plain)
            }
            let chunkStart = index * chunkPlain
            let lo = Int(max(offset, chunkStart) - chunkStart)
            let hi = Int(min(end, chunkStart + Int64(plain.count)) - chunkStart)
            if lo < hi { out.append(plain.subdata(in: lo..<hi)) }
        }
        return out
    }

    /// Stream-decrypt an item to an arbitrary destination (share/export path).
    public func export(_ id: String, to destination: URL) async throws {
        let key = try await resolveKey()
        guard try await loadRegistry()[id] != nil else { throw OfflineMediaError.notStored }
        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        guard fm.createFile(atPath: destination.path, contents: nil),
              let output = FileHandle(forWritingAtPath: destination.path) else {
            throw OfflineMediaError.ioFailure("create \(destination.lastPathComponent)")
        }
        defer { try? output.close() }
        do {
            try openBlob(id: id, key: key) { chunk in try output.write(contentsOf: chunk) }
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
    }

    private func scratchDirectory(for id: String) -> URL {
        Self.scratchRoot
            .appendingPathComponent(namespace, isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
    }

    // MARK: - Sealed container I/O (streaming)

    private nonisolated static func sealFile(
        from source: URL, to destination: URL,
        key: SymmetricKey, namespace: String, id: String
    ) throws -> (plain: Int64, sealed: Int64) {
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: source.path)
        let plainLen = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        guard fm.createFile(atPath: destination.path, contents: nil),
              let input = FileHandle(forReadingAtPath: source.path),
              let output = FileHandle(forWritingAtPath: destination.path) else {
            throw OfflineMediaError.ioFailure("open for sealing")
        }
        defer {
            try? input.close()
            try? output.close()
        }

        var header = magic
        header.append(beBytes(UInt32(chunkSize)))
        header.append(beBytes(UInt64(plainLen)))
        try output.write(contentsOf: header)

        var index = 0
        var sealedTotal = Int64(header.count)
        // One autorelease pool per chunk: FileHandle.read hands back
        // autoreleased buffers, and without a pool a multi-GB file keeps every
        // 8 MB chunk alive until the loop ends (a 1 GB file peaked at ~1 GB RSS
        // vs ~22 MB pooled), which jetsam-kills the app on a 4 GB download.
        var more = true
        while more {
            try autoreleasepool {
                guard let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty else {
                    more = false
                    return
                }
                let aad = chunkAAD(namespace: namespace, id: id, index: index)
                let box = try AES.GCM.seal(chunk, using: key, authenticating: aad)
                guard let combined = box.combined else { throw OfflineMediaError.ioFailure("seal chunk") }
                try output.write(contentsOf: beBytes(UInt32(combined.count)))
                try output.write(contentsOf: combined)
                sealedTotal += Int64(4 + combined.count)
                index += 1
            }
        }
        return (plainLen, sealedTotal)
    }

    /// Stream-open a sealed blob, feeding decrypted chunks to `consume`.
    /// A corrupt/undecryptable blob is DELETED (self-heal) and rethrows.
    private func openBlob(id: String, key: SymmetricKey, consume: (Data) throws -> Void) throws {
        let url = blobURL(id)
        guard let input = FileHandle(forReadingAtPath: url.path) else {
            throw OfflineMediaError.notStored
        }
        defer { try? input.close() }
        do {
            guard let head = try input.read(upToCount: 20), head.count == 20,
                  head.prefix(8) == Self.magic else {
                throw OfflineMediaError.corruptContainer
            }
            let bytes = [UInt8](head)
            let maxSealedChunk = Int(readU32(bytes, at: 8)) + 64
            let declaredPlain = readU64(bytes, at: 12)

            var index = 0
            var total: UInt64 = 0
            // Pool per chunk for the same reason as `sealFile`: decrypting a
            // multi-GB blob for playback must not retain every chunk.
            var more = true
            while more {
                try autoreleasepool {
                    guard let lenData = try input.read(upToCount: 4), lenData.count == 4 else {
                        more = false
                        return
                    }
                    let len = Int(readU32([UInt8](lenData), at: 0))
                    guard len > 0, len <= maxSealedChunk,
                          let sealed = try input.read(upToCount: len), sealed.count == len else {
                        throw OfflineMediaError.corruptContainer
                    }
                    let box = try AES.GCM.SealedBox(combined: sealed)
                    let plain = try AES.GCM.open(
                        box, using: key,
                        authenticating: Self.chunkAAD(namespace: namespace, id: id, index: index))
                    try consume(plain)
                    total += UInt64(plain.count)
                    index += 1
                }
            }
            guard total == declaredPlain else { throw OfflineMediaError.corruptContainer }
        } catch let error as OfflineMediaError {
            if case .corruptContainer = error {
                Self.log.error("corrupt offline blob \(LogRedaction.text(id), privacy: .public) — removing")
                try? FileManager.default.removeItem(at: url)
            }
            throw error
        } catch {
            // CryptoKit auth failure = tampered/corrupt → same self-heal.
            Self.log.error("undecryptable offline blob \(LogRedaction.text(id), privacy: .public) — removing")
            try? FileManager.default.removeItem(at: url)
            throw OfflineMediaError.corruptContainer
        }
    }

    // MARK: - Big-endian helpers

    private nonisolated static func beBytes(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private nonisolated static func beBytes(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private nonisolated func readU32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
    }

    private nonisolated func readU64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value = (value << 8) | UInt64(bytes[offset + i]) }
        return value
    }
}

#endif // !FILE_PROVIDER_EXTENSION
