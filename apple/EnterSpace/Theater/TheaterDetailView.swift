//
//  TheaterDetailView.swift
//  Enter Space
//
//  Detail screen for a Theater entry: backdrop + poster header, title/year,
//  overview, genres, runtime, cast, and — for TV — a season/episode list
//  (episode name + still + overview, straight from the season payload). A
//  "Fix match…" button opens a TMDB search sheet that pins a user override
//  and re-resolves. TMDB attribution is shown at the bottom.
//
//  iOS/macOS only — excluded from the EnterSpaceTV target (membership
//  exception + the `#if !os(tvOS)` guard below).
//

#if !os(tvOS)

import SwiftUI

struct TheaterDetailView: View {
    let entry: TheaterEntry
    /// Hand a built play queue + start index + explicit start position up to
    /// the presenter, which opens the Theater-owned `TheaterPlayerView`
    /// (full-window on macOS, full-screen cover on iOS) with auto-advance /
    /// idle-guard. `startAt` nil ⇒ play from the beginning.
    var onPlay: (_ queue: [TheaterPlayItem], _ startIndex: Int, _ startAt: TimeInterval?) -> Void

    @EnvironmentObject private var library: TheaterLibrary
    @Environment(\.dismiss) private var dismiss

    /// Offline-downloads manager — drives the per-item rings, downloaded
    /// states, and the bulk season/show buttons.
    @ObservedObject private var offline = TheaterOfflineMedia.manager

    @State private var movie: TMDBMovieDetails?
    @State private var tv: TMDBTVDetails?
    @State private var seasons: [Int: TMDBSeason] = [:]
    @State private var expandedSeason: Int?
    @State private var isLoading = true
    @State private var showingFixMatch = false
    /// Result of "Save NFO to Folder", shown in an alert.
    @State private var nfoMessage: String?
    /// The disc file whose split sheet is open.
    @State private var splitting: [TheaterEpisodeFile]?
    @State private var isSavingNFO = false
    /// The file whose "Episodes in This File" sheet is open.
    @State private var episodesFile: TheaterEpisodeFile?

    /// Pending play held while the Resume-or-Start-Over dialog is up.
    private struct PendingPlay {
        var queue: [TheaterPlayItem]
        var startIndex: Int
        var resumeAt: TimeInterval
    }
    @State private var pendingPlay: PendingPlay?
    @State private var showingResumePrompt = false

    // Resolved id may change after a Fix-match; track it locally.
    @State private var currentEntry: TheaterEntry

