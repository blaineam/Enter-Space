//
//  MediaIndexTypes.swift
//  EnterSpaceShared
//
//  PUBLIC CONTRACT for the Media Index Core (Photos Library / Theater,
//  Phase A of docs/PHOTOS-AND-THEATER-PLAN.md). Everything the timeline UI,
//  map view, cleanup tooling, and Theater shelves consume goes through the
//  types in this file — implementation details (SQLite, encryption, rclone)
//  stay behind `MediaIndexQuerying`.
//
//  Deliberately Foundation-only and unguarded so the contract compiles in
//  every target that syncs EnterSpaceShared, including the File Provider
//  extension and tvOS. The store/scanner implementations are gated
//  separately.
//

import Foundation

// MARK: - Items

public nonisolated struct MediaIndexItem: Identifiable, Hashable, Codable, Sendable {

    public enum Kind: String, Codable, CaseIterable, Sendable {
        case photo
        case video
        case live        // Live Photo still (paired .mov is folded into this item)
        case raw
        case screenshot
        case pano360     // equirectangular 360 media
        case panorama    // wide (~2:1+) panoramic photo that is NOT a 360
    }

    /// Stable identity: SHA-256 of "remote|path" (see
    /// `MediaIndexItem.stableID(remote:path:)` in MediaIndexStore.swift).
    /// Deterministic so rescans upsert instead of duplicating, and so ids
    /// agree across devices rebuilding the index from the same remotes.
    public let id: String
    public var remote: String
    /// Path within the remote (no "remote:" prefix), e.g. "Photos/2024/IMG_0001.HEIC".
    public var path: String
    public var kind: Kind
    public var size: Int64
    /// Best-known capture moment, resolved by ladder: sidecar > EXIF/moov >
    /// filename-embedded timestamp > file mtime (LAST resort — synced /
    /// re-uploaded files carry the upload time as mtime, which must never
    /// silently become the capture date when the name encodes the real one).
    /// nil lands the item in the "No Date" timeline section.
    public var captureDate: Date?
    public var latitude: Double?
    public var longitude: Double?
    public var width: Int?
    public var height: Int?
    /// Seconds; videos and Live Photo movies only.
    public var duration: Double?
    public var favorite: Bool
    /// 1...5 user rating; nil = unrated.
    public var rating: Int?
    /// 64-bit dHash (see MediaIndexAnalysis.swift); nil until the analysis
    /// pass has run.
    public var perceptualHash: UInt64?

    public var name: String { (path as NSString).lastPathComponent }

    public init(
        id: String,
        remote: String,
        path: String,
        kind: Kind,
        size: Int64,
        captureDate: Date? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        width: Int? = nil,
        height: Int? = nil,
        duration: Double? = nil,
        favorite: Bool = false,
        rating: Int? = nil,
        perceptualHash: UInt64? = nil
    ) {
        self.id = id
        self.remote = remote
        self.path = path
        self.kind = kind
        self.size = size
        self.captureDate = captureDate
        self.latitude = latitude
        self.longitude = longitude
        self.width = width
        self.height = height
        self.duration = duration
        self.favorite = favorite
        self.rating = rating
        self.perceptualHash = perceptualHash
    }
}

// MARK: - Timeline

public nonisolated enum TimelineZoom: String, Codable, CaseIterable, Sendable {
    case year
    case month
    case day
}

public nonisolated struct TimelineSection: Identifiable, Hashable, Codable, Sendable {

    /// The id every dated section carries is "<zoom>:<bucket>" —
    /// "year:2024", "month:2024-06", "day:2024-06-15" — and items with no
    /// capture date share the single `TimelineSection.noDateID` section.
    /// The id round-trips through `items(inSection:filter:)`.
    public let id: String
    /// Localized display title ("2024", "June 2024", "June 15, 2024", "No Date").
    public let title: String
    /// Earliest/latest capture date observed in the bucket. Both nil for
    /// the "No Date" section.
    public let startDate: Date?
    public let endDate: Date?
    public let itemCount: Int

    public static let noDateID = "nodate"

    public var isNoDate: Bool { id == Self.noDateID }

    public init(id: String, title: String, startDate: Date?, endDate: Date?, itemCount: Int) {
        self.id = id
        self.title = title
        self.startDate = startDate
        self.endDate = endDate
        self.itemCount = itemCount
    }
}

