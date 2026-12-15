//
//  TVRemoteFilesView.swift
//  EnterSpaceTV
//
//  Folder/file grid browser for a remote with integrated thumbnails
//  and media type filtering. Tapping a media file opens the full-screen viewer.
//

import SwiftUI
import Combine
import MediaStream
import AVFoundation

// MARK: - Thumbnail Throttler

/// Limits concurrent thumbnail loads to prevent UI lag.
///
/// On tvOS specifically, cover art over rclone's HTTPS localhost
/// server is dramatically slower than the same path on macOS — TLS
/// handshakes are an order of magnitude more expensive on Apple TV
/// hardware. Bumping the concurrency window from 3 → 6 amortizes
/// handshake cost across more requests in flight while still leaving
/// headroom for video playback I/O.
private actor ThumbnailThrottler {
    static let shared = ThumbnailThrottler()
    private var active = 0
    private let maxConcurrent = 6

    func acquire() async {
        while active >= maxConcurrent {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 50_000_000) // 50ms
        }
        active += 1
    }

    func release() {
        active -= 1
    }
}

/// Identifiable wrapper for fullScreenCover item-based presentation.
/// Forces SwiftUI to create a new view each time (fixes stale index bug).
/// Stores the file path instead of an index so the index is resolved at
/// presentation time against the same mediaFilesForViewer array.
struct ViewerPresentation: Identifiable {
    let id = UUID()
    let filePath: String
}

// MARK: - File Browser

struct TVRemoteFilesView: View {
    @EnvironmentObject var rcloneManager: RcloneManager
    @EnvironmentObject var favoritesManager: FavoritesManager
    @Environment(\.dismiss) private var dismiss

    let remote: String
    let initialPath: String
    /// If set, automatically open the media gallery to this filename once files load
    let autoOpenFile: String?

    @State private var currentPath: String
    @State private var files: [RemoteFile] = []
    @State private var isLoading = true
    /// Testability seam: show these entries instead of listing the remote.
    private let presetFiles: [RemoteFile]?
    @State private var errorMessage: String?
    @State private var sortOrder: SortOrder = .nameAsc
    @State private var viewerItem: ViewerPresentation?
    @State private var comicTarget: TVComicTarget?
    @State private var comicErrorMessage: String?
    @State private var decodeBase64Names = false
    @State private var mediaFilter: MediaTypeFilter = .all
    @State private var showSortPicker = false
    @State private var didAutoOpen = false

    private let columns = [
        GridItem(.adaptive(minimum: 300, maximum: 400), spacing: 40)
    ]

    init(remote: String, initialPath: String = "/", autoOpenFile: String? = nil,
         presetFiles: [RemoteFile]? = nil) {
        self.remote = remote
        self.initialPath = initialPath
        self.autoOpenFile = autoOpenFile
        self.presetFiles = presetFiles
        _currentPath = State(initialValue: initialPath)
        if let presetFiles {
            _files = State(initialValue: presetFiles)
            _isLoading = State(initialValue: false)
        }
    }

