//
//  LocalFilesView.swift
//  Enter Space
//
//  Created by Claude on 8/24/25.
//

import SwiftUI
import QuickLook
import UniformTypeIdentifiers
import MediaStream
#if os(iOS)
import UIKit
#endif

// Make URL work with .sheet(item:)
extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}

struct LocalFilesView: View {
    @Binding var isPresented: Bool
    let bookmarkURL: URL?
    let bookmarkName: String?
    
    @State private var path: URL
    @State private var files: [LocalFile] = []
    @State private var isLoading = false
    @State private var searchText = ""
    @State private var isSearchPresented = false
    @AppStorage(FileSearchWildcardSettings.levelKey) private var wildcardLevelRaw = WildcardLevel.any.rawValue
    @AppStorage(FileSearchWildcardSettings.customKey) private var wildcardCustomPattern = ""
    @State private var selectedFiles: Set<String> = []
    /// Where the last click landed; Shift-click extends from here.
    @State private var selectionAnchor: String?
    @State private var isSelectionMode = false
    @State private var searchResults: [LocalFile] = []
    @State private var isSearching = false
    @State private var showingNewFolder = false
    @State private var newFolderName = ""
    @State private var showingNewFile = false
    @State private var newFileNameInput = ""
    @State private var newlyCreatedFileURL: URL?
    @State private var showingOpenInEditorConfirmation = false
    @State private var errorMessage: String?
    @State private var showingAlert = false
    @State private var successMessage: String?
    @State private var showingSuccessAlert = false
    @State private var showingFileImporter = false
    @State private var sortOrder: SortOrder = .name
    @State private var showHiddenFiles = false
    @State private var sortAscending = true
    @State private var selectedURL: URL?
    @State private var showingTextEditor = false
    @State private var editingFileURL: URL?
    /// iOS-only: drives the multi-session editor cover. macOS uses individual NSWindows.
    @State private var showingMultiSessionEditor = false
    @State private var fileInfoTarget: FileInfoTarget?
    @State private var showingDeleteConfirmation = false
    @State private var showingRenameAlert = false
    @State private var fileToRename: LocalFile?
    @State private var newFileName = ""
#if os(macOS)
    @State private var fileToDelete: LocalFile?
    @State private var showingFileDeleteConfirmation = false
    @Environment(\.openWindow) private var openWindow
#endif
    @StateObject private var clipboardManager = ClipboardManager.shared
    @State private var showingCreateEncryptedRemote = false
    @State private var encryptedRemoteName = ""
    @State private var encryptionPassword = ""
    @State private var selectedFolderForEncryption: LocalFile? = nil
    @EnvironmentObject private var rcloneManager: RcloneManager
    @State private var searchDebounceTask: Task<Void, Never>? = nil
    @State private var currentSearchTask: Task<Void, Never>? = nil
    @AppStorage("enableRecursiveSearch") private var enableRecursiveSearch: Bool = true

    // Drop target state for iOS (needed because List blocks onDrop)
    @State private var isDropTargeted = false

    // Media Gallery state
    @State private var showingMediaGallery = false
    @State private var mediaGalleryItems: [any MediaItem] = []
    @State private var mediaGalleryInitialIndex: Int? = nil
    @State private var mediaGalleryCurrentIndex: Int = 0  // Track current index for restoration

    // Ephemeral gallery target — used for CBZ comic archives, which extract
    // to a temp folder and open through the same MediaGallery surface as
    // any other folder of images.
    @State private var ephemeralGalleryTarget: MediaGalleryTarget? = nil
    @State private var cbzLoadingTitle: String? = nil
    @State private var cbzLoadingError: String? = nil

    enum SortOrder {
        case name, date, size
    }
    
    struct LocalFile: Identifiable {
        let id = UUID()
        let url: URL
        let name: String
        let isDirectory: Bool
        let size: Int64
        let modificationDate: Date
        
        var remoteFile: RemoteFile {
            RemoteFile(
                path: url.path,
                name: name,
                size: size,
                mimeType: isDirectory ? "inode/directory" : "application/octet-stream",
                modTime: ISO8601DateFormatter().string(from: modificationDate),
                isDir: isDirectory
            )
        }
    }
    
    /// UI state a host can start the browser in, so a test can render the
    /// selection toolbar, a search, a sort order or an alert without tapping.
    struct Seed {
        var searchText = ""
        var selectionMode = false
        var sortOrder: SortOrder = .name
        var sortAscending = true
        var showHidden = false
        var showingNewFolder = false
        var showingNewFile = false
        var errorMessage: String?
        var successMessage: String?
        var fileInfoURL: URL?
        var renameTarget: LocalFile?
        var deleteTarget: LocalFile?
        var showingEncryptedRemote = false

        init() {}
    }

    init(isPresented: Binding<Bool>, bookmarkURL: URL? = nil, bookmarkName: String? = nil, seed: Seed = Seed()) {
        self._isPresented = isPresented
        self.bookmarkURL = bookmarkURL
        self.bookmarkName = bookmarkName
        _searchText = State(initialValue: seed.searchText)
        _isSelectionMode = State(initialValue: seed.selectionMode)
        _sortOrder = State(initialValue: seed.sortOrder)
        _sortAscending = State(initialValue: seed.sortAscending)
        _showHiddenFiles = State(initialValue: seed.showHidden)
        _showingNewFolder = State(initialValue: seed.showingNewFolder)
        _showingNewFile = State(initialValue: seed.showingNewFile)
        _errorMessage = State(initialValue: seed.errorMessage)
        _showingAlert = State(initialValue: seed.errorMessage != nil)
        _successMessage = State(initialValue: seed.successMessage)
        _showingSuccessAlert = State(initialValue: seed.successMessage != nil)
        _fileInfoTarget = State(initialValue: seed.fileInfoURL.flatMap { FileInfoTarget.forLocalFile(url: $0) })
        _fileToRename = State(initialValue: seed.renameTarget)
        _showingRenameAlert = State(initialValue: seed.renameTarget != nil)
        #if os(macOS)
        _fileToDelete = State(initialValue: seed.deleteTarget)
        _showingFileDeleteConfirmation = State(initialValue: seed.deleteTarget != nil)
        #endif
        _showingCreateEncryptedRemote = State(initialValue: seed.showingEncryptedRemote)

        if let bookmarkURL = bookmarkURL {
            print("📂 LocalFilesView init - using bookmark URL: \(bookmarkURL.path)")
            self._path = State(initialValue: bookmarkURL)
        } else {
            let fallbackPath = appGroupUrl ?? documentsUrl
            print("📂 LocalFilesView init - no bookmark URL, using fallback: \(fallbackPath.path)")
            self._path = State(initialValue: fallbackPath)
        }
    }
    
