//
//  WatchWCPushReconciler.swift
//  WatchSyncKit
//
//  Pure reconciliation for the DIRECT WatchConnectivity media push
//  (phone → watch). When the watch is reachable, the phone proactively
//  pushes each item's encrypted media file with `WCSession.transferFile`
//  rather than waiting for the watch to pull it from CloudKit — large
//  video CKAsset downloads are unreliable on watchOS (see
//  WatchSyncTransport notes), so WC is now the PRIMARY path for delivery
//  while the phone is nearby and CloudKit is the phone-off fallback.
//
//  This type owns only the DECISION of what to (re)transfer; the manager
//  performs the actual `transferFile`. Keeping it pure makes the
//  "don't re-push what the watch already has, at the version it has it"
//  contract unit-testable without WCSession.
//

import Foundation

/// One unit of delivery state the reconciler tracks on the PHONE side: for
/// each item id, the version the phone has most recently *handed to*
/// `transferFile`. transferFile queues + delivers in the background, so the
/// phone records the version at enqueue time; a version bump (re-transcode)
/// re-pushes, a same-version item is skipped.
public struct WatchWCDeliveryLedger: Codable, Equatable, Sendable {
    /// itemID → version last enqueued for WC transfer.
    public var delivered: [String: String]

    public init(delivered: [String: String] = [:]) {
        self.delivered = delivered
    }

    /// Record that `id`@`version` was just handed to transferFile.
    public mutating func markEnqueued(id: String, version: String) {
        delivered[id] = version
    }

    /// Forget items no longer in the library (deleted on the phone) so the
    /// ledger doesn't grow unbounded and a re-added id is treated as new.
    public mutating func prune(keepingOnly ids: Set<String>) {
        for id in delivered.keys where !ids.contains(id) {
            delivered.removeValue(forKey: id)
        }
    }
}

public enum WatchWCPushReconciler {

    /// Decide which manifest entries still need a WC transfer to the watch.
    ///
    /// An entry is pushed when its media blob is CACHED on the phone (the
    /// engine wrote `<id>.esw`) AND the watch has not already been handed
    /// THIS version of it. Already-delivered-at-this-version entries are
    /// skipped so a no-change pass doesn't re-send gigabytes of video.
    ///
    /// - Parameters:
    ///   - manifestEntries: the items the library currently contains.
    ///   - cachedItemIDs: item ids whose ciphertext blob exists in the
    ///     phone blob cache (only these can be transferred — the file must
    ///     exist on disk for `transferFile`).
    ///   - ledger: what the phone has already enqueued, by version.
    /// - Returns: ids to transfer now, in manifest order (stable).
    public static func pendingTransfers(
        manifestEntries: [WatchManifestEntry],
        cachedItemIDs: Set<String>,
        ledger: WatchWCDeliveryLedger
    ) -> [String] {
        manifestEntries.compactMap { entry in
            guard cachedItemIDs.contains(entry.id) else { return nil }
            if ledger.delivered[entry.id] == entry.version { return nil }
            return entry.id
        }
    }
}