    var body: some View {
        ScrollView {
            // Inline header — scrolls with content
            folderHeader
                .padding(.horizontal, 48)
                .padding(.top, 24)
                .padding(.bottom, 8)
                .focusSection()

            if isLoading {
                ProgressView("Loading...")
                    .padding(.top, 100)
            } else if let error = errorMessage {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 50))
                        .foregroundStyle(.secondary)
                    Text(error)
                        .foregroundStyle(.secondary)
                    Button("Retry") { loadFiles() }
                }
                .padding(.top, 100)
            } else if displayFiles.isEmpty {
                VStack(spacing: 16) {
                    Image(systemName: "folder")
                        .font(.system(size: 50))
                        .foregroundStyle(.secondary)
                    Text(mediaFilter == .all ? "Empty Folder" : "No matching files")
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 100)
            } else {
                // Media type filter pills
                if !availableFilters.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(availableFilters, id: \.self) { filter in
                                TVFilterPill(
                                    title: filter.rawValue,
                                    isSelected: mediaFilter == filter
                                ) {
                                    mediaFilter = filter
                                }
                            }
                        }
                        .padding(.horizontal, 48)
                    }
                    .padding(.top, 8)
                    .focusSection()
                }

                LazyVGrid(columns: columns, spacing: 40) {
                    ForEach(displayFiles, id: \.path) { file in
                        let name = decodeBase64Names ? Base64FileNameHelper.displayName(for: file.name, isDir: file.isDir) : nil
                        if file.isDir {
                            NavigationLink(value: TVNavigationDestination.remoteFiles(remote: remote, path: filePath(file))) {
                                TVFileCard(file: file, displayName: name, remote: remote, currentPath: currentPath)
                            }
                            .buttonStyle(.tvRoundedCard)
                        } else if isComicFile(file) {
                            // Comic archive: routes to TVComicGalleryView
                            // (download + extract + encrypted-page-pager).
                            // Currently CBR and CB7 require host-OS libraries
                            // that don't ship with the tvOS slim build, so
                            // tap surfaces a friendly error for those rather
                            // than failing silently inside the extractor.
                            Button {
                                openComic(file)
                            } label: {
                                TVFileCard(file: file, displayName: name, remote: remote, currentPath: currentPath)
                            }
                            .buttonStyle(.tvRoundedCard)
                        } else if isMediaFile(file) {
                            Button {
                                viewerItem = ViewerPresentation(filePath: file.name)
                            } label: {
                                TVFileCard(file: file, displayName: name, remote: remote, currentPath: currentPath)
                            }
                            .buttonStyle(.tvRoundedCard)
                        } else {
                            TVFileCard(file: file, displayName: name, remote: remote, currentPath: currentPath)
                        }
                    }
                }
                .padding(48)
                .focusSection()
            }
        }
        .navigationBarHidden(true)
        .confirmationDialog("Sort By", isPresented: $showSortPicker) {
            Button("Name (A-Z)") { sortOrder = .nameAsc }
            Button("Name (Z-A)") { sortOrder = .nameDesc }
            Button("Date (Newest)") { sortOrder = .dateDesc }
            Button("Date (Oldest)") { sortOrder = .dateAsc }
            Button("Size (Largest)") { sortOrder = .sizeDesc }
            Button("Size (Smallest)") { sortOrder = .sizeAsc }
            Button("Cancel", role: .cancel) { }
        }
        .navigationDestination(for: TVNavigationDestination.self) { destination in
            switch destination {
            case .remoteFiles(let remote, let path):
                TVRemoteFilesView(remote: remote, initialPath: path)
            case .remoteFile(let remote, let path, let filename):
                TVRemoteFilesView(remote: remote, initialPath: path, autoOpenFile: filename)
            }
        }
        .fullScreenCover(item: $viewerItem) { presentation in
            TVMediaGalleryView(
                remote: remote,
                mediaFiles: mediaFilesForViewer,
                allFilenames: sortedFiles.filter { !$0.isDir }.map { $0.name },
                currentPath: currentPath,
                startIndex: 0,
                startFilePath: presentation.filePath
            )
        }
        .fullScreenCover(item: $comicTarget) { target in
            TVComicGalleryView(target: target)
        }
        .alert("Could not open comic",
               isPresented: Binding(get: { comicErrorMessage != nil },
                                    set: { if !$0 { comicErrorMessage = nil } })) {
            Button("OK", role: .cancel) { comicErrorMessage = nil }
        } message: {
            Text(comicErrorMessage ?? "")
        }
        // Lock teardown — fires on TWO signals so we're not dependent
        // on HomeView being alive (e.g. user navigated here from
        // the Search tab, which has its own nav stack):
        //
        //   1. Notification.Name.tvHiddenRemotesLocked — posted by
        //      HomeView when its KVS observer or exact-expiry timer
        //      detects a lock transition.
        //   2. NSUbiquitousKeyValueStore.didChangeExternallyNotification
        //      — direct KVS observer; catches the same iCloud-pushed
        //      lock signal independently. Defense in depth in case
        //      HomeView's observer hasn't fired yet (different tab
        //      lifecycle, slow propagation, etc.).
        //
        // The hidden-remote gate matters: the user might be inside a
        // visible remote (with showHidden=true so they SEE hidden
        // ones in the grid too) when the lock fires. Dismissing
        // their visible-remote browsing too would be unexpected and
        // annoying. Only tear down if our `remote` is in the hidden
        // set — that's the actual content the lock is meant to
        // protect.
        //
        // Two-step teardown: viewerItem = nil dismisses the
        // window-scene-level fullScreenCover (the AVPlayer that the
        // navigation stack pop CAN'T dismiss), then dismiss()
        // pops this view itself so the user lands one level up.
        // Cascading: if the parent is also a TVRemoteFilesView for a
        // hidden subfolder, ITS observer will fire too and pop, all
        // the way back to the home grid.
        .onReceive(NotificationCenter.default.publisher(
            for: .tvHiddenRemotesLocked
        )) { _ in
            print("[Lock] TVRemoteFilesView(\(remote)): in-app notification observed")
            dismissIfHiddenAndLocked()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: NSUbiquitousKeyValueStore.default
        )) { _ in
            print("[Lock] TVRemoteFilesView(\(remote)): KVS change observed")
            NSUbiquitousKeyValueStore.gatedDefault.synchronize()
            dismissIfHiddenAndLocked()
        }
        // Safety-net poll while inside a hidden remote. Backstop
        // for the CloudKit silent-push path; 2-second cadence keeps
        // the worst-case lock latency tight even if the push gets
        // dropped or the KVS observer never fires.
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            guard remoteIsHidden else { return }
            NSUbiquitousKeyValueStore.gatedDefault.synchronize()
            dismissIfHiddenAndLocked()
        }
        .onAppear { if presetFiles == nil { loadFiles() } }
        .onChange(of: isLoading) { _, newLoading in
            guard !newLoading, !didAutoOpen, let targetFile = autoOpenFile else { return }
            didAutoOpen = true
            // Find the target file in media files and open the gallery to it
            if let file = mediaFilesForViewer.first(where: { $0.name == targetFile }) {
                viewerItem = ViewerPresentation(filePath: file.name)
            }
        }
    }

    // MARK: - Lock Teardown

    /// Returns true when `remote` is in the hidden set (per-TV or
    /// global). The lock observers only act for hidden remotes —
    /// browsing a visible remote shouldn't get torn down just because
    /// the user revoked the hidden-content unlock.
    private var remoteIsHidden: Bool {
        let hidden = FavoritesManager.shared.cachedTVHiddenRemotes
            .union(SharedData.hiddenRemoteNames)
        return hidden.contains(remote)
    }

    /// Re-check the unlock state — if we're locked and this browser
    /// is showing a hidden remote, kill the media player and pop
    /// ourselves off the nav stack. Cascading dismiss handles deeper
    /// drill-in: if our parent was also a TVRemoteFilesView for a
    /// hidden subfolder, ITS lock observer fires too and pops up
    /// another level, all the way back to the home grid.
    private func dismissIfHiddenAndLocked() {
        let isHidden = remoteIsHidden
        let stillUnlocked = TVHiddenRemotesUnlock.isUnlocked(deviceId: DeviceIdentifier.shared.id)
        print("[Lock] TVRemoteFilesView(\(remote)): dismissIfHiddenAndLocked — isHidden=\(isHidden) stillUnlocked=\(stillUnlocked)")
        guard isHidden, !stillUnlocked else { return }
        print("[Lock] TVRemoteFilesView(\(remote)): LOCK detected — viewerItem=nil + dismiss()")
        viewerItem = nil       // tear down the window-level fullScreenCover
        dismiss()              // pop self off the nav stack
    }

    // MARK: - Data Loading

    private func loadFiles() {
        isLoading = true
        errorMessage = nil

        struct ListRequest: Encodable {
            let fs: String
            let remote: String
        }

        let cleanPath = TVRemoteFilesLogic.listRemotePath(currentPath)
        let request = ListRequest(fs: "\(remote):", remote: cleanPath)

        guard let jsonData = try? JSONEncoder().encode(request) else {
            errorMessage = "Failed to encode request"
            isLoading = false
            return
        }

        struct ListResponse: Decodable {
            let list: [RemoteFile]?
        }

        Rclone.getInstance().request(
            queryString: "operations/list",
            jsonData: jsonData,
            timeout: 30,
            decodeAs: ListResponse.self
        ) { (response: ListResponse?, error) in
            DispatchQueue.main.async {
                isLoading = false
                if let error = error {
                    errorMessage = error.localizedDescription
                } else if let list = response?.list {
                    files = TVRemoteFilesLogic.visibleEntries(list)
                } else {
                    files = []
                }
            }
        }
    }

    // MARK: - Filtering

    enum MediaTypeFilter: String, CaseIterable, Hashable {
        case all = "All"
        case images = "Images"
        case videos = "Videos"
        case audio = "Audio"
    }

    private var availableFilters: [MediaTypeFilter] {
        TVRemoteFilesLogic.availableFilters(files)
    }

    /// Files to display in the grid, applying both sort, media filter, and companion filtering.
    /// Non-media files (json, html, swf, etc.) are always hidden on tvOS.
    private var displayFiles: [RemoteFile] {
        TVRemoteFilesLogic.displayFiles(files, order: sortOrder, filter: mediaFilter)
    }

    /// Media files for the full-screen viewer — same set and order as the grid (minus directories)
    private var mediaFilesForViewer: [RemoteFile] {
        displayFiles.filter { !$0.isDir }
    }

    // MARK: - Folder Header

    private var folderHeader: some View {
        HStack(alignment: .top) {
            Text(breadcrumbTitle)
                .font(.title2)
                .fontWeight(.bold)

            Spacer()

            HStack(spacing: 16) {
                let isFav = favoritesManager.isFavorited(remoteName: remote, path: currentPath)
                Button {
                    favoritesManager.toggleFavorite(
                        remoteName: remote,
                        path: currentPath,
                        name: TVRemoteFilesLogic.favoriteName(remote: remote, currentPath: currentPath),
                        type: .folder
                    )
                } label: {
                    Image(systemName: isFav ? "star.fill" : "star")
                        .font(.title3)
                        .foregroundStyle(isFav ? .yellow : .secondary)
                }

                Button {
                    showSortPicker = true
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.title3)
                }
            }
        }
    }

    // MARK: - Helpers

    private var breadcrumbTitle: String {
        TVRemoteFilesLogic.breadcrumbTitle(remote: remote, currentPath: currentPath)
    }

    private func filePath(_ file: RemoteFile) -> String {
        TVRemoteFilesLogic.childPath(currentPath: currentPath, name: file.name)
    }

    private func isMediaFile(_ file: RemoteFile) -> Bool {
        TVRemoteFilesLogic.isMedia(file.name)
    }

    /// Comic-archive file (.cbz / .cbt / .cb7 / .cbr). Treated as a
    /// "media" file for browser visibility purposes, but routed through
    /// `TVComicGalleryView` on tap rather than `TVMediaGalleryView`.
    private func isComicFile(_ file: RemoteFile) -> Bool {
        TVRemoteFilesLogic.isComic(file.name)
    }

    private func isSupportedComicFile(_ file: RemoteFile) -> Bool {
        CBZGalleryOpener.isSupportedComicArchive(file.name)
    }

    /// Kick off the download → extract → present pipeline for a comic
    /// archive. The actual gallery lives in `TVComicGalleryView` once
    /// the pages are ready; we set `comicTarget` to drive its
    /// `fullScreenCover`. CB7 and CBR are linked into the tvOS target
    /// alongside CBZ/CBT so any of the four extensions opens.
    private func openComic(_ file: RemoteFile) {
        comicTarget = TVComicTarget(remote: remote, file: file, decodeBase64Names: decodeBase64Names)
    }

    private func isImageFile(_ file: RemoteFile) -> Bool {
        TVRemoteFilesLogic.isImage(file.name)
    }

    private func isVideoFile(_ file: RemoteFile) -> Bool {
        TVRemoteFilesLogic.isVideo(file.name)
    }

    private func isAudioFile(_ file: RemoteFile) -> Bool {
        TVRemoteFilesLogic.isAudio(file.name)
    }

    private var hasMediaFiles: Bool {
        files.contains { !$0.isDir && isMediaFile($0) }
    }

    // MARK: - Sorting

    enum SortOrder {
        case nameAsc, nameDesc, dateAsc, dateDesc, sizeAsc, sizeDesc
    }

    private var sortedFiles: [RemoteFile] {
        TVRemoteFilesLogic.sorted(files, by: sortOrder)
    }
}

