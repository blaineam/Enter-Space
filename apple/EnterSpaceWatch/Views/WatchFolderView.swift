//
//  WatchFolderView.swift
//  EnterSpaceWatch
//
//  Item browse for one library group (folder / Recents / Favorites /
//  a level inside a structured synced root). Two layouts the user toggles
//  between with the toolbar control:
//
//    - LIST: rows. VIDEO items render as LARGE poster-forward cards (easy to
//      pick what to watch) using the embedded movie poster when present, else
//      the 873 generated poster; photos/audio stay compact with their art.
//    - GRID: a watch-sized version of the MediaStream poster grid — two
//      columns of thumbnails, tap a cell to jump into the player at that item.
//
//  Both layouts open WatchMediaPlayerView on the SAME ordered list at the
//  tapped index. Downloaded items open instantly; others fetch on demand.
//  The chosen layout persists across the app (UserDefaults).
//

import SwiftUI
import UIKit

extension WatchManifestEntry {
    /// "1:23" / "1:02:03" playback length captured at sync time, or nil for
    /// images / items synced before duration was recorded.
    var durationText: String? {
        guard let d = durationSeconds, d > 0, d.isFinite else { return nil }
        let s = Int(d.rounded())
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// Show a "has sound" speaker glyph for a video we detected an audio track
    /// on at sync time (nil/false ⇒ no glyph).
    var showsAudioGlyph: Bool { kind == .video && hasAudio == true }
}

/// A compact duration pill + optional speaker glyph, for overlaying on posters.
struct WatchDurationBadge: View {
    let entry: WatchManifestEntry
    var body: some View {
        if entry.durationText != nil || entry.showsAudioGlyph {
            HStack(spacing: 3) {
                if entry.showsAudioGlyph {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 8))
                }
                if let d = entry.durationText {
                    Text(d).font(.system(size: 9, weight: .semibold, design: .rounded))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(.black.opacity(0.55), in: Capsule())
        }
    }
}

/// Media-type filter for browsing — mirrors the iOS / Apple TV kind filters
/// (Photos / Animated / Videos / Audio).
enum WatchMediaFilter: String, CaseIterable, Identifiable {
    case all, photos, animated, videos, audio
    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "All"
        case .photos: return "Photos"
        case .animated: return "Animated"
        case .videos: return "Videos"
        case .audio: return "Audio"
        }
    }
    var systemImage: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .photos: return "photo"
        case .animated: return "photo.stack"
        case .videos: return "film"
        case .audio: return "music.note"
        }
    }
    func matches(_ e: WatchManifestEntry) -> Bool {
        switch self {
        case .all: return true
        case .photos: return e.kind == .photo && e.isAnimated != true
        case .animated: return e.kind == .photo && e.isAnimated == true
        case .videos: return e.kind == .video
        case .audio: return e.kind == .audio
        }
    }
}

/// Sort key for browsing (name / date / size). Cycled with direction on the
/// watch since watchOS has no dropdown menu.
enum WatchSortKey: String, CaseIterable {
    case name, date, size
    var label: String {
        switch self {
        case .name: return "Name"
        case .date: return "Date"
        case .size: return "Size"
        }
    }
}

/// List vs grid, remembered app-wide.
enum WatchBrowseLayout: String {
    case list
    case grid

    static let defaultsKey = "watch-browse-layout"

    static var current: WatchBrowseLayout {
        get { WatchBrowseLayout(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .list }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }
}

struct WatchFolderView: View {
    let title: String
    let entries: [WatchManifestEntry]

    @EnvironmentObject private var store: WatchLibraryStore
    @EnvironmentObject private var coordinator: WatchSyncCoordinator
    @EnvironmentObject private var reveal: WatchHiddenReveal

    @State private var layout: WatchBrowseLayout = WatchBrowseLayout.current
    @State private var filter: WatchMediaFilter = .all
    @State private var sortKey: WatchSortKey = .name
    @State private var sortAscending = true
    /// Drives the browse-controls overlay (trailing button + press-and-hold).
    @State private var showingControls = false

