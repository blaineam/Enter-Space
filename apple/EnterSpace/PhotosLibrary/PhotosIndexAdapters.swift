//
//  PhotosIndexAdapters.swift
//  Enter Space
//
//  Integration seam between the Phase B Photos Library UI and the Phase A
//  Media Index Core.
//
//  Two things live here:
//
//  1. UI-facing conveniences on the CANONICAL Media Index types
//     (EnterSpaceShared/MediaIndex/MediaIndexTypes.swift). Phase B used to
//     ship its own copies of MediaIndexItem / TimelineZoom / TimelineSection
//     / MediaFilter that carried these; those copies were deleted at merge
//     and the helpers moved here so they compile ONLY in the iOS/macOS
//     Photos UI, never on the shared/tvOS surface (this file is excluded
//     from the EnterSpaceTV target, same as the rest of PhotosLibrary/).
//
//  2. `MediaIndexDataSource` — the real `PhotosLibraryDataSource` /
//     `PhotosLibraryMutating` implementation, wrapping a `MediaIndexStore`
//     (encrypted SQLite index). Replaces the 50k-item mock for shipping use;
//     the mock stays for previews/tests.
//

import Foundation
import CoreGraphics
import CryptoKit
import SwiftUI
import os.log

// MARK: - Kind conveniences (badges / filter chips)

extension MediaIndexItem.Kind {
    /// SF Symbol used for badges/filters.
    nonisolated var symbolName: String {
        switch self {
        case .photo: return "photo"
        case .video: return "video.fill"
        case .live: return "livephoto"
        case .raw: return "r.square"
        case .screenshot: return "camera.viewfinder"
        case .pano360: return "globe.americas.fill"
        case .panorama: return "pano"
        }
    }

    nonisolated var displayName: String {
        switch self {
        case .photo: return String(localized: "Photos")
        case .video: return String(localized: "Videos")
        case .live: return String(localized: "Live Photos")
        case .raw: return String(localized: "RAW")
        case .screenshot: return String(localized: "Screenshots")
        case .pano360: return String(localized: "360°")
        case .panorama: return String(localized: "Panoramas")
        }
    }

    /// A readable plural noun for empty states ("No 360° Photos Yet") —
    /// `displayName` alone reads awkwardly for Live / RAW / 360°.
    nonisolated var emptyStateNoun: String {
        switch self {
        case .photo: return String(localized: "Photos")
        case .video: return String(localized: "Videos")
        case .live: return String(localized: "Live Photos")
        case .raw: return String(localized: "RAW Photos")
        case .screenshot: return String(localized: "Screenshots")
        case .pano360: return String(localized: "360° Photos")
        case .panorama: return String(localized: "Panoramas")
        }
    }
}

// MARK: - Item conveniences

extension MediaIndexItem {
    /// Alias for the canonical `name` (last path component). Phase B's UI
    /// was written against `fileName`.
    nonisolated var fileName: String { name }

    nonisolated var hasGPS: Bool { latitude != nil && longitude != nil }

    /// "m:ss" / "h:mm:ss" for video and Live Photo clips.
    nonisolated var formattedDuration: String? {
        guard let duration else { return nil }
        let total = Int(duration.rounded())
        let m = total / 60, s = total % 60
        if m >= 60 { return String(format: "%d:%02d:%02d", m / 60, m % 60, s) }
        return String(format: "%d:%02d", m, s)
    }
}

// MARK: - TimelineZoom conveniences

extension TimelineZoom {
    nonisolated var displayName: String {
        switch self {
        case .year: return String(localized: "Years")
        case .month: return String(localized: "Months")
        case .day: return String(localized: "Days")
        }
    }
}

// MARK: - TimelineSection conveniences

extension TimelineSection {
    /// Half-open range the UI treats the section as covering. Built from the
    /// canonical `startDate`/`endDate` (observed earliest…latest capture).
    ///
    /// Guaranteed non-empty so `.overlaps` and `.lowerBound <= date` behave
    /// for single-item sections (where start == end) — a one-second upper
    /// bound is added when the observed span collapses.
    ///
    /// The "No Date" section (nil dates) maps to a far-future empty-ish
    /// range so it never "contains" a real date and always sorts last.
    nonisolated var dateRange: Range<Date> {
        guard let start = startDate else {
            return Date.distantFuture ..< Date.distantFuture.addingTimeInterval(1)
        }
        let end = endDate ?? start
        return start ..< max(end, start.addingTimeInterval(1))
    }
}

