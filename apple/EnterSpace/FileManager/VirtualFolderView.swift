//
//  VirtualFolderView.swift
//  Enter Space
//
//  "Browse as of date X" - shows folder as it existed at a point in time
//

import SwiftUI
import os.log

private let vfLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "VirtualFolder")

struct VirtualFolderView: View {

    /// Where the backup lives — remote or local path.
    let destination: TimePortalDestination
    let snapshot: BackupSnapshot
    let currentPath: String
    /// When true, this is a scheduled sync backup snapshot - browse snapshot contents directly
    /// without comparing to current folder state. All items are restorable from backup.
    var isBackupDirectorySnapshot: Bool = false
    /// Where the ORIGINAL files live, for showing neighbouring files.
    var sourceDestination: TimePortalDestination? = nil
    /// Sync identity. When present AND the catalog is open, the level is
    /// RECONSTRUCTED as of `snapshot.timestamp` rather than listed out of one
    /// dated directory. Nil keeps the pre-catalog behaviour.
    var syncID: UUID? = nil

    init(
        destination: TimePortalDestination,
        snapshot: BackupSnapshot,
        currentPath: String,
        isBackupDirectorySnapshot: Bool = false,
        sourceDestination: TimePortalDestination? = nil,
        syncID: UUID? = nil,
        initialNavigatedPath: String = "",
        initialSelectionMode: Bool = false
    ) {
        self.destination = destination
        self.snapshot = snapshot
        self.currentPath = currentPath
        self.isBackupDirectorySnapshot = isBackupDirectorySnapshot
        self.sourceDestination = sourceDestination
        self.syncID = syncID
        // Seeds for a host that renders a deep folder or selection mode directly.
        _navigatedPath = State(initialValue: initialNavigatedPath)
        _isSelectionMode = State(initialValue: initialSelectionMode)
    }

    /// COMPATIBILITY overload for the bare-remote-name shape.
    init(
        remoteName: String,
        snapshot: BackupSnapshot,
        currentPath: String,
        isBackupDirectorySnapshot: Bool = false,
        sourceRemote: String? = nil,
        sourcePath: String? = nil,
        syncID: UUID? = nil
    ) {
        self.init(
            destination: TimePortalDestination(remoteName: remoteName, currentPath: ""),
            snapshot: snapshot,
            currentPath: currentPath,
            isBackupDirectorySnapshot: isBackupDirectorySnapshot,
            sourceDestination: (sourceRemote != nil || sourcePath != nil)
                ? TimePortalDestination(remoteName: sourceRemote ?? "", currentPath: sourcePath ?? "")
                : nil,
            syncID: syncID
        )
    }

    // Legacy accessors so the rclone helpers below keep reading naturally.
    private var remoteName: String { destination.legacyRemoteName }
    private var sourceRemote: String? { sourceDestination?.remote }
    private var sourcePath: String? { sourceDestination?.path }

    // FPUI detection via environment
    @Environment(\.fpuiDismissAction) private var fpuiDismissAction
    private var isInFPUI: Bool { fpuiDismissAction != nil }

    // Remotes fetched internally - no external dependency needed
    @State private var remotes: [Remote] = []
    @State private var items: [VirtualFolderItem] = []
    /// Cache of `items.filter { restorable }` — refreshed via `.onChange(of: items)`.
    /// Avoids the O(N) filter that ran per SwiftUI render of every body
    /// reference to `allRestorableItems` / `allRestorableItemsCount`.
    @State private var cachedAllRestorableItems: [VirtualFolderItem] = []
    @State private var isLoading = true

    /// Compact intermediate row used while listing a backup snapshot.
    /// Replaces `[String: Any]` (~200 bytes per entry due to dict /
    /// boxing overhead) — at 5 fields packed inline this is ~40 bytes,
    /// a ~5× memory reduction on the listing pass for huge backups.
    /// 500K-file snapshots drop from ~100 MB transient to ~20 MB.
    fileprivate typealias BackupListItem = VirtualFolderListItem
    /// Tracks the currently in-flight loadContents Task so a snapshot change
    /// can cancel the prior load — without this, the late result of the OLD
    /// snapshot's listing can land on top of the NEW snapshot's view.
    @State private var loadTask: Task<Void, Never>? = nil
    /// Session cache of level listings, so navigating back/forth and scrubbing
    /// the timeline don't re-fetch levels already seen. Backup snapshot content
    /// is immutable, so "backup|<snapshotPath>|<level>" entries never go stale.
    /// The live folder can change, so "current|<displayPath>" entries are only
    /// held for this view session and dropped wholesale after a restore.
    @State private var levelCache: [String: [BackupListItem]] = [:]
    @State private var error: String?
    /// Set when the reconstruction could not fully answer the question.
    /// Rendered as a banner — a degraded answer must LOOK degraded, because a
    /// confident empty list is what taught users this screen was useless.
    @State private var coverageMessage: String? = nil
    /// True when the rows came from `PointInTimeResolver` rather than the
    /// legacy one-snapshot-vs-live diff.
    @State private var isReconstructed = false
    @State private var navigatedPath: String = ""
    @State private var versionToRestore: FileVersion?
    @State private var itemStatusForRestore: VirtualFolderItem.ItemStatus = .current
    @State private var showingBulkRestore = false
    @State private var hasStartedLoading = false

    // Multi-select state
    @State private var selectedItems: Set<UUID> = []
    @State private var isSelectionMode = false

    // For "Restore All" - we'll pass all restorable items to BulkRestoreConfirmationView
    @State private var restoreAllMode = false

    /// The top-level folder extracted from the snapshot path
    /// For backup directory snapshots, returns empty since we browse from snapshot root
    private var topLevelFolder: String {
        VirtualFolderLogic.topLevelFolder(snapshotPath: snapshot.path,
                                          isBackupDirectorySnapshot: isBackupDirectorySnapshot)
    }

    /// Relative path within the backup (strips top-level folder from currentPath)
    private var relativePath: String {
        VirtualFolderLogic.relativePath(navigatedPath: navigatedPath, currentPath: currentPath,
                                        topLevelFolder: topLevelFolder)
    }

    var displayPath: String {
        VirtualFolderLogic.displayPath(navigatedPath: navigatedPath, currentPath: currentPath)
    }

    /// Items that are selected and can be restored
    /// Files need backup versions, folders just need to be modified/deleted
    private var restorableSelectedItems: [VirtualFolderItem] {
        items.filter { item in
            guard selectedItems.contains(item.id) else { return false }
            return item.isRecoverable
        }
    }

    /// All items that can be restored (for "Restore All" action)
    /// Includes all files with backup versions and folders with modified/deleted status
    private var allRestorableItems: [VirtualFolderItem] {
        cachedAllRestorableItems
    }

    /// Recompute the restorable cache. Called from `.onChange(of: items)`.
    private func refreshRestorableCache() {
        // `isRecoverable` also excludes `.unavailable` rows — those are shown
        // (so the user knows the file existed) but must never be offered as if
        // their bytes were still there.
        cachedAllRestorableItems = items.filter(\.isRecoverable)
    }

    /// Items to pass to BulkRestoreConfirmationView
    /// Either selected items or all restorable items (for Restore All mode)
    private var itemsForBulkRestore: [VirtualFolderItem] {
        restoreAllMode ? allRestorableItems : restorableSelectedItems
    }

