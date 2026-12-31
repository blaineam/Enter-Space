//
//  RemoteFilesView.swift
//  Enter Space
//
//  Created by Claude on 8/24/25.
//

import SwiftUI
import QuickLook
import Foundation
import UniformTypeIdentifiers
import MediaStream
import os
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
// MARK: - Drop Item for Transferable Support

/// A transferable type that can receive dropped files from other apps
enum DropItem: Transferable {
    case url(URL)
    case data(Data, UTType)

    static var transferRepresentation: some TransferRepresentation {
        // Handle file URLs (primary for Files app)
        ProxyRepresentation { DropItem.url($0) }

        // Handle images
        DataRepresentation(contentType: .image) { item in
            if case .data(let data, _) = item { return data }
            return Data()
        } importing: { data in
            return DropItem.data(data, .image)
        }

        // Handle PDFs
        DataRepresentation(contentType: .pdf) { item in
            if case .data(let data, _) = item { return data }
            return Data()
        } importing: { data in
            return DropItem.data(data, .pdf)
        }

        // Handle plain text
        DataRepresentation(contentType: .plainText) { item in
            if case .data(let data, _) = item { return data }
            return Data()
        } importing: { data in
            return DropItem.data(data, .plainText)
        }

        // Handle generic data as fallback
        DataRepresentation(contentType: .data) { item in
            if case .data(let data, _) = item { return data }
            return Data()
        } importing: { data in
            return DropItem.data(data, .data)
        }
    }

    var url: URL? {
        switch self {
        case .url(let url): return url
        default: return nil
        }
    }

    var data: Data? {
        switch self {
        case .data(let data, _): return data
        default: return nil
        }
    }

    var contentType: UTType? {
        switch self {
        case .data(_, let type): return type
        default: return nil
        }
    }
}

struct RemoteFilesView: View {
    let remote: String
    @State private var path: URL
    @Binding var isPresented: Bool
    var onSelectRemote: ((String) -> Void)?

    /// If set, automatically open the media gallery to this filename once files load
    @State private var autoOpenFile: String?

    #if DEBUG
    private let testOpenedPath: String
    #endif

    init(remote: String, isPresented: Binding<Bool>, initialPath: URL? = nil, onSelectRemote: ((String) -> Void)? = nil, autoOpenFile: String? = nil) {
        self.remote = remote
        self._isPresented = isPresented
        self.onSelectRemote = onSelectRemote
        self._autoOpenFile = State(initialValue: autoOpenFile)
        // Use fileURLWithPath to ensure proper URL construction
        self._path = State(initialValue: initialPath ?? URL(fileURLWithPath: "/"))
        #if DEBUG
        self.testOpenedPath = initialPath?.path ?? "/"
        #endif
    }

    /// Returns the display name for the remote, stripping device prefixes if present
    private var remoteDisplayName: String {
        if let userVisibleName = DeviceIdentifier.shared.removePrefix(from: remote) {
            return userVisibleName
        }
        return remote
    }
    
    private func displayName(for file: RemoteFile) -> String {
        decodeBase64Names ? file.decodedDisplayName : file.name
    }

    @State private var files: [RemoteFile] = []
    /// The folder path that the rows currently in `files` belong to. Used to
    /// distinguish a genuine folder navigation (where we DO want to clear the
    /// list and show the loading spinner) from a same-folder background refresh
    /// (where we keep the existing rows mounted so the ScrollView doesn't get
    /// torn down and reset its scroll offset to the top — see `loadFiles`).
    @State private var loadedPath: URL? = nil
    @State private var isLoading = false
    /// Folder paths we've already auto-opened the index file for this
    /// view-instance session. Prevents re-triggering when the user
    /// dismisses the WebView and ends up looking at the same folder, or
    /// when they back-navigate and re-enter via a refresh. They can
    /// always re-open by tapping the index file directly.
    @State private var autoOpenedIndexPaths: Set<URL> = []
    @State private var errorMessage: String?
    @State private var showingAlert = false
    @State private var successMessage: String?
    @State private var showingSuccessAlert = false
    @State private var selectedURL: URL?
    @State private var previewURL: URL?
    @State private var currentPreviewIndex: Int = 0
    /// True when the visible listing was served from the encrypted
    /// offline mirror because the remote couldn't be reached.
    @State private var isShowingOfflineSnapshot = false
    @ObservedObject private var offlinePinManager = OfflinePinManager.shared
    #if os(iOS)
    @ObservedObject private var watchSyncManager = WatchSyncManager.shared
    #endif
    @State private var searchText: String = {
        // Screenshot automation: the "search" scene lands on results for a demo
        // query that matches several fictional files (photos + movies).
        if EnterSpaceScreenshotMode.isActive, EnterSpaceScreenshotMode.scene == "search" {
            return "Sea"
        }
        return ""
    }()
    @StateObject private var previewController = RemoteFilePreviewController()
    
    // File management states
    @State private var selectedFiles: Set<String> = []
    /// Where the last plain/Cmd click landed; Shift-click extends from here.
    @State private var selectionAnchor: String?
    @State private var isSelectionMode = false
    @State private var dragSelectStore = DragSelectFrameStore()
    @State private var isSearchPresented = false
    /// Mirrors of the wildcard settings so changing the level re-runs the search.
    @AppStorage(FileSearchWildcardSettings.levelKey) private var wildcardLevelRaw = WildcardLevel.any.rawValue
    @AppStorage(FileSearchWildcardSettings.customKey) private var wildcardCustomPattern = ""
    @State private var showingDeleteConfirmation = false
    @State private var showingRenameDialog = false
    @State private var showingNewFolderDialog = false
    @State private var showingNewFileDialog = false
    @State private var showingMoveSheet = false
    @State private var showingCopySheet = false
    @State private var newFolderName = ""
    @State private var newFileNameInput = ""
    @State private var newlyCreatedFilePath: String?
    @State private var showingOpenInEditorConfirmation = false
    @State private var renameText = ""
    @State private var fileToRename: RemoteFile?
    @State private var showingBulkRename = false
    @State private var showingFileImporter = false
    @State private var filesToDelete: [RemoteFile] = []
    @StateObject private var clipboardManager = ClipboardManager.shared
    @State private var copyProgress: Double = 0.0
    @State private var isCopying = false
    @State private var copyStatusText = ""
    @State private var showHiddenFiles = false // Default to hidden
    @AppStorage("remoteFilesSortOrder") private var sortOrder: SortOrder = .name
    @AppStorage("remoteFilesSortAscending") private var sortAscending = true
    @State private var showingCreateEncryptedRemote = false
    @State private var encryptedRemoteName = ""
    @State private var encryptionPassword = ""
    @State private var selectedFolderForEncryption: RemoteFile? = nil
    @State private var searchResults: [RemoteFile] = []
    /// Soft cap on the in-memory @Published `searchResults` array. Past
    /// this point matches still flow in — they're appended to the
    /// encrypted `searchOverflowStore` on disk so the recursive walk
    /// keeps progressing without pinning hundreds of MB of RemoteFile
    /// structs. Nothing is blocked: the user can ask the UI to page in
    /// the overflow tail when they want to see results past the first
    /// 10K. The cap exists purely to keep SwiftUI's diff cost on the
    /// list view bounded.
    private static let maxSearchResults: Int = 10_000
    @State private var searchTruncated: Bool = false
    @State private var searchOverflowStore: EncryptedDiskList<RemoteFile>? = nil
    @State private var isSearching = false
    @State private var isProgrammaticSearchClear = false
    @State private var showingWebView = false
    @State private var webViewURL: String? = nil
    @State private var currentSearchTask: Task<Void, Never>? = nil
    @EnvironmentObject private var rcloneManager: RcloneManager
    @EnvironmentObject private var navigationManager: NavigationManager
    @ObservedObject private var audioPlaybackManager = AudioPlaybackManager.shared
    @State private var hadActiveOperations = false
    @State private var cachedFilteredFiles: [RemoteFile] = []
    @State private var lastBackgroundRefresh = Date.distantPast
    @State private var coalescedRefreshTask: Task<Void, Never>?
    @State private var filterUpdateTask: Task<Void, Never>? = nil
    @State private var initialSortPending = false

    // MARK: - Bug B (menu/scroll reset on background refresh)
    //
    // The ~2s background refresh (FileCopyOperationsCompleted) was still
    // collapsing an open ••• context menu and snapping scroll to the top even
    // after build-863's "skip files reassignment when equal" guard. Live
    // os.Logger instrumentation (category "remoteFilesRefresh") showed the real
    // trigger: the equality guard in loadFilesWithRetry held, but
    // `updateCachedFilteredFiles()` (kicked by the sort path / equal re-fetch)
    // ALWAYS reassigned `cachedFilteredFiles` — the actual `ForEach` data — to a
    // value-equal array. Reassigning the @State the ForEach reads re-diffs the
    // LazyVStack inside the plain ScrollView (which had no ScrollViewReader),
    // dropping scroll position AND dismissing the open menu.
    //
    // Fix is three-fold and all live-verified:
    //   1. `isContextMenuOpen` — set when any row's context menu appears and
    //      cleared when it closes. While a menu is open we DEFER the background
    //      refresh entirely (it re-runs on close), so an open menu is never
    //      torn down mid-interaction.
    //   2. `updateCachedFilteredFiles()` assigns `cachedFilteredFiles` only when
    //      the freshly-filtered array actually differs — a value-equal result is
    //      a no-op, so no body invalidation, so scroll holds.
    //   3. Diagnostic logger so future regressions are traceable on-device.
    @State private var isContextMenuOpen = false
    @State private var deferredRefreshWhileMenuOpen = false
    // Bug B (build-867): the build-865 ScrollViewReader anchor state
    // (`firstVisiblePath` / `firstVisibleIndex` / `isInitialPopulation`) was
    // removed. It re-scrolled the list to a continuously-tracked row on every
    // listing change, which fought user scrolling on device (scrolling down
    // snapped back to the top, taking open menus with it). Scroll is now
    // preserved purely by suppressing reassignment on visibly-equal refreshes
    // (stable `\.path` identities → SwiftUI keeps the offset). No anchor state
    // is needed.
    private static let refreshLog = os.Logger(
        subsystem: "com.blainemiller.ReSpace", category: "remoteFilesRefresh")
    @State private var searchDebounceTask: Task<Void, Never>? = nil
    @AppStorage("enableRecursiveSearch") private var enableRecursiveSearch: Bool = true
    /// When true, navigating into a folder that contains an
    /// `index.html`-style file automatically opens it in the in-app
    /// browser — same convention a web server uses for directory
    /// requests. Default OFF in the file browser (the behavior was
    /// designed for the web GUI, where the server handles directory
    /// indexes); users can opt in via the file-browser menu toggle.
    @AppStorage("autoOpenIndexHtml") private var autoOpenIndexHtml: Bool = false
    @State private var decodeBase64Names: Bool = false

    // Auto-open state for recently played deep-linking
    @State private var didAutoOpen = false

    // Photo-widget / FPE media-gallery deep link target. When the
    // `.openMediaGalleryInRemoteView` notification arrives the folder's
    // `files` listing may still be loading (we navigated here a fraction of a
    // second ago), so we stash the requested file NAME here and let the
    // `onChange(of: files)` handler open the full-screen slideshow at that
    // photo the instant the listing lands — the same deterministic path the
    // in-app tap and the Recently-Played auto-open use, with no fragile fixed
    // delay or bounded retry that can expire before a slow remote responds.
    @State private var pendingDeepLinkGalleryFileName: String? = nil

    // Drop target state for iOS (needed because List blocks onDrop)
    @State private var isDropTargeted = false

    // Media Gallery state
    @State private var showingMediaGallery = false
    @State private var mediaGalleryItems: [any MediaItem] = []
    @State private var mediaGalleryInitialIndex: Int? = nil
    @State private var mediaServerSession: MediaServerSession?
    @State private var mediaGalleryCurrentIndex: Int = 0  // Track current index for restoration

    // Ephemeral gallery target (set from context menu, cleared on dismiss)
    @State private var ephemeralGalleryTarget: MediaGalleryTarget? = nil

    // CBZ download / extraction progress (shown as a small HUD overlay while
    // a comic archive is being prepared for the Media Gallery).
    @State private var cbzLoadingTitle: String? = nil
    @State private var cbzLoadingProgress: Double = 0.0
    @State private var cbzLoadingProgressObservation: NSKeyValueObservation? = nil
    @State private var cbzLoadingError: String? = nil

    // Text editor state
    @State private var showingTextEditor = false
    @State private var editingFile: RemoteFile?
    @State private var editingFilePath: String?
    /// iOS-only: drives the multi-session editor cover. macOS uses individual NSWindows.
    @State private var showingMultiSessionEditor = false

    // File info state
    @State private var fileInfoTarget: FileInfoTarget?

    // Sync-to-Watch media-type prompt (build-854 #3). Non-nil presents the
    // media-type chooser sheet before a watch selection is created.
    #if os(iOS)
    @State private var watchSyncPromptTarget: WatchSyncPromptTarget?
    #endif

    // Public link state
    @State private var showingPublicLinkDialog = false
    @State private var publicLinkFile: RemoteFile?
    @State private var generatedPublicLink: String?
    @State private var isGeneratingLink = false
    @State private var publicLinkError: String?
    @State private var selectedLinkExpiration = "none"

    // Time Portal state
    @State private var showingTimePortal = EnterSpaceScreenshotMode.isActive && EnterSpaceScreenshotMode.scene == "timeportal"
    @State private var showingFileVersions = false
    @State private var selectedFileForVersions: RemoteFile?
    @State private var timePortalFolderPath: String = "" // For opening Time Portal on a specific folder
    @State private var showingSecureDrop = false
    @State private var secureDropFile: RemoteFile?
    @State private var isFavorited = false

    // Space Inspector state
    @State private var showingSpaceInspector = EnterSpaceScreenshotMode.isActive && EnterSpaceScreenshotMode.scene == "spaceinspector"

    // Doppel (duplicate finder) state
    @State private var showingDoppel = EnterSpaceScreenshotMode.isActive && EnterSpaceScreenshotMode.scene == "doppel"
    /// Target folder for the "Request Files" sheet (S3/Dropbox/pCloud only).
    @State private var requestFilesTarget: RequestFilesTarget?

    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    /// Check if Time Portal is available for the current remote/path
    /// Returns true if versioning is enabled OR a scheduled sync with backup-dir covers this location
    /// OR if versioning folders exist in the current file list
    private var isTimePortalAvailable: Bool {
        RemoteFilesLogic.timePortalAvailable(
            path: path.path, remote: remote,
            versioningEnabled: SharedData.isVersioningEnabled(for: remote),
            hasVersioningFolders: hasVersioningFolders,
            syncs: ScheduledSyncManager.shared.scheduledSyncs)
    }

    /// Check if the current file list contains any versioning folders
    private var hasVersioningFolders: Bool {
        RemoteFilesLogic.hasVersioningFolders(files)
    }

    /// Check if Time Portal should be shown for a specific folder path
    /// Shows if versioning is enabled, scheduled syncs have backup, or versioning folders exist on this remote
    private func isTimePortalAvailable(forFolder folderPath: String) -> Bool {
        RemoteFilesLogic.timePortalAvailable(
            forFolder: folderPath, remote: remote,
            versioningEnabled: SharedData.isVersioningEnabled(for: remote),
            hasVersioningFolders: hasVersioningFolders,
            syncs: ScheduledSyncManager.shared.scheduledSyncs)
    }

    enum SortOrder: String {
        case name, date, size
    }

    enum ClipboardOperation {
        case none, copy, cut
    }

    // Computed property for filtered files - always uses cache, never blocks main thread
    private var filteredFiles: [RemoteFile] {
        return cachedFilteredFiles
    }

    /// A running backup completes a copy every second or two, and each completion used to reload
    /// this folder — so while browsing the backup's destination the view was re-rendered
    /// constantly, which resets an open toolbar ••• menu to its top item (that Menu cannot report
    /// being open, so `isContextMenuOpen` never gates it). Coalesce: at most one reload per 10
    /// seconds, with a trailing one so the listing still ends up current.
    private func scheduleCoalescedBackgroundRefresh() {
        coalescedRefreshTask?.cancel()
        let wait = max(0, 10 - Date().timeIntervalSince(lastBackgroundRefresh))
        coalescedRefreshTask = Task { @MainActor in
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            if isContextMenuOpen {
                deferredRefreshWhileMenuOpen = true
                return
            }
            lastBackgroundRefresh = Date()
            loadFiles(refresh: true)
        }
    }

    private func updateCachedFilteredFiles() {
        // Cancel any in-flight sort task — only the latest call's result should win.
        // Without this, rapid file updates (e.g. chunked loading) spawn many concurrent
        // sort tasks that complete out of order, causing unsorted↔sorted flashing and CPU spin.
        filterUpdateTask?.cancel()

        // Capture values on main thread
        let currentFiles = files
        let currentSearchText = searchText
        let currentMatcher = FileSearchWildcardSettings.matcher(for: searchText)
        let currentSearchResults = searchResults
        let currentIsSearching = isSearching
        let currentShowHiddenFiles = showHiddenFiles
        let currentSortOrder = sortOrder
        let currentSortAscending = sortAscending
        let currentDecodeBase64 = decodeBase64Names

        // Run expensive filtering/sorting on background thread to prevent UI freezing.
        // Store the task so it can be cancelled if files change again before it finishes.
        filterUpdateTask = Task(priority: .userInitiated) {
            let developerMode = SharedData.previewModeEnabled
            let filtered = await Task.detached(priority: .userInitiated) {
                RemoteFilesLogic.visibleFiles(
                    files: currentFiles, searchText: currentSearchText,
                    searchResults: currentSearchResults, isSearching: currentIsSearching,
                    showHidden: currentShowHiddenFiles, developerMode: developerMode,
                    sortOrder: currentSortOrder, ascending: currentSortAscending,
                    decodeBase64Names: currentDecodeBase64,
                    matcher: currentMatcher,
                    isCancelled: { Task.isCancelled })
            }.value

            guard !Task.isCancelled else { return }
            await MainActor.run {
                // Bug B: assign the ForEach data source ONLY when it actually
                // changed. A value-equal reassignment still re-diffs the
                // LazyVStack and drops scroll position / collapses an open
                // menu. The equal-refresh path (FileCopyOperationsCompleted)
                // produces an identical `filtered`, so this becomes a true
                // no-op and the scroll + menu survive.
                // Bug B (build-865 DEVICE root cause): the plain `!=` guard
                // above relied on RemoteFile's synthesized Equatable, which
                // compares the RAW `modTime` STRING (and derived mimeType /
                // fileType). On the user's REAL rclone content, successive
                // listings of the SAME file frequently return a modTime
                // string that differs only in formatting (fractional-seconds
                // precision or timezone representation) — same instant, new
                // bytes. That made `filtered != cachedFilteredFiles` true on
                // every background refresh, forcing a reassignment of the
                // ForEach data and snapping the LazyVStack scroll to the top
                // (and collapsing menus). The sim test never hit this because
                // it replays byte-identical instances. `visiblyEqual` compares
                // the fields that actually drive the row UI by their STABLE
                // form (path identity, name, size, isDir, and modTime by its
                // PARSED INSTANT), so pure formatting drift is a true no-op
                // and scroll/menus survive.
                if RemoteFile.listingsVisiblyEqual(self.cachedFilteredFiles, filtered) {
                    Self.refreshLog.debug("✅ cachedFilteredFiles visibly unchanged — skipping reassignment (scroll/menu preserved)")
                } else {
                    Self.refreshLog.notice("📃 cachedFilteredFiles changed (\(self.cachedFilteredFiles.count) → \(filtered.count)) — list re-diffs")
                    self.cachedFilteredFiles = filtered
                }
                if self.initialSortPending { self.initialSortPending = false }
            }
        }
    }

    /// Bug B: track context-menu lifetime so a background refresh never tears
    /// an open menu down. While open, refreshes are deferred and replayed on
    /// close.
    private func menuDidOpen() {
        isContextMenuOpen = true
        Self.refreshLog.notice("📂 context menu OPEN — pausing background refresh")
    }

    private func menuDidClose() {
        isContextMenuOpen = false
        Self.refreshLog.notice("📁 context menu CLOSED")
        if deferredRefreshWhileMenuOpen {
            deferredRefreshWhileMenuOpen = false
            Self.refreshLog.notice("▶️ replaying deferred refresh after menu close")
            loadFiles(refresh: true)
        }
    }



    // MARK: - Menus that survive redraws

    /// Hidden item whose lifetime tells us a menu is open (SwiftUI builds menu content when it opens and
    /// tears it down when it closes). Gates background refreshes while a menu is open.
    @ViewBuilder
    private var menuLifetimeSentinel: some View {
        Color.clear.frame(width: 0, height: 0)
            .onAppear { menuDidOpen() }
            .onDisappear { menuDidClose() }
    }

    private struct MainMenuKey: Hashable {
        var selecting: Bool
        var selectedBucket: Int
        var reloading: Bool
        var shownCount: Int
        var searching: Bool
        var hasMedia: Bool
        var timePortal: Bool
        var fileRequests: Bool
        var sort: String
        var ascending: Bool
        var showHidden: Bool
        var recursive: Bool
        var base64: Bool
        var folder: String
    }

    private var liveMainMenuKey: MainMenuKey {
        MainMenuKey(
            selecting: isSelectionMode,
            selectedBucket: min(selectedFiles.count, 2),
            reloading: isLoading && !files.isEmpty,
            // While a search streams results the count changes constantly and the menu does not show it,
            // so only whether anything is shown matters.
            shownCount: isSearching ? (filteredFiles.isEmpty ? 0 : -1) : filteredFiles.count,
            searching: isSearching,
            hasMedia: filteredFiles.contains { !$0.isDir && isRemoteMediaFile($0.name) },
            timePortal: isTimePortalAvailable,
            fileRequests: fileRequestRemoteType != nil,
            sort: String(describing: sortOrder),
            ascending: sortAscending,
            showHidden: showHiddenFiles,
            recursive: enableRecursiveSearch,
            base64: decodeBase64Names,
            folder: path.path)
    }

    private var mainMenuKey: MainMenuKey { liveMainMenuKey }

    private func rowMenuKey(_ file: RemoteFile) -> AnyHashable {
        var parts: [String] = [file.path, file.name, file.isDir ? "d" : "f", path.path,
                               offlinePinManager.isPinned(remote: remote, path: file.path) ? "p" : "-"]
        if file.isDir {
            #if os(iOS)
            parts.append(watchSyncManager.isSelected(remote: remote, path: file.path) ? "w" : "-")
            #endif
            parts.append(fileRequestRemoteType != nil ? "r" : "-")
            let folderPath = path.path == "/" ? file.name : "\(path.path)/\(file.name)"
            parts.append(isTimePortalAvailable(forFolder: folderPath) ? "t" : "-")
        }
        return parts
    }

    @ViewBuilder
    private func rowMenuBody(_ file: RemoteFile) -> some View {
        menuLifetimeSentinel
        #if os(iOS)
        // Start a multi-selection from the row itself, with this row already selected. The ••• menu's
        // "Select" is not reachable while a search is open, so search results had no way to be selected.
        Button {
            isSelectionMode = true
            selectedFiles = [file.path]
        } label: {
            Label("Select", systemImage: "checkmark.circle")
        }
        Divider()
        #endif
        fileContextMenu(file)
    }

    private var viewContent: some View {
        ZStack {
            VStack(spacing: 0) {
                // Simplified header with condensed breadcrumbs (similar to local view)
                if pathComponents().count > 1 && !isSelectionMode {
                    simplifiedHeader
                }

                // Show file copy/transfer progress (scoped to this window's remote)
                #if os(macOS)
                TransferProgressView(contextId: remote)
                #else
                FileCopyStatusView(contextId: remote)
                #endif

                ExternalEditStatusView(remote: remote)

                // Show QuickLook preview download progress
                if previewController.isDownloading {
                    previewDownloadProgressBar
                }

                // Show search status if searching
                if isSearching && !isSelectionMode {
                    searchStatusBar
                }

                // Show clipboard status if there are items and not in selection mode
                if !clipboardManager.isEmpty && !isSelectionMode {
                    clipboardStatusBar
                }

                if (files.isEmpty && isLoading) || initialSortPending {
                    Spacer()
                    ProgressView("Loading files...")
                    Spacer()
                } else {
                    filesList
                }

                if isSelectionMode {
                    selectionToolbar
                }
            }

            // iOS drop overlay - sits on top of List to intercept drops
            // List views on iOS block onDrop events, so we need this overlay
            #if os(iOS)
            if isDropTargeted {
                dropTargetOverlay
            }
            #endif
        }
        .navigationTitle(remoteDisplayName)
        #if os(iOS)
        .toolbar {
            ToolbarItem(placement: .principal) {
                remoteQuickSwitchMenu
            }
        }
        #endif
        .frame(maxWidth: .infinity)
        // Use isTargeted binding to track drop state for iOS overlay
        .onDrop(of: [
            // File URLs and generic types
            UTType.fileURL, UTType.url, UTType.item, UTType.data, UTType.content,
            // Images
            UTType.image, UTType.jpeg, UTType.png, UTType.gif, UTType.heic, UTType.heif,
            UTType.tiff, UTType.bmp, UTType.webP, UTType.svg, UTType.rawImage, UTType.ico,
            // Documents
            UTType.pdf, UTType.plainText, UTType.rtf, UTType.html, UTType.xml, UTType.json,
            UTType.yaml, UTType.sourceCode, UTType.script, UTType.shellScript,
            // Audio
            UTType.audio, UTType.mp3, UTType.mpeg4Audio, UTType.wav, UTType.aiff, UTType.midi,
            // Video
            UTType.movie, UTType.video, UTType.mpeg4Movie, UTType.quickTimeMovie, UTType.mpeg,
            // Archives
            UTType.archive, UTType.zip, UTType.gzip, UTType.bz2,
            // Folders
            UTType.folder, UTType.directory,
            // Office documents
            UTType.spreadsheet, UTType.presentation,
            // Other
            UTType.epub, UTType.log, UTType.vCard, UTType.calendarEvent
        ], isTargeted: $isDropTargeted) { providers, _ in
            print("📥 DROP DETECTED (outer) - \(providers.count) items")
            handleDropProviders(providers)
            return true
        }
    }

