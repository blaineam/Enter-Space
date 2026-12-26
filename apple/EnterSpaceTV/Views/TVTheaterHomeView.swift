//
//  TVTheaterHomeView.swift
//  EnterSpaceTV
//
//  Netflix-style Theater home for tvOS. Binds to the shared `TheaterLibrary`
//  (the same backend view-model the iOS/macOS Theater UI uses) and renders:
//    * a hero/featured banner up top,
//    * horizontally-scrolling shelves of focusable poster cards
//      (Continue Watching, Recently Added, Movies, TV Shows, per-genre),
//    * a live scan-progress line that updates as the library streams in.
//
//  The library persists its resolved shelves to the app group, so this loads
//  instantly from cache on launch and only rescans on demand. Poster cards use
//  the tvOS focus engine (scale + lift + border on focus via a card button
//  style); each shelf is its own `.focusSection()` for natural D-pad travel.
//

import SwiftUI

struct TVTheaterHomeView: View {
    /// Standard tvOS content margin from the true screen edge. The scroll
    /// canvas ignores the horizontal safe area so shelves can bleed
    /// edge-to-edge while their content aligns to this margin — otherwise
    /// the safe-area inset and the old 48pt padding stacked up and squeezed
    /// every row well inside the 1920pt canvas.
    static let rowMargin: CGFloat = 90

