//
//  TVTheaterDetailView.swift
//  EnterSpaceTV
//
//  tvOS Theater detail screen. Backdrop + poster + overview + metadata, then:
//    * for a movie — a focusable Play / Resume button,
//    * for a show  — a season picker + focusable episode list, each row
//      playable and seeding the show's full binge queue so playback
//      auto-advances from the chosen episode onward.
//
//  Reuses the shared `TheaterLibrary` detail-loading (`movieDetails` /
//  `tvDetails` / `season`) and `TheaterWatchStore` resume positions — the same
//  APIs the macOS `TheaterDetailView` drives — but is a fresh tvOS-native,
//  focus-engine UI. The player is pushed onto the same NavigationStack.
//

import SwiftUI

struct TVTheaterDetailView: View {
    /// Standard tvOS content margin from the true screen edge (the scroll
    /// canvas ignores the horizontal safe area so the backdrop can bleed).
    private static let margin: CGFloat = 90
    /// Full-bleed backdrop header height.
    private static let headerHeight: CGFloat = 620

    let entry: TheaterEntry
    /// The home stack's navigation path — play sessions are pushed
    /// programmatically so we can ask Resume-or-Start-Over BEFORE playback.
    @Binding var navigationPath: NavigationPath

    @Environment(\.dismiss) private var dismiss

    /// First focus lands on the primary Play/Continue button when the detail
    /// opens (the header itself is not focusable, so without this the focus
    /// engine could land anywhere — or nowhere obvious — below the fold).
    private enum FocusTarget: Hashable { case play }
    @FocusState private var focus: FocusTarget?

    @StateObject private var library = TheaterLibrary.shared
    @State private var movie: TMDBMovieDetails?
    @State private var tv: TMDBTVDetails?
    @State private var seasons: [Int: TMDBSeason] = [:]
    @State private var selectedSeason: Int?
    @State private var showingFixMatch = false
    /// The file whose "Episodes in This File" sheet is open.
    @State private var episodesFile: TheaterEpisodeFile?

    /// The resolved id may change after a Fix Match — track the entry locally
    /// (same pattern as the iOS/macOS `TheaterDetailView.currentEntry`).
    @State private var currentEntry: TheaterEntry

    /// Pending play held while the Resume-or-Start-Over dialog is up.
    private struct PendingPlay {
        var queue: [TheaterPlayItem]
        var startIndex: Int
        var resumeAt: TimeInterval
    }
    @State private var pendingPlay: PendingPlay?
    @State private var showingResumePrompt = false

