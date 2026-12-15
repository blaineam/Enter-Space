//
//  PhotosLibraryContract.swift
//  Enter Space
//
//  Phase B — Photos Library timeline UI: the data-source contract this UI
//  is built against.
//
//  MERGE CONTRACT: `PhotosLibraryDataSource` (and `PhotosLibraryMutating`)
//  are defined LOCALLY here so Phase B can be built and reviewed against a
//  deterministic mock. At merge time the real Media Index Core (branch
//  feature/media-index-core) satisfies this protocol via its
//  `MediaIndexQuerying` conformance — the intent is that MediaIndexQuerying
//  either directly matches these signatures or gets a thin adapter, and the
//  shared value types below (MediaIndexItem / TimelineZoom /
//  TimelineSection / MediaFilter) are unified into ONE definition (delete
//  this copy, keep the index core's). See the integration notes in the PR
//  description for the exact seam.
//

// NOTE: the EnterSpaceTV target builds with
// SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, so the shared value types and
// protocols below are explicitly `nonisolated` (same convention as
// EnterSpaceShared/Logger.swift).

import Foundation
import Combine
import CoreGraphics

#if canImport(UIKit)
import UIKit
/// Platform image type for the Photos Library UI without depending on
/// MediaStream's `PlatformImage` (same pattern as `ESPlatformImage` in
/// SensitiveMediaGuard.swift, which isn't compiled into the tvOS target).
typealias PLPlatformImage = UIImage
#elseif canImport(AppKit)
import AppKit
typealias PLPlatformImage = NSImage
#endif

// MARK: - Shared value types (unified onto the Media Index Core)
//
// `MediaIndexItem`, `MediaIndexItem.Kind`, `TimelineZoom`,
// `TimelineSection`, and `MediaFilter` are the CANONICAL public types from
// EnterSpaceShared/MediaIndex/MediaIndexTypes.swift — the Phase A copies
// that used to be redeclared here have been deleted. The Phase-B-only
// conveniences the UI still relies on (Kind.symbolName/displayName,
// TimelineZoom.displayName, MediaFilter.isTrivial, TimelineSection.dateRange,
// and the item file-name/GPS/duration helpers) live as extensions in
// PhotosIndexAdapters.swift so they compile only in the iOS/macOS Photos
// UI, never in the shared/tvOS surface.

// MARK: - Albums

/// An album (materialized from Apple Photos sidecar exports or created
/// in-app; synced via CloudKit user state in the real core).
nonisolated struct PhotosAlbum: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let itemCount: Int
    /// Cover item, pre-resolved so the albums grid can render a thumbnail
    /// without a per-album items() query. (Integration note: the real
    /// index should surface this as a `LIMIT 1` key-asset query.)
    let keyItem: MediaIndexItem?
}

// MARK: - Data source protocol

/// Read-side contract for every Photos Library surface (timeline, map,
/// albums, search).
///
/// MERGE NOTE: satisfied by the Media Index Core's `MediaIndexQuerying`
/// at integration time (see file header). All methods are `async` because
/// the real implementation hits an encrypted SQLite index off the main
/// actor; the UI never assumes synchronous access.
protocol PhotosLibraryDataSource: Sendable {
    /// All sections at a zoom for a filter. Cheap: metadata + counts only.
    func sections(zoom: TimelineZoom, filter: MediaFilter) async -> [TimelineSection]

    /// Full item models for ONE section. The timeline calls this lazily as
    /// sections become visible and releases results when they scroll away.
    func items(inSection section: TimelineSection, filter: MediaFilter) async -> [MediaIndexItem]

    /// Every filter-matching item that has GPS coordinates (map view).
    func allGPSItems(filter: MediaFilter) async -> [MediaIndexItem]

    func albums() async -> [PhotosAlbum]

    func items(inAlbum albumID: PhotosAlbum.ID) async -> [MediaIndexItem]

    /// Decoded thumbnail at roughly `size` points. Real core: encrypted
    /// DiskThumbnailCache. Mock: deterministic generated gradient.
    func thumbnail(for item: MediaIndexItem, size: CGSize) async -> PLPlatformImage?
}

// MARK: - Mutation protocol

/// Write-side contract for user state (favorites / ratings). In the real
/// core these land in the CloudKit-synced user-state store (LWW per field).
protocol PhotosLibraryMutating: Sendable {
    func setFavorite(_ favorite: Bool, itemID: MediaIndexItem.ID) async
    func setRating(_ rating: Int?, itemID: MediaIndexItem.ID) async
}

// MARK: - User-state overlay store

/// Main-actor overlay of favorite/rating edits so every grid cell and the
/// viewer reflect a mutation instantly, regardless of which paged section
/// array their `MediaIndexItem` copy came from. Writes go through the
/// injected `PhotosLibraryMutating` (mock: in-memory; real: CloudKit-synced
/// user state).
@MainActor
final class PhotosUserStateStore: ObservableObject {
    struct Override: Equatable {
        var isFavorite: Bool?
        var rating: Int??
    }

    @Published private(set) var overrides: [MediaIndexItem.ID: Override] = [:]
    private let mutator: any PhotosLibraryMutating

    init(mutator: any PhotosLibraryMutating) {
        self.mutator = mutator
    }

    func resolve(_ item: MediaIndexItem) -> MediaIndexItem {
        guard let o = overrides[item.id] else { return item }
        var copy = item
        if let fav = o.isFavorite { copy.favorite = fav }
        if let rating = o.rating { copy.rating = rating }
        return copy
    }

    func setFavorite(_ favorite: Bool, for item: MediaIndexItem) {
        overrides[item.id, default: Override()].isFavorite = favorite
        let mutator = self.mutator
        Task { await mutator.setFavorite(favorite, itemID: item.id) }
    }

    func setRating(_ rating: Int?, for item: MediaIndexItem) {
        overrides[item.id, default: Override()].rating = .some(rating)
        let mutator = self.mutator
        Task { await mutator.setRating(rating, itemID: item.id) }
    }
}
