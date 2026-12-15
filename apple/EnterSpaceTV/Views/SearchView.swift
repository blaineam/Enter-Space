//
//  SearchView.swift
//  EnterSpaceTV
//
//  Universal search across remotes using Siri Remote dictation + on-screen
//  keyboard. One query fans out to three local/remote pools concurrently:
//    * Files  — recursive rclone listing of the selected remote (as before),
//    * Theater — token-prefix match over the resolved TheaterLibrary shelves
//      (title / year / genre; poster cards push the same TVTheaterDetailView
//      navigation values the Theater tab uses),
//    * Photos — Media Index FTS (MediaFilter.searchText) over the encrypted
//      store the Photos tab pulls; thumbs come from TVPhotosCoordinator's
//      read-only cache and tap straight into the full-screen viewer.
//  Section headers render only when a section has hits.
//

import SwiftUI

struct SearchView: View {
    @EnvironmentObject var rcloneManager: RcloneManager
    @EnvironmentObject var favoritesManager: FavoritesManager

    @State private var searchText = {
        // Screenshot automation: the "search" scene lands on populated results
        // for a demo query that matches several fictional files.
        (EnterSpaceScreenshotMode.isActive && EnterSpaceScreenshotMode.scene == "search")
            ? "Sea" : ""
    }()
    @State private var selectedRemote: String?
    @State private var results: [RemoteFile] = []
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?

    // Theater results — computed synchronously over the published shelves.
    @ObservedObject private var theaterLibrary = TheaterLibrary.shared
    /// Results from a library that is hidden or locked on this Apple TV
    /// are not shown.
    @ObservedObject private var libraryGate = TVLibraryGate.shared
    private var shownTheaterResults: [TheaterEntry] {
        libraryGate.isOpen(.theater) ? theaterResults : []
    }
    private var shownPhotoResults: [MediaIndexItem] {
        libraryGate.isOpen(.photos) ? photoResults : []
    }
    @State private var theaterResults: [TheaterEntry] = []
    /// Theater detail/player are pushed by VALUE onto this path (the same
    /// TheaterEntry / TheaterPlaySession destinations the Theater tab uses).
    @State private var navigationPath = NavigationPath()

    // Photos results — Media Index FTS over the same encrypted store the
    // Photos tab pulls (own read connection; WAL keeps readers happy).
    @State private var photoResults: [MediaIndexItem] = []
    @State private var photoSearchTask: Task<Void, Never>?
    @State private var photoStore: MediaIndexStore?
    @State private var photoStoreFailed = false
    /// fullScreenCover payload for the tapped photo/video.
    @State private var viewerContext: TVPhotosViewerContext?

    private static let maxPhotoResults = 60

    private let columns = [
        GridItem(.adaptive(minimum: 280, maximum: 380), spacing: 40)
    ]

