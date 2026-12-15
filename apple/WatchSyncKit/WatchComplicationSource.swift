//
//  WatchComplicationSource.swift
//  WatchSyncKit
//
//  Shared payload the WATCH APP writes and the COMPLICATION (widget
//  extension) reads, via the App Group container — Phase 3.
//
//  The widget extension runs in its own process and can't reach the watch
//  app's Application-Support media store directly, so the app distils the
//  user's chosen folder down to a tiny, self-contained snapshot: the
//  ordered image IDs plus their already-tiny poster thumbnails (the same
//  JPEG bytes that ride inside the sealed manifest). The widget decodes
//  those bytes to flip through the folder on the watch face.
//
//  Foundation-only (Codable) so it compiles into the app, the extension,
//  and the tests. The bytes here are POSTER thumbnails only — never the
//  full encrypted media — and they live inside the app-group sandbox.
//

import Foundation

/// One image the complication can show: a stable id + a poster JPEG sized
/// for EACH family. The accessory families enforce different hard maximum
/// image sizes (a UIImage(data:) is scale-1, so px == pt) — exceeding one
/// throws ArchivingError → a blank render — so each family gets its own
/// poster sized just under its cap:
///   • corner      ~81.6pt  → posterCorner (~78px)
///   • circular    ~122.4pt → poster       (~118px)
///   • rectangular larger   → posterLarge  (~400px)
public struct WatchComplicationImage: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    /// CIRCULAR poster JPEG (~118px), under the circular ~122pt cap. Also the
    /// fallback any time a family-specific poster below is missing.
    public let poster: Data
    /// RECTANGULAR poster JPEG (~400px) for the full-width family. nil ⇒ poster.
    public let posterLarge: Data?
    /// CORNER poster JPEG (~78px), under the tighter corner ~81.6pt cap. nil ⇒ poster.
    public let posterCorner: Data?

    public init(id: String, name: String, poster: Data,
                posterLarge: Data? = nil, posterCorner: Data? = nil) {
        self.id = id
        self.name = name
        self.poster = poster
        self.posterLarge = posterLarge
        self.posterCorner = posterCorner
    }
}

/// The full snapshot the widget reads: which folder, and its images in
/// display order. `rev` lets the widget skip rebuilding when unchanged.
public struct WatchComplicationSource: Codable, Equatable, Sendable {
    public var folderKey: String
    public var folderTitle: String
    public var rev: Int
    public var images: [WatchComplicationImage]

    public init(folderKey: String, folderTitle: String, rev: Int, images: [WatchComplicationImage]) {
        self.folderKey = folderKey
        self.folderTitle = folderTitle
        self.rev = rev
        self.images = images
    }

    public var imageIDs: [String] { images.map(\.id) }
}

/// File + defaults names shared between the app and the extension. Kept in
/// one place so the writer and reader can never drift.
public enum WatchComplicationSharing {
    /// App Group container both the watch app and the widget extension are
    /// members of.
    public static let appGroupID = "group.com.blainemiller.ReSpace"

    /// Whether the photo complication is available in this build. The
    /// complication ships only when its App Group is bound to the watch +
    /// complication App IDs (a portal-only step); until then the extension is
    /// excluded from the archive and the watch app's "Watch Face" settings are
    /// hidden. Gated on the App-Group container actually resolving, so the
    /// flag tracks the real entitlement rather than a hand-flipped constant.
    public static var isAvailable: Bool {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil
    }
    /// File written inside the App Group container.
    public static let sourceFileName = "watch-complication-source.json"
    /// UserDefaults key (app-group suite) holding the chosen folder key.
    public static let selectedFolderKeyDefault = "watch-complication-folder"

    /// URL of the shared source file inside the App Group container, or nil
    /// when the container isn't available (entitlement missing).
    public static func sourceURL(fileManager: FileManager = .default) -> URL? {
        fileManager
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent(sourceFileName)
    }

    /// Encode/decode with the project's shared ISO-8601 coders for parity.
    public static func encode(_ source: WatchComplicationSource) throws -> Data {
        try WatchSyncJSON.encoder().encode(source)
    }

