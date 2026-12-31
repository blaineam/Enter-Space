//
//  TheaterRootView.swift
//  Enter Space
//
//  Entry point for the Theater media center (Phase E: browsing + metadata).
//  Three states:
//    1. No TMDB API key   → friendly welcome/onboarding (what Theater is +
//       a gentle "add a free TMDB key" step + the single TMDB attribution).
//    2. Key, no sources   → add-a-source-folder prompt (remote + path picker).
//    3. Ready             → Netflix-style shelves with a DYNAMIC backdrop hero
//       that follows the poster you hover/focus, a live floating progress bar
//       pinned to the bottom while scanning, and shelves that grow live.
//
//  macOS-first, also iOS. Excluded from the EnterSpaceTV target
//  (membership exception + the `#if !os(tvOS)` guard below).
//

#if !os(tvOS)

import SwiftUI

struct TheaterRootView: View {
    // Shared singleton so closing/reopening the Theater window keeps the
    // already-scanned library instead of rescanning + re-hitting TMDB.
    @StateObject private var library: TheaterLibrary
    /// The download queue, so the Downloaded shelf's cards and bulk controls
    /// track progress live.
    @ObservedObject private var offline = TheaterOfflineMedia.manager

    /// Re-read on appear so pasting a key elsewhere reflects here.
    @State private var apiKey: String = TheaterConfiguration.tmdbAPIKey ?? ""
    @State private var hasKey: Bool = TheaterConfiguration.tmdbAPIKey != nil
    /// The user chose to browse without a TMDB key — the welcome screen is
    /// skipped from then on (persisted; the key stays addable any time from
    /// the shelves' advisory banner).
    @State private var skippedKeyOnboarding: Bool =
        TheaterDefaults.group?.bool(forKey: "theaterWelcomeSkipped") ?? false
    @State private var selection: TheaterEntry?
    @State private var showingAddSource = false
    /// Mirrors manager (extra copies of linked folders).
    @State private var showingMirrors = false
    /// Late key entry from the advisory banner (keyless library in use).
    @State private var showingKeyEntry = false

    /// Live library search (title / year / genre, token-prefix matched).
    /// Non-empty ⇒ the shelves are replaced by a Results grid.
    @State private var searchQuery = ""

    /// The entry whose backdrop/title/overview the hero is currently showing.
    /// Follows hover/focus; falls back to the library's featured pick.
    @State private var heroEntry: TheaterEntry?
    /// Drives idle auto-rotation of the hero.
    @State private var rotationIndex = 0

    /// Active Theater player presentation (queue + start index).
    @State private var playback: TheaterPlaybackRequest?

    /// `library` defaults to the shared singleton; unit tests inject their own.
    @MainActor
    init(library: TheaterLibrary? = nil) {
        _library = StateObject(wrappedValue: library ?? TheaterLibrary.shared)
    }

    var body: some View {
        planContent.requiresPlan(.theater)
    }

    @ViewBuilder
    private var planContent: some View {
        MediaLibraryLockdownGate(kind: .theater) {
            unlockedBody
        }
    }

    @ViewBuilder
    private var unlockedBody: some View {
        content
            .environmentObject(library)
            // Desktop window floor ONLY. On iPhone this minWidth forced the
            // whole layout to 720pt inside a 393pt screen — centered and
            // clipped at BOTH edges (titles/posters cut off at the left).
            #if os(macOS)
            .frame(minWidth: 720, minHeight: 480)
            #endif
            .theaterPlayer(request: $playback)
            .sheet(item: $selection) { entry in
                TheaterDetailView(entry: entry) { queue, startIndex, startAt in
                    playback = TheaterPlaybackRequest(queue: queue, startIndex: startIndex,
                                                      startAt: startAt)
                }
                .environmentObject(library)
            }
            .sheet(isPresented: $showingAddSource) {
                TheaterAddSourceSheet { remote, path in
                    library.addSource(remote: remote, path: path)
                    library.scanAll()
                }
                .environmentObject(library)
            }
            .sheet(isPresented: $showingMirrors) {
                MediaMirrorsSheet(
                    domain: .theater,
                    sources: library.sources.map {
                        MediaMirrorSourceRow(remote: $0.remote, path: $0.path, displayName: $0.displayName)
                    },
                    onUnlinkSource: { row in
                        if let source = library.sources.first(where: {
                            MediaMirrorRoot(remote: $0.remote, path: $0.path) == row.root
                        }) {
                            library.removeSource(source)
                        }
                    },
                    onChanged: { library.scanAll() }
                )
            }
    }

