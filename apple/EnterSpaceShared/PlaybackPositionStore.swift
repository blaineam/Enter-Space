//
//  PlaybackPositionStore.swift
//  EnterSpaceShared
//
//  Stores and retrieves playback positions in iCloud KV Store.
//  Shared across iOS, macOS, and tvOS.
//

import Foundation

extension Notification.Name {
    static let recentlyPlayedDidChange = Notification.Name("recentlyPlayedDidChange")
}

// MARK: - Recently Played Item

/// A recently played media item
nonisolated struct RecentlyPlayedItem: Identifiable {
    let id: String // "remote:path"
    let remote: String
    let path: String
    let position: Double
    let lastPlayedDate: Date
    var displayName: String { (path as NSString).lastPathComponent }
    var parentPath: String { (("/" + path) as NSString).deletingLastPathComponent }
}

// MARK: - Playback Position Store

/// Stores and retrieves playback positions. Default storage is iCloud
/// KVS for cross-device sync; when the user opts out of iCloud
/// integration via SharedData.iCloudSyncEnabled, NEW writes go to a
/// local UserDefaults mirror keyed identically. Reads check both so
/// items written before opt-out remain accessible.
enum PlaybackPositionStore {
    private static var store: NSUbiquitousKeyValueStore { .gatedDefault }
    private static let localStore = UserDefaults(suiteName: ESAppGroup.id) ?? UserDefaults.standard
    private static let prefix = "playbackPosition:"
    private static let timestampPrefix = "playbackTimestamp:"
    /// Comic-page bookmarks live under their own key prefix so they don't
    /// collide with media playback positions and aren't subject to the
    /// `>5` "treat as beginning" threshold that's appropriate for seconds
    /// but nonsensical for page indexes (page 0-4 are real pages, not noise).
    private static let comicPagePrefix = "comicPage:"

    /// True when the user has opted out of iCloud integration. New
    /// writes route through `localStore` only; reads still consult
    /// `store` (KVS) as a fallback so cross-device state from before
    /// opt-out is preserved.
    private static var useLocalOnly: Bool { !SharedData.iCloudSyncEnabled }

    /// Tiny sink type so the same `save` body can hit either KVS or
    /// local UserDefaults without a branch per call.
    private enum WriteSink {
        case cloud(NSUbiquitousKeyValueStore)
        case local(UserDefaults)
        func set(_ value: Double, forKey key: String) {
            switch self {
            case .cloud(let s): s.set(value, forKey: key)
            case .local(let u): u.set(value, forKey: key)
            }
        }
        func synchronize() {
            switch self {
            case .cloud(let s): s.synchronize()
            case .local(let u): u.synchronize()
            }
        }
    }

    /// Read a Double from local first (when iCloud opt-out is on) or
    /// cloud first (default), falling back to the other side. Returns
    /// 0 if neither has it. Lets us read cross-device state even after
    /// the user opts out of iCloud sync.
    private static func readDouble(_ key: String) -> Double {
        if useLocalOnly {
            if localStore.object(forKey: key) != nil { return localStore.double(forKey: key) }
            return store.double(forKey: key)
        } else {
            if store.object(forKey: key) != nil { return store.double(forKey: key) }
            return localStore.double(forKey: key)
        }
    }

    /// NSUbiquitousKeyValueStore caps keys at 128 UTF-16 code units.
    /// Going over throws NSInvalidArgumentException → app crash. Long
    /// local file paths (iCloud Drive nested folders, share-extension
    /// inbox URLs) blow past that easily, so we silently skip the
    /// iCloud-sync write for those entries — the file plays fine,
    /// playback position just doesn't persist across devices for it.
    /// Picked conservatively to leave headroom for the prefix itself.
    private static let maxKeyUTF16Length = 120

    /// Maximum number of recently played items to keep
    private static let maxRecentItems = 30