// MARK: - File Card

struct TVFileCard: View {
    let file: RemoteFile
    var displayName: String? = nil
    /// Remote name for thumbnail URL construction
    var remote: String? = nil
    /// Current path for thumbnail URL construction
    var currentPath: String? = nil

    @Environment(\.isFocused) private var isFocused
    @State private var thumbnailImage: UIImage?
    @State private var loadingThumbnail = false

    /// The effective aspect ratio of the thumbnail after VR cropping.
    /// Falls back to 16:9 for items without a thumbnail.
    private var imageAspectRatio: CGFloat {
        TVFileCardLogic.aspectRatio(
            imageSize: thumbnailImage?.size,
            vrProjection: VRFilenameDetector.detect(filename: file.name))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                if let image = thumbnailImage {
                    let vrProj = VRFilenameDetector.detect(filename: file.name)
                    if vrProj?.isSBS == true {
                        // Crop to left half for SBS (show only left eye)
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 600)
                            .frame(width: 300, alignment: .leading)
                            .clipped()
                            .aspectRatio(imageAspectRatio, contentMode: .fit)
                    } else if vrProj?.isTB == true {
                        // Crop to top half for TB (show only top eye)
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(height: 600)
                            .frame(height: 300, alignment: .top)
                            .clipped()
                            .aspectRatio(imageAspectRatio, contentMode: .fit)
                    } else {
                        // Fill the card edge-to-edge — the card height adapts to the
                        // image's natural aspect ratio so there's no blank space.
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .aspectRatio(imageAspectRatio, contentMode: .fit)
                    }
                } else {
                    // Fallback: fixed 16:9 placeholder with icon
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.secondary.opacity(0.1))
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .overlay { fallbackIcon }
                }

                // Video/audio badge overlay (bottom-trailing)
                if isVideoFile {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Image(systemName: "play.circle.fill")
                                .font(.title3)
                                .foregroundColor(.white)
                                .shadow(color: .black.opacity(0.5), radius: 4)
                                .padding(10)
                        }
                    }
                } else if isAudioFile {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Image(systemName: "music.note")
                                .font(.title3)
                                .foregroundColor(.white)
                                .shadow(color: .black.opacity(0.5), radius: 4)
                                .padding(10)
                        }
                    }
                }

                // VR badge (top-leading)
                if let vrProj = VRFilenameDetector.detect(filename: file.name) {
                    Text(vrProj.displayName)
                        .font(.caption2)
                        .fontWeight(.bold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.blue.opacity(0.8)))
                        .padding(8)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 4) {
                Text(displayName ?? file.name)
                    .font(.callout)
                    .lineLimit(isFocused ? 10 : 2)
                    .truncationMode(.middle)

                if !file.isDir {
                    Text(formatFileSize(file.size))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .task {
            guard !file.isDir, thumbnailImage == nil, !loadingThumbnail else { return }
            loadingThumbnail = true
            await loadThumbnail()
        }
    }

    // MARK: - Thumbnail Loading (throttled)

    private func loadThumbnail() async {
        // Screenshot automation: use bundled demo art instead of fetching.
        if EnterSpaceScreenshotMode.isActive {
            let img = EnterSpaceScreenshotMode.demoImage(forPath: file.path)
            await MainActor.run { thumbnailImage = img }
            return
        }
        guard let remote = remote, let currentPath = currentPath else { return }

        // Check disk cache first (no throttle needed)
        let cacheKey = DiskThumbnailCache.shared.cacheKey(for: "\(remote):\(filePath(remote: remote, currentPath: currentPath))", modificationDate: nil)
        if let cached = DiskThumbnailCache.shared.loadThumbnail(for: cacheKey) {
            await MainActor.run { thumbnailImage = cached }
            return
        }

        // Skip non-media files
        guard isImageFile || isVideoFile || isAudioFile else { return }

        guard let url = buildThumbnailURL(remote: remote, currentPath: currentPath) else { return }

        // Throttle concurrent loads
        await ThumbnailThrottler.shared.acquire()

        guard !Task.isCancelled else {
            await ThumbnailThrottler.shared.release()
            return
        }

        let password = Rclone.getInstance().sharedPassword
        let loginString = "\(defaultUser):\(password)"
        guard let loginData = loginString.data(using: .utf8) else {
            await ThumbnailThrottler.shared.release()
            return
        }

        let authHeader = "Basic \(loginData.base64EncodedString())"

        if isImageFile {
            // Load image directly via HTTP
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")

            do {
                let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
                await ThumbnailThrottler.shared.release()

                guard !Task.isCancelled,
                      let httpResponse = response as? HTTPURLResponse,
                      httpResponse.statusCode == 200,
                      let image = UIImage(data: data) else { return }

                let thumb = image.preparingThumbnail(of: CGSize(width: 300, height: 300)) ?? image
                DiskThumbnailCache.shared.saveThumbnail(thumb, for: cacheKey)
                await MainActor.run { thumbnailImage = thumb }
            } catch {
                await ThumbnailThrottler.shared.release()
            }
        } else if isVideoFile {
            let headerDict = ["Authorization": authHeader]

            // Try embedded artwork first (movie posters, cover art)
            if let artworkImage = await loadEmbeddedArtwork(url: url, headers: headerDict) {
                await ThumbnailThrottler.shared.release()
                guard !Task.isCancelled else { return }
                let thumb = artworkImage.preparingThumbnail(of: CGSize(width: 300, height: 300)) ?? artworkImage
                DiskThumbnailCache.shared.saveThumbnail(thumb, for: cacheKey)
                await MainActor.run { thumbnailImage = thumb }
                return
            }

            // Fall back to video frame thumbnail
            let asset = AVURLAsset.makeForRCStream(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headerDict])
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 600, height: 600)

            let time = CMTime(seconds: 1, preferredTimescale: 600)
            do {
                let cgImage = try await generator.image(at: time).image
                await ThumbnailThrottler.shared.release()

                guard !Task.isCancelled else { return }
                let image = UIImage(cgImage: cgImage)
                let thumb = image.preparingThumbnail(of: CGSize(width: 300, height: 300)) ?? image
                DiskThumbnailCache.shared.saveThumbnail(thumb, for: cacheKey)
                await MainActor.run { thumbnailImage = thumb }
            } catch {
                await ThumbnailThrottler.shared.release()
            }
        } else if isAudioFile {
            let headerDict = ["Authorization": authHeader]

            // Try embedded album artwork
            if let artworkImage = await loadEmbeddedArtwork(url: url, headers: headerDict) {
                await ThumbnailThrottler.shared.release()
                guard !Task.isCancelled else { return }
                let thumb = artworkImage.preparingThumbnail(of: CGSize(width: 300, height: 300)) ?? artworkImage
                DiskThumbnailCache.shared.saveThumbnail(thumb, for: cacheKey)
                await MainActor.run { thumbnailImage = thumb }
            } else {
                await ThumbnailThrottler.shared.release()
            }
        }
    }

    /// Try to extract embedded artwork (album art, movie poster) from a media file.
    /// Delegates to the shared TVRemoteFileMediaItem.extractArtwork helper which
    /// looks beyond .commonMetadata into iTunes / QuickTime / ID3 atoms, so
    /// M4V cover art (the `covr` atom that .commonMetadata frequently misses)
    /// gets surfaced too.
    private func loadEmbeddedArtwork(url: URL, headers: [String: String]) async -> UIImage? {
        let asset = AVURLAsset.makeForRCStream(url: url, options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers])
        return await TVRemoteFileMediaItem.extractArtwork(from: asset)
    }

    private func filePath(remote: String, currentPath: String) -> String {
        TVRemoteFilesLogic.relativeFilePath(currentPath: currentPath, name: file.name)
    }

    private func buildThumbnailURL(remote: String, currentPath: String) -> URL? {
        // Auth via Authorization header on the URLRequest / AVURLAsset
        // headers — embedding user:pw in the URL breaks AVPlayer on
        // tvOS through the resource-loader sentinel rewrite.
        let rclone = Rclone.getInstance()
        let port = rclone.httpsPort
        let fullPath = filePath(remote: remote, currentPath: currentPath)

        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(port)
        components.path = "/[\(remote):]/\(fullPath)"

        return components.url
    }

    // MARK: - File Type Helpers

    private var isImageFile: Bool { TVFileCardLogic.isImage(file.name) }

    private var isVideoFile: Bool { TVFileCardLogic.isVideo(file.name) }

    private var isAudioFile: Bool { TVFileCardLogic.isAudio(file.name) }

    @ViewBuilder
    private var fallbackIcon: some View {
        Image(systemName: iconName)
            .font(.system(size: 36))
            .foregroundStyle(iconColor)
    }

    private var iconName: String {
        TVFileCardLogic.iconName(name: file.name, isDir: file.isDir)
    }

    private var iconColor: Color {
        TVFileCardLogic.iconColor(name: file.name, isDir: file.isDir)
    }

    private func formatFileSize(_ size: Int64) -> String {
        TVFileCardLogic.formatFileSize(size)
    }
}

// MARK: - Filter Pill (single background, no double border)

/// Focusable pill for media type filters — single background, no tvOS chrome.
private struct TVFilterPill: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.callout)
                .fontWeight(isSelected ? .semibold : .regular)
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(pillBackground)
                .foregroundColor(isSelected || isFocused ? .white : .primary)
                .clipShape(Capsule())
        }
        .buttonStyle(TVPlainPillStyle())
        .focused($isFocused)
    }

    private var pillBackground: Color {
        if isSelected { return .accentColor }
        if isFocused { return .accentColor.opacity(0.6) }
        return Color.secondary.opacity(0.2)
    }
}

/// Button style that strips ALL default tvOS focus decoration
private struct TVPlainPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1.0)
    }
}