    @ViewBuilder
    private var content: some View {
        // The TMDB key is ADVISORY, never a blocker: the welcome screen
        // offers it once (skippable), and a keyless library scans/browses/
        // plays on file-derived metadata, upgrading in place when a key
        // arrives (banner below, or roamed from another device).
        if !hasKey && !skippedKeyOnboarding && library.sources.isEmpty
            && !library.hasScannedOnce {
            TheaterWelcomeView(apiKey: $apiKey, onSave: {
                saveKey(apiKey)
            }, onSkip: {
                skippedKeyOnboarding = true
                TheaterDefaults.group?.set(true, forKey: "theaterWelcomeSkipped")
            })
        } else if library.sources.isEmpty && !library.scanProgress.isActive {
            addSourcePrompt
        } else {
            shelvesView
        }
    }

    /// Persist + roam a newly entered TMDB key and kick the upgrade-in-place
    /// resolve pass over any file-based entries.
    private func saveKey(_ key: String) {
        TheaterConfiguration.tmdbAPIKey = key
        hasKey = TheaterConfiguration.tmdbAPIKey != nil
        // Roam the key so the Apple TV can scan/resolve standalone.
        MediaSourceRoaming.publishTMDBKey()
        library.tmdbKeyDidChange()
    }

    // MARK: - State 2: add a source