// MARK: - MediaFilter conveniences

extension MediaFilter {
    /// True when the filter would match the whole library (no kind/favorite/
    /// album/search restriction). Phase B's search UI used this name; the
    /// canonical type exposes `isEmpty` with the same intent, plus it treats
    /// an all-kinds set as trivial.
    nonisolated var isTrivial: Bool {
        (kinds == nil || kinds == Set(MediaIndexItem.Kind.allCases))
            && !favoritesOnly && albumID == nil
            && (searchText?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
    }
}

// MARK: - Real data source over the Media Index Core

/// Bridges the encrypted `MediaIndexStore` (async, throwing, actor-backed)
/// to the Photos Library UI's `PhotosLibraryDataSource` /
/// `PhotosLibraryMutating` contract (async, non-throwing). Query failures
/// are logged and surfaced as empty results / no-ops so the UI degrades
/// gracefully instead of throwing at the view layer.
final class MediaIndexDataSource: PhotosLibraryDataSource, PhotosLibraryMutating {

    private let store: MediaIndexStore
    /// Pixel side to request from the shared thumbnail loader. The grid asks
    /// in points; we render a touch larger so cells stay crisp at 2x/3x.
    private let thumbnailPixelSize: CGFloat
    #if !os(tvOS)
    /// Persistent (encrypted-at-rest) disk layer for GRID thumbnails.
    private let gridThumbs = PhotosGridThumbStore.shared
    #endif

    private static let log = os.Logger(
        subsystem: "com.blaineam.enterspace",
        category: "MediaIndexDataSource"
    )

    init(store: MediaIndexStore, thumbnailPixelSize: CGFloat = 256) {
        self.store = store
        self.thumbnailPixelSize = thumbnailPixelSize
    }

    // MARK: PhotosLibraryDataSource

    func sections(zoom: TimelineZoom, filter: MediaFilter) async -> [TimelineSection] {
        do {
            return try await store.sections(zoom: zoom, filter: filter)
        } catch {
            Self.log.error("sections(zoom:filter:) failed: \(LogRedaction.text(String(describing: error)), privacy: .public)")
            return []
        }
    }

    func items(inSection section: TimelineSection, filter: MediaFilter) async -> [MediaIndexItem] {
        do {
            return try await store.items(inSection: section.id, filter: filter)
        } catch {
            Self.log.error("items(inSection:filter:) failed: \(LogRedaction.text(String(describing: error)), privacy: .public)")
            return []
        }
    }

    func allGPSItems(filter: MediaFilter) async -> [MediaIndexItem] {
        do {
            return try await store.allGPSItems(filter: filter)
        } catch {
            Self.log.error("allGPSItems(filter:) failed: \(LogRedaction.text(String(describing: error)), privacy: .public)")
            return []
        }
    }

    func albums() async -> [PhotosAlbum] {
        do {
            let indexAlbums = try await store.albums()
            var out: [PhotosAlbum] = []
            out.reserveCapacity(indexAlbums.count)
            for album in indexAlbums {
                // TODO: key-asset LIMIT 1 query — MediaIndexQuerying should add
                // `keyItem(inAlbum:)` (SQL LIMIT 1) so the albums grid doesn't
                // page a whole album just to render its cover. For now accept
                // the N+1 and keep only the first member.
                let keyItem = (try? await store.items(inAlbum: album.id))?.first
                out.append(PhotosAlbum(
                    id: album.id,
                    title: album.title,
                    itemCount: album.itemCount,
                    keyItem: keyItem
                ))
            }
            return out
        } catch {
            Self.log.error("albums() failed: \(LogRedaction.text(String(describing: error)), privacy: .public)")
            return []
        }
    }

    func items(inAlbum albumID: PhotosAlbum.ID) async -> [MediaIndexItem] {
        do {
            return try await store.items(inAlbum: albumID)
        } catch {
            Self.log.error("items(inAlbum:) failed: \(LogRedaction.text(String(describing: error)), privacy: .public)")
            return []
        }
    }