    init(entry: TheaterEntry, navigationPath: Binding<NavigationPath>) {
        self.entry = entry
        _navigationPath = navigationPath
        _currentEntry = State(initialValue: entry)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                header
                // Primary action directly under the header — above the fold,
                // first in D-pad order: Play/Continue, then the
                // info/episodes/Fix Match below. (No download UI on TV —
                // initiating downloads is a phone/Mac affordance; offline
                // PLAYBACK of already-stored files still works in the player.)
                if currentEntry.kind == .movie {
                    moviePlaySection
                } else {
                    showPlayRow
                }
                infoSection
                if currentEntry.kind != .movie {
                    showSection
                }
                fixMatchRow
                Text(TheaterConfiguration.tmdbAttribution)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Self.margin)
                    .padding(.bottom, 40)
            }
        }
        // The backdrop spans the FULL screen — under the top safe area and
        // edge-to-edge horizontally; content rows pad themselves to `margin`.
        .ignoresSafeArea(.container, edges: [.top, .horizontal])
        .background(Color.black.ignoresSafeArea())
        // Menu = back, deterministically: pop this detail off the stack it
        // was pushed onto (home or search). Without an explicit handler the
        // press could get swallowed by the surrounding TabView instead of
        // popping the NavigationStack.
        .onExitCommand {
            if navigationPath.isEmpty {
                dismiss()
            } else {
                navigationPath.removeLast()
            }
        }
        .defaultFocus($focus, .play)
        // Resume-or-Start-Over: asked BEFORE playback whenever the chosen item
        // has meaningful saved progress, so restarting for a group never
        // flashes the old timestamp/frame (spoiler-safe). On tvOS this renders
        // as a native full-screen two-button dialog (Menu button cancels).
        .confirmationDialog(
            "You've watched part of this.",
            isPresented: $showingResumePrompt,
            titleVisibility: .visible
        ) {
            if let pending = pendingPlay {
                Button("Resume from \(TheaterWatchStore.timeLabel(for: pending.resumeAt))") {
                    startPlayback(queue: pending.queue, startIndex: pending.startIndex,
                                  startAt: pending.resumeAt)
                }
                Button("Start Over") {
                    startPlayback(queue: pending.queue, startIndex: pending.startIndex,
                                  startAt: nil)
                }
            }
        }
        // Keyed on the resolved id so a Fix Match re-runs the load against
        // the corrected title.
        .task(id: currentEntry.tmdbID) { await loadDetails() }
        // A disc split (or other background update) finishing while the
        // page is open: show the library's current copy of this entry.
        .onReceive(library.$shelves) { _ in
            if let latest = library.entry(id: currentEntry.id), latest.episodeFiles != currentEntry.episodeFiles {
                currentEntry.episodeFiles = latest.episodeFiles
            }
        }
        .fullScreenCover(isPresented: $showingFixMatch) {
            TVTheaterFixMatchView(entry: currentEntry) { tmdbID, kind in
                await applyOverride(tmdbID: tmdbID, kind: kind)
            }
        }
        .sheet(item: $episodesFile) { file in
            fileEpisodesSheet(file)
        }
    }

    // MARK: - Fix Match

    /// Focusable "Fix Match…" affordance — the tvOS counterpart of the
    /// iOS/macOS toolbar button. Lives in its own row below the content so
    /// the D-pad reaches it after the play/episode sections.
    private var fixMatchRow: some View {
        HStack {
            Button {
                showingFixMatch = true
            } label: {
                Label("Fix Match…", systemImage: "wand.and.stars")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.bordered)
            Text("Wrong movie or show? Search TMDB and pin the correct title.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, Self.margin)
        .focusSection()
    }

    /// Pin the user's correction (persists + roams via the theater remote
    /// cache publish inside `TheaterLibrary.applyOverride`) and reload this
    /// detail against the corrected id.
    private func applyOverride(tmdbID: Int, kind: TheaterMediaKind) async {
        // ADOPT the corrected entry the library returns — merely setting tmdbID
        // left currentEntry's posterPath / backdropPath stale, so the header art
        // kept showing the OLD title's artwork until the detail was reopened.
        // (Looking it up in the shelves missed whenever the new match is a
        // film the library already holds: shelves show one card per movie.)
        if let fixed = await library.applyOverride(for: currentEntry, tmdbID: tmdbID, kind: kind) {
            currentEntry = fixed
        } else {
            currentEntry.tmdbID = tmdbID
        }
        movie = nil; tv = nil; seasons = [:]; selectedSeason = nil
        showingFixMatch = false
    }

    // MARK: - Header

    /// Full-bleed backdrop header: the art FILLS the entire screen width
    /// (backdrop mode — no aspect-fit letterboxing that used to leave the art
    /// narrower than the page), under a full-height scrim whose stops match
    /// the approved macOS `TheaterDetailView` header (bottom black → top
    /// clear, covering the art's whole extent, so nothing pokes past a hard
    /// gradient edge). The bottom stop is pure black, blending seamlessly
    /// into the page background.
    private var header: some View {
        ZStack(alignment: .bottomLeading) {
            TVTheaterPoster(
                path: displayBackdropPath ?? displayPosterPath,
                size: .original,
                aspectRatio: nil,
                fallbackEntry: currentEntry)
                .frame(maxWidth: .infinity)
                .frame(height: Self.headerHeight)

            LinearGradient(
                stops: [
                    .init(color: .black, location: 0.0),
                    .init(color: .black.opacity(0.55), location: 0.35),
                    .init(color: .clear, location: 1.0),
                ],
                startPoint: .bottom, endPoint: .top)

            HStack(alignment: .bottom, spacing: 28) {
                TVTheaterPoster(path: displayPosterPath, size: .w342,
                                fallbackEntry: currentEntry)
                    .frame(width: 220)
                    .shadow(radius: 12)
                VStack(alignment: .leading, spacing: 10) {
                    Text(displayTitle)
                        .font(.largeTitle.weight(.bold))
                        .foregroundStyle(.white)
                    HStack(spacing: 16) {
                        if let yearText { Text(yearText) }
                        Text(currentEntry.kind == .movie ? "Movie" : "TV Show")
                        if let runtimeText { Label(runtimeText, systemImage: "clock") }
                    }
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.85))
                }
                Spacer()
            }
            .padding(.horizontal, Self.margin)
            .padding(.bottom, 48)
        }
        .frame(height: Self.headerHeight)
        .clipped()
    }

    // MARK: - Info

    @ViewBuilder
    private var infoSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !genreChips.isEmpty {
                HStack(spacing: 10) {
                    ForEach(genreChips, id: \.self) { genre in
                        Text(genre)
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 14).padding(.vertical, 6)
                            .background(.quaternary, in: Capsule())
                    }
                }
            }
            if let overview, !overview.isEmpty {
                Text(overview)
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(maxWidth: 1200, alignment: .leading)
            }
            if movie == nil && tv == nil {
                fileInfoSection
            }
        }
        .padding(.horizontal, Self.margin)
    }

    // MARK: - File-first detail (no TMDB)

    /// What the files themselves tell us — shown whenever no TMDB detail is
    /// available (no key, unresolved, or TMDB unreachable) so the detail is
    /// never an empty shell. Play/Resume and the episode list (from scanned
    /// files) render regardless.
    @ViewBuilder
    private var fileInfoSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if let text = currentEntry.fileResolutionText {
                    Label(text, systemImage: "rectangle.expand.vertical")
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .background(.quaternary, in: Capsule())
                }
                if let sizeText = fileSizeText {
                    Label(sizeText, systemImage: "internaldrive")
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .background(.quaternary, in: Capsule())
                }
                if currentEntry.kind == .show, !currentEntry.episodeFiles.isEmpty {
                    // Plural forms live in the string catalog ("%lld episodes").
                    Label("\(currentEntry.episodeFiles.count) episodes",
                          systemImage: "play.rectangle.on.rectangle")
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .background(.quaternary, in: Capsule())
                }
            }
            if currentEntry.kind == .movie, let name = currentEntry.movieFileName {
                Label(name, systemImage: "doc")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Text(TheaterConfiguration.tmdbAPIKey == nil
                 ? "Add a TMDB key for artwork, cast & episode details — playback works without it."
                 : "Details unavailable right now — playback still works, and this title will update when TMDB is reachable.")
                .font(.callout)
                .foregroundStyle(.tertiary)
        }
    }

    /// Movie file size (or the show's summed episode sizes) when known.
    private var fileSizeText: String? {
        let bytes: Int64
        switch currentEntry.kind {
        case .movie:
            guard let size = currentEntry.fileSize, size > 0 else { return nil }
            bytes = size
        case .show:
            let total = TheaterOfflineMedia.uniqueFiles(currentEntry.episodeFiles).compactMap(\.fileSize).reduce(0, +)
            guard total > 0 else { return nil }
            bytes = total
        }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    // MARK: - Movie play

    @ViewBuilder
    private var moviePlaySection: some View {
        if let item = moviePlayItem {
            HStack(spacing: 24) {
                Button {
                    requestPlay(queue: [item], startIndex: 0)
                } label: {
                    Label(playButtonTitle(for: item), systemImage: "play.fill")
                        .font(.title3.weight(.semibold))
                        .padding(.horizontal, 40).padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .focused($focus, equals: .play)
            }
            .padding(.horizontal, Self.margin)
            .focusSection()
        } else {
            // No playable file resolved for this entry — say so instead of
            // silently omitting the Play button (which read as "can't play").
            Label("This movie's file wasn't found in your library.",
                  systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.orange)
                .padding(.horizontal, Self.margin)
        }
    }

    /// "Resume" when the movie has meaningful saved progress (the press then
    /// opens the Resume-or-Start-Over prompt), plain "Play" otherwise.
    private func playButtonTitle(for item: TheaterPlayItem) -> String {
        library.watchStore.promptResumePosition(for: item.watchIDs) != nil ? "Resume" : "Play"
    }

    /// The movie's single play item (titled with the resolved display title),
    /// or nil if the entry has no file.
    private var moviePlayItem: TheaterPlayItem? {
        guard var item = TheaterPlayItem.movie(from: currentEntry) else { return nil }
        item.title = displayTitle
        return item
    }

    // MARK: - Show (seasons + episodes)

    /// Primary play action for a show, right under the header: Continue
    /// (resume/next episode) when the show is in progress — explicit resume
    /// intent, so it SKIPS the Resume-or-Start-Over prompt — or Play (first
    /// episode) for an unwatched show. Always present when any episode file
    /// exists, so the detail is never a dead end.
    @ViewBuilder
    private var showPlayRow: some View {
        let queue = theaterEpisodeQueue(for: currentEntry)
        if !queue.isEmpty {
            HStack(spacing: 24) {
                if let (queue, index) = showResumeTarget() {
                    Button {
                        startPlayback(queue: queue, startIndex: index,
                                      startAt: library.watchStore.resumePosition(for: queue[index].watchIDs))
                    } label: {
                        Label(nextEpisodeLabel(queue: queue, index: index),
                              systemImage: "play.fill")
                            .font(.title3.weight(.semibold))
                            .padding(.horizontal, 40).padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .focused($focus, equals: .play)
                } else {
                    Button {
                        requestPlay(queue: queue, startIndex: 0)
                    } label: {
                        Label(queue[0].episodeCode.map { "Play · \($0)" } ?? "Play",
                              systemImage: "play.fill")
                            .font(.title3.weight(.semibold))
                            .padding(.horizontal, 40).padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .focused($focus, equals: .play)
                }
            }
            .padding(.horizontal, Self.margin)
            .focusSection()
        }
    }

    @ViewBuilder
    private var showSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            if !seasonNumbers.isEmpty {
                Text("Episodes")
                    .font(.title2.weight(.bold))
                    .padding(.horizontal, Self.margin)

                // Season picker
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(seasonNumbers, id: \.self) { number in
                            seasonButton(number)
                        }
                    }
                    .padding(.horizontal, Self.margin)
                }
                .focusSection()

                episodeList
            }
        }
    }

    @ViewBuilder
    private func seasonButton(_ number: Int) -> some View {
        let isSelected = (selectedSeason ?? seasonNumbers.first) == number
        // Selection is marked with a checkmark, NOT a tint: tinting the
        // `.bordered` style accent rendered the label accent-on-accent (the
        // selected season read as an empty blue pill), and the prominent
        // style looks identical to `.bordered` when unfocused on tvOS.
        Button {
            selectedSeason = number
            Task { await loadSeason(number) }
        } label: {
            HStack(spacing: 8) {
                if isSelected {
                    Image(systemName: "checkmark")
                }
                Text(seasons[number]?.name ?? "Season \(number)")
            }
            .font(.headline)
            .padding(.horizontal, 22).padding(.vertical, 10)
        }
        .buttonStyle(.bordered)
    }

    @ViewBuilder
    private var episodeList: some View {
        let number = selectedSeason ?? seasonNumbers.first
        if let number {
            LazyVStack(spacing: 14) {
                if let episodes = seasons[number]?.episodes, !episodes.isEmpty {
                    ForEach(episodes, id: \.id) { episode in
                        episodeRow(season: number, episode: episode)
                    }
                    // Discs (or long files) not matched to episodes yet.
                    ForEach(unplacedFiles(season: number, listed: episodes), id: \.id) { file in
                        scannedEpisodeRow(file)
                    }
                } else {
                    // Fall back to the scanned files for this season when TMDB
                    // has no episode payload yet.
                    ForEach(scannedFiles(season: number), id: \.id) { file in
                        scannedEpisodeRow(file)
                    }
                }
            }
            .padding(.horizontal, Self.margin)
            .focusSection()
        }
    }

    @ViewBuilder
    private func episodeRow(season: Int, episode: TMDBEpisode) -> some View {
        let file = episodeFile(season: season, episode: episode.episodeNumber)
        let rowContent = HStack(spacing: 20) {
            TVTheaterPoster(path: episode.stillPath, size: .w342,
                            aspectRatio: 16.0 / 9.0,
                            placeholderSystemImage: "play.tv")
                .frame(width: 240)
            VStack(alignment: .leading, spacing: 6) {
                Text("\(episode.episodeNumber.map { "\($0). " } ?? "")\(episode.name ?? "Episode")")
                    .font(.headline)
                if let overview = episode.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                if file == nil {
                    Text("Not in your library")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)

        if let file {
            Button {
                playEpisode(file)
            } label: { rowContent }
            .buttonStyle(.tvRoundedCard)
            .contextMenu { episodesInFileMenu(file) }
        } else {
            rowContent.opacity(0.5)
        }
    }

    @ViewBuilder
    private func scannedEpisodeRow(_ file: TheaterEpisodeFile) -> some View {
        let rowContent = HStack(spacing: 20) {
            Image(systemName: "play.tv")
                .font(.system(size: 34))
                .frame(width: 90, height: 60)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 6) {
                Text(episodeTitle(file))
                    .font(.headline)
                if let status = library.discStatus(for: file, inShow: currentEntry.id) {
                    Text(status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
            Spacer()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)

        Button {
            playEpisode(file)
        } label: { rowContent }
        .buttonStyle(.tvRoundedCard)
        .contextMenu { episodesInFileMenu(file) }
    }

    // MARK: - Episodes inside one file

    /// A season's files that no TMDB episode row shows: a disc not split
    /// yet, or a file whose number isn't one of the season's episodes.
    private func unplacedFiles(season: Int, listed: [TMDBEpisode]) -> [TheaterEpisodeFile] {
        let numbers = Set(listed.compactMap(\.episodeNumber))
        return scannedFiles(season: season).filter { file in
            guard let episode = file.episode else { return true }
            return !numbers.contains(episode)
        }
    }

    /// Long-press menu item: say which episodes a disc or long file holds.
    @ViewBuilder
    private func episodesInFileMenu(_ file: TheaterEpisodeFile) -> some View {
        if library.splittableFile(for: file, inShow: currentEntry.id) != nil {
            Button {
                episodesFile = file
            } label: {
                Label("Episodes in This File…", systemImage: "list.number")
            }
        }
    }

    private func fileEpisodesSheet(_ file: TheaterEpisodeFile) -> some View {
        let season = file.season ?? 1
        let sameFile = currentEntry.episodeFiles.filter {
            $0.remote == file.remote && $0.fullPath == file.fullPath
        }
        return TheaterFileEpisodesSheet(
            fileName: file.fileName, season: season,
            available: (seasons[season]?.episodes ?? []).compactMap(\.episodeNumber).sorted(),
            current: sameFile.compactMap(\.episode).sorted(),
            note: sameFile.contains(where: \.isUnsplitDisc)
                ? library.layoutNote(for: file, inShow: currentEntry.id) : nil
        ) { episodes in
            Task {
                if let updated = await library.setEpisodes(episodes, for: file, inShow: currentEntry.id) {
                    currentEntry = updated
                }
            }
        }
    }

    // MARK: - Playback wiring

    /// Play a chosen episode, seeding the show's full episode queue starting
    /// at that file so playback auto-advances onward. Goes through the
    /// Resume-or-Start-Over gate.
    private func playEpisode(_ file: TheaterEpisodeFile) {
        let queue = theaterEpisodeQueue(for: currentEntry)
        let target = TheaterPlayItem.episode(file, showTitle: displayTitle, tmdbID: currentEntry.tmdbID)
        let startIndex = queue.firstIndex { $0.id == target.id } ?? 0
        requestPlay(queue: queue.isEmpty ? [target] : queue, startIndex: startIndex)
    }

    /// Gate every normal Play action behind the Resume-or-Start-Over prompt
    /// when the target item has meaningful saved progress (> ~1 min in, not
    /// near the end). Otherwise play immediately — tiny progress still
    /// silently resumes (matches the old behavior for barely-started items).
    private func requestPlay(queue: [TheaterPlayItem], startIndex: Int) {
        let item = queue[startIndex]
        library.watchStore.refreshFromCloud()
        if let resumeAt = library.watchStore.promptResumePosition(for: item.watchIDs) {
            pendingPlay = PendingPlay(queue: queue, startIndex: startIndex, resumeAt: resumeAt)
            showingResumePrompt = true
        } else {
            startPlayback(queue: queue, startIndex: startIndex,
                          startAt: library.watchStore.resumePosition(for: item.watchIDs))
        }
    }

    /// Push the player onto the home stack with an EXPLICIT start position.
    private func startPlayback(queue: [TheaterPlayItem], startIndex: Int, startAt: TimeInterval?) {
        navigationPath.append(TheaterPlaySession(queue: queue, startIndex: startIndex,
                                                 startAt: startAt))
    }

    /// Resume target for a show: full episode queue + best resume index.
    private func showResumeTarget() -> (queue: [TheaterPlayItem], index: Int)? {
        let queue = theaterEpisodeQueue(for: currentEntry)
        guard !queue.isEmpty else { return nil }
        // Only surface a Resume/Next button when something is in progress or
        // partially watched (otherwise the episode list is the entry point).
        let hasProgress = queue.contains { item in
            if let record = library.watchStore.record(for: item.watchIDs) {
                return record.finished || record.progressFraction > 0
            }
            return false
        }
        guard hasProgress else { return nil }
        let index = library.resumeIndex(in: queue) ?? 0
        return (queue, index)
    }

    private func nextEpisodeLabel(queue: [TheaterPlayItem], index: Int) -> String {
        guard queue.indices.contains(index) else { return "Play" }
        let item = queue[index]
        if let code = item.episodeCode { return "Continue · \(code)" }
        return "Continue"
    }

    // MARK: - Detail loading

    /// The season the show page opens on: the one being watched, else the first.
    private var openingSeason: Int? {
        let watching = library.continuation(for: currentEntry).flatMap { $0.queue[$0.startIndex].season }
        if let watching, seasonNumbers.contains(watching) { return watching }
        return seasonNumbers.first
    }

    private func loadDetails() async {
        // Without TMDB the seasons come from the files, so this works there too.
        if currentEntry.kind == .show { selectedSeason = openingSeason }
        guard let tmdbID = currentEntry.tmdbID else { return }
        if currentEntry.kind == .movie {
            movie = try? await library.movieDetails(id: tmdbID)
        } else {
            tv = try? await library.tvDetails(id: tmdbID)
            if let season = openingSeason {
                selectedSeason = season
                await loadSeason(season)
            }
        }
    }

    private func loadSeason(_ number: Int) async {
        guard seasons[number] == nil, let tmdbID = currentEntry.tmdbID else { return }
        if let season = try? await library.season(showID: tmdbID, seasonNumber: number) {
            seasons[number] = season
        }
    }

    // MARK: - Derived metadata

    private var displayTitle: String {
        movie?.title ?? tv?.name ?? currentEntry.title
    }

    /// Header artwork prefers the freshly loaded detail payload (keyed on the
    /// resolved tmdbID) over the shelf entry's cached paths, so a Fix Match
    /// swaps the poster/backdrop the moment the corrected detail lands — for
    /// shows too, whose shelf entries can't carry a pinned override (no
    /// remote/path). `TVTheaterPoster` keys its load on the path, so a
    /// changed path refetches immediately.
    private var displayPosterPath: String? {
        movie?.posterPath ?? tv?.posterPath ?? currentEntry.posterPath
    }

    private var displayBackdropPath: String? {
        movie?.backdropPath ?? tv?.backdropPath ?? currentEntry.backdropPath
    }

    private var yearText: String? {
        (movie?.year ?? tv?.year ?? currentEntry.year).map(String.init)
    }

    private var overview: String? {
        movie?.overview ?? tv?.overview
    }

    private var runtimeText: String? {
        guard let runtime = movie?.runtime, runtime > 0 else {
            // File-probed duration stands in when TMDB has no runtime.
            return currentEntry.fileDurationText
        }
        return "\(runtime) min"
    }

    private var genreChips: [String] {
        let genres = movie?.genres ?? tv?.genres ?? []
        return genres.map(\.name)
    }

    /// Season numbers present for this show: 1…count, plus season 0 (specials)
    /// last when the library has any specials files.
    private var seasonNumbers: [Int] {
        guard currentEntry.kind == .show else { return [] }
        var numbers: [Int] = []
        if let count = tv?.numberOfSeasons, count > 0 {
            numbers = Array(1...count)
        } else {
            // Derive from scanned files when TMDB metadata isn't loaded yet.
            let scanned = Set(currentEntry.episodeFiles.compactMap { $0.season }.filter { $0 > 0 })
            numbers = scanned.sorted()
        }
        if currentEntry.episodeFiles.contains(where: { $0.season == 0 }) {
            numbers.append(0)
        }
        return numbers
    }

    private func scannedFiles(season: Int) -> [TheaterEpisodeFile] {
        currentEntry.episodeFiles
            .filter { $0.season == season }
            .sorted { ($0.episode ?? .max) < ($1.episode ?? .max) }
    }

    private func episodeFile(season: Int?, episode: Int?) -> TheaterEpisodeFile? {
        currentEntry.episodeFiles.first { $0.season == season && $0.episode == episode }
    }

    private func episodeTitle(_ file: TheaterEpisodeFile) -> String {
        if let s = file.season, let e = file.episode {
            return String(format: "S%02dE%02d", s, e)
        }
        if let disc = file.disc, disc > 0 { return "Disc \(disc) · \(file.fileName)" }
        return file.fileName
    }
}

// MARK: - Fix Match (tvOS)

/// Full-screen TMDB search for correcting a wrong match — the tvOS
/// counterpart of the iOS/macOS `TheaterFixMatchSheet`. Pre-fills the parsed
/// title, searches movies or TV shows to match the entry's kind, renders
/// results as focusable poster rows, and pins the picked title through
/// `applyOverride` (the override persists and roams via the existing theater
/// remote-cache publish). When no TMDB key is saved yet it reuses the same
/// key-entry affordance the Manage Folders sheet hosts (save → iCloud
/// Keychain + KVS publish) and searches immediately after.
struct TVTheaterFixMatchView: View {
    let entry: TheaterEntry
    /// Called with the chosen TMDB id and kind.
    var onPick: (_ tmdbID: Int, _ kind: TheaterMediaKind) async -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var query: String
    @State private var movieResults: [TMDBMovieSummary] = []
    @State private var tvResults: [TMDBTVSummary] = []
    @State private var isSearching = false
    @State private var hasSearched = false
    @State private var hasTMDBKey = TheaterConfiguration.tmdbAPIKey != nil
    @State private var tmdbKeyDraft = ""

    init(entry: TheaterEntry, onPick: @escaping (Int, TheaterMediaKind) async -> Void) {
        self.entry = entry
        self.onPick = onPick
        _query = State(initialValue: entry.title)
    }

    private var isMovie: Bool { entry.kind == .movie }
    /// The shared client — same instance the library resolves with, so the
    /// pinned pick uses identical key/transport behavior.
    private var tmdbClient: TMDBClient { TheaterLibrary.shared.tmdbClient }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Fix Match")
                        .font(.largeTitle.weight(.bold))
                    Text("Pick the correct \(isMovie ? "movie" : "TV show") for “\(entry.title)”.")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }

                if hasTMDBKey {
                    searchSection
                } else {
                    keyEntrySection
                }

                HStack {
                    Button("Cancel") { dismiss() }
                        .buttonStyle(.bordered)
                    Spacer()
                }
                .focusSection()

                Text(TheaterConfiguration.tmdbAttribution)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 40)
            }
            .padding(.horizontal, 80)
            .padding(.top, 60)
        }
        .background(Color.black.ignoresSafeArea())
        // Menu = cancel: a fullScreenCover is not interactively dismissible
        // on tvOS, so without this the Menu press dead-ends and the only way
        // out is hunting for the Cancel button.
        .onExitCommand { dismiss() }
        .task { if hasTMDBKey { await search() } }
    }

    // MARK: Search UI

    @ViewBuilder
    private var searchSection: some View {
        TextField(isMovie ? "Search movies" : "Search TV shows", text: $query)
            .textFieldStyle(.automatic)
            .onSubmit { Task { await search() } }
            .focusSection()

        if isSearching {
            HStack(spacing: 14) {
                ProgressView()
                Text("Searching…").foregroundStyle(.secondary)
            }
        } else if hasSearched && resultCount == 0 {
            VStack(alignment: .leading, spacing: 6) {
                Text("No results")
                    .font(.title3.weight(.semibold))
                Text("Try a shorter title or different spelling, then press the search field again.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 20)
        } else {
            resultsList
        }
    }

    private var resultCount: Int { isMovie ? movieResults.count : tvResults.count }

    @ViewBuilder
    private var resultsList: some View {
        LazyVStack(spacing: 14) {
            if isMovie {
                ForEach(movieResults, id: \.id) { result in
                    resultRow(title: result.title, year: result.year,
                              overview: result.overview, poster: result.posterPath) {
                        await onPick(result.id, .movie)
                        dismiss()
                    }
                }
            } else {
                ForEach(tvResults, id: \.id) { result in
                    resultRow(title: result.name, year: result.year,
                              overview: result.overview, poster: result.posterPath) {
                        await onPick(result.id, .episode)
                        dismiss()
                    }
                }
            }
        }
        .focusSection()
    }

    private func resultRow(title: String, year: Int?, overview: String?,
                           poster: String?, action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            HStack(alignment: .top, spacing: 20) {
                TVTheaterPoster(path: poster, size: .w342)
                    .frame(width: 90)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        Text(title).font(.headline)
                        if let year {
                            Text(String(year))
                                .font(.headline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let overview, !overview.isEmpty {
                        Text(overview)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.tvRoundedCard)
    }

    // MARK: No-key affordance (mirrors TVManageSourcesSheet's TMDB row)

    @ViewBuilder
    private var keyEntrySection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Add your TMDB API key to search", systemImage: "key.fill")
                .font(.title3.weight(.semibold))
            Text("Theater identifies titles with The Movie Database. Add your free key here, or add it on your iPhone or Mac — it syncs over iCloud.")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField("TMDB API key or v4 read token", text: $tmdbKeyDraft)
            Button {
                TheaterConfiguration.tmdbAPIKey = tmdbKeyDraft
                MediaSourceRoaming.publishTMDBKey()
                hasTMDBKey = TheaterConfiguration.tmdbAPIKey != nil
                tmdbKeyDraft = ""
                if hasTMDBKey {
                    // Upgrade the whole file-based library in place, not
                    // just this one Fix Match search.
                    TheaterLibrary.shared.tmdbKeyDidChange()
                    Task { await search() }
                }
            } label: {
                Label("Save TMDB Key", systemImage: "key.fill")
                    .padding(.horizontal, 24)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.bordered)
            .disabled(tmdbKeyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .focusSection()
    }

    // MARK: Search

    private func search() async {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        isSearching = true
        defer { isSearching = false; hasSearched = true }
        if isMovie {
            movieResults = (try? await tmdbClient.searchMovies(query: trimmed)) ?? []
        } else {
            tvResults = (try? await tmdbClient.searchTVShows(query: trimmed)) ?? []
        }
    }
}