    init(entry: TheaterEntry,
         onPlay: @escaping (_ queue: [TheaterPlayItem], _ startIndex: Int, _ startAt: TimeInterval?) -> Void) {
        self.entry = entry
        self.onPlay = onPlay
        _currentEntry = State(initialValue: entry)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    if currentEntry.kind == .movie, currentEntry.path != nil {
                        moviePlayButton
                    }
                    if isLoading {
                        ProgressView().frame(maxWidth: .infinity).padding(.vertical, 40)
                    } else {
                        infoSection
                        if currentEntry.kind == .show { seasonsSection }
                        castSection
                    }
                }
                .padding(.bottom, 30)
            }
            .navigationTitle(displayTitle)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingFixMatch = true
                    } label: {
                        Label("Fix match…", systemImage: "wand.and.stars")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await saveNFO() }
                    } label: {
                        Label("Save NFO to Folder", systemImage: "doc.badge.plus")
                    }
                    .disabled(isSavingNFO || isLoading || (movie == nil && tv == nil))
                }
            }
            .alert("NFO", isPresented: Binding(get: { nfoMessage != nil }, set: { if !$0 { nfoMessage = nil } })) {
                Button("OK", role: .cancel) { nfoMessage = nil }
            } message: {
                Text(verbatim: nfoMessage ?? "")
            }
            .sheet(isPresented: $showingFixMatch) {
                TheaterFixMatchSheet(entry: currentEntry) { tmdbID, kind in
                    await applyOverride(tmdbID: tmdbID, kind: kind)
                }
            }
            .sheet(item: $episodesFile) { file in
                fileEpisodesSheet(file)
            }
            .sheet(isPresented: Binding(get: { splitting != nil }, set: { if !$0 { splitting = nil } })) {
                if let group = splitting, let tv, let remote = group.first?.remote {
                    TheaterDiscSplitSheet(
                        model: TheaterDiscSplitModel(
                            files: group, tv: tv, seasons: seasons,
                            sourceRoot: library.sources.first { $0.remote == remote }?.path ?? "",
                            ops: RcloneMusicFileOps(remote: remote)),
                        onFinished: { library.scanAll() })
                }
            }
            // Resume-or-Start-Over: asked BEFORE playback whenever the chosen
            // item has meaningful saved progress, so restarting for a group
            // never flashes the old timestamp/frame (spoiler-safe).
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
                    Button("Cancel", role: .cancel) { pendingPlay = nil }
                }
            }
            .task(id: currentEntry.tmdbID) { await load() }
            // A disc split (or other background update) finishing while the
            // page is open: show the library's current copy of this entry.
            .onReceive(library.$shelves) { _ in
                if let latest = library.entry(id: currentEntry.id), latest.episodeFiles != currentEntry.episodeFiles {
                    currentEntry.episodeFiles = latest.episodeFiles
                }
            }
            // Aggregate download pill + storage-guard refusal alert.
            .theaterOfflineDownloadsStatus()
        }
        // Desktop sheet floor ONLY — on iPhone this forced the detail
        // layout wider than the screen (clipped at both edges).
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 480)
        #endif
    }

    private var displayTitle: String { movie?.title ?? tv?.name ?? currentEntry.title }

    // MARK: - Play (movie)

    private var moviePlayButton: some View {
        HStack(spacing: 12) {
            Button {
                playMovie()
            } label: {
                Label("Play", systemImage: "play.fill")
                    .font(.headline)
                    .frame(maxWidth: 220)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            movieDownloadControl
        }
        .padding(.horizontal, 20)
    }

    /// The movie's offline control beside Play: Download → live progress ring
    /// (tap = cancel) → Downloaded (menu offers Remove Download).
    @ViewBuilder
    private var movieDownloadControl: some View {
        if let id = TheaterOfflineMedia.movieDownloadID(for: currentEntry) {
            Group {
                if let fraction = offline.itemFractions[id] {
                    Button {
                        offline.cancel(id: id)
                    } label: {
                        HStack(spacing: 8) {
                            TheaterOfflineProgressRing(fraction: fraction, size: 15, lineWidth: 2)
                            Text("Downloading…")
                        }
                        .padding(.vertical, 4)
                    }
                    .help("Downloading… Tap to cancel.")
                } else if offline.storedIDs.contains(id) {
                    Menu {
                        Button(role: .destructive) {
                            TheaterOfflineMedia.removeDownload(entry: currentEntry)
                        } label: {
                            Label("Remove Download", systemImage: "trash")
                        }
                    } label: {
                        Label("Downloaded", systemImage: "arrow.down.circle.fill")
                            .padding(.vertical, 4)
                    }
                    .menuIndicator(.hidden)
                    .help("Downloaded for offline playback — open for options")
                } else {
                    Button {
                        TheaterOfflineMedia.download(entry: currentEntry)
                    } label: {
                        Label("Download", systemImage: "arrow.down.circle")
                            .padding(.vertical, 4)
                    }
                    .help("Keep an encrypted offline copy on this device")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
    }

    private func playMovie() {
        guard var item = TheaterPlayItem.movie(from: currentEntry) else { return }
        item.title = displayTitle
        requestPlay(queue: [item], startIndex: 0)
    }

    /// Play a specific episode file in the Theater player, seeding the show's
    /// full episode queue starting at this episode so it auto-advances onward.
    private func playEpisode(_ file: TheaterEpisodeFile) {
        let queue = theaterEpisodeQueue(for: currentEntry)
        let target = TheaterPlayItem.episode(file, showTitle: displayTitle, tmdbID: currentEntry.tmdbID)
        let startIndex = queue.firstIndex { $0.id == target.id } ?? 0
        requestPlay(queue: queue.isEmpty ? [target] : queue, startIndex: startIndex)
    }

    /// Gate every Play action behind the Resume-or-Start-Over prompt when the
    /// target item has meaningful saved progress (> ~1 min in, not near the
    /// end). Otherwise play immediately — tiny progress still silently resumes
    /// (matches the old behavior for "barely started" items).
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

    private func startPlayback(queue: [TheaterPlayItem], startIndex: Int, startAt: TimeInterval?) {
        dismiss()
        onPlay(queue, startIndex, startAt)
    }

    /// The scanned file for a given season/episode number, if we have one.
    private func episodeFile(season: Int?, episode: Int?) -> TheaterEpisodeFile? {
        currentEntry.episodeFiles.first {
            $0.season == season && $0.episode == episode
        }
    }

    // MARK: - Header

    private var header: some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let backdropPath {
                    TheaterArtworkView(path: backdropPath, size: .w780)
                } else {
                    // No TMDB art (unresolved entry) — frame grab / monogram.
                    TheaterEntryArtworkView(entry: currentEntry, preferBackdrop: true,
                                            size: .w780)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 220)
            .clipped()
            // Smooth full-height scrim (bottom dark → top clear) so the
            // poster/title sit on an even gradient — no bright seam/band.
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.9), location: 0.0),
                    .init(color: .black.opacity(0.55), location: 0.35),
                    .init(color: .clear, location: 1.0),
                ],
                startPoint: .bottom, endPoint: .top)
            HStack(alignment: .bottom, spacing: 14) {
                Group {
                    if let posterPath {
                        TheaterArtworkView(path: posterPath, size: .w342)
                    } else {
                        TheaterEntryArtworkView(entry: currentEntry, size: .w342)
                    }
                }
                .frame(width: 92, height: 138)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(radius: 6)
                VStack(alignment: .leading, spacing: 4) {
                    Text(displayTitle)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                    if let yearText { Text(yearText).foregroundStyle(.white.opacity(0.85)) }
                }
                Spacer()
            }
            .padding(16)
        }
        .frame(height: 220)
    }

    // MARK: - Info

    @ViewBuilder
    private var infoSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let tagline, !tagline.isEmpty {
                Text(tagline).font(.callout.italic()).foregroundStyle(.secondary)
            }
            if !genreChips.isEmpty || runtimeText != nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(genreChips, id: \.self) { genre in
                            Text(genre)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(.quaternary, in: Capsule())
                        }
                        if let runtimeText {
                            Label(runtimeText, systemImage: "clock")
                                .font(.caption)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(.quaternary, in: Capsule())
                        }
                    }
                }
            }
            if let overview, !overview.isEmpty {
                Text(overview).font(.body)
            }
            if movie == nil && tv == nil {
                fileInfoSection
            }
        }
        .padding(.horizontal, 20)
    }

    // MARK: - File-first detail (no TMDB)

    /// What the files themselves tell us — shown whenever no TMDB detail is
    /// available (no key, unresolved, or TMDB unreachable), so the detail is
    /// never an empty shell: name, size, probed duration/resolution, and a
    /// gentle pointer at the Fix Match / key affordance.
    @ViewBuilder
    private var fileInfoSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            // (The probed duration already rides the runtime chip above via
            // the `runtimeText` fallback — no duplicate here.)
            HStack(spacing: 8) {
                if let text = currentEntry.fileResolutionText {
                    Label(text, systemImage: "rectangle.expand.vertical")
                        .font(.caption)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.quaternary, in: Capsule())
                }
                if let sizeText = fileSizeText {
                    Label(sizeText, systemImage: "internaldrive")
                        .font(.caption)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.quaternary, in: Capsule())
                }
            }
            if currentEntry.kind == .movie, let name = currentEntry.movieFileName {
                Label(name, systemImage: "doc")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if currentEntry.kind == .show, !currentEntry.episodeFiles.isEmpty {
                // Plural forms live in the string catalog ("%lld episodes in your library").
                Label("\(currentEntry.episodeFiles.count) episodes in your library",
                      systemImage: "play.rectangle.on.rectangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(TheaterConfiguration.tmdbAPIKey == nil
                 ? "Add a TMDB key for artwork, cast & episode details — playback works without it."
                 : "Details unavailable right now — playback still works, and this title will update when TMDB is reachable.")
                .font(.caption)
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

    // MARK: - Seasons / episodes

    @ViewBuilder
    private var seasonsSection: some View {
        if !seasonNumbers.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Text("Episodes").font(.title3.weight(.semibold))
                    Spacer()
                    if !splittableDiscs.isEmpty {
                        Menu {
                            ForEach(splittableDiscs, id: \.first?.id) { group in
                                Button((group.first?.fileName) ?? "") { splitting = group }
                            }
                        } label: {
                            Label("Split Into Episodes…", systemImage: "scissors")
                        }
                        .buttonStyle(.bordered)
                    }
                    // Bulk: every episode file the show has, all seasons.
                    TheaterOfflineGroupButton(
                        manager: offline,
                        files: currentEntry.episodeFiles,
                        downloadTitle: "Download All Episodes",
                        removeTitle: "Remove All Downloads")
                        .buttonStyle(.bordered)
                }
                ForEach(seasonNumbers, id: \.self) { number in
                    DisclosureGroup(
                        isExpanded: Binding(
                            get: { expandedSeason == number },
                            set: { expandedSeason = $0 ? number : nil }
                        )
                    ) {
                        seasonEpisodes(number)
                    } label: {
                        HStack(spacing: 10) {
                            Text(seasons[number]?.name ?? "Season \(number)")
                                .font(.headline)
                            Spacer()
                            // Bulk: this season's files only.
                            TheaterOfflineGroupButton(
                                manager: offline,
                                files: scannedFiles(season: number),
                                downloadTitle: "Download Season \(number)",
                                removeTitle: "Remove Season \(number) Downloads",
                                compact: true)
                                .buttonStyle(.borderless)
                        }
                    }
                    .onChange(of: expandedSeason) { _, newValue in
                        if newValue == number { Task { await loadSeason(number) } }
                    }
                }
            }
            .padding(.horizontal, 20)
        }
    }

    /// Season numbers present for this show: 1…count from TMDB when loaded,
    /// else derived from the scanned files (offline-with-downloads path), plus
    /// season 0 (specials) last when the library has any specials files.
    private var seasonNumbers: [Int] {
        guard currentEntry.kind == .show else { return [] }
        var numbers: [Int] = []
        if let count = tv?.numberOfSeasons, count > 0 {
            numbers = Array(1...count)
        } else {
            numbers = Set(currentEntry.episodeFiles.compactMap(\.season).filter { $0 > 0 }).sorted()
        }
        if currentEntry.episodeFiles.contains(where: { $0.season == 0 }), !numbers.contains(0) {
            numbers.append(0)
        }
        return numbers
    }

    /// The scanned files for one season, episode order.
    private func scannedFiles(season: Int) -> [TheaterEpisodeFile] {
        currentEntry.episodeFiles
            .filter { $0.season == season }
            .sorted { ($0.episode ?? .max) < ($1.episode ?? .max) }
    }

    @ViewBuilder
    private func seasonEpisodes(_ number: Int) -> some View {
        if let season = seasons[number], let episodes = season.episodes, !episodes.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(episodes, id: \.id) { ep in
                    episodeRow(ep, season: number)
                }
                // Discs (or long files) not matched to episodes yet.
                ForEach(unplacedFiles(season: number, listed: episodes)) { file in
                    scannedEpisodeRow(file)
                }
            }
            .padding(.top, 6)
        } else if !scannedFiles(season: number).isEmpty {
            // No TMDB season payload (offline and never cached) — fall back to
            // the scanned files so downloaded episodes stay playable.
            VStack(alignment: .leading, spacing: 12) {
                ForEach(scannedFiles(season: number)) { file in
                    scannedEpisodeRow(file)
                }
            }
            .padding(.top, 6)
        } else {
            ProgressView().controlSize(.small).padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func episodeRow(_ ep: TMDBEpisode, season: Int) -> some View {
        let file = episodeFile(season: season, episode: ep.episodeNumber)
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                TheaterArtworkView(path: ep.stillPath, size: .w342)
                    .frame(width: 120, height: 68)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                if file != nil {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.white)
                        .shadow(radius: 3)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(episodeTitle(ep))
                    .font(.subheadline.weight(.medium))
                if let overview = ep.overview, !overview.isEmpty {
                    Text(overview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
            Spacer(minLength: 0)
            if let file {
                episodesInFileMenu(file)
                Button {
                    playEpisode(file)
                } label: {
                    Label("Play", systemImage: "play.fill")
                        .labelStyle(.iconOnly)
                        .font(.body)
                }
                .buttonStyle(.borderless)
                .help("Play this episode")

                episodeDownloadControl(file)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if let file { playEpisode(file) }
        }
    }

    /// Per-episode offline control: download → ring (tap = cancel) →
    /// downloaded (menu offers Remove Download).
    private func episodeDownloadControl(_ file: TheaterEpisodeFile) -> some View {
        TheaterOfflineItemButton(
            manager: offline,
            id: TheaterOfflineMedia.downloadID(for: file),
            onDownload: { TheaterOfflineMedia.download(episode: file) },
            onRemove: { TheaterOfflineMedia.removeDownload(episode: file) }
        )
        .buttonStyle(.borderless)
        .font(.body)
    }

    /// Metadata-free episode row (offline fallback): the scanned file with
    /// Play + download controls only.
    private func scannedEpisodeRow(_ file: TheaterEpisodeFile) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "play.rectangle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 30)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(scannedEpisodeTitle(file))
                    .font(.subheadline.weight(.medium))
                if let status = library.discStatus(for: file, inShow: currentEntry.id) {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            episodesInFileMenu(file)
            Button {
                playEpisode(file)
            } label: {
                Label("Play", systemImage: "play.fill")
                    .labelStyle(.iconOnly)
                    .font(.body)
            }
            .buttonStyle(.borderless)
            .help("Play this episode")

            episodeDownloadControl(file)
        }
        .contentShape(Rectangle())
        .onTapGesture { playEpisode(file) }
    }

    private func scannedEpisodeTitle(_ file: TheaterEpisodeFile) -> String {
        if let s = file.season, let e = file.episode {
            return String(format: "S%02dE%02d", s, e)
        }
        if let disc = file.disc, disc > 0 { return "Disc \(disc) · \(file.fileName)" }
        return file.fileName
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

    /// "Episodes in This File…" for a file Theater can split: a disc, a
    /// multi-episode file, or any numbered episode file.
    @ViewBuilder
    private func episodesInFileMenu(_ file: TheaterEpisodeFile) -> some View {
        if library.splittableFile(for: file, inShow: currentEntry.id) != nil {
            Menu {
                Button {
                    Task { await loadSeason(file.season ?? 1) }
                    episodesFile = file
                } label: {
                    Label("Episodes in This File…", systemImage: "list.number")
                }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
                    .font(.body)
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .buttonStyle(.borderless)
            .help("Which episodes this file holds")
        }
    }

    /// Disc files Theater has already cut into episodes virtually, which could
    /// be made real: several episodes in one MP4-family file, each with its
    /// cut times.
    private var splittableDiscs: [[TheaterEpisodeFile]] {
        let groups = Dictionary(grouping: currentEntry.episodeFiles.filter { $0.segmentStart != nil && $0.segmentEnd != nil },
                                by: { $0.remote + "\u{1F}" + $0.fullPath })
        return groups.values
            .filter { $0.count > 1 && ["mp4", "m4v", "mov"].contains(($0[0].fullPath as NSString).pathExtension.lowercased()) }
            .map { $0.sorted { ($0.segmentStart ?? 0) < ($1.segmentStart ?? 0) } }
            .sorted { ($0.first?.fullPath ?? "") < ($1.first?.fullPath ?? "") }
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

    private func episodeTitle(_ ep: TMDBEpisode) -> String {
        let num = ep.episodeNumber.map { "\($0). " } ?? ""
        return num + (ep.name ?? "Episode")
    }

    // MARK: - Cast

    @ViewBuilder
    private var castSection: some View {
        let cast = (movie?.credits?.cast ?? tv?.credits?.cast ?? [])
            .sorted { ($0.order ?? .max) < ($1.order ?? .max) }
            .prefix(12)
        if !cast.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Cast").font(.title3.weight(.semibold)).padding(.horizontal, 20)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(Array(cast), id: \.id) { member in
                            VStack(spacing: 6) {
                                TheaterArtworkView(path: member.profilePath, size: .w342)
                                    .frame(width: 72, height: 72)
                                    .clipShape(Circle())
                                Text(member.name)
                                    .font(.caption2.weight(.medium))
                                    .lineLimit(1)
                                if let character = member.character {
                                    Text(character)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(width: 84)
                        }
                    }
                    .padding(.horizontal, 20)
                }
            }
        }
    }

    // MARK: - Derived fields

    private var backdropPath: String? { movie?.backdropPath ?? tv?.backdropPath ?? currentEntry.backdropPath }
    private var posterPath: String? { movie?.posterPath ?? tv?.posterPath ?? currentEntry.posterPath }
    private var overview: String? { movie?.overview ?? tv?.overview }
    private var tagline: String? { movie?.tagline ?? tv?.tagline }
    private var genreChips: [String] { (movie?.genres ?? tv?.genres ?? []).map(\.name) }
    private var yearText: String? {
        (movie?.year ?? tv?.year ?? currentEntry.year).map(String.init)
    }
    private var runtimeText: String? {
        guard let runtime = movie?.runtime, runtime > 0 else {
            // File-probed duration stands in when TMDB has no runtime.
            return currentEntry.fileDurationText
        }
        let h = runtime / 60, m = runtime % 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }

    // MARK: - Loading

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        guard let id = currentEntry.tmdbID else { return }
        switch currentEntry.kind {
        case .movie:
            movie = try? await library.movieDetails(id: id)
        case .show:
            tv = try? await library.tvDetails(id: id)
            // Auto-expand the first season so episodes are visible on open.
            if let count = tv?.numberOfSeasons, count > 0, expandedSeason == nil {
                expandedSeason = 1
                await loadSeason(1)
            }
        }
    }

    private func loadSeason(_ number: Int) async {
        guard seasons[number] == nil, let id = currentEntry.tmdbID else { return }
        if let season = try? await library.season(showID: id, seasonNumber: number) {
            seasons[number] = season
        }
    }

    /// Writes .nfo files for this entry beside its media (the record of the
    /// match that survives a rescan). Existing NFOs are kept in the hidden
    /// originals folder.
    private func saveNFO() async {
        isSavingNFO = true
        defer { isSavingNFO = false }
        guard let remote = currentEntry.remote ?? currentEntry.episodeFiles.first?.remote else {
            nfoMessage = String(localized: "This entry has no file to write beside.")
            return
        }
        // Every season a file belongs to, loaded if the page has not shown it yet.
        var loaded = seasons
        if let tv {
            let needed = Set(currentEntry.episodeFiles.compactMap(\.season))
            for number in needed where loaded[number] == nil {
                if let season = try? await TMDBClient().season(showID: tv.id, seasonNumber: number) {
                    loaded[number] = season
                }
            }
        }
        let plan = TheaterNFOPlanner.plan(entry: currentEntry, movie: movie, tv: tv, seasons: loaded)
        guard !plan.isEmpty else {
            nfoMessage = String(localized: "Nothing to write yet.")
            return
        }
        let root = library.sources.first { $0.remote == remote }?.path ?? ""
        let report = await TheaterNFOPublisher.publish(plan, sourceRoot: root, ops: RcloneMusicFileOps(remote: remote))
        var lines: [String] = []
        let saved = report.written.count + report.replaced.count
        lines.append(String(localized: "Saved \(saved) NFO files."))
        if !report.replaced.isEmpty {
            lines.append(String(localized: "\(report.replaced.count) existing NFO files were kept in a hidden folder next to your media."))
        }
        for failure in report.failed { lines.append("\((failure.path as NSString).lastPathComponent): \(failure.reason)") }
        nfoMessage = lines.joined(separator: "\n")
    }

    private func applyOverride(tmdbID: Int, kind: TheaterMediaKind) async {
        // Adopt the corrected entry (new title, year, artwork), not just the
        // id: the page otherwise kept the old title's art until reopened.
        if let fixed = await library.applyOverride(for: currentEntry, tmdbID: tmdbID, kind: kind) {
            currentEntry = fixed
        } else {
            currentEntry.tmdbID = tmdbID
        }
        movie = nil; tv = nil; seasons = [:]; expandedSeason = nil
        showingFixMatch = false
    }
}