    private var filteredFiles: [LocalFile] {
        LocalFilesLogic.filteredFiles(
            files: files, searchText: searchText, searchResults: searchResults,
            isSearching: isSearching, showHidden: showHiddenFiles,
            sortOrder: sortOrder, ascending: sortAscending,
            matcher: FileSearchWildcardSettings.matcher(for: searchText))
    }

    private var navigationContent: some View {
#if os(iOS)
        NavigationStack {
            mainContentView
                .navigationTitle(bookmarkName ?? "Local Files")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button {
                            navigateBack()
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                    }

                    ToolbarItem(placement: .navigationBarTrailing) {
                        Menu {
                            mainMenuItems
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                    }
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
#else
        mainContentView
            .navigationTitle(bookmarkName ?? "Local Files")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        navigateBack()
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                }

                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        mainMenuItems
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .frame(maxWidth: .infinity)
#endif
    }

    private var mainContentView: some View {
        ZStack {
            VStack(spacing: 0) {
                // Simplified header with condensed breadcrumbs
                simplifiedHeader

                // Show file copy/transfer progress (local operations)
                if !isSelectionMode {
                    FileCopyStatusView(contextId: "local")
                }

                // Show search status if searching
                if isSearching && !isSelectionMode {
                    searchStatusBar
                }

                if !clipboardManager.isEmpty && !isSelectionMode {
                    clipboardStatusBar
                }

                if isLoading && files.isEmpty {
                    ProgressView("Loading files...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    fileListView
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
            print("📥 DROP DETECTED ON MAIN CONTENT - \(providers.count) items")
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
                Text("Drop files here")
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
    private func handleDropProviders(_ providers: [NSItemProvider]) {
        for (index, provider) in providers.enumerated() {
            print("   Provider \(index): \(provider.registeredTypeIdentifiers)")
        }

        // Providers a branch below has already taken. Everything used to be
        // handed to `handleFileDrop` as well, so a file dragged in from Finder
        // was imported TWICE, concurrently, and `importFile` removes the
        // destination before it copies — the two raced into "file exists",
        // "no such file", or a truncated copy.
        var unhandled: [NSItemProvider] = []

        for provider in providers {
            // On iOS, prefer loading data representations directly to avoid temp file cleanup issues
            #if os(iOS)
            // Try image types first (most common drag from Photos)
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                print("   ✅ Has image type - loading data directly")
                loadAndSaveData(from: provider, typeIdentifier: UTType.image.identifier, fallbackExtension: "png")
                continue
            }

            // Try PNG specifically
            if provider.hasItemConformingToTypeIdentifier(UTType.png.identifier) {
                print("   ✅ Has PNG type - loading data directly")
                loadAndSaveData(from: provider, typeIdentifier: UTType.png.identifier, fallbackExtension: "png")
                continue
            }

            // Try JPEG
            if provider.hasItemConformingToTypeIdentifier(UTType.jpeg.identifier) {
                print("   ✅ Has JPEG type - loading data directly")
                loadAndSaveData(from: provider, typeIdentifier: UTType.jpeg.identifier, fallbackExtension: "jpg")
                continue
            }

            // Try HEIC
            if provider.hasItemConformingToTypeIdentifier(UTType.heic.identifier) {
                print("   ✅ Has HEIC type - loading data directly")
                loadAndSaveData(from: provider, typeIdentifier: UTType.heic.identifier, fallbackExtension: "heic")
                continue
            }
            #endif

            // Handle file URL drops (from Files app)
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                    if let error = error {
                        print("   ❌ Error loading fileURL: \(error)")
                        return
                    }

                    if let url = LocalFilesLogic.droppedFileURL(from: item) {
                        print("   📁 Got file URL: \(url)")
                        #if os(iOS)
                        // On iOS, copy file data immediately to avoid temp file cleanup
                        Task {
                            await self.copyDroppedFileImmediately(from: url, suggestedName: provider.suggestedName)
                        }
                        #else
                        Task {
                            await self.copyDroppedFile(from: url)
                            await self.loadFiles()
                        }
                        #endif
                    }
                }
                continue
            }

            unhandled.append(provider)
        }

        guard !unhandled.isEmpty else { return }
        let remaining = unhandled
        Task {
            await handleFileDrop(providers: remaining)
        }
    }

    #if os(iOS)
    /// Load data directly from provider and save - avoids iOS temp file cleanup issues
    private func loadAndSaveData(from provider: NSItemProvider, typeIdentifier: String, fallbackExtension: String) {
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
                // Generate filename
                let ext = UTType(typeIdentifier)?.preferredFilenameExtension ?? fallbackExtension
                let suggestedName = provider.suggestedName
                let filename: String
                if let name = suggestedName {
                    let baseName = (name as NSString).deletingPathExtension
                    filename = "\(baseName).\(ext)"
                } else {
                    let timestamp = Int(Date().timeIntervalSince1970)
                    filename = "dropped-\(timestamp).\(ext)"
                }

                await self.saveDroppedData(data, filename: filename)
            }
        }
    }

    /// Save dropped data to current path
    private func saveDroppedData(_ data: Data, filename: String) async {
        do {
            try LocalFilesLogic.writeData(data, named: filename, in: path)
            print("✅ Successfully saved dropped file: \(filename)")

            await loadFiles()
        } catch {
            print("❌ Failed to save dropped file: \(error)")
            await MainActor.run {
                errorMessage = String(localized: "Failed to save file: \(error.localizedDescription)")
                showingAlert = true
            }
        }
    }

    /// Copy file data immediately from URL - avoids iOS DragUI temp file cleanup
    private func copyDroppedFileImmediately(from url: URL, suggestedName: String?) async {
        print("   📁 Copying file immediately from: \(url.path)")

        // Start accessing security-scoped resource
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        do {
            // Read the file data immediately before iOS cleans it up
            let data = try Data(contentsOf: url)
            print("   ✅ Read \(data.count) bytes from dropped file")

            let filename = RemoteFilesTransfers.droppedFileName(suggested: suggestedName, url: url)
            await saveDroppedData(data, filename: filename)
        } catch {
            print("   ❌ Failed to copy dropped file: \(error)")
            await MainActor.run {
                errorMessage = String(localized: "Failed to copy file: \(error.localizedDescription)")
                showingAlert = true
            }
        }
    }
    #endif

    private var fileListView: some View {
        List {
            ForEach(filteredFiles) { file in
                fileRow(file: file)
            }
        }
        .listStyle(PlainListStyle())
        .safeAreaInset(edge: .top, spacing: 0) {
            if isSearchPresented || !searchText.isEmpty {
                WildcardSearchBar(searchText: $searchText)
            }
        }
        .searchable(text: $searchText, isPresented: $isSearchPresented, prompt: "Search files")
        .onChange(of: wildcardLevelRaw) { _, _ in rerunSearchForWildcardChange() }
        .onChange(of: wildcardCustomPattern) { _, _ in rerunSearchForWildcardChange() }
        .onChange(of: searchText) { _, newValue in
            if newValue.isEmpty {
                searchResults = []
                isSearching = false
                searchDebounceTask?.cancel()
                currentSearchTask?.cancel()
                return
            }

            // Debounce search input
            searchDebounceTask?.cancel()
            searchDebounceTask = Task {
                try? await Task.sleep(nanoseconds: 200_000_000) // 200ms debounce for faster response
                guard !Task.isCancelled else { return }

                await MainActor.run {
                    // Only start recursive search if enabled
                    if enableRecursiveSearch {
                        isSearching = true
                        performRecursiveSearch(searchText: newValue)
                    }
                    // Local filtering happens automatically via computeFilteredFiles
                }
            }
        }
        .refreshable {
            await loadFiles()
        }
        .onDrop(of: [
            // File URLs and generic types
            UTType.fileURL, UTType.url, UTType.item, UTType.data, UTType.content,
            // Images
            UTType.image, UTType.jpeg, UTType.png, UTType.gif, UTType.heic, UTType.heif,
            UTType.tiff, UTType.bmp, UTType.svg, UTType.rawImage, UTType.ico,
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
    }

    var body: some View {
        navigationContent
            .sensitiveGatedQuickLook($selectedURL)
            .ephemeralMediaGallerySheet(target: $ephemeralGalleryTarget)
            .overlay(alignment: .bottom) {
                if let title = cbzLoadingTitle {
                    cbzPreparingHUD(title: title)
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
#if os(iOS)
        .sheet(isPresented: $showingFileImporter) {
            DocumentPickerView { urls in
                print("📁 Custom document picker returned \(urls.count) URLs")
                let result: Result<[URL], Error> = .success(urls)
                handleFileImport(result)
            }
        }
        .onChange(of: showingFileImporter) { oldValue, newValue in
            print("📁 showingFileImporter changed from \(oldValue) to \(newValue)")
        }
#endif
        #if os(iOS)
        .fullScreenCover(isPresented: $showingMediaGallery) {
            NavigationStack {
                MediaGalleryFullView(
                    mediaItems: mediaGalleryItems,
                    configuration: MediaGalleryConfiguration(
                        slideshowDuration: 5.0,
                        // OVERLAY-not-baked (build 862): the gallery draws the
                        // REAL image with a blur OVERLAY on flagged items and
                        // never persists sensitive thumbnails to disk.
                        sensitiveOverlay: SensitiveMediaGuard.shared.sharedOverlayController()
                    ),
                    initialSlideshowIndex: mediaGalleryInitialIndex,
                    onDismiss: {
                        showingMediaGallery = false
                        mediaGalleryInitialIndex = nil
                        // Clear playback context when gallery is dismissed
                        AudioPlaybackManager.shared.clearNowPlayingContext()
                    },
                    onIndexChange: { newIndex in
                        // Broadcast a pause so the previous slide's media stops.
                        NotificationCenter.default.post(
                            name: MediaPlaybackService.externalPauseNotification,
                            object: nil
                        )

                        mediaGalleryCurrentIndex = newIndex
                        // Update playback context for restoration on foreground
                        if newIndex < mediaGalleryItems.count {
                            let item = mediaGalleryItems[newIndex]
                            let fileName = item.sourceURL?.lastPathComponent ?? "Unknown"
                            AudioPlaybackManager.shared.setNowPlayingContext(
                                remoteName: nil,
                                remotePath: nil,
                                localFileURL: item.sourceURL,
                                fileName: fileName,
                                mediaIndex: newIndex
                            )
                        }
                    }
                )
                // build 861: reveal / "Verify Age to Reveal" / Settings-fallback
                // affordances + bulk-block over the local-files gallery (it
                // presents MediaGalleryFullView directly).
                .sensitiveGalleryAffordances(
                    items: $mediaGalleryItems,
                    currentIndex: mediaGalleryCurrentIndex,
                    bulkBlockKey: "gallery-bulk:local",
                    // Persistent Done over the bulk cover (build 870): fires the
                    // SAME dismiss as MediaGalleryFullView's own close so the
                    // full-screen sensitive cover can never trap the user.
                    onDismiss: {
                        showingMediaGallery = false
                        mediaGalleryInitialIndex = nil
                        AudioPlaybackManager.shared.clearNowPlayingContext()
                    },
                    rebuild: { item in
                        guard let l = item as? LocalFileMediaItem else { return item }
                        return LocalFileMediaItem(
                            url: l.url, filename: l.filename,
                            size: l.fileSize, modificationDate: l.modificationDate
                        )
                    }
                )
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .shouldRestoreMediaPlayer)) { notification in
            // Restore media gallery if it was dismissed but audio is still playing
            guard !showingMediaGallery,
                  let context = notification.userInfo?["context"] as? MediaPlaybackContext,
                  !context.isRemote else {  // Only handle local files
                return
            }
            print("🎵 [LocalFilesView] Restoring media gallery for: \(context.fileName)")
            // Reopen the gallery at the saved index
            mediaGalleryInitialIndex = context.mediaIndex
            if !mediaGalleryItems.isEmpty {
                showingMediaGallery = true
            }
        }
        #endif
        .alert("New Folder", isPresented: $showingNewFolder) {
            TextField("Folder name", text: $newFolderName)
            Button("Create") {
                createNewFolder()
            }
            Button("Cancel", role: .cancel) {
                newFolderName = ""
            }
        }
        .alert("New File", isPresented: $showingNewFile) {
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
                if let url = newlyCreatedFileURL {
                    editingFileURL = url
                }
                newlyCreatedFileURL = nil
            }
            Button("Later", role: .cancel) {
                newlyCreatedFileURL = nil
            }
        } message: {
            Text("Would you like to open '\(newlyCreatedFileURL?.lastPathComponent ?? "")' in the code editor?")
        }
        .alert("Error", isPresented: $showingAlert) {
            Button("OK") { }
        } message: {
            Text(errorMessage ?? "An unknown error occurred")
        }
        .alert("Success", isPresented: $showingSuccessAlert) {
            Button("OK") { }
        } message: {
            Text(successMessage ?? "Operation completed successfully")
        }
        .alert("Rename File", isPresented: $showingRenameAlert) {
            TextField("New name", text: $newFileName)
            Button("Rename") {
                if let file = fileToRename {
                    renameFile(file, to: newFileName)
                }
                newFileName = ""
                fileToRename = nil
            }
            Button("Cancel", role: .cancel) {
                newFileName = ""
                fileToRename = nil
            }
        } message: {
            Text("Enter a new name for '\(fileToRename?.name ?? "")'")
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
        .confirmationDialog("Delete Files", isPresented: $showingDeleteConfirmation) {
            Button("Delete \(selectedFiles.count) item(s)", role: .destructive) {
                deleteSelectedFiles()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Are you sure you want to delete \(selectedFiles.count) selected item(s)? This action cannot be undone.")
        }
#if os(macOS)
        .alert(
            "Move to Trash", 
            isPresented: $showingFileDeleteConfirmation
        ) {
            Button("Cancel", role: .cancel) { 
                fileToDelete = nil
            }
            Button("Move to Trash", role: .destructive) {
                if let file = fileToDelete {
                    deleteFile(file)
                    fileToDelete = nil
                }
            }
        } message: {
            Text("Are you sure you want to move '\(fileToDelete?.name ?? "")' to the trash? You can restore it from the Trash if needed.")
        }
#endif
#if os(iOS)
        .onChange(of: editingFileURL) { _, newURL in
            // Route through the multi-session manager so opening additional
            // files appears as new tabs rather than replacing the editor.
            if let url = newURL {
                CodeEditorSessionManager.shared.open(.local(url))
                showingMultiSessionEditor = true
                editingFileURL = nil
            }
        }
        .fullScreenCover(isPresented: $showingMultiSessionEditor) {
            CodeEditorMultiSessionView(initialTarget: nil)
        }
#else
        .onChange(of: editingFileURL) { _, newURL in
            if let url = newURL {
                print("📝 LocalFilesView opening editor tab with URL: \(url)")
                CodeEditorSessionManager.shared.open(.local(url))
                openWindow(id: "text-editor-window")
                editingFileURL = nil
            }
        }
#endif
        .sheet(item: $fileInfoTarget) { target in
            FileInfoView(target: target)
        }
        #if !os(tvOS)
        // Locking takes config files out of a listing that is already showing.
        .onReceive(NotificationCenter.default.publisher(for: .remoteLockdownEnforced)) { _ in
            Task { await loadFiles() }
        }
        #endif
        .task {
            await loadFiles()
        }
        .onChange(of: path) { _, _ in
            Task {
                await loadFiles()
            }
        }
    }
    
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
                        Text(components[0].name)
                            .foregroundColor(.blue)
                    }
                    
                    Menu {
                        ForEach(Array(components[1..<components.count-2].enumerated()), id: \.offset) { index, component in
                            Button {
                                navigateToComponent(component)
                            } label: {
                                Text(component.name)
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
                                Text(component.name)
                                    .foregroundColor(.blue)
                                if component.url != path {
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
                                Text(component.name)
                                    .foregroundColor(.blue)
                                if component.url != path {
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
                    showingDeleteConfirmation = true
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
            
            Divider()
            
            Button {
                if selectedFiles.count == filteredFiles.count {
                    selectedFiles.removeAll()
                } else {
                    selectAllFiles()
                }
            } label: {
                Label(selectedFiles.count == filteredFiles.count ? "Deselect All" : "Select All (\(filteredFiles.count))", systemImage: selectedFiles.count == filteredFiles.count ? "checklist.unchecked" : "checklist")
            }
            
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

            Divider()

            if isLoading && !files.isEmpty {
                Button {} label: {
                    Label("Loading...", systemImage: "arrow.clockwise")
                }
                .disabled(true)
            } else {
                Button {
                    Task {
                        await loadFiles()
                    }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }

            Button {
                showingNewFolder = true
            } label: {
                Label("New Folder", systemImage: "folder.badge.plus")
            }

            Button {
                showingNewFile = true
            } label: {
                Label("New File", systemImage: "doc.badge.plus")
            }

#if os(iOS)
            Button {
                print("🔘 Import Files button tapped")
                showingFileImporter = true
            } label: {
                Label("Import Files", systemImage: "square.and.arrow.down")
            }
#endif

            if !filteredFiles.filter({ !$0.isDirectory && isLocalMediaFile($0.name) }).isEmpty {
                Button {
                    openMediaGallery()
                } label: {
                    Label("Media Gallery", systemImage: "photo.on.rectangle")
                }
            }

            if !clipboardManager.isEmpty {
                Button {
                    pasteFiles()
                } label: {
                    Label("Paste \(clipboardManager.count) item(s)", 
                         systemImage: clipboardManager.operation == .cut ? "scissors" : "doc.on.doc")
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
                Label(showHiddenFiles ? "Hide Hidden Files" : "Show Hidden Files",
                     systemImage: showHiddenFiles ? "eye.slash" : "eye")
            }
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
        .background(Color.blue.opacity(0.1))
    }

    private var clipboardStatusBar: some View {
        HStack {
            Image(systemName: clipboardManager.operation == .cut ? "scissors" : "doc.on.doc")
                .foregroundColor(.secondary)
            Text(clipboardManager.displayText)
                .font(.caption)
                .foregroundColor(.secondary)
            Spacer()
            Button("Paste") {
                pasteFiles()
            }
            .font(.caption)
            Button("Cancel") {
                clipboardManager.clear()
            }
            .font(.caption)
            .foregroundColor(.red)
        }
        .padding(.horizontal)
        .padding(.vertical, 4)
        .background(Color.gray.opacity(0.1))
    }
    
    private var selectionToolbar: some View {
        Text("\(selectedFiles.count) item\(selectedFiles.count == 1 ? "" : "s") selected")
            .font(.caption)
            .foregroundColor(.secondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
    }
    
    private func fileRow(file: LocalFile) -> some View {
        HStack {
            if isSelectionMode {
                Button {
                    toggleSelection(file: file)
                } label: {
                    Image(systemName: selectedFiles.contains(file.url.path) ? "checkmark.circle.fill" : "circle")
                        .foregroundColor(selectedFiles.contains(file.url.path) ? .blue : .secondary)
                }
                .buttonStyle(.plain)
            }
            
            Image(systemName: file.isDirectory ? "folder.fill" : iconForFile(file.name))
                .foregroundColor(file.isDirectory ? .blue : .gray)
                .frame(width: 30)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .lineLimit(1)
                
                HStack {
                    Text(formatDate(file.modificationDate))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    
                    if !file.isDirectory {
                        Text("• \(formatFileSize(file.size))")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }
            
            Spacer()
            
            if !isSelectionMode {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .opacity(file.isDirectory ? 1 : 0)
            }
        }
        .contentShape(Rectangle())
        .onDrag {
            LocalFilesLogic.dragProvider(for: file.url)
        }
        .onTapGesture {
            if isSelectionMode {
                #if os(macOS)
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    selectedFiles.formUnion(RemoteFilesLogic.rangeSelection(
                        anchor: selectionAnchor, target: file.url.path, among: filteredFiles.map { $0.url.path }))
                    selectionAnchor = file.url.path
                } else {
                    toggleSelection(file: file)
                }
                #else
                toggleSelection(file: file)
                #endif
            } else if file.isDirectory {
                path = file.url
            } else if CBZGalleryOpener.isSupportedComicArchive(file.name) {
                openCBZGallery(file)
            } else {
                selectedURL = file.url
            }
        }
        .contextMenu {
            if !isSelectionMode {
                // Text editor option for all non-binary, non-directory files
                if !file.isDirectory && !isBinaryFile(file.name) {
                    Button {
                        print("📝 Opening text editor for file: \(file.name) at URL: \(file.url)")
                        print("📝 File exists: \(FileManager.default.fileExists(atPath: file.url.path))")
                        editingFileURL = file.url  // This triggers .sheet(item:)
                    } label: {
                        Label(PlanText.paid(String(localized: "Edit Text")), systemImage: "square.and.pencil")
                    }

                    Divider()
                }

                // Restore option for rclone.conf backup files
                if file.name.hasPrefix("rclone.conf_broken_") {
                    Button {
                        restoreRcloneConfig(from: file.url)
                    } label: {
                        Label("Restore as rclone.conf", systemImage: "arrow.clockwise")
                    }

                    Divider()
                }
                
                Button {
                    clipboardManager.addItems([file.remoteFile], from: "local", operation: .copy)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }

                Button {
                    clipboardManager.addItems([file.remoteFile], from: "local", operation: .cut)
                } label: {
                    Label("Cut", systemImage: "scissors")
                }

                Button {
                    duplicateFile(file)
                } label: {
                    Label("Duplicate", systemImage: "plus.square.on.square")
                }

                Button {
                    fileToRename = file
                    newFileName = file.name
                    showingRenameAlert = true
                } label: {
                    Label("Rename", systemImage: "pencil")
                }

                Divider()

                // Create Encrypted Remote option for folders only
                if file.isDirectory {
                    Button {
                        showCreateEncryptedRemote(for: file)
                    } label: {
                        Label("Create Encrypted Remote", systemImage: "lock.shield")
                    }

                    // Folder-only: drop into the gallery and bookmark.
                    // Mirrors the macOS Services / iOS share-sheet entries so
                    // every "Open in Enter Space" surface matches.
                    Button {
                        ShareEntryDispatcher.openMediaGalleryFolder(localURL: file.url)
                    } label: {
                        Label("Open in Media Gallery", systemImage: "photo.on.rectangle")
                    }

                    Button {
                        _ = ShareEntryDispatcher.addFolderBookmark(localURL: file.url)
                    } label: {
                        Label("Add to Enter Space", systemImage: "folder.badge.plus")
                    }

                    #if os(macOS)
                    // A local folder needs no volume: Ari reads the path
                    // directly. Shown only when an app claims ari://.
                    if AriCodeSessionHandoff.isAriInstalled {
                        Button {
                            if !AriCodeSessionHandoff.open(folderAt: file.url.path) {
                                errorMessage = String(localized: "Ari could not be opened.")
                                showingAlert = true
                            }
                        } label: {
                            Label("Open in Ari Code Session", systemImage: "chevron.left.forwardslash.chevron.right")
                        }
                    }
                    #endif

                    Divider()
                }

                // Open in Media Gallery option for media files
                if !file.isDirectory && isLocalMediaFile(file.name) {
                    Button {
                        openMediaGalleryForFile(file)
                    } label: {
                        Label("Open in Media Gallery", systemImage: "photo.on.rectangle")
                    }
                }

                // Comic archive: extracts the CBZ to a temp folder and
                // opens the pages as a Media Gallery session.
                if !file.isDirectory && CBZGalleryOpener.isSupportedComicArchive(file.name) {
                    Button {
                        openCBZGallery(file)
                    } label: {
                        Label("Open as Comic", systemImage: "book.pages")
                    }
                }

                Divider()

                Button {
                    fileInfoTarget = FileInfoTarget.forLocalFile(url: file.url)
                } label: {
                    Label("Get Info", systemImage: "info.circle")
                }

                Divider()

                Button(role: .destructive) {
#if os(macOS)
                    fileToDelete = file
                    // Delay the alert presentation to allow context menu to dismiss first
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        showingFileDeleteConfirmation = true
                    }
#else
                    deleteFile(file)
#endif
                } label: {
#if os(macOS)
                    Label("Move to Trash", systemImage: "trash")
#else
                    Label("Delete", systemImage: "trash")
#endif
                }
            }
        }
    }
    
    // MARK: - Helper Methods
    
    private func loadFiles() async {
        isLoading = true
        defer { isLoading = false }

        do {
            if let bookmarkURL = bookmarkURL {
                // For external volumes, we don't need to start accessing security-scoped resources
                // PowerBox access from NSOpenPanel persists via regular bookmarks
                let isExternalVolume = bookmarkURL.path.hasPrefix("/Volumes/")

                if !isExternalVolume {
                    // Try to start scope, but don't bail on `false` — that
                    // return value means "scope is already active" (e.g.
                    // ShareScopeRetainer started it for a share-extension
                    // folder before we got here), NOT "denied". The real
                    // authority is whether `contentsOfDirectory` below
                    // succeeds; let it surface the actual error if access
                    // genuinely failed.
                    _ = bookmarkURL.startAccessingSecurityScopedResource()
                }
            }

            files = try LocalFilesLogic.listEntries(at: path)
        } catch {
            await MainActor.run {
                errorMessage = String(localized: "Failed to load files: \(error.localizedDescription)")
                showingAlert = true
            }
        }
    }
    
    private func pathComponents() -> [(name: String, url: URL)] {
        LocalFilesLogic.pathComponents(path: path, homeURL: appGroupUrl ?? documentsUrl,
                                       stopPaths: [appGroupUrl?.path, documentsUrl.path])
    }

    private func navigateToComponent(_ component: (name: String, url: URL)) {
        path = component.url
    }
    
    private func navigateBack() {
        // Determine the root directory (bookmark or documents)
        let rootURL = bookmarkURL ?? (appGroupUrl ?? documentsUrl)
        switch LocalFilesLogic.backTarget(path: path, rootURL: rootURL) {
        case .close:
            do { bookmarkURL?.stopAccessingSecurityScopedResource() }
            isPresented = false
        case .go(let url):
            path = url
        }
    }

    private func toggleSelection(file: LocalFile) {
        selectionAnchor = file.url.path
        if selectedFiles.contains(file.url.path) {
            selectedFiles.remove(file.url.path)
        } else {
            selectedFiles.insert(file.url.path)
        }
    }
    
    private func selectAllFiles() {
        selectedFiles = Set(filteredFiles.map { $0.url.path })
    }
    
    private func copySelectedFiles() {
        let selected = files.filter { selectedFiles.contains($0.url.path) }
        let remoteFiles = selected.map { $0.remoteFile }
        clipboardManager.addItems(remoteFiles, from: "local", operation: .copy)
        isSelectionMode = false
        selectedFiles.removeAll()
    }
    
    private func cutSelectedFiles() {
        let selected = files.filter { selectedFiles.contains($0.url.path) }
        let remoteFiles = selected.map { $0.remoteFile }
        clipboardManager.addItems(remoteFiles, from: "local", operation: .cut)
        isSelectionMode = false
        selectedFiles.removeAll()
    }
    
    private func deleteSelectedFiles() {
        let selected = files.filter { selectedFiles.contains($0.url.path) }
        
        for file in selected {
            deleteFile(file)
        }
        
        isSelectionMode = false
        selectedFiles.removeAll()
        
        Task {
            await loadFiles()
        }
    }
    
    private func deleteFile(_ file: LocalFile) {
        do {
            // Store URL before deleting to check for rclone.conf
            let fileURL = file.url
            try FileManager.default.removeItem(at: fileURL)

            // Check if the deleted file was rclone.conf
            checkForRcloneConfigChange(url: fileURL)

            Task {
                await loadFiles()
            }
        } catch {
            errorMessage = String(localized: "Failed to delete \(file.name): \(error.localizedDescription)")
            showingAlert = true
        }
    }

    private func duplicateFile(_ file: LocalFile) {
        Task {
            do {
                let destinationURL = try LocalFilesLogic.duplicate(file.url)
                print("📋 Duplicated: \(file.name) → \(destinationURL.lastPathComponent)")

                await loadFiles()

            } catch {
                await MainActor.run {
                    errorMessage = String(localized: "Failed to duplicate \(file.name): \(error.localizedDescription)")
                    showingAlert = true
                }
            }
        }
    }

    private func renameFile(_ file: LocalFile, to newName: String) {
        do {
            guard let newURL = try LocalFilesLogic.rename(file.url, to: newName) else { return }

            // Check if the renamed file affects rclone.conf
            checkForRcloneConfigChange(url: newURL)
            // Also check if the old file was rclone.conf (in case it was renamed away)
            checkForRcloneConfigChange(url: file.url)

            Task {
                await loadFiles()
            }
        } catch {
            errorMessage = String(localized: "Failed to rename \(file.name): \(error.localizedDescription)")
            showingAlert = true
        }
    }

    /// Check if a file operation affects rclone.conf and trigger reload if so
    private func checkForRcloneConfigChange(url: URL) {
        // Check if this is the rclone.conf file in the app's documents folder
        let documentsPath = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        let configPath = Rclone.getInstance().configPath

        // Check if the URL matches rclone.conf location or if it's named rclone.conf in documents
        if LocalFilesLogic.isRcloneConfig(url, configPath: configPath, documentsPath: documentsPath) {
            print("🔄 rclone.conf changed via file operation, reloading remotes...")
            NotificationCenter.default.post(name: .rcloneConfigChanged, object: nil)
        }
    }

    private func createNewFolder() {
        guard !newFolderName.isEmpty else { return }

        do {
            try LocalFilesLogic.createFolder(named: newFolderName, in: path)
            newFolderName = ""
            Task {
                await loadFiles()
            }
        } catch {
            errorMessage = String(localized: "Failed to create folder: \(error.localizedDescription)")
            showingAlert = true
        }
    }

    private func createNewFile() {
        do {
            switch try LocalFilesLogic.createEmptyFile(named: newFileNameInput, in: path) {
            case .emptyName:
                errorMessage = String(localized: "Please enter a filename")
                showingAlert = true
            case .alreadyExists(let name):
                errorMessage = String(localized: "A file named '\(name)' already exists")
                showingAlert = true
            case .created(let newFileURL):
                print("📄 Created new file: \(newFileURL.path)")
                newFileNameInput = ""

                Task {
                    await loadFiles()
                }

                // Offer to open in editor
                newlyCreatedFileURL = newFileURL
                showingOpenInEditorConfirmation = !PlanText.isFree
            }
        } catch {
            errorMessage = String(localized: "Failed to create file: \(error.localizedDescription)")
            showingAlert = true
        }
    }

    private func pasteFiles() {
        guard !clipboardManager.isEmpty else { return }

        let isCutOperation = clipboardManager.operation == .cut
        let itemsToProcess = clipboardManager.items

        Task {
            for item in itemsToProcess {
                // Add operation to FileCopyManager for progress tracking
                let operationId = await MainActor.run {
                    FileCopyManager.shared.addPasteOperation(
                        contextId: "local",
                        sourcePath: item.file.path,
                        sourceRemote: item.sourceRemote == "local" ? nil : item.sourceRemote,
                        destinationPath: path.appendingPathComponent(item.file.name).path,
                        destinationRemote: nil,
                        fileName: item.file.name,
                        isDirectory: item.file.isDir,
                        totalBytes: item.file.size
                    )
                }

                var success = false
                if item.sourceRemote == "local" {
                    // Local to local copy/move
                    success = await pasteLocalFile(item)
                } else {
                    // Remote to local copy/move
                    success = await pasteRemoteFile(item, operationId: operationId)
                }

                await MainActor.run {
                    if success {
                        FileCopyManager.shared.completeOperation(operationId: operationId)
                    }
                    // Note: failures are handled within pasteLocalFile/pasteRemoteFile
                }
            }

            // Always clean up temp files after successful paste
            // For cut operations, clear the clipboard entirely
            // For copy operations, just clean up temp files but keep clipboard for potential re-paste
            if isCutOperation {
                clipboardManager.clearItemsOnly()
            } else {
                // Clean up temp files after copy operation completes
                // Clipboard items are preserved for potential multiple pastes
                for item in itemsToProcess where item.isTemporaryImport {
                    clipboardManager.cleanupTemporaryFile(at: item.file.path)
                }
            }

            await loadFiles()
        }
    }
    
    @discardableResult
    private func pasteLocalFile(_ item: ClipboardItem) async -> Bool {
        print("📋 Pasting local file from: \(item.file.path) to: \(path.appendingPathComponent(item.file.name).path)")

        do {
            // Always copy temporary import files to preserve them for multiple pastes
            let copy = clipboardManager.operation == .copy || item.isTemporaryImport
            let destinationURL = try LocalFilesLogic.pasteLocal(
                sourcePath: item.file.path, name: item.file.name, into: path, copy: copy)
            print("✅ Successfully \(copy ? "copied" : "moved") local file: \(item.file.name)")

            // Check if the pasted file affects rclone.conf
            checkForRcloneConfigChange(url: destinationURL)
            return true
        } catch {
            print("❌ Failed to paste local file: \(error)")
            await MainActor.run {
                errorMessage = String(localized: "Failed to paste \(item.file.name): \(error.localizedDescription)")
                showingAlert = true
            }
            return false
        }
    }

    @discardableResult
    private func pasteRemoteFile(_ item: ClipboardItem, operationId: UUID) async -> Bool {
        // Download from remote and save locally
        let destinationURL = path.appendingPathComponent(item.file.name)
        let progress = Progress(totalUnitCount: 100)

        print("📋 Downloading remote file: \(item.file.name) to: \(destinationURL.path)")

        // If we need access to the destination (for bookmarked folders)
        let didStartDestAccess = path.startAccessingSecurityScopedResource()
        defer {
            if didStartDestAccess {
                path.stopAccessingSecurityScopedResource()
            }
        }

        // Observe progress and update FileCopyManager
        let totalBytes = item.file.size
        let progressObserver = progress.observe(\.fractionCompleted, options: [.new]) { progress, _ in
            Task { @MainActor in
                let bytesTransferred = Int64(Double(totalBytes) * progress.fractionCompleted)
                FileCopyManager.shared.updateProgress(operationId: operationId, bytesTransferred: bytesTransferred, totalBytes: totalBytes)
            }
        }
        defer { progressObserver.invalidate() }

        return await withCheckedContinuation { continuation in
            RemoteFiles.download(
                remote: item.sourceRemote,
                path: URL(string: item.file.path)!,
                destination: destinationURL,
                progress: progress
            ) { error in
                if let error = error {
                    print("❌ Failed to download remote file: \(error)")
                    Task { @MainActor in
                        FileCopyManager.shared.failOperation(operationId: operationId, error: error.localizedDescription)
                        self.errorMessage = String(localized: "Failed to download \(item.file.name): \(error.localizedDescription)")
                        self.showingAlert = true
                    }
                    continuation.resume(returning: false)
                } else {
                    print("✅ Successfully downloaded remote file: \(item.file.name)")
                    continuation.resume(returning: true)
                }
            }
        }
    }
    
    private func handleFileImport(_ result: Result<[URL], Error>) {
        print("📁 handleFileImport called with result")
        switch result {
        case .success(let urls):
            print("📁 Processing \(urls.count) URLs for import")
            Task {
                var successCount = 0
                var errorCount = 0

                for url in urls {
                    print("📁 Processing file: \(url.lastPathComponent)")
                    print("📁 Source URL: \(url)")
                    print("📁 Current path: \(path)")

                    let destinationURL = path.appendingPathComponent(url.lastPathComponent)
                    print("📁 Destination URL: \(destinationURL)")

                    // Get file size for progress tracking
                    let fileSize: Int64 = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0

                    // Register with FileCopyManager for progress UI
                    let operationId = FileCopyManager.shared.addPasteOperation(
                        contextId: "local",
                        sourcePath: url.path,
                        sourceRemote: nil,
                        destinationPath: path.path,
                        destinationRemote: nil,
                        fileName: url.lastPathComponent,
                        isDirectory: false,
                        totalBytes: fileSize
                    )

                    do {
                        // Replaces an existing file of the same name
                        let destinationURL = try LocalFilesLogic.importFile(from: url, into: path)
                        print("✅ Successfully imported: \(url.lastPathComponent)")
                        successCount += 1

                        // Check if the imported file affects rclone.conf
                        checkForRcloneConfigChange(url: destinationURL)

                        // Clean up temp file
                        try? FileManager.default.removeItem(at: url)

                        FileCopyManager.shared.completeOperation(operationId: operationId)
                    } catch {
                        print("❌ Failed to import \(url.lastPathComponent): \(error)")
                        errorCount += 1
                        await MainActor.run {
                            errorMessage = String(localized: "Failed to import \(url.lastPathComponent): \(error.localizedDescription)")
                            showingAlert = true
                        }
                        FileCopyManager.shared.failOperation(operationId: operationId, error: error.localizedDescription)
                    }
                }

                await loadFiles()

                await MainActor.run {
                    if successCount > 0 {
                        if errorCount == 0 {
                            successMessage = String(localized: "Successfully imported \(successCount) file(s)")
                            showingSuccessAlert = true
                        } else {
                            errorMessage = String(localized: "Imported \(successCount) file(s), \(errorCount) failed")
                            showingAlert = true
                        }
                    }
                }
            }

        case .failure(let error):
            print("❌ Import failed with error: \(error)")
            errorMessage = String(localized: "Import failed: \(error.localizedDescription)")
            showingAlert = true
        }
    }
    
    private func iconForFile(_ filename: String) -> String { LocalFilesLogic.iconForFile(filename) }

    private func isBinaryFile(_ filename: String) -> Bool { LocalFilesLogic.isBinaryFile(filename) }

    private func formatFileSize(_ size: Int64) -> String { LocalFilesLogic.formatFileSize(size) }

    private func formatDate(_ date: Date) -> String { LocalFilesLogic.formatDate(date) }

    // MARK: - Media Gallery

    private func isLocalMediaFile(_ filename: String) -> Bool { LocalFilesLogic.isMediaFile(filename) }

    private func openMediaGallery() {
        #if os(macOS)
        let target = MediaGalleryTarget.local(
            folderPath: path.path,
            title: path.lastPathComponent,
            initialFile: nil
        )
        openWindow(id: "media-gallery-window", value: target)
        #else
        // Gather media items from the current folder (non-recursive, respecting sort order)
        let mediaFiles = LocalFilesLogic.mediaFiles(in: filteredFiles)

        mediaGalleryItems = LocalFilesLogic.mediaItems(for: mediaFiles)

        if !mediaGalleryItems.isEmpty {
            showingMediaGallery = true
        }
        #endif
    }

    private func openMediaGalleryForFile(_ file: LocalFile) {
        #if os(macOS)
        let target = MediaGalleryTarget.local(
            folderPath: path.path,
            title: path.lastPathComponent,
            initialFile: file.name
        )
        openWindow(id: "media-gallery-window", value: target)
        #else
        // Gather media items from the current folder (non-recursive, respecting sort order)
        let mediaFiles = LocalFilesLogic.mediaFiles(in: filteredFiles)

        mediaGalleryItems = LocalFilesLogic.mediaItems(for: mediaFiles)

        // Find the index of the selected file
        if let index = mediaFiles.firstIndex(where: { $0.name == file.name }) {
            mediaGalleryInitialIndex = index
            // PER-ITEM REVEAL FIX (build 862): seed the tracked current index to
            // the item we're actually opening on. The sensitive-affordances bar
            // keys its per-item "Show Anyway" / "Verify Age" controls off
            // `mediaGalleryCurrentIndex`; `onIndexChange` does NOT fire on the
            // initial open, so without this seed the bar evaluated item 0's state
            // and the per-item reveal silently never showed for the opened item.
            mediaGalleryCurrentIndex = index
        }

        if !mediaGalleryItems.isEmpty {
            showingMediaGallery = true
        }
        #endif
    }

    // MARK: - Comic Archive (CBZ) Gallery

    /// Open a local .cbz file as a Media Gallery session. The archive is
    /// extracted under a temp cache (cached by path + mtime so re-opens are
    /// instant) and the pages are presented in natural reading order via
    /// `MediaGalleryTarget.orderedFileNames`.
    private func openCBZGallery(_ file: LocalFile) {
        let displayTitle = (file.name as NSString).deletingPathExtension
        cbzLoadingTitle = displayTitle.isEmpty ? file.name : displayTitle
        cbzLoadingError = nil

        Task {
            do {
                let session = try await CBZGalleryOpener.openLocal(url: file.url, title: displayTitle)
                await MainActor.run {
                    cbzLoadingTitle = nil
                    ephemeralGalleryTarget = MediaGalleryTarget.forComic(session)
                }
            } catch {
                await MainActor.run {
                    cbzLoadingTitle = nil
                    cbzLoadingError = error.localizedDescription
                }
            }
        }
    }

    @ViewBuilder
    private func cbzPreparingHUD(title: String) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "book.pages")
                Text("Preparing \(title)…")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            ProgressView()
                .progressViewStyle(.linear)
                .frame(width: 240)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(radius: 8)
    }

    private func restoreRcloneConfig(from backupURL: URL) {
        Task {
            do {
                print("🔄 Restoring rclone.conf from backup: \(backupURL.path)")

                // Read contents of backup file
                let backupContents = try String(contentsOf: backupURL, encoding: .utf8)
                print("✅ Read \(backupContents.count) characters from backup file")

                // Persist through the canonical path so the restore is stamped
                // with a FRESH generation and written to every synced store +
                // working copy (configPath, Keychain, iCloud KVS, app-group root).
                // A bare Keychain write here left the restore un-generationed, so
                // a stale higher-generation copy could win reconciliation over it.
                // `.authored`: the user picked this backup deliberately, so
                // restoring a remote they previously deleted is the point.
                _ = Rclone.getInstance().updateConfig(backupContents, intent: .authored)
                print("✅ Restored rclone.conf through updateConfig (generation-stamped)")

                // Delete the backup file
                try FileManager.default.removeItem(at: backupURL)
                print("✅ Deleted backup file: \(backupURL.path)")

                // Reload files to reflect the change
                await loadFiles()

                print("🎉 Successfully restored rclone.conf from backup")

                // Notify to reload remotes with the restored config
                NotificationCenter.default.post(name: .rcloneConfigChanged, object: nil)

            } catch {
                print("❌ Failed to restore rclone.conf: \(error)")
                await MainActor.run {
                    errorMessage = String(localized: "Failed to restore rclone.conf: \(error.localizedDescription)")
                    showingAlert = true
                }
            }
        }
    }

    private func handleFileDrop(providers: [NSItemProvider]) async {
        print("📁 Handling file drop with \(providers.count) providers")

        let outcome = await LocalFilesLogic.ingestDropped(providers: providers, into: path)
        for url in outcome.copiedFiles {
            // Check if the dropped file affects rclone.conf
            checkForRcloneConfigChange(url: url)
        }
        if let error = outcome.errors.last {
            errorMessage = String(localized: "Failed to import dropped file: \(error.localizedDescription)")
            showingAlert = true
        }

        // Reload files to show the newly dropped files
        await loadFiles()
    }

    private func copyDroppedFile(from url: URL) async {
        print("📁 Dropped file URL: \(url.path)")
        do {
            let destinationURL = try LocalFilesLogic.importFile(from: url, into: path)
            print("✅ Successfully copied dropped file: \(url.lastPathComponent)")

            // Check if the dropped file affects rclone.conf
            checkForRcloneConfigChange(url: destinationURL)
        } catch {
            print("❌ Failed to copy dropped file: \(error)")
            await MainActor.run {
                errorMessage = String(localized: "Failed to import dropped file: \(error.localizedDescription)")
                showingAlert = true
            }
        }
    }

    private func openInBrowser(file: LocalFile) {
        Task {
            // Get the rclone RC URL
            let rcUrl = await Rclone.getInstance().getRcUrl()

            // Construct the path for the rclone web UI
            // For local files, use the absolute file path
            let webPath = file.url.path

            // Construct the full URL to the rclone web UI
            let browserURL: URL
            if file.isDirectory {
                // For directories, ensure trailing slash and open the explorer view
                let pathWithTrailingSlash = webPath.hasSuffix("/") ? webPath : webPath + "/"
                browserURL = rcUrl.appendingPathComponent("#/explorer")
                    .appendingPathComponent(pathWithTrailingSlash)
            } else {
                // For files, open the parent directory and pre-select the file
                let parentPath = file.url.deletingLastPathComponent().path
                let parentWithTrailingSlash = parentPath.hasSuffix("/") ? parentPath : parentPath + "/"
                browserURL = rcUrl.appendingPathComponent("#/explorer")
                    .appendingPathComponent(parentWithTrailingSlash)
            }

            // Open the URL
            _ = await MainActor.run {
#if os(macOS)
                NSWorkspace.shared.open(browserURL)
#elseif os(iOS)
                UIApplication.shared.open(browserURL)
#endif
            }
        }
    }

    private func showCreateEncryptedRemote(for file: LocalFile) {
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

        // Construct the underlying path (local folder)
        let underlyingPath = folder.url.path

        // If we're creating an encrypted remote based on a bookmarked folder,
        // add device prefix to the encrypted remote name so it's device-specific
        let finalEncryptedRemoteName: String
        if bookmarkURL != nil {
            // This is a bookmarked folder, add device prefix
            finalEncryptedRemoteName = DeviceIdentifier.shared.addPrefix(to: encryptedRemoteName)
            print("📦 Creating encrypted remote with device prefix for bookmarked folder: \(finalEncryptedRemoteName)")
        } else {
            // This is the app documents folder, no prefix needed
            finalEncryptedRemoteName = encryptedRemoteName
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

    /// The wildcard level changed under an open search: re-run it.
    private func rerunSearchForWildcardChange() {
        guard !searchText.isEmpty, enableRecursiveSearch else { return }
        isSearching = true
        performRecursiveSearch(searchText: searchText)
    }

    private func performRecursiveSearch(searchText: String) {
        // Cancel any previous search task
        currentSearchTask?.cancel()

        // Clear previous results immediately
        searchResults = []
        let matcher = FileSearchWildcardSettings.matcher(for: searchText)

        // Create new search task
        currentSearchTask = Task {
            do {
                try await LocalFilesLogic.recursiveSearch(at: path, matcher: matcher) { match in
                    searchResults.append(match)
                }

                // Check if task was cancelled (e.g., user typed more or stopped search)
                guard !Task.isCancelled else {
                    print("🔍 Local search task cancelled")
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
                    return
                }

                await MainActor.run {
                    isSearching = false
                    errorMessage = String(localized: "Search failed: \(error.localizedDescription)")
                    showingAlert = true
                }
            }
        }
    }
}
