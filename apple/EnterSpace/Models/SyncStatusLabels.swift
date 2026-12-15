//
//  SyncStatusLabels.swift
//  EnterSpace
//
//  The words the screen shows for a status. Kept apart from the enums on
//  purpose: their raw values are the PERSISTED identifiers -- "Rate Limited"
//  is written into every execution record ever saved, "Up to Date" into every
//  pin -- and must stay English forever, which is exactly why they can never
//  be shown. The run-details header did `status.rawValue.capitalized` and
//  wrote "Completed" in Japanese.
//

import Foundation

extension ScheduledSync.SyncStatus {
    /// Catalog-backed label for the run-details header. Reuses the keys the
    /// status row and the failure classifier already show, so the three
    /// agree on a word in every language.
    var localizedLabel: String {
        switch self {
        case .pending:     return String(localized: "Pending")
        case .running:     return String(localized: "Running")
        case .completed:   return String(localized: "Completed")
        case .failed:      return String(localized: "Failed")
        case .cancelled:   return String(localized: "Cancelled")
        case .rateLimited: return String(localized: "Rate limited")
        case .interrupted: return String(localized: "Interrupted")
        }
    }
}

extension OfflinePinSyncStatus {
    /// Catalog-backed label for the Offline Files list. The Shortcuts entity
    /// keeps exposing the raw value: user-built shortcuts match on it.
    var localizedLabel: String {
        switch self {
        case .never:          return String(localized: "Never synced")
        case .syncing:        return String(localized: "Syncing…")
        case .upToDate:       return String(localized: "Up to date")
        case .failed:         return String(localized: "Failed")
        case .skippedNetwork: return String(localized: "Waiting for Wi-Fi")
        case .paused:         return String(localized: "Paused")
        }
    }
}