    private var addSourcePrompt: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 48))
                .foregroundStyle(.tint)
            Text("Add a Movie or TV Folder")
                .font(.largeTitle.weight(.semibold))
            Text("Point Theater at a folder on one of your remotes that holds your movies and TV shows. It scans the folder and builds your library — with a TMDB key each title gets full artwork and details, and without one it still works from your file names.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
            Button {
                showingAddSource = true
            } label: {
                Label("Choose Folder…", systemImage: "folder")
                    .frame(maxWidth: 220)
            }
            .buttonStyle(.borderedProminent)
            Spacer()
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - State 3: shelves

    private var shelvesView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                // The key advisory is real-user guidance — clutter in App
                // Store screenshots (the demo library needs no TMDB).
                if !hasKey && !EnterSpaceScreenshotMode.isActive {
                    tmdbAdvisoryBanner
                }
                if isSearchActive {
                    // A live query replaces the hero + shelves with a flat
                    // Results grid over the same entries pool.
                    searchResultsSection
                } else {
                    if let hero = currentHero {
                        TheaterHeroView(entry: hero) { selection = hero }
                            .id(hero.id)
                            .transition(.opacity)
                            .animation(.easeInOut(duration: 0.45), value: hero.id)
                    }

                    if library.shelves.isEmpty && library.scanProgress.isActive {
                        // Non-blocking: the floating bar carries the status, this is
                        // just a gentle placeholder until the first items land.
                        warmingUpState
                    } else if library.shelves.isEmpty {
                        ContentUnavailableView(
                            "Nothing Identified Yet",
                            systemImage: "film.stack",
                            description: Text("No movies or shows were recognized in your linked folders. Try a rescan, or check that the folder holds video files.")
                        )
                        .frame(maxWidth: .infinity, minHeight: 240)
                    }

                    ForEach(library.shelves) { shelf in
                        shelfRow(shelf)
                    }
                }
            }
            .padding(.vertical, 20)
            .padding(.bottom, library.scanProgress.isActive ? 56 : 20)
        }
        .overlay(alignment: .bottom) { floatingProgressBar }
        #if os(iOS)
        // iOS hosts (fullScreenCover) wrap this view in a NavigationStack, so
        // the system search field rides the navigation bar. macOS gets a
        // capsule search field in the window toolbar instead (the singleton
        // Theater window has no navigation container for `.searchable`).
        .searchable(text: $searchQuery, prompt: "Search movies & shows")
        #endif
        // While the full-window player is up, replace the library toolbar
        // (folder/rescan/info) with a single "Done" — it lives in the window
        // title bar, clear of AVPlayerView's own top-corner controls.
        .toolbar {
            if playback == nil {
                theaterToolbar
            } else {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { playback = nil }
                }
            }
        }
        .navigationTitle("Theater")
        .onAppear { syncHero() }
        .onChange(of: library.featured) { _, _ in syncHero() }
        .task { library.autoScanIfNeeded() }
        .task(id: library.shelves.count) { await autoRotateHero() }
    }

    /// The entry the hero should render right now: the hovered/focused one, or
    /// the library's featured/rotation fallback.
    private var currentHero: TheaterEntry? {
        heroEntry ?? library.featured
    }

    // MARK: - Library search

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearchActive: Bool { !trimmedSearchQuery.isEmpty }

    /// Local, cheap: token-prefix match on title / year / genre over the
    /// already-published shelves' entries (deduped across shelves). No
    /// network — the disclaimered TMDB "Fix match…" search in the detail
    /// view is a separate, unrelated surface.
    private var searchResults: [TheaterEntry] {
        TheaterSearchMatcher(shelves: library.shelves).matches(trimmedSearchQuery)
    }

    @ViewBuilder
    private var searchResultsSection: some View {
        let results = searchResults
        VStack(alignment: .leading, spacing: 12) {
            Text("Results")
                .font(.title3.weight(.semibold))
                .padding(.horizontal, 20)
            if results.isEmpty {
                ContentUnavailableView.search(text: trimmedSearchQuery)
                    .frame(maxWidth: .infinity, minHeight: 280)
            } else {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 132, maximum: 168),
                                       spacing: 16, alignment: .top)],
                    alignment: .leading, spacing: 20
                ) {
                    ForEach(results) { entry in
                        Button {
                            selection = entry
                        } label: {
                            TheaterPosterCard(entry: entry)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private func syncHero() {
        if heroEntry == nil { heroEntry = library.featured }
    }

    /// Resume an in-progress entry straight into the player. For a show this
    /// seeds the full episode queue at the in-progress episode; for a movie it
    /// plays the single item. Continue Watching taps SKIP the
    /// Resume-or-Start-Over prompt (resuming is their whole point) — the saved
    /// position is passed explicitly as `startAt`.
    private func resume(_ entry: TheaterEntry) {
        switch entry.kind {
        case .movie:
            guard let item = TheaterPlayItem.movie(from: entry) else {
                selection = entry
                return
            }
            playback = TheaterPlaybackRequest(
                queue: [item], startIndex: 0,
                startAt: library.watchStore.resumePosition(for: item.watchIDs))
        case .show:
            let queue = theaterEpisodeQueue(for: entry)
            guard !queue.isEmpty else { selection = entry; return }
            // Start at the newest in-progress episode in this show, else the
            // first not-finished one, else the beginning.
            let startIndex = library.resumeIndex(in: queue) ?? 0
            playback = TheaterPlaybackRequest(
                queue: queue, startIndex: startIndex,
                startAt: library.watchStore.resumePosition(for: queue[startIndex].watchIDs))
        }
    }

    /// Slow idle rotation through the "Recently Added" shelf so the hero feels
    /// alive when the user isn't hovering anything.
    private func autoRotateHero() async {
        let pool = library.shelves.first(where: { $0.id == "recent" })?.entries
            ?? library.shelves.first?.entries ?? []
        let backdropPool = pool.filter { $0.backdropPath != nil }
        guard backdropPool.count > 1 else { return }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            if Task.isCancelled { return }
            // Only auto-advance when the user isn't actively steering the hero.
            rotationIndex = (rotationIndex + 1) % backdropPool.count
            withAnimation(.easeInOut(duration: 0.6)) {
                heroEntry = backdropPool[rotationIndex]
            }
        }
    }

    // MARK: - TMDB advisory (never a blocker)

    /// Gentle nudge shown atop a keyless library: the shelves work fine on
    /// file-derived metadata; a key adds artwork & details in place.
    private var tmdbAdvisoryBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(.tint)
            Text("Add a TMDB key for artwork & details — your library works without it.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Add Key…") { showingKeyEntry = true }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 20)
        .sheet(isPresented: $showingKeyEntry) { keyEntrySheet }
    }

    private var keyEntrySheet: some View {
        VStack(spacing: 14) {
            Text("Add your free TMDB key")
                .font(.headline)
            Text("Theater fetches artwork and details from The Movie Database. Your existing library upgrades in place — no rescan needed.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            CapsuleTextField("TMDB API key or v4 read token", text: $apiKey)
            HStack {
                Button("Cancel") { showingKeyEntry = false }
                Button("Save") {
                    saveKey(apiKey)
                    showingKeyEntry = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Link("Get a free key at themoviedb.org",
                 destination: URL(string: "https://www.themoviedb.org/settings/api")!)
                .font(.footnote)
        }
        .padding(28)
        #if os(macOS)
        .frame(minWidth: 420)
        #endif
    }

    @ViewBuilder
    private var warmingUpState: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Finding your movies and shows…")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 200)
    }

    private func shelfRow(_ shelf: TheaterShelf) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Text(verbatim: NSLocalizedString(shelf.title, tableName: "Localizable", bundle: .main, value: shelf.title, comment: ""))
                    .font(.title3.weight(.semibold))
                // Bulk queue controls sit in the Downloaded header, so the
                // whole queue can be paused or resumed without hunting for a
                // long press. They render nothing when nothing is pending.
                if shelf.id == "downloaded" {
                    OfflineDownloadsBulkControls(manager: offline)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    ForEach(shelf.entries) { entry in
                        Button {
                            if shelf.id == "continue" {
                                resume(entry)
                            } else {
                                selection = entry
                            }
                        } label: {
                            if shelf.id == "downloaded" {
                                TheaterDownloadShelfCard(manager: offline, entry: entry)
                            } else {
                                TheaterPosterCard(entry: entry) { hovering in
                                    if hovering {
                                        withAnimation(.easeInOut(duration: 0.4)) {
                                            heroEntry = entry
                                        }
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    @ToolbarContentBuilder
    private var theaterToolbar: some ToolbarContent {
        ToolbarItemGroup {
            #if os(macOS)
            // Search field in the window toolbar (`.searchable` needs a
            // navigation container the singleton Theater window doesn't
            // have; iOS uses `.searchable` instead). NO custom background
            // or stroke — the toolbar already renders its own glass item
            // chrome around toolbar content, and layering a capsule inside
            // it produced a doubled background above/below the field.
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search movies & shows", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .frame(width: 170)
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                }
            }
            .padding(.horizontal, 6)
            #endif

            Menu {
                ForEach(library.sources) { source in
                    Button(role: .destructive) {
                        library.removeSource(source)
                        library.scanAll()
                    } label: {
                        Label("Remove \(source.displayName)", systemImage: "minus.circle")
                    }
                }
                Divider()
                Button {
                    showingAddSource = true
                } label: {
                    Label("Add Folder…", systemImage: "folder.badge.plus")
                }
                Button {
                    showingMirrors = true
                } label: {
                    Label("Mirrors…", systemImage: "square.on.square")
                }
                .disabled(library.sources.isEmpty)
            } label: {
                Label("Sources", systemImage: "folder")
            }

            Button {
                // Explicit Rescan re-identifies everything: it's the user's
                // escape hatch when a match is wrong, so it must not reuse the
                // prior TMDB ids the automatic rescans carry forward.
                library.scanAll(forceResolve: true)
            } label: {
                Label("Rescan", systemImage: "arrow.clockwise")
            }
            .disabled(library.isBusy)

            // Single, unobtrusive TMDB attribution for the whole feature.
            Menu {
                Text(verbatim: NSLocalizedString(TheaterConfiguration.tmdbAttribution, tableName: "Localizable", bundle: .main, value: TheaterConfiguration.tmdbAttribution, comment: ""))
                Link("The Movie Database", destination: URL(string: "https://www.themoviedb.org")!)
            } label: {
                Label("About", systemImage: "info.circle")
            }
            .help("Metadata & artwork by TMDB")
        }
    }

    // MARK: - Floating progress bar (bottom, non-blocking)

    @ViewBuilder
    private var floatingProgressBar: some View {
        let progress = library.scanProgress
        if progress.isActive || progress.isError {
            HStack(spacing: 10) {
                if progress.isError {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(progress.message)
                    .font(.callout)
                    .lineLimit(1)
                if let fraction = progress.fraction, !progress.isError {
                    ProgressView(value: fraction)
                        .frame(width: 110)
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.08), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
            .padding(.bottom, 16)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .animation(.easeInOut(duration: 0.25), value: progress.message)
        }
    }
}

// MARK: - Hero

/// Big backdrop banner for the featured entry. Crossfades between entries as
/// the caller swaps `entry` (hover/focus/idle-rotation driven).
struct TheaterHeroView: View {
    let entry: TheaterEntry
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .bottomLeading) {
                // Entry-aware art: TMDB backdrop → frame grab → monogram, so
                // hovering an unresolved poster still fills the hero.
                TheaterEntryArtworkView(entry: entry, preferBackdrop: true, size: .w780)
                    .frame(height: 320)
                    .frame(maxWidth: .infinity)
                LinearGradient(
                    colors: [.black.opacity(0.85), .black.opacity(0.2), .clear],
                    startPoint: .bottom, endPoint: .top
                )
                VStack(alignment: .leading, spacing: 8) {
                    Text(entry.title)
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    HStack(spacing: 10) {
                        if let year = entry.year {
                            Text(String(year))
                                .font(.headline)
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        Label(entry.kind == .movie ? "Movie" : "TV Series",
                              systemImage: entry.kind == .movie ? "film" : "tv")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.white.opacity(0.18), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    Label("View Details", systemImage: "info.circle")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(.white.opacity(0.92), in: Capsule())
                        .foregroundStyle(.black)
                        .padding(.top, 4)
                }
                .padding(28)
            }
            .frame(height: 320)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.horizontal, 20)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Welcome / onboarding (no-key state)

/// Warm, inviting first-run screen. Explains what Theater is and why the user
/// wants it, THEN a gentle "add a free TMDB key" step. Hosts the single tasteful
/// TMDB attribution for the whole feature.
struct TheaterWelcomeView: View {
    @Binding var apiKey: String
    var onSave: () -> Void
    /// Continue without a key — the library runs on file-derived metadata
    /// (filename titles, frame-grab posters) and upgrades when a key lands.
    var onSkip: () -> Void

    @State private var showingKeyField = false

    var body: some View {
        ScrollView {
            VStack(spacing: 26) {
                Spacer(minLength: 20)

                VStack(spacing: 14) {
                    Image(systemName: "popcorn.fill")
                        .font(.system(size: 54))
                        .foregroundStyle(.tint)
                    Text("Welcome to Theater")
                        .font(.system(size: 34, weight: .bold))
                    Text("Turn any movie or TV folder on your cloud into a beautiful, browsable library — posters, backdrops, cast, and episodes, all identified for you automatically.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 520)
                }

                // Value props
                HStack(alignment: .top, spacing: 18) {
                    featureCard(icon: "sparkles", title: "Auto-Identified",
                                text: "Point it at a folder — it recognizes each title and matches it to full metadata.")
                    featureCard(icon: "rectangle.stack.badge.play", title: "Cinematic Shelves",
                                text: "Netflix-style rows with posters, a live backdrop hero, and per-genre shelves.")
                    featureCard(icon: "play.circle", title: "Play Anywhere",
                                text: "Stream movies and episodes straight from your remote in the built-in player.")
                }
                .frame(maxWidth: 700)

                // Gentle key step
                VStack(spacing: 12) {
                    if showingKeyField {
                        VStack(spacing: 10) {
                            Text("Add your free TMDB key")
                                .font(.headline)
                            Text("Theater fetches artwork and details from The Movie Database. Paste your own free key to begin.")
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: 460)
                            CapsuleTextField("TMDB API key or v4 read token", text: $apiKey)
                                .frame(maxWidth: 460)
                            Button {
                                onSave()
                            } label: {
                                Text("Start Browsing").frame(maxWidth: 220)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                            Link("Get a free key at themoviedb.org",
                                 destination: URL(string: "https://www.themoviedb.org/settings/api")!)
                                .font(.footnote)
                        }
                        .padding(20)
                        .frame(maxWidth: 520)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    } else {
                        Button {
                            withAnimation(.easeInOut) { showingKeyField = true }
                        } label: {
                            Label("Get Started", systemImage: "arrow.right.circle.fill")
                                .font(.headline)
                                .frame(maxWidth: 240)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }

                    // Never a blocker: Theater is fully usable without a key
                    // (filename titles, frame-grab posters); it upgrades in
                    // place whenever a key is added later.
                    Button("Skip for Now — Browse Without TMDB") {
                        onSkip()
                    }
                    .buttonStyle(.plain)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 10)

                // Single, unobtrusive TMDB attribution for the whole feature.
                Text(verbatim: NSLocalizedString(TheaterConfiguration.tmdbAttribution, tableName: "Localizable", bundle: .main, value: TheaterConfiguration.tmdbAttribution, comment: ""))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                    .padding(.bottom, 20)
            }
            .frame(maxWidth: .infinity)
            .padding(40)
        }
    }

    private func featureCard(icon: String, title: String, text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 26))
                .foregroundStyle(.tint)
                .frame(height: 32)
            Text(verbatim: NSLocalizedString(title, tableName: "Localizable", bundle: .main, value: title, comment: ""))
                .font(.subheadline.weight(.semibold))
            Text(verbatim: NSLocalizedString(text, tableName: "Localizable", bundle: .main, value: text, comment: ""))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(16)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Add source sheet

/// Pick a remote + path to link as a Theater source. Reuses the app's
/// `RemotePathSelector` for the path browse. Lists only `displayRemotes`
/// (filters out hidden `.`-prefixed and device-serve remotes).
struct TheaterAddSourceSheet: View {
    /// Title and footer default to Theater's wording; the Music library
    /// reuses the sheet with its own.
    var title: LocalizedStringKey = "Add Theater Folder"
    var footer: LocalizedStringKey = "Pick the cloud or drive holding your movies and shows, then choose the folder inside it."
    var onAdd: (_ remote: String, _ path: String) -> Void

    @EnvironmentObject private var rcloneManager: RcloneManager
    @Environment(\.dismiss) private var dismiss

    /// The remote whose folders are being browsed. The picker is presented
    /// from this value itself: a separate "is showing" flag let the sheet
    /// open before the remote was set, blank until another remote was tapped.
    @State private var browsing: BrowsedRemote?

    private struct BrowsedRemote: Identifiable {
        let name: String
        var id: String { name }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(displayRemotes, id: \.self) { name in
                        Button {
                            browsing = BrowsedRemote(name: name)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "externaldrive.connected.to.line.below.fill")
                                    .font(.title3)
                                    .foregroundStyle(.tint)
                                    .frame(width: 28)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(displayName(name))
                                        .font(.body.weight(.medium))
                                    Text(name)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                    }
                    if displayRemotes.isEmpty {
                        Text("No remotes configured. Add a remote in Enter Space first.")
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Choose a remote")
                } footer: {
                    Text(footer)
                }
            }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .sheet(item: $browsing) { remote in
                RemotePathSelector(
                    remote: remote.name,
                    initialPath: "",
                    isPresented: Binding(
                        get: { browsing != nil },
                        set: { if !$0 { browsing = nil } })
                ) { path in
                    onAdd(remote.name, path)
                    dismiss()
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
    }

    /// Filtered remote names — hides `.enter-space-serve-*`, device-specific,
    /// and other internal remotes per RcloneManager.displayRemotes.
    private var displayRemotes: [String] {
        rcloneManager.displayRemotes.compactMap { $0.name }
    }

    private func displayName(_ name: String) -> String {
        rcloneManager.displayRemotes.first { $0.name == name }?.displayName ?? name
    }
}

// MARK: - Player presentation

/// A pending Theater playback: the ordered queue + the index to start on +
/// the explicit start position for that item (nil ⇒ from the beginning; the
/// player never implicitly resumes — the presenter decides via the
/// Resume-or-Start-Over prompt). Identifiable so it drives a `sheet(item:)` /
/// `fullScreenCover(item:)`.
struct TheaterPlaybackRequest: Identifiable {
    let id = UUID()
    let queue: [TheaterPlayItem]
    let startIndex: Int
    let startAt: TimeInterval?

    init(queue: [TheaterPlayItem], startIndex: Int, startAt: TimeInterval? = nil) {
        self.queue = queue
        self.startIndex = startIndex
        self.startAt = startAt
    }
}

private extension View {
    /// Present `TheaterPlayerView` full-window (macOS) / full-screen (iOS).
    @ViewBuilder
    func theaterPlayer(request: Binding<TheaterPlaybackRequest?>) -> some View {
        #if os(iOS)
        fullScreenCover(item: request) { req in
            TheaterPlayerView(queue: req.queue, startIndex: req.startIndex,
                              startAt: req.startAt)
        }
        #else
        // macOS has no fullScreenCover — a sheet leaves the window chrome
        // around a centered card. Present as a window-filling, edge-to-edge
        // overlay instead (matches the Photos full-window viewer), closing by
        // clearing the binding.
        overlay {
            if let req = request.wrappedValue {
                TheaterPlayerView(queue: req.queue, startIndex: req.startIndex,
                                  startAt: req.startAt,
                                  onClose: { request.wrappedValue = nil })
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .zIndex(100)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: request.wrappedValue != nil)
        #endif
    }
}

#endif