// MARK: - Filtering

public nonisolated struct MediaFilter: Hashable, Codable, Sendable {

    /// nil = all kinds.
    public var kinds: Set<MediaIndexItem.Kind>?
    public var favoritesOnly: Bool
    /// Restrict to one album's members.
    public var albumID: String?
    /// Full-text query over filename / album titles / scene labels
    /// (FTS5, prefix-matched per token).
    public var searchText: String?

    public init(
        kinds: Set<MediaIndexItem.Kind>? = nil,
        favoritesOnly: Bool = false,
        albumID: String? = nil,
        searchText: String? = nil
    ) {
        self.kinds = kinds
        self.favoritesOnly = favoritesOnly
        self.albumID = albumID
        self.searchText = searchText
    }

    public static let all = MediaFilter()

    public var isEmpty: Bool {
        kinds == nil && !favoritesOnly && albumID == nil
            && (searchText?.isEmpty ?? true)
    }
}

// MARK: - Albums

public nonisolated struct MediaIndexAlbum: Identifiable, Hashable, Codable, Sendable {

    public enum Origin: String, Codable, Sendable {
        /// Materialized from an Apple Photos export sidecar.
        case sidecar
        /// Created in-app (synced via the CloudKit user-state store in Phase B+).
        case user
        /// Auto-detected timelapse run (MediaIndexTimelapseGrouper) — rebuilt
        /// from in-store data after every scan/pull, never user-managed.
        /// BACK-COMPAT: raw value "timelapse" is unknown to older builds.
        /// Both decode sites (`albums()` SQLite read, `importSlice` manifest
        /// merge) fall back `Origin(rawValue:) ?? .user`, so an old build
        /// shows these as plain user albums rather than crashing/throwing —
        /// and `exportSlice` additionally omits timelapse membership from
        /// published manifests (each device re-derives its own; see
        /// `rebuildTimelapseAlbums`), so old peers normally never see the
        /// new raw value at all.
        case timelapse
    }

    public let id: String
    public var title: String
    public var origin: Origin
    public var itemCount: Int

    public init(id: String, title: String, origin: Origin, itemCount: Int) {
        self.id = id
        self.title = title
        self.origin = origin
        self.itemCount = itemCount
    }
}

// MARK: - Sources

/// A linked source folder — one library can aggregate many, across remotes.
public nonisolated struct MediaIndexSource: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public var remote: String
    public var path: String
    public var addedAt: Date

    public init(id: String, remote: String, path: String, addedAt: Date) {
        self.id = id
        self.remote = remote
        self.path = path
        self.addedAt = addedAt
    }
}

// MARK: - Query surface

/// NOT `nonisolated protocol`. Marking the protocol itself nonisolated makes
/// the compiler try to apply that to every conformer — and `MediaIndexStore` is
/// an `actor`, where `nonisolated` is invalid on both the type declaration and
/// its synchronous `init`. Under Swift 5 mode that lands as a Swift-6-mode
/// warning, which this project's warnings-as-errors setting turns into a hard
/// Release build failure. Debug never sees it, so it stayed latent from the
/// tvOS default-MainActor isolation pass until a full module recompile.
///
/// Nothing is lost: every requirement below is `async`, so callers already hop
/// to the actor and no isolation annotation on the protocol is needed. The
/// tvOS-driven `nonisolated` markers on the pure VALUE types elsewhere in the
/// MediaIndex files are correct and stay.
public protocol MediaIndexQuerying: Sendable {

    /// Timeline sections for a zoom level, newest first; the "No Date"
    /// section (if any items lack a capture date) is always last.
    func sections(zoom: TimelineZoom, filter: MediaFilter) async throws -> [TimelineSection]

    /// Items inside one section, newest first.
    func items(inSection sectionID: TimelineSection.ID, filter: MediaFilter) async throws -> [MediaIndexItem]

    /// Every item that has GPS coordinates (feeds the map view's clusterer).
    func allGPSItems(filter: MediaFilter) async throws -> [MediaIndexItem]

    /// All albums, sidecar-derived and user-created, sorted by title.
    func albums() async throws -> [MediaIndexAlbum]

    /// Members of one album, newest first.
    func items(inAlbum albumID: MediaIndexAlbum.ID) async throws -> [MediaIndexItem]
}