    func thumbnail(for item: MediaIndexItem, size: CGSize) async -> PLPlatformImage? {
        // Raw thumbnail — the Photos surfaces apply their own sensitive-media
        // shielding (SensitiveShieldPresentation) at the cell/viewer layer.
        #if os(tvOS)
        // RemoteThumbnailLoader (and the rclone RC HTTPS listener it drives)
        // is an iOS/macOS file — it is not compiled into the tvOS target,
        // which browses a paired Mac's remotes rather than fetching directly.
        // TODO: wire a tvOS thumbnail path (paired-host proxy) when the real
        // index ships on tvOS.
        return nil
        #else
        let pointSize = max(size.width, size.height, thumbnailPixelSize)

        // PERSISTENT DISK LAYER (grid sizes only). Until this landed, the
        // Photos grid had NO disk cache at all on iOS/macOS — the only layer
        // above the network was the in-process PhotosThumbMemoryCache, so
        // EVERY launch (and every memory-pressure eviction) re-range-fetched
        // and re-decoded every visible cell over the RC listener; the Mac
        // grid felt like it was "regenerating" on each session because it
        // literally was. tvOS already read the encrypted RemoteThumbnailMirror;
        // this brings the same layer here, sharing the SAME mirror directory,
        // so thumbnails pulled from a peer device's `.enterspace/` cache
        // render with zero local generation too. The viewer's ≥1024 pt
        // requests skip it (stored JPEGs are grid resolution).
        let useDisk = pointSize <= 512
        if useDisk, let jpeg = await gridThumbs.jpeg(id: item.id) {
            let image = await Task.detached(priority: .userInitiated) {
                RemoteThumbnailLoader.downsample(data: jpeg, maxPixelSize: pointSize)
            }.value
            if let image {
                PhotosThumbDiagnostics.record(.disk)
                return image
            }
        }

        guard let generated = await RemoteThumbnailLoader.thumbnail(
            remote: item.remote,
            path: item.path,
            pointSize: pointSize
        ) else { return nil }
        PhotosThumbDiagnostics.record(.generated)

        if useDisk {
            let gridThumbs = self.gridThumbs
            let id = item.id
            // Encode + seal off the caller's path; a lost write just means
            // one regeneration later. Encoding rides the shared pipeline
            // (PhotosThumbnailPipeline) so grid / publish / backfill stay
            // byte-identical in quality.
            Task.detached(priority: .utility) {
                guard let jpeg = PhotosThumbnailPipeline.jpegData(generated) else { return }
                await gridThumbs.store(jpeg: jpeg, id: id)
            }
        }
        return generated
        #endif
    }

    // MARK: PhotosLibraryMutating

    func setFavorite(_ favorite: Bool, itemID: MediaIndexItem.ID) async {
        do {
            try await store.setFavorite(itemID: itemID, favorite: favorite)
        } catch {
            Self.log.error("setFavorite failed: \(LogRedaction.text(String(describing: error)), privacy: .public)")
        }
    }