    public static func decode(_ data: Data) -> WatchComplicationSource? {
        try? WatchSyncJSON.decoder().decode(WatchComplicationSource.self, from: data)
    }
}

// MARK: - Building the snapshot from manifest entries

public enum WatchComplicationBuilder {

    /// A pickable folder for the complication: a stable key, a title, and
    /// how many image entries it holds. Audio/video are excluded — the
    /// complication flips through STILLS.
    public struct FolderOption: Equatable, Sendable, Identifiable {
        public let key: String
        public let title: String
        public let imageCount: Int
        public var id: String { key }
        public init(key: String, title: String, imageCount: Int) {
            self.key = key
            self.title = title
            self.imageCount = imageCount
        }
    }

    /// Group the manifest entries the same way the Library list does and
    /// return only those groups that contain at least one IMAGE with a
    /// poster — the folders worth offering to the complication.
    ///
    /// `keyTitle` maps an entry to its (groupKey, groupTitle) — passed in so
    /// this pure function needn't know the watch's grouping rules (it reuses
    /// the view's own logic). `revealedHidden` includes hidden items only
    /// when the session is revealed (default: exclude).
    public static func folderOptions(
        entries: [WatchManifestEntry],
        revealedHidden: Bool,
        keyTitle: (WatchManifestEntry) -> (key: String, title: String)
    ) -> [FolderOption] {
        var counts: [String: (title: String, n: Int)] = [:]
        for e in entries where e.kind == .photo && e.thumbnail != nil {
            if e.hidden && !revealedHidden { continue }
            let (key, title) = keyTitle(e)
            counts[key, default: (title, 0)].n += 1
        }
        return counts
            .map { FolderOption(key: $0.key, title: $0.value.title, imageCount: $0.value.n) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    /// Build the shared snapshot for the chosen folder key. Returns an empty
    /// (but valid) source when the key no longer matches any images, so the
    /// widget shows its empty state rather than stale frames. Images are
    /// ordered by name for a stable rotation.
    public static func buildSource(
        entries: [WatchManifestEntry],
        folderKey: String,
        rev: Int,
        revealedHidden: Bool,
        keyTitle: (WatchManifestEntry) -> (key: String, title: String),
        /// CIRCULAR posters (~118px, id → JPEG) from the downloaded image;
        /// falls back to the manifest thumbnail. Also the per-image fallback.
        posterCircular: [String: Data] = [:],
        /// CORNER posters (~78px, id → JPEG) for the corner family.
        posterCorner: [String: Data] = [:],
        /// RECTANGULAR posters (~400px, id → JPEG) for the rectangular family.
        posterLarge: [String: Data] = [:],
        /// IDs of photos whose media is actually cached on the watch. When
        /// non-nil, the complication only rotates through these — a photo that
        /// hasn't downloaded yet would otherwise surface as a blank/placeholder
        /// frame on the watch face. nil ⇒ no filtering (legacy / tests).
        downloadedIDs: Set<String>? = nil
    ) -> WatchComplicationSource {
        var title = folderKey
        var images: [WatchComplicationImage] = []
        for e in entries where e.kind == .photo {
            if e.hidden && !revealedHidden { continue }
            // Skip photos not yet on the watch so the face never shows a blank.
            if let downloadedIDs, !downloadedIDs.contains(e.id) { continue }
            // Each family gets its own poster; circular is the base/fallback
            // (or the manifest thumbnail when no downscale exists).
            guard let circular = posterCircular[e.id] ?? e.thumbnail else { continue }
            let (key, t) = keyTitle(e)
            guard key == folderKey else { continue }
            title = t
            images.append(WatchComplicationImage(
                id: e.id, name: e.name, poster: circular,
                posterLarge: posterLarge[e.id], posterCorner: posterCorner[e.id]))
        }
        images.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return WatchComplicationSource(folderKey: folderKey, folderTitle: title, rev: rev, images: images)
    }
}
