//
//  WatchStructuredFolderView.swift
//  EnterSpaceWatch
//
//  Navigable folder browser for a synced root the user set to PRESERVE
//  FOLDER STRUCTURE on the phone. Drives off the pure WatchFolderTree:
//  at each level it shows the child SUBFOLDERS (drill in) above the FILES
//  that live directly at this level. Tapping a file opens the player on
//  this level's file list at the right index; tapping a folder pushes the
//  next level.
//
//  Layout parity: the FILES at a level honour the same list/grid toggle as
//  WatchFolderView (large video cards in list, poster grid in grid), so the
//  experience matches flat browsing once you're inside a folder.
//
//  STRETCH (watch-side toggle): the ROOT level carries a "flatten" toolbar
//  button — a session-only override that shows the whole synced root as one
//  flat list/grid without changing the iOS-persisted choice. watchOS
//  deprecated `contextMenu`/long-press, so a supported toolbar button stands
//  in; the iOS per-folder control remains the source of truth.
//

import SwiftUI

struct WatchStructuredFolderView: View {
    /// Display name of the synced root (shown at the top level).
    let rootTitle: String
    /// Relative-path prefix already descended into ("" = root level).
    let prefix: String
    /// ALL entries under this synced root (every level — the tree filters).
    let entries: [WatchManifestEntry]

    @EnvironmentObject private var reveal: WatchHiddenReveal
    @State private var layout: WatchBrowseLayout = WatchBrowseLayout.current
    /// Session-only "show everything flat" override (the watch-side stretch).
    @State private var flatOverride = false
    @State private var sortKey: WatchSortKey = .name
    @State private var sortAscending = true
    /// Drives the browse-controls overlay (trailing button + press-and-hold).
    @State private var showingControls = false

    /// SECURITY: hidden items drop out of the tree the instant the session locks
    /// (e.g. on backgrounding), so a folder drilled into while unlocked can't
    /// expose hidden media after returning.
    private var visibleEntries: [WatchManifestEntry] {
        entries.filter { reveal.isRevealed || !$0.hidden }
    }

    private var level: WatchBrowseLevel {
        WatchFolderTree.level(of: visibleEntries, at: prefix)
    }

    /// Level with files reordered by sortKey (folders stay first, tree order).
    private var displayLevel: WatchBrowseLevel {
        let base = level
        let files = sortedFiles(base.playableEntries)
        var nodes: [WatchBrowseNode] = []
        for node in base.nodes {
            if case .folder = node { nodes.append(node) }
        }
        for (i, entry) in files.enumerated() {
            nodes.append(.file(entry: entry, playlistIndex: i))
        }
        return WatchBrowseLevel(nodes: nodes, playableEntries: files)
    }

    private var title: String {
        if prefix.isEmpty { return rootTitle }
        return (prefix as NSString).lastPathComponent
    }

    /// Sort files the same way as WatchFolderView (folders keep tree order).
    private func sortedFiles(_ files: [WatchManifestEntry]) -> [WatchManifestEntry] {
        let asc = files.sorted { a, b in
            switch sortKey {
            case .name: return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            case .date: return (a.sourceModified ?? 0) < (b.sourceModified ?? 0)
            case .size: return a.encryptedBytes < b.encryptedBytes
            }
        }
        return sortAscending ? asc : asc.reversed()
    }

    private func cycleSort() {
        if sortAscending {
            sortAscending = false
        } else {
            sortAscending = true
            let all = WatchSortKey.allCases
            if let i = all.firstIndex(of: sortKey) { sortKey = all[(i + 1) % all.count] }
        }
    }

    private var sortIcon: String {
        switch sortKey {
        case .name: return sortAscending ? "arrow.up.doc" : "arrow.down.doc"
        case .date: return sortAscending ? "calendar.badge.clock" : "calendar"
        case .size: return sortAscending ? "arrow.up.circle" : "arrow.down.circle"
        }
    }