    #if os(iOS)
    /// Drop overlay - visual indicator only, the outer container handles the actual drop
    private var dropTargetOverlay: some View {
        ZStack {
            // Semi-transparent background
            Color.blue.opacity(0.15)

            // Drop indicator
            VStack(spacing: 12) {
                Image(systemName: "arrow.down.doc.fill")
                    .font(.system(size: 48))
                    .foregroundColor(.blue)
                Text("Drop files here to upload")
                    .font(.headline)
                    .foregroundColor(.blue)
            }
            .padding(32)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(.ultraThinMaterial)
            )
        }
        // Don't intercept touches - let the outer container handle drops
        .allowsHitTesting(false)
    }
    #endif

    /// Handle dropped NSItemProviders - shared between outer view and overlay
    /// Debug log to file — print() is swallowed when piped, this always works
    private func dropLog(_ msg: String) {
        let line = "\(Date()) \(msg)\n"
        print(msg) // Also print for Xcode console
        let logPath = "/tmp/enterspace_drop.log"
        if let handle = FileHandle(forWritingAtPath: logPath) {
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8)!)
            handle.closeFile()
        } else {
            FileManager.default.createFile(atPath: logPath, contents: line.data(using: .utf8))
        }
    }

    private func handleDropProviders(_ providers: [NSItemProvider]) {
        dropLog("📥 handleDropProviders called with \(providers.count) providers")
        for (index, provider) in providers.enumerated() {
            dropLog("   Provider \(index): \(provider.registeredTypeIdentifiers)")
        }

        // Rows dragged from a RemoteFilesView carry an own-process payload —
        // route them to a server-side move/copy into the CURRENT folder
        // (dropping next to the source is a no-op). Without this, internal
        // drags fell into the export path below, which re-uploads the items
        // through a temp folder named "<remote> - <folder>" and litters the
        // destination with a copy of that folder.
        if handleInternalDrop(providers, intoDirPath: path.path) {
            dropLog("   ↪️ internal drag — handled as server-side move/copy")
            return
        }

        // Track which providers we've handled to avoid double-processing
        var unhandledProviders: [NSItemProvider] = []

        for provider in providers {
            var handled = false

            // On iOS, prefer loading data representations directly to avoid temp file cleanup issues
            // The DragUI temp files get cleaned up before FileCopyManager can access them
            #if os(iOS)
            // Try video types first (for Photos app videos)
            if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                print("   ✅ Has movie type - loading data directly")
                loadAndUploadData(from: provider, typeIdentifier: UTType.movie.identifier, fallbackExtension: "mov")
                handled = true
            } else if provider.hasItemConformingToTypeIdentifier(UTType.mpeg4Movie.identifier) {
                print("   ✅ Has MPEG4 movie type - loading data directly")
                loadAndUploadData(from: provider, typeIdentifier: UTType.mpeg4Movie.identifier, fallbackExtension: "mp4")
                handled = true
            } else if provider.hasItemConformingToTypeIdentifier(UTType.quickTimeMovie.identifier) {
                print("   ✅ Has QuickTime movie type - loading data directly")
                loadAndUploadData(from: provider, typeIdentifier: UTType.quickTimeMovie.identifier, fallbackExtension: "mov")
                handled = true
            } else if provider.hasItemConformingToTypeIdentifier(UTType.video.identifier) {
                print("   ✅ Has video type - loading data directly")
                loadAndUploadData(from: provider, typeIdentifier: UTType.video.identifier, fallbackExtension: "mp4")
                handled = true
            }
            // Try image types (most common drag from Photos)
            else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                print("   ✅ Has image type - loading data directly")
                loadAndUploadData(from: provider, typeIdentifier: UTType.image.identifier, fallbackExtension: "png")
                handled = true
            }
            // Try PNG specifically
            else if provider.hasItemConformingToTypeIdentifier(UTType.png.identifier) {
                print("   ✅ Has PNG type - loading data directly")
                loadAndUploadData(from: provider, typeIdentifier: UTType.png.identifier, fallbackExtension: "png")
                handled = true
            }
            // Try JPEG
            else if provider.hasItemConformingToTypeIdentifier(UTType.jpeg.identifier) {
                print("   ✅ Has JPEG type - loading data directly")
                loadAndUploadData(from: provider, typeIdentifier: UTType.jpeg.identifier, fallbackExtension: "jpg")
                handled = true
            }
            // Try HEIC
            else if provider.hasItemConformingToTypeIdentifier(UTType.heic.identifier) {
                print("   ✅ Has HEIC type - loading data directly")
                loadAndUploadData(from: provider, typeIdentifier: UTType.heic.identifier, fallbackExtension: "heic")
                handled = true
            }
            // Try HEIF (some photos use this instead of HEIC)
            else if provider.hasItemConformingToTypeIdentifier(UTType.heif.identifier) {
                print("   ✅ Has HEIF type - loading data directly")
                loadAndUploadData(from: provider, typeIdentifier: UTType.heif.identifier, fallbackExtension: "heif")
                handled = true
            }
            // Try GIF
            else if provider.hasItemConformingToTypeIdentifier(UTType.gif.identifier) {
                print("   ✅ Has GIF type - loading data directly")
                loadAndUploadData(from: provider, typeIdentifier: UTType.gif.identifier, fallbackExtension: "gif")
                handled = true
            }
            // Try RAW image types
            else if provider.hasItemConformingToTypeIdentifier(UTType.rawImage.identifier) {
                print("   ✅ Has RAW image type - loading data directly")
                loadAndUploadData(from: provider, typeIdentifier: UTType.rawImage.identifier, fallbackExtension: "dng")
                handled = true
            }
            // Fallback: if provider has ANY registered type that looks like image/video, try to load it
            else if !handled {
                // Check registered types for anything we can handle
                let registeredTypes = provider.registeredTypeIdentifiers
                print("   🔍 Checking registered types: \(registeredTypes)")

                // Try to find a loadable image or video type
                for typeId in registeredTypes {
                    if let utType = UTType(typeId) {
                        if utType.conforms(to: .image) {
                            print("   ✅ Found conforming image type: \(typeId)")
                            loadAndUploadData(from: provider, typeIdentifier: typeId, fallbackExtension: utType.preferredFilenameExtension ?? "png")
                            handled = true
                            break
                        } else if utType.conforms(to: .movie) || utType.conforms(to: .video) {
                            print("   ✅ Found conforming video type: \(typeId)")
                            loadAndUploadData(from: provider, typeIdentifier: typeId, fallbackExtension: utType.preferredFilenameExtension ?? "mov")
                            handled = true
                            break
                        } else if utType.conforms(to: .audiovisualContent) {
                            print("   ✅ Found audiovisual content type: \(typeId)")
                            loadAndUploadData(from: provider, typeIdentifier: typeId, fallbackExtension: utType.preferredFilenameExtension ?? "mov")
                            handled = true
                            break
                        }
                    }
                }
            }

            if handled {
                continue
            }
            #endif

            // Try file URL (works well on macOS and for Files app on iOS)
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                dropLog("   ✅ Has fileURL type")
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                    if let error = error {
                        self.dropLog("   ❌ Error loading fileURL: \(error)")
                        return
                    }

                    self.dropLog("   📦 loadItem returned: type=\(type(of: item)), value=\(String(describing: item))")

                    let fileURL = LocalFilesLogic.droppedFileURL(from: item)
                    if fileURL == nil {
                        self.dropLog("   ❌ Could not read a URL from the dropped item")
                    }

                    if let url = fileURL {
                        self.dropLog("   📁 Got file URL: \(url) isFileURL=\(url.isFileURL) hasDirectoryPath=\(url.hasDirectoryPath)")
                        #if os(iOS)
                        // On iOS, copy file data immediately to avoid temp file cleanup
                        Task {
                            await self.copyAndUploadFile(from: url, suggestedName: provider.suggestedName)
                        }
                        #else
                        Task {
                            _ = await self.uploadFileFromURL(url)
                            await MainActor.run {
                                self.loadFiles(refresh: true)
                            }
                        }
                        #endif
                    }
                }
                handled = true
            }

            // If not handled, add to unhandled list for fallback processing
            if !handled {
                unhandledProviders.append(provider)
            }
        }

        // Only try generic item handling for providers that weren't already handled
        if !unhandledProviders.isEmpty {
            print("   ⚠️ \(unhandledProviders.count) unhandled providers, trying fallback")
            Task {
                await handleFileDrop(providers: unhandledProviders)
            }
        }
    }

    #if os(iOS)
    /// Load data directly from provider and upload - avoids iOS temp file cleanup issues
    private func loadAndUploadData(from provider: NSItemProvider, typeIdentifier: String, fallbackExtension: String) {
        // For video types, prefer file representation (more memory efficient for large files)
        let isVideoType = typeIdentifier == UTType.movie.identifier ||
                          typeIdentifier == UTType.mpeg4Movie.identifier ||
                          typeIdentifier == UTType.quickTimeMovie.identifier ||
                          typeIdentifier == UTType.video.identifier

        if isVideoType {
            // Try file representation first for videos (avoids loading entire file into memory)
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
                if let error = error {
                    print("   ❌ Error loading video file representation: \(error)")
                    // Fall back to data representation
                    self.loadDataRepresentationAndUpload(from: provider, typeIdentifier: typeIdentifier, fallbackExtension: fallbackExtension)
                    return
                }

                guard let url = url else {
                    print("   ❌ No URL received for video")
                    self.loadDataRepresentationAndUpload(from: provider, typeIdentifier: typeIdentifier, fallbackExtension: fallbackExtension)
                    return
                }

                print("   ✅ Got video file URL: \(url.path)")

                // IMPORTANT: The URL from loadFileRepresentation is only valid during this callback!
                // We must copy the file SYNCHRONOUSLY before the callback returns.
                do {
                    // Read the file data immediately
                    let data = try Data(contentsOf: url)
                    print("   ✅ Read \(data.count) bytes from video file")

                    // Get filename - ensure it has a proper extension
                    var filename = provider.suggestedName ?? url.lastPathComponent
                    let urlExtension = url.pathExtension.lowercased()
                    let filenameExtension = (filename as NSString).pathExtension.lowercased()

                    // If filename has no extension or different extension than URL, fix it
                    if filenameExtension.isEmpty && !urlExtension.isEmpty {
                        filename = filename + "." + urlExtension
                        print("   📝 Added extension from URL: \(filename)")
                    } else if filenameExtension.isEmpty {
                        // Detect extension from data if URL also has no extension
                        let detectedExt = self.detectFileExtension(from: data, typeIdentifier: typeIdentifier)
                        filename = filename + "." + detectedExt
                        print("   📝 Added detected extension: \(filename)")
                    }

                    // Write to our own temp location synchronously
                    guard let tempDir = getWritableTempDirectory() else {
                        print("   ❌ Cannot access temp directory")
                        return
                    }

                    let finalFilename = filename  // Capture for concurrency safety
                    let tempFile = tempDir.appendingPathComponent(finalFilename)
                    try data.write(to: tempFile)
                    print("   ✅ Wrote video to temp: \(tempFile.path)")

                    // Now we can spawn a task to upload - the file is in OUR temp directory
                    Task {
                        await MainActor.run {
                            FileCopyManager.shared.addCopyOperation(
                                contextId: self.remote,
                                sourcePath: tempFile.path,
                                sourceRemote: nil,
                                destinationPath: self.path.path,
                                destinationRemote: self.remote,
                                fileName: finalFilename,
                                isDirectory: false,
                                totalBytes: Int64(data.count)
                            )
                        }
                        await MainActor.run {
                            self.loadFiles(refresh: true)
                        }
                    }
                } catch {
                    print("   ❌ Failed to copy video file: \(error)")
                    // Fall back to data representation
                    self.loadDataRepresentationAndUpload(from: provider, typeIdentifier: typeIdentifier, fallbackExtension: fallbackExtension)
                }
            }
        } else {
            // For images and other content, use data representation
            loadDataRepresentationAndUpload(from: provider, typeIdentifier: typeIdentifier, fallbackExtension: fallbackExtension)
        }
    }

    /// Helper to load data representation and upload
    private func loadDataRepresentationAndUpload(from provider: NSItemProvider, typeIdentifier: String, fallbackExtension: String) {
        provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, error in
            if let error = error {
                print("   ❌ Error loading data: \(error)")
                return
            }

            guard let data = data else {
                print("   ❌ No data received")
                return
            }

            print("   ✅ Got data: \(data.count) bytes")

            Task {
                _ = await self.uploadFileFromData(data, typeIdentifier: typeIdentifier, provider: provider)
                await MainActor.run {
                    self.loadFiles(refresh: true)
                }
            }
        }
    }

    /// Copy file data immediately from URL and upload - avoids iOS DragUI temp file cleanup
    /// Copy file data immediately from URL and upload - returns success for tracking
    private func copyAndUploadFileReturning(from url: URL, suggestedName: String?) async -> Bool {
        await RemoteFilesTransfers.stageDroppedItem(url: url, suggestedName: suggestedName, remote: remote, destination: path)
    }

    /// Copy file data immediately from URL and upload - returns success for tracking
    private func copyAndUploadFile(from url: URL, suggestedName: String?) async {
        if await copyAndUploadFileReturning(from: url, suggestedName: suggestedName) {
            await MainActor.run { self.loadFiles(refresh: true) }
        }
    }
    #endif

    #if os(iOS)
    /// Menu to quickly switch between remotes from the navigation bar
    @ViewBuilder
    private var remoteQuickSwitchMenu: some View {
        if onSelectRemote != nil {
            Menu {
                // Show all remotes when developer mode is active, filter hidden otherwise
                let hiddenRemoteNames = SharedData.hiddenRemoteNames
                let developerModeActive = SharedData.previewModeEnabled
                let availableRemotes = developerModeActive
                    ? rcloneManager.allDisplayRemotes
                    : rcloneManager.displayRemotes.filter { !hiddenRemoteNames.contains($0.name ?? "") }

                ForEach(availableRemotes, id: \.id) { otherRemote in
                    if let remoteName = otherRemote.name, remoteName != remote {
                        Button {
                            // Switch to the selected remote
                            onSelectRemote?(remoteName)
                        } label: {
                            Label {
                                Text(DeviceIdentifier.shared.removePrefix(from: remoteName) ?? remoteName)
                            } icon: {
                                ProviderIcon(providerType: otherRemote.type, size: 16)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    ProviderIcon(providerType: rcloneManager.remotes.first(where: { $0.name == remote })?.type ?? "unknown", size: 18)
                    Text(remoteDisplayName)
                        .font(.headline)
                    Image(systemName: "chevron.down")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        } else {
            // Just show the title without menu if no callback provided
            HStack(spacing: 4) {
                ProviderIcon(providerType: rcloneManager.remotes.first(where: { $0.name == remote })?.type ?? "unknown", size: 18)
                Text(remoteDisplayName)
                    .font(.headline)
            }
        }
    }
    #endif

    var body: some View {
        // Every way of opening a remote's files comes through here.
        RemoteLockdownGate(remote: remote, onClose: { isPresented = false }) {
            AnyView(unlockedBody)
                .requiresLocation(remote, onClose: { isPresented = false })
        }
    }

    // Each step below type-erases the one it builds on. Swift creates a view's
    // type on the main thread, recursing once per level of nesting, and an
    // iPhone's main thread has 1 MB of stack: this chain as one type crashed a
    // development build when a remote was opened. The simulator and the Mac
    // have 8 MB, so only a device shows it.
    private var unlockedBody: some View {
        AnyView(bodyWithSearchAndImport)
            .safeAreaInset(edge: .top, spacing: 0) {
                if isShowingOfflineSnapshot {
                    offlineSnapshotBanner
                }
            }
            .ephemeralMediaGallerySheet(target: $ephemeralGalleryTarget)
            .overlay(alignment: .bottom) {
                if let title = cbzLoadingTitle {
                    cbzPreparingHUD(title: title, progress: cbzLoadingProgress)
                        .padding(.bottom, 24)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .alert("Could not open comic",
                   isPresented: Binding(get: { cbzLoadingError != nil }, set: { if !$0 { cbzLoadingError = nil } })) {
                Button("OK", role: .cancel) { cbzLoadingError = nil }
            } message: {
                Text(cbzLoadingError ?? "")
            }
    }

    /// Banner shown while the listing is served from the encrypted
    /// offline mirror (remote unreachable). Retry swaps back to the
    /// live listing when connectivity returns.
    private var offlineSnapshotBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundColor(.green)
            Text("Offline — showing downloaded copy")
                .font(.caption)
            Spacer()
            Button("Retry") {
                loadFiles(refresh: true)
            }
            .font(.caption)
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.regularMaterial)
    }

    @ViewBuilder
    private func cbzPreparingHUD(title: String, progress: Double) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "book.pages")
                Text("Preparing \(title)…")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            ProgressView(value: max(0, min(progress, 1.0)))
                .progressViewStyle(.linear)
                .frame(width: 240)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(radius: 8)
    }

    private var bodyWithSearchAndImport: some View {
        // The wildcard strip is laid out IN the column above the content, not as a
        // safe-area inset: the inset did not push this content down, so the strip
        // covered the top result and the "Stop Search" status row.
        VStack(spacing: 0) {
            // Wildcard helper: visible while the search field is open or has text.
            if isSearchPresented || !searchText.isEmpty {
                WildcardSearchBar(searchText: $searchText)
            }
            AnyView(bodyWithAlerts)
        }
        .searchable(text: $searchText, isPresented: $isSearchPresented, prompt: "Search files")
        .onChange(of: wildcardLevelRaw) { _, _ in if !searchText.isEmpty { handleSearchTextChange(searchText) } }
        .onChange(of: wildcardCustomPattern) { _, _ in if !searchText.isEmpty { handleSearchTextChange(searchText) } }
        #if os(iOS)
        .sheet(isPresented: $showingFileImporter) {
            DocumentPickerView { urls in
                print("📁 Custom document picker returned \(urls.count) URLs")
                let result: Result<[URL], Error> = .success(urls)
                handleFileImport(result)
            }
        }
        #else
        .fileImporter(isPresented: $showingFileImporter, allowedContentTypes: [.data, .content, .image, .movie, .text, .pdf, .audio], allowsMultipleSelection: true) { result in
            print("📁 File importer result received in RemoteFilesView")
            handleFileImport(result)
        }
        #endif
        .onChange(of: showingFileImporter) { oldValue, newValue in
            print("📁 showingFileImporter changed from \(oldValue) to \(newValue)")
            if newValue {
                // Add a slight delay to ensure the UI is ready
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    if showingFileImporter {
                        print("📁 File picker should be showing now...")
                    }
                }
            }
        }
    }

    private var bodyWithAlerts: some View {
        AnyView(bodyWithLifecycle)
        // Round 8: the initial "Keep Offline" bulk download runs in a
        // detached Task AFTER pin() returns, so a download-time failure
        // (RC unreachable, gated, etc.) lands on lastPinError
        // asynchronously. Mirror it into the existing error alert so the
        // user sees WHY nothing downloaded instead of a silent no-op.
        .onChange(of: offlinePinManager.lastPinError) { _, newValue in
            if let reason = newValue, !showingAlert {
                errorMessage = reason
                showingAlert = true
            }
        }
        .alert("Error", isPresented: $showingAlert) {
            Button("OK") { }
        } message: {
            Text(errorMessage ?? "Unknown error")
        }
        .alert("Success", isPresented: $showingSuccessAlert) {
            Button("OK") { }
        } message: {
            Text(successMessage ?? "Operation completed successfully")
        }
        .confirmationDialog("Delete Files", isPresented: $showingDeleteConfirmation) {
            Button("Delete \(filesToDelete.count) item(s)", role: .destructive) {
                deleteFiles()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(filesToDelete.count == 1
                 ? "Are you sure you want to delete '\(filesToDelete.first.map { displayName(for: $0) } ?? "")'?"
                 : "Are you sure you want to delete \(filesToDelete.count) items?")
        }
        .alert("Rename", isPresented: $showingRenameDialog) {
            TextField("Name", text: $renameText)
            Button("Rename") {
                renameFile()
            }
            Button("Cancel", role: .cancel) {
                fileToRename = nil
                renameText = ""
            }
        } message: {
            Text("Enter a new name for '\(fileToRename.map { displayName(for: $0) } ?? "")'")
        }
        .alert("New Folder", isPresented: $showingNewFolderDialog) {
            TextField("Folder Name", text: $newFolderName)
            Button("Create") {
                createFolder()
            }
            Button("Cancel", role: .cancel) {
                newFolderName = ""
            }
        } message: {
            Text("Enter a name for the new folder")
        }
        .alert("New File", isPresented: $showingNewFileDialog) {
            TextField("filename.ext", text: $newFileNameInput)
            Button("Create") {
                createNewFile()
            }
            Button("Cancel", role: .cancel) {
                newFileNameInput = ""
            }
        } message: {
            Text("Enter a filename (extension optional)")
        }
        .alert("Open in Editor?", isPresented: $showingOpenInEditorConfirmation) {
            Button("Open") {
                if let filePath = newlyCreatedFilePath {
                    // Create a RemoteFile for the editor
                    let fileName = (filePath as NSString).lastPathComponent
                    let newFile = RemoteFile(
                        path: filePath,
                        name: fileName,
                        size: 0,
                        mimeType: "text/plain",
                        modTime: ISO8601DateFormatter().string(from: Date()),
                        isDir: false
                    )
                    editingFile = newFile
                }
                newlyCreatedFilePath = nil
            }
            Button("Later", role: .cancel) {
                newlyCreatedFilePath = nil
            }
        } message: {
            if let filePath = newlyCreatedFilePath {
                Text("Would you like to open '\((filePath as NSString).lastPathComponent)' in the code editor?")
            } else {
                Text("Would you like to open this file in the code editor?")
            }
        }
        .alert("Create Encrypted Remote", isPresented: $showingCreateEncryptedRemote) {
            TextField("Remote Name", text: $encryptedRemoteName)
            SecureField("Encryption Password", text: $encryptionPassword)
            Button("Create") {
                createEncryptedRemote()
            }
            Button("Cancel", role: .cancel) {
                encryptedRemoteName = ""
                encryptionPassword = ""
                selectedFolderForEncryption = nil
            }
        } message: {
            Text("Enter a name for the encrypted remote and a password to encrypt/decrypt files.")
        }
        .sensitiveGatedQuickLook($previewURL)
        #if os(iOS)
        .onChange(of: editingFile) { _, newFile in
            // Route through the multi-session manager so opening additional
            // files appears as new tabs rather than replacing the editor.
            if let file = newFile {
                let filePath = file.path.contains("/") && file.path != file.name
                    ? file.path
                    : (path.path as NSString).appendingPathComponent(file.name)
                let target = CodeEditorTarget.remoteOrMirror(name: remote, path: filePath)
                CodeEditorSessionManager.shared.open(target)
                showingMultiSessionEditor = true
                editingFile = nil
            }
        }
        .fullScreenCover(isPresented: $showingMultiSessionEditor) {
            CodeEditorMultiSessionView(initialTarget: nil)
        }
        #else
        .onChange(of: editingFile) { _, newFile in
            if let file = newFile {
                // Use file.path if it's already a full path (from FPE), otherwise construct from current path
                let filePath = file.path.contains("/") && file.path != file.name
                    ? file.path
                    : (path.path as NSString).appendingPathComponent(file.name)
                print("📝 RemoteFilesView opening editor tab for remote file: \(filePath)")
                CodeEditorSessionManager.shared.open(.remoteOrMirror(name: remote, path: filePath))
                openWindow(id: "text-editor-window")
                editingFile = nil
            }
        }
        #endif
    }

    private var baseBody: some View {
        Group {
            #if os(iOS)
            NavigationStack {
                viewContent
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button {
                                navigateBack()
                            } label: {
                                Image(systemName: isSelectionMode ? "xmark" : "chevron.left")
                            }
                        }

                        ToolbarItem(placement: .navigationBarTrailing) {
                            HStack(spacing: 12) {
                                Button {
                                    isFavorited.toggle()
                                    let folderName = path.path == "/" ? "Root" : path.lastPathComponent
                                    FavoritesManager.shared.toggleFavorite(
                                        remoteName: remote,
                                        path: path.path,
                                        name: folderName,
                                        type: .folder
                                    )
                                } label: {
                                    Image(systemName: isFavorited ? "star.fill" : "star")
                                        .foregroundColor(isFavorited ? .yellow : .primary)
                                }

                                Menu {
                                    menuLifetimeSentinel
                                    StableMenuContent(key: mainMenuKey, content: mainMenuItems).equatable()
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                }
                            }
                        }
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #else
            viewContent
                .toolbar {
                    // Use .navigation placement to avoid overlapping with traffic light buttons
                    ToolbarItem(placement: .navigation) {
                        Button {
                            navigateBack()
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                    }

                    ToolbarItem(placement: .primaryAction) {
                        HStack(spacing: 8) {
                            Button {
                                isFavorited.toggle()
                                let folderName = path.path == "/" ? "Root" : path.lastPathComponent
                                FavoritesManager.shared.toggleFavorite(
                                    remoteName: remote,
                                    path: path.path,
                                    name: folderName,
                                    type: .folder
                                )
                            } label: {
                                Image(systemName: isFavorited ? "star.fill" : "star")
                                    .foregroundColor(isFavorited ? .yellow : .primary)
                            }

                            Menu {
                                menuLifetimeSentinel
                                StableMenuContent(key: mainMenuKey, content: mainMenuItems).equatable()
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            #endif
        }
    }

    private var bodyWithLifecycle: some View {
        AnyView(bodyWithNotificationsAndSheets)
    }

    @ViewBuilder
    private var bodyWithNotificationsAndSheets: some View {
        AnyView(bodyWithPresentations)
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("FileCopyOperationsCompleted"))) { _ in
                // Bug B: never refresh out from under an OPEN context menu —
                // that re-diffs the list and collapses the menu + resets scroll.
                // Defer the refresh; it re-fires the moment the menu closes.
                if isContextMenuOpen {
                    Self.refreshLog.notice("⏸️ FileCopyOperationsCompleted while menu open — deferring refresh")
                    deferredRefreshWhileMenuOpen = true
                    return
                }
                Self.refreshLog.notice("🔄 FileCopyOperationsCompleted — background refresh (menu closed)")
                scheduleCoalescedBackgroundRefresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: .documentImported)) { notification in
                handleDocumentImported(notification)
            }
            .watchSyncPromptIfAvailable(target: watchSyncPromptBinding)
    }

    /// Cross-platform binding for the watch-sync prompt — the prompt is
    /// iOS-only, so on macOS/tvOS this is an always-nil constant so the
    /// modifier compiles everywhere without a sheet ever presenting.
    private var watchSyncPromptBinding: Binding<WatchSyncPromptTarget?> {
        #if os(iOS)
        return $watchSyncPromptTarget
        #else
        return .constant(nil)
        #endif
    }

    @ViewBuilder
    private var bodyWithPresentations: some View {
        AnyView(bodyWithIOSPresentations)
            .sheet(item: $fileInfoTarget) { target in
                FileInfoView(target: target)
            }
            .sheet(isPresented: $showingPublicLinkDialog) {
                PublicLinkSheet(
                    file: publicLinkFile,
                    remote: remote,
                    path: path,
                    selectedExpiration: $selectedLinkExpiration,
                    generatedLink: $generatedPublicLink,
                    errorMessage: $publicLinkError,
                    isGenerating: $isGeneratingLink,
                    rcloneManager: rcloneManager
                )
                .requiresPlan(.tools)
            }
            .sheet(isPresented: $showingBulkRename) {
                BulkRenameSheet(
                    files: filteredFiles.filter { selectedFiles.contains($0.path) },
                    existingNames: Set(files.map { displayName(for: $0) }),
                    displayName: { self.displayName(for: $0) },
                    onApply: { plan in
                        showingBulkRename = false
                        performBulkRename(plan)
                    }
                )
                .requiresPlan(.tools)
            }
            .sheet(isPresented: $showingSecureDrop) {
                if let file = secureDropFile {
                    let filePath = path.path == "/" ? file.name : "\(path.path)/\(file.name)"
                    SecureDropView(
                        file: file,
                        sourceRemote: remote,
                        sourcePath: filePath
                    )
                    .requiresPlan(.tools)
                }
            }
            .sheet(isPresented: $showingTimePortal) {
                TimePortalView(
                    remoteName: remote,
                    currentPath: timePortalFolderPath.isEmpty
                        ? (path.path == "/" ? "" : path.path)
                        : timePortalFolderPath
                )
                .requiresPlan(.tools)
            }
            .sheet(isPresented: $showingSpaceInspector) {
                SpaceInspectorView(
                    remote: remote,
                    initialPath: path.path == "/" ? "" : path.path,
                    isPresented: $showingSpaceInspector
                )
                .requiresPlan(.tools)
#if os(macOS)
                // Screenshot harness only: SpaceInspector's List reports an
                // indeterminate ideal height, and in the shots build's
                // .contentSize window the sheet — and with it the whole
                // window — never materializes without an explicit size.
                .frame(width: EnterSpaceScreenshotMode.isActive ? 960 : nil,
                       height: EnterSpaceScreenshotMode.isActive ? 660 : nil)
#endif
            }
            .sheet(isPresented: $showingDoppel) {
                DoppelView(
                    remote: remote,
                    path: path.path == "/" ? "" : String(path.path.drop(while: { $0 == "/" }))
                )
                .requiresPlan(.tools)
            }
            .sheet(item: $requestFilesTarget) { target in
                RequestFilesView(target: target)
                    .requiresPlan(.tools)
                    .environmentObject(rcloneManager)
            }
            .sheet(isPresented: $showingFileVersions) {
                if let file = selectedFileForVersions {
                    let filePath = path.path == "/" ? file.name : "\(path.path)/\(file.name)"
                    let version = FileVersion(
                        originalPath: filePath,
                        backupPath: "",
                        timestamp: Date(),
                        size: file.size,
                        source: .remoteVersioning(remoteName: remote)
                    )
                    FileVersionTimelineView(file: version, remoteName: remote)
                        .requiresPlan(.tools)
                        #if os(iOS)
                        .presentationDetents([.large])
                        .presentationDragIndicator(.visible)
                        #endif
                }
            }
    }

    @ViewBuilder
    private var bodyWithIOSPresentations: some View {
        #if os(iOS)
        AnyView(bodyWithIOSNotifications)
            .fullScreenCover(isPresented: $showingWebView) {
                if let urlString = webViewURL, let url = URL(string: urlString) {
                    WebView(
                        url: url,
                        savedURL: urlString,
                        onDismiss: {
                            showingWebView = false
                            webViewURL = nil
                        },
                        onURLChange: { newURL in
                            webViewURL = newURL
                        }
                    )
                    // Pause memory-heavy background syncing while the in-app
                    // browser is open (ActiveUseGate, ref-counted).
                    .onAppear { ActiveUseGate.shared.begin() }
                    .onDisappear { ActiveUseGate.shared.end() }
                }
            }
            .fullScreenCover(isPresented: $showingMediaGallery) {
                NavigationStack {
                    MediaGalleryFullView(
                        mediaItems: mediaGalleryItems,
                        configuration: MediaGalleryConfiguration(
                            slideshowDuration: 5.0,
                            onVRProjectionChange: { mediaItem, projection in
                                // Persist VR projection override to iCloud
                                if let remoteItem = mediaItem as? RemoteFileMediaItem {
                                    if let projection = projection {
                                        VRProjectionStore.save(remote: remoteItem.remote, path: remoteItem.remotePath, projection: projection)
                                    } else {
                                        VRProjectionStore.remove(remote: remoteItem.remote, path: remoteItem.remotePath)
                                    }
                                }
                            },
                            initialVRProjectionOverrides: {
                                var overrides: [Int: VRProjection] = [:]
                                for (i, item) in mediaGalleryItems.enumerated() {
                                    if item.type == .video, item.vrProjection == nil,
                                       let remoteItem = item as? RemoteFileMediaItem,
                                       let saved = VRProjectionStore.load(remote: remoteItem.remote, path: remoteItem.remotePath) {
                                        overrides[i] = saved
                                    }
                                }
                                return overrides
                            }(),
                            // OVERLAY-not-baked (build 862): real image + blur
                            // overlay for flagged items; no sensitive thumbnail
                            // is ever written to the disk cache.
                            sensitiveOverlay: SensitiveMediaGuard.shared.sharedOverlayController()
                        ),
                        initialSlideshowIndex: mediaGalleryInitialIndex,
                        onDismiss: {
                            closeMediaGallery()
                            mediaGalleryInitialIndex = nil
                            AudioPlaybackManager.shared.clearNowPlayingContext()
                        },
                        onIndexChange: { newIndex in
                            // Broadcast a pause so the previous slide's media stops.
                            NotificationCenter.default.post(
                                name: MediaPlaybackService.externalPauseNotification,
                                object: nil
                            )

                            mediaGalleryCurrentIndex = newIndex
                            if newIndex < mediaGalleryItems.count {
                                let item = mediaGalleryItems[newIndex]
                                let fileName = item.sourceURL?.lastPathComponent ?? "Unknown"
                                AudioPlaybackManager.shared.setNowPlayingContext(
                                    remoteName: remote,
                                    remotePath: path.path,
                                    localFileURL: nil,
                                    fileName: fileName,
                                    mediaIndex: newIndex
                                )
                            }
                        }
                    )
                    // build 861: reveal / "Verify Age to Reveal" / Settings-fallback
                    // affordances + bulk-block over the iOS file-browser gallery,
                    // which presents MediaGalleryFullView directly and previously
                    // had NO host for them (dead-end blur for undetermined adults).
                    .sensitiveGalleryAffordances(
                        items: $mediaGalleryItems,
                        currentIndex: mediaGalleryCurrentIndex,
                        bulkBlockKey: "gallery-bulk:remote:\(remote):\(path.path)",
                        // Persistent Done over the bulk cover (build 870): fires
                        // the SAME dismiss as MediaGalleryFullView's own close so
                        // the full-screen sensitive cover can never trap the user.
                        onDismiss: {
                            closeMediaGallery()
                            mediaGalleryInitialIndex = nil
                            AudioPlaybackManager.shared.clearNowPlayingContext()
                        },
                        rebuild: { item in
                            guard let r = item as? RemoteFileMediaItem else { return item }
                            return RemoteFileMediaItem(
                                session: mediaServerSession, remote: r.remote, remotePath: r.remotePath,
                                filename: r.filename, displayFilename: r.displayFilename,
                                size: r.fileSize, modTime: r.modTime,
                                thumbnailURL: r.thumbnailURL, sidecarURL: r.sidecarURL,
                                thumbnailRemotePath: r.thumbnailRemotePath,
                                sidecarRemotePath: r.sidecarRemotePath,
                                vrProjection: r.vrProjection
                            )
                        }
                    )
                }
                // Pause memory-heavy background syncing while the user is
                // viewing/playing media in the full-screen gallery
                // (ActiveUseGate, ref-counted so nesting is safe).
                .onAppear { ActiveUseGate.shared.begin() }
                .onDisappear { ActiveUseGate.shared.end() }
            }
        #else
        AnyView(bodyWithChangeHandlers)
        #endif
    }

    #if os(iOS)
    @ViewBuilder
    private var bodyWithIOSNotifications: some View {
        AnyView(bodyWithChangeHandlers)
            .onReceive(NotificationCenter.default.publisher(for: .shouldRestoreMediaPlayer)) { notification in
                guard let context = notification.userInfo?["context"] as? MediaPlaybackContext else {
                    print("🎵 [RemoteFilesView:\(remote)] No context in notification")
                    return
                }
                print("🎵 [RemoteFilesView:\(remote)] Received restore notification for: \(context.fileName), remoteName: \(context.remoteName ?? "nil"), remotePath: \(context.remotePath ?? "nil")")

                // Check if this view should handle the restore
                guard context.remoteName == remote else {
                    print("🎵 [RemoteFilesView:\(remote)] Remote mismatch, ignoring (expected: \(context.remoteName ?? "nil"))")
                    return
                }
                guard !showingMediaGallery else {
                    print("🎵 [RemoteFilesView:\(remote)] Gallery already showing, ignoring")
                    return
                }
                print("🎵 [RemoteFilesView:\(remote)] Restoring media gallery for: \(context.fileName)")

                // Navigate to the correct path if needed
                if let remotePath = context.remotePath, !remotePath.isEmpty {
                    let targetPath = URL.remotePath(remotePath)
                    if path != targetPath {
                        print("🎵 [RemoteFilesView] Navigating to path: \(remotePath)")
                        path = targetPath
                        // Files will reload via onChange(of: path), then we need to open gallery
                        // Store the index for when files load
                        mediaGalleryInitialIndex = context.mediaIndex
                        // Wait for files to load with retry mechanism
                        Task {
                            // Try up to 5 times with increasing delays
                            for attempt in 1...5 {
                                let delay = UInt64(attempt) * 500_000_000 // 500ms, 1s, 1.5s, 2s, 2.5s
                                try? await Task.sleep(nanoseconds: delay)

                                let shouldContinue = await MainActor.run { () -> Bool in
                                    if !filteredFiles.isEmpty {
                                        print("🎵 [RemoteFilesView] Files loaded on attempt \(attempt), opening gallery")
                                        rebuildMediaGalleryAndShow(atIndex: context.mediaIndex)
                                        audioPlaybackManager.markRestorationComplete()
                                        return false // Stop retrying
                                    }
                                    print("🎵 [RemoteFilesView] Files still empty, attempt \(attempt)/5")
                                    return true // Continue retrying
                                }
                                if !shouldContinue { break }
                            }
                        }
                        return
                    }
                }

                mediaGalleryInitialIndex = context.mediaIndex
                if !filteredFiles.isEmpty {
                    print("🎵 [RemoteFilesView] Files already loaded, opening gallery")
                    rebuildMediaGalleryAndShow(atIndex: context.mediaIndex)
                    audioPlaybackManager.markRestorationComplete()
                } else {
                    // Files not loaded yet, wait for them
                    Task {
                        for attempt in 1...5 {
                            let delay = UInt64(attempt) * 500_000_000
                            try? await Task.sleep(nanoseconds: delay)

                            let shouldContinue = await MainActor.run { () -> Bool in
                                if !filteredFiles.isEmpty {
                                    print("🎵 [RemoteFilesView] Files loaded on attempt \(attempt), opening gallery")
                                    rebuildMediaGalleryAndShow(atIndex: context.mediaIndex)
                                    audioPlaybackManager.markRestorationComplete()
                                    return false
                                }
                                print("🎵 [RemoteFilesView] Waiting for files, attempt \(attempt)/5")
                                return true
                            }
                            if !shouldContinue { break }
                        }
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openCodeEditorInRemoteView)) { notification in
                handleOpenCodeEditor(notification)
            }
            .onReceive(NotificationCenter.default.publisher(for: .openMediaGalleryInRemoteView)) { notification in
                handleOpenMediaGallery(notification)
            }
            .onReceive(NotificationCenter.default.publisher(for: .openPublicLinkInRemoteView)) { notification in
                handleOpenPublicLink(notification)
            }
    }

    private func handleOpenCodeEditor(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let filePath = userInfo["path"] as? String else { return }
        print("📝 RemoteFilesView received openCodeEditorInRemoteView for path: \(filePath)")
        let fileName = (filePath as NSString).lastPathComponent
        if let file = files.first(where: { $0.name == fileName }) {
            print("📝 Found file, opening editor: \(file.name)")
            editingFile = file
        } else {
            print("📝 File not in list, creating temporary file object")
            editingFile = RemoteFile(path: filePath, name: fileName, size: 0, mimeType: "text/plain", modTime: "", isDir: false)
        }
    }

    private func handleOpenMediaGallery(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let filePath = userInfo["path"] as? String else { return }
        print("🎬 RemoteFilesView received openMediaGalleryInRemoteView for path: \(filePath)")
        openMediaGalleryForPath(filePath)
    }

    /// Resolve `filePath` to a media-gallery slideshow positioned ON that
    /// exact image. The Photo-widget / FPE deep link navigates to the folder
    /// first, so when this fires the folder's `files` listing may still be
    /// loading. On iOS `openMediaGalleryForFile` builds the slideshow from
    /// `filteredFiles`, so opening before the listing lands would present an
    /// EMPTY gallery (the `!mediaGalleryItems.isEmpty` guard then refuses to
    /// show anything) and leave the user staring at the folder — the exact
    /// reported bug.
    ///
    /// Instead of a fixed-delay/bounded retry that can expire before a slow
    /// remote answers, we open immediately if the file is already present,
    /// otherwise stash the target name and let `onChange(of: files)` open the
    /// slideshow the instant the listing (with media) lands. This mirrors the
    /// deterministic `autoOpenFile` path used by Recently-Played.
    private func openMediaGalleryForPath(_ filePath: String) {
        let fileName = (filePath as NSString).lastPathComponent
        // Already loaded with media present → open right now at the tapped photo.
        let hasMedia = filteredFiles.contains { !$0.isDir && isMediaFile($0.name) }
        if hasMedia, let file = files.first(where: { $0.name == fileName }) {
            print("🎬 Folder loaded, opening media gallery slideshow at: \(file.name)")
            pendingDeepLinkGalleryFileName = nil
            openMediaGalleryForFile(file)
            return
        }
        // Folder not ready yet — arm the load-synchronized opener.
        print("🎬 Folder not ready — arming deep-link gallery open for: \(fileName)")
        pendingDeepLinkGalleryFileName = fileName
    }

    /// Called from `onChange(of: files)` once a folder listing lands. If a
    /// Photo-widget deep link is waiting for this folder and the tapped photo
    /// (or at least some media) is now present, present the full-screen
    /// slideshow at the tapped photo and disarm.
    private func openPendingDeepLinkGalleryIfReady() {
        guard let fileName = pendingDeepLinkGalleryFileName else { return }
        guard !showingMediaGallery else { pendingDeepLinkGalleryFileName = nil; return }
        let hasMedia = filteredFiles.contains { !$0.isDir && isMediaFile($0.name) }
        guard hasMedia else { return }  // keep waiting until media is listed
        pendingDeepLinkGalleryFileName = nil
        if let file = files.first(where: { $0.name == fileName }) {
            print("🎬 Folder loaded — opening deep-link media gallery at: \(file.name)")
            openMediaGalleryForFile(file)
        } else {
            // Name didn't resolve (e.g. base64/display-name mismatch). Still
            // present the slideshow for this folder so the deep link lands on
            // the gallery rather than the bare folder; index falls back to 0.
            print("🎬 Folder loaded but \(fileName) not matched — opening gallery at start")
            openMediaGalleryForFile(RemoteFile(path: filePath(for: fileName), name: fileName, size: 0, mimeType: "", modTime: "", isDir: false))
        }
    }

    /// Build a best-effort remote file path for a bare file name in the
    /// current folder (used only for the unmatched-name fallback above).
    private func filePath(for fileName: String) -> String {
        path.path == "/" ? "/\(fileName)" : "\(path.path)/\(fileName)"
    }

    private func handleOpenPublicLink(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let filePath = userInfo["path"] as? String else { return }
        print("🔗 RemoteFilesView received openPublicLinkInRemoteView for path: \(filePath)")
        let fileName = (filePath as NSString).lastPathComponent
        if let file = files.first(where: { $0.name == fileName }) {
            print("🔗 Found file, opening public link dialog: \(file.name)")
            publicLinkFile = file
        } else {
            print("🔗 File not in list, creating temporary file object")
            publicLinkFile = RemoteFile(path: filePath, name: fileName, size: 0, mimeType: "", modTime: "", isDir: false)
        }
        generatedPublicLink = nil
        publicLinkError = nil
        selectedLinkExpiration = "none"
        showingPublicLinkDialog = true
    }
    #endif

    @ViewBuilder
    private var bodyWithChangeHandlers: some View {
        AnyView(bodyWithBasicLifecycle)
            .onChange(of: previewURL) { oldValue, newValue in
                if let oldURL = oldValue {
                    previewController.endPreview(for: oldURL)
                }
            }
            .onChange(of: path) { _, _ in
                selectedFiles.removeAll()
                isSelectionMode = false
                cachedFilteredFiles = []
                // Bug B (build-867): no scroll anchor to reset — navigating to
                // a new folder rebuilds the listing, and SwiftUI scrolls a
                // fresh set of `\.path` identities to the top on its own.
                isFavorited = FavoritesManager.shared.isFavorited(remoteName: remote, path: path.path)
                loadFiles(refresh: true)
            }
            .onChange(of: files) { _, newFiles in
                // Don't immediately show raw unsorted files — wait for the background
                // sort to complete so the list doesn't flash unsorted/unfiltered state.
                // The loading spinner stays visible via initialSortPending until the
                // first sort finishes.
                if cachedFilteredFiles.isEmpty && !newFiles.isEmpty {
                    initialSortPending = true
                }
                updateCachedFilteredFiles()

                #if os(iOS)
                // Photo-widget / FPE media-gallery deep link waiting for this
                // folder's listing: open the slideshow now that files (and
                // their filter pass) are available.
                openPendingDeepLinkGalleryIfReady()
                #endif

                // Check for pending media restoration when files load
                if audioPlaybackManager.pendingRestoration,
                   let context = audioPlaybackManager.nowPlayingContext,
                   context.remoteName == remote,
                   !newFiles.isEmpty,
                   !showingMediaGallery {
                    // Check if we're at the right path
                    let contextPath = context.remotePath ?? "/"
                    if path.path == contextPath || path.path == "/" + contextPath {
                        print("🎵 [RemoteFilesView:\(remote)] Files loaded with pending restoration, restoring gallery")
                        rebuildMediaGalleryAndShow(atIndex: context.mediaIndex)
                        audioPlaybackManager.markRestorationComplete()
                    } else {
                        print("🎵 [RemoteFilesView:\(remote)] Pending restoration but path mismatch: current=\(path.path), expected=\(contextPath)")
                    }
                }
            }
            .onChange(of: sortOrder) { _, _ in
                updateCachedFilteredFiles()
            }
            .onChange(of: sortAscending) { _, _ in
                updateCachedFilteredFiles()
            }
            .onChange(of: showHiddenFiles) { _, _ in
                updateCachedFilteredFiles()
            }
            .onChange(of: decodeBase64Names) { _, _ in
                updateCachedFilteredFiles()
            }
            .onChange(of: searchResults) { _, _ in
                updateCachedFilteredFiles()
            }
            .onChange(of: searchText) { _, newValue in
                handleSearchTextChange(newValue)
            }
            .onChange(of: audioPlaybackManager.pendingRestoration) { _, isPending in
                // When pendingRestoration becomes true, check if we should restore the gallery
                guard isPending else { return }
                guard let context = audioPlaybackManager.nowPlayingContext else { return }
                guard context.remoteName == remote else { return }
                guard !showingMediaGallery else {
                    print("🎵 [RemoteFilesView:\(remote)] Gallery already showing, marking restoration complete")
                    audioPlaybackManager.markRestorationComplete()
                    return
                }

                print("🎵 [RemoteFilesView:\(remote)] pendingRestoration became true, checking path")
                let contextPath = context.remotePath ?? "/"
                let targetPath = URL.remotePath(contextPath)

                if path != targetPath {
                    print("🎵 [RemoteFilesView:\(remote)] Navigating to restoration path: \(contextPath)")
                    path = targetPath
                    // Files will reload, and onChange(of: files) will handle opening the gallery
                } else if !filteredFiles.isEmpty {
                    // Already at correct path and files loaded - open gallery now
                    print("🎵 [RemoteFilesView:\(remote)] Already at correct path with files, opening gallery")
                    rebuildMediaGalleryAndShow(atIndex: context.mediaIndex)
                    audioPlaybackManager.markRestorationComplete()
                }
                // If files aren't loaded yet, onChange(of: files) will handle it
            }
    }

    @ViewBuilder
    private var bodyWithBasicLifecycle: some View {
        baseBody
            .onReceive(FavoritesManager.shared.objectWillChange) { _ in
                let newValue = FavoritesManager.shared.isFavorited(remoteName: remote, path: path.path)
                if isFavorited != newValue {
                    isFavorited = newValue
                }
            }
            #if DEBUG
            .onReceive(NotificationCenter.default.publisher(for: Self.testCommandName)) { note in
                handleTestCommand(note)
            }
            #endif
            .onAppear {
                isFavorited = FavoritesManager.shared.isFavorited(remoteName: remote, path: path.path)

                if let pendingPath = navigationManager.getAndClearPath(for: remote) {
                    path = pendingPath
                }

                // Check for pending media restoration and navigate to correct path if needed
                if audioPlaybackManager.pendingRestoration,
                   let context = audioPlaybackManager.nowPlayingContext,
                   context.remoteName == remote {
                    let contextPath = context.remotePath ?? "/"
                    let targetPath = URL.remotePath(contextPath)
                    if path != targetPath {
                        print("🎵 [RemoteFilesView:\(remote)] onAppear: Navigating to restoration path: \(contextPath)")
                        path = targetPath
                    }
                }

                loadFiles(refresh: true)

                // Screenshot automation: the "search" scene seeds `searchText`
                // ("Sea"); fire the recursive search once so the results
                // populate without hand-driving the search field.
                if EnterSpaceScreenshotMode.isActive,
                   EnterSpaceScreenshotMode.scene == "search",
                   !searchText.isEmpty {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        isSearching = true
                        cachedFilteredFiles = []
                        performRecursiveSearch(searchText: searchText)
                    }
                }
            }
            .onDisappear {
                previewController.cleanupAllPreviews()
                searchDebounceTask?.cancel()
                currentSearchTask?.cancel()
            }
            .onChange(of: files) { _, newFiles in
                guard !didAutoOpen, let targetFile = autoOpenFile, !newFiles.isEmpty else { return }
                didAutoOpen = true
                if let file = newFiles.first(where: { $0.name == targetFile }) {
                    // Small delay to let filteredFiles compute
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        openMediaGalleryForFile(file)
                    }
                }
            }
    }

    private func handleSearchTextChange(_ newValue: String) {
        if isProgrammaticSearchClear {
            return
        }
        if newValue.isEmpty {
            searchResults = []; searchTruncated = false; searchOverflowStore?.close(); searchOverflowStore = nil
            isSearching = false
            searchDebounceTask?.cancel()
            currentSearchTask?.cancel()
            updateCachedFilteredFiles()
            return
        }
        searchDebounceTask?.cancel()
        searchDebounceTask = Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if enableRecursiveSearch {
                    isSearching = true
                    cachedFilteredFiles = []
                    performRecursiveSearch(searchText: newValue)
                } else {
                    updateCachedFilteredFiles()
                }
            }
        }
    }


    
    private var filesList: some View {
        // Bug B (build-867 DEVICE FIX): scroll position is preserved by NOT
        // reassigning the listing on a visibly-equal refresh — the `ForEach`
        // is keyed by the stable `\.path` id, so SwiftUI diffs in place and
        // keeps the ScrollView's offset. The build-865 programmatic re-anchor
        // (`proxy.scrollTo` driven by continuously-tracked visible rows) was
        // removed: on device it re-applied during user scrolling and yanked
        // the list back to the top, taking open context / ••• menus with it.
        // The ScrollViewReader is retained only as a stable container; its
        // proxy is intentionally unused now that nothing scrolls programmatically.
        ScrollViewReader { _ in
            ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(filteredFiles, id: \.path) { file in
                    fileRow(file)
                        .id(file.path)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .background(selectedFiles.contains(file.path) && isSelectionMode ? Color.accentColor.opacity(0.15) : Color.clear)
                        .dragSelectItem(id: file.path, active: isSelectionMode)
                        .contentShape(Rectangle())
                        // Bug B (build-867 DEVICE FIX): the build-865 anchor
                        // (onAppear/onDisappear tracking `firstVisiblePath` to
                        // drive a `proxy.scrollTo`) was FIGHTING the user on
                        // device. The tracking mutated on every row that scrolled
                        // in/out, and the re-scroll re-applied on every listing
                        // change — so plain scrolling down snapped the list (and
                        // any open ••• / context menu) back to the top, making
                        // the menus unusable. The anchor tracking is GONE: with
                        // the `ForEach` keyed by the stable `\.path` id and the
                        // `listingsVisiblyEqual` / `files == allFiles` guards
                        // suppressing reassignment on equal refreshes, SwiftUI
                        // diffs in place and preserves the user's scroll offset
                        // naturally. User scroll is now authoritative; nothing
                        // re-scrolls in response to it.
                        #if os(macOS)
                        .gesture(
                            TapGesture(count: 2)
                                .onEnded {
                                    // Double-click in multi-select mode: QuickLook preview
                                    if isSelectionMode {
                                        previewFile(file)
                                    } else {
                                        // Double-click in normal mode: same as single click (navigate/preview)
                                        handleFileTap(file)
                                    }
                                }
                                .exclusively(before: TapGesture()
                                    .onEnded {
                                        // Single-click: depends on mode and modifiers
                                        handleSingleClick(file: file)
                                    }
                                )
                        )
                        #else
                        .onTapGesture {
                            if isSelectionMode {
                                toggleFileSelection(file)
                            } else {
                                handleFileTap(file)
                            }
                        }
                        // NOTE: do NOT attach an `.onLongPressGesture` here on
                        // iOS. A long-press is exactly the gesture that opens
                        // SwiftUI's `.contextMenu`; a competing
                        // `.onLongPressGesture` that flipped `isSelectionMode`
                        // won the race on every long-press, leaving the
                        // context-menu body empty (it's gated on
                        // `!isSelectionMode`) — so "Keep Offline" / "Sync to
                        // Watch" were UNREACHABLE on device (QA round-5 #1/#2).
                        // Multi-select is entered via the "Select" toolbar
                        // button instead; the long-press is reserved for the
                        // context menu, the standard iOS affordance.
                        #endif
                        .contextMenu {
                            if !isSelectionMode {
                                // Rebuilt only when what it SHOWS changes. The screen redraws constantly
                                // (progress from pins, the watch sync, playback…), and every redraw used to
                                // rebuild an open menu, which snaps it back to its first item.
                                StableMenuContent(key: rowMenuKey(file), content: rowMenuBody(file)).equatable()
                            }
                        }

                    Divider()
                        .padding(.leading, 46)
                }

                // Footer that pages in disk-spilled overflow search
                // results — when the recursive walker accumulates more
                // than `maxSearchResults` matches the surplus goes to an
                // encrypted on-disk list. Showing this row keeps those
                // matches reachable on demand.
                if searchTruncated && !searchText.isEmpty {
                    let overflowTotal = searchOverflowStore?.count() ?? 0
                    if overflowTotal > 0 {
                        HStack {
                            Spacer()
                            Button {
                                loadMoreSearchOverflow()
                            } label: {
                                Label("Show \(min(overflowTotal, 5_000)) more results", systemImage: "tray.and.arrow.down")
                                    .font(.caption)
                            }
                            .padding(.vertical, 12)
                            Spacer()
                        }
                    }
                }
            }
            // Hold the selection circle ~1s, then sweep down/up to mark every row
            // the finger passes; the list scrolls itself near the top/bottom edge.
            // Attached to the CONTENT (the LazyVStack), not the ScrollView.
            .dragSelectContainer(
                enabled: isSelectionMode,
                store: dragSelectStore,
                orderedIDs: { filteredFiles.map(\.path) },
                selection: { selectedFiles },
                setSelection: { selectedFiles = $0 },
                canStart: { point, _ in point.x < 64 }
            )
        }
        .refreshable {
            if !isSelectionMode {
                loadFiles(refresh: true)
            }
        }
        .onDrop(of: [
            // File URLs and generic types
            UTType.fileURL, UTType.url, UTType.item, UTType.data, UTType.content,
            // Images
            UTType.image, UTType.jpeg, UTType.png, UTType.gif, UTType.heic, UTType.heif,
            UTType.tiff, UTType.bmp, UTType.webP, UTType.svg, UTType.rawImage, UTType.ico,
            // Documents
            UTType.pdf, UTType.plainText, UTType.rtf, UTType.html, UTType.xml, UTType.json,
            UTType.yaml, UTType.sourceCode, UTType.script, UTType.shellScript,
            // Audio
            UTType.audio, UTType.mp3, UTType.mpeg4Audio, UTType.wav, UTType.aiff, UTType.midi,
            // Video
            UTType.movie, UTType.video, UTType.mpeg4Movie, UTType.quickTimeMovie, UTType.mpeg,
            // Archives
            UTType.archive, UTType.zip, UTType.gzip, UTType.bz2,
            // Folders
            UTType.folder, UTType.directory,
            // Office documents
            UTType.spreadsheet, UTType.presentation,
            // Other
            UTType.epub, UTType.log, UTType.vCard, UTType.calendarEvent
        ], isTargeted: nil) { providers, _ in
            print("📥 DROP DETECTED ON LIST - \(providers.count) items")
            handleDropProviders(providers)
            return true
        }
        // Bug B (build-867 DEVICE FIX): the build-865 re-anchor
        // `proxy.scrollTo` on every `filteredFiles` change has been REMOVED.
        // It was the mechanism that fought the user: because the anchor was
        // continuously re-captured during scrolling, a refresh (or any body
        // pass that touched the path sequence) yanked the list back to the
        // tracked row at `.top`, discarding the user's real offset and
        // collapsing open menus. Scroll preservation across a genuine refresh
        // is now handled entirely by NOT reassigning the listing when it is
        // visibly equal (see `listingsVisiblyEqual` + the `files == allFiles`
        // guard): SwiftUI keeps the ScrollView's offset because the stable
        // `\.path` identities are unchanged. No programmatic scroll ever fires
        // in response to user-driven scrolling.
        } // ScrollViewReader
    }

    @ViewBuilder
    private func fileRow(_ file: RemoteFile) -> some View {
        HStack {
            if isSelectionMode {
                Button {
                    toggleFileSelection(file)
                } label: {
                    Image(systemName: selectedFiles.contains(file.path) ? "checkmark.circle.fill" : "circle")
                        .foregroundColor(selectedFiles.contains(file.path) ? .accentColor : .secondary)
                }
                .buttonStyle(.plain)
            }

            HStack {
                Image(systemName: file.isDir ? "folder.fill" : iconForFile(file.name))
                    .foregroundColor(file.isDir ? .blue : .gray)
                    .frame(width: 30)

                VStack(alignment: .leading, spacing: 2) {
                    Text(displayName(for: file))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    HStack {
                        Text(formatDate(file.modTime))
                            .font(.caption)
                            .foregroundColor(.secondary)

                        if !file.isDir {
                            Text("• \(formatFileSize(file.size))")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                Spacer()

                // Offline status for this row. While the pin covering this
                // item is actively downloading, show a DETERMINATE inline
                // progress indicator (% + bytes-style fraction) so "Keep
                // Offline" is visibly doing work — the build-853 report was
                // "pinning does nothing" because the only feedback was a
                // static badge that appeared after the whole download
                // finished. Once up to date, fall back to the green badge.
                if let pin = offlinePinManager.pinCovering(remote: remote, path: file.path) {
                    if offlinePinManager.syncingPinIds.contains(pin.id) {
                        let progress = offlinePinManager.syncProgressByPin[pin.id]
                        HStack(spacing: 4) {
                            if let progress, progress.total > 0 {
                                ProgressView(value: progress.fraction)
                                    .progressViewStyle(.linear)
                                    .frame(width: 56)
                                Text("\(Int(progress.fraction * 100))%")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                                    .accessibilityLabel("Downloading offline copy, \(Int(progress.fraction * 100)) percent")
                            } else {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Downloading…")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .accessibilityLabel("Starting offline download")
                            }
                        }
                    } else {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.caption)
                            .foregroundColor(.green)
                            .help("Available offline")
                            .accessibilityLabel("Available offline")
                    }
                }
            }
            .opacity(isSelectionMode && selectedFiles.contains(file.path) ? 0.7 : 1.0)
            .onDrag {
                print("🎯 DRAG STARTED - \(file.name)")

                if selectedFiles.contains(file.path) && selectedFiles.count > 1 {
                    let selectedFilesList = filteredFiles.filter { selectedFiles.contains($0.path) }
                    return createMultiFileProvider(files: selectedFilesList)
                }

                let typeIdentifier: String
                if file.isDir {
                    typeIdentifier = UTType.folder.identifier
                } else if let utType = UTType(filenameExtension: (file.name as NSString).pathExtension) {
                    typeIdentifier = utType.identifier
                } else {
                    typeIdentifier = UTType.data.identifier
                }

                let provider = NSItemProvider()
                provider.suggestedName = RemoteFilesLogic.dragSuggestedName(displayName: displayName(for: file), isDir: file.isDir)
                let capturedRemote = self.remote
                let rcBaseURL = Rclone.getInstance().appRcUrl
                let password = Rclone.getInstance().sharedPassword
                // Fidelity order = registration order. The real file MUST come
                // first: the internal payload's UTType(exportedAs:) conforms to
                // public.data by default, and SwiftUI's drag bridge drops the
                // .ownProcess visibility — so when the payload was registered
                // first, Finder saved the ~110-byte internal JSON as "the file"
                // and never requested the actual download.
                provider.registerFileRepresentation(forTypeIdentifier: typeIdentifier, fileOptions: [], visibility: .all) { completion in
                    return Self.deferredFileDownload(remote: capturedRemote, file: file, rcBaseURL: rcBaseURL, password: password, completion: completion)
                }
                registerInternalDragPayload(on: provider, files: [file])
                return provider
            }
        }
        // Folder rows accept internal drags as a server-side move (or a copy
        // when the drag came from another remote's window). Plain-file rows
        // and external drops are rejected by the delegate and flow to the
        // list-level handler as before.
        .onDrop(of: [Self.internalDragUTType], delegate: InternalMoveDropDelegate(
            isEligible: file.isDir,
            onPerform: { providers in
                handleInternalDrop(providers, intoDirPath: file.path)
            }
        ))
    }

    /// Remote type when this remote supports file-request links (S3-compatible,
    /// Dropbox, pCloud) — nil otherwise.
    private var fileRequestRemoteType: String? {
        guard let type = rcloneManager.remotes.first(where: { $0.name == remote })?.type,
              FileRequestService.supportsFileRequests(remoteType: type) else { return nil }
        return type
    }

    private func presentRequestFiles(folderPath: String) {
        guard let type = fileRequestRemoteType else { return }
        let trimmed = folderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        requestFilesTarget = RequestFilesTarget(remoteName: remote, remoteType: type, folderPath: trimmed)
    }

    /// "Open In…": download a working copy, hand it to another app, and upload
    /// every save back to the remote (see ExternalEditManager).
    @ViewBuilder
    private func openInMenu(for file: RemoteFile) -> some View {
        #if os(macOS)
        Menu {
            Button("Default App") { openExternally(file, app: nil) }
            Divider()
            ForEach(ExternalAppOpener.applications(for: file.name)) { app in
                Button(app.name) { openExternally(file, app: app.url) }
            }
            Divider()
            Button("Other…") {
                if let app = ExternalAppOpener.chooseApplication() { openExternally(file, app: app) }
            }
        } label: {
            Label("Open In…", systemImage: "arrow.up.forward.app")
        }
        #else
        Button {
            openExternally(file, app: nil)
        } label: {
            Label("Open In…", systemImage: "arrow.up.forward.app")
        }
        #endif
    }

    private func openExternally(_ file: RemoteFile, app: URL?) {
        let remote = remote
        Task { @MainActor in
            await ExternalEditManager.shared.open(remote: remote, file: file) { url in
                #if os(macOS)
                ExternalAppOpener.open(url, with: app)
                #else
                ExternalAppOpener.presentOpenIn(for: url)
                #endif
            }
            if let message = ExternalEditManager.shared.errorMessage {
                ExternalEditManager.shared.errorMessage = nil
                errorMessage = message
                showingAlert = true
            }
        }
    }

    @ViewBuilder
    private func fileContextMenu(_ file: RemoteFile) -> some View {
        // For HTML files, only show Open in Browser (no Preview)
        if !file.isDir && isHTMLFile(file.name) {
            Button {
                openInBrowser(file: file)
            } label: {
                Label("Open in Browser", systemImage: "globe")
            }
        } else if !file.isDir && isSWFFile(file.name) {
            // SWF files: Ruffle player is primary, Quick Look is secondary
            Button {
                openSWFPreview(file)
            } label: {
                Label("View Flash Media", systemImage: "play.display")
            }

            Button {
                previewFile(file)
            } label: {
                Label("Quick Look", systemImage: "eye")
            }
        } else if !file.isDir && isRemoteMediaFile(file.name) {
            // Media files: Open in Gallery is primary, Quick Look is secondary
            Button {
                openMediaGalleryForFile(file)
            } label: {
                Label("Open in Gallery", systemImage: "photo.on.rectangle")
            }

            Button {
                previewFile(file)
            } label: {
                Label("Quick Look", systemImage: "eye")
            }
        } else if !file.isDir && CBZGalleryOpener.isSupportedComicArchive(file.name) {
            // Comic archive: extract + open as Media Gallery session.
            Button {
                openCBZGallery(file)
            } label: {
                Label("Open as Comic", systemImage: "book.pages")
            }

            Button {
                previewFile(file)
            } label: {
                Label("Quick Look", systemImage: "eye")
            }
        } else {
            Button {
                previewFile(file)
            } label: {
                Label("Quick Look", systemImage: "eye")
            }
        }

        // Ephemeral gallery entry — folder-only now. For media files this
        // used to be a second "Open in Media Gallery" button right next to
        // the "Open in Gallery" button above, which was confusing in the
        // search-result context menu. Removed for media files; "Open in
        // Gallery" already covers that case via the same MediaStream
        // backend (and respects the active search-result ordering).
        if file.isDir {
            Button {
                ephemeralGalleryTarget = EphemeralMediaGallery.target(
                    forRemote: remote,
                    file: file,
                    remoteDisplayName: remoteDisplayName,
                    sortOrderRaw: sortOrder.rawValue,
                    sortAscending: sortAscending,
                    decodeBase64Names: decodeBase64Names
                )
            } label: {
                Label("Open Folder in Media Gallery",
                      systemImage: "photo.on.rectangle.angled")
            }
        }

        // Edit Text option for all non-binary, non-directory files
        if !file.isDir && !isBinaryFile(file.name) {
            Button {
                editingFile = file  // This triggers .sheet(item:)
            } label: {
                Label(PlanText.paid(String(localized: "Edit Text")), systemImage: "square.and.pencil")
            }
        }

        if !file.isDir {
            openInMenu(for: file)
        }

        Divider()

        Button {
            fileToRename = file
            renameText = displayName(for: file)
            showingRenameDialog = true
        } label: {
            Label("Rename", systemImage: "pencil")
        }

        Button {
            clipboardManager.addItems([file], from: remote, operation: .copy)
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
        }

        Button {
            clipboardManager.addItems([file], from: remote, operation: .cut)
        } label: {
            Label("Cut", systemImage: "scissors")
        }

        Button {
            duplicateFile(file)
        } label: {
            Label("Duplicate", systemImage: "plus.square.on.square")
        }

        Divider()

        // Open Enclosing Folder option for search results
        if !searchText.isEmpty && !searchResults.isEmpty {
            Button {
                openEnclosingFolder(for: file)
            } label: {
                Label("Open Enclosing Folder", systemImage: "folder")
            }
        }

        // Open in Browser option for non-HTML files and folders (HTML already shown above)
        if file.isDir || !isHTMLFile(file.name) {
            Button {
                openInBrowser(file: file)
            } label: {
                Label("Open in Browser", systemImage: "globe")
            }
        }

        #if os(macOS)
        // Folder → a new Ari Code Session rooted there. Ari reads the folder
        // through the Enter Space volume, so this needs the FSKit mount; when
        // the volume or this remote is not on it, the tap explains that
        // instead of sending Ari a path it would refuse. Shown only when an
        // app claims ari://.
        if file.isDir, AriCodeSessionHandoff.isAriInstalled {
            Button {
                openInAriCodeSession(folder: file)
            } label: {
                Label("Open in Ari Code Session", systemImage: "chevron.left.forwardslash.chevron.right")
            }
        }
        #endif

        // Keep Offline — encrypted local mirror kept fresh by
        // OfflinePinManager. Works for a single FILE or a whole folder (the
        // mirror engine downloads just the one file when the pin is a file).
        // Unpinning purges the mirror.
        if offlinePinManager.isPinned(remote: remote, path: file.path) {
            Button {
                if let pin = offlinePinManager.pins.first(where: {
                    $0.remote == remote && $0.path == OfflinePin.normalize(file.path)
                }) {
                    offlinePinManager.unpin(id: pin.id)
                }
            } label: {
                Label("Remove Offline Copy", systemImage: "pin.slash")
            }
        } else {
            Button {
                OfflinePinManager.tapLogger.notice("👆 'Keep Offline' tapped remote=\(LogRedaction.text(remote), privacy: .public) path=\(LogRedaction.name(file.path), privacy: .public)")
                let created = offlinePinManager.pin(remote: remote, path: file.path)
                if created == nil {
                    OfflinePinManager.tapLogger.error("⛔️ 'Keep Offline' produced no pin — surfacing lastPinError to user")
                    if let reason = offlinePinManager.lastPinError {
                        errorMessage = reason
                        showingAlert = true
                    }
                }
            } label: {
                Label(PlanText.paid(String(localized: "Keep Offline")), systemImage: "arrow.down.circle")
            }
        }

        // Folder-only actions (Sync to Watch / Create Encrypted Remote / folder
        // Time Portal).
        if file.isDir {
            // Sync to Watch — transcoded, encrypted copies of this
            // folder's media published to the user's private iCloud for
            // the watch app. Rides on the Keep Offline mirror (pins the
            // folder first when needed) so nothing downloads twice.
            // iOS ONLY: macOS/tvOS cannot drive an Apple Watch, so no
            // Sync-to-Watch UI exists there (user policy).
            #if os(iOS)
            if watchSyncManager.isSelected(remote: remote, path: file.path) {
                Button {
                    watchSyncManager.removeFromWatch(remote: remote, path: file.path)
                } label: {
                    Label("Remove from Watch", systemImage: "applewatch.slash")
                }
            } else {
                Button {
                    // build-854 #3: PROMPT for which media types to sync
                    // (photos / videos / audio / all) before creating the
                    // selection, instead of silently syncing everything.
                    watchSyncPromptTarget = WatchSyncPromptTarget(remote: remote, path: file.path, folderName: file.name)
                } label: {
                    Label(PlanText.paid(String(localized: "Sync to Watch")), systemImage: "applewatch")
                }
            }
            #endif

            Button {
                showCreateEncryptedRemote(for: file)
            } label: {
                Label("Create Encrypted Remote", systemImage: "lock.shield")
            }

            // Ask someone to SEND files into this folder (S3/Dropbox/pCloud).
            if fileRequestRemoteType != nil {
                Button {
                    presentRequestFiles(folderPath: file.path)
                } label: {
                    Label(PlanText.paid(String(localized: "Request Files Here…")), systemImage: "square.and.arrow.down.on.square")
                }
            }

            // Time Portal for folders (only if versioning/backup is available)
            let folderPath = path.path == "/" ? file.name : "\(path.path)/\(file.name)"
            if isTimePortalAvailable(forFolder: folderPath) {
                Button {
                    timePortalFolderPath = folderPath.hasPrefix("/") ? String(folderPath.dropFirst()) : folderPath
                    showingTimePortal = true
                } label: {
                    Label(PlanText.paid(String(localized: "Time Portal")), systemImage: "clock.arrow.circlepath")
                }
            }
        }

        // Time Portal option for files (show versions)
        if !file.isDir {
            Button {
                selectedFileForVersions = file
                showingFileVersions = true
            } label: {
                Label(PlanText.paid(String(localized: "Time Portal")), systemImage: "clock.arrow.circlepath")
            }
        }

        Divider()

        Button {
            let fullPath = (path.path as NSString).appendingPathComponent(file.name)
            fileInfoTarget = FileInfoTarget.forRemoteFile(file, remote: remote, fullPath: fullPath)
        } label: {
            Label("Get Info", systemImage: "info.circle")
        }

        // Only show Share Public Link if the remote supports LinkSharing
        if rcloneManager.supportsLinkSharing(remoteName: remote) {
            Button {
                publicLinkFile = file
                generatedPublicLink = nil
                publicLinkError = nil
                selectedLinkExpiration = "none"
                showingPublicLinkDialog = true
            } label: {
                Label(PlanText.paid(String(localized: "Share Public Link")), systemImage: "link")
            }
        }

        // Secure Drop - encrypted sharing
        Button {
            secureDropFile = file
            showingSecureDrop = true
        } label: {
            Label(PlanText.paid(String(localized: "Secure Drop")), systemImage: "lock.shield.fill")
        }

        Divider()

        Button {
            filesToDelete = [file]
            showingDeleteConfirmation = true
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }
    
    private func loadFiles(refresh: Bool = false) {
        // IMPORTANT: do NOT clear `files` on a refresh.
        //
        // Blanking the array used to flip the container gate in `viewContent`
        // (`files.isEmpty && isLoading`) over to the "Loading files…"
        // ProgressView, which TEARS DOWN the `filesList` ScrollView. When the
        // (often identical) listing came back a fresh ScrollView was built and
        // SwiftUI reset the scroll offset to the top. Any background-driven
        // refresh — a completed transfer/offline-pin/watch-sync op re-posting
        // `FileCopyOperationsCompleted`, an observed-object republish, or a
        // navigation re-entry — therefore snapped the user back to the top of
        // the list every couple of seconds.
        //
        // Instead we keep the current rows mounted. The completion handler
        // assigns the new array; because `RemoteFile` is `Equatable` and the
        // `ForEach` is keyed by the stable `\.path` id, SwiftUI diffs in place:
        // unchanged rows keep their identity (and the ScrollView keeps its
        // offset), only added/removed/changed rows animate. An identical
        // listing produces an equal array, so `onChange(of: files)` doesn't
        // even fire. The loading spinner is reserved for the genuine
        // first-load case where `files` is still empty.
        //
        // The ONE case where we still clear is a genuine folder navigation:
        // the rows on screen belong to a *different* folder, so leaving them
        // mounted would briefly show the wrong listing. We detect that by
        // comparing the destination `path` against `loadedPath` (the folder the
        // current rows came from). A same-path refresh keeps the rows; a
        // cross-path navigation blanks them and shows the spinner as before.
        let isSameFolderBackgroundRefresh = refresh && loadedPath == path && !files.isEmpty
        if refresh, let loadedPath, loadedPath != path {
            files = []
        }

        // For a same-folder background refresh (FileCopyOperationsCompleted,
        // re-entry) DON'T toggle `isLoading` — the inline spinner overlay it
        // drives (and any body invalidation it causes) can re-anchor an OPEN
        // ellipsis/context menu and bounce the scroll. The rows stay mounted
        // and the equality-guarded assignment below republishes only on a real
        // change, so there's nothing to spin for.
        if !isSameFolderBackgroundRefresh {
            isLoading = true
        }

        // Capture the path at load start so we can discard stale results if the
        // user navigates away before this load completes. We intentionally do NOT
        // guard on isLoading here — that pattern blocked new loads while the previous
        // one was in-flight, causing the app to appear frozen on encrypted remotes
        // where a list can take several seconds (the old load's completion would then
        // dump the wrong folder's files onto the new view).
        let expectedPath = path
        loadFilesWithRetry(remote: remote, path: path, expectedPath: expectedPath, retriesLeft: 2)
    }

    /// Loads files with automatic retry on transient RC server errors.
    /// Retries up to `retriesLeft` times with a 1-second delay between attempts.
    private func loadFilesWithRetry(remote: String, path: URL?, expectedPath: URL?, retriesLeft: Int) {
        RemoteFiles.load(remote: remote, path: path) { error, allFiles in
            // Discard results if the user already navigated to a different folder.
            guard self.path == expectedPath else { return }

            if let error = error {
                // Retry on transient errors (server unreachable, timeout)
                if retriesLeft > 0 {
                    print("⚠️ [RemoteFilesView] Load failed, retrying (\(retriesLeft) left): \(error.localizedDescription)")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        self.loadFilesWithRetry(remote: remote, path: path, expectedPath: expectedPath, retriesLeft: retriesLeft - 1)
                    }
                    return
                }
                // Remote unreachable: fall back to the encrypted offline
                // mirror when a "Keep Offline" pin covers this folder, so
                // pinned content stays browsable with no connection.
                if let offlineFiles = OfflinePinManager.shared.offlineListing(
                    remote: remote, folderPath: expectedPath?.path ?? "/") {
                    print("📴 [RemoteFilesView] Remote unreachable — serving offline mirror for \(expectedPath?.path ?? "/") (\(offlineFiles.count) items)")
                    self.isLoading = false
                    self.isShowingOfflineSnapshot = true
                    self.files = offlineFiles
                    self.loadedPath = expectedPath
                    return
                }
                self.isLoading = false
                self.errorMessage = error.localizedDescription
                self.showingAlert = true
                return
            }
            if self.isLoading { self.isLoading = false }
            if self.isShowingOfflineSnapshot { self.isShowingOfflineSnapshot = false }
            // Only republish when the listing actually changed. A background
            // refresh (FileCopyOperationsCompleted / re-entry) usually returns
            // an IDENTICAL listing; reassigning `files` anyway invalidated the
            // body, which re-evaluated every row's `.contextMenu` closure and
            // re-anchored the ScrollView — dismissing an OPEN ellipsis/context
            // menu and snapping the scroll to the top every couple of seconds
            // (build-855 fixed the list teardown; this fixes the menu/scroll
            // reset on equal refreshes). Skip the assignment when the array is
            // value-equal AND we're refreshing the same folder.
            //
            // Bug B instrumentation: log whether this guard actually HELD. If
            // it ever logs "changed" on a steady folder, rclone is returning
            // jittery modTime/size and the deeper guard below (value-stable
            // cachedFilteredFiles) is what saves scroll/menu.
            if self.files == allFiles && self.loadedPath == expectedPath {
                Self.refreshLog.debug("✅ loadFiles equal-refresh — files unchanged, no reassign")
                // No-op: identical same-folder refresh, keep menu + scroll.
            } else {
                Self.refreshLog.notice("🔁 loadFiles — files DIFFER (\(self.files.count) → \(allFiles.count)) on \(LogRedaction.name(expectedPath?.path ?? "/"), privacy: .public); reassigning")
                self.files = allFiles
            }
            if self.loadedPath != expectedPath { self.loadedPath = expectedPath }

            // Auto-open an index.html-style file when a folder contains
            // one — mirrors how web servers serve a directory request.
            // Trigger once per (view-instance, path) so back-nav out of
            // the WebView doesn't re-bounce the user into HTML.
            self.maybeAutoOpenIndexFile(in: allFiles)
        }
    }

    private func findIndexFile(in allFiles: [RemoteFile]) -> RemoteFile? {
        RemoteFilesLogic.indexFile(in: allFiles)
    }

    /// If the freshly-loaded folder contains a directory-index file and
    /// we haven't auto-opened one for this path yet, fire openInBrowser
    /// against it. Gated on the `autoOpenIndexHtml` preference so users
    /// who'd rather see the file listing can turn it off from the
    /// file-browser menu.
    private func maybeAutoOpenIndexFile(in allFiles: [RemoteFile]) {
        guard autoOpenIndexHtml else { return }
        let folderKey = path
        guard !autoOpenedIndexPaths.contains(folderKey) else { return }
        guard let indexFile = findIndexFile(in: allFiles) else { return }
        autoOpenedIndexPaths.insert(folderKey)
        // Async hop so the file list renders first — the WebView sheet
        // then animates in over the populated folder rather than over
        // the loading spinner, which feels less jarring.
        DispatchQueue.main.async {
            self.openInBrowser(file: indexFile)
        }
    }

    // Pagination removed - all files loaded at once
    
    private func handleFileTap(_ file: RemoteFile) {
        if file.isDir {
            let newPath = path.appendingRemotePathComponent(file.name)
            path = newPath
        } else if isHTMLFile(file.name) || MarkdownRenderer.isMarkdown(file.name) {
            // HTML and Markdown files open in the browser by default.
            // Markdown is rendered to HTML inside `openInBrowser` so
            // users see formatted content instead of raw text — same
            // behavior as the code editor's preview button.
            openInBrowser(file: file)
        } else if isSWFFile(file.name) {
            // SWF files open in Ruffle player by default
            openSWFPreview(file)
        } else if CBZGalleryOpener.isSupportedComicArchive(file.name) {
            // Comic archives (.cbz) extract to a temp folder and open as a
            // Media Gallery session — pages display in natural reading
            // order via the gallery's `orderedFileNames` mechanism.
            openCBZGallery(file)
        } else if isRemoteMediaFile(file.name) {
            // Media files open in the MediaStream gallery — including from
            // search results. `openMediaGalleryForFile` builds the gallery's
            // item list from `filteredFiles`, which IS the search-result
            // list while a search is active, so the gallery preserves the
            // exact order the user is looking at.
            openMediaGalleryForFile(file)
        } else {
            // Non-media files use QuickLook preview
            previewFile(file)
        }
    }
    
    
    private func previewFile(_ file: RemoteFile) {
        // Offline-snapshot mode: the remote is unreachable, so serve the
        // preview straight from the encrypted mirror. The decrypted temp
        // file is registered with the preview lifecycle and deleted when
        // the QuickLook closes — same contract as online previews.
        if isShowingOfflineSnapshot {
            previewFileFromOfflineMirror(file)
            return
        }
        Task {
            do {
                previewController.setup(files: [file], remote: remote)
                let url = try await previewController.downloadFile(at: 0)
                await MainActor.run {
                    previewURL = url
                    // Lazy Spotlight content upgrade: the file's plaintext
                    // bytes are local now — index what's inside it.
                    if let url {
                        SpotlightIndexManager.shared.noteFileAccessed(
                            remote: remote, path: file.path, localFileURL: url)
                    }
                }
            } catch {
                // Online download failed mid-session — if the file has an
                // offline copy, use it instead of failing the preview.
                if OfflinePinManager.shared.hasOfflineCopy(remote: remote, filePath: file.path) {
                    previewLog.notice("↩️ preview falling back to offline mirror: \(LogRedaction.name(file.path), privacy: .public)")
                    await MainActor.run { previewFileFromOfflineMirror(file) }
                    return
                }
                print("❌ Failed to download file for preview: \(error)")
                previewLog.error("""
                    ❌ preview threw remote=\(LogRedaction.text(remote), privacy: .public) \
                    path=\(LogRedaction.name(file.path), privacy: .public): \(LogRedaction.text(String(describing: error)), privacy: .public)
                    """)
            }
        }
    }

    /// Decrypt a pinned file from the offline mirror into a temp URL and
    /// hand it to QuickLook.
    private func previewFileFromOfflineMirror(_ file: RemoteFile) {
        do {
            let url = try OfflinePinManager.shared.decryptedTempFile(remote: remote, filePath: file.path)
            previewController.startPreview(for: url)
            previewURL = url
            SpotlightIndexManager.shared.noteFileAccessed(
                remote: remote, path: file.path, localFileURL: url)
        } catch {
            errorMessage = String(localized: "No offline copy available for \(file.name).")
            showingAlert = true
        }
    }
    
    

    
    // MARK: - File Selection Methods
    
    /// Shift-click: add everything between the anchor and `file` (in the order shown) to the selection.
    private func extendSelection(to file: RemoteFile) {
        selectedFiles.formUnion(RemoteFilesLogic.rangeSelection(
            anchor: selectionAnchor, target: file.path, among: filteredFiles.map(\.path)))
        selectionAnchor = file.path
    }

    private func toggleFileSelection(_ file: RemoteFile) {
        selectionAnchor = file.path
        if selectedFiles.contains(file.path) {
            selectedFiles.remove(file.path)
        } else {
            selectedFiles.insert(file.path)
        }
    }

    #if os(macOS)
    private func handleSingleClick(file: RemoteFile) {
        let event = NSApp.currentEvent
        let commandPressed = event?.modifierFlags.contains(.command) ?? false
        let shiftPressed = event?.modifierFlags.contains(.shift) ?? false

        print("🖱️ Single click - Mode: \(isSelectionMode ? "multi-select" : "normal"), Command: \(commandPressed), Shift: \(shiftPressed), File: \(file.name)")

        if isSelectionMode {
            // In multi-select mode: Shift-click selects a range, any other click toggles
            if shiftPressed && !commandPressed {
                extendSelection(to: file)
            } else {
                toggleFileSelection(file)
            }
        } else {
            // Not in multi-select mode
            if commandPressed || shiftPressed {
                // Command/Shift click: enter multi-select mode and select this file
                isSelectionMode = true
                if shiftPressed && !commandPressed {
                    extendSelection(to: file)
                } else {
                    selectedFiles.insert(file.path)
                    selectionAnchor = file.path
                }
            } else {
                // Normal single click: navigate folder or preview file
                handleFileTap(file)
            }
        }
    }
    #endif
    
    // MARK: - File Management Methods
    
    private func prepareDeleteFiles() {
        filesToDelete = selectedRemoteFiles()
        showingDeleteConfirmation = true
    }
    
    private func deleteFiles() {
        guard !filesToDelete.isEmpty else { return }

        let filesToProcess = filesToDelete
        filesToDelete = []

        // Remove from selection immediately for responsive UI
        let deletedPaths = Set(filesToProcess.map(\.path))
        selectedFiles.subtract(deletedPaths)
        files.removeAll { deletedPaths.contains($0.path) }
        // Search results live outside `files`; drop them from what is on screen too.
        searchResults.removeAll { deletedPaths.contains($0.path) }
        cachedFilteredFiles.removeAll { deletedPaths.contains($0.path) }
        if selectedFiles.isEmpty {
            isSelectionMode = false
        }

        // Track each delete in FileCopyManager for progress visibility
        for file in filesToProcess {
            let operationId = FileCopyManager.shared.addPasteOperation(
                contextId: remote,
                sourcePath: file.path,
                sourceRemote: remote,
                destinationPath: "",
                destinationRemote: nil,
                fileName: "Deleting \(file.name)",
                isDirectory: file.isDir,
                totalBytes: 0 // Will be updated by progress handler
            )

            RemoteFiles.delete(remote: remote, path: file.path, progressHandler: nil) { error in
                Task { @MainActor in
                    if let error = error {
                        FileCopyManager.shared.failOperation(operationId: operationId, error: error.localizedDescription)
                    } else {
                        FileCopyManager.shared.completeOperation(operationId: operationId)
                        // Keep Spotlight in sync — drop the deleted file (or
                        // folder subtree) from the index immediately.
                        SpotlightIndexManager.shared.fileWasDeleted(remote: remote, path: file.path)
                    }
                }
            }
        }
    }
    
    private func prepareRenameFile() {
        guard selectedFiles.count == 1,
              let filePath = selectedFiles.first,
              let file = selectedRemoteFiles().first(where: { $0.path == filePath }) else { return }

        fileToRename = file
        renameText = displayName(for: file)
        showingRenameDialog = true
    }
    
    /// Bulk rename: apply the sheet's plan sequentially with the same
    /// base64/parent-path mechanics as the single rename (the
    /// `BulkRenamePlanner` helpers). One call at a time — gentle on the
    /// backend, and each success updates the listing + selection immediately
    /// so a mid-batch failure leaves an accurate view.
    private func performBulkRename(_ plan: [(file: RemoteFile, newDisplayName: String)]) {
        guard !plan.isEmpty else { return }
        isLoading = true
        Task { @MainActor in
            var failures: [String] = []
            for (file, newDisplay) in plan {
                let remoteName = BulkRenamePlanner.remoteName(
                    forNewDisplayName: newDisplay,
                    originalRawName: file.name,
                    isDir: file.isDir,
                    decodeBase64Names: decodeBase64Names
                )
                guard remoteName != file.name else { continue }
                let newPath = BulkRenamePlanner.newPath(replacingLastComponentOf: file.path, with: remoteName)
                let error: Error? = await withCheckedContinuation { cont in
                    RemoteFiles.rename(
                        srcRemote: remote,
                        srcPath: file.path,
                        dstRemote: remote,
                        dstPath: newPath
                    ) { cont.resume(returning: $0) }
                }
                if let error {
                    failures.append("\(displayName(for: file)): \(error.localizedDescription)")
                    continue
                }
                if let index = files.firstIndex(where: { $0.path == file.path }) {
                    files[index] = RemoteFile(
                        path: newPath,
                        name: remoteName,
                        size: file.size,
                        mimeType: file.mimeType,
                        modTime: file.modTime,
                        isDir: file.isDir
                    )
                }
                selectedFiles.remove(file.path)
                selectedFiles.insert(newPath)
            }
            isLoading = false
            if !failures.isEmpty {
                errorMessage = String(localized: "Failed to rename \(failures.count) of \(plan.count) items:\n")
                    + failures.prefix(5).joined(separator: "\n")
                showingAlert = true
            }
        }
    }

    private func renameFile() {
        guard let file = fileToRename, !renameText.isEmpty else { return }

        // Compute the actual remote name to use
        let remoteName: String
        if decodeBase64Names {
            remoteName = Base64FileNameHelper.remoteNameForRename(
                newDisplayName: renameText,
                originalRawName: file.name,
                isDir: file.isDir
            )
        } else {
            remoteName = renameText
        }

        guard remoteName != file.name else { return }

        isLoading = true

        // Use string manipulation instead of URL parsing - file.path is a remote path like "folder/file.txt"
        // not a URL string, so URL(string:) doesn't work correctly
        let pathComponents = file.path.split(separator: "/").map(String.init)
        let parentPath = pathComponents.count > 1 ? pathComponents.dropLast().joined(separator: "/") : ""
        let newPath = parentPath.isEmpty ? remoteName : "\(parentPath)/\(remoteName)"

        RemoteFiles.rename(
            srcRemote: remote,
            srcPath: file.path,
            dstRemote: remote,
            dstPath: newPath
        ) { error in
            DispatchQueue.main.async {
                self.isLoading = false

                if let error = error {
                    self.errorMessage = String(localized: "Failed to rename file: \(error.localizedDescription)")
                    self.showingAlert = true
                } else {
                    // Update the file in the local array
                    if let index = self.files.firstIndex(where: { $0.path == file.path }) {
                        self.files[index] = RemoteFile(
                            path: newPath,
                            name: remoteName,
                            size: file.size,
                            mimeType: file.mimeType,
                            modTime: file.modTime,
                            isDir: file.isDir
                        )
                    }

                    // Update selection
                    self.selectedFiles.remove(file.path)
                    self.selectedFiles.insert(newPath)

                    // Refresh to get the latest state
                    self.loadFiles(refresh: true)
                }

                self.fileToRename = nil
                self.renameText = ""
            }
        }
    }
    
    private func createFolder() {
        guard !newFolderName.isEmpty else { return }

        isLoading = true
        let folderName = decodeBase64Names
            ? Base64FileNameHelper.encodedName(from: newFolderName, isDir: true)
            : newFolderName
        let folderPath = path.appendingRemotePathComponent(folderName)

        RemoteFiles.mkdir(remote: remote, path: folderPath) { error in
            DispatchQueue.main.async {
                self.isLoading = false

                if let error = error {
                    self.errorMessage = String(localized: "Failed to create folder: \(error.localizedDescription)")
                    self.showingAlert = true
                } else {
                    // Refresh the file list to show the new folder
                    self.loadFiles(refresh: true)
                }

                self.newFolderName = ""
            }
        }
    }

    private func createNewFile() {
        // Trim whitespace but allow any filename including dot-prefixed files
        let trimmedName = newFileNameInput.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty else {
            errorMessage = String(localized: "Please enter a filename")
            showingAlert = true
            return
        }

        isLoading = true

        let remoteName = decodeBase64Names
            ? Base64FileNameHelper.encodedName(from: trimmedName, isDir: false)
            : trimmedName

        // Create a temporary empty file locally
        let tempDir = FileManager.default.temporaryDirectory
        let tempFileURL = tempDir.appendingPathComponent(remoteName)

        do {
            // Create empty file
            let emptyData = Data()
            try emptyData.write(to: tempFileURL)

            // Upload to remote
            let remoteFilePath = (path.path as NSString).appendingPathComponent(remoteName)
            let progress = Progress(totalUnitCount: 100)

            RemoteFiles.upload(
                remote: remote,
                path: remoteFilePath,
                source: tempFileURL,
                progress: progress
            ) { error in
                // Clean up temp file
                try? FileManager.default.removeItem(at: tempFileURL)

                DispatchQueue.main.async {
                    self.isLoading = false

                    if let error = error {
                        self.errorMessage = String(localized: "Failed to create file: \(error.localizedDescription)")
                        self.showingAlert = true
                    } else {
                        print("📄 Created new remote file: \(remoteFilePath)")
                        self.newFileNameInput = ""

                        // Refresh the file list
                        self.loadFiles(refresh: true)

                        // Offer to open in editor
                        self.newlyCreatedFilePath = remoteFilePath
                        self.showingOpenInEditorConfirmation = !PlanText.isFree
                    }
                }
            }
        } catch {
            isLoading = false
            errorMessage = String(localized: "Failed to create temporary file: \(error.localizedDescription)")
            showingAlert = true
        }

        newFileNameInput = ""
    }

    private func duplicateFile(_ file: RemoteFile) {
        isLoading = true

        // Generate duplicate name
        let originalPath = file.path
        let originalName = file.name
        let parentPath = (originalPath as NSString).deletingLastPathComponent

        // Calculate the duplicate name (append " copy" or " copy N")
        let duplicateName = generateDuplicateRemoteName(originalName: originalName, existingFiles: files)
        let destinationPath = parentPath.isEmpty ? duplicateName : "\(parentPath)/\(duplicateName)"

        print("📋 Duplicating remote \(file.isDir ? "folder" : "file"): \(originalPath) → \(destinationPath)")

        // Use RemoteFiles.copyWithStringPaths which handles both files and directories
        // This avoids URL path resolution issues with remote paths
        RemoteFiles.copyWithStringPaths(
            srcRemote: remote,
            srcPath: originalPath,
            dstRemote: remote,
            dstPath: destinationPath
        ) { error in
            DispatchQueue.main.async {
                self.isLoading = false
                if let error = error {
                    self.errorMessage = "Failed to duplicate \(file.isDir ? "folder" : "file"): \(error.localizedDescription)"
                    self.showingAlert = true
                } else {
                    print("✅ Successfully duplicated: \(duplicateName)")
                    self.loadFiles(refresh: true)
                }
            }
        }
    }

    private func generateDuplicateRemoteName(originalName: String, existingFiles: [RemoteFile]) -> String {
        RemoteFilesLogic.duplicateName(for: originalName, existingNames: Set(existingFiles.map { $0.name }))
    }

    // MARK: - Clipboard Operations

    /// The selected items as the user sees them. A recursive search's results come from subfolders and are
    /// NOT in `files` (the current folder's listing), so resolving the selection against `files` alone
    /// silently dropped them: Copy, Cut and Delete did nothing for search results.
    private func selectedRemoteFiles() -> [RemoteFile] {
        RemoteFilesLogic.resolveSelection(selected: selectedFiles, shown: filteredFiles, listing: files)
    }

    private func copySelectedFiles() {
        let selectedFileList = selectedRemoteFiles()
        clipboardManager.addItems(selectedFileList, from: remote, operation: .copy)
        isSelectionMode = false
        selectedFiles.removeAll()
    }
    
    private func cutSelectedFiles() {
        let selectedFileList = selectedRemoteFiles()
        clipboardManager.addItems(selectedFileList, from: remote, operation: .cut)
        isSelectionMode = false
        selectedFiles.removeAll()
    }
    
    private func pasteFiles() {
        guard !clipboardManager.isEmpty else { return }

        isLoading = true
        isCopying = true
        copyProgress = 0.0

        let group = DispatchGroup()
        var errors: [Error] = []
        var operationIds: [UUID] = []
        let isCutOperation = clipboardManager.operation == .cut

        for clipboardItem in clipboardManager.items {
            group.enter()

            let destinationPath = path.appendingRemotePathComponent(clipboardItem.file.name)

            // Add operation to FileCopyManager for progress tracking
            let operationId = FileCopyManager.shared.addPasteOperation(
                contextId: remote,
                sourcePath: clipboardItem.file.path,
                sourceRemote: clipboardItem.sourceRemote,
                destinationPath: destinationPath.path,
                destinationRemote: remote,
                fileName: clipboardItem.file.name,
                isDirectory: clipboardItem.file.isDir,
                totalBytes: clipboardItem.file.size
            )
            operationIds.append(operationId)

            if clipboardManager.operation == .copy {
                // For copy operation, we need to download and then upload
                performCrossRemoteCopyOperation(
                    clipboardItem: clipboardItem,
                    destinationPath: destinationPath,
                    destinationRemote: remote
                ) { error in
                    DispatchQueue.main.async {
                        if let error = error {
                            errors.append(error)
                            FileCopyManager.shared.failOperation(operationId: operationId, error: error.localizedDescription)
                        } else {
                            FileCopyManager.shared.completeOperation(operationId: operationId)
                        }
                    }
                    group.leave()
                }
            } else {
                // For cut operation, use move/rename across remotes
                performCrossRemoteMoveOperation(
                    clipboardItem: clipboardItem,
                    destinationPath: destinationPath,
                    destinationRemote: remote
                ) { error in
                    DispatchQueue.main.async {
                        if let error = error {
                            errors.append(error)
                            FileCopyManager.shared.failOperation(operationId: operationId, error: error.localizedDescription)
                        } else {
                            FileCopyManager.shared.completeOperation(operationId: operationId)
                        }
                    }
                    group.leave()
                }
            }
        }

        group.notify(queue: .main) {
            self.isLoading = false
            self.isCopying = false
            self.copyProgress = 0.0
            self.copyStatusText = ""

            if errors.isEmpty {
                // Always clean up temp files after successful paste
                // For cut operations, clear the clipboard entirely
                // For copy operations, just clean up temp files but keep clipboard for potential re-paste
                if isCutOperation {
                    self.clipboardManager.clearItemsOnly()
                } else {
                    // Clean up temp files after copy operation completes
                    // Clipboard items are preserved for potential multiple pastes
                    for item in self.clipboardManager.items where item.isTemporaryImport {
                        self.clipboardManager.cleanupTemporaryFile(at: item.file.path)
                    }
                }
                self.loadFiles(refresh: true)
            } else {
                self.errorMessage = "Failed to paste some files: \(errors.first?.localizedDescription ?? "Unknown error")"
                self.showingAlert = true
            }
        }
    }
    

    
    private func performCrossRemoteCopyOperation(
        clipboardItem: ClipboardItem,
        destinationPath: URL,
        destinationRemote: String,
        completion: @escaping (Error?) -> Void
    ) {
        RemoteFilesTransfers.copy(clipboardItem: clipboardItem, destinationPath: destinationPath,
                                  destinationRemote: destinationRemote, completion: completion)
    }
    
    private func performCrossRemoteMoveOperation(
        clipboardItem: ClipboardItem,
        destinationPath: URL,
        destinationRemote: String,
        completion: @escaping (Error?) -> Void
    ) {
        RemoteFilesTransfers.move(clipboardItem: clipboardItem, destinationPath: destinationPath,
                                  destinationRemote: destinationRemote, completion: completion)
    }
    
    private func clearClipboard() {
        clipboardManager.clear()
    }
    
    private func selectAllFiles() {
        selectedFiles = Set(filteredFiles.map { $0.path })
    }
    
    private func handleFileImport(_ result: Result<[URL], Error>) {
        print("📁 handleFileImport called for remote files")
        switch result {
        case .success(let urls):
            print("📁 Processing \(urls.count) URLs for remote upload")
            Task {
                let (successCount, errorCount) = await RemoteFilesTransfers.uploadImported(urls: urls, remote: remote, directory: path)

                // Refresh the file list
                loadFiles(refresh: true)

                // Show result message
                await MainActor.run {
                    let summary = RemoteFilesLogic.importSummary(successCount: successCount, errorCount: errorCount)
                    switch summary.kind {
                    case .success:
                        successMessage = summary.message
                        showingSuccessAlert = true
                    case .error:
                        errorMessage = summary.message
                        showingAlert = true
                    }
                }
            }

        case .failure(let error):
            print("❌ Import failed with error: \(error)")
            errorMessage = String(localized: "Failed to import files: \(error.localizedDescription)")
            showingAlert = true
        }
    }
    
    private func handleDocumentImported(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let remoteFile = userInfo["remoteFile"] as? RemoteFile,
              let filename = userInfo["filename"] as? String else {
            print("❌ Invalid document import notification")
            return
        }
        
        print("📋 Adding imported document \(filename) to global clipboard")
        
        // Add to global clipboard for pasting to any remote
        clipboardManager.addItems([remoteFile], from: "local", operation: .copy)
        
        // Show success message to user
        errorMessage = String(localized: "Document '\(filename)' imported to clipboard! Navigate to any remote folder and use 'Paste' to upload it.")
        showingAlert = true
    }
    
    // MARK: - New Header Views (consistent with local view)
    
    private var simplifiedHeader: some View {
        VStack(spacing: 8) {
            // Condensed breadcrumb navigation
            if pathComponents().count > 1 {
                condensedBreadcrumbs
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }
    
    private var condensedBreadcrumbs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                let components = pathComponents()
                
                // Show only the last few components, with ellipsis if needed
                if components.count > 3 {
                    Button {
                        navigateToComponent(components[0])
                    } label: {
                        Text(verbatim: breadcrumbLabel(components[0]))
                            .foregroundColor(.blue)
                    }
                    
                    Menu {
                        ForEach(Array(components[1..<components.count-2].enumerated()), id: \.offset) { index, component in
                            Button {
                                navigateToComponent(component)
                            } label: {
                                Text(verbatim: breadcrumbLabel(component))
                            }
                        }
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "chevron.right")
                                .font(.caption)
                            Text("...")
                            Image(systemName: "chevron.right")
                                .font(.caption)
                        }
                        .foregroundColor(.secondary)
                    }
                    
                    ForEach(Array(components.suffix(2).enumerated()), id: \.offset) { index, component in
                        Button {
                            navigateToComponent(component)
                        } label: {
                            HStack(spacing: 4) {
                                Text(verbatim: breadcrumbLabel(component))
                                    .foregroundColor(.blue)
                                if index < components.suffix(2).count - 1 {
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                } else {
                    ForEach(Array(components.enumerated()), id: \.offset) { index, component in
                        Button {
                            navigateToComponent(component)
                        } label: {
                            HStack(spacing: 4) {
                                Text(verbatim: breadcrumbLabel(component))
                                    .foregroundColor(.blue)
                                if index < components.count - 1 {
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal)
        }
    }
    
    /// The root crumb is stored as the literal "Root" (other code compares
    /// against it), so localize it only where it is drawn.
    private func breadcrumbLabel(_ component: (name: String, url: URL)) -> String {
        component.url.path == "/" && component.name == "Root" ? String(localized: "Root") : component.name
    }

    private func pathComponents() -> [(name: String, url: URL)] {
        RemoteFilesLogic.pathComponents(of: path, decodeBase64Names: decodeBase64Names)
    }
    
    private func navigateToComponent(_ component: (name: String, url: URL)) {
        path = component.url
    }

    private func navigateBack() {
        switch RemoteFilesLogic.backAction(path: path, isSelectionMode: isSelectionMode) {
        case .leaveSelectionMode:
            isSelectionMode = false
            selectedFiles.removeAll()
        case .dismiss:
            isPresented = false
        case .goUp(let parent):
            path = parent
        }
    }
    
    private var searchStatusBar: some View {
        HStack {
            ProgressView()
                .scaleEffect(0.7)
            if searchResults.isEmpty {
                Text("Searching recursively...")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                Text("Searching... found \(searchResults.count) result\(searchResults.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button("Stop Search") {
                // Stop both debounce and active search
                searchDebounceTask?.cancel()
                currentSearchTask?.cancel()
                isSearching = false
                // Keep the results found so far
            }
            .font(.caption)
            .foregroundColor(.blue)
        }
        .padding(.horizontal)
        .padding(.vertical, 4)
    }

    private var previewDownloadProgressBar: some View {
        VStack(spacing: 4) {
            HStack {
                Image(systemName: "eye")
                    .foregroundColor(.blue)
                    .font(.caption)
                Text("Downloading for preview: \(previewController.downloadingFileName)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button {
                    previewController.cancelDownload()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                #if os(macOS)
                .help("Cancel preview download")
                #endif
            }
            ProgressView(value: previewController.downloadProgress)
                .progressViewStyle(.linear)
                .tint(.blue)
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(Color.blue.opacity(0.1))
    }

    private var clipboardStatusBar: some View {
        HStack {
            Image(systemName: clipboardManager.operation == .cut ? "scissors" : "doc.on.doc")
                .foregroundColor(.blue)
            Text(clipboardManager.displayText)
                .font(.caption)
            Spacer()
            Button("Clear") {
                clipboardManager.clear()
            }
            .font(.caption)
            .foregroundColor(.red)
        }
        .padding(.horizontal)
        .padding(.vertical, 4)
        .background(Color.gray.opacity(0.1))
    }
    
    /// Select All / Select None / Invert Selection — offered whether or not
    /// selection mode is already on and whether or not a search is active.
    /// They act on what the list is SHOWING (`filteredFiles`), so with a search
    /// running "Select All" means the matches, and Invert flips only those.
    /// Choosing one turns selection mode on, so the menu alone is enough to
    /// start a bulk selection.
    @ViewBuilder
    private var selectionScopeButtons: some View {
        // Only what applies is offered — nothing greyed out. (They used to be listed and disabled:
        // "Select All (0)", "Select None" with nothing selected…, which read as broken.)
        if !filteredFiles.isEmpty {
            Button {
                isSelectionMode = true
                selectAllFiles()
            } label: {
                // The count is left off while a search is still finding results: it changes constantly.
                if isSearching {
                    Label("Select All", systemImage: "checklist")
                } else {
                    Label("Select All (\(filteredFiles.count))", systemImage: "checklist")
                }
            }
        }

        if !selectedFiles.isEmpty {
            Button {
                isSelectionMode = true
                selectedFiles = []
            } label: {
                Label("Select None", systemImage: "checklist.unchecked")
            }
        }

        if !filteredFiles.isEmpty {
            Button {
                isSelectionMode = true
                selectedFiles = RemoteFilesLogic.inverted(
                    selected: selectedFiles, among: filteredFiles.map(\.path))
            } label: {
                Label("Invert Selection", systemImage: "arrow.left.arrow.right")
            }
        }
    }

    @ViewBuilder
    private var mainMenuItems: some View {
            if isSelectionMode {
                if !selectedFiles.isEmpty {
                    Button {
                        copySelectedFiles()
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    
                    Button {
                        cutSelectedFiles()
                    } label: {
                        Label("Cut", systemImage: "scissors")
                    }
                    
                    Button {
                        prepareDeleteFiles()
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }

                    // Same selection actions the compact toolbar menu offers.
                    // This menu had drifted from it and was missing all three,
                    // so on macOS — where this is the ONLY selection menu —
                    // batch rename was unreachable even though the sheet and
                    // its whole pattern UI were already built.
                    if selectedFiles.count == 1 {
                        Button {
                            prepareRenameFile()
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                    }

                    if selectedFiles.count > 1 {
                        Button {
                            showingBulkRename = true
                        } label: {
                            Label(PlanText.paid(String(localized: "Rename All…")), systemImage: "pencil.line")
                        }
                    }
                }
                
                Divider()

                selectionScopeButtons

                Button {
                    isSelectionMode = false
                    selectedFiles.removeAll()
                } label: {
                    Label("Cancel Selection", systemImage: "xmark")
                }
            } else {
                Button {
                    isSelectionMode = true
                } label: {
                    Label("Select", systemImage: "checkmark.circle")
                }

                selectionScopeButtons

                Divider()

                if isLoading && !files.isEmpty {
                    Button {} label: {
                        Label("Loading...", systemImage: "arrow.clockwise")
                    }
                    .disabled(true)
                } else {
                    Button {
                        loadFiles(refresh: true)
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                }

                Button {
                    showingNewFolderDialog = true
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }

                Button {
                    showingNewFileDialog = true
                } label: {
                    Label("New File", systemImage: "doc.badge.plus")
                }

                Button {
                    print("🔘 Import Files button tapped (from main menu)")
                    showingFileImporter = true
                } label: {
                    Label(PlanText.paid(String(localized: "Import Files")), systemImage: "square.and.arrow.down")
                }

                if !filteredFiles.filter({ !$0.isDir && isRemoteMediaFile($0.name) }).isEmpty {
                    Button {
                        openMediaGallery()
                    } label: {
                        Label("Media Gallery", systemImage: "photo.on.rectangle")
                    }
                }

                Divider()

                // Time Portal - File versioning (only show if available)
                if isTimePortalAvailable {
                    Button {
                        timePortalFolderPath = "" // Use current path
                        showingTimePortal = true
                    } label: {
                        Label(PlanText.paid(String(localized: "Time Portal")), systemImage: "clock.arrow.circlepath")
                    }

                    Divider()
                }

                Button {
                    showingSpaceInspector = true
                } label: {
                    Label(PlanText.paid(String(localized: "Inspect Space Usage")), systemImage: "chart.pie")
                }

                // Doppel - Find duplicate files in this subtree (exact-match v1)
                Button {
                    showingDoppel = true
                } label: {
                    Label(PlanText.paid(String(localized: "Find Duplicates with Doppel")), systemImage: "doc.on.doc")
                }

                // Ask someone to SEND files into the folder currently open.
                if fileRequestRemoteType != nil {
                    Button {
                        presentRequestFiles(folderPath: path.path)
                    } label: {
                        Label(PlanText.paid(String(localized: "Request Files Here…")), systemImage: "square.and.arrow.down.on.square")
                    }
                }

                Divider()

                Menu {
                Button {
                    sortOrder = .name
                } label: {
                    if sortOrder == .name {
                        Label("Name", systemImage: "checkmark")
                    } else {
                        Text("Name")
                    }
                }
                Button {
                    sortOrder = .date
                } label: {
                    if sortOrder == .date {
                        Label("Date", systemImage: "checkmark")
                    } else {
                        Text("Date")
                    }
                }
                Button {
                    sortOrder = .size
                } label: {
                    if sortOrder == .size {
                        Label("Size", systemImage: "checkmark")
                    } else {
                        Text("Size")
                    }
                }
                
                Divider()
                
                Button {
                    sortAscending.toggle()
                } label: {
                    Label(sortAscending ? "Ascending" : "Descending", 
                          systemImage: sortAscending ? "arrow.up" : "arrow.down")
                }
            } label: {
                Label("Sort By", systemImage: "arrow.up.arrow.down")
            }
            
            Button {
                showHiddenFiles.toggle()
            } label: {
                Label(showHiddenFiles ? "Hide Hidden Files" : "Show Hidden Files", systemImage: "eye")
            }

            Button {
                enableRecursiveSearch.toggle()
            } label: {
                Label(enableRecursiveSearch ? "Disable Recursive Search" : "Enable Recursive Search",
                      systemImage: enableRecursiveSearch ? "magnifyingglass.circle.fill" : "magnifyingglass.circle")
            }

            Button {
                decodeBase64Names.toggle()
            } label: {
                Label(decodeBase64Names ? "Encode Base64 Names" : "Decode Base64 Names",
                      systemImage: decodeBase64Names ? "lock.open" : "lock")
            }

            Button {
                autoOpenIndexHtml.toggle()
            } label: {
                Label(autoOpenIndexHtml ? "Disable Auto-Open index.html" : "Enable Auto-Open index.html",
                      systemImage: autoOpenIndexHtml ? "doc.text.fill" : "doc.text")
            }

                if !clipboardManager.isEmpty {
                    Button {
                        pasteFiles()
                    } label: {
                        Label("Paste", systemImage: "doc.on.clipboard")
                    }
                }
            }
    }
    
    private var selectionToolbar: some View {
        VStack(spacing: 8) {
            Text("\(selectedFiles.count) item\(selectedFiles.count == 1 ? "" : "s") selected")
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
            #if os(iOS)
            selectionActionBar
            #endif
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    #if os(iOS)
    /// The bulk actions, on screen while items are selected. They used to live only in the ••• menu in the
    /// navigation bar, which is not reachable while a search is open — so search results could be selected
    /// (the point of searching) but nothing could be done with them.
    private var selectionActionBar: some View {
        HStack(spacing: 14) {
            selectionActionButton("Copy", systemImage: "doc.on.doc") { copySelectedFiles() }
            selectionActionButton("Cut", systemImage: "scissors") { cutSelectedFiles() }
            selectionActionButton("Delete", systemImage: "trash", tint: .red) { prepareDeleteFiles() }
            Menu {
                menuLifetimeSentinel
                StableMenuContent(key: [min(selectedFiles.count, 2), filteredFiles.count], content: selectionMoreItems).equatable()
            } label: {
                selectionActionLabel("More", systemImage: "ellipsis")
            }
        }
        .opacity(selectedFiles.isEmpty ? 0.4 : 1)
    }

    @ViewBuilder
    private var selectionMoreItems: some View {
        if selectedFiles.count == 1 {
            Button { prepareRenameFile() } label: { Label("Rename", systemImage: "pencil") }
        }
        if selectedFiles.count > 1 {
            Button { showingBulkRename = true } label: { Label(PlanText.paid(String(localized: "Rename All…")), systemImage: "pencil.line") }
        }
        selectionScopeButtons
        Divider()
        Button {
            isSelectionMode = false
            selectedFiles.removeAll()
        } label: {
            Label("Cancel Selection", systemImage: "xmark")
        }
    }

    private func selectionActionButton(_ title: LocalizedStringKey, systemImage: String, tint: Color = .primary,
                                       action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            selectionActionLabel(title, systemImage: systemImage, tint: tint)
        }
        .disabled(selectedFiles.isEmpty)
    }

    private func selectionActionLabel(_ title: LocalizedStringKey, systemImage: String, tint: Color = .primary) -> some View {
        VStack(spacing: 2) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .medium))
                .frame(width: 48, height: 48)
                .glassEffect(.regular.interactive(), in: .circle)
            Text(title)
                .font(.caption2)
        }
        .foregroundStyle(tint)
    }
    #endif

    // MARK: - Helper Functions
    
    private func iconForFile(_ filename: String) -> String {
        RemoteFilesLogic.iconForFile(filename)
    }
    
    private func formatFileSize(_ size: Int64) -> String {
        RemoteFilesLogic.formatFileSize(size)
    }
    
    private func parseModTime(_ isoString: String) -> Date {
        RemoteFilesLogic.parseModTime(isoString)
    }

    private func formatDate(_ isoString: String) -> String {
        RemoteFilesLogic.formatDate(isoString)
    }

    #if os(macOS)
    /// Hands a folder on this remote to Ari as the workspace of a new Code
    /// Session, by its path on the Enter Space volume.
    private func openInAriCodeSession(folder file: RemoteFile) {
        let mount = FSKitMountManager.shared
        let location = AriCodeSessionHandoff.volumeLocation(
            remote: remote, remotePath: file.path,
            mountPath: mount.mountPath, mountedRemotes: mount.mountedRemotes)
        switch location {
        case .path(let path):
            if !AriCodeSessionHandoff.open(folderAt: path) {
                errorMessage = String(localized: "Ari could not be opened.")
                showingAlert = true
            }
        case .volumeNotMounted, .remoteNotOnVolume:
            errorMessage = AriCodeSessionHandoff.explanation(for: location)
            showingAlert = true
        }
    }
    #endif

    private func openEnclosingFolder(for file: RemoteFile) {
        // Extract the parent directory path from the file's path using string manipulation
        // Don't use URL conversion which can resolve paths against the current directory
        let pathComponents = file.path.split(separator: "/").map(String.init)
        let parentPathString = pathComponents.count > 1 ? pathComponents.dropLast().joined(separator: "/") : ""
        let encodedParent = parentPathString.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? parentPathString
        let parentPath = URL(string: encodedParent) ?? URL(string: "/")!

        #if os(macOS)
        // On macOS, open in a new window
        openNewWindow(at: parentPath)
        #else
        // On iOS, open deeplink
        openPath(at: parentPath)
        #endif
    }

    #if os(macOS)
    private func openNewWindow(at path: URL) {
        print("📂 Opening new window for remote: \(remote), path: \(path.path)")

        // Use the enterspace: URL scheme to open the window
        // Format: enterspace:<remote>/<path>
        // Remove leading slash from path if present
        let cleanPath = path.path.hasPrefix("/") ? String(path.path.dropFirst()) : path.path
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        let encodedPath = cleanPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanPath
        let urlString = "enterspace:\(encodedRemote)/\(encodedPath)"

        print("📂 Using URL scheme: \(urlString)")

        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
            print("✅ Opened URL: \(urlString)")
        } else {
            print("❌ Failed to create URL from: \(urlString)")
        }
    }
    #else
    private func openPath(at path: URL) {
        print("📂 Opening path for remote: \(remote), path: \(path.path)")

        // Use the enterspace: URL scheme to open the window
        // Format: enterspace:<remote>/<path>
        // Remove leading slash from path if present
        let cleanPath = path.path.hasPrefix("/") ? String(path.path.dropFirst()) : path.path
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        let encodedPath = cleanPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanPath
        let urlString = "enterspace:\(encodedRemote)/\(encodedPath)"

        print("📂 Using URL scheme: \(urlString)")
        if let url = URL(string: urlString) {
            // Check if the URL can be opened
            if UIApplication.shared.canOpenURL(url) {
                // Open the URL
                UIApplication.shared.open(url, options: [:]) { success in
                    if success {
                        print("✅ Opened URL: \(urlString)")
                    } else {
                        print("❌ Failed to create URL from: \(urlString)")
                    }
                }
            } else {
                print("❌ Failed to create URL from: \(urlString)")
            }
        } else {
            print("❌ Failed to create URL from: \(urlString)")
        }

    }
    #endif

    private func openInBrowser(file: RemoteFile) {
        Task {
            // Markdown files get rendered to HTML in-process and opened
            // as a temp file URL — the rclone HTTP server returns raw
            // text which the browser would show as a wall of plain
            // text instead of a formatted document. Same renderer the
            // code editor's preview button uses, so behavior matches
            // across both surfaces.
            if !file.isDir && MarkdownRenderer.isMarkdown(file.name) {
                if let renderedURL = await downloadAndRenderMarkdown(file: file) {
                    await MainActor.run {
                        #if os(macOS)
                        InAppBrowserWindowManager.shared.open(url: renderedURL, title: file.name)
                        #elseif os(iOS)
                        webViewURL = renderedURL.absoluteString
                        showingWebView = true
                        #endif
                    }
                    return
                }
                // Fall through to raw URL if download/render failed
            }

            // Web pages in your storage open separately from the rest of the app.
            if !file.isDir {
                guard let pageURL = await PagePreview.url(remote: remote, filePath: file.path) else {
                    return
                }
                await MainActor.run {
                    #if os(macOS)
                    InAppBrowserWindowManager.shared.open(url: pageURL, title: file.name)
                    #elseif os(iOS)
                    webViewURL = pageURL.absoluteString
                    showingWebView = true
                    #endif
                }
                return
            }

            // A folder opens as the RC server's own listing.
            let rcUrl = await Rclone.getInstance().getRcUrl()

            // Construct the URL using the correct format: http://host:port/[remote:]/path/to/folder/
            let pathWithTrailingSlash = file.path.hasPrefix("/") ? String(file.path.dropFirst()) : file.path
            let finalPath = pathWithTrailingSlash.hasSuffix("/") ? pathWithTrailingSlash : pathWithTrailingSlash + "/"

            guard var components = URLComponents(url: rcUrl, resolvingAgainstBaseURL: false) else {
                print("Failed to get URL components")
                return
            }

            // Build the path: /[remote:]/path/to/file
            // Use percentEncodedPath with percent-encoded brackets (%5B = [, %5D = ])
            let encodedPath = finalPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? finalPath
            let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
            components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"

            guard let browserURL = components.url else {
                print("Failed to construct browser URL")
                return
            }

            // Open the URL
            await MainActor.run {
#if os(macOS)
                // On macOS, use in-app browser window
                InAppBrowserWindowManager.shared.open(
                    url: browserURL,
                    title: file.name
                )
#elseif os(iOS)
                // On iOS, use in-app web view
                webViewURL = browserURL.absoluteString
                showingWebView = true
#endif
            }
        }
    }

    /// Download a markdown file's content via the rclone HTTP server,
    /// render to styled HTML, write to a temp file, and return the
    /// resulting file URL ready to load in the in-app browser. Returns
    /// nil on any failure so the caller can fall back to the raw URL.
    private func downloadAndRenderMarkdown(file: RemoteFile) async -> URL? {
        let rcUrl = await Rclone.getInstance().getRcUrl()
        let pathNoLeading = file.path.hasPrefix("/") ? String(file.path.dropFirst()) : file.path
        guard var components = URLComponents(url: rcUrl, resolvingAgainstBaseURL: false) else { return nil }
        let encodedPath = pathNoLeading.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? pathNoLeading
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        let password = Rclone.getInstance().sharedPassword
        if !password.isEmpty {
            let credential = "\(defaultUser):\(password)"
            if let data = credential.data(using: .utf8) {
                request.setValue("Basic \(data.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }
        let bodyText: String
        do {
            let (data, _) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            bodyText = String(data: data, encoding: .utf8) ?? ""
        } catch {
            return nil
        }
        let html = MarkdownRenderer.renderToHTML(bodyText, title: file.name)
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("es-md-render-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let stem = (file.name as NSString).deletingPathExtension
        let target = tempDir.appendingPathComponent("\(stem).html")
        do {
            try html.write(to: target, atomically: true, encoding: .utf8)
            return target
        } catch {
            return nil
        }
    }

    private func isBinaryFile(_ filename: String) -> Bool {
        RemoteFilesLogic.isBinaryFile(filename)
    }

    private func isHTMLFile(_ filename: String) -> Bool {
        RemoteFilesLogic.isHTMLFile(filename)
    }

    private func isSWFFile(_ filename: String) -> Bool {
        RemoteFilesLogic.isSWFFile(filename)
    }

    private func openSWFPreview(_ file: RemoteFile) {
        Task {
            guard let playerURL = await SWFPreviewHelper.playerURL(remote: remote, filePath: file.path) else {
                print("[SWF] Failed to prepare Ruffle player")
                return
            }
            await MainActor.run {
                #if os(macOS)
                InAppBrowserWindowManager.shared.open(
                    url: playerURL,
                    title: file.name
                )
                #elseif os(iOS)
                webViewURL = playerURL.absoluteString
                showingWebView = true
                #endif
            }
        }
    }

    // MARK: - Media Gallery

    private func isRemoteMediaFile(_ filename: String) -> Bool {
        RemoteFilesLogic.isMediaFile(filename)
    }

    private func isRemoteAudioFile(_ filename: String) -> Bool {
        RemoteFilesLogic.isAudioFile(filename)
    }

    private func isRemoteVideoFile(_ filename: String) -> Bool {
        RemoteFilesLogic.isVideoFile(filename)
    }

    /// Build media items from file list using sidecar resolver for thumbnail/metadata pairing
    private func buildMediaItems(from files: [RemoteFile], session: MediaServerSession?, decodeNames: Bool) -> [any MediaItem] {
        // Run sidecar resolver on all non-dir files in the folder
        let allFilenames = files.filter { !$0.isDir }.map { $0.name }
        let pairings = MediaSidecarResolver.resolve(filenames: allFilenames)

        // Filter to media files, excluding companion files (thumbnails, sidecars)
        let mediaFiles = files.filter { file in
            guard !file.isDir && isRemoteMediaFile(file.name) else { return false }
            return !(pairings[file.name]?.isCompanionFile ?? false)
        }

        return mediaFiles.map { file -> any MediaItem in
            let dispName = decodeNames ? file.decodedDisplayName : file.name
            let pairing = pairings[file.name]

            if isRemoteAudioFile(file.name) {
                return RemoteFileAudioMediaItem(
                    session: session,
                    remote: remote,
                    remotePath: file.path,
                    filename: file.name,
                    displayFilename: dispName,
                    size: file.size,
                    modTime: file.modTime
                )
            } else {
                let ext = (file.name as NSString).pathExtension.lowercased()
                let confirmedAnimated = ["webp", "heic", "heif"].contains(ext) && pairing?.thumbnailFilename != nil

                // Build companion remote paths (same directory as the file)
                let thumbPath: String? = pairing?.thumbnailFilename.map { thumbName in
                    let dir = (file.path as NSString).deletingLastPathComponent
                    return dir.isEmpty ? thumbName : "\(dir)/\(thumbName)"
                }
                let sidecarPath: String? = pairing?.sidecarFilename.map { sidecarName in
                    let dir = (file.path as NSString).deletingLastPathComponent
                    return dir.isEmpty ? sidecarName : "\(dir)/\(sidecarName)"
                }

                // Detect VR projection for video files
                let vr: VRProjection? = isRemoteVideoFile(file.name) ? VRFilenameDetector.detect(filename: file.name) : nil

                let thumbURL: URL? = pairing?.thumbnailFilename.flatMap { session?.urlForFile($0) }
                let sidecarURL: URL? = pairing?.sidecarFilename.flatMap { session?.urlForFile($0) }

                return RemoteFileMediaItem(
                    session: session,
                    remote: remote,
                    remotePath: file.path,
                    filename: file.name,
                    displayFilename: dispName,
                    size: file.size,
                    modTime: file.modTime,
                    hasConfirmedAnimation: confirmedAnimated,
                    thumbnailURL: thumbURL,
                    sidecarURL: sidecarURL,
                    thumbnailRemotePath: thumbPath,
                    sidecarRemotePath: sidecarPath,
                    vrProjection: vr
                )
            }
        }
    }

    private func openMediaGallery() {
        #if os(macOS)
        var folderPath = path.path
        if folderPath.hasPrefix("/") {
            folderPath = String(folderPath.dropFirst())
        }
        // Pass the EXACT list the user is currently looking at (search-
        // filtered, sort-applied, decoded names if applicable). The
        // gallery's own loader will mirror this 1:1 instead of
        // re-listing the whole folder. Search results stay scoped, and
        // the order matches the visible list.
        let visibleNames: [String] = filteredFiles
            .filter { !$0.isDir && isMediaFile($0.name) }
            .map { $0.name }
        let target = MediaGalleryTarget.remote(
            name: remote,
            path: folderPath,
            title: "\(remoteDisplayName): \(path.lastPathComponent.isEmpty ? "/" : path.lastPathComponent)",
            initialFile: nil,
            sortOrderRaw: sortOrder.rawValue,
            sortAscending: sortAscending,
            decodeBase64Names: decodeBase64Names,
            orderedFileNames: visibleNames
        )
        openWindow(id: "media-gallery-window", value: target)
        #else
        // Start media server session first, then show gallery
        Task {
            // Get the current folder path (remove leading slash for rclone)
            var folderPath = path.path
            if folderPath.hasPrefix("/") {
                folderPath = String(folderPath.dropFirst())
            }

            // Use RC server URL with basic auth instead of starting separate HTTP servers
            let session: MediaServerSession? = nil
            print("📺 Using RC server for media gallery (basic auth)")

            // Gather media items from the current folder with sidecar resolution.
            // Single assignment: replacing the array drops the previous
            // backing storage when no longer referenced. The earlier
            // `[] then rebuild` pattern was meant to prevent transient
            // double-hold but caused SwiftUI to observe the empty state
            // and render "No media files found" before the rebuild
            // landed in the same MainActor.run pass.
            await MainActor.run {
                mediaServerSession = session
                mediaGalleryItems = buildMediaItems(from: filteredFiles, session: session, decodeNames: decodeBase64Names)

                if !mediaGalleryItems.isEmpty {
                    showingMediaGallery = true
                }
            }
        }
        #endif
    }

    private func openMediaGalleryForFile(_ file: RemoteFile) {
        #if os(macOS)
        // Search-result branch: pass the cross-folder file list to the
        // gallery window directly via `prebuiltEntries`. The window's
        // loader will skip folder enumeration and feed these straight
        // into MediaItem construction, preserving the search order.
        if !searchText.isEmpty {
            let entries: [MediaGalleryTarget.GalleryEntry] = filteredFiles
                .filter { !$0.isDir && isMediaFile($0.name) }
                .map { f in
                    MediaGalleryTarget.GalleryEntry(
                        path: f.path,
                        name: f.name,
                        size: f.size,
                        modTime: f.modTime,
                        mimeType: f.mimeType
                    )
                }
            let target = MediaGalleryTarget.remoteSearch(
                name: remote,
                title: "\(remoteDisplayName): Search results",
                initialFile: file.name,
                decodeBase64Names: decodeBase64Names,
                entries: entries
            )
            openWindow(id: "media-gallery-window", value: target)
            return
        }
        var folderPath = path.path
        if folderPath.hasPrefix("/") {
            folderPath = String(folderPath.dropFirst())
        }
        let visibleNames: [String] = filteredFiles
            .filter { !$0.isDir && isMediaFile($0.name) }
            .map { $0.name }
        let target = MediaGalleryTarget.remote(
            name: remote,
            path: folderPath,
            title: "\(remoteDisplayName): \(path.lastPathComponent.isEmpty ? "/" : path.lastPathComponent)",
            initialFile: file.name,
            sortOrderRaw: sortOrder.rawValue,
            sortAscending: sortAscending,
            decodeBase64Names: decodeBase64Names,
            orderedFileNames: visibleNames
        )
        openWindow(id: "media-gallery-window", value: target)
        #else
        // Start media server session first, then show gallery at specific file
        Task {
            // Get the current folder path (remove leading slash for rclone)
            var folderPath = path.path
            if folderPath.hasPrefix("/") {
                folderPath = String(folderPath.dropFirst())
            }

            // Use RC server URL with basic auth instead of starting separate HTTP servers
            let session: MediaServerSession? = nil
            print("📺 Using RC server for media gallery (basic auth)")

            // Gather media items with sidecar resolution
            await MainActor.run {
                mediaServerSession = session
                mediaGalleryItems = buildMediaItems(from: filteredFiles, session: session, decodeNames: decodeBase64Names)

                // Find the index of the selected file
                var initialIndex = 0
                if let index = mediaGalleryItems.firstIndex(where: {
                    if ($0.sourceURL?.lastPathComponent ?? "") == file.name { return true }
                    if let item = $0 as? RemoteFileMediaItem, item.displayFilename == file.name { return true }
                    if let item = $0 as? RemoteFileAudioMediaItem, item.displayFilename == file.name { return true }
                    return false
                }) {
                    initialIndex = index
                    mediaGalleryInitialIndex = index
                    // PER-ITEM REVEAL FIX (build 862): seed the tracked current
                    // index so the sensitive-affordances bar evaluates the item
                    // actually opened (onIndexChange doesn't fire on initial open).
                    mediaGalleryCurrentIndex = index
                }

                if !mediaGalleryItems.isEmpty {
                    showingMediaGallery = true

                    // Set the now playing context for this item
                    let item = mediaGalleryItems[initialIndex]
                    let fileName = item.sourceURL?.lastPathComponent ?? "Unknown"
                    AudioPlaybackManager.shared.setNowPlayingContext(
                        remoteName: remote,
                        remotePath: path.path,
                        localFileURL: nil,
                        fileName: fileName,
                        mediaIndex: initialIndex
                    )
                }
            }
        }
        #endif
    }

    // MARK: - Comic Archive Gallery

    /// Download a remote CBZ to the temp cache, extract it, and open the
    /// extracted pages as a Media Gallery session. Reports download
    /// progress via the small HUD overlay backed by `cbzLoadingTitle` /
    /// `cbzLoadingProgress`.
    private func openCBZGallery(_ file: RemoteFile) {
        let display = decodeBase64Names ? file.decodedDisplayName : file.name
        let progress = Progress(totalUnitCount: 100)

        // Observe progress on the main thread so the HUD updates smoothly.
        cbzLoadingProgressObservation?.invalidate()
        cbzLoadingProgressObservation = progress.observe(\.fractionCompleted, options: [.new]) { _, change in
            guard let fraction = change.newValue else { return }
            DispatchQueue.main.async {
                cbzLoadingProgress = fraction
            }
        }

        cbzLoadingTitle = display
        cbzLoadingProgress = 0.0
        cbzLoadingError = nil

        Task {
            do {
                let session = try await CBZGalleryOpener.openRemote(
                    remote: remote,
                    file: file,
                    decodeBase64Names: decodeBase64Names,
                    progress: progress
                )
                await MainActor.run {
                    cbzLoadingProgressObservation?.invalidate()
                    cbzLoadingProgressObservation = nil
                    cbzLoadingTitle = nil
                    cbzLoadingProgress = 0.0
                    // Drive the gallery through the same ephemeral channel
                    // used elsewhere — opens a window on macOS, a sheet on iOS.
                    ephemeralGalleryTarget = MediaGalleryTarget.forComic(session)
                }
            } catch {
                await MainActor.run {
                    cbzLoadingProgressObservation?.invalidate()
                    cbzLoadingProgressObservation = nil
                    cbzLoadingTitle = nil
                    cbzLoadingProgress = 0.0
                    cbzLoadingError = error.localizedDescription
                }
            }
        }
    }

    private func closeMediaGallery() {
        showingMediaGallery = false

        // Stop media server session when gallery closes
        if let session = mediaServerSession {
            Task {
                await MediaServerManager.shared.stopSession(session)
                print("📺 Media server session stopped after gallery closed")
            }
        }
        mediaServerSession = nil
    }

    /// Rebuild media gallery items from current files and show at specified index
    private func rebuildMediaGalleryAndShow(atIndex index: Int) {
        #if os(iOS)
        Task {
            // Get the current folder path (remove leading slash for rclone)
            var folderPath = path.path
            if folderPath.hasPrefix("/") {
                folderPath = String(folderPath.dropFirst())
            }

            // Use RC server URL with basic auth instead of starting separate HTTP servers
            let session: MediaServerSession? = nil
            print("📺 Using RC server for media gallery restore (basic auth)")

            await MainActor.run {
                mediaServerSession = session
                mediaGalleryItems = buildMediaItems(from: filteredFiles, session: session, decodeNames: decodeBase64Names)

                // Use the provided index, clamped to valid range
                let validIndex = min(max(0, index), max(0, mediaGalleryItems.count - 1))
                mediaGalleryInitialIndex = validIndex
                mediaGalleryCurrentIndex = validIndex

                if !mediaGalleryItems.isEmpty {
                    showingMediaGallery = true
                    print("🎵 Restored media gallery at index \(validIndex)")

                    // Set the now playing context for this item
                    let item = mediaGalleryItems[validIndex]
                    let fileName = item.sourceURL?.lastPathComponent ?? "Unknown"
                    AudioPlaybackManager.shared.setNowPlayingContext(
                        remoteName: remote,
                        remotePath: path.path,
                        localFileURL: nil,
                        fileName: fileName,
                        mediaIndex: validIndex
                    )
                }
            }
        }
        #endif
    }

    private func showCreateEncryptedRemote(for file: RemoteFile) {
        selectedFolderForEncryption = file
        encryptedRemoteName = "\(file.name)-encrypted"
        showingCreateEncryptedRemote = true
    }

    private func createEncryptedRemote() {
        guard let folder = selectedFolderForEncryption else { return }
        guard !encryptedRemoteName.isEmpty && !encryptionPassword.isEmpty else {
            errorMessage = String(localized: "Remote name and password are required")
            showingAlert = true
            return
        }

        // Construct the underlying path
        let underlyingPath = "\(remote):\(folder.path)"

        // If the underlying remote is a local bookmark (has device prefix),
        // add device prefix to the encrypted remote name as well
        let finalEncryptedRemoteName: String
        if BookmarkManager.isBookmarkAlias(remote) {
            finalEncryptedRemoteName = DeviceIdentifier.shared.addPrefix(to: encryptedRemoteName)
            print("📦 Creating encrypted remote with device prefix: \(finalEncryptedRemoteName)")
        } else {
            finalEncryptedRemoteName = encryptedRemoteName
        }

        // Refuse to reuse an existing remote's name — rclone's config/create
        // silently overwrites the existing section, which would repoint or
        // destroy whatever the old section configured. EXCEPTION: this
        // device's orphaned bookmark aliases (alias sections whose bookmark
        // was deleted). They're invisible in every list yet still squat the
        // name, so the user sees "already exists" with nothing to delete —
        // overwriting junk is the right call.
        if let existing = rcloneManager.remotes.first(where: { $0.name == finalEncryptedRemoteName }) {
            let isOrphanedAlias = existing.type == "alias"
                && DeviceIdentifier.shared.belongsToThisDevice(finalEncryptedRemoteName)
                && !BookmarkManager.isBookmarkAlias(finalEncryptedRemoteName)
            if !isOrphanedAlias {
                errorMessage = String(localized: "A remote or local folder named '\(encryptedRemoteName)' already exists. Please choose a different name.")
                showingAlert = true
                return
            }
            print("🧹 Overwriting orphaned bookmark alias '\(finalEncryptedRemoteName)' with new encrypted remote")
        }

        // Create encrypted remote using RcloneManager
        Task {
            do {
                try await rcloneManager.createRemote(
                    name: finalEncryptedRemoteName,
                    type: "crypt",
                    parameters: [
                        "remote": underlyingPath,
                        "password": encryptionPassword,
                        "filename_encryption": "standard",
                        "directory_name_encryption": "true"
                    ]
                )

                // Success - reload remotes
                await MainActor.run {
                    rcloneManager.loadRemotes()
                    // Show user-friendly name without device prefix
                    successMessage = String(localized: "Successfully created encrypted remote '\(encryptedRemoteName)'")
                    showingSuccessAlert = true
                }
            } catch {
                await MainActor.run {
                    errorMessage = String(localized: "Failed to create encrypted remote: \(error.localizedDescription)")
                    showingAlert = true
                }
            }

            // Clear state
            await MainActor.run {
                encryptedRemoteName = ""
                encryptionPassword = ""
                selectedFolderForEncryption = nil
            }
        }
    }

    private func handleFileDrop(providers: [NSItemProvider]) async {
        print("📁 Handling file drop with \(providers.count) providers")

        var successCount = 0
        var errorCount = 0

        for provider in providers {
            print("📁 Provider type identifiers: \(provider.registeredTypeIdentifiers)")

            // Try to load as file URL first (most direct method)
            if provider.hasItemConformingToTypeIdentifier("public.file-url") {
                do {
                    let item = try await provider.loadItem(forTypeIdentifier: "public.file-url")
                    if let url = LocalFilesLogic.droppedFileURL(from: item) {
                        #if os(iOS)
                        // On iOS, copy file data immediately to avoid temp file cleanup
                        let success = await copyAndUploadFileReturning(from: url, suggestedName: provider.suggestedName)
                        #else
                        let success = await uploadFileFromURL(url)
                        #endif
                        if success {
                            successCount += 1
                        } else {
                            errorCount += 1
                        }
                    }
                } catch {
                    print("❌ Failed to load public.file-url: \(error)")
                    errorCount += 1
                }
            }
            // Try other content types (images, pdfs, etc.)
            else if let typeIdentifier = provider.registeredTypeIdentifiers.first {
                print("📁 Attempting to load type: \(typeIdentifier)")
                do {
                    // Load the data for this type
                    let item = try await provider.loadItem(forTypeIdentifier: typeIdentifier)

                    if let url = item as? URL {
                        #if os(iOS)
                        // On iOS, copy file data immediately to avoid temp file cleanup
                        let success = await copyAndUploadFileReturning(from: url, suggestedName: provider.suggestedName)
                        #else
                        // If we got a URL, upload it directly
                        let success = await uploadFileFromURL(url)
                        #endif
                        if success {
                            successCount += 1
                        } else {
                            errorCount += 1
                        }
                    } else if let data = item as? Data {
                        // If we got data, write to temp file and upload
                        let success = await uploadFileFromData(data, typeIdentifier: typeIdentifier, provider: provider)
                        if success {
                            successCount += 1
                        } else {
                            errorCount += 1
                        }
                    } else {
                        print("⚠️ Item is neither URL nor Data: \(String(describing: item))")
                        errorCount += 1
                    }
                } catch {
                    print("❌ Failed to load \(typeIdentifier): \(error)")
                    errorCount += 1
                }
            } else {
                print("⚠️ Provider has no usable type identifiers")
                errorCount += 1
            }
        }

        // Note: Don't show success/error alerts here since FileCopyManager handles
        // async uploads with progress UI. File list refresh happens via
        // FileCopyOperationsCompleted notification when all uploads complete.
        await MainActor.run {
            print("📁 Drop complete - queued: \(successCount), immediate errors: \(errorCount)")
            // Only show alert for immediate failures (e.g., couldn't read dropped file)
            if errorCount > 0 && successCount == 0 {
                errorMessage = String(localized: "Failed to process \(errorCount) dropped file(s)")
                showingAlert = true
            }
        }
    }

    private func uploadFileFromURL(_ url: URL) async -> Bool {
        print("📁 Dropped file URL: \(url.path)")
        print("📁 Current path: \(path.path)")
        print("📁 Remote: \(remote)")

        // Start accessing security-scoped resource if needed (required for both macOS and iOS)
        // NOTE: Do NOT stop access here — FileCopyManager needs it for the async copy.
        // Access is released when the copy completes (or process exits).
        _ = url.startAccessingSecurityScopedResource()

        // Check if this is a directory using multiple methods for reliability.
        // FileManager.fileExists can fail for security-scoped/bookmark URLs from Finder drag.
        var isDir = false

        // Method 1: URL resource values (most reliable for drag-and-drop URLs)
        if let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey]),
           let isDirectory = resourceValues.isDirectory {
            isDir = isDirectory
            print("📁 Is directory (resourceValues): \(isDir)")
        }

        // Method 2: FileManager check (works for regular paths)
        if !isDir {
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            if exists && isDirectory.boolValue {
                isDir = true
            }
            print("📁 Is directory (FileManager): exists=\(exists) isDir=\(isDirectory.boolValue)")
        }

        // Method 3: Try to enumerate contents — if it works, it's a directory
        if !isDir {
            if let _ = try? FileManager.default.contentsOfDirectory(atPath: url.path) {
                isDir = true
                print("📁 Is directory (contentsOfDirectory): true")
            }
        }

        // Method 4: Check UTType from URL extension — folders have no extension
        // and their URL ends with / or has no path extension
        if !isDir && url.pathExtension.isEmpty {
            // No extension could be a file too, but combined with other checks
            // check if stat says it's a directory
            var statInfo = stat()
            if stat(url.path, &statInfo) == 0 && (statInfo.st_mode & S_IFMT) == S_IFDIR {
                isDir = true
                print("📁 Is directory (stat): true")
            }
        }

        print("📁 Final isDirectory determination: \(isDir) for \(url.lastPathComponent)")

        // Get file/folder size for progress tracking
        let fileSize: Int64
        do {
            if isDir {
                // For directories, calculate total size recursively
                fileSize = calculateLocalDirectorySize(at: url)
            } else {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                fileSize = attributes[.size] as? Int64 ?? 0
            }
        } catch {
            print("⚠️ Could not get file size: \(error)")
            fileSize = 0
        }

        print("📁 Adding upload to FileCopyManager with progress tracking (size: \(fileSize) bytes, isDir: \(isDir))")

        // Add operation to FileCopyManager - it will handle the upload and progress tracking
        await MainActor.run {
            FileCopyManager.shared.addCopyOperation(
                contextId: remote,
                sourcePath: url.path,
                sourceRemote: nil,  // Local file
                destinationPath: path.path,
                destinationRemote: remote,
                fileName: url.lastPathComponent,
                isDirectory: isDir,
                totalBytes: fileSize
            )
        }

        // FileCopyManager will handle the upload asynchronously
        // Return true immediately since the operation is queued
        return true
    }

    /// Calculate the total size of a directory recursively
    private func calculateLocalDirectorySize(at url: URL) -> Int64 {
        RemoteFilesLogic.localDirectorySize(at: url)
    }

    private func uploadFileFromData(_ data: Data, typeIdentifier: String, provider: NSItemProvider) async -> Bool {
        print("📁 Got data for type: \(typeIdentifier), size: \(data.count) bytes")

        // Determine file extension - prefer detecting from data signature for accuracy
        let fileExtension = detectFileExtension(from: data, typeIdentifier: typeIdentifier)
        print("📁 Detected file extension: \(fileExtension)")

        // Use suggested name if available, but ensure it has the correct extension
        var filename: String
        if let suggestedName = provider.suggestedName {
            // Check if the suggested name already has an extension
            let suggestedExtension = (suggestedName as NSString).pathExtension
            if suggestedExtension.isEmpty {
                // No extension - add the appropriate one based on content type
                filename = "\(suggestedName).\(fileExtension)"
            } else {
                filename = suggestedName
            }
        } else {
            filename = "dropped-file.\(fileExtension)"
        }
        print("📁 Using filename: \(filename)")

        // Write data to temp file
        guard let tempDir = getWritableTempDirectory() else {
            print("❌ Cannot access temp directory")
            return false
        }

        let tempFile = tempDir.appendingPathComponent(filename)

        do {
            try data.write(to: tempFile)
            print("✅ Wrote data to temp file: \(tempFile.path)")

            print("📁 Adding upload to FileCopyManager with progress tracking")

            // Add operation to FileCopyManager - it will handle the upload and progress tracking
            await MainActor.run {
                FileCopyManager.shared.addCopyOperation(
                    contextId: remote,
                    sourcePath: tempFile.path,
                    sourceRemote: nil,  // Local temp file
                    destinationPath: path.path,
                    destinationRemote: remote,
                    fileName: filename,
                    isDirectory: false,
                    totalBytes: Int64(data.count)
                )
            }

            // FileCopyManager will handle the upload asynchronously
            // Note: temp file will be cleaned up by FileCopyManager after upload
            return true
        } catch {
            print("❌ Failed to write data to temp file: \(error)")
            return false
        }
    }

    /// Detect file extension from data signature (magic bytes) or fallback to type identifier
    private func detectFileExtension(from data: Data, typeIdentifier: String) -> String {
        RemoteFilesLogic.detectFileExtension(from: data, typeIdentifier: typeIdentifier)
    }

    /// Get extension from UTType identifier
    private func extensionFromTypeIdentifier(_ typeIdentifier: String) -> String {
        RemoteFilesLogic.extensionFromTypeIdentifier(typeIdentifier)
    }



    private func performRecursiveSearch(searchText: String) {
        // Cancel any previous search task
        currentSearchTask?.cancel()

        // Clear previous results immediately
        searchResults = []; searchTruncated = false; searchOverflowStore?.close(); searchOverflowStore = nil

        let currentDecodeBase64 = decodeBase64Names
        let matcher = FileSearchWildcardSettings.matcher(for: searchText)

        // Create new search task
        currentSearchTask = Task {
            do {
                try await recursiveRemoteSearch(at: path, matcher: matcher, decodeBase64: currentDecodeBase64)

                // Check if task was cancelled (e.g., user typed more or stopped search)
                guard !Task.isCancelled else {
                    print("🔍 Search task cancelled")
                    // Don't set isSearching = false here - the new search will manage the state
                    return
                }

                // Search completed successfully
                await MainActor.run {
                    isSearching = false
                }
            } catch {
                // Check if task was cancelled
                guard !Task.isCancelled else {
                    print("🔍 Search task cancelled due to error")
                    return
                }

                await MainActor.run {
                    searchResults = []; searchTruncated = false; searchOverflowStore?.close(); searchOverflowStore = nil
                    isSearching = false
                    errorMessage = String(localized: "Search failed: \(error.localizedDescription)")
                    showingAlert = true
                }
            }
        }
    }

    /// Deferred file download for drag-and-drop. Returns a cancellable Progress.
    ///
    /// Pre-captures the rclone RC base URL and auth so the download runs entirely
    /// off the main actor — preventing deadlocks during macOS drag sessions (the
    /// main run loop is blocked in event-tracking mode during drag).
    ///
    /// A short delay filters out hover-validation calls (some apps invoke the load
    /// handler during hover, not just on drop).
    static func deferredFileDownload(
        remote: String,
        file: RemoteFile,
        rcBaseURL: URL,
        password: String,
        completion: @escaping (URL?, Bool, Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        progress.kind = .file
        progress.fileOperationKind = .downloading

        Task.detached(priority: .userInitiated) {
            print("📥 [Drag] Starting download: \(file.name) isDir=\(file.isDir)")
            let operationId = await MainActor.run {
                FileCopyManager.shared.addPasteOperation(
                    contextId: remote,
                    sourcePath: file.path,
                    sourceRemote: remote,
                    destinationPath: "Drag Export",
                    destinationRemote: nil,
                    fileName: file.name,
                    isDirectory: file.isDir,
                    totalBytes: file.size
                )
            }

            if file.isDir {
                // For directories, download recursively using sync/copy to a temp folder
                let result = await Self.downloadDirectoryToTemp(
                    remote: remote, file: file,
                    password: password,
                    progress: progress, operationId: operationId
                )
                if let folderURL = result {
                    // Tell Finder this is a directory (move semantics = false)
                    completion(folderURL, false, nil)
                } else {
                    completion(nil, false, NSError(domain: "DragDrop", code: -1,
                                                   userInfo: [NSLocalizedDescriptionKey: "Folder download failed"]))
                }
            } else {
                let result = await Self.downloadToTemp(
                    remote: remote, file: file,
                    rcBaseURL: rcBaseURL, password: password,
                    progress: progress, operationId: operationId
                )
                if let fileURL = result {
                    // Lazy Spotlight content indexing on DOWNLOAD: the
                    // remote file's plaintext bytes are now local, so
                    // index its CONTENT (subject to every per-source /
                    // private exclusion inside noteFileAccessed) — this is
                    // the drag-out/download counterpart to the preview
                    // hook in previewFile(_:).
                    await MainActor.run {
                        SpotlightIndexManager.shared.noteFileAccessed(
                            remote: remote, path: file.path, localFileURL: fileURL)
                    }
                    completion(fileURL, false, nil)
                } else {
                    completion(nil, false, NSError(domain: "DragDrop", code: -1,
                                                   userInfo: [NSLocalizedDescriptionKey: "Download failed"]))
                }
            }
        }

        return progress
    }

    /// Downloads a remote file to a temp directory, tracking progress via FileCopyManager.
    /// Returns the temp file URL on success, nil on failure.
    static func downloadToTemp(
        remote: String,
        file: RemoteFile,
        rcBaseURL: URL,
        password: String,
        progress: Progress,
        operationId: UUID
    ) async -> URL? {
        guard let tempDir = getWritableTempDirectory() else {
            await MainActor.run { FileCopyManager.shared.failOperation(operationId: operationId, error: "No writable temp directory") }
            return nil
        }

        let tempFile = tempDir.appendingPathComponent(file.name)
        if FileManager.default.fileExists(atPath: tempFile.path) {
            try? FileManager.default.removeItem(at: tempFile)
        }

        guard var components = URLComponents(url: rcBaseURL, resolvingAgainstBaseURL: false) else {
            await MainActor.run { FileCopyManager.shared.failOperation(operationId: operationId, error: "Invalid RC base URL") }
            return nil
        }
        let remotePath = file.path.trimmingCharacters(in: ["/"])
        let encodedPath = remotePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remotePath
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"

        guard let targetUrl = components.url else {
            await MainActor.run { FileCopyManager.shared.failOperation(operationId: operationId, error: "Failed to build URL") }
            return nil
        }

        var request = URLRequest(url: targetUrl)
        if !password.isEmpty {
            let loginString = "\(defaultUser):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }

        // Use URLSessionDownloadDelegate for real-time progress (not byte-by-byte async iteration)
        let delegate = DownloadProgressDelegate(
            progress: progress,
            operationId: operationId,
            destinationURL: tempFile
        )

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 300
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        return await withCheckedContinuation { continuation in
            delegate.completion = { fileURL, error in
                session.invalidateAndCancel()
                if let fileURL = fileURL {
                    continuation.resume(returning: fileURL)
                } else {
                    Task { @MainActor in
                        FileCopyManager.shared.failOperation(operationId: operationId, error: error?.localizedDescription ?? "Download failed")
                    }
                    continuation.resume(returning: nil)
                }
            }
            let task = session.downloadTask(with: request)
            delegate.fileName = file.name
            task.resume()
        }
    }


    /// Downloads a remote directory to a local temp folder using rclone sync/copy.
    /// Returns the URL of the temp folder on success, nil on failure.
    static func downloadDirectoryToTemp(
        remote: String,
        file: RemoteFile,
        password: String,
        progress: Progress,
        operationId: UUID
    ) async -> URL? {
        guard let tempDir = getWritableTempDirectory() else {
            await MainActor.run { FileCopyManager.shared.failOperation(operationId: operationId, error: "No writable temp directory") }
            return nil
        }

        let destFolder = tempDir.appendingPathComponent(file.name, isDirectory: true)

        // Clean up any existing folder
        if FileManager.default.fileExists(atPath: destFolder.path) {
            try? FileManager.default.removeItem(at: destFolder)
        }
        try? FileManager.default.createDirectory(at: destFolder, withIntermediateDirectories: true)

        print("📁 [Drag] Downloading directory \(file.name) via sync/copy")

        let remotePath = file.path.trimmingCharacters(in: ["/"])
        if let errorBody = await syncCopyDirectory(remote: remote, remotePath: remotePath,
                                                   to: destFolder, password: password) {
            await MainActor.run { FileCopyManager.shared.failOperation(operationId: operationId, error: "Download failed: \(errorBody)") }
            return nil
        }

        print("✅ [Drag] Directory download complete: \(file.name)")
        await MainActor.run {
            FileCopyManager.shared.completeOperation(operationId: operationId)
        }
        return destFolder
    }

    /// Downloads a remote directory into a local folder via RC sync/copy.
    /// Returns nil on success, or the error description on failure.
    ///
    /// IgnoreChecksum matches the app's scheduled-sync convention: S3-compatible
    /// backends (E2, etc.) advertise unreliable md5s for multipart uploads, and
    /// without it a single "corrupted on transfer: md5 hashes differ" aborts the
    /// entire folder export even though the bytes are fine.
    static func syncCopyDirectory(
        remote: String,
        remotePath: String,
        to destFolder: URL,
        password: String
    ) async -> String? {
        let copyUrl = await Rclone.getInstance().getRcUrl().appendingPathComponent("sync/copy")
        var request = URLRequest(url: copyUrl)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if !password.isEmpty {
            let loginString = "\(defaultUser):\(password)"
            if let loginData = loginString.data(using: .utf8) {
                request.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }

        let json: [String: Any] = [
            "srcFs": "\(remote):\(remotePath)",
            "dstFs": destFolder.path,
            "createEmptySrcDirs": true,
            "_config": ["IgnoreChecksum": true]
        ]

        print("📋 [Drag] sync/copy JSON: \(json)")
        request.httpBody = try? JSONSerialization.data(withJSONObject: json)
        request.timeoutInterval = 600 // 10 minutes

        do {
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode >= 400 {
                let responseBody = String(data: data, encoding: .utf8) ?? "Unknown error"
                print("❌ [Drag] sync/copy failed: \(responseBody)")
                return responseBody
            }
            return nil
        } catch {
            print("❌ [Drag] sync/copy error: \(error)")
            return error.localizedDescription
        }
    }

    // MARK: - Internal drag & drop (move within / between remote views)

    /// Own-process payload describing rows dragged from a RemoteFilesView.
    /// Lets an in-app drop become a server-side move/copy; without it the
    /// drop falls into the Finder-export path, which downloads the items
    /// into a temp folder named "<remote> - <folder>" and re-uploads that
    /// whole folder into the destination.
    struct InternalDragPayload: Codable {
        struct Item: Codable {
            let path: String
            let name: String
            let isDir: Bool
            let size: Int64
        }
        let sourceRemote: String
        let items: [Item]
    }

    static let internalDragTypeID = "com.blainemiller.enterspace.remote-files-drag"
    static let internalDragUTType = UTType(exportedAs: internalDragTypeID)

    /// Row drop target: accepts internal drags onto folder rows only, so
    /// everything else (external file drops, drops on plain files) keeps
    /// flowing to the list-level handler.
    struct InternalMoveDropDelegate: DropDelegate {
        let isEligible: Bool
        let onPerform: ([NSItemProvider]) -> Bool

        func validateDrop(info: DropInfo) -> Bool {
            isEligible && info.hasItemsConforming(to: [RemoteFilesView.internalDragUTType])
        }

        func performDrop(info: DropInfo) -> Bool {
            onPerform(info.itemProviders(for: [RemoteFilesView.internalDragUTType]))
        }
    }

    private func registerInternalDragPayload(on provider: NSItemProvider, files: [RemoteFile]) {
        let payload = InternalDragPayload(
            sourceRemote: remote,
            items: files.map { .init(path: $0.path, name: $0.name, isDir: $0.isDir, size: $0.size) }
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        provider.registerDataRepresentation(
            forTypeIdentifier: Self.internalDragTypeID,
            visibility: .ownProcess
        ) { completion in
            completion(data, nil)
            return nil
        }
    }

    /// Decodes the internal payload off the providers and performs the
    /// move/copy on the main queue. Returns false when no internal payload
    /// is present so the caller can fall back to its normal handling.
    private func handleInternalDrop(_ providers: [NSItemProvider], intoDirPath rawDirPath: String) -> Bool {
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(Self.internalDragTypeID)
        }) else { return false }
        _ = provider.loadDataRepresentation(forTypeIdentifier: Self.internalDragTypeID) { data, _ in
            guard let data = data,
                  let payload = try? JSONDecoder().decode(InternalDragPayload.self, from: data) else { return }
            DispatchQueue.main.async {
                performInternalDrop(payload: payload, intoDirPath: rawDirPath)
            }
        }
        return true
    }

    private func performInternalDrop(payload: InternalDragPayload, intoDirPath rawDirPath: String) {
        let movable = RemoteFilesTransfers.movableDropItems(payload: payload, intoRemote: remote, intoDirPath: rawDirPath)
        guard !movable.isEmpty else { return }

        isLoading = true
        RemoteFilesTransfers.performInternalDrop(payload: payload, items: movable, intoRemote: remote, intoDirPath: rawDirPath) { failures in
            isLoading = false
            if !failures.isEmpty {
                errorMessage = "Could not move: \(failures.joined(separator: ", "))"
                showingAlert = true
            }
            loadFiles(refresh: true)
        }
    }

    private func createMultiFileProvider(files: [RemoteFile]) -> NSItemProvider {
        let sanitizedFolderName = RemoteFilesLogic.dragExportFolderName(remoteDisplayName: remoteDisplayName, path: path)

        let provider = NSItemProvider()
        provider.suggestedName = sanitizedFolderName
        let capturedRemote = self.remote
        let rcBaseURL = Rclone.getInstance().appRcUrl
        let password = Rclone.getInstance().sharedPassword
        let totalSize = files.reduce(Int64(0)) { $0 + $1.size }

        let downloadMultiFiles: @Sendable (_ completion: @escaping (URL?, Error?) -> Void) -> Progress = { completion in
            RemoteFilesTransfers.exportMultiple(files: files, remote: capturedRemote, folderName: sanitizedFolderName,
                                                rcBaseURL: rcBaseURL, password: password, totalSize: totalSize,
                                                completion: completion)
        }

        // Register as folder type so Finder copies the directory properly.
        // MUST be registered before the internal payload — see onDrag: fidelity
        // order decides what Finder materializes.
        provider.registerFileRepresentation(forTypeIdentifier: UTType.folder.identifier, fileOptions: [], visibility: .all) { completion in
            return downloadMultiFiles { url, error in
                completion(url, false, error)
            }
        }
        registerInternalDragPayload(on: provider, files: files)
        return provider
    }

    private func recursiveRemoteSearch(at directory: URL, matcher: FileSearchMatcher, decodeBase64: Bool) async throws {
        // Check if task was cancelled before starting
        guard !Task.isCancelled else {
            return
        }

        // Get contents of current directory using rclone
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<(Error?, [RemoteFile]), Never>) in
            RemoteFiles.load(remote: remote, path: directory) { error, files in
                if let error = error {
                    continuation.resume(returning: (error, []))
                } else {
                    continuation.resume(returning: (nil, files))
                }
            }
        }

        // Check if task was cancelled after directory load
        guard !Task.isCancelled else {
            return
        }

        if let error = result.0 {
            throw error
        }

        let files = result.1

        for file in files {
            // Check if task was cancelled during iteration
            guard !Task.isCancelled else {
                return
            }

            let nameToSearch = decodeBase64 ? file.decodedDisplayName : file.name
            if matcher.matches(nameToSearch) {
                // Memory budget: keep at most `maxSearchResults` in the
                // in-memory @Published array (so SwiftUI doesn't have to
                // diff a million-row list). Surplus matches still get
                // recorded — they go to the encrypted on-disk overflow
                // store, which the UI can page in via "show more". This
                // way the search keeps walking and ALL matches stay
                // accessible — we just don't keep them all resident.
                await MainActor.run {
                    if searchResults.count < Self.maxSearchResults {
                        searchResults.append(file)
                    } else {
                        searchTruncated = true
                        spillSearchOverflow(file)
                    }
                }
            }

            if file.isDir {
                let subPath = directory.appendingPathComponent(file.name)
                try await recursiveRemoteSearch(at: subPath, matcher: matcher, decodeBase64: decodeBase64)
            }
        }
    }

    /// Drain the next batch of overflow search results from the encrypted
    /// on-disk list back into the in-memory `searchResults` array so the
    /// user can interact with them. Drains the OLDEST overflow rows
    /// first (they were the earliest tree-walked matches).
    private func loadMoreSearchOverflow() {
        guard let store = searchOverflowStore else { return }
        let pageSize = 5_000
        let next = store.read(offset: 0, limit: pageSize)
        guard !next.isEmpty else { return }
        searchResults.append(contentsOf: next)
        // Trim from disk so the same page isn't returned again — and so
        // memory used by the disk file is reclaimed as the user pages
        // through it.
        let remainingTotal = max(0, store.count() - next.count)
        store.trim(keepingMostRecent: remainingTotal)
        if remainingTotal == 0 {
            // Fully drained — tear down the store and reset the flag so
            // the footer disappears.
            searchOverflowStore?.close()
            searchOverflowStore = nil
            searchTruncated = false
        }
    }

    /// Append a search result that overflowed the in-memory cap to an
    /// encrypted disk-backed list. Lazily-initialized so we only pay the
    /// SQLite open cost when overflow actually happens.
    private func spillSearchOverflow(_ file: RemoteFile) {
        if searchOverflowStore == nil {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("EnterSpaceSearch", isDirectory: true)
                .appendingPathComponent("overflow-\(UUID().uuidString).sqlite")
            searchOverflowStore = try? EncryptedDiskList<RemoteFile>(
                at: url,
                rotatingPassword: false,
                passwordProvider: { Rclone.getInstance().sharedPassword }
            )
        }
        searchOverflowStore?.append(file)
    }

}

// MARK: - Preview Extensions


// MARK: - Transfer Progress View

struct TransferProgressView: View {
    let contextId: String // Only show operations for this context/window
    @ObservedObject var copyManager = FileCopyManager.shared

    private var contextOperations: [CopyOperation] {
        copyManager.operations(forContext: contextId)
    }

    private var activeCount: Int {
        copyManager.activeOperationsCount(forContext: contextId)
    }

    private var completedCount: Int {
        copyManager.completedOperationsCount(forContext: contextId)
    }

    private var failedCount: Int {
        copyManager.failedOperationsCount(forContext: contextId)
    }

    var body: some View {
        if copyManager.hasOperations(forContext: contextId) {
            VStack(spacing: 0) {
                // Header
                HStack {
                    Image(systemName: "arrow.up.arrow.down.circle.fill")
                        .foregroundColor(.blue)
                        .font(.caption)

                    Text("Transfers")
                        .font(.caption)

                    Spacer()

                    // Summary badges
                    if activeCount > 0 {
                        HStack(spacing: 4) {
                            ProgressView()
                                .scaleEffect(0.5)
                                .frame(width: 10, height: 10)
                            Text("\(activeCount)")
                                .font(.caption2)
                                .foregroundColor(.blue)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.1))
                        .cornerRadius(4)
                    }

                    if completedCount > 0 {
                        HStack(spacing: 2) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption2)
                                .foregroundColor(.green)
                            Text("\(completedCount)")
                                .font(.caption2)
                                .foregroundColor(.green)
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.green.opacity(0.1))
                        .cornerRadius(4)
                    }

                    // Expand/collapse button
                    Button(action: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            copyManager.isExpanded.toggle()
                        }
                    }) {
                        Image(systemName: copyManager.isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)

                    // Clear completed button
                    if completedCount > 0 {
                        Button(action: {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                copyManager.removeCompletedOperations(forContext: contextId)
                            }
                        }) {
                            Image(systemName: "checkmark.circle")
                                .font(.caption2)
                                .foregroundColor(.green)
                        }
                        .buttonStyle(.plain)
                        .help("Clear completed transfers")
                    }

                    // Clear failed button
                    if failedCount > 0 {
                        Button(action: {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                copyManager.removeFailedOperations(forContext: contextId)
                            }
                        }) {
                            Image(systemName: "xmark.circle")
                                .font(.caption2)
                                .foregroundColor(.red)
                        }
                        .buttonStyle(.plain)
                        .help("Clear failed transfers")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.blue.opacity(0.05))

                Divider()

                // Expanded content with dynamic height based on active transfers
                if copyManager.isExpanded {
                    let rowHeight: CGFloat = 52
                    let contentHeight = min(300, max(rowHeight, CGFloat(contextOperations.count) * rowHeight + 8))

                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(contextOperations) { operation in
                                TransferOperationRow(operation: operation)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                    }
                    .frame(height: contentHeight)
                    #if os(macOS)
                    .background(Color(NSColor.controlBackgroundColor).opacity(0.5))
                    #else
                    .background(Color(.secondarySystemBackground).opacity(0.5))
                    #endif
                    .transition(.move(edge: .top).combined(with: .opacity))

                    Divider()
                }
            }
        }
    }
}

struct TransferOperationRow: View {
    let operation: CopyOperation
    @ObservedObject var copyManager = FileCopyManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                // Status icon
                statusIcon

                // File name
                Text(operation.fileName)
                    .font(.caption2)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                // Cancel button for active transfers
                if operation.status == .copying || operation.status == .pending {
                    Button(action: {
                        withAnimation {
                            copyManager.cancelOperation(operationId: operation.id)
                        }
                    }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Cancel transfer")
                }

                // Progress or status
                if operation.status == .copying {
                    if operation.totalBytes > 0 {
                        Text("\(Int(operation.progress * 100))%")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                    // Indeterminate ops (deletes) show no percentage — just the spinner from statusIcon
                } else if operation.status == .completed {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundColor(.green)
                } else if operation.status == .failed {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption2)
                        .foregroundColor(.red)
                } else if operation.status == .cancelled {
                    Image(systemName: "minus.circle.fill")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }

            // Progress bar (only for active transfers with known total)
            if operation.status == .copying {
                if operation.totalBytes > 0 {
                    ProgressView(value: operation.progress)
                        .progressViewStyle(.linear)
                        .tint(.blue)
                        .scaleEffect(y: 0.5)
                } else {
                    // Indeterminate progress (e.g., directory deletes)
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(.blue)
                        .scaleEffect(y: 0.5)
                }
            }

            // Size info (only for transfers with known sizes)
            if operation.totalBytes > 0 && operation.status == .copying {
                Text(formatBytes(operation.bytesTransferred) + " / " + formatBytes(operation.totalBytes))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(operationBackgroundColor)
        .cornerRadius(4)
    }

    private var statusIcon: some View {
        Group {
            switch operation.status {
            case .pending:
                Image(systemName: "clock")
                    .foregroundColor(.secondary)
            case .copying:
                ProgressView()
                    .scaleEffect(0.5)
                    .frame(width: 10, height: 10)
            case .completed:
                Image(systemName: "doc.fill")
                    .foregroundColor(.green)
            case .failed:
                Image(systemName: "exclamationmark.circle")
                    .foregroundColor(.red)
            case .cancelled:
                Image(systemName: "minus.circle")
                    .foregroundColor(.orange)
            }
        }
        .font(.caption2)
        .frame(width: 12)
    }

    private var operationBackgroundColor: Color {
        switch operation.status {
        case .pending:
            return Color.gray.opacity(0.05)
        case .copying:
            return Color.blue.opacity(0.05)
        case .completed:
            return Color.green.opacity(0.05)
        case .failed:
            return Color.red.opacity(0.05)
        case .cancelled:
            return Color.orange.opacity(0.05)
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.includesUnit = true
        return formatter.string(fromByteCount: bytes)
    }
}

// MARK: - Public Link Sheet
// Note: StoredPublicLink and PublicLinkStorage are now in EnterSpaceShared/PublicLinkShared.swift

struct PublicLinkSheet: View {
    let file: RemoteFile?
    let remote: String
    let path: URL
    @Binding var selectedExpiration: String
    @Binding var generatedLink: String?
    @Binding var errorMessage: String?
    @Binding var isGenerating: Bool
    let rcloneManager: RcloneManager

    @Environment(\.dismiss) private var dismiss

    private var filePath: String {
        guard let file = file else { return "" }
        // If the file's path property contains directory separators (not just the filename),
        // use it directly - this handles FPE-created temp files with full paths
        if file.path.contains("/") && file.path != file.name {
            let fullPath = file.path
            return fullPath.hasPrefix("/") ? String(fullPath.dropFirst()) : fullPath
        }
        // Otherwise construct from current directory + filename
        let fullPath = path.appendingPathComponent(file.name).path
        return fullPath.hasPrefix("/") ? String(fullPath.dropFirst()) : fullPath
    }

    var body: some View {
        if let file = file {
            PublicLinkContentView(
                remoteName: remote,
                filePath: filePath,
                fileName: file.name,
                rcloneManager: rcloneManager,
                onDismiss: { dismiss() }
            )
            #if os(macOS)
            .frame(minWidth: 450, idealWidth: 500, minHeight: 450, idealHeight: 500)
            #endif
        }
    }
}


// MARK: - Preview Extensions

#if DEBUG
struct RemoteFilesView_Previews: PreviewProvider {
    static var previews: some View {
        RemoteFilesView(
            remote: "test_remote",
            isPresented: .constant(true)
        )
    }
}
#endif

// MARK: - Download Progress Delegate

/// URLSessionDownloadDelegate that provides real-time progress updates for drag-and-drop file downloads.
/// Uses native URLSession chunked callbacks instead of byte-by-byte async iteration.
class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate {
    let progress: Progress
    let operationId: UUID
    let destinationURL: URL
    var fileName: String = ""
    var completion: ((URL?, Error?) -> Void)?
    private var lastUIUpdate: CFAbsoluteTime = 0

    init(progress: Progress, operationId: UUID, destinationURL: URL) {
        self.progress = progress
        self.operationId = operationId
        self.destinationURL = destinationURL
        super.init()
    }

    /// Required so downloads from the loopback RC over HTTPS aren't
    /// rejected by ATS. Lives here (rather than as a free function on
    /// the trust helper) because URLSession only allows one delegate
    /// instance per session.
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if !CertificateTrustHelper.handleServerTrustChallenge(challenge, completionHandler: completionHandler) {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            progress.totalUnitCount = totalBytesExpectedToWrite
        }
        progress.completedUnitCount = totalBytesWritten

        // Throttle UI updates to ~4 per second
        let now = CFAbsoluteTimeGetCurrent()
        guard (now - lastUIUpdate) >= 0.25 else { return }
        lastUIUpdate = now

        let opId = operationId
        let written = totalBytesWritten
        let expected = totalBytesExpectedToWrite
        Task { @MainActor in
            FileCopyManager.shared.updateProgress(operationId: opId, bytesTransferred: written, totalBytes: expected > 0 ? expected : written)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: location, to: destinationURL)

            progress.completedUnitCount = progress.totalUnitCount
            let downloaded = progress.completedUnitCount
            let total = progress.totalUnitCount
            let name = fileName
            let opId = operationId

            print("✅ [Drag] Download complete: \(name) (\(downloaded) bytes)")
            Task { @MainActor in
                FileCopyManager.shared.updateProgress(operationId: opId, bytesTransferred: downloaded, totalBytes: total > 0 ? total : downloaded)
                FileCopyManager.shared.completeOperation(operationId: opId)
            }
            completion?(destinationURL, nil)
        } catch {
            print("❌ [Drag] Failed to move downloaded file: \(error.localizedDescription)")
            completion?(nil, error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            print("❌ [Drag] Download failed: \(fileName) — \(error.localizedDescription)")
            completion?(nil, error)
        }
    }
}

/// URLSessionDownloadDelegate for multi-file downloads. Tracks per-file progress
/// as an offset within the overall batch total, updating FileCopyManager in real time.
class MultiFileDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    let overallProgress: Progress
    let operationId: UUID
    let destinationURL: URL
    let previousBytesDownloaded: Int64
    let overallTotalBytes: Int64
    var completion: ((URL?, Error?) -> Void)?
    var downloadError: ((Error) -> Void)?
    private var lastUIUpdate: CFAbsoluteTime = 0

    init(overallProgress: Progress, operationId: UUID, destinationURL: URL, previousBytesDownloaded: Int64, overallTotalBytes: Int64) {
        self.overallProgress = overallProgress
        self.operationId = operationId
        self.destinationURL = destinationURL
        self.previousBytesDownloaded = previousBytesDownloaded
        self.overallTotalBytes = overallTotalBytes
        super.init()
    }

    /// Server-trust pin for the loopback RC's self-signed cert. See
    /// DownloadProgressDelegate.urlSession(didReceive:) for context.
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if !CertificateTrustHelper.handleServerTrustChallenge(challenge, completionHandler: completionHandler) {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let overallWritten = previousBytesDownloaded + totalBytesWritten
        overallProgress.completedUnitCount = overallWritten

        // Throttle UI updates to ~4 per second
        let now = CFAbsoluteTimeGetCurrent()
        guard (now - lastUIUpdate) >= 0.25 else { return }
        lastUIUpdate = now

        let opId = operationId
        let total = overallTotalBytes
        Task { @MainActor in
            FileCopyManager.shared.updateProgress(operationId: opId, bytesTransferred: overallWritten, totalBytes: total > 0 ? total : overallWritten)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: location, to: destinationURL)
            completion?(destinationURL, nil)
        } catch {
            completion?(nil, error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            downloadError?(error)
        }
    }
}

// MARK: - Bulk rename

/// Pattern-driven rename for a multi-selection. Two modes: a token pattern
/// (`{name}` original base name, `{n}` counter, `{ext}` extension — the
/// extension is re-appended automatically when the pattern omits `{ext}`) and
/// find & replace (extension preserved). Live preview with conflict detection:
/// duplicate targets inside the batch, collisions with files already in the
/// folder, or a target that is another selected item's current name (renames
/// run one at a time, so that would clobber) disable Apply — no partial
/// surprises on the remote. The rules live in `BulkRenamePlanner`, which is
/// what the unit tests exercise; this view only renders its plan.
struct BulkRenameSheet: View {
    let files: [RemoteFile]
    let existingNames: Set<String>
    let displayName: (RemoteFile) -> String
    let onApply: ([(file: RemoteFile, newDisplayName: String)]) -> Void

    private enum Mode: String, CaseIterable, Identifiable {
        case pattern, replace
        var id: String { rawValue }
        var label: String {
            switch self {
            case .pattern: return String(localized: "Pattern")
            case .replace: return String(localized: "Find & Replace")
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode = .pattern
    @State private var pattern = "{name}"
    @State private var counterStart = 1
    @State private var findText = ""
    @State private var replaceText = ""

    /// The selection as the planner sees it — what the user sees, in order.
    private var items: [BulkRenamePlanner.Item] {
        files.map { BulkRenamePlanner.Item(displayName: displayName($0), isDir: $0.isDir, path: $0.path) }
    }

    private var plannerMode: BulkRenamePlanner.Mode {
        switch mode {
        case .pattern: return .pattern(pattern, counterStart: counterStart)
        case .replace: return .replace(find: findText, with: replaceText)
        }
    }

    /// Single source of truth for the preview, the conflict set, the count on
    /// the button and what Apply hands back — all from `BulkRenamePlanner`, so
    /// the sheet cannot disagree with the unit-tested rules.
    private var plan: BulkRenamePlanner.Plan {
        BulkRenamePlanner.plan(mode: plannerMode, items: items, existingNames: existingNames)
    }

    var body: some View {
        let plan = self.plan
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename \(files.count) Items")
                .font(.headline)

            Picker("Mode", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if mode == .pattern {
                TextField(String(localized: "Pattern"), text: $pattern)
                    .textFieldStyle(.roundedBorder)
                    #if os(iOS)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    #endif
                Stepper(value: $counterStart, in: 0...9999) {
                    Text("Start counting at \(counterStart)")
                }
                Text("{name} original name · {n} counter · {ext} extension (re-added automatically when omitted)")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                TextField(String(localized: "Find"), text: $findText)
                    .textFieldStyle(.roundedBorder)
                TextField(String(localized: "Replace with"), text: $replaceText)
                    .textFieldStyle(.roundedBorder)
                Text("Applies to the name; extensions are preserved.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(plan.entries.prefix(30)), id: \.item.path) { entry in
                        HStack(spacing: 6) {
                            Text(entry.item.displayName)
                                .lineLimit(1)
                                .foregroundColor(.secondary)
                            Image(systemName: "arrow.right")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Text(entry.newDisplayName)
                                .lineLimit(1)
                                .foregroundColor(plan.conflicts.contains(entry.newDisplayName)
                                                 ? .red : (entry.isChanged ? .primary : .secondary))
                        }
                        .font(.caption)
                    }
                    if files.count > 30 {
                        Text("…and \(files.count - 30) more")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120, maxHeight: 220)

            if !plan.conflicts.isEmpty {
                Label("Some names collide — fix the pattern before applying.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundColor(.red)
            }

            HStack {
                Button(String(localized: "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(String(localized: "Rename \(plan.changedCount) Items")) {
                    onApply(zip(files, plan.entries).compactMap { file, entry -> (file: RemoteFile, newDisplayName: String)? in
                        entry.isChanged ? (file: file, newDisplayName: entry.newDisplayName) : nil
                    })
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!plan.canApply)
            }
        }
        .padding(20)
        .frame(minWidth: 440, idealWidth: 520)
    }
}

#if DEBUG
// MARK: - Unit-test command channel

/// Lets a unit test that hosts the browser drive its actions the way the
/// toolbar, context menu and dialogs would, and read the resulting state back.
/// The actions are private and run off `@State` that only the view can reach,
/// so without this a hosted browser can only be looked at. DEBUG builds only;
/// the symbols do not exist in Release.
extension RemoteFilesView {
    static let testCommandName = Notification.Name("RemoteFilesView.testCommand")

    enum TestCommand {
        case snapshot
        case refresh
        case navigate(String)
        case back
        case tapFolder(String)
        case selectAll
        case select([String])
        case copySelected, cutSelected, paste, clearClipboard
        case deleteSelected
        case renameSelected(to: String)
        case newFolder(String)
        case newFile(String)
        case duplicate(String)
        case importFiles([URL])
        case drop([NSItemProvider])
        case internalDrop(paths: [String], intoDir: String)
        case exportProvider(paths: [String], completion: (URL?, Error?) -> Void)
        case bulkRename([(path: String, newName: String)])
        case search(String)
        case showHidden(Bool)
        case decodeBase64(Bool)
    }

    struct TestSnapshot {
        let path: String
        let fileNames: [String]
        let visibleNames: [String]
        let selected: Set<String>
        let isSelectionMode: Bool
        let isLoading: Bool
        let alert: String?
        let success: String?
        let searchResultNames: [String]
        let isSearching: Bool
    }

    /// Post a command to every browser showing `remote`. `reply` gets the
    /// state right after the command ran (asynchronous work lands later).
    /// `openedAt` narrows it to the browser opened at that path, so a view a
    /// previous test left alive never runs the next test's command.
    static func sendTestCommand(_ command: TestCommand, remote: String, openedAt: String? = nil,
                                reply: ((TestSnapshot) -> Void)? = nil) {
        NotificationCenter.default.post(name: testCommandName, object: nil, userInfo: [
            "command": command, "remote": remote, "openedAt": openedAt as Any, "reply": reply as Any,
        ])
    }

    fileprivate func handleTestCommand(_ note: Notification) {
        guard let info = note.userInfo, let command = info["command"] as? TestCommand,
              (info["remote"] as? String) == remote else { return }
        if let openedAt = info["openedAt"] as? String, openedAt != testOpenedPath { return }
        switch command {
        case .snapshot: break
        case .refresh: loadFiles(refresh: true)
        case .navigate(let p): path = URL(fileURLWithPath: p)
        case .back: navigateBack()
        case .tapFolder(let name):
            if let file = files.first(where: { $0.isDir && $0.name == name }) { handleFileTap(file) }
        case .selectAll: isSelectionMode = true; selectAllFiles()
        case .select(let paths): isSelectionMode = true; selectedFiles = Set(paths)
        case .copySelected: copySelectedFiles()
        case .cutSelected: cutSelectedFiles()
        case .paste: pasteFiles()
        case .clearClipboard: clearClipboard()
        case .deleteSelected: prepareDeleteFiles(); deleteFiles()
        case .renameSelected(let name):
            fileToRename = nil
            prepareRenameFile()
            guard fileToRename != nil else { break }
            renameText = name
            renameFile()
        case .newFolder(let name): newFolderName = name; createFolder()
        case .newFile(let name): newFileNameInput = name; createNewFile()
        case .duplicate(let p):
            if let file = files.first(where: { $0.path == p }) { duplicateFile(file) }
        case .importFiles(let urls): handleFileImport(.success(urls))
        case .drop(let providers): handleDropProviders(providers)
        case .internalDrop(let paths, let dir):
            let rows = files.filter { paths.contains($0.path) }
            let provider = NSItemProvider()
            registerInternalDragPayload(on: provider, files: rows)
            _ = handleInternalDrop([provider], intoDirPath: dir)
        case .exportProvider(let paths, let completion):
            let rows = files.filter { paths.contains($0.path) }
            let provider = createMultiFileProvider(files: rows)
            _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.folder.identifier) { url, error in
                completion(url, error)
            }
        case .bulkRename(let renames):
            let plan = renames.compactMap { entry -> (file: RemoteFile, newDisplayName: String)? in
                files.first { $0.path == entry.path }.map { (file: $0, newDisplayName: entry.newName) }
            }
            performBulkRename(plan)
        case .search(let text): searchText = text
        case .showHidden(let on): showHiddenFiles = on
        case .decodeBase64(let on): decodeBase64Names = on
        }
        if let reply = info["reply"] as? (TestSnapshot) -> Void {
            reply(TestSnapshot(
                path: path.path, fileNames: files.map(\.name), visibleNames: filteredFiles.map(\.name),
                selected: selectedFiles, isSelectionMode: isSelectionMode, isLoading: isLoading,
                alert: showingAlert ? errorMessage : nil, success: showingSuccessAlert ? successMessage : nil,
                searchResultNames: searchResults.map(\.name), isSearching: isSearching))
        }
    }
}
#endif

/// Menu content that is only re-evaluated when `key` changes. SwiftUI skips an `Equatable` view's body when
/// its `==` says nothing changed, so an unrelated redraw of the screen no longer rebuilds an open menu —
/// which is what snapped it back to the top. The content value is captured when the key last changed;
/// its actions act on the live state, so a stale label is the only cost of a missed input.
private struct StableMenuContent<Content: View>: View, Equatable {
    let key: AnyHashable
    let content: Content

    static func == (lhs: StableMenuContent<Content>, rhs: StableMenuContent<Content>) -> Bool {
        lhs.key == rhs.key
    }

    var body: some View { content }
}