    var body: some View {
        NavigationStack(path: $navigationPath) {
            VStack {
                if visibleRemotes.isEmpty {
                    VStack(spacing: 16) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 60))
                            .foregroundStyle(.secondary)
                        Text("No remotes to search")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // Remote selector pills (scope the FILES search only —
                    // Theater/Photos pools already span every remote).
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 16) {
                            ForEach(visibleRemotes, id: \.name) { remote in
                                TVSearchPill(
                                    title: remote.displayName,
                                    isSelected: selectedRemote == remote.name
                                ) {
                                    selectedRemote = remote.name
                                    if !searchText.isEmpty {
                                        performSearch()
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 48)
                    }
                    .padding(.top)
                    .focusSection()

                    resultsArea
                }
            }
            .searchable(text: $searchText, prompt: "Search files, movies, shows & photos...")
            .onChange(of: searchText) { _, newValue in
                scheduleSearch(for: newValue)
            }
            .navigationDestination(for: TVNavigationDestination.self) { destination in
                switch destination {
                case .remoteFiles(let remote, let path):
                    TVRemoteFilesView(remote: remote, initialPath: path)
                case .remoteFile(let remote, let path, let filename):
                    TVRemoteFilesView(remote: remote, initialPath: path, autoOpenFile: filename)
                }
            }
            // Same value-based Theater destinations as TVTheaterHomeView, so
            // a search hit behaves exactly like a shelf poster.
            .navigationDestination(for: TheaterEntry.self) { entry in
                TVTheaterDetailView(entry: entry, navigationPath: $navigationPath)
            }
            .navigationDestination(for: TheaterPlaySession.self) { session in
                TVTheaterPlayerView(queue: session.queue,
                                    startIndex: session.startIndex,
                                    startAt: session.startAt)
            }
            .fullScreenCover(item: $viewerContext) { context in
                TVPhotosViewerView(source: context.source, startIndex: context.startIndex)
            }
            .onAppear {
                if selectedRemote == nil, let first = visibleRemotes.first {
                    selectedRemote = first.name
                }
                // Screenshot automation: fire the seeded demo search once so the
                // results grid populates without hand-driving the search field.
                if EnterSpaceScreenshotMode.isActive,
                   EnterSpaceScreenshotMode.scene == "search",
                   !searchText.isEmpty, results.isEmpty {
                    // Re-resolve after the remotes have loaded, then pick a remote
                    // that actually has "Sea" matches (Home NAS has
                    // Photos/Sea Stack + Photos/Sea View) and search.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        let preferred = visibleRemotes.first(where: { $0.name == "Home NAS" })?.name
                            ?? visibleRemotes.first?.name
                        if let r = preferred { selectedRemote = r }
                        performSearch()
                    }
                }
            }
        }
    }

    // MARK: - Results layout

    private var hasAnyResults: Bool {
        !results.isEmpty || !shownTheaterResults.isEmpty || !shownPhotoResults.isEmpty
    }

    @ViewBuilder
    private var resultsArea: some View {
        if hasAnyResults || isSearching {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 44) {
                    if isSearching {
                        HStack {
                            Spacer()
                            ProgressView("Searching...")
                            Spacer()
                        }
                        .padding(.top, 24)
                    } else if !results.isEmpty {
                        filesSection
                    }
                    if !shownTheaterResults.isEmpty {
                        theaterSection
                    }
                    if !shownPhotoResults.isEmpty {
                        photosSection
                    }
                }
                .padding(.vertical, 40)
            }
        } else if !searchText.isEmpty && !isSearching {
            Spacer()
            Text("No results found")
                .foregroundStyle(.secondary)
            Spacer()
        } else {
            Spacer()
            VStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 50))
                    .foregroundStyle(.secondary)
                if selectedRemote == nil {
                    Text("Select a remote to search")
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(verbatim: tvLocalized(title))
            .font(.title3.weight(.semibold))
            .padding(.horizontal, 48)
    }

    private var filesSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionHeader("Files")
            LazyVGrid(columns: columns, spacing: 40) {
                ForEach(results, id: \.path) { file in
                    if file.isDir {
                        NavigationLink(value: TVNavigationDestination.remoteFiles(remote: selectedRemote ?? "", path: "/" + file.path)) {
                            TVFileCard(file: file)
                        }
                        .buttonStyle(.tvRoundedCard)
                    } else {
                        TVFileCard(file: file)
                    }
                }
            }
            .padding(.horizontal, 48)
        }
        .focusSection()
    }

    private var theaterSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionHeader("Theater")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 36) {
                    ForEach(theaterResults) { entry in
                        NavigationLink(value: entry) {
                            TVTheaterCard(entry: entry, watchStore: theaterLibrary.watchStore)
                        }
                        .buttonStyle(.tvRoundedCard)
                    }
                }
                .padding(.horizontal, 48)
                .padding(.vertical, 20)
            }
        }
        .focusSection()
    }

    private var photosSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            sectionHeader("Photos")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 36) {
                    ForEach(Array(photoResults.enumerated()), id: \.element.id) { index, item in
                        Button {
                            viewerContext = TVPhotosViewerContext(
                                items: photoResults, startIndex: index)
                        } label: {
                            TVSearchPhotoCard(item: item)
                        }
                        .buttonStyle(.tvRoundedCard)
                    }
                }
                .padding(.horizontal, 48)
                .padding(.vertical, 20)
            }
        }
        .focusSection()
    }

    private var visibleRemotes: [Remote] {
        rcloneManager.displayRemotes.filter { remote in
            guard let name = remote.name else { return false }
            return !favoritesManager.isRemoteHiddenFromTV(name)
        }
    }

    // MARK: - Query fan-out

    /// Debounce (~300ms), then run the three pools concurrently: files hits
    /// the selected remote over the network, Photos queries the local
    /// encrypted index, Theater filters the in-memory shelves.
    private func scheduleSearch(for newValue: String) {
        searchTask?.cancel()
        photoSearchTask?.cancel()
        let query = newValue.trimmingCharacters(in: .whitespaces)
        guard query.count >= 2 else {
            results = []
            theaterResults = []
            photoResults = []
            isSearching = false
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            theaterResults = TheaterSearchMatcher(shelves: theaterLibrary.shelves)
                .matches(query)
            photoSearchTask = Task { await performPhotosSearch(query) }
            if selectedRemote != nil {
                performSearch()
            }
        }
    }

    // MARK: - Photos search (Media Index FTS)

    /// Lazily open a read connection to the same encrypted Media Index DB the
    /// Photos tab pulls into (WAL journal — concurrent readers are safe).
    /// Nil when the store can't open yet (KEK not roamed) — Photos results
    /// just stay empty until it can.
    private func photosIndexStore() -> MediaIndexStore? {
        if let photoStore { return photoStore }
        if photoStoreFailed { return nil }
        do {
            let store = try MediaIndexStore(
                at: MediaIndexStore.defaultURL(),
                kekSource: MediaIndexStore.defaultKEKSource()
            )
            photoStore = store
            // Once-per-launch junk repair (process-wide guard — a no-op when
            // TVPhotosCoordinator already repaired this DB).
            store.scheduleExcludedPathRepair()
            return store
        } catch {
            photoStoreFailed = true
            return nil
        }
    }

    /// FTS query via MediaFilter.searchText: newest-first sections, flattened
    /// and capped. Thumbnails ride TVPhotosCoordinator's read-only cache.
    private func performPhotosSearch(_ query: String) async {
        guard !EnterSpaceScreenshotMode.isActive,
              let store = photosIndexStore() else {
            photoResults = []
            return
        }
        let filter = MediaFilter(searchText: query)
        var items: [MediaIndexItem] = []
        do {
            let sections = try await store.sections(zoom: .month, filter: filter)
            for section in sections {
                if Task.isCancelled { return }
                items.append(contentsOf: try await store.items(inSection: section.id, filter: filter))
                if items.count >= Self.maxPhotoResults { break }
            }
        } catch {
            // Index unavailable/busy — treat as no photo hits this pass.
        }
        if Task.isCancelled { return }
        photoResults = Array(items.prefix(Self.maxPhotoResults))
        if !photoResults.isEmpty {
            TVPhotosCoordinator.shared.prefetchThumbnails(for: photoResults)
        }
    }

    // MARK: - Files search (unchanged recursive rclone listing)

    private func performSearch() {
        guard let remote = selectedRemote, !searchText.isEmpty else { return }

        isSearching = true

        // Search favorite folders first, then root
        let favPaths = favoritesManager.favoriteFolders
            .filter { $0.remoteName == remote }
            .map { $0.path.hasPrefix("/") ? String($0.path.dropFirst()) : $0.path }

        // Build paths to search: favorite folders first, then root
        var searchPaths = favPaths
        if !searchPaths.contains("") {
            searchPaths.append("") // root
        }

        struct SearchRequest: Encodable {
            let fs: String
            let remote: String
            let opt: SearchOpt
        }

        struct SearchOpt: Encodable {
            let recurse: Bool
            let noModTime: Bool
        }

        struct ListResponse: Decodable {
            let list: [RemoteFile]?
        }

        var allResults: [RemoteFile] = []
        var completedCount = 0

        for path in searchPaths {
            let request = SearchRequest(
                fs: "\(remote):",
                remote: path,
                opt: SearchOpt(recurse: true, noModTime: true)
            )

            guard let jsonData = try? JSONEncoder().encode(request) else {
                completedCount += 1
                if completedCount >= searchPaths.count {
                    DispatchQueue.main.async {
                        isSearching = false
                        finalizeResults(allResults)
                    }
                }
                continue
            }

            Rclone.getInstance().request(
                queryString: "operations/list",
                jsonData: jsonData,
                timeout: 60,
                decodeAs: ListResponse.self
            ) { (response: ListResponse?, error) in
                DispatchQueue.main.async {
                    if let list = response?.list {
                        let query = searchText
                        let filtered = list.filter {
                            !$0.name.hasPrefix(".") &&
                            $0.name.localizedCaseInsensitiveContains(query)
                        }
                        allResults.append(contentsOf: filtered)
                    }

                    completedCount += 1
                    if completedCount >= searchPaths.count {
                        isSearching = false
                        finalizeResults(allResults)
                    }
                }
            }
        }
    }

    private func finalizeResults(_ allResults: [RemoteFile]) {
        // Deduplicate by path and limit
        var seen = Set<String>()
        var unique: [RemoteFile] = []
        for file in allResults {
            if seen.insert(file.path).inserted {
                unique.append(file)
            }
        }
        results = Array(unique.prefix(500))
    }
}

