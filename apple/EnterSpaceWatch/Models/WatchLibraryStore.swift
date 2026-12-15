//
//  WatchLibraryStore.swift
//  EnterSpaceWatch
//
//  The watch's local media store. Everything at rest is ciphertext:
//    <AppSupport>/WatchMedia/manifest.esw   — sealed manifest as fetched
//    <AppSupport>/WatchMedia/blobs/<id>.esw — ESWMED01 blobs UNCHANGED
//                                             from the transport
//  Plaintext exists only as short-lived display temp files (deleted
//  when the viewer closes — the QuickLook-from-mirror contract).
//  Nothing here is ever handed to Spotlight / CoreSpotlight; the watch
//  app contains no indexing code at all.
//
//  Accounting + cap eviction delegate to WatchStorageAccountant (pure,
//  tested); last-access times double as the Recents source.
//

import Foundation
import Combine
import CryptoKit

@MainActor
final class WatchLibraryStore: ObservableObject {

    static let shared = WatchLibraryStore()

    @Published private(set) var manifest: WatchManifest?
    /// itemID → encrypted bytes on disk.
    @Published private(set) var downloadedBytes: [String: Int64] = [:]
    /// itemID → last opened (or downloaded) — Recents + LRU eviction.
    @Published private(set) var lastAccess: [String: Date] = [:]
    /// Footprint cap in bytes; 0 = no cap.
    @Published var capBytes: Int64 {
        didSet {
            UserDefaults.standard.set(capBytes, forKey: Self.capDefaultsKey)
            enforceCap()
        }
    }

    /// Item IDs the user has favorited ON THE WATCH (Group E). Merged with the
    /// manifest's phone-side `isFavorite` so the Favorites list reflects BOTH a
    /// phone favorite and a wrist favorite.
    ///
    /// Persisted to iCloud key-value store (`NSUbiquitousKeyValueStore`) so the
    /// wrist-favorites follow the user across paired/replaced watches and other
    /// devices signed into the same iCloud account. The published set is the
    /// in-memory source of truth for the UI; KVS is the persistence+sync layer.
    @Published private(set) var watchFavoriteIDs: Set<String> = []

    private static let capDefaultsKey = "watch-media-cap-bytes"
    private static let accessDefaultsKey = "watch-media-last-access"
    /// Stable key for both the legacy local UserDefaults value (migration
    /// source) and the new iCloud KVS value (sync source of truth).
    /// `nonisolated` so the KVS-change notification closure can read it.
    private nonisolated static let favoritesDefaultsKey = "watch-media-favorites"

    /// iCloud key-value store for wrist favorites. `nil` only under the
    /// `-uiTestNoICloud` live-verification flag (never passed in production),
    /// so live UI tests never raise the "Sign in to Apple Account" modal.
    private static var favoritesKVS: NSUbiquitousKeyValueStore? {
        ProcessInfo.processInfo.arguments.contains("-uiTestNoICloud")
            ? nil : NSUbiquitousKeyValueStore.default
    }

    private let baseDirectory: URL
    private var blobsDirectory: URL { baseDirectory.appendingPathComponent("blobs", isDirectory: true) }
    private var manifestURL: URL { baseDirectory.appendingPathComponent("manifest.esw") }