    var body: some View {
        VStack(spacing: 0) {
            // Compact header with breadcrumbs and restore buttons
            HStack(spacing: 8) {
                // Horizontally scrollable breadcrumb path
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        if !displayPath.isEmpty {
                            Button {
                                navigatedPath = ""
                            } label: {
                                Image(systemName: "house")
                                    .foregroundColor(.accentColor)
                            }
                            .buttonStyle(.plain)

                            ForEach(pathComponents, id: \.self) { component in
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)

                                Button(component.name) {
                                    navigatedPath = component.path
                                }
                                .buttonStyle(.plain)
                                .foregroundColor(component.isLast ? .primary : .accentColor)
                                .lineLimit(1)
                            }
                        } else {
                            Image(systemName: "folder")
                                .foregroundColor(.accentColor)
                            Text("Root")
                                .font(.subheadline)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Restore buttons
                HStack(spacing: 12) {
                    // Selection mode toggle - larger tap target
                    Button {
                        withAnimation {
                            isSelectionMode.toggle()
                            if !isSelectionMode {
                                selectedItems.removeAll()
                            }
                        }
                    } label: {
                        Image(systemName: isSelectionMode ? "checkmark.circle.fill" : "checkmark.circle")
                            .font(.title3)
                            .foregroundColor(isSelectionMode ? .accentColor : .secondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Toggle selection mode")

                    if isSelectionMode && !restorableSelectedItems.isEmpty {
                        // Restore Selected button
                        Button {
                            showingBulkRestore = true
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.counterclockwise.circle")
                                    .font(.caption)
                                Text("\(restorableSelectedItems.count)")
                                    .font(.caption)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .foregroundStyle(.orange)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular, in: .capsule)
                        .help("Restore \(restorableSelectedItems.count) selected items")
                    }

                    // Restore All button
                    Button {
                        restoreAllMode = true
                        showingBulkRestore = true
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "arrow.counterclockwise.circle.fill")
                                .font(.caption)
                            Text("All")
                                .font(.caption)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: .capsule)
                    .help("Restore all changed items to this point in time")
                    .disabled(allRestorableItems.isEmpty)
                }
            }
            .font(.caption)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.05))

            Divider()

            // Coverage banner. Only appears when the reconstruction is
            // incomplete; saying "here is what I could NOT work out" is the
            // whole difference between a tool you trust and one you don't.
            if let coverageMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Incomplete history")
                            .font(.caption.weight(.semibold))
                        Text(coverageMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.10))