    /// SECURITY: hidden items drop out of this folder the instant the session
    /// locks — so backgrounding (which re-locks) and returning never exposes a
    /// hidden item, even if the user had drilled into a folder while unlocked.
    private var visible: [WatchManifestEntry] {
        entries.filter { reveal.isRevealed || !$0.hidden }
    }

    /// Entries after the media-type filter AND the chosen sort. The list, grid,
    /// and the slideshow playlist all open on THIS ordered list, so the tapped
    /// index always matches what's shown.
    private var filtered: [WatchManifestEntry] {
        let base = filter == .all ? visible : visible.filter { filter.matches($0) }
        let asc = base.sorted { a, b in
            switch sortKey {
            case .name: return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            case .date: return (a.sourceModified ?? 0) < (b.sourceModified ?? 0)
            case .size: return a.encryptedBytes < b.encryptedBytes
            }
        }
        return sortAscending ? asc : asc.reversed()
    }

    /// Only offer filter categories that actually have media in this folder
    /// (plus All) — no dead filters.
    private var availableFilters: [WatchMediaFilter] {
        [.all] + WatchMediaFilter.allCases.filter { f in
            f != .all && visible.contains { f.matches($0) }
        }
    }

    /// Cycle Name↑ → Name↓ → Date↑ → Date↓ → Size↑ → Size↓ → Name↑.
    private func cycleSort() {
        if sortAscending {
            sortAscending = false
        } else {
            sortAscending = true
            let all = WatchSortKey.allCases
            if let i = all.firstIndex(of: sortKey) { sortKey = all[(i + 1) % all.count] }
        }
    }

    /// Cycle the media-type filter (All → Photos → …), skipping absent kinds.
    private func cycleFilter() {
        let avail = availableFilters
        if let idx = avail.firstIndex(of: filter) {
            filter = avail[(idx + 1) % avail.count]
        } else {
            filter = .all
        }
    }

    /// Rows for the browse-controls overlay. Recomputed each render so the
    /// labels update the instant a tap mutates layout / filter / sort.
    private var controlRows: [WatchBrowseControlRow] {
        var rows: [WatchBrowseControlRow] = [
            WatchBrowseControlRow(
                id: "layout",
                systemImage: layout == .list ? "list.bullet" : "square.grid.2x2",
                label: "Layout: \(layout == .list ? "List" : "Grid")"
            ) {
                layout = (layout == .list) ? .grid : .list
                WatchBrowseLayout.current = layout
            }
        ]
        // Filter only when the folder actually holds more than one kind.
        if availableFilters.count > 2 {
            rows.append(WatchBrowseControlRow(
                id: "filter",
                systemImage: filter == .all
                    ? "line.3.horizontal.decrease.circle" : filter.systemImage,
                label: "Filter: \(filter.label)"
            ) { cycleFilter() })
        }
        rows.append(WatchBrowseControlRow(
            id: "sort",
            systemImage: sortIcon,
            label: "Sort: \(sortKey.label) \(sortAscending ? "↑" : "↓")"
        ) { cycleSort() })
        return rows
    }

    private var sortIcon: String {
        switch sortKey {
        case .name: return sortAscending ? "arrow.up.doc" : "arrow.down.doc"
        case .date: return sortAscending ? "calendar.badge.clock" : "calendar"
        case .size: return sortAscending ? "arrow.up.circle" : "arrow.down.circle"
        }
    }

    var body: some View {
        Group {
            switch layout {
            case .list:
                listBody
            case .grid:
                WatchMediaGrid(title: title, entries: filtered)
            }
        }
        .navigationTitle(title)
        // Leading edge is intentionally EMPTY so the system back button owns
        // it — a custom `.topBarLeading` item replaces the back chevron on
        // watchOS, which is exactly the bug that stranded users in folders.
        // All browse controls live in ONE trailing button + the press-and-hold
        // overlay (see WatchBrowseControls).
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                WatchBrowseOptionsButton(isPresented: $showingControls)
            }
        }
        .watchBrowseOptionsLongPress($showingControls)
        .overlay {
            if filtered.isEmpty {
                ContentUnavailableView("Nothing Here", systemImage: "tray")
            }
        }
        .overlay {
            if showingControls {
                WatchBrowseControlsOverlay(isPresented: $showingControls, rows: controlRows)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: showingControls)
    }