    func setRating(_ rating: Int?, itemID: MediaIndexItem.ID) async {
        do {
            try await store.setRating(itemID: itemID, rating: rating)
        } catch {
            Self.log.error("setRating failed: \(LogRedaction.text(String(describing: error)), privacy: .public)")
        }
    }
}

// MARK: - Real entry point

extension PhotosLibrary {
    /// Build the full Photos Library UI over a real `MediaIndexStore`.
    /// Mirrors `PhotosLibraryDemo.makeRootView()` but backed by the encrypted
    /// index instead of the 50k-item mock.
    @MainActor
    static func makeRootView(
        store: MediaIndexStore,
        onOpenItem: ((MediaIndexItem) -> Void)? = nil,
        liveReloadToken: Int = 0,
        onDeleteItems: (([MediaIndexItem]) -> Void)? = nil,
        statusAccessory: AnyView? = nil,
        onDone: (() -> Void)? = nil,
        libraryOptions: AnyView? = nil
    ) -> PhotosLibraryRootView {
        // NOTE: album editing is NOT plumbed through here. It's iOS/macOS only
        // (`PhotosAlbumEditGate` needs ScheduledSyncManager, which isn't in the
        // TV target, and tvOS is a pure viewer that never writes sidecars), and
        // this function IS in the TV target — so the host attaches
        // `\.photosAlbumEditContext` to the returned view instead. `#if` is not
        // permitted inside a parameter list, so a conditional parameter here
        // isn't an option either.
        let source = MediaIndexDataSource(store: store)
        return PhotosLibraryRootView(
            library: source,
            mutator: source,
            onOpenItem: onOpenItem,
            liveReloadToken: liveReloadToken,
            onDeleteItems: onDeleteItems,
            statusAccessory: statusAccessory,
            onDone: onDone,
            libraryOptions: libraryOptions
        )
    }
}

/// Namespace for the real Photos Library entry point (parallel to the
/// `PhotosLibraryDemo` enum, which stays mock-backed for previews/tests).
enum PhotosLibrary {}

#if !os(tvOS)

// MARK: - Persistent grid-thumb store

/// Lazy handle on the SHARED `RemoteThumbnailMirror` (the encrypted-at-rest
/// disk mirror the `.enterspace/` pull pipeline fills with peer-published
/// thumbnails, keyed by stable item id). The Photos grid both READS it —
/// pulled thumbs render with zero local generation — and WRITES locally
/// generated grid thumbs into it, so they persist across launches and are
/// reused by any surface keyed on the same ids.
///
/// The mirror key is HKDF-derived once from the media-index KEK
/// (`MediaIndexStore.remoteCacheKey()`, cheap) — deliberately NOT the
/// MediaStream `DiskThumbnailCache`, whose encryption provider re-runs a
/// 100k-iteration PBKDF2 (~15 ms CPU) on every single load/save.
/// A nil key (device locked) leaves the layer disabled for that call and is
/// re-probed on the next one.
actor PhotosGridThumbStore {
    /// One shared instance so "Clear Thumbnail Cache" also empties the
    /// mirror's in-memory layer that the grid reads through.
    static let shared = PhotosGridThumbStore()
    private var mirror: RemoteThumbnailMirror?

    /// Delete every saved grid thumbnail (disk + memory). False when the
    /// device is locked and the cache key isn't available yet.
    func clear() async -> Bool {
        guard let mirror = await resolveMirror() else { return false }
        await mirror.purgeAll()
        return true
    }

    private func resolveMirror() async -> RemoteThumbnailMirror? {
        if let mirror { return mirror }
        let key = await MainActor.run { MediaIndexStore.remoteCacheKey() }
        guard let key else { return nil } // locked — retry on a later call
        let resolved = RemoteThumbnailMirror(crypto: RemoteCacheCrypto(key: key))
        mirror = resolved
        return resolved
    }

    func jpeg(id: String) async -> Data? {
        guard let mirror = await resolveMirror() else { return nil }
        return await mirror.jpeg(stableID: id)
    }

    func store(jpeg: Data, id: String) async {
        guard let mirror = await resolveMirror() else { return }
        await mirror.store(jpeg: jpeg, stableID: id)
    }
}

/// User-facing "Clear Thumbnail Cache": drops every saved and in-memory grid
/// thumbnail so they regenerate from the originals (e.g. after a rendering
/// fix, or if some look wrong), then restarts the background thumbnail prep.
enum PhotosThumbnailCache {
    @MainActor
    static func clearAll(store: MediaIndexStore) async -> Bool {
        PhotosThumbMemoryCache.flush()
        guard await PhotosGridThumbStore.shared.clear() else { return false }
        PhotosThumbnailBackfill.shared.resetAfterCacheClear()
        PhotosThumbnailBackfill.shared.kick(store: store)
        return true
    }
}

// MARK: - DEBUG thumb-source diagnostics

/// DEBUG-only counters for where grid thumbnails come from (disk layer vs
/// full generation), logged every 50 requests so a sluggish-grid report can
/// be triaged from the console: a healthy warm grid is ~all `disk`; a storm
/// of `generated` on every scroll/launch means the persistent layer isn't
/// being hit. Compiles to nothing in release.
enum PhotosThumbDiagnostics {
    enum Source: String { case disk, generated }

    #if DEBUG
    private nonisolated(unsafe) static var counts: [String: Int] = [:]
    private static let lock = NSLock()
    private static let log = os.Logger(
        subsystem: "com.blaineam.enterspace", category: "PhotosThumbs")
    #endif

    nonisolated static func record(_ source: Source) {
        #if DEBUG
        lock.lock()
        counts[source.rawValue, default: 0] += 1
        let total = counts.values.reduce(0, +)
        let snapshot = counts
        lock.unlock()
        if total % 50 == 0 {
            log.debug("thumb sources after \(total) requests: \(LogRedaction.text(String(describing: snapshot)), privacy: .public)")
        }
        #endif
    }
}

#endif