// MARK: - Photo result card

/// Focusable thumbnail card for a Photos search hit. The image rides
/// TVPhotosCoordinator's read-only thumb pipeline (NSCache → encrypted
/// mirror → remote fetch); videos get a duration badge.
private struct TVSearchPhotoCard: View {
    let item: MediaIndexItem

    @State private var thumb: UIImage?

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let thumb {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        Rectangle().fill(Color.secondary.opacity(0.15))
                        Image(systemName: item.kind == .video ? "video" : "photo")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: 300, height: 200)
            .clipped()

            if item.kind == .video, let duration = item.duration, duration > 0 {
                Text(Self.durationLabel(duration))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.6), in: Capsule())
                    .foregroundStyle(.white)
                    .padding(8)
            }
        }
        .frame(width: 300, height: 200)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .task(id: item.id) {
            thumb = await TVPhotosCoordinator.shared.thumbnail(for: item)
        }
    }

    private static func durationLabel(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Search Pill

/// Custom focusable pill — completely removes tvOS default focus chrome
private struct TVSearchPill: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            Text(title)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(pillBackground)
                .foregroundColor(isSelected || isFocused ? .white : .primary)
                .clipShape(Capsule())
        }
        .buttonStyle(TVPillButtonStyle())
        .focused($isFocused)
    }

    private var pillBackground: Color {
        if isSelected { return .accentColor }
        if isFocused { return .accentColor.opacity(0.6) }
        return Color.secondary.opacity(0.2)
    }
}

/// Button style that strips ALL default tvOS focus visuals
private struct TVPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1.0)
    }
}