    /// Rows for the browse-controls overlay. Recomputed each render so labels
    /// update the instant a tap mutates layout / flatten / sort.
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
        // Flatten is a root-level-only, session-only override of the iOS choice.
        if prefix.isEmpty {
            rows.append(WatchBrowseControlRow(
                id: "flatten",
                systemImage: flatOverride ? "folder" : "rectangle.grid.1x2",
                label: flatOverride ? "Browsing: Flat" : "Browsing: Folders"
            ) { flatOverride.toggle() })
        }
        rows.append(WatchBrowseControlRow(
            id: "sort",
            systemImage: sortIcon,
            label: "Sort: \(sortKey.label) \(sortAscending ? "↑" : "↓")"
        ) { cycleSort() })
        return rows
    }

    var body: some View {
        Group {
            if flatOverride {
                // Whole-root flat view (session-only override).
                let flat = sortedFiles(WatchFolderTree.flatEntries(visibleEntries))
                switch layout {
                case .list: flatList(flat)
                case .grid: WatchMediaGrid(title: rootTitle, entries: flat)
                }
            } else {
                switch layout {
                case .list: structuredList
                case .grid: structuredGrid
                }
            }
        }
        .navigationTitle(title)
        // Leading edge stays EMPTY so the system back button owns it — a
        // custom `.topBarLeading` item replaces the back chevron on watchOS,
        // which stranded users inside folders. Controls live in one trailing
        // button + the press-and-hold overlay (see WatchBrowseControls).
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                WatchBrowseOptionsButton(isPresented: $showingControls)
            }
        }
        .watchBrowseOptionsLongPress($showingControls)
        .overlay {
            if displayLevel.nodes.isEmpty && !flatOverride {
                ContentUnavailableView("Empty Folder", systemImage: "folder")
            }
        }
        .overlay {
            if showingControls {
                WatchBrowseControlsOverlay(isPresented: $showingControls, rows: controlRows)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: showingControls)
    }

    // MARK: Structured list (folders, then file rows)

    private var structuredList: some View {
        List {
            ForEach(Array(displayLevel.nodes.enumerated()), id: \.offset) { _, node in
                switch node {
                case let .folder(name, relativePrefix, itemCount):
                    NavigationLink {
                        WatchStructuredFolderView(
                            rootTitle: rootTitle, prefix: relativePrefix, entries: visibleEntries)
                    } label: {
                        Label {
                            VStack(alignment: .leading) {
                                Text(name).lineLimit(1)
                                Text("\(itemCount) items")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "folder")
                        }
                    }
                    .accessibilityIdentifier("structured-folder-row")
                case let .file(entry, playlistIndex):
                    NavigationLink {
                        WatchMediaPlayerView(
                            entries: displayLevel.playableEntries, startIndex: playlistIndex, title: title)
                    } label: {
                        if entry.kind == .video {
                            WatchVideoCard(entry: entry)
                        } else {
                            WatchCompactRow(entry: entry)
                        }
                    }
                }
            }
        }
    }

    // MARK: Structured grid (folder chips, then a poster grid of files)

    private var structuredGrid: some View {
        ScrollView {
            VStack(spacing: 6) {
                // Child folders as full-width navigable chips.
                ForEach(Array(displayLevel.nodes.enumerated()), id: \.offset) { _, node in
                    if case let .folder(name, relativePrefix, itemCount) = node {
                        NavigationLink {
                            WatchStructuredFolderView(
                                rootTitle: rootTitle, prefix: relativePrefix, entries: visibleEntries)
                        } label: {
                            HStack {
                                Image(systemName: "folder")
                                Text(name).lineLimit(1)
                                Spacer()
                                Text("\(itemCount)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity)
                            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("structured-folder-row")
                    }
                }
                // Files at this level as a poster grid (sorted).
                if !displayLevel.playableEntries.isEmpty {
                    WatchMediaGrid(title: title, entries: displayLevel.playableEntries)
                }
            }
            .padding(.horizontal, 2)
        }
    }

    // MARK: Flat override list

    private func flatList(_ flat: [WatchManifestEntry]) -> some View {
        List {
            ForEach(Array(flat.enumerated()), id: \.element.id) { index, entry in
                NavigationLink {
                    WatchMediaPlayerView(entries: flat, startIndex: index, title: rootTitle)
                } label: {
                    if entry.kind == .video {
                        WatchVideoCard(entry: entry)
                    } else {
                        WatchCompactRow(entry: entry)
                    }
                }
            }
        }
    }
}
