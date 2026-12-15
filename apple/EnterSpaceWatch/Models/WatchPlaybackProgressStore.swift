//
//  WatchPlaybackProgressStore.swift
//  EnterSpaceWatch
//
//  Recently-played history + resume-playback positions for the wrist
//  player, persisted and synced via iCloud key-value store
//  (`NSUbiquitousKeyValueStore`) exactly like WatchLibraryStore's wrist
//  favorites.
//
//  CROSS-DEVICE FORMAT (deliberate reuse)
//  --------------------------------------
//  The phone / iPad / Mac / Apple TV all share `PlaybackPositionStore`
//  (EnterSpaceShared), which keys resume positions in the SAME iCloud KVS
//  under:
//      playbackPosition:<remote>:<path>   → Double seconds
//      playbackTimestamp:<remote>:<path>  → Double epoch (lastPlayed)
//  The watch's manifest entries carry the IDENTICAL `remote` + `path` of
//  the source file, so by writing the EXACT SAME keys here the watch's
//  "resume where you left off" cross-syncs with the big-screen apps and
//  vice-versa: pause a video on Apple TV, pick it up on the watch. This
//  file is NOT compiled into the watch target's copy of EnterSpaceShared
//  (the shared folder is excluded from EnterSpaceWatch), so it re-creates
//  the same key contract independently rather than importing the type.
//
//  PRIVACY
//  -------
//  HIDDEN items (passcode-gated, `entry.hidden == true`) are NEVER recorded
//  and never surfaced — a hidden item must not leak into a synced recents
//  list that other signed-in devices can read.
//

import Foundation
import Combine

@MainActor
final class WatchPlaybackProgressStore: ObservableObject {

    static let shared = WatchPlaybackProgressStore()

    /// itemID (manifest entry id) → resume info. Published so the Recently
    /// Played UI updates live as playback progresses and as external (other
    /// device) changes arrive.
    @Published private(set) var progress: [String: WatchPlaybackProgress] = [:]

    // MARK: KVS key contract (shared with EnterSpaceShared.PlaybackPositionStore)

    // `nonisolated` so the KVS-change notification closure (nonisolated) can
    // read them while filtering changed keys — same pattern WatchLibraryStore
    // uses for its favorites key.
    private nonisolated static let positionPrefix = "playbackPosition:"
    private nonisolated static let timestampPrefix = "playbackTimestamp:"
    /// NSUbiquitousKeyValueStore caps keys at 128 UTF-16 code units; going
    /// over throws and crashes. Deep paths skip the cloud write (position
    /// still tracked locally), mirroring the phone-side guard.
    private static let maxKeyUTF16Length = 120
    /// Keep at most this many recently-played entries (LRU by lastPlayed).
    private static let maxRecentItems = 30
    /// Below this many seconds in, a position is "the beginning" / a finished
    /// item — not a resumable mid-point. Matches the phone-side threshold.
    static let minResumeSeconds: Double = 5
    /// Don't resume past this fraction of the duration — a near-the-end
    /// position is effectively "watched", so start it fresh.
    static let maxResumeFraction: Double = 0.95

    /// iCloud KVS, or `nil` under the `-uiTestNoICloud` live-verification flag
    /// (never passed in production) so live UI tests never raise the
    /// "Sign in to Apple Account" modal. Same gate WatchLibraryStore uses.
    private static var kvs: NSUbiquitousKeyValueStore? {
        ProcessInfo.processInfo.arguments.contains("-uiTestNoICloud")
            ? nil : NSUbiquitousKeyValueStore.default
    }

    /// itemID → (remote, path), rebuilt from the current manifest so we can
    /// derive the cross-device KVS keys (which are remote:path-based) and
    /// prune entries whose item left the manifest.
    private var identityByID: [String: (remote: String, path: String)] = [:]

