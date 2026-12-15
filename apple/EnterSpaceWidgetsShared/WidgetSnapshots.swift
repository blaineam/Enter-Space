//
//  WidgetSnapshots.swift
//  EnterSpaceWidgetsShared
//
//  Shared, Foundation-only payloads the MAIN APP writes and the
//  EnterSpaceWidgets extension reads — via the App Group container.
//
//  The widget extension runs in its own process and can't reach the app's
//  live stores (BandwidthStore, RemoteSpaceStore, the sync managers, the
//  encrypted media cache) directly. So the app distils each feature down to
//  a tiny, self-contained snapshot and writes it into the App-Group sandbox;
//  the widget's TimelineProvider reads only those snapshots.
//
//  This file is compiled into BOTH the main app target (so it can WRITE) and
//  the widget extension (so it can READ). It is deliberately Foundation-only
//  (Codable) with NO dependency on the rest of EnterSpaceShared, so it stays
//  cheap to compile into the small extension binary. Mirrors the proven
//  WatchComplicationSharing pattern in WatchSyncKit.
//

import Foundation

// MARK: - App Group plumbing

/// File + suite names shared between the app (writer) and the widget
/// extension (reader). Centralised so the two can never drift on a key.
public enum WidgetSharing {

    /// App Group container both the main app and the widget extension belong
    /// to. Same group the watch complication and share extension use.
    public static let appGroupID = "group.com.blainemiller.ReSpace"

    /// Whether the App Group container actually resolves (entitlement bound).
    /// The app guards writes on this; the widget falls back to empty state.
    public static var isAvailable: Bool {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil
    }

    /// Snapshot file names inside the App Group container. One small JSON per
    /// widget kind so a write for one widget never rewrites another's bytes.
    public enum File: String {
        case photo   = "widget-photo.json"
        case storage = "widget-storage.json"
        case bandwidth = "widget-bandwidth.json"
        case sync    = "widget-sync.json"
    }

    /// Container root, or nil when the entitlement isn't bound.
    public static func containerURL(_ fm: FileManager = .default) -> URL? {
        fm.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
    }

    /// URL of a given snapshot file, or nil when the container is unavailable.
    public static func url(_ file: File, fm: FileManager = .default) -> URL? {
        containerURL(fm)?.appendingPathComponent(file.rawValue)
    }

