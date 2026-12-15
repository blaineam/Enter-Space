//
//  WatchStorageAccountant.swift
//  WatchSyncKit
//
//  Pure storage-accounting + cap-eviction logic for the watch's local
//  media store. The watch keeps every blob it can; when the user sets
//  a footprint cap, least-recently-accessed items are evicted first
//  (they remain in the manifest and can be re-downloaded on demand).
//  No I/O — hermetic for tests; WatchLibraryStore executes the result.
//

import Foundation

/// One locally stored blob as the accountant sees it.
public struct WatchStoredItem: Equatable, Sendable {
    public let id: String
    /// Encrypted bytes on disk (the honest footprint number).
    public let bytes: Int64
    /// Last time the user opened the item (or its download time).
    public let lastAccess: Date

    public init(id: String, bytes: Int64, lastAccess: Date) {
        self.id = id
        self.bytes = bytes
        self.lastAccess = lastAccess
    }
}

public enum WatchStorageAccountant {

    public static func totalBytes(_ items: [WatchStoredItem]) -> Int64 {
        items.reduce(0) { $0 + $1.bytes }
    }

    /// IDs to evict (oldest access first) until the remaining footprint
    /// fits under `capBytes`. `capBytes <= 0` means "no cap" — nothing
    /// is ever evicted. `protected` IDs (e.g. an item currently being
    /// played) are never evicted even if that leaves the store over cap.
    public static func evictionList(
        items: [WatchStoredItem],
        capBytes: Int64,
        protected: Set<String> = []
    ) -> [String] {
        guard capBytes > 0 else { return [] }
        var remaining = totalBytes(items)
        guard remaining > capBytes else { return [] }

        var evict: [String] = []
        for item in items.sorted(by: { $0.lastAccess < $1.lastAccess }) {
            if remaining <= capBytes { break }
            guard !protected.contains(item.id) else { continue }
            evict.append(item.id)
            remaining -= item.bytes
        }
        return evict
    }

    /// Result of one cap pass: what to delete from disk plus the surviving
    /// maps, so the caller commits state (and persists) exactly once.
    public struct EvictionPlan: Equatable, Sendable {
        public let evicted: [String]
        public let downloadedBytes: [String: Int64]
        public let lastAccess: [String: Date]
    }

    /// Single-pass cap enforcement over the store's raw maps. Evicting one id
    /// at a time and re-persisting the access map per id is O(n²) and blew
    /// the 2s WatchConnectivity background-action CPU watchdog on big libraries.
    public static func evictionPlan(
        downloadedBytes: [String: Int64],
        lastAccess: [String: Date],
        capBytes: Int64,
        protected: Set<String> = []
    ) -> EvictionPlan {
        let items = downloadedBytes.map { id, bytes in
            WatchStoredItem(id: id, bytes: bytes, lastAccess: lastAccess[id] ?? .distantPast)
        }
        let evicted = evictionList(items: items, capBytes: capBytes, protected: protected)
        guard !evicted.isEmpty else {
            return EvictionPlan(evicted: [], downloadedBytes: downloadedBytes, lastAccess: lastAccess)
        }
        var bytes = downloadedBytes
        var access = lastAccess
        for id in evicted {
            bytes.removeValue(forKey: id)
            access.removeValue(forKey: id)
        }
        return EvictionPlan(evicted: evicted, downloadedBytes: bytes, lastAccess: access)
    }
}