    init() {
        observeExternalChanges()
        loadFromICloud()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: Manifest binding (identity + pruning)

    /// Adopt the current manifest: learn each item's (remote, path) so we can
    /// build KVS keys, and DROP any recorded progress whose item is no longer
    /// in the manifest (folder unsynced on the phone) — the same rule
    /// WatchLibraryStore applies to favorites.
    func bind(manifest: WatchManifest?) {
        guard let manifest else { return }
        var identity: [String: (remote: String, path: String)] = [:]
        for e in manifest.entries {
            identity[e.id] = (e.remote, e.path)
        }
        identityByID = identity
        let valid = Set(manifest.entries.map(\.id))
        let pruned = progress.filter { valid.contains($0.key) }
        if pruned.count != progress.count {
            progress = pruned
        }
    }

    // MARK: Recording (called from WatchPlayerModel)

    /// Record the current playback position for an item. Hidden items are a
    /// no-op (privacy). `position` <= `minResumeSeconds` records 0 (treated as
    /// "completed / at start" — kept in recents but won't resume).
    func record(entry: WatchManifestEntry, position: Double, duration: Double) {
        guard !entry.hidden else { return }
        let value = max(0, position)
        let now = Date()
        progress[entry.id] = WatchPlaybackProgress(
            id: entry.id, position: value, duration: max(0, duration), lastPlayed: now)
        identityByID[entry.id] = (entry.remote, entry.path)
        writeToICloud(entry: entry, position: value, lastPlayed: now)
        pruneOverCap()
    }

    /// Mark an item finished — clear its resume so it starts from the top next
    /// time, but keep it in recents (position 0) like the phone side does.
    func markComplete(entry: WatchManifestEntry) {
        guard !entry.hidden else { return }
        record(entry: entry, position: 0, duration: progress[entry.id]?.duration ?? 0)
    }

    /// The saved resume position for an item IF it's a sensible mid-point
    /// (more than `minResumeSeconds` in and below `maxResumeFraction` of the
    /// duration). Returns nil for hidden items, completed items, or items with
    /// no saved progress — the caller then starts from 0.
    func resumePosition(for entry: WatchManifestEntry) -> Double? {
        guard !entry.hidden, let p = progress[entry.id] else { return nil }
        guard p.position > Self.minResumeSeconds else { return nil }
        if p.duration > 0, p.position > p.duration * Self.maxResumeFraction { return nil }
        return p.position
    }

    // MARK: Recently played (UI)

    /// Items the user recently played, most recent first, EXCLUDING hidden
    /// items. Resolved against the supplied visible-entry list so a recents
    /// row only appears for media the user can currently see (and so hidden
    /// items never surface even if a stale cloud entry exists).
    func recentlyPlayed(in entries: [WatchManifestEntry]) -> [WatchRecentlyPlayed] {
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return progress.values
            .compactMap { rec -> WatchRecentlyPlayed? in
                guard let entry = byID[rec.id], !entry.hidden else { return nil }
                return WatchRecentlyPlayed(entry: entry, progress: rec)
            }
            .sorted { $0.progress.lastPlayed > $1.progress.lastPlayed }
    }

    /// Remove an item from recently-played entirely (clears resume too).
    func remove(entry: WatchManifestEntry) {
        progress.removeValue(forKey: entry.id)
        removeFromICloud(remote: entry.remote, path: entry.path)
    }

    // MARK: iCloud KVS persistence

    private func positionKey(remote: String, path: String) -> String {
        "\(Self.positionPrefix)\(remote):\(path)"
    }
    private func timestampKey(remote: String, path: String) -> String {
        "\(Self.timestampPrefix)\(remote):\(path)"
    }

    private func writeToICloud(entry: WatchManifestEntry, position: Double, lastPlayed: Date) {
        guard let kvs = Self.kvs else { return }
        let pKey = positionKey(remote: entry.remote, path: entry.path)
        let tKey = timestampKey(remote: entry.remote, path: entry.path)
        guard pKey.utf16.count <= Self.maxKeyUTF16Length,
              tKey.utf16.count <= Self.maxKeyUTF16Length else { return }
        kvs.set(position, forKey: pKey)
        kvs.set(lastPlayed.timeIntervalSince1970, forKey: tKey)
        kvs.synchronize()
    }

    private func removeFromICloud(remote: String, path: String) {
        guard let kvs = Self.kvs else { return }
        let pKey = positionKey(remote: remote, path: path)
        let tKey = timestampKey(remote: remote, path: path)
        guard pKey.utf16.count <= Self.maxKeyUTF16Length,
              tKey.utf16.count <= Self.maxKeyUTF16Length else { return }
        kvs.removeObject(forKey: pKey)
        kvs.removeObject(forKey: tKey)
        kvs.synchronize()
    }

    /// Rebuild the in-memory `progress` map from KVS. Keys are remote:path
    /// (cross-device format); we re-derive each item id with the same
    /// SHA-256(remote NUL path) the manifest uses so entries line up.
    private func loadFromICloud() {
        guard let kvs = Self.kvs else { return }
        kvs.synchronize()
        let dict = kvs.dictionaryRepresentation
        var rebuilt: [String: WatchPlaybackProgress] = [:]
        for (key, value) in dict where key.hasPrefix(Self.positionPrefix) {
            guard let position = value as? Double else { continue }
            let remainder = String(key.dropFirst(Self.positionPrefix.count))
            guard let colon = remainder.firstIndex(of: ":") else { continue }
            let remote = String(remainder[remainder.startIndex..<colon])
            let path = String(remainder[remainder.index(after: colon)...])
            let tKey = "\(Self.timestampPrefix)\(remote):\(path)"
            let ts = dict[tKey] as? Double ?? 0
            guard ts > 0 else { continue }   // skip orphaned position keys
            let id = WatchManifestEntry.itemID(remote: remote, path: path)
            rebuilt[id] = WatchPlaybackProgress(
                id: id, position: position, duration: 0,
                lastPlayed: Date(timeIntervalSince1970: ts))
        }
        progress = rebuilt
    }

    /// Live-update when another signed-in device records progress.
    private func observeExternalChanges() {
        guard Self.kvs != nil else { return }
        NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default,
            queue: .main
        ) { [weak self] note in
            if let keys = note.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String],
               !keys.contains(where: { $0.hasPrefix(Self.positionPrefix) || $0.hasPrefix(Self.timestampPrefix) }) {
                return
            }
            MainActor.assumeIsolated {
                self?.loadFromICloud()
            }
        }
    }

    /// Trim recents to `maxRecentItems` (LRU by lastPlayed), removing the
    /// oldest from KVS too.
    private func pruneOverCap() {
        guard progress.count > Self.maxRecentItems else { return }
        let ordered = progress.values.sorted { $0.lastPlayed > $1.lastPlayed }
        for rec in ordered.dropFirst(Self.maxRecentItems) {
            progress.removeValue(forKey: rec.id)
            if let ident = identityByID[rec.id] {
                removeFromICloud(remote: ident.remote, path: ident.path)
            }
        }
    }
}

// MARK: - Value types

/// One recorded resume point.
struct WatchPlaybackProgress {
    let id: String
    /// Resume position in seconds (0 == start / finished).
    let position: Double
    /// Total duration in seconds when known (0 == unknown, e.g. an entry
    /// rebuilt from KVS where only position+timestamp are stored).
    let duration: Double
    let lastPlayed: Date

    /// 0...1 watched fraction, or nil when duration is unknown.
    var fraction: Double? {
        guard duration > 0 else { return nil }
        return min(1, max(0, position / duration))
    }
}

/// A recently-played row: the resolved manifest entry plus its progress.
struct WatchRecentlyPlayed: Identifiable {
    let entry: WatchManifestEntry
    let progress: WatchPlaybackProgress
    var id: String { entry.id }
}
