//
//  PhotosAlbumEditGate.swift
//  Enter Space
//
//  Decides whether the user may edit album membership for a photo.
//
//  Album edits are persisted by rewriting the item's `<stem>.json` sidecar on
//  the remote. If a scheduled sync WRITES INTO that folder, its next run
//  overwrites the sidecar and the user's work silently disappears. Rather than
//  let people discover that the hard way, the edit affordances are disabled
//  whenever a sync could clobber them, and say which job is responsible.
//
//  Lives in the app target because `ScheduledSyncManager` does.
//

import Foundation
import SwiftUI

// MARK: - Environment plumbing

/// Everything a grid needs to offer album editing.
///
/// Passed via the environment rather than threaded through
/// `PhotosLibraryRootView`'s half-dozen grid call sites — the root view already
/// does exactly this for `photosViewerCoordinator`.
///
/// A plain VALUE, not an ObservableObject: `@Environment` delivers a reference
/// but does not observe its `@Published` properties, so a class here would
/// leave `isScanning` / `albumTitles` changes invisible to the grids. The host
/// already re-renders on the state these derive from, so recomputing the value
/// each pass is both simpler and actually correct.
struct PhotosAlbumEditContext: Equatable {
    let store: MediaIndexStore

    /// True while a scan is in flight. Editing is suspended for the duration.
    ///
    /// Not cosmetic: the scanner SNAPSHOTS each sidecar's size/mtime at the
    /// start of its sidecar loop and persists that cursor at the END of the
    /// scan. An edit landing in between records OUR new mtime against the
    /// scanner's OLD parsed content — so the next scan sees an unchanged stamp
    /// and never re-reads the edit. The local store write would mask that here
    /// while a peer (or a deep rescan) disagreed.
    var isScanning = false

    static func == (a: Self, b: Self) -> Bool {
        a.store === b.store && a.isScanning == b.isScanning
    }

    /// Album titles to offer in "Add to Album".
    ///
    /// `.sidecar` origin ONLY: `.user` albums have no sidecar backing, and
    /// `.timelapse` albums are cleared and rebuilt by every scan — filing into
    /// one would silently evaporate on the next pass.
    static func offeredAlbumTitles(store: MediaIndexStore) async -> [String] {
        let albums = (try? await store.albums()) ?? []
        return albums.filter { $0.origin == .sidecar }.map(\.title).sorted()
    }
}

private struct PhotosAlbumEditContextKey: EnvironmentKey {
    static let defaultValue: PhotosAlbumEditContext? = nil
}

extension EnvironmentValues {
    /// Root-provided album-edit context. `nil` in hosts where album editing
    /// isn't offered (previews, tvOS).
    var photosAlbumEditContext: PhotosAlbumEditContext? {
        get { self[PhotosAlbumEditContextKey.self] }
        set { self[PhotosAlbumEditContextKey.self] = newValue }
    }
}

// MARK: - Gate

enum PhotosAlbumEditGate {

    /// Why editing is unavailable, phrased for direct display.
    enum Block {
        /// A scheduled sync writes into this folder and would overwrite the
        /// sidecar we'd edit.
        case sync(name: String)
        /// A scan is in flight; an edit now could be lost to its cursor.
        case scanning

        var reason: String {
            switch self {
            case .sync(let name):
                return "Album editing is off while “\(name)” syncs into this folder — "
                    + "its next run would overwrite your changes."
            case .scanning:
                return "Album editing is off while the library is scanning. "
                    + "It'll be available as soon as the scan finishes."
            }
        }

        var syncName: String? {
            if case .sync(let name) = self { return name }
            return nil
        }
    }

    /// The sync blocking edits to `item`, or nil when editing is safe.
    ///
    /// Matches on the side(s) a job WRITES:
    ///
    ///  - Normally that's the DESTINATION only. A job that copies *out* of a
    ///    folder reads it and can't clobber anything, so it must not block —
    ///    otherwise every backup job would disable editing on the library it
    ///    backs up, which is most of them.
    ///  - `.bisync` is the exception: it writes BOTH directions by definition,
    ///    so a bisync whose *source* is this folder can revert an edit just as
    ///    easily as one whose destination is.
    ///  - `.photosBackup` is the job this gate mainly exists for. Its
    ///    destination check catches it (`usesSourcePath == false` — its source
    ///    is the local Apple Photos library, not a remote path), and with
    ///    `photosExportMetadata` on it rewrites the very `<stem>.json` files we
    ///    edit, from Photos as the source of truth.
    ///
    /// Per-item rather than per-source: it handles a destination nested inside
    /// the library folder exactly, where a source-level check would have to
    /// conservatively block the whole library.
    static func block(
        forItemPath itemPath: String,
        remote: String,
        syncs: [ScheduledSync]
    ) -> Block? {
        for sync in syncs where sync.isEnabled {
            for (writeRemote, writePath) in writtenSides(of: sync) {
                // `writeRemote == nil` is a LOCAL destination, which can never
                // contain a remote item — Optional == promotion handles it, no
                // unwrapping needed.
                guard writeRemote == remote else { continue }
                if PhotosPathMatch.hasPathPrefix(itemPath, writePath) {
                    return .sync(name: sync.name)
                }
            }
        }
        return nil
    }

    /// Convenience for gating a whole selection: the first block found.
    static func block(
        forItems items: [MediaIndexItem],
        syncs: [ScheduledSync]
    ) -> Block? {
        for item in items {
            if let block = block(forItemPath: item.path, remote: item.remote, syncs: syncs) {
                return block
            }
        }
        return nil
    }

    /// The (remote, path) pairs a job writes into.
    private static func writtenSides(of sync: ScheduledSync) -> [(String?, String)] {
        var sides: [(String?, String)] = [(sync.destinationRemote, sync.destinationPath)]
        if sync.syncType == .bisync, sync.syncType.usesSourcePath {
            sides.append((sync.sourceRemote, sync.sourcePath))
        }
        return sides
    }
}