    /// Saves a playback position. Positions <= 5s are stored as 0 (completed/beginning).
    /// Use `remove()` to fully delete an entry from recently played.
    ///
    /// Writes go to BOTH the iCloud KVS (when sync is enabled) AND the
    /// local UserDefaults mirror. The dual write protects against
    /// "Clear iCloud Synced Data" wiping the KVS and orphaning all
    /// recently-played history on this device — before the mirror was
    /// kept up to date, a clear-iCloud action effectively wiped every
    /// device's local view too. localStore is also the canonical source
    /// when iCloud opt-out is on, so this keeps both write paths through
    /// the same code without an opt-out branch.
    static func save(remote: String, path: String, position: Double) {
        guard SharedData.recentlyPlayedEnabled else { return }
        let key = "\(prefix)\(remote):\(path)"
        let tsKey = "\(timestampPrefix)\(remote):\(path)"
        let safeForKVS = key.utf16.count <= maxKeyUTF16Length
                      && tsKey.utf16.count <= maxKeyUTF16Length

        let value = max(0, position)
        let timestamp = Date().timeIntervalSince1970

        // Always mirror to local — even iCloud-sync-on writes — so a
        // KVS wipe (Clear iCloud Synced Data, or this device dropping
        // off the iCloud account) doesn't strand history. Long-path
        // entries that wouldn't fit KVS still land here.
        localStore.set(value, forKey: key)
        localStore.set(timestamp, forKey: tsKey)
        localStore.synchronize()

        // iCloud KVS write only when sync is on AND the key fits.
        // NSUbiquitousKeyValueStore caps keys at 128 UTF-16 code units;
        // going over throws NSInvalidArgumentException and crashes
        // the app, so deep local-file paths intentionally skip the
        // cloud write.
        if !useLocalOnly && safeForKVS {
            store.set(value, forKey: key)
            store.set(timestamp, forKey: tsKey)
            store.synchronize()
        }

        // Prune old entries beyond the limit
        pruneOldEntries()

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .recentlyPlayedDidChange, object: nil)
        }
    }

    /// Returns saved position for resume, or nil if at beginning/completed
    static func load(remote: String, path: String) -> Double? {
        let key = "\(prefix)\(remote):\(path)"
        guard key.utf16.count <= maxKeyUTF16Length else { return nil }
        let value = readDouble(key)
        return value > 5 ? value : nil
    }

    static func remove(remote: String, path: String) {
        let key = "\(prefix)\(remote):\(path)"
        let tsKey = "\(timestampPrefix)\(remote):\(path)"
        guard key.utf16.count <= maxKeyUTF16Length,
              tsKey.utf16.count <= maxKeyUTF16Length else { return }
        // Always remove from BOTH stores — the entry may live in either
        // depending on whether iCloud sync was on at write time.
        store.removeObject(forKey: key)
        store.removeObject(forKey: tsKey)
        store.synchronize()
        localStore.removeObject(forKey: key)
        localStore.removeObject(forKey: tsKey)
        localStore.synchronize()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .recentlyPlayedDidChange, object: nil)
        }
    }

    /// Returns all recently played items, filtering out any from hidden remotes.
    /// Items with position 0 are included (completed playback). Merges entries
    /// from both stores (iCloud KVS + local mirror) so the user sees everything
    /// regardless of when iCloud sync was on/off when each entry was written.
    static func recentlyPlayed(hiddenRemotes: Set<String> = []) -> [RecentlyPlayedItem] {
        store.synchronize()
        var dict = store.dictionaryRepresentation
        // Local mirror entries override KVS entries on key collision —
        // a local write happened more recently if the user opted out
        // since the last cloud write.
        for (k, v) in localStore.dictionaryRepresentation() where dict[k] == nil {
            dict[k] = v
        }
        var items: [RecentlyPlayedItem] = []
        for (key, value) in dict {
            guard key.hasPrefix(prefix),
                  let position = value as? Double else { continue }
            let remainder = String(key.dropFirst(prefix.count))
            // remainder is "remote:path" -- split on first ":"
            guard let colonIndex = remainder.firstIndex(of: ":") else { continue }
            let remote = String(remainder[remainder.startIndex..<colonIndex])
            let path = String(remainder[remainder.index(after: colonIndex)...])
            guard !hiddenRemotes.contains(remote) else { continue }
            // Only include items that have a timestamp (not orphaned position keys)
            let tsKey = "\(timestampPrefix)\(remote):\(path)"
            let timestamp = dict[tsKey] as? Double ?? 0
            guard timestamp > 0 else { continue }
            let date = Date(timeIntervalSince1970: timestamp)
            items.append(RecentlyPlayedItem(id: "\(remote):\(path)", remote: remote, path: path, position: position, lastPlayedDate: date))
        }
        return items.sorted { $0.lastPlayedDate > $1.lastPlayedDate }
    }

    /// Removes all recently played entries from BOTH stores so opt-out
    /// users still see Clear All take effect on residual cloud entries.
    static func clearAll() {
        let cloudDict = store.dictionaryRepresentation
        for key in cloudDict.keys where key.hasPrefix(prefix) || key.hasPrefix(timestampPrefix) {
            store.removeObject(forKey: key)
        }
        store.synchronize()
        let localDict = localStore.dictionaryRepresentation()
        for key in localDict.keys where key.hasPrefix(prefix) || key.hasPrefix(timestampPrefix) {
            localStore.removeObject(forKey: key)
        }
        localStore.synchronize()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .recentlyPlayedDidChange, object: nil)
        }
    }

    /// Remove the oldest entries if we exceed the max limit
    private static func pruneOldEntries() {
        let all = recentlyPlayed()
        guard all.count > maxRecentItems else { return }
        let toRemove = all.suffix(from: maxRecentItems)
        for item in toRemove {
            remove(remote: item.remote, path: item.path)
        }
    }

    // MARK: - Comic page bookmarks

    /// Save the user's current page in a comic archive (CBZ/CBT/CB7/CBR).
    /// Stored under `comicPagePrefix` keyed by the SOURCE archive's
    /// remote + path (not the per-session extract folder) so the
    /// bookmark follows the file across devices via iCloud KVS.
    /// `page` is the 0-based index of the currently displayed page.
    static func saveComicPage(remote: String, path: String, page: Int) {
        guard SharedData.recentlyPlayedEnabled else { return }
        let key = "\(comicPagePrefix)\(remote):\(path)"
        let safeForKVS = key.utf16.count <= maxKeyUTF16Length
        let value = max(0, Double(page))

        localStore.set(value, forKey: key)
        localStore.synchronize()
        if !useLocalOnly && safeForKVS {
            store.set(value, forKey: key)
            store.synchronize()
        }
    }

    /// Load the user's saved current page for a comic archive. Returns
    /// nil if no page has been saved. Unlike `load(remote:path:)` for
    /// media playback, page 0 is a valid saved position (it just means
    /// "first page") — we use absence of the key, not a numeric
    /// threshold, to distinguish "no bookmark" from "bookmark at start".
    static func loadComicPage(remote: String, path: String) -> Int? {
        let key = "\(comicPagePrefix)\(remote):\(path)"
        guard key.utf16.count <= maxKeyUTF16Length else { return nil }
        if useLocalOnly {
            if localStore.object(forKey: key) != nil {
                return Int(localStore.double(forKey: key))
            }
            if store.object(forKey: key) != nil {
                return Int(store.double(forKey: key))
            }
        } else {
            if store.object(forKey: key) != nil {
                return Int(store.double(forKey: key))
            }
            if localStore.object(forKey: key) != nil {
                return Int(localStore.double(forKey: key))
            }
        }
        return nil
    }

    /// Clear the saved page for a comic. Called when the user explicitly
    /// resets progress (not currently surfaced in UI, but useful for
    /// "Mark as Unread"-style features down the line).
    static func clearComicPage(remote: String, path: String) {
        let key = "\(comicPagePrefix)\(remote):\(path)"
        guard key.utf16.count <= maxKeyUTF16Length else { return }
        store.removeObject(forKey: key)
        store.synchronize()
        localStore.removeObject(forKey: key)
        localStore.synchronize()
    }
}