// MARK: - Fix match sheet

/// Search TMDB and pick the correct title, pinning it as a user override.
struct TheaterFixMatchSheet: View {
    let entry: TheaterEntry
    /// Called with the chosen TMDB id and kind.
    var onPick: (_ tmdbID: Int, _ kind: TheaterMediaKind) async -> Void

    @EnvironmentObject private var library: TheaterLibrary
    @Environment(\.dismiss) private var dismiss

    @State private var query: String
    @State private var movieResults: [TMDBMovieSummary] = []
    @State private var tvResults: [TMDBTVSummary] = []
    @State private var isSearching = false
    /// Fix Match needs TMDB — when no key is saved yet, the sheet hosts the
    /// key entry inline (mirrors the tvOS TVTheaterFixMatchView affordance).
    @State private var hasTMDBKey = TheaterConfiguration.tmdbAPIKey != nil
    @State private var tmdbKeyDraft = ""

    init(entry: TheaterEntry, onPick: @escaping (Int, TheaterMediaKind) async -> Void) {
        self.entry = entry
        self.onPick = onPick
        _query = State(initialValue: entry.title)
    }

    private var isMovie: Bool { entry.kind == .movie }

    var body: some View {
        NavigationStack {
            List {
                if !hasTMDBKey {
                    keyEntrySection
                }
                if isSearching {
                    HStack { ProgressView(); Text("Searching…").foregroundStyle(.secondary) }
                }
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
            .searchable(text: $query, prompt: isMovie ? "Search movies" : "Search TV shows")
            .onSubmit(of: .search) { Task { await search() } }
            .navigationTitle("Fix Match")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Search") { Task { await search() } }
                }
            }
            .task { if hasTMDBKey { await search() } }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }

    /// Inline TMDB key entry (searching requires one); saving roams the key
    /// and kicks the library's upgrade-in-place resolve pass.
    private var keyEntrySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                Label("Add your TMDB API key to search", systemImage: "key.fill")
                    .font(.headline)
                Text("Matching titles uses The Movie Database. Add your free key to search — your library keeps working without one.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("TMDB API key or v4 read token", text: $tmdbKeyDraft)
                    .textFieldStyle(.roundedBorder)
                Button("Save TMDB Key") {
                    TheaterConfiguration.tmdbAPIKey = tmdbKeyDraft
                    MediaSourceRoaming.publishTMDBKey()
                    hasTMDBKey = TheaterConfiguration.tmdbAPIKey != nil
                    tmdbKeyDraft = ""
                    if hasTMDBKey {
                        library.tmdbKeyDidChange()
                        Task { await search() }
                    }
                }
                .disabled(tmdbKeyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(.vertical, 4)
        }
    }

    private func resultRow(title: String, year: Int?, overview: String?,
                           poster: String?, action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                TheaterArtworkView(path: poster, size: .w342)
                    .frame(width: 46, height: 69)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(title).font(.headline)
                        if let year { Text(String(year)).foregroundStyle(.secondary) }
                    }
                    if let overview, !overview.isEmpty {
                        Text(overview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(.plain)
    }

    private func search() async {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        isSearching = true
        defer { isSearching = false }
        if isMovie {
            movieResults = (try? await library.tmdbClient.searchMovies(query: trimmed)) ?? []
        } else {
            tvResults = (try? await library.tmdbClient.searchTVShows(query: trimmed)) ?? []
        }
    }
}

#endif