                Divider()
            }

            // Content
            if isLoading {
                VStack {
                    ProgressView()
                    Text("Loading snapshot contents...")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = error {
                ContentUnavailableView(
                    "Error Loading Snapshot",
                    systemImage: "exclamationmark.triangle",
                    description: Text(error)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                ContentUnavailableView(
                    "No Files",
                    systemImage: "folder",
                    description: Text("This folder was empty at this point in time.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(items) { item in
                        HStack(spacing: 8) {
                            // Checkbox for selection mode (both files AND folders)
                            if isSelectionMode {
                                // Files are restorable if they have a backup version
                                // Folders are restorable if they're modified or deleted (contain changed files)
                                let isRestorable = item.isRecoverable
                                Button {
                                    if selectedItems.contains(item.id) {
                                        selectedItems.remove(item.id)
                                    } else if isRestorable {
                                        selectedItems.insert(item.id)
                                    }
                                } label: {
                                    Image(systemName: selectedItems.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                        .foregroundColor(isRestorable ? .accentColor : .secondary.opacity(0.3))
                                }
                                .buttonStyle(.plain)
                                .disabled(!isRestorable)
                            }

                            VirtualFolderItemRow(item: item)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            let isRestorable = item.isRecoverable

                            if isSelectionMode && isRestorable {
                                // In selection mode, toggle selection for restorable items
                                if selectedItems.contains(item.id) {
                                    selectedItems.remove(item.id)
                                } else {
                                    selectedItems.insert(item.id)
                                }
                            } else if item.isDirectory {
                                // Navigate into folder (always, unless selecting it)
                                navigatedPath = item.path
                            } else if !isSelectionMode, let version = item.backupVersion {
                                // Show restore sheet for files with backup (only when not in selection mode)
                                print("[VirtualFolder] Tapped file for restore: \(item.name), version: \(version.backupPath)")
                                itemStatusForRestore = item.status
                                versionToRestore = version
                            }
                        }
                        .contextMenu {
                            // File restore options (files have backupVersion)
                            if let version = item.backupVersion {
                                if item.status == .deleted {
                                    Button {
                                        itemStatusForRestore = item.status
                                        versionToRestore = version
                                    } label: {
                                        Label("Restore Deleted File", systemImage: "arrow.counterclockwise")
                                    }
                                } else if item.status == .modified {
                                    Button {
                                        itemStatusForRestore = item.status
                                        versionToRestore = version
                                    } label: {
                                        Label("Restore Previous Version", systemImage: "arrow.counterclockwise")
                                    }
                                }
                            }

                            // Folder restore options (folders don't have backupVersion but can have changed contents)
                            if item.isDirectory && (item.status == .modified || item.status == .deleted) {
                                Button {
                                    // Navigate into folder to see and restore contents
                                    navigatedPath = item.path
                                } label: {
                                    Label(item.status == .deleted ? "View Deleted Folder Contents" : "View Modified Contents", systemImage: "folder")
                                }
                            }

                            // Selection option for restorable items
                            let isRestorable = item.isRecoverable
                            if isRestorable {
                                Divider()

                                Button {
                                    if selectedItems.contains(item.id) {
                                        selectedItems.remove(item.id)
                                    } else {
                                        selectedItems.insert(item.id)
                                    }
                                    isSelectionMode = true
                                } label: {
                                    Label(selectedItems.contains(item.id) ? "Deselect" : "Select for Bulk Restore", systemImage: "checkmark.circle")
                                }
                            }

                            // Open folder option for unchanged folders
                            if item.isDirectory && item.status == .current && !isSelectionMode {
                                Button {
                                    navigatedPath = item.path
                                } label: {
                                    Label("Open Folder", systemImage: "folder")
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 400)
        #endif
        .task {
            // Use async loading for main app
            vfLogger.info("[VirtualFolder] .task fired, isInFPUI=\(self.isInFPUI)")
            if !isInFPUI {
                vfLogger.info("[VirtualFolder] Using ASYNC loadContents")
                kickAsyncLoad()
            }
        }
        .onChange(of: items) { _, _ in
            // Items reloaded — refresh the restorable cache so
            // `allRestorableItems` doesn't re-filter on every render.
            refreshRestorableCache()
        }
        .onAppear {
            // Use sync loading for FPUI
            vfLogger.info("[VirtualFolder] .onAppear fired, isInFPUI=\(self.isInFPUI), hasStartedLoading=\(self.hasStartedLoading)")
            if isInFPUI && !hasStartedLoading {
                hasStartedLoading = true
                vfLogger.info("[VirtualFolder] Using SYNC loadContentsSync")
                loadContentsSync()
            }
        }
        .onChange(of: navigatedPath) { _, _ in
            if isInFPUI {
                loadContentsSync()
            } else {
                kickAsyncLoad()
            }
        }
        .onChange(of: snapshot.id) { _, _ in
            if isInFPUI {
                loadContentsSync()
            } else {
                kickAsyncLoad()
            }
        }
        .onDisappear { loadTask?.cancel() }
        .sheet(item: $versionToRestore) { version in
            RestoreConfirmationView(
                version: version,
                remoteName: remoteName,
                currentFileExists: itemStatusForRestore != .deleted,
                remotes: remotes,
                onRestoreComplete: {
                    // Refresh view after restore
                    refreshAfterRestore()
                }
            )
        }
        .sheet(isPresented: $showingBulkRestore) {
            BulkRestoreConfirmationView(
                items: itemsForBulkRestore,
                destination: destination,
                snapshot: snapshot,
                currentFolderPath: displayPath,
                remotes: remotes,
                syncID: syncID,
                onComplete: {
                    selectedItems.removeAll()
                    isSelectionMode = false
                    restoreAllMode = false
                    // Refresh view after restore
                    refreshAfterRestore()
                }
            )
        }
        .task {
            // Load remotes using the shared filtering logic from SharedData
            // This ensures consistency with the main remotes tab
            remotes = SharedData.loadFilteredRemotesForDisplay()
            vfLogger.info("[VirtualFolder] Loaded \(remotes.count) filtered remotes")
        }
        .onChange(of: showingBulkRestore) { _, showing in
            // Reset restoreAllMode when sheet is dismissed
            if !showing {
                restoreAllMode = false
            }
        }
    }

    // Path components for breadcrumb
    private var pathComponents: [PathComponent] {
        VirtualFolderLogic.pathComponents(displayPath: displayPath)
    }

    /// Cancel any in-flight loadContents and start a fresh one. Used everywhere
    /// the snapshot or navigated path changes — without this, fast scrubbing
    /// produces stale rows because the previous load's late result clobbers
    /// the newer load's correct result.
    private func kickAsyncLoad() {
        loadTask?.cancel()
        loadTask = Task { await loadContents() }
    }

    /// Reconstruct this directory level as of the selected instant.
    ///
    /// WHY THIS IS TRIED FIRST
    /// ----------------------
    /// `--backup-dir` is a reverse-delta store: the dated directory holds only
    /// the files THAT RUN displaced. Browsing it directly — which is all this
    /// view used to do — answers "what changed on Tuesday", never "what did my
    /// tree look like on Tuesday". A file copied once and never modified is in
    /// no dated directory at all, so it looked like it was never backed up; a
    /// file deleted last month is in exactly one dated directory, so you had to
    /// already know the date to find it.
    ///
    /// The resolver overlays the live destination with the versioned entries and
    /// returns the whole level, including entries that no longer exist live.
    /// Returns nil when there's no catalog, and the caller falls back to the
    /// live listing — never to an empty screen.
    private func loadPointInTimeListing() -> TimePortalListingViewState? {
        #if FILE_PROVIDER_EXTENSION
        return nil
        #else
        guard let syncID, let catalog = BackupCatalog.shared else { return nil }
        let directoryPath = relativePath
        let listing = PointInTimeResolver(catalog: catalog).listing(
            syncID: syncID,
            directoryPath: directoryPath,
            asOf: snapshot.timestamp
        )
        let state = TimePortalListingViewState.make(
            from: listing,
            snapshotSource: snapshot.source
        )
        guard state.hasCatalogData else { return nil }
        vfLogger.info("[VirtualFolder] Reconstructed \(state.items.count) items as of \(self.snapshot.timestamp)")
        return state
        #endif
    }

    private func loadContents() async {
        isLoading = true
        error = nil
        coverageMessage = nil
        selectedItems.removeAll()

        // Catalog-backed reconstruction first; live listing as the fallback.
        if let reconstructed = loadPointInTimeListing() {
            items = reconstructed.items
            coverageMessage = reconstructed.coverageMessage
            isReconstructed = true
            isLoading = false
            return
        }
        isReconstructed = false

        vfLogger.info("[VirtualFolder-ASYNC] Loading contents for snapshot: \(self.snapshot.path), isBackupDirectorySnapshot=\(self.isBackupDirectorySnapshot)")
        vfLogger.info("[VirtualFolder-ASYNC] sourceRemote='\(LogRedaction.text(self.sourceRemote ?? "nil"), privacy: .public)', sourcePath='\(LogRedaction.name(self.sourcePath ?? "nil"), privacy: .public)'")

        do {
            let backupKey = "backup|\(snapshot.path)|\(relativePath)"
            let backupContents: [BackupListItem]
            if let cached = levelCache[backupKey] {
                vfLogger.info("[VirtualFolder-ASYNC] Backup level cache hit: \(LogRedaction.text(backupKey), privacy: .public)")
                backupContents = cached
            } else if let listed = await listBackupContentsAsync(snapshotPath: snapshot.path) {
                if Task.isCancelled { return }
                levelCache[backupKey] = listed
                backupContents = listed
            } else {
                // Listing failed — show empty but do NOT cache the failure.
                if Task.isCancelled { return }
                backupContents = []
            }
            vfLogger.info("[VirtualFolder-ASYNC] Loaded \(backupContents.count) backup items")

            // Load current folder contents for comparison/context
            // For backup directory snapshots with source info, we can show neighboring files
            let currentContents: [BackupListItem]
            let hasSourceInfo = (sourceRemote != nil && !sourceRemote!.isEmpty) || (sourcePath != nil && !sourcePath!.isEmpty)
            let currentKey = "current|\(displayPath)"
            if isBackupDirectorySnapshot && !hasSourceInfo {
                vfLogger.info("[VirtualFolder-ASYNC] Backup directory mode without source info - no current folder comparison available")
                currentContents = []
            } else if let cached = levelCache[currentKey] {
                vfLogger.info("[VirtualFolder-ASYNC] Current level cache hit: \(LogRedaction.text(currentKey), privacy: .public)")
                currentContents = cached
            } else {
                currentContents = try await loadCurrentFolderContents()
                if Task.isCancelled { return }
                // Empty may mean "listing failed" (the helpers return [] on error),
                // so only cache levels that actually produced entries.
                if !currentContents.isEmpty {
                    levelCache[currentKey] = currentContents
                }
                vfLogger.info("[VirtualFolder-ASYNC] Loaded \(currentContents.count) current items")
            }

            var built = buildMergedView(
                backupContents: backupContents,
                currentContents: currentContents
            )
            built.sort { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
            // Final guard: don't write to @State if cancelled — a newer
            // snapshot's load is already running and will commit its own
            // results.
            if Task.isCancelled { return }
            items = built
            vfLogger.info("[VirtualFolder-ASYNC] Built \(self.items.count) merged items")

        } catch {
            if Task.isCancelled { return }
            print("[VirtualFolder] Error loading contents: \(error)")
            self.error = error.localizedDescription
        }

        if !Task.isCancelled {
            isLoading = false
        }
    }

    /// Lists ONLY the currently-navigated level of the snapshot — one rclone
    /// listing per navigation. The previous implementation walked the ENTIRE
    /// snapshot tree recursively (one listing per directory, re-done from scratch
    /// on every navigation and every scrub) just so buildMergedView could derive
    /// the rows for a single level. One listing is enough: backup trees only
    /// contain directories that hold backed-up content, so a directory entry at
    /// this level carries the same "has backup content" meaning the deep walk
    /// used to infer from file paths.
    /// Returns nil when the listing itself failed (so callers don't cache the
    /// failure); an empty array means the level is genuinely empty.
    private func listBackupContentsAsync(snapshotPath: String) async -> [BackupListItem]? {
        let rel = relativePath
        let listPath = rel.isEmpty ? snapshotPath : "\(snapshotPath)/\(rel)"
        vfLogger.info("[VirtualFolder-ASYNC] listBackupContentsAsync listing level: \(LogRedaction.name(listPath), privacy: .public)")

        // A LOCAL destination's snapshot paths are absolute, so the level is a
        // directory on disk. Reading it with FileManager is what makes an
        // external-drive backup browsable at all — there is no remote to hand
        // rclone.
        if destination.isLocal {
            let entries = await listLocalDirectory(path: listPath)
            if Task.isCancelled { return nil }
            let prefix = rel.isEmpty ? "" : rel + "/"
            let items = entries.compactMap { entry -> BackupListItem? in
                if entry.isDir && VirtualFolderLogic.isVersionStoreDirectory(entry.name) { return nil }
                return BackupListItem(
                    path: prefix + entry.name + (entry.isDir ? "/" : ""),
                    name: entry.name,
                    isDir: entry.isDir,
                    size: entry.size,
                    modTime: entry.modTime
                )
            }
            vfLogger.info("[VirtualFolder-ASYNC] listBackupContentsAsync (local) complete: \(items.count) items")
            return items
        }

        guard let files = await listFilesAsync(path: listPath), !Task.isCancelled else { return nil }
        let items = VirtualFolderLogic.levelItems(from: files, relativePath: rel)
        vfLogger.info("[VirtualFolder-ASYNC] listBackupContentsAsync complete: \(items.count) items")
        return items
    }

    /// Async helper to list files
    private func listFilesAsync(path: String) async -> [DirectRemoteFile]? {
        await withCheckedContinuation { continuation in
            DirectRcloneInterface.shared.listFiles(remote: remoteName, path: path) { result in
                switch result {
                case .success(let files):
                    continuation.resume(returning: files)
                case .failure:
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func loadCurrentFolderContents() async throws -> [BackupListItem] {
        // For backup directory snapshots, use the source remote/path to get neighboring files
        // The displayPath (navigatedPath) represents the path within the backup

        if isBackupDirectorySnapshot {
            // Scheduled sync backup mode
            if let srcRemote = sourceRemote, !srcRemote.isEmpty {
                // Remote source - use rclone to list
                let navPath = displayPath
                let pathToList: String
                if let srcPath = sourcePath, !srcPath.isEmpty {
                    pathToList = navPath.isEmpty ? srcPath : "\(srcPath)/\(navPath)"
                } else {
                    pathToList = navPath
                }
                vfLogger.info("[VirtualFolder-ASYNC] Loading current contents from REMOTE SOURCE: \(srcRemote):\(LogRedaction.name(pathToList), privacy: .public)")

                return await withCheckedContinuation { (continuation: CheckedContinuation<[BackupListItem], Never>) in
                    DirectRcloneInterface.shared.listFiles(remote: srcRemote, path: pathToList) { result in
                        switch result {
                        case .success(let files):
                            let items: [BackupListItem] = files.map { file in
                                BackupListItem(
                                    path: "",
                                    name: file.name,
                                    isDir: file.isDirectory,
                                    size: file.size,
                                    modTime: file.modTime
                                )
                            }
                            continuation.resume(returning: items)
                        case .failure(let error):
                            vfLogger.error("[VirtualFolder-ASYNC] Failed to list remote source: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                            continuation.resume(returning: [])
                        }
                    }
                }
            } else if let srcPath = sourcePath, !srcPath.isEmpty {
                // Local source - use FileManager to list
                let navPath = displayPath
                let fullPath = navPath.isEmpty ? srcPath : "\(srcPath)/\(navPath)"
                vfLogger.info("[VirtualFolder-ASYNC] Loading current contents from LOCAL SOURCE: \(LogRedaction.name(fullPath), privacy: .public)")

                return await listLocalDirectory(path: fullPath)
            } else {
                vfLogger.info("[VirtualFolder-ASYNC] Backup directory mode without source info - no current folder comparison available")
                return []
            }
        } else {
            // Normal versioning mode: use the backup's destination
            let currentFolderPath = displayPath
            let pathToList = currentFolderPath.isEmpty ? "" : currentFolderPath

            // Local destination: read the live tree off disk. Without this the
            // comparison side was always empty for a local backup, so every row
            // came back "Deleted".
            if destination.isLocal {
                let base = destination.path
                let full = pathToList.isEmpty ? base : (base as NSString).appendingPathComponent(pathToList)
                return await listLocalDirectory(path: full)
            }

            return await withCheckedContinuation { (continuation: CheckedContinuation<[BackupListItem], Never>) in
                DirectRcloneInterface.shared.listFiles(remote: remoteName, path: pathToList) { result in
                    switch result {
                    case .success(let files):
                        let items: [BackupListItem] = files.map { file in
                            BackupListItem(
                                path: "",
                                name: file.name,
                                isDir: file.isDirectory,
                                size: file.size,
                                modTime: file.modTime
                            )
                        }
                        continuation.resume(returning: items)
                    case .failure:
                        continuation.resume(returning: [])
                    }
                }
            }
        }
    }

    /// List local directory contents using FileManager
    private func listLocalDirectory(path: String) async -> [BackupListItem] {
        return await withCheckedContinuation { (continuation: CheckedContinuation<[BackupListItem], Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: VirtualFolderLogic.listLocalDirectory(path: path))
            }
        }
    }

    // MARK: - FPUI Sync Loading Methods

    /// Synchronous content loading for FPUI context
    private func loadContentsSync() {
        vfLogger.info("[VirtualFolder-SYNC] loadContentsSync called for snapshot: \(LogRedaction.name(self.snapshot.path), privacy: .public), isBackupDirectorySnapshot=\(self.isBackupDirectorySnapshot)")

        DispatchQueue.main.async {
            self.isLoading = true
            self.error = nil
            self.selectedItems.removeAll()
        }

        DispatchQueue.global(qos: .userInitiated).async {
            vfLogger.info("[VirtualFolder-SYNC] Loading contents for snapshot: \(LogRedaction.name(self.snapshot.path), privacy: .public)")
            vfLogger.info("[VirtualFolder-SYNC] sourceRemote='\(LogRedaction.text(self.sourceRemote ?? "nil"), privacy: .public)', sourcePath='\(LogRedaction.name(self.sourcePath ?? "nil"), privacy: .public)'")

            // Load backup contents synchronously
            let backupContents = self.listBackupContentsSync(snapshotPath: self.snapshot.path)
            vfLogger.info("[VirtualFolder-SYNC] Loaded \(backupContents.count) backup items")

            // Load current folder contents for comparison/context
            // For backup directory snapshots with source info, we can show neighboring files
            let currentContents: [BackupListItem]
            let hasSourceInfo = (self.sourceRemote != nil && !self.sourceRemote!.isEmpty) || (self.sourcePath != nil && !self.sourcePath!.isEmpty)
            if self.isBackupDirectorySnapshot && !hasSourceInfo {
                vfLogger.info("[VirtualFolder-SYNC] Backup directory mode without source info - no current folder comparison available")
                currentContents = []
            } else {
                currentContents = self.loadCurrentFolderContentsSync()
                vfLogger.info("[VirtualFolder-SYNC] Loaded \(currentContents.count) current items")
            }

            // Build merged view
            var mergedItems = self.buildMergedView(
                backupContents: backupContents,
                currentContents: currentContents
            )

            // Sort: directories first, then by name
            mergedItems.sort { a, b in
                if a.isDirectory != b.isDirectory {
                    return a.isDirectory
                }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }

            vfLogger.info("[VirtualFolder-SYNC] Built \(mergedItems.count) merged items")

            // Update UI on main thread
            DispatchQueue.main.async {
                self.items = mergedItems
                self.isLoading = false
            }
        }
    }

    /// Synchronous helper to list files using semaphore
    private func listFilesSync(path: String) -> [DirectRemoteFile]? {
        return listFilesSyncWithRemote(remote: remoteName, path: path)
    }

    private func listFilesSyncWithRemote(remote: String, path: String) -> [DirectRemoteFile]? {
        let semaphore = DispatchSemaphore(value: 0)
        var result: [DirectRemoteFile]?

        DirectRcloneInterface.shared.listFiles(remote: remote, path: path) { listResult in
            switch listResult {
            case .success(let files):
                result = files
            case .failure(let error):
                vfLogger.error("[VirtualFolder-SYNC] listFilesSyncWithRemote error for \(LogRedaction.text(remote), privacy: .public):\(LogRedaction.name(path), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                result = nil
            }
            semaphore.signal()
        }

        semaphore.wait()
        return result
    }

    /// Load backup contents synchronously — one listing of the currently-navigated
    /// level only (see listBackupContentsAsync for why the recursive walk is gone).
    private func listBackupContentsSync(snapshotPath: String) -> [BackupListItem] {
        let rel = relativePath
        let listPath = rel.isEmpty ? snapshotPath : "\(snapshotPath)/\(rel)"
        vfLogger.info("[VirtualFolder-SYNC] listBackupContentsSync listing level: \(LogRedaction.name(listPath), privacy: .public)")
        guard let files = listFilesSync(path: listPath) else { return [] }
        let items = VirtualFolderLogic.levelItems(from: files, relativePath: rel)
        vfLogger.info("[VirtualFolder-SYNC] listBackupContentsSync complete: \(items.count) items")
        return items
    }

    /// Load current folder contents synchronously
    private func loadCurrentFolderContentsSync() -> [BackupListItem] {
        // For backup directory snapshots, use the source remote/path to get neighboring files

        if isBackupDirectorySnapshot {
            // Scheduled sync backup mode
            if let srcRemote = sourceRemote, !srcRemote.isEmpty {
                // Remote source - use rclone to list
                let navPath = displayPath
                let pathToList: String
                if let srcPath = sourcePath, !srcPath.isEmpty {
                    pathToList = navPath.isEmpty ? srcPath : "\(srcPath)/\(navPath)"
                } else {
                    pathToList = navPath
                }
                vfLogger.info("[VirtualFolder-SYNC] Loading current contents from REMOTE SOURCE: \(srcRemote):\(LogRedaction.name(pathToList), privacy: .public)")

                guard let files = listFilesSyncWithRemote(remote: srcRemote, path: pathToList) else {
                    return []
                }

                return files.map { file in
                    BackupListItem(
                        path: "",
                        name: file.name,
                        isDir: file.isDirectory,
                        size: file.size,
                        modTime: file.modTime
                    )
                }
            } else if let srcPath = sourcePath, !srcPath.isEmpty {
                // Local source - use FileManager to list
                let navPath = displayPath
                let fullPath = navPath.isEmpty ? srcPath : "\(srcPath)/\(navPath)"
                vfLogger.info("[VirtualFolder-SYNC] Loading current contents from LOCAL SOURCE: \(LogRedaction.name(fullPath), privacy: .public)")

                return listLocalDirectorySync(path: fullPath)
            } else {
                vfLogger.info("[VirtualFolder-SYNC] Backup directory mode without source info - no current folder comparison available")
                return []
            }
        } else {
            // Normal versioning mode: use the backup's remote
            let currentFolderPath = displayPath
            let pathToList = currentFolderPath.isEmpty ? "" : currentFolderPath

            guard let files = listFilesSyncWithRemote(remote: remoteName, path: pathToList) else {
                return []
            }

            return files.map { file in
                BackupListItem(
                    path: "",
                    name: file.name,
                    isDir: file.isDirectory,
                    size: file.size,
                    modTime: file.modTime
                )
            }
        }
    }

    /// List local directory contents synchronously using FileManager
    private func listLocalDirectorySync(path: String) -> [BackupListItem] {
        VirtualFolderLogic.listLocalDirectory(path: path)
    }

    /// Refresh data after a restore operation
    private func refreshAfterRestore() {
        vfLogger.info("[VirtualFolder] refreshAfterRestore called")
        // A restore mutates the live folder — drop ALL cached listings so the
        // current-side comparison (and any level we revisit) is re-fetched.
        levelCache.removeAll()
        if isInFPUI {
            loadContentsSync()
        } else {
            Task {
                await loadContents()
            }
        }
    }

    private func buildMergedView(
        backupContents: [BackupListItem],
        currentContents: [BackupListItem]
    ) -> [VirtualFolderItem] {
        vfLogger.info("[buildMergedView] Starting (backup=\(backupContents.count), current=\(currentContents.count))")
        return VirtualFolderLogic.buildMergedView(
            backupContents: backupContents,
            currentContents: currentContents,
            context: .init(relativePath: relativePath,
                           topLevelFolder: topLevelFolder,
                           isBackupDirectorySnapshot: isBackupDirectorySnapshot,
                           snapshot: snapshot)
        )
    }
}

// MARK: - Path Component

struct PathComponent: Hashable {
    let name: String
    let path: String
    let isLast: Bool
}

// MARK: - Virtual Folder Item Row (Simplified)

struct VirtualFolderItemRow: View {
    let item: VirtualFolderItem

    var body: some View {
        HStack {
            // File/folder icon only
            Image(systemName: item.isDirectory ? "folder.fill" : fileIcon)
                .foregroundColor(item.isDirectory ? .blue : .secondary)
                .frame(width: 24)

            // Name and info
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    if !item.isDirectory {
                        Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    Text(formatDate(item.modTime))
                        .font(.caption)
                        .foregroundColor(.secondary)

                    // Status badge
                    Text(item.statusDescription)
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundColor(statusColor)

                    // How sure the reconstruction is. Shown rather than hidden:
                    // an inference dressed as a fact is the thing that made
                    // this screen untrustworthy.
                    if let note = item.confidenceNote {
                        Text(note)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            // Navigation chevron for folders
            if item.isDirectory {
                Image(systemName: "chevron.right")
                    .foregroundColor(.secondary)
                    .font(.caption)
            }
        }
        .padding(.vertical, 4)
        // Pruned rows stay listed — "this existed and the bytes are gone" is a
        // real answer — but they read as inert.
        .opacity(item.status == .unavailable ? 0.6 : 1.0)
    }

    private var statusColor: Color {
        switch item.status {
        case .current: return .green
        case .modified: return .orange
        case .deleted: return .red
        case .new: return .blue
        case .unavailable: return .red
        }
    }

    private var fileIcon: String {
        let ext = (item.name as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.fill"
        case "doc", "docx": return "doc.text.fill"
        case "xls", "xlsx": return "tablecells.fill"
        case "ppt", "pptx": return "rectangle.on.rectangle.fill"
        case "jpg", "jpeg", "png", "gif", "heic": return "photo.fill"
        case "mp4", "mov", "avi": return "film.fill"
        case "mp3", "wav", "aac", "m4a": return "music.note"
        case "zip", "tar", "gz", "7z": return "doc.zipper"
        case "txt", "md": return "doc.plaintext.fill"
        case "swift", "js", "py", "go", "rs": return "chevron.left.forwardslash.chevron.right"
        default: return "doc.fill"
        }
    }

    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMdjmm")
        return formatter.string(from: date)
    }
}

// MARK: - Bulk Restore Confirmation View

struct BulkRestoreConfirmationView: View {
    let items: [VirtualFolderItem]
    let destination: TimePortalDestination
    let snapshot: BackupSnapshot
    let currentFolderPath: String
    var remotes: [Remote] = []
    /// When present with an open catalog, a real `RestorePlan` is computed and
    /// shown before anything moves.
    var syncID: UUID? = nil
    let onComplete: () -> Void

    private var remoteName: String { destination.legacyRemoteName }

    @Environment(\.dismiss) private var dismiss
    @StateObject private var restoreService = RestoreService.shared

    /// DEFAULTS TO A NEW LOCATION, DELIBERATELY.
    /// The old default wrote straight back over the live source path — and in
    /// folder mode it also DELETED anything created after the snapshot. That is
    /// a destructive operation offered as the path of least resistance on a
    /// screen people open when they are already panicking. Restoring beside the
    /// original is non-destructive and reversible; overwriting in place is
    /// still available, but it has to be chosen.
    @State private var restoreMode: RestoreMode = .toNewLocation
    @State private var destinationLocationType: LocationType = .local
    @State private var destinationPath: String = ""
    @State private var destinationRemoteName: String? = nil
    @State private var destinationVolumePath: String? = nil

    @State private var isRestoring = false
    @State private var completedCount = 0
    @State private var totalCount = 0
    @State private var currentOperation: String = ""
    @State private var errorMessage: String?
    @State private var restoreComplete = false

    /// Files that existed at the chosen instant but cannot be restored, with
    /// the reason. Surfaced BEFORE the restore runs.
    @State private var plannedUnavailable: [(path: String, reason: String)] = []
    @State private var plannedFileCount: Int? = nil
    @State private var plannedBytes: Int64 = 0
    @State private var executionSummary: String? = nil
    @State private var verificationNote: String? = nil

    enum RestoreMode: String, CaseIterable {
        case inPlace = "Original Location"
        case toNewLocation = "New Location"
    }

    init(
        items: [VirtualFolderItem],
        destination: TimePortalDestination,
        snapshot: BackupSnapshot,
        currentFolderPath: String,
        remotes: [Remote] = [],
        syncID: UUID? = nil,
        initialRestoreMode: RestoreMode = .toNewLocation,
        onComplete: @escaping () -> Void
    ) {
        self.items = items
        self.destination = destination
        self.snapshot = snapshot
        self.currentFolderPath = currentFolderPath
        self.remotes = remotes
        self.syncID = syncID
        self.onComplete = onComplete
        _restoreMode = State(initialValue: initialRestoreMode)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Header
                VStack(spacing: 12) {
                    Image(systemName: "arrow.counterclockwise.circle.fill")
                        .font(.system(size: 48))
                        .foregroundColor(.orange)

                    Text("Restore \(items.count) Item\(items.count == 1 ? "" : "s")")
                        .font(.headline)

                    Text("From \(snapshot.relativeTimestamp)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 20)

                Divider()

                // Restore mode picker
                Form {
                    Section {
                        Picker("Restore To", selection: $restoreMode) {
                            ForEach(RestoreMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    if restoreMode == .toNewLocation {
                        Section("Destination") {
                            LocationPathPicker(
                                label: "",
                                locationType: $destinationLocationType,
                                path: $destinationPath,
                                remoteName: $destinationRemoteName,
                                volumePath: $destinationVolumePath,
                                remotes: remotes,
                                volumes: [],
                                showLocationPicker: true,
                                onBookmarkCreated: nil
                            )
                        }
                    }

                    if restoreMode == .inPlace {
                        Section {
                            Label(
                                "Writes back over the originals and removes files created after this point in time.",
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .font(.caption)
                            .foregroundStyle(.orange)
                        }
                    }

                    // WHAT WILL AND WILL NOT COME BACK — shown before any bytes
                    // move. A restore that silently skips files is the failure
                    // this whole subsystem exists to remove, so the skips get
                    // the same billing as the successes.
                    if let plannedFileCount {
                        Section("Restore Plan") {
                            LabeledContent("Files") { Text("\(plannedFileCount)") }
                            LabeledContent("Size") {
                                Text(ByteCountFormatter.string(fromByteCount: plannedBytes, countStyle: .file))
                            }
                            LabeledContent("As of") { Text(snapshot.formattedTimestamp) }
                        }
                    }

                    if !plannedUnavailable.isEmpty {
                        Section("Cannot Be Restored (\(plannedUnavailable.count))") {
                            ForEach(plannedUnavailable.prefix(20), id: \.path) { entry in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text((entry.path as NSString).lastPathComponent)
                                        .font(.callout)
                                    Text(entry.reason)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if plannedUnavailable.count > 20 {
                                Text("… and \(plannedUnavailable.count - 20) more")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    Section("Items to Restore") {
                        ForEach(items.prefix(10)) { item in
                            HStack {
                                Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                                    .foregroundColor(item.isDirectory ? .blue : .secondary)
                                Text(item.name)
                                    .lineLimit(1)
                                Spacer()
                                Text(item.statusDescription)
                                    .font(.caption)
                                    .foregroundColor(item.status == .deleted ? .red : .orange)
                            }
                            .padding(.vertical, 2)
                        }
                        if items.count > 10 {
                            Text("... and \(items.count - 10) more")
                                .foregroundColor(.secondary)
                        }
                    }
                }
                #if os(macOS)
                .formStyle(.grouped)
                #endif
                .scrollContentBackground(.hidden)

                // Progress
                if isRestoring {
                    VStack(spacing: 8) {
                        ProgressView(value: Double(completedCount), total: Double(max(totalCount, 1)))
                            .padding(.horizontal)
                        Text(currentOperation)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    .padding()
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(8)
                    .padding(.horizontal)
                }

                // Completion
                if restoreComplete {
                    VStack(spacing: 8) {
                        Image(systemName: verificationNote == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.title)
                            .foregroundColor(verificationNote == nil ? .green : .orange)
                        Text("Restore Complete")
                            .font(.headline)
                        // The honest count, not the loop counter: the old
                        // "N items restored" incremented for items it had
                        // skipped.
                        Text(executionSummary ?? "\(completedCount) items restored")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if let verificationNote {
                            Text(verificationNote)
                                .font(.caption)
                                .foregroundColor(.orange)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .padding()
                }

                // Error
                if let error = errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                        .padding(.horizontal)
                        .multilineTextAlignment(.center)
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(isRestoring)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if restoreComplete {
                        Button("Done") {
                            dismiss()
                        }
                    } else {
                        Button("Restore") {
                            Task { await performBulkRestore() }
                        }
                        .disabled(isRestoring || (restoreMode == .toNewLocation && destinationPath.isEmpty))
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 550)
        #endif
        .onAppear {
            if let remote = destination.remote {
                destinationLocationType = LocationType.remote(name: remote)
                destinationRemoteName = remote
            } else {
                destinationLocationType = .local
                destinationRemoteName = nil
            }
            print("[BulkRestore] View appeared with \(items.count) items, snapshot: \(snapshot.path)")
            computePlan()
        }
    }

    /// Ask the resolver what a restore would actually do. Populates the plan
    /// section; a nil plan just means no catalog, and the legacy per-item path
    /// runs instead.
    private func computePlan() {
        #if !FILE_PROVIDER_EXTENSION
        guard let syncID else { return }
        var unavailable: [(path: String, reason: String)] = []
        var files = 0
        var bytes: Int64 = 0

        for item in items {
            guard let plan = RestoreService.shared.restorePlan(
                syncID: syncID,
                path: item.path,
                asOf: snapshot.timestamp,
                recursive: item.isDirectory
            ) else { return }
            files += plan.steps.count
            bytes += plan.totalBytes
            unavailable.append(contentsOf: plan.unavailable)
        }

        // Rows the browser already knows are gone belong in the same list, even
        // if the resolver had nothing to say about them.
        for item in items where item.status == .unavailable {
            if !unavailable.contains(where: { $0.path == item.path }) {
                unavailable.append((item.path, "The stored version was removed by retention."))
            }
        }

        plannedFileCount = files
        plannedBytes = bytes
        plannedUnavailable = unavailable
        #endif
    }

    /// Root fs the restore writes under, for the plan-driven path.
    private func restoreRootFs() -> String {
        switch destinationLocationType {
        case .local, .externalVolume:
            let base = destinationVolumePath.map { "\($0)/\(destinationPath)" } ?? destinationPath
            return TimePortalFs.make(remote: nil, path: base)
        case .remote(let name):
            return TimePortalFs.make(remote: name, path: destinationPath)
        }
    }

    private func performBulkRestore() async {
        print("[BulkRestore] Starting bulk restore for \(items.count) items")
        print("[BulkRestore] Mode: \(restoreMode.rawValue), Destination: \(destinationPath)")

        await MainActor.run {
            isRestoring = true
            completedCount = 0
            totalCount = items.count
            errorMessage = nil
            executionSummary = nil
            verificationNote = nil
        }

        // PLAN-DRIVEN PATH. When the catalog can tell us exactly which bytes go
        // where, we move those bytes and report the result honestly — including
        // the files that could not be restored and the ones whose restored
        // contents failed verification.
        if await performPlannedRestore() { return }

        for item in items {
            print("[BulkRestore] Processing item: \(item.name), isDir=\(item.isDirectory)")

            // Handle directories differently - they need recursive restore
            if item.isDirectory {
                await MainActor.run {
                    currentOperation = "Restoring folder \(item.name)..."
                }

                do {
                    try await restoreFolderContents(item: item)
                    await MainActor.run { completedCount += 1 }
                } catch {
                    print("[BulkRestore] Failed to restore folder \(item.name): \(error)")
                    await MainActor.run {
                        errorMessage = String(localized: "Failed to restore \(item.name): \(error.localizedDescription)")
                    }
                }
                continue
            }

            // Handle files
            guard let version = item.backupVersion else {
                print("[BulkRestore] Skipping \(item.name) - no backup version")
                await MainActor.run { completedCount += 1 }
                continue
            }

            await MainActor.run {
                currentOperation = "Restoring \(item.name)..."
            }

            do {
                if restoreMode == .inPlace {
                    print("[BulkRestore] Restoring in place: \(version.backupPath) -> \(version.originalPath)")
                    try await restoreService.restoreInPlace(version: version, remote: remoteName)
                } else {
                    // Restore to new location
                    let itemDestPath = destinationPath.isEmpty ? version.fileName : "\(destinationPath)/\(version.fileName)"
                    print("[BulkRestore] Restoring to new location: \(version.backupPath) -> \(itemDestPath)")

                    switch destinationLocationType {
                    case .local, .externalVolume:
                        let fullPath = destinationVolumePath != nil
                            ? "\(destinationVolumePath!)/\(itemDestPath)"
                            : itemDestPath
                        try await restoreService.restoreToLocalPath(
                            version: version,
                            sourceRemote: remoteName,
                            localPath: fullPath
                        )
                    case .remote(let destRemote):
                        try await restoreService.restoreToNewLocation(
                            version: version,
                            remote: remoteName,
                            destinationPath: itemDestPath,
                            destinationRemote: destRemote
                        )
                    }
                }
                print("[BulkRestore] Successfully restored \(item.name)")
                await MainActor.run { completedCount += 1 }
            } catch {
                print("[BulkRestore] Failed to restore \(item.name): \(error)")
                await MainActor.run {
                    errorMessage = String(localized: "Failed to restore \(item.name): \(error.localizedDescription)")
                }
            }
        }

        await MainActor.run {
            isRestoring = false
            if errorMessage == nil {
                restoreComplete = true
                print("[BulkRestore] Completed successfully: \(completedCount) items")
            }
        }
    }

    /// Run the restore from a `RestorePlan`.
    ///
    /// Returns false when there is no plan to run (no catalog, or the user
    /// chose in-place, which still goes through the legacy path because it also
    /// has to delete files created after the snapshot). Returning false means
    /// "I did nothing, carry on".
    private func performPlannedRestore() async -> Bool {
        #if FILE_PROVIDER_EXTENSION
        return false
        #else
        guard let syncID, restoreMode == .toNewLocation else { return false }

        var steps: [RestorePlan.Step] = []
        var unavailable: [(path: String, reason: String)] = []
        var totalBytes: Int64 = 0
        for item in items {
            guard let plan = RestoreService.shared.restorePlan(
                syncID: syncID, path: item.path, asOf: snapshot.timestamp, recursive: item.isDirectory
            ) else { return false }
            steps.append(contentsOf: plan.steps)
            unavailable.append(contentsOf: plan.unavailable)
            totalBytes += plan.totalBytes
        }
        guard !steps.isEmpty else { return false }

        let plan = RestorePlan(
            asOf: snapshot.timestamp, steps: steps, unavailable: unavailable, totalBytes: totalBytes
        )
        await MainActor.run { totalCount = steps.count }

        let result = await RestoreService.shared.execute(
            plan: plan,
            destinationRootFs: restoreRootFs(),
            verify: true
        ) { done, _, label in
            completedCount = done
            currentOperation = "Restoring \(label)…"
        }

        await MainActor.run {
            isRestoring = false
            completedCount = result.completed.count
            executionSummary = result.summary
            if !result.verificationFailures.isEmpty {
                verificationNote = "\(result.verificationFailures.count) restored file(s) did not match the expected contents."
            } else if !result.unavailable.isEmpty {
                verificationNote = "\(result.unavailable.count) file(s) that existed at this point in time could not be recovered."
            }
            if let first = result.failed.first {
                errorMessage = String(localized: "Failed to restore \(first.path): \(first.reason)")
            }
            restoreComplete = true
        }
        return true
        #endif
    }

    /// Restore all contents of a folder from the backup snapshot (recursive)
    /// Point-in-time restore logic:
    /// 1. Files modified since snapshot → Restore from backup
    /// 2. Files unchanged since snapshot → Keep (in-place) or copy (new location)
    /// 3. Files created AFTER snapshot → DELETE (in-place) or skip (new location)
    private func restoreFolderContents(item: VirtualFolderItem) async throws {
        print("[BulkRestore] ========== POINT-IN-TIME RESTORE ==========")
        print("[BulkRestore] Folder: \(item.path)")
        print("[BulkRestore] Snapshot: \(snapshot.path) at \(snapshot.timestamp)")
        print("[BulkRestore] Mode: \(restoreMode.rawValue)")

        // The snapshot path is like "lestone/.lestone-versioning/2026-01-18_21-07-57"
        // and item.path is like "lestone/Documents"
        // But backup contents are stored WITHOUT the top-level folder prefix
        // So we need to strip "lestone/" from item.path to get just "Documents"
        let snapshotComponents = snapshot.path.split(separator: "/")
        let topLevelFolder = snapshotComponents.first.map(String.init) ?? ""

        // Strip top-level folder from item.path to get relative path within backup
        let itemPathWithinBackup: String
        if item.path.hasPrefix(topLevelFolder + "/") {
            itemPathWithinBackup = String(item.path.dropFirst(topLevelFolder.count + 1))
        } else {
            itemPathWithinBackup = item.path
        }

        // Build the backup path for this folder within the snapshot
        let folderBackupPath = "\(snapshot.path)/\(itemPathWithinBackup)"
        print("[BulkRestore] Folder backup path: \(folderBackupPath)")

        // Load ALL backup contents recursively (listBackupContents returns recursive listing)
        let backupContents = try await DirectRcloneInterface.shared.listBackupContents(
            remote: remoteName,
            snapshotPath: folderBackupPath
        )
        print("[BulkRestore] Found \(backupContents.count) items in backup folder (recursive)")

        // Build set of relative file paths in backup for comparison
        var backupFilePaths: Set<String> = []
        for backupItem in backupContents where !backupItem.isDir {
            backupFilePaths.insert(backupItem.path)
            print("[BulkRestore]   Backup file: \(backupItem.path)")
        }

        // BOTH modes need current folder contents for point-in-time analysis
        let currentFiles = await loadCurrentFolderFilesRecursive(basePath: item.path)
        print("[BulkRestore] Found \(currentFiles.count) files in current folder (recursive)")

        // Build lookup of current files by relative path
        var currentFilesByPath: [String: DirectRemoteFile] = [:]
        for (relativePath, file) in currentFiles {
            currentFilesByPath[relativePath] = file
            print("[BulkRestore]   Current file: \(relativePath) modTime=\(file.modTime)")
        }

        // ============================================================
        // STEP 1: Restore files from backup (modified files at snapshot time)
        // ============================================================
        print("[BulkRestore] --- Step 1: Restoring modified files from backup ---")
        for backupItem in backupContents {
            if backupItem.isDir { continue }
            let relativePath = backupItem.path

            let size = backupItem.size
            let fileName = (relativePath as NSString).lastPathComponent
            let fullBackupPath = "\(folderBackupPath)/\(relativePath)"
            let originalPath = "\(item.path)/\(relativePath)"

            let version = FileVersion(
                originalPath: originalPath,
                backupPath: fullBackupPath,
                timestamp: snapshot.timestamp,
                size: size,
                source: snapshot.source
            )

            await MainActor.run {
                currentOperation = "Restoring \(fileName) (from backup)..."
            }

            if restoreMode == .inPlace {
                print("[BulkRestore] IN-PLACE restore: \(fullBackupPath) -> \(originalPath)")
                try await restoreService.restoreInPlace(version: version, remote: remoteName)
            } else {
                let itemDestPath = destinationPath.isEmpty ? "\(item.name)/\(relativePath)" : "\(destinationPath)/\(item.name)/\(relativePath)"
                print("[BulkRestore] NEW-LOCATION restore: \(fullBackupPath) -> \(itemDestPath)")

                switch destinationLocationType {
                case .local, .externalVolume:
                    let fullPath = destinationVolumePath != nil
                        ? "\(destinationVolumePath!)/\(itemDestPath)"
                        : itemDestPath
                    try await restoreService.restoreToLocalPath(
                        version: version,
                        sourceRemote: remoteName,
                        localPath: fullPath
                    )
                case .remote(let destRemote):
                    try await restoreService.restoreToNewLocation(
                        version: version,
                        remote: remoteName,
                        destinationPath: itemDestPath,
                        destinationRemote: destRemote
                    )
                }
            }
        }

        // ============================================================
        // STEP 2: Handle current files based on restore mode
        // - In-Place: Delete files created after snapshot
        // - New Location: Copy unchanged files that existed at snapshot time
        // ============================================================
        print("[BulkRestore] --- Step 2: Processing current files ---")
        for (relativePath, file) in currentFiles {
            // Skip if this file was in the backup (already handled in Step 1)
            if backupFilePaths.contains(relativePath) {
                print("[BulkRestore] Skipping \(relativePath) - already restored from backup")
                continue
            }

            // Parse file modification time
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var fileModTime: Date? = formatter.date(from: file.modTime)
            if fileModTime == nil {
                formatter.formatOptions = [.withInternetDateTime]
                fileModTime = formatter.date(from: file.modTime)
            }

            let fileName = (relativePath as NSString).lastPathComponent
            let createdAfterSnapshot = fileModTime != nil && fileModTime! > snapshot.timestamp

            if restoreMode == .inPlace {
                // IN-PLACE MODE: Delete files created after snapshot
                if createdAfterSnapshot {
                    let fullPath = "\(item.path)/\(relativePath)"
                    print("[BulkRestore] DELETING (created after snapshot): \(fullPath)")

                    await MainActor.run {
                        currentOperation = "Deleting \(fileName) (created after snapshot)..."
                    }

                    do {
                        try await DirectRcloneInterface.shared.delete(remote: remoteName, path: fullPath, isDirectory: false)
                        print("[BulkRestore] Successfully deleted: \(fullPath)")
                    } catch {
                        print("[BulkRestore] WARNING: Failed to delete \(fullPath): \(error)")
                        // Continue with other files
                    }
                } else {
                    // File existed at snapshot time and wasn't modified - leave it alone
                    print("[BulkRestore] Keeping unchanged: \(relativePath)")
                }
            } else {
                // NEW LOCATION MODE: Copy files that existed at snapshot time
                if createdAfterSnapshot {
                    print("[BulkRestore] Skipping \(relativePath) - created after snapshot")
                    continue
                }

                // File existed at snapshot time - copy it
                await MainActor.run {
                    currentOperation = "Copying \(fileName) (unchanged)..."
                }

                // Create a FileVersion pointing to the current file location
                let currentFilePath = "\(item.path)/\(relativePath)"
                let version = FileVersion(
                    originalPath: currentFilePath,
                    backupPath: currentFilePath, // Source is current location, not backup
                    timestamp: snapshot.timestamp,
                    size: file.size,
                    source: snapshot.source
                )

                let itemDestPath = destinationPath.isEmpty ? "\(item.name)/\(relativePath)" : "\(destinationPath)/\(item.name)/\(relativePath)"
                print("[BulkRestore] Copying unchanged: \(currentFilePath) -> \(itemDestPath)")

                switch destinationLocationType {
                case .local, .externalVolume:
                    let fullPath = destinationVolumePath != nil
                        ? "\(destinationVolumePath!)/\(itemDestPath)"
                        : itemDestPath
                    try await restoreService.restoreToLocalPath(
                        version: version,
                        sourceRemote: remoteName,
                        localPath: fullPath
                    )
                case .remote(let destRemote):
                    try await restoreService.restoreToNewLocation(
                        version: version,
                        remote: remoteName,
                        destinationPath: itemDestPath,
                        destinationRemote: destRemote
                    )
                }
            }
        }

        print("[BulkRestore] ========== POINT-IN-TIME RESTORE COMPLETE ==========")
    }

    /// Load current files in a folder recursively from the remote
    /// Returns tuples of (relativePath, file) where relativePath is relative to basePath
    private func loadCurrentFolderFilesRecursive(basePath: String) async -> [(path: String, file: DirectRemoteFile)] {
        var allFiles: [(path: String, file: DirectRemoteFile)] = []
        var pathsToVisit: [(fullPath: String, relativePath: String)] = [(basePath, "")]
        var visitedPaths: Set<String> = []

        while !pathsToVisit.isEmpty {
            let (currentFullPath, currentRelativePath) = pathsToVisit.removeFirst()

            if visitedPaths.contains(currentFullPath) { continue }
            visitedPaths.insert(currentFullPath)

            let files = await loadCurrentFolderFiles(path: currentFullPath)

            for file in files {
                // Use lastPathComponent to ensure we only get the filename, not any path prefix
                // This handles cases where the rclone library might return full paths in file.name
                let fileName = (file.name as NSString).lastPathComponent

                // Build relative path for this file within the folder we're scanning
                let fileRelativePath = currentRelativePath.isEmpty ? fileName : "\(currentRelativePath)/\(fileName)"

                if file.isDirectory {
                    // Add directory to visit queue
                    let fullDirPath = "\(currentFullPath)/\(fileName)"
                    pathsToVisit.append((fullDirPath, fileRelativePath))
                } else {
                    // Add file to results
                    allFiles.append((fileRelativePath, file))
                    print("[BulkRestore] Found current file: \(fileRelativePath) (from file.name=\(file.name))")
                }
            }
        }

        return allFiles
    }

    /// Load current files in a folder from the remote (single level)
    private func loadCurrentFolderFiles(path: String) async -> [DirectRemoteFile] {
        await withCheckedContinuation { continuation in
            DirectRcloneInterface.shared.listFiles(remote: remoteName, path: path) { result in
                switch result {
                case .success(let files):
                    continuation.resume(returning: files)
                case .failure:
                    continuation.resume(returning: [])
                }
            }
        }
    }
}

// MARK: - Preview

#if DEBUG
struct VirtualFolderView_Previews: PreviewProvider {
    static var previews: some View {
        let sampleSnapshot = BackupSnapshot(
            path: ".backups/2024-01-15_14-30-00",
            timestamp: Date().addingTimeInterval(-86400),
            source: .remoteVersioning(remoteName: "B2"),
            fileCount: 42,
            totalSize: 1024 * 1024 * 100
        )

        VirtualFolderView(
            remoteName: "B2",
            snapshot: sampleSnapshot,
            currentPath: "Documents"
        )
    }
}
#endif
