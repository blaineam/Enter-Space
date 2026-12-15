//
//  PhotosSidebar.swift
//  Enter Space
//
//  Rich, Photos-style sidebar for the Photos Library. Replaces the old flat
//  Timeline / Places / Albums / Search list. Three sections:
//
//    • Library      — Timeline, Places, and (only while the offline store
//                     holds anything) Downloaded. Search is NOT a row: it
//                     lives in the toolbar/nav search field the root view
//                     provides, swapping the detail to results while a query
//                     is active.
//    • Media Types  — Favorites / Photos / Videos / Live Photos / RAW / Screenshots /
//                     360 as directly selectable rows, each applying the
//                     matching MediaFilter to the timeline (not buried behind
//                     search chips).
//    • Albums       — an expandable disclosure tree; selecting an album
//                     filters the grid to it.
//
//  macOS renders it as a `List` with `Section`s + a `DisclosureGroup`, using
//  the `.sidebar` list style. iOS reuses the same rows in a grouped
//  `InsetGroupedListStyle`. The selection is a single `PhotosSidebarItem`
//  binding owned by the root view, which maps it to the pane + filter.
//
//  iOS/macOS only — excluded from EnterSpaceTV (membership exception + the
//  `#if !os(tvOS)` guard below), like the rest of PhotosLibrary/.
//

#if !os(tvOS)

import SwiftUI

// MARK: - Selection model

/// One selectable sidebar destination. Drives both which pane the detail shows
/// and (for media-type / album rows) which `MediaFilter` the timeline uses.
enum PhotosSidebarItem: Hashable {
    case timeline
    case places
    case downloads
    case favorites
    case kind(MediaIndexItem.Kind)
    case album(PhotosAlbum.ID)
    /// The full-window albums GRID (the Albums row label). A REAL selection
    /// (not just a root-view flag) because on iPhone the collapsed
    /// NavigationSplitView only pushes the detail column when the sidebar
    /// selection changes — the flag alone opened nothing ("albums grid view
    /// never opens" while tapping an expanded album row worked).
    case albumsGrid

    /// The timeline lives behind timeline / favorites / kind / album; places
    /// and downloads are their own panes.
    var isTimelineFiltered: Bool {
        switch self {
        case .timeline, .favorites, .kind, .album: return true
        case .places, .downloads, .albumsGrid: return false
        }
    }

    /// The filter this row applies to the timeline. `.all` for the plain
    /// timeline; places/downloads return `.all` (they don't drive the grid).
    func filter(albumID: PhotosAlbum.ID? = nil) -> MediaFilter {
        switch self {
        case .timeline, .places, .downloads, .albumsGrid:
            return .all
        case .favorites:
            return MediaFilter(favoritesOnly: true)
        case .kind(let k):
            return MediaFilter(kinds: [k])
        case .album(let id):
            return MediaFilter(albumID: id)
        }
    }
}

// MARK: - Sidebar

struct PhotosSidebar: View {
    let albums: [PhotosAlbum]
    let library: any PhotosLibraryDataSource
    @Binding var selection: PhotosSidebarItem?
    /// Expansion state for the Albums disclosure group.
    @Binding var albumsExpanded: Bool
    /// Tapping the Albums row LABEL (not the caret) opens a full-window grid of
    /// the album tree. The caret expands/collapses the inline list.
    var onOpenAlbumsGrid: () -> Void = {}

    /// Live offline-store mirror: the Downloaded row only exists while
    /// something is actually stored (appears with the first download,
    /// disappears with the last removal — the root view handles falling back
    /// to Timeline if it was selected when it emptied).
    @ObservedObject var offlineManager: OfflineDownloadManager = PhotosOfflineMedia.manager

    /// Media-type rows, in the order the feedback requested.
    private static let mediaTypeKinds: [MediaIndexItem.Kind] =
        [.photo, .video, .live, .raw, .screenshot, .panorama, .pano360]

    var body: some View {
        List(selection: $selection) {
            Section("Library") {
                row(.timeline, title: String(localized: "Timeline"), symbol: "photo.on.rectangle.angled")
                row(.places, title: String(localized: "Places"), symbol: "map")
                // Pending work counts: the row has to exist the moment
                // something is queued, or there is nowhere to go and watch it.
                if !offlineManager.storedIDs.isEmpty || offlineManager.hasPendingWork {
                    row(.downloads, title: String(localized: "Downloaded"), symbol: "arrow.down.circle")
                }
            }

            Section("Media Types") {
                row(.favorites, title: String(localized: "Favorites"), symbol: "heart.fill", tint: .pink)
                ForEach(Self.mediaTypeKinds, id: \.self) { kind in
                    row(.kind(kind), title: kind.displayName, symbol: kind.symbolName)
                }
            }

            Section {
                // Two distinct targets: the label opens the full-window album
                // grid; the caret expands/collapses the inline album list.
                albumsHeader

                if albumsExpanded {
                    if albums.isEmpty {
                        Text("No albums yet")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(albums) { album in
                            albumRow(album)
                                .tag(PhotosSidebarItem.album(album.id))
                        }
                    }
                }
            }
        }
        #if os(macOS)
        .listStyle(.sidebar)
        #else
        .listStyle(.insetGrouped)
        #endif
    }

    // MARK: Albums header (two-target row)

    private var albumsHeader: some View {
        HStack(spacing: 8) {
            // Label target → full-window album grid.
            Button(action: onOpenAlbumsGrid) {
                Label("Albums", systemImage: "rectangle.stack")
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Caret target → expand/collapse inline list.
            Button {
                withAnimation { albumsExpanded.toggle() }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(albumsExpanded ? 90 : 0))
                    .padding(6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(albumsExpanded ? "Collapse Albums" : "Expand Albums")
        }
    }

    // MARK: Rows

    private func row(
        _ item: PhotosSidebarItem,
        title: String,
        symbol: String,
        tint: Color? = nil
    ) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: symbol)
                .foregroundStyle(tint ?? Color.accentColor)
        }
        .tag(item)
    }

    private func albumRow(_ album: PhotosAlbum) -> some View {
        HStack(spacing: 8) {
            PhotosThumbImage(item: album.keyItem, library: library, cornerRadius: 4, targetSize: 64)
                .frame(width: 26, height: 26)
                .overlay {
                    if album.keyItem == nil {
                        Image(systemName: "rectangle.stack")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(album.title)
                    .lineLimit(1)
                Text("\(album.itemCount)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

#endif
