//
//  WatchSyncPriority.swift
//  WatchSyncKit
//
//  The order media travels to the watch: what the wearer can see first.
//  Music, then photos, then videos, and only then anything hidden behind the
//  passcode (music, photos, videos in that same order). The phone prepares
//  items in this order and the watch downloads them in it, so a large hidden
//  folder can no longer hold up the songs someone is waiting for.
//

import Foundation

public nonisolated enum WatchSyncPriority {

    /// Lower goes first.
    public static func rank(kind: WatchMediaKind, hidden: Bool) -> Int {
        let byKind: Int
        switch kind {
        case .audio: byKind = 0
        case .photo: byKind = 1
        default: byKind = 2
        }
        return (hidden ? 3 : 0) + byKind
    }

    /// `entries` in sync order. Stable: items of one rank keep their order.
    public static func ordered(_ entries: [WatchManifestEntry]) -> [WatchManifestEntry] {
        entries.enumerated()
            .sorted { a, b in
                let ra = rank(kind: a.element.kind, hidden: a.element.hidden)
                let rb = rank(kind: b.element.kind, hidden: b.element.hidden)
                return ra != rb ? ra < rb : a.offset < b.offset
            }
            .map(\.element)
    }
}
