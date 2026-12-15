//
//  WatchComplicationManager.swift
//  EnterSpaceWatch
//
//  Watch-app side of the image-flipping complication (Phase 3). Owns the
//  user's chosen folder, distils it into the App-Group snapshot the widget
//  reads (WatchComplicationSource), and nudges WidgetKit to reload when the
//  selection or the synced library changes.
//
//  The pure work (folder discovery + snapshot building) lives in
//  WatchSyncKit/WatchComplicationSource.swift; this class is the runtime
//  glue: App-Group I/O, UserDefaults persistence, WidgetCenter reload.
//

import Foundation
import Combine
import WidgetKit
import ImageIO
import CryptoKit

@MainActor
final class WatchComplicationManager: ObservableObject {

    static let shared = WatchComplicationManager()

    /// Folders that contain at least one poster image — the pickable set.
    @Published private(set) var folderOptions: [WatchComplicationBuilder.FolderOption] = []
    /// The folder key currently feeding the complication ("" = none chosen).
    @Published private(set) var selectedFolderKey: String

    /// App-group defaults suite (falls back to standard if the group is
    /// unavailable, e.g. entitlement not yet provisioned — the picker still
    /// works in-app, only the cross-process share is degraded).
    private let defaults: UserDefaults
    private let kind = "EnterSpaceImageComplication"

    private init() {
        let suite = UserDefaults(suiteName: WatchComplicationSharing.appGroupID)
        self.defaults = suite ?? .standard
        self.selectedFolderKey = (suite ?? .standard)
            .string(forKey: WatchComplicationSharing.selectedFolderKeyDefault) ?? ""
    }

    /// Map a manifest entry to the SAME (key, title) the Library list uses,
    /// so the complication folders line up with what the user browses.
    private func keyTitle(for entry: WatchManifestEntry) -> (key: String, title: String) {
        // 913: match the Library grouping (build 886 collapses BOTH flat and
        // structured roots into one group keyed by the synced root). The old
        // "flat:<folder>" key here no longer matched any Library group, so a
        // saved complication selection / the buildSource filter could resolve to
        // ZERO entries → an empty snapshot → a blank complication.
        return ("root:" + WatchLibraryGrouping.syncedRootKey(for: entry),
                WatchLibraryGrouping.syncedRootDisplayName(for: entry))
    }

    /// Recompute the pickable folders and (if a folder is selected) rewrite
    /// the shared snapshot, then reload the widget. Call when the manifest
    /// or the reveal state changes.
    func refresh(entries: [WatchManifestEntry], revealedHidden: Bool, rev: Int) {
        // Complication deferred (App Group not bound to the watch App ID yet):
        // the extension is excluded from this build, so there is nothing to
        // snapshot or reload. No-op until the group binds.
        guard WatchComplicationSharing.isAvailable else { return }
        folderOptions = WatchComplicationBuilder.folderOptions(
            entries: entries, revealedHidden: revealedHidden, keyTitle: keyTitle)

        // DROP A SELECTION ONLY WHEN IT IS REALLY GONE.
        //
        // This compared the saved key against `folderOptions`, which is built
        // from `entries` AND `revealedHidden` — so it erased the user's choice
        // in two situations where nothing was actually stale, and erased it
        // PERMANENTLY, because clearing writes "" straight to defaults:
        //
        //   1. `entries` empty or not yet loaded. Called before the manifest
        //      arrives, every folder looks gone. Absence is not deletion — the
        //      same rule this app applies to remotes and backup contents.
        //   2. Hidden folders concealed. `conceal()` runs whenever the scene
        //      leaves `.active` and on every relaunch, so a complication
        //      pointed at a hidden folder lost its setting EVERY TIME the app
        //      went to the background. Reported as "it seems to have a tendency
        //      to flip it to being unset on its own a fair bit."
        //
        // Staleness is now judged against the full, ungated folder set: the
        // question is "does this folder still exist", which has nothing to do
        // with whether it may be shown right now.
        if !selectedFolderKey.isEmpty, !entries.isEmpty {
            let everyFolder = WatchComplicationBuilder.folderOptions(
                entries: entries, revealedHidden: true, keyTitle: keyTitle)
            if !everyFolder.contains(where: { $0.key == selectedFolderKey }) {
                setSelectedFolder("", entries: entries, revealedHidden: revealedHidden, rev: rev)
                return
            }
        }
        // Selected but not currently showable (a hidden folder while
        // concealed): keep the setting, publish nothing. The complication goes
        // blank rather than leaking, and the choice is still there on unlock.
        if !selectedFolderKey.isEmpty,
           !folderOptions.contains(where: { $0.key == selectedFolderKey }) {
            clearSource()
            reloadWidget()
            return
        }
        guard !selectedFolderKey.isEmpty else { return }
        writeSource(entries: entries, revealedHidden: revealedHidden, rev: rev)
    }