    init(baseDirectory: URL? = nil) {
        let appSupport = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        self.baseDirectory = baseDirectory ?? appSupport.appendingPathComponent("WatchMedia", isDirectory: true)
        self.capBytes = Int64(UserDefaults.standard.object(forKey: Self.capDefaultsKey) as? Int ?? 0)
        try? FileManager.default.createDirectory(at: blobsDirectory, withIntermediateDirectories: true)
        loadAccessDates()
        loadFavorites()
        observeFavoritesFromICloud()
        rescanBlobs()
        loadCachedManifest()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Favorites (Group E — favorite individual items on the watch)

    /// True when `id` is favorited — either tagged on the phone (manifest
    /// `isFavorite`) OR favorited locally on the watch.
    func isFavorite(_ entry: WatchManifestEntry) -> Bool {
        WatchFavorites.isFavorite(entry: entry, watchFavoriteIDs: watchFavoriteIDs)
    }

    /// Toggle the WATCH-LOCAL favorite flag for an item and persist it. (A
    /// phone-favorited item stays starred regardless of the local toggle.)
    func toggleFavorite(id: String) {
        watchFavoriteIDs = WatchFavorites.toggled(watchFavoriteIDs, id: id)
        persistFavorites()
    }

    /// Load favorites from iCloud KVS, migrating any legacy local
    /// UserDefaults value on first run so no existing favorites are lost.
    private func loadFavorites() {
        // Legacy local set (the previous storage backend).
        let localRaw = UserDefaults.standard.stringArray(forKey: Self.favoritesDefaultsKey) ?? []
        let local = Set(localRaw)

        guard let kvs = Self.favoritesKVS else {
            // iCloud suppressed (UI-test flag): behave as before, local-only.
            watchFavoriteIDs = local
            return
        }

        // Pull whatever iCloud already has for this account.
        kvs.synchronize()
        let cloud = (kvs.array(forKey: Self.favoritesDefaultsKey) as? [String]).map(Set.init)

        if let cloud {
            // KVS is the source of truth once it has a value. Union in any
            // legacy local entries the FIRST time we see a cloud value too, so
            // a watch that favorited locally *before* iCloud had anything keeps
            // those favorites instead of having them clobbered by an older
            // (possibly empty) cloud set.
            let merged = cloud.union(local)
            watchFavoriteIDs = merged
            if merged != cloud {
                writeFavoritesToICloud(merged)
            }
        } else if !local.isEmpty {
            // First run after the storage move: KVS has no value yet but local
            // does — seed KVS from the local set, then use KVS going forward.
            watchFavoriteIDs = local
            writeFavoritesToICloud(local)
        } else {
            watchFavoriteIDs = []
        }
    }

    /// Persist the current in-memory favorites to iCloud KVS (and mirror to
    /// local UserDefaults as a belt-and-suspenders offline fallback).
    private func persistFavorites() {
        writeFavoritesToICloud(watchFavoriteIDs)
    }

    /// Single coalesced KVS writer. Also mirrors to local UserDefaults so the
    /// value survives an iCloud-unavailable launch and remains a clean
    /// migration source.
    private func writeFavoritesToICloud(_ ids: Set<String>) {
        let array = Array(ids)
        UserDefaults.standard.set(array, forKey: Self.favoritesDefaultsKey)
        guard let kvs = Self.favoritesKVS else { return }
        kvs.set(array, forKey: Self.favoritesDefaultsKey)
        kvs.synchronize()
    }

    /// Register for cross-device KVS changes so a favorite toggled on another
    /// watch/device updates the published set (on the main actor) and the UI
    /// reflects it live.
    private func observeFavoritesFromICloud() {
        guard Self.favoritesKVS != nil else { return }
        NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default,
            queue: .main
        ) { [weak self] note in
            // Only react when our key actually changed (or on a full reset).
            if let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String],
               !keys.contains(Self.favoritesDefaultsKey) {
                return
            }
            MainActor.assumeIsolated {
                self?.applyExternalFavoritesChange()
            }
        }
    }

    /// Adopt the externally-changed iCloud value as the new in-memory set,
    /// intersected with the current manifest (the same pruning rule applied
    /// elsewhere) so a stale cloud entry can't resurrect a no-longer-synced
    /// item in the Favorites list.
    private func applyExternalFavoritesChange() {
        guard let kvs = Self.favoritesKVS,
              let raw = kvs.array(forKey: Self.favoritesDefaultsKey) as? [String] else { return }
        var incoming = Set(raw)
        if let manifest {
            incoming.formIntersection(Set(manifest.entries.map(\.id)))
        }
        guard incoming != watchFavoriteIDs else { return }
        watchFavoriteIDs = incoming
        // Mirror to local fallback (do NOT re-broadcast to KVS — same value).
        UserDefaults.standard.set(Array(incoming), forKey: Self.favoritesDefaultsKey)
    }

    // MARK: Manifest

    /// Store the sealed manifest exactly as fetched and publish the
    /// decrypted form. Returns false when decryption fails (key not
    /// synced yet / corrupt payload).
    @discardableResult
    func updateManifest(ciphertext: Data, key: SymmetricKey) -> Bool {
        guard let plain = try? WatchMediaCrypto.decrypt(ciphertext, key: key),
              let decoded = try? Self.decoder().decode(WatchManifest.self, from: plain) else {
            return false
        }
        try? ciphertext.write(to: manifestURL)
        manifest = decoded
        pruneRemovedItems()
        return true
    }

    private func loadCachedManifest() {
        guard let key = WatchMediaKeyStore.loadKey(),
              let sealed = try? Data(contentsOf: manifestURL),
              let plain = try? WatchMediaCrypto.decrypt(sealed, key: key),
              let decoded = try? Self.decoder().decode(WatchManifest.self, from: plain) else { return }
        manifest = decoded
        pruneRemovedItems()
    }

    private static func decoder() -> JSONDecoder {
        WatchSyncJSON.decoder()
    }

    /// Drop local blobs whose items left the manifest (deleted on the
    /// phone side).
    private func pruneRemovedItems() {
        guard let manifest else { return }
        let valid = Set(manifest.entries.map(\.id))
        for id in downloadedBytes.keys where !valid.contains(id) {
            removeDownload(id: id)
        }
        // B2: an item that left the manifest (its folder was unsynced on the
        // phone) must also drop out of the watch-local favorites so it can't
        // linger in the Favorites list.
        let prunedFavorites = watchFavoriteIDs.intersection(valid)
        if prunedFavorites != watchFavoriteIDs {
            watchFavoriteIDs = prunedFavorites
            persistFavorites()
        }
    }

    // MARK: Visibility (hidden-remote privacy)

    /// Manifest entries the UI may show. When `revealed` is false (the
    /// default session state), entries flagged `hidden` — sourced from a
    /// remote the user hides on the phone — are excluded. A correct custom
    /// passcode flips `revealed` true for the foreground session only.
    func visibleEntries(revealed: Bool) -> [WatchManifestEntry] {
        WatchHiddenGate.visibleEntries(manifest?.entries ?? [], revealed: revealed)
    }

    /// True when the manifest carries at least one hidden item — gates the
    /// reveal affordance so the passcode pad only matters when there is
    /// actually something hidden to reveal.
    var hasHiddenEntries: Bool {
        WatchHiddenGate.hasHiddenEntries(manifest?.entries ?? [])
    }

    // MARK: Blobs

    func blobURL(id: String) -> URL {
        blobsDirectory.appendingPathComponent("\(id).esw")
    }

    func isDownloaded(id: String) -> Bool {
        downloadedBytes[id] != nil
    }

    /// Adopt a fetched ciphertext file (CloudKit copy or WC transfer)
    /// into the store. The source file is consumed (moved).
    func adoptBlob(id: String, from url: URL) {
        let dest = blobURL(id: id)
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: url, to: dest)
        } catch {
            return
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path)
        downloadedBytes[id] = (attrs?[.size] as? Int64) ?? 0
        touch(id: id)
        enforceCap(protecting: [id])
    }

    func removeDownload(id: String) {
        try? FileManager.default.removeItem(at: blobURL(id: id))
        downloadedBytes.removeValue(forKey: id)
        lastAccess.removeValue(forKey: id)
        persistAccessDates()
    }

    func removeAllDownloads() {
        for id in downloadedBytes.keys {
            try? FileManager.default.removeItem(at: blobURL(id: id))
        }
        downloadedBytes = [:]
        lastAccess = [:]
        persistAccessDates()
    }

    var totalBytes: Int64 {
        downloadedBytes.values.reduce(0, +)
    }

    private func rescanBlobs() {
        var found: [String: Int64] = [:]
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: blobsDirectory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        for url in contents where url.pathExtension == "esw" {
            let id = url.deletingPathExtension().lastPathComponent
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            found[id] = Int64(size)
        }
        downloadedBytes = found
    }

    // MARK: Display (decrypt-on-display)

    /// Decrypt a downloaded blob to a plaintext temp file for display.
    /// Caller owns the returned URL and deletes its parent directory
    /// when the viewer closes.
    func decryptToTemporaryFile(entry: WatchManifestEntry, key: SymmetricKey) throws -> URL {
        let source = blobURL(id: entry.id)
        guard FileManager.default.fileExists(atPath: source.path) else {
            throw WatchMediaCryptoError.corruptPayload
        }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("watch-display-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(displayFileName(for: entry))
        try WatchMediaCrypto.decryptFile(at: source, to: target, key: key)
        touch(id: entry.id)
        return target
    }

    /// Synced blobs are transcoded server-side (phone-side) into known
    /// containers — name the plaintext temp accordingly so AVFoundation
    /// and Image decoders sniff the right format.
    private func displayFileName(for entry: WatchManifestEntry) -> String {
        switch entry.kind {
        case .photo: return "media.heic"
        case .video: return "media.mov"
        case .audio: return "media.m4a"
        }
    }

    // MARK: Recents / access tracking

    func touch(id: String) {
        lastAccess[id] = Date()
        persistAccessDates()
    }

    /// Downloaded items most recently opened first.
    var recentEntries: [WatchManifestEntry] {
        guard let manifest else { return [] }
        return manifest.entries
            .filter { lastAccess[$0.id] != nil && isDownloaded(id: $0.id) }
            .sorted { (lastAccess[$0.id] ?? .distantPast) > (lastAccess[$1.id] ?? .distantPast) }
    }

    private func loadAccessDates() {
        guard let raw = UserDefaults.standard.dictionary(forKey: Self.accessDefaultsKey) as? [String: Double] else { return }
        lastAccess = raw.mapValues { Date(timeIntervalSince1970: $0) }
    }

    private func persistAccessDates() {
        let raw = lastAccess.mapValues { $0.timeIntervalSince1970 }
        UserDefaults.standard.set(raw, forKey: Self.accessDefaultsKey)
    }

    // MARK: Cap enforcement

    func enforceCap(protecting: Set<String> = []) {
        let plan = WatchStorageAccountant.evictionPlan(
            downloadedBytes: downloadedBytes, lastAccess: lastAccess,
            capBytes: capBytes, protected: protecting)
        guard !plan.evicted.isEmpty else { return }
        for id in plan.evicted {
            try? FileManager.default.removeItem(at: blobURL(id: id))
        }
        // One publish + one UserDefaults write for the whole pass.
        downloadedBytes = plan.downloadedBytes
        lastAccess = plan.lastAccess
        persistAccessDates()
    }
}