    @StateObject private var library = TheaterLibrary.shared
    @State private var navigationPath = NavigationPath()
    @State private var showingSources = false
    /// Explicit feedback for a user-initiated Scan Now that hit a gate
    /// (already scanning / no folders / no TMDB key) — a tap must NEVER
    /// silently no-op.
    @State private var scanNotice: String?

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                // Non-empty shelves ALWAYS render — a library populated by a
                // peer's pulled `.enterspace/theater/` slice (or restored
                // from the on-disk cache) must show even when the roamed
                // source list or TMDB key hasn't landed on this TV yet.
                if !library.shelves.isEmpty {
                    content
                } else if library.sources.isEmpty {
                    emptyState
                } else {
                    loadingOrEmpty
                }
            }
            .navigationDestination(for: TheaterEntry.self) { entry in
                // The detail view pushes play sessions programmatically (so it
                // can ask Resume-or-Start-Over first) — hand it the path.
                TVTheaterDetailView(entry: entry, navigationPath: $navigationPath)
            }
            .navigationDestination(for: TheaterPlaySession.self) { session in
                TVTheaterPlayerView(queue: session.queue,
                                    startIndex: session.startIndex,
                                    startAt: session.startAt)
            }
        }
        // Keyed on the source list so roamed sources adopted AFTER first
        // appearance (iCloud KVS landing late) also trigger the first scan.
        .task(id: library.sources.map(\.id).joined(separator: "|")) {
            // Load instantly from the persisted cache; only kick a scan if we
            // have sources but nothing resolved yet (fresh install / cleared).
            // No TMDB key required — a keyless scan builds file-based entries
            // (filename titles, frame-grab posters) that upgrade in place.
            if !library.sources.isEmpty && library.shelves.isEmpty && !library.isBusy {
                library.scanAll()
            }
        }
        .sheet(isPresented: $showingSources) { manageSourcesSheet }
        // A scan actually starting supersedes any gate notice.
        .onChange(of: library.isBusy) { _, busy in
            if busy { scanNotice = nil }
        }
    }

    // MARK: - Scan Now (every gate surfaces — no silent no-ops)

    /// Single chokepoint for user-initiated scans. Each blocked gate maps to
    /// explicit UI: busy → status line, no folders → the manage sheet (which
    /// hosts Add Folder and the always-reachable TMDB key row) plus a notice
    /// explaining what's missing. A missing TMDB key is NOT a gate — the
    /// scan builds a file-based library and upgrades once a key exists.
    private func scanNow() {
        switch library.scanGate {
        case .busy:
            scanNotice = "Scanning is already in progress…"
        case .noSources:
            scanNotice = "Add a folder first — Theater has no linked folders to scan."
            showingSources = true
        case .ready:
            scanNotice = nil
            library.scanAll()
        }
    }

    @ViewBuilder
    private var scanNoticeLine: some View {
        if let scanNotice {
            Label(scanNotice, systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Source management (standalone TV setup)

    private var manageSourcesSheet: some View {
        TVManageSourcesSheet(
            title: "Theater Folders",
            subtitle: "Folders holding your movies and TV shows. Changes sync to your other devices through iCloud.",
            rows: library.sources.map {
                TVMediaSourceRow(id: $0.id, title: $0.displayName, remote: $0.remote, path: $0.path)
            },
            showsTMDBKeyEntry: true,
            onAdd: { remote, path in
                // Scans run with or without a TMDB key — a keyless scan
                // builds file-based entries that upgrade in place later.
                library.addSource(remote: remote, path: path)
                scanNotice = nil
                library.scanAll()
            },
            onRemove: { row in
                guard let source = library.sources.first(where: { $0.id == row.id }) else { return }
                library.removeSource(source)
                // Rescan the remaining folders (removing the LAST folder
                // must not scan — performScan would surface a gate error).
                if !library.sources.isEmpty {
                    library.scanAll()
                }
            },
            onTMDBKeySaved: {
                // Upgrade-in-place: resolve the file-based entries against
                // the freshly saved key without the user re-linking anything.
                library.tmdbKeyDidChange()
            },
            mirrorDomain: .theater,
            onMirrorsChanged: {
                // Rescan so the copies merge (or split) in the library.
                if !library.sources.isEmpty { library.scanAll() }
            }
        )
    }

    private var manageSourcesButton: some View {
        Button {
            showingSources = true
        } label: {
            Label("Manage Folders", systemImage: "folder.badge.gearshape")
                .font(.headline)
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
        }
        .buttonStyle(.bordered)
    }

    // MARK: - Content

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 44) {
                if let featured = library.featured {
                    heroBanner(featured)
                }

                if library.scanProgress.isActive {
                    scanProgressLine
                } else if let failure = library.scanFailure, !library.isBusy {
                    scanFailureText(failure)
                        .padding(.horizontal, Self.rowMargin)
                }

                ForEach(library.shelves) { shelf in
                    shelfRow(shelf)
                }

                HStack(spacing: 20) {
                    Button {
                        scanNow()
                    } label: {
                        Label("Scan Now", systemImage: "arrow.clockwise")
                            .font(.headline)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.bordered)

                    manageSourcesButton

                    scanNoticeLine

                    Spacer()
                }
                .padding(.horizontal, Self.rowMargin)
                .focusSection()

                theaterAttribution
                    .padding(.horizontal, Self.rowMargin)
                    .padding(.bottom, 40)
            }
            .padding(.top, 20)
        }
        // Row canvas spans the full screen width; each row applies
        // `rowMargin` itself, so horizontal shelves scroll edge-to-edge
        // (Netflix/TV-app style) instead of clipping at the safe area.
        .ignoresSafeArea(.container, edges: .horizontal)
    }

    // MARK: - Hero banner

    private func heroBanner(_ entry: TheaterEntry) -> some View {
        ZStack(alignment: .bottomLeading) {
            // Backdrop mode (nil aspect ratio): the art FILLS the banner frame
            // edge-to-edge. The old 16:7 fit mode rendered the art at its own
            // aspect (~960pt wide, centered) so the banner looked half-width.
            TVTheaterPoster(
                path: entry.backdropPath ?? entry.posterPath,
                size: .original,
                aspectRatio: nil,
                placeholderSystemImage: "film",
                fallbackEntry: entry
            )
            .frame(height: 460)
            .frame(maxWidth: .infinity)

            // Full-height scrim (bottom dark → top clear) covering the art's
            // entire extent — same treatment as the macOS Theater header, so
            // the title/button never sit past a hard gradient edge.
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.85), location: 0.0),
                    .init(color: .black.opacity(0.45), location: 0.35),
                    .init(color: .clear, location: 1.0),
                ],
                startPoint: .bottom, endPoint: .top)

            VStack(alignment: .leading, spacing: 12) {
                Text(entry.title)
                    .font(.largeTitle.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                HStack(spacing: 14) {
                    if let year = entry.year {
                        Text(String(year))
                    }
                    Text(entry.kind == .movie ? "Movie" : "TV Show")
                }
                .font(.headline)
                .foregroundStyle(.white.opacity(0.8))

                NavigationLink(value: entry) {
                    Label("View", systemImage: "info.circle")
                        .font(.headline)
                        .padding(.horizontal, 26)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 6)
            }
            .padding(48)
        }
        .frame(height: 460)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.horizontal, Self.rowMargin)
        .focusSection()
    }

    // MARK: - Shelf row

    private func shelfRow(_ shelf: TheaterShelf) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 20) {
                Text(verbatim: tvLocalized(shelf.title))
                    .font(.title3.weight(.semibold))
                // The whole queue, governable from the shelf header without a
                // long press — the Siri Remote makes a hidden long-press the
                // worst possible home for a bulk action.
                if shelf.id == "downloaded" {
                    OfflineDownloadsBulkControls(manager: TheaterOfflineMedia.manager)
                        .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Self.rowMargin)

            // The scroll view itself spans the full screen width (the outer
            // canvas ignores the horizontal safe area); the content pads in to
            // the standard margin, so cards scroll all the way to the screen
            // edge instead of vanishing at the safe-area line.
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 36) {
                    ForEach(shelf.entries) { entry in
                        if shelf.id == "continue" {
                            TVContinueWatchingCard(entry: entry, library: library,
                                                   navigationPath: $navigationPath)
                        } else {
                        NavigationLink(value: entry) {
                            TVTheaterCard(entry: entry, watchStore: library.watchStore,
                                          showsDownloadState: shelf.id == "downloaded")
                        }
                        .buttonStyle(.tvRoundedCard)
                        // tvOS's equivalent of a long press: press and hold
                        // SELECT on the focused card. Same actions as the
                        // iOS long press and the macOS right-click.
                        .contextMenu {
                            if shelf.id == "downloaded" {
                                let summary = TheaterOfflineMedia.summary(for: entry)
                                OfflineDownloadMenuItems(
                                    manager: TheaterOfflineMedia.manager,
                                    ids: summary.ids,
                                    isStored: summary.storedCount > 0,
                                    onDownload: { TheaterOfflineMedia.download(entry: entry) },
                                    onRemove: { TheaterOfflineMedia.removeDownload(entry: entry) })
                            }
                        }
                        }
                    }
                }
                .padding(.horizontal, Self.rowMargin)
                .padding(.vertical, 24)
            }
        }
        .focusSection()
    }

    // MARK: - Progress + attribution

    private var scanProgressLine: some View {
        HStack(spacing: 14) {
            if let fraction = library.scanProgress.fraction {
                ProgressView(value: fraction)
                    .frame(width: 220)
            } else {
                ProgressView()
            }
            Text(library.scanProgress.message)
                .font(.callout)
                .foregroundStyle(library.scanProgress.isError ? .red : .secondary)
        }
        .padding(.horizontal, Self.rowMargin)
    }

    private func scanFailureText(_ failure: TVScanFailure) -> some View {
        VStack(spacing: 10) {
            Text(failure.title)
                .font(.headline)
            Text(failure.reason.advice)
            if failure.othersListed {
                Text("Titles already in your library from folders that couldn’t be scanned were kept.")
            } else {
                Text("Your saved library and folders were not changed.")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private var theaterAttribution: some View {
        Text(TheaterConfiguration.tmdbAttribution)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    // MARK: - Empty / loading states

    private var loadingOrEmpty: some View {
        VStack(spacing: 20) {
            if library.isBusy {
                ProgressView()
                Text(library.scanProgress.message.isEmpty
                     ? "Scanning your library…" : library.scanProgress.message)
                    .font(.headline)
                    .foregroundStyle(.secondary)
            } else {
                // A failed scan says nothing about what the library holds.
                if let failure = library.scanFailure {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 64))
                        .foregroundStyle(.secondary)
                    Text("Couldn’t scan your library")
                        .font(.title2.weight(.semibold))
                    scanFailureText(failure)
                        .frame(maxWidth: 900)
                } else {
                    Image(systemName: "film.stack")
                        .font(.system(size: 64))
                        .foregroundStyle(.secondary)
                    Text("Your library is empty")
                        .font(.title2.weight(.semibold))
                }
                scanNoticeLine
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 720)
                HStack(spacing: 20) {
                    Button {
                        scanNow()
                    } label: {
                        Label("Scan Now", systemImage: "arrow.clockwise")
                            .padding(.horizontal, 24).padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)

                    manageSourcesButton
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 20) {
            Image(systemName: "film.stack")
                .font(.system(size: 72))
                .foregroundStyle(.secondary)
            Text("No Theater Sources")
                .font(.title.weight(.bold))
            Text("Add a movie or TV folder right here, or in Enter Space on your iPhone or Mac — folders sync across your devices through iCloud.")
                .font(.headline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 720)
            Button {
                showingSources = true
            } label: {
                Label("Add Folder", systemImage: "folder.badge.plus")
                    .font(.headline)
                    .padding(.horizontal, 26)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 8)
            Text(TheaterConfiguration.tmdbAttribution)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(60)
    }
}

// MARK: - Continue Watching card

/// A Continue Watching card plays from where the title was left, as on iPhone
/// and Mac. Press and hold for its details page.
struct TVContinueWatchingCard: View {
    let entry: TheaterEntry
    let library: TheaterLibrary
    @Binding var navigationPath: NavigationPath

    /// What pressing the card plays; nil when there is nothing to continue.
    static func session(for entry: TheaterEntry, in library: TheaterLibrary) -> TheaterPlaySession? {
        // A newer position may have come from another device.
        library.watchStore.refreshFromCloud()
        return library.continuation(for: entry).map {
            TheaterPlaySession(queue: $0.queue, startIndex: $0.startIndex, startAt: $0.startAt)
        }
    }

    var body: some View {
        Button {
            if let session = Self.session(for: entry, in: library) {
                navigationPath.append(session)
            } else {
                navigationPath.append(entry)
            }
        } label: {
            TVTheaterCard(entry: entry, watchStore: library.watchStore, showsEpisode: true)
        }
        .buttonStyle(.tvRoundedCard)
        .contextMenu {
            Button {
                navigationPath.append(entry)
            } label: {
                Label("Details", systemImage: "info.circle")
            }
        }
    }
}

// MARK: - Poster card

/// A focusable Theater poster card for a shelf. Shows a resume-progress bar for
/// in-progress entries. Focus scaling/lift is provided by `.tvRoundedCard`.
struct TVTheaterCard: View {
    let entry: TheaterEntry
    let watchStore: TheaterWatchStore
    /// Downloaded shelf only: draw the queue state (bar + line) under the
    /// title so an in-progress title is legible from the couch.
    var showsDownloadState = false
    /// Continue Watching only: name the episode it will play.
    var showsEpisode = false

    @ObservedObject private var offline = TheaterOfflineMedia.manager
    @Environment(\.isFocused) private var isFocused

    private let cardWidth: CGFloat = 260

    /// The episode a show continues from.
    private var continueItem: TheaterPlayItem? {
        guard entry.kind == .show else { return nil }
        let queue = theaterEpisodeQueue(for: entry)
        let point = TheaterPlayItem.continuePoint(in: queue) { watchStore.record(for: $0.watchIDs) }
        return point.map { queue[$0.index] }
    }

    /// Progress bar: the movie, or the episode the show continues from.
    private var resumeFraction: Double? {
        let item = entry.kind == .movie ? TheaterPlayItem.movie(from: entry) : continueItem
        guard let item, watchStore.resumePosition(for: item.watchIDs) != nil,
              let record = watchStore.record(for: item.watchIDs),
              record.progressFraction > 0 else { return nil }
        return record.progressFraction
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottom) {
                TVTheaterPoster(path: entry.posterPath, size: .w342,
                                fallbackEntry: entry)
                    .frame(width: cardWidth)

                if let fraction = resumeFraction {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.black.opacity(0.5))
                            Rectangle().fill(Color.accentColor)
                                .frame(width: geo.size.width * fraction)
                        }
                    }
                    .frame(height: 6)
                }
            }
            .frame(width: cardWidth)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(isFocused ? 2 : 1)
                if showsDownloadState {
                    let summary = TheaterOfflineMedia.summary(for: entry)
                    if summary.isPending {
                        OfflineDownloadProgress(summary: summary, width: cardWidth)
                            .padding(.top, 2)
                    } else {
                        Text("Downloaded")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if showsEpisode, let code = continueItem?.episodeCode {
                    Text(verbatim: code)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let year = entry.year {
                    Text(String(year))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: cardWidth, alignment: .leading)
        }
    }
}

// MARK: - Play session navigation value

/// Navigation payload for presenting the player from home or detail.
/// `startAt` is the explicit start position (seconds) for the starting item —
/// nil ⇒ play from the beginning. The player never implicitly resumes; the
/// presenting view decides via the Resume-or-Start-Over prompt, so "Start
/// Over" can't flash the resume frame/timestamp (spoiler-safe).
struct TheaterPlaySession: Hashable {
    let queue: [TheaterPlayItem]
    let startIndex: Int
    let startAt: TimeInterval?

    init(queue: [TheaterPlayItem], startIndex: Int, startAt: TimeInterval? = nil) {
        self.queue = queue
        self.startIndex = startIndex
        self.startAt = startAt
    }
}