    /// Subdirectory (created on demand) where the photo widget's pre-rendered
    /// thumbnail JPEGs live. Rendering full media in-widget is too heavy and
    /// the originals are encrypted, so the app writes small posters here and
    /// the widget just loads the bytes.
    public static func photoThumbsDirectory(_ fm: FileManager = .default) -> URL? {
        guard let root = containerURL(fm) else { return nil }
        let dir = root.appendingPathComponent("widget-photo-thumbs", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Subdirectory (created on demand) where the storage dashboard widget's
    /// pre-rendered provider-icon PNGs live. The branded provider art lives in
    /// the APP's asset catalog, which the widget extension can't read — so the
    /// app rasterises each provider's icon (branded asset or SF Symbol fallback)
    /// into a small PNG here and the widget just loads the bytes, mirroring how
    /// `photoThumbsDirectory` ships photo thumbnails.
    public static func storageIconsDirectory(_ fm: FileManager = .default) -> URL? {
        guard let root = containerURL(fm) else { return nil }
        let dir = root.appendingPathComponent("widget-storage-icons", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: Codable I/O

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }
    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// Atomically write a snapshot. No-op (returns false) when the container
    /// isn't bound. Never throws into the caller — a failed widget write must
    /// not break a sync.
    @discardableResult
    public static func write<T: Encodable>(_ value: T, to file: File) -> Bool {
        guard let url = url(file) else { return false }
        do {
            let data = try encoder().encode(value)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Read + decode a snapshot, or nil when missing / unreadable.
    public static func read<T: Decodable>(_ type: T.Type, from file: File) -> T? {
        guard let url = url(file),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder().decode(type, from: data)
    }
}

// MARK: - 1. Photo slideshow

/// One photo the slideshow widget can show: a stable id, display name, the
/// app deep-link to open it, and the file name of a pre-rendered thumbnail
/// JPEG inside `photoThumbsDirectory`. The widget loads that JPEG (it can't
/// decode the encrypted original).
public struct WidgetPhotoItem: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    /// File name (not full path) inside `WidgetSharing.photoThumbsDirectory`.
    public let thumbFile: String
    /// `enterspace://…` URL that opens this photo's folder in the app.
    public let deepLink: String?

    public init(id: String, name: String, thumbFile: String, deepLink: String?) {
        self.id = id
        self.name = name
        self.thumbFile = thumbFile
        self.deepLink = deepLink
    }
}

public struct WidgetPhotoSnapshot: Codable, Equatable, Sendable {
    public var updated: Date
    public var items: [WidgetPhotoItem]
    public init(updated: Date = Date(), items: [WidgetPhotoItem]) {
        self.updated = updated
        self.items = items
    }
    public static let empty = WidgetPhotoSnapshot(items: [])
}

// MARK: - 2. Storage dashboard

/// One storage location's capacity for the dashboard widget.
public struct WidgetStorageLocation: Codable, Equatable, Sendable {
    public let remote: String
    public let used: Int64?
    public let free: Int64?
    public let total: Int64?
    /// `enterspace://<remote>` deep-link into the file browser.
    public let deepLink: String?
    /// rclone backend type for this remote (e.g. "s3", "drive", "local").
    /// Used by the widget purely for an `internaldrive`-style SF Symbol
    /// fallback when no pre-rendered `iconFile` is available.
    public let providerType: String?
    /// File name (not full path) inside `WidgetSharing.storageIconsDirectory`
    /// of the pre-rendered provider-icon PNG. The branded provider art lives in
    /// the app asset catalog the widget can't read, so the app rasterises it.
    public let iconFile: String?

    public init(remote: String, used: Int64?, free: Int64?, total: Int64?,
                deepLink: String?, providerType: String? = nil, iconFile: String? = nil) {
        self.remote = remote
        self.used = used
        self.free = free
        self.total = total
        self.deepLink = deepLink
        self.providerType = providerType
        self.iconFile = iconFile
    }

    /// 0…1 used fraction when derivable from used+total or free+total.
    public var usedFraction: Double? {
        if let total, total > 0 {
            if let used { return min(1, max(0, Double(used) / Double(total))) }
            if let free { return min(1, max(0, Double(total - free) / Double(total))) }
        }
        return nil
    }
}

public struct WidgetStorageSnapshot: Codable, Equatable, Sendable {
    public var updated: Date
    public var locations: [WidgetStorageLocation]
    public init(updated: Date = Date(), locations: [WidgetStorageLocation]) {
        self.updated = updated
        self.locations = locations
    }
    public static let empty = WidgetStorageSnapshot(locations: [])
}

// MARK: - 3. Bandwidth

public struct WidgetBandwidthSnapshot: Codable, Equatable, Sendable {
    public var updated: Date
    public var todayBytes: Int64
    public var monthBytes: Int64
    /// Daily cap in bytes, or nil when no daily cap is set.
    public var dailyCapBytes: Int64?
    /// Monthly cap in bytes, or nil when no monthly cap is set.
    public var monthlyCapBytes: Int64?

    public init(updated: Date = Date(), todayBytes: Int64, monthBytes: Int64,
                dailyCapBytes: Int64?, monthlyCapBytes: Int64?) {
        self.updated = updated
        self.todayBytes = todayBytes
        self.monthBytes = monthBytes
        self.dailyCapBytes = dailyCapBytes
        self.monthlyCapBytes = monthlyCapBytes
    }
    public static let empty = WidgetBandwidthSnapshot(
        todayBytes: 0, monthBytes: 0, dailyCapBytes: nil, monthlyCapBytes: nil)

    /// 0…1 fraction of the daily cap used, nil when no cap.
    public var dailyFraction: Double? {
        guard let cap = dailyCapBytes, cap > 0 else { return nil }
        return min(1, max(0, Double(todayBytes) / Double(cap)))
    }
    /// 0…1 fraction of the monthly cap used, nil when no cap.
    public var monthlyFraction: Double? {
        guard let cap = monthlyCapBytes, cap > 0 else { return nil }
        return min(1, max(0, Double(monthBytes) / Double(cap)))
    }
}

// MARK: - 4. Sync status (SCHEDULED SYNC tasks)

/// Last-run outcome of a scheduled sync, mirroring `ScheduledSync.SyncStatus`
/// reduced to the states the widget cares to surface.
public enum WidgetSyncResult: String, Codable, Sendable {
    case success    // last run completed
    case failure    // last run failed
    case running    // currently executing
    case idle       // never run / cancelled / pending
}

/// One scheduled-sync task as the widget shows it: name, last-run outcome +
/// time, next scheduled run, items/bytes moved last pass, and a deep link to
/// that specific sync's detail / most-recent-run page.
public struct WidgetScheduledSync: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let result: WidgetSyncResult
    /// When the last run finished (nil = never run).
    public let lastRunDate: Date?
    /// Next scheduled run for this sync (nil = no interval trigger / unknown).
    public let nextRunDate: Date?
    /// Items moved in the last run (nil = unknown).
    public let itemsMoved: Int?
    /// Bytes moved in the last run (nil = unknown).
    public let bytesMoved: Int64?
    /// `enterspace://scheduled-sync?id=<url-encoded id>` opening THIS sync.
    public let deepLink: String?

    public init(id: String, name: String, result: WidgetSyncResult,
                lastRunDate: Date?, nextRunDate: Date?, itemsMoved: Int?,
                bytesMoved: Int64?, deepLink: String?) {
        self.id = id
        self.name = name
        self.result = result
        self.lastRunDate = lastRunDate
        self.nextRunDate = nextRunDate
        self.itemsMoved = itemsMoved
        self.bytesMoved = bytesMoved
        self.deepLink = deepLink
    }
}

/// Snapshot of the SCHEDULED SYNC tasks (NOT background offline/watch sync).
/// Ordered by relevance: currently-running first, then soonest next-run.
public struct WidgetSyncSnapshot: Codable, Equatable, Sendable {
    public var updated: Date
    public var syncs: [WidgetScheduledSync]

    public init(updated: Date = Date(), syncs: [WidgetScheduledSync]) {
        self.updated = updated
        self.syncs = syncs
    }
    public static let empty = WidgetSyncSnapshot(syncs: [])

    /// The most relevant single sync to show in the small widget: a currently
    /// running one, else the one with the soonest next run, else the first.
    public var primary: WidgetScheduledSync? {
        if let running = syncs.first(where: { $0.result == .running }) { return running }
        let withNext = syncs.compactMap { s -> (WidgetScheduledSync, Date)? in
            s.nextRunDate.map { (s, $0) }
        }
        if let soonest = withNext.min(by: { $0.1 < $1.1 }) { return soonest.0 }
        return syncs.first
    }
}