    // MARK: List layout

    private var listBody: some View {
        List {
            ForEach(Array(filtered.enumerated()), id: \.element.id) { index, entry in
                NavigationLink {
                    WatchMediaPlayerView(entries: filtered, startIndex: index, title: title)
                } label: {
                    if entry.kind == .video {
                        WatchVideoCard(entry: entry)
                    } else {
                        WatchCompactRow(entry: entry)
                    }
                }
                // 886: video rows are full-bleed poster cards, so strip the
                // default List leading inset that left a weird empty gutter on
                // the left of the card. Compact (photo/audio) rows keep the
                // standard inset where the leading-icon layout expects it.
                .listRowInsets(entry.kind == .video
                               ? EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)
                               : nil)
                .swipeActions(edge: .leading) {
                    // Group E: favorite/unfavorite the item from the list.
                    Button {
                        store.toggleFavorite(id: entry.id)
                    } label: {
                        Label(store.isFavorite(entry) ? "Unfavorite" : "Favorite",
                              systemImage: store.isFavorite(entry) ? "star.slash" : "star")
                    }
                    .tint(.yellow)
                }
                .swipeActions {
                    if store.isDownloaded(id: entry.id) {
                        Button(role: .destructive) {
                            store.removeDownload(id: entry.id)
                        } label: {
                            Label("Remove Download", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Compact row (photos / audio)

/// Photos and audio keep the compact leading-icon row: poster/art thumbnail
/// (or kind glyph), name, size, download state.
struct WatchCompactRow: View {
    let entry: WatchManifestEntry
    @EnvironmentObject private var store: WatchLibraryStore
    @EnvironmentObject private var coordinator: WatchSyncCoordinator

    var body: some View {
        Label {
            VStack(alignment: .leading) {
                Text(entry.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 4) {
                    if store.isFavorite(entry) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.yellow)
                    }
                    if let dur = entry.durationText {
                        Text(dur)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if entry.showsAudioGlyph {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                    Text(WatchByteFormat.string(entry.encryptedBytes))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if coordinator.downloading.contains(entry.id) {
                        ProgressView()
                            .controlSize(.mini)
                    } else if !store.isDownloaded(id: entry.id) {
                        Image(systemName: "icloud.and.arrow.down")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } icon: {
            WatchThumbnailIcon(entry: entry)
        }
    }
}

// MARK: - Large video card

/// VIDEO list rows render as a LARGE poster-forward card so the user can see
/// at a glance what each clip is. The poster is the embedded movie poster
/// carried in the manifest entry (the 873 thumbnail — a representative frame
/// for video). A play badge + name overlay sit on the artwork; a download
/// glyph shows when the clip isn't cached yet.
struct WatchVideoCard: View {
    let entry: WatchManifestEntry
    @EnvironmentObject private var store: WatchLibraryStore
    @EnvironmentObject private var coordinator: WatchSyncCoordinator

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            poster
            LinearGradient(
                colors: [.clear, .black.opacity(0.65)],
                startPoint: .center, endPoint: .bottom)

            // Duration + "has sound" badge, top-trailing on the poster.
            VStack {
                HStack {
                    Spacer()
                    WatchDurationBadge(entry: entry)
                }
                Spacer()
            }
            .padding(6)
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(2)
                        .foregroundStyle(.white)
                    HStack(spacing: 4) {
                        if store.isFavorite(entry) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.yellow)
                        }
                        Text(WatchByteFormat.string(entry.encryptedBytes))
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                Spacer()
                if coordinator.downloading.contains(entry.id) {
                    ProgressView()
                        .controlSize(.small)
                } else if !store.isDownloaded(id: entry.id) {
                    Image(systemName: "icloud.and.arrow.down")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.9))
                }
            }
            .padding(8)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 110)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("video-card")
        .accessibilityLabel("Video: \(entry.name)")
    }

    @ViewBuilder
    private var poster: some View {
        if let data = entry.thumbnail, let ui = UIImage(data: data) {
            Image(uiImage: ui)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ZStack {
                Rectangle().fill(.quaternary)
                Image(systemName: "play.rectangle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Grid layout

/// A watch-sized version of the MediaStream poster grid: two columns of
/// thumbnail cells. Tapping a cell opens the player on the SAME ordered list
/// at that item's index (grid/list item selection → player index parity).
struct WatchMediaGrid: View {
    let title: String
    let entries: [WatchManifestEntry]

    private let columns = [
        GridItem(.flexible(), spacing: 4),
        GridItem(.flexible(), spacing: 4),
    ]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    NavigationLink {
                        WatchMediaPlayerView(entries: entries, startIndex: index, title: title)
                    } label: {
                        WatchGridCell(entry: entry)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 2)
        }
        .accessibilityIdentifier("media-grid")
    }
}

/// One poster cell in the watch grid. Square poster (the 873 thumbnail), with
/// a play badge for video, a favourite star, and an offline-download glyph
/// when the item isn't cached.
struct WatchGridCell: View {
    let entry: WatchManifestEntry
    @EnvironmentObject private var store: WatchLibraryStore
    @EnvironmentObject private var coordinator: WatchSyncCoordinator

    var body: some View {
        // PRIORITY 4: clip the thumbnail to its square cell so images can never
        // overflow / collide with the neighbouring column. A GeometryReader
        // gives a definite square side; the poster fills it, is `.clipped()`,
        // and the whole cell is `.clipShape`d. Overlays sit inside the same
        // clipped square.
        GeometryReader { geo in
            let side = geo.size.width
            ZStack(alignment: .topTrailing) {
                poster
                    .frame(width: side, height: side)
                    .clipped()

                VStack(alignment: .trailing, spacing: 2) {
                    if store.isFavorite(entry) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(.yellow)
                            .shadow(radius: 1)
                    }
                    if coordinator.downloading.contains(entry.id) {
                        ProgressView().controlSize(.mini)
                    } else if !store.isDownloaded(id: entry.id) {
                        Image(systemName: "icloud.and.arrow.down")
                            .font(.system(size: 8))
                            .foregroundStyle(.white)
                            .shadow(radius: 1)
                    }
                }
                .padding(3)

                if entry.kind == .video {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(.white)
                        .shadow(radius: 1)
                        .frame(width: side, height: side)
                }

                // Duration + sound badge, bottom-trailing.
                VStack {
                    Spacer()
                    HStack { Spacer(); WatchDurationBadge(entry: entry) }
                }
                .padding(3)
                .frame(width: side, height: side)
            }
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        // Reserve a square in the grid cell (GeometryReader is greedy otherwise).
        .aspectRatio(1, contentMode: .fit)
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("grid-cell")
        .accessibilityLabel(entry.name)
    }

    @ViewBuilder
    private var poster: some View {
        if let data = entry.thumbnail, let ui = UIImage(data: data) {
            Image(uiImage: ui)
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                Rectangle().fill(.quaternary)
                Image(systemName: entry.kind.systemImageName)
                    .font(.system(size: 20))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Byte formatting

enum WatchByteFormat {
    static func string(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

// MARK: - List-row leading icon (photos / audio thumbnail)

/// List-row leading icon: the synced poster thumbnail when the manifest
/// carries one, otherwise the media-kind SF Symbol. The thumbnail rides
/// inside the (already-decrypted) manifest entry — no extra fetch — so it
/// renders even before the full media blob is downloaded, and works fully
/// offline. A video poster gets a small play badge so its kind reads at a
/// glance. Items synced before thumbnails existed (thumbnail == nil) fall
/// back to the glyph exactly as before.
struct WatchThumbnailIcon: View {
    let entry: WatchManifestEntry

    private static let side: CGFloat = 28

    var body: some View {
        if let data = entry.thumbnail, let ui = UIImage(data: data) {
            ZStack(alignment: .bottomTrailing) {
                Image(uiImage: ui)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: Self.side, height: Self.side)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                if entry.kind == .video {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.white)
                        .shadow(radius: 1)
                        .padding(1)
                }
            }
            .accessibilityHidden(true)
        } else {
            Image(systemName: entry.kind.systemImageName)
        }
    }
}