    /// Persist the user's folder choice and refresh the shared snapshot.
    func setSelectedFolder(_ key: String, entries: [WatchManifestEntry], revealedHidden: Bool, rev: Int) {
        selectedFolderKey = key
        defaults.set(key, forKey: WatchComplicationSharing.selectedFolderKeyDefault)
        if key.isEmpty {
            clearSource()
        } else {
            writeSource(entries: entries, revealedHidden: revealedHidden, rev: rev)
        }
        reloadWidget()
    }

    /// Generate posters (async, off the UI critical path) and write the snapshot.
    private func writeSource(entries: [WatchManifestEntry], revealedHidden: Bool, rev: Int) {
        let folderKey = selectedFolderKey
        Task { [weak self] in
            guard let self else { return }
            let p = await self.posters(entries: entries, revealedHidden: revealedHidden)
            // Selection may have changed while we generated posters.
            guard self.selectedFolderKey == folderKey else { return }
            // Only rotate the face through photos whose media is on the watch —
            // not-yet-downloaded items would otherwise render as blank frames.
            let store = WatchLibraryStore.shared
            let downloadedIDs = Set(
                entries.lazy
                    .filter { $0.kind == .photo && store.isDownloaded(id: $0.id) }
                    .map(\.id))
            let source = WatchComplicationBuilder.buildSource(
                entries: entries, folderKey: folderKey, rev: rev,
                revealedHidden: revealedHidden, keyTitle: self.keyTitle,
                posterCircular: p.circular, posterCorner: p.corner, posterLarge: p.large,
                downloadedIDs: downloadedIDs)
            guard let url = WatchComplicationSharing.sourceURL() else { return }
            if let data = try? WatchComplicationSharing.encode(source) {
                try? data.write(to: url, options: .atomic)
                self.reloadWidget()
            }
        }
    }

    /// Build crisp complication posters from the DOWNLOADED full images of the
    /// selected folder (decrypt → downscale → JPEG), so the rectangular
    /// complication is sharp instead of a blurry upscale of the tiny manifest
    /// thumbnail. Bounded (the complication only rotates through a handful) and
    /// best-effort — any image we can't decrypt just falls back to its thumbnail.
    /// Generate a poster sized for EACH family from the DOWNLOADED full images
    /// of the selected folder. Each accessory family has its own hard image-size
    /// cap (a UIImage(data:) is scale-1, so px == pt) — exceeding it throws
    /// ArchivingError → a blank render — so we render three distinct sizes:
    ///   • CORNER     ~78px  (under the ~81.6pt corner cap)
    ///   • CIRCULAR   ~118px (under the ~122.4pt circular cap)
    ///   • RECTANGULAR ~400px (the full-width family allows more)
    private func posters(entries: [WatchManifestEntry], revealedHidden: Bool) async
        -> (circular: [String: Data], corner: [String: Data], large: [String: Data]) {
        guard !selectedFolderKey.isEmpty,
              let key = WatchSyncCoordinator.shared.currentKey() else { return ([:], [:], [:]) }
        let store = WatchLibraryStore.shared
        var circular: [String: Data] = [:]
        var corner: [String: Data] = [:]
        var large: [String: Data] = [:]
        let maxImages = 15
        for e in entries where e.kind == .photo {
            if circular.count >= maxImages { break }
            if e.hidden && !revealedHidden { continue }
            guard keyTitle(for: e).key == selectedFolderKey else { continue }
            guard store.isDownloaded(id: e.id) else { continue }
            // Yield between items so the decrypt/downscale work never blocks the
            // UI (this used to run synchronously and froze the app).
            await Task.yield()
            guard let url = try? store.decryptToTemporaryFile(entry: e, key: key) else { continue }
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            if let c = Self.jpeg(from: url, maxPixel: 78)  { corner[e.id] = c }
            if let s = Self.jpeg(from: url, maxPixel: 118) { circular[e.id] = s }
            if let l = Self.jpeg(from: url, maxPixel: 400) { large[e.id] = l }
        }
        return (circular, corner, large)
    }

    /// Downscale `url` to a `maxPixel` JPEG via ImageIO (no UIGraphicsImageRenderer
    /// — unavailable on watchOS), honouring EXIF orientation.
    private static func jpeg(from url: URL, maxPixel: Int) -> Data? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private func clearSource() {
        guard let url = WatchComplicationSharing.sourceURL() else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func reloadWidget() {
        WidgetCenter.shared.reloadTimelines(ofKind: kind)
    }
}
