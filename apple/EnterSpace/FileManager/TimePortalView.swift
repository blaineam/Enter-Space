//
//  TimePortalView.swift
//  Enter Space
//
//  Main Time Portal UI for browsing and restoring file versions
//

import SwiftUI
import os.log

private let tpLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "TimePortal")

// MARK: - FPUI Dismiss Support

/// Environment key for FPUI dismiss action (used when embedded in File Provider UI extension)
struct FPUIDismissActionKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var fpuiDismissAction: (() -> Void)? {
        get { self[FPUIDismissActionKey.self] }
        set { self[FPUIDismissActionKey.self] = newValue }
    }
}

/// Target for opening Time Portal window on macOS
struct TimePortalTarget: Hashable, Codable {
    let remoteName: String
    let currentPath: String
    let selectedFilePath: String?

    init(remoteName: String, currentPath: String, selectedFilePath: String? = nil) {
        self.remoteName = remoteName
        self.currentPath = currentPath
        self.selectedFilePath = selectedFilePath
    }
}

struct TimePortalView: View {

    /// Where the backup lives — remote OR local path. This replaced the bare
    /// `remoteName: String` that made an external-drive backup inexpressible.
    let destination: TimePortalDestination
    /// When set, opens directly to file history for this specific file
    /// This can be set on init OR detected automatically if currentPath is a file
    var selectedFilePath: String? = nil
    /// When true, currentPath IS the backup directory containing date-stamped folders directly
    /// (used when opening from scheduled sync context menu)
    /// When false (default), currentPath is a content folder and we look for versioning folders inside it
    var isBackupDirectoryPath: Bool = false
    /// Where the ORIGINAL files live (for showing neighbouring files and for
    /// in-place restores). Also destination-agnostic.
    var sourceDestination: TimePortalDestination? = nil
    /// The scheduled sync this portal belongs to, when known. Unlocks the
    /// catalog-backed timeline and point-in-time reconstruction; nil keeps the
    /// pre-catalog live-listing behaviour.
    var syncID: UUID? = nil

    /// Screen state a host can start the portal in (a failed or indexing stage,
    /// the storage banner mid-count) without waiting for a real load.
    struct Seed {
        var loadStage: LoadStage = .preparing
        var totalBackupBytes: Int64? = nil
        var isComputingSize = false
        /// Skip the automatic load so the seeded stage stays on screen.
        var skipsLoad = false
        init() {}
    }

    // MARK: Initialisers

    /// PRIMARY. `fs` is a `BackupFs` string: `"b2:Backup/Home"` or
    /// `"/Volumes/Archive/Home"`.
    init(
        fs: String,
        selectedFilePath: String? = nil,
        isBackupDirectoryPath: Bool = false,
        sourceFs: String? = nil,
        syncID: UUID? = nil,
        seed: Seed = Seed()
    ) {
        _loadStage = State(initialValue: seed.loadStage)
        _totalBackupBytes = State(initialValue: seed.totalBackupBytes)
        _isComputingSize = State(initialValue: seed.isComputingSize)
        _hasStartedLoading = State(initialValue: seed.skipsLoad)
        self.destination = TimePortalDestination(fs: fs)
        self.selectedFilePath = selectedFilePath
        self.isBackupDirectoryPath = isBackupDirectoryPath
        self.sourceDestination = sourceFs.map(TimePortalDestination.init(fs:))
        self.syncID = syncID
    }

    /// COMPATIBILITY OVERLOAD — five call sites across the app, the share
    /// dispatcher, the FPUI action extension and the scheduled-sync sheet still
    /// pass a bare remote name plus a path, and they must keep compiling
    /// untouched. Everything it does is build the same `TimePortalDestination`
    /// the fs initialiser builds, so the two entry points cannot drift.
    init(
        remoteName: String,
        currentPath: String,
        selectedFilePath: String? = nil,
        isBackupDirectoryPath: Bool = false,
        sourceRemote: String? = nil,
        sourcePath: String? = nil,
        syncID: UUID? = nil,
        seed: Seed = Seed()
    ) {
        _loadStage = State(initialValue: seed.loadStage)
        _totalBackupBytes = State(initialValue: seed.totalBackupBytes)
        _isComputingSize = State(initialValue: seed.isComputingSize)
        _hasStartedLoading = State(initialValue: seed.skipsLoad)
        self.destination = TimePortalDestination(remoteName: remoteName, currentPath: currentPath)
        self.selectedFilePath = selectedFilePath
        self.isBackupDirectoryPath = isBackupDirectoryPath
        if sourceRemote != nil || sourcePath != nil {
            self.sourceDestination = TimePortalDestination(
                remoteName: sourceRemote ?? "",
                currentPath: sourcePath ?? ""
            )
        }
        self.syncID = syncID
    }

    // MARK: Legacy accessors
    //
    // The body and the rclone helpers below still speak in (remote, path);
    // these keep them working without a second representation of the truth.

    private var remoteName: String { destination.legacyRemoteName }
    private var currentPath: String { destination.path }
    private var sourceRemote: String? { sourceDestination?.remote }
    private var sourcePath: String? { sourceDestination?.path }

    @StateObject private var state = TimePortalState()
    // Per-view discovery service so two Time Portal windows don't share
    // an index. The previous `.shared` made the second window's scan
    // overwrite the first window's snapshots — opening one for B2 and
    // one for a scheduled sync ended up showing the same data in both.
    // Static, side-effect-free queries elsewhere (FileVersionTimeline-
    // View's hasVersions/getVersions helpers) keep using the singleton.
    @StateObject private var discoveryService = VersionDiscoveryService()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.fpuiDismissAction) private var fpuiDismissAction
    #if os(macOS)
    // Opens the unified, cross-destination browser (see the toolbar button).
    @Environment(\.openWindow) private var openWindow
    #endif

    @State private var scheduledSyncs: [ScheduledSync] = []
    @State private var hasStartedLoading = false
    /// Local loading state (default true). Decoupled from the singleton's `isScanning`
    /// so stale singleton state from a prior session can't briefly surface either the
    /// "No Backups Found" empty state or another remote's snapshots.
    @State private var loadStage: LoadStage = .preparing
    @State private var loadTask: Task<Void, Never>? = nil
    /// Detected file path when currentPath turns out to be a file, not a folder
    @State private var detectedFilePath: String? = nil
    /// The actual path to use for folder browsing (may differ from currentPath if currentPath was a file)
    @State private var effectiveCurrentPath: String? = nil

    /// Total bytes used by all backup snapshots in this Time Portal scope.
    /// Computed on demand only — auto-fetching this on first open made the view
    /// look like it never finished loading on remotes with huge backup folders.
    @State private var totalBackupBytes: Int64? = nil
    @State private var isComputingSize: Bool = false

    enum LoadStage: Equatable {
        case preparing                  // Before .task fires
        case detectingPath              // Resolving file vs folder
        case listingSnapshots           // Listing date-stamped backup folders
        case indexingFile(String)       // Single-file mode, locating versions
        case done
        case failed(String)

        var isLoading: Bool {
            switch self {
            case .preparing, .detectingPath, .listingSnapshots, .indexingFile: return true
            case .done, .failed: return false
            }
        }

        var label: String {
            switch self {
            case .preparing: return "Preparing…"
            case .detectingPath: return "Resolving path…"
            case .listingSnapshots: return "Listing snapshots…"
            case .indexingFile(let name): return "Searching for versions of \(name)…"
            case .done: return ""
            case .failed(let msg): return msg
            }
        }
    }

    /// Whether we're in single file mode (opened from "Show Versions" on a file)
    /// Either explicitly set via selectedFilePath, or detected when currentPath is actually a file
    private var isSingleFileMode: Bool { selectedFilePath != nil || detectedFilePath != nil }

    /// The actual file path to use for single file mode
    private var effectiveFilePath: String? { selectedFilePath ?? detectedFilePath }

    /// Whether we're running in FPUI context (detected via environment)
    private var isInFPUI: Bool { fpuiDismissAction != nil }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Storage usage summary — surfaced so the user can see at a glance
                // how much space their version history is occupying.
                if !isSingleFileMode && !discoveryService.versionIndex.snapshots.isEmpty {
                    storageUsageBanner
                    Divider()
                }

                // Timeline Scrubber at top (only for browse mode)
                if !isSingleFileMode && !discoveryService.versionIndex.snapshots.isEmpty {
                    TimelineScrubber(
                        snapshots: discoveryService.versionIndex.snapshots,
                        selectedSnapshot: $state.selectedSnapshot,
                        selectedDate: $state.selectedDate
                    )
                    .frame(height: 88)
                    .padding(.horizontal)

                    Divider()
                }

                // Main Content - no picker needed, just show the appropriate view
                Group {
                    if isSingleFileMode {
                        // Single file mode - show file version history
                        VStack(spacing: 0) {
                            if let file = state.selectedFile {
                                FileVersionTimelineView(
                                    file: file,
                                    remoteName: remoteName,
                                    showsDismissButton: false,  // TimePortalView has toolbar Done button
                                    syncID: syncID
                                )
                            } else if loadStage.isLoading {
                                VStack(spacing: 16) {
                                    ProgressView()
                                        .controlSize(.large)
                                    Text(loadStage.label)
                                        .foregroundColor(.secondary)
                                        .multilineTextAlignment(.center)
                                    Button("Cancel") {
                                        loadTask?.cancel()
                                        loadStage = .failed("Scan cancelled")
                                    }
                                    .buttonStyle(.bordered)
                                }
                                .padding()
                                .frame(maxHeight: .infinity)
                            } else if case .failed(let msg) = loadStage {
                                ContentUnavailableView {
                                    Label("Time Portal Error", systemImage: "exclamationmark.triangle")
                                } description: {
                                    Text(msg)
                                } actions: {
                                    Button("Retry") { startLoad() }
                                        .buttonStyle(.borderedProminent)
                                }
                                .frame(maxHeight: .infinity)
                            } else {
                                ContentUnavailableView(
                                    "No Versions Found",
                                    systemImage: "clock.badge.questionmark",
                                    description: Text("No previous versions of this file were found.")
                                )
                                .frame(maxHeight: .infinity)
                            }
                        }
                    } else {
                        // Folder browse mode
                        if let snapshot = state.selectedSnapshot {
                            VirtualFolderView(
                                destination: destination,
                                snapshot: snapshot,
                                currentPath: isBackupDirectoryPath ? "" : currentPath,
                                isBackupDirectorySnapshot: isBackupDirectoryPath,
                                sourceDestination: sourceDestination,
                                syncID: syncID
                            )
                        } else if loadStage.isLoading {
                            // Local stage indicator with cancel — does NOT depend on
                            // singleton state that can race or persist between sessions.
                            VStack(spacing: 16) {
                                ProgressView()
                                    .controlSize(.large)
                                Text(loadStage.label)
                                    .foregroundColor(.secondary)
                                    .multilineTextAlignment(.center)
                                Button("Cancel") {
                                    loadTask?.cancel()
                                    loadStage = .failed("Scan cancelled")
                                }
                                .buttonStyle(.bordered)
                            }
                            .padding()
                        } else if case .failed(let msg) = loadStage {
                            ContentUnavailableView {
                                Label("Time Portal Error", systemImage: "exclamationmark.triangle")
                            } description: {
                                Text(msg)
                            } actions: {
                                Button("Retry") { startLoad() }
                                    .buttonStyle(.borderedProminent)
                            }
                        } else if discoveryService.versionIndex.snapshots.isEmpty {
                            ContentUnavailableView {
                                Label("No Backups Found", systemImage: "clock.badge.questionmark")
                            } description: {
                                Text("No backup snapshots were found. Enable versioning or run a scheduled sync with backup-dir enabled.")
                            } actions: {
                                Button("Retry") { startLoad() }
                                    .buttonStyle(.bordered)
                            }
                        } else {
                            ContentUnavailableView(
                                "Select a Date",
                                systemImage: "clock.arrow.circlepath",
                                description: Text("Use the timeline above to select a point in time.")
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle("Time Portal")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                #if os(macOS)
                // Escape hatch out of the per-destination framing. This portal
                // is pointed at ONE sync; when the same source is protected by
                // several (three, for a Mac home folder), the useful question
                // is which of them has the freshest copy — and that lives in
                // the unified window, not here. Not shown inside the File
                // Provider UI extension, which has no App Group catalog and no
                // window scenes to open.
                if !isInFPUI {
                    ToolbarItem(placement: .automatic) {
                        Button {
                            openWindow(id: UnifiedTimePortalWindow.id)
                        } label: {
                            Label("All Destinations", systemImage: "square.stack.3d.up")
                        }
                        .help("Compare every destination protecting this folder")
                    }
                }
                #endif
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if let fpuiDismiss = fpuiDismissAction {
                            fpuiDismiss()
                        } else {
                            dismiss()
                        }
                    }
                }
            }
            .task {
                if !isInFPUI && !hasStartedLoading {
                    hasStartedLoading = true
                    startLoad()
                }
            }
            .onAppear {
                if isInFPUI && !hasStartedLoading {
                    hasStartedLoading = true
                    discoveryService.versionIndex.clear()
                    loadStage = .listingSnapshots
                    loadDataSync()
                }
            }
            .onChange(of: discoveryService.isScanning) { _, scanning in
                // FPUI path: scanner flag is the only completion signal we get.
                if !scanning && isInFPUI {
                    loadStage = .done
                }
            }
            .onChange(of: discoveryService.versionIndex.snapshots.count) {
                let snapshots = discoveryService.versionIndex.snapshots
                if !isSingleFileMode && state.selectedSnapshot == nil && !snapshots.isEmpty {
                    state.selectedSnapshot = snapshots.first
                    // As soon as we have any snapshots, the spinner can clear even
                    // if the rest of loadData is still chugging on something slow.
                    if loadStage.isLoading { loadStage = .done }
                }
            }
            .onDisappear {
                loadTask?.cancel()
            }
        }
    }

    // MARK: - Load Orchestration

    /// Cancel any running load and kick off a fresh one. Wraps loadData() in a
    /// 60-second wall-clock timeout so a stalled rclone call can't leave the
    /// spinner up forever — when rclone hangs the user wants to see an error
    /// and a retry button, not stare at a spinner indefinitely.
    private func startLoad() {
        loadTask?.cancel()
        discoveryService.versionIndex.clear()
        // Screenshot automation: skip async path-detection (no real remote to
        // resolve against) and inject the fictional version history directly so
        // the timeline populates immediately instead of spinning on "Resolving…".
        if EnterSpaceScreenshotMode.isActive {
            loadStage = .listingSnapshots
            loadTask = Task { @MainActor in
                let snaps = (try? await DirectRcloneInterface.shared.listBackupSnapshots(
                    remote: remoteName,
                    backupBasePath: currentPath,
                    dateFormat: "yyyy-MM-dd'T'HH-mm-ss")) ?? []
                discoveryService.versionIndex.addSnapshots(snaps)
                if state.selectedSnapshot == nil { state.selectedSnapshot = snaps.first }
                loadStage = .done
            }
            return
        }
        loadStage = .detectingPath
        let task = Task { @MainActor in
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { @MainActor in
                        await loadData()
                    }
                    group.addTask {
                        try await Task.sleep(nanoseconds: 60_000_000_000)
                        throw CancellationError()
                    }
                    _ = try await group.next()
                    group.cancelAll()
                }
                if !Task.isCancelled {
                    loadStage = .done
                }
            } catch is CancellationError {
                if loadStage.isLoading {
                    loadStage = .failed("Time Portal scan timed out after 60s. The remote may be slow or unreachable.")
                }
            } catch {
                loadStage = .failed(error.localizedDescription)
            }
        }
        loadTask = task
    }

    // MARK: - Storage Usage

    /// Compact horizontal banner showing total bytes used by all backup snapshots.
    /// Tap the refresh icon to recompute (e.g. after a restore deletes versions).
    private var storageUsageBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "externaldrive.badge.timemachine")
                .foregroundColor(.accentColor)
                .font(.subheadline)

            let snapCount = discoveryService.versionIndex.snapshots.count
            Text("\(snapCount) snapshots")
                .font(.caption)
                .foregroundColor(.secondary)

            Text("·")
                .font(.caption)
                .foregroundColor(.secondary.opacity(0.5))

            // Show the running total even while computing — operations/size can
            // take minutes on huge backup folders, and a spinner-only banner left
            // the user wondering whether anything was happening at all.
            if let bytes = totalBackupBytes {
                HStack(spacing: 4) {
                    if isComputingSize {
                        ProgressView().scaleEffect(0.6).frame(width: 12, height: 12)
                    }
                    Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                    if isComputingSize {
                        Text("(adding…)").font(.caption2).foregroundColor(.secondary)
                    }
                }
            } else if isComputingSize {
                HStack(spacing: 4) {
                    ProgressView().scaleEffect(0.6).frame(width: 12, height: 12)
                    Text("calculating…").font(.caption).foregroundColor(.secondary)
                }
            } else {
                Text("not calculated").font(.caption).foregroundColor(.secondary)
            }

            Spacer()

            Button {
                Task { await computeBackupSize() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.caption)
            }
            .buttonStyle(.plain)
            .help("Recalculate version history size")
            .disabled(isComputingSize)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.08))
    }

    /// Resolve the rclone fs path that contains all date-stamped snapshot folders.
    /// Returns nil when we can't determine a single path (e.g. multi-source bisync).
    private func backupBaseFs() -> String? {
        TimePortalLogic.backupBaseFs(
            destination: destination,
            isBackupDirectoryPath: isBackupDirectoryPath,
            currentPath: currentPath,
            versioningConfig: destination.remote.flatMap { SharedData.versioningConfig(for: $0) })
    }

    /// Compute total bytes across all backup snapshots, publishing the running
    /// total as each snapshot resolves (see `TimePortalLogic.totalBackupBytes`).
    private func computeBackupSize() async {
        let snapshots = discoveryService.versionIndex.snapshots
        guard !snapshots.isEmpty || backupBaseFs() != nil else { return }

        await MainActor.run {
            isComputingSize = true
            totalBackupBytes = 0
        }

        await TimePortalLogic.totalBackupBytes(
            snapshots: snapshots, destination: destination, baseFs: backupBaseFs()
        ) { running in
            await MainActor.run { totalBackupBytes = running }
        }

        await MainActor.run { isComputingSize = false }
    }

    private func loadData() async {
        loadStage = .detectingPath
        // First, detect if currentPath is actually a file (not a folder)
        // This handles the case where FPE context menu passes a file path as currentPath
        if selectedFilePath == nil && detectedFilePath == nil {
            let isFile = await checkIfPathIsFile(currentPath)
            if isFile {
                tpLogger.info("[TimePortal] Detected currentPath '\(LogRedaction.name(self.currentPath), privacy: .public)' is a FILE")
                await MainActor.run {
                    detectedFilePath = currentPath
                    effectiveCurrentPath = (currentPath as NSString).deletingLastPathComponent
                }
            }
        }

        if Task.isCancelled { return }

        #if !FILE_PROVIDER_EXTENSION
        if !isSingleFileMode {
            scheduledSyncs = await MainActor.run { ScheduledSyncManager.shared.scheduledSyncs }
        }
        #endif

        if !isSingleFileMode {
            loadStage = .listingSnapshots
            await refreshSnapshots()
        }

        if let filePath = effectiveFilePath {
            let fileName = (filePath as NSString).lastPathComponent
            loadStage = .indexingFile(fileName)
            await findVersionsForFile(filePath)
        }
    }

    /// Check if a path points to a file (not a directory) by querying rclone
    private func checkIfPathIsFile(_ path: String) async -> Bool {
        // Normalize path - remove leading slash for rclone
        var normalizedPath = path
        while normalizedPath.hasPrefix("/") {
            normalizedPath = String(normalizedPath.dropFirst())
        }

        // If path is empty or root, it's definitely a folder
        guard !normalizedPath.isEmpty else {
            return false
        }

        // Quick heuristic: if path has a file extension, it's likely a file
        // This avoids an API call in most cases
        let lastComponent = (normalizedPath as NSString).lastPathComponent
        let ext = (lastComponent as NSString).pathExtension
        if !ext.isEmpty {
            // Has extension - likely a file, but verify with rclone
            // Get parent directory and list files to check
            let parentPath = (normalizedPath as NSString).deletingLastPathComponent

            return await withCheckedContinuation { continuation in
                DirectRcloneInterface.shared.listFiles(remote: remoteName, path: parentPath) { result in
                    switch result {
                    case .success(let files):
                        // Look for the file in the listing
                        let isFile = files.contains { file in
                            let fileName = (file.name as NSString).lastPathComponent
                            return fileName == lastComponent && !file.isDirectory
                        }
                        continuation.resume(returning: isFile)
                    case .failure:
                        // On error, fall back to extension heuristic
                        continuation.resume(returning: true)
                    }
                }
            }
        }

        // No extension - likely a folder
        return false
    }

    /// Ask the catalog for the sync's real run boundaries.
    ///
    /// A scrubber built from "whatever dated directories happen to still be on
    /// the destination" is showing retention's leftovers, not the backup's
    /// history. The catalog knows every run — including the ones whose churn
    /// has since been pruned — so those are the stops we offer. Returns false
    /// when there is no catalog, and the caller falls through to the live scan.
    private func loadCatalogTimeline() -> Bool {
        #if FILE_PROVIDER_EXTENSION
        return false
        #else
        guard let syncID else { return false }
        let source = BackupSource.scheduledSync(
            syncId: syncID,
            syncName: (currentPath as NSString).lastPathComponent,
            restoreBasePath: sourcePath ?? "",
            restoreRemote: sourceRemote,
            backupRelativeToDestination: currentPath
        )
        guard let snapshots = VersionDiscoveryService.catalogTimelineSnapshots(
            syncID: syncID, destination: destination, source: source
        ), !snapshots.isEmpty else { return false }

        tpLogger.info("[TimePortal] Catalog timeline: \(snapshots.count) run boundaries")
        discoveryService.versionIndex.addSnapshots(snapshots)
        return true
        #endif
    }

    private func refreshSnapshots() async {
        // Catalog first — real run boundaries beat inferred ones.
        if loadCatalogTimeline() { return }

        if isBackupDirectoryPath {
            // currentPath IS the backup directory (from scheduled sync context menu)
            // Scan it directly for date-stamped snapshot folders
            await scanBackupDirectoryDirectly()
        } else {
            // Normal mode: look for versioning folders inside currentPath
            let versioningConfig = destination.remote.flatMap { SharedData.versioningConfig(for: $0) }

            await discoveryService.fullScan(
                destination: destination,
                versioningConfig: versioningConfig,
                scheduledSyncs: scheduledSyncs
            )
        }
    }

    /// Scan a backup directory directly (when isBackupDirectoryPath is true)
    /// The currentPath itself contains date-stamped snapshot folders
    private func scanBackupDirectoryDirectly() async {
        tpLogger.info("[TimePortal] Scanning backup directory directly: \(LogRedaction.name(self.destination.fs), privacy: .public)")

        // The bail-out that used to live here —
        //     guard !remoteName.isEmpty else { "local paths not yet supported" }
        // — was the last of the three places that turned an external-drive
        // backup into a silent empty screen. A local backup dir is read with
        // FileManager; nothing else about this function changes.

        discoveryService.isScanning = true
        discoveryService.versionIndex.clear()

        do {
            // List the backup directory to find date-stamped snapshot folders
            let snapshots: [BackupSnapshot]
            if let remote = destination.remote {
                snapshots = try await DirectRcloneInterface.shared.listBackupSnapshots(
                    remote: remote,
                    backupBasePath: currentPath,
                    dateFormat: "yyyy-MM-dd'T'HH-mm-ss" // Common format, will try others
                )
            } else {
                snapshots = await VersionDiscoveryService.listLocalBackupSnapshots(
                    basePath: currentPath,
                    dateFormat: "yyyy-MM-dd'T'HH-mm-ss",
                    source: .remoteVersioning(remoteName: destination.displayName)
                )
            }

            tpLogger.info("[TimePortal] Found \(snapshots.count) snapshots in backup directory")

            // Add snapshots in a single batch update — eager per-file indexing is
            // skipped because VirtualFolderView lazy-loads contents on selection.
            let updatedSnapshots = snapshots.map { snapshot in
                BackupSnapshot(
                    id: snapshot.id,
                    path: snapshot.path,
                    timestamp: snapshot.timestamp,
                    source: .remoteVersioning(remoteName: destination.displayName),
                    fileCount: snapshot.fileCount,
                    totalSize: snapshot.totalSize
                )
            }
            discoveryService.versionIndex.addSnapshots(updatedSnapshots)

            tpLogger.info("[TimePortal] Backup directory scan complete: \(self.discoveryService.versionIndex.snapshots.count) snapshots")

        } catch {
            tpLogger.error("[TimePortal] Error scanning backup directory: \(error.localizedDescription)")
        }

        discoveryService.isScanning = false
    }

    private func findVersionsForFile(_ filePath: String) async {
        // Look for versions of this specific file in the version index
        print("[TimePortal] findVersionsForFile called with: '\(filePath)'")

        // Wait a moment for indexing to complete
        try? await Task.sleep(nanoseconds: 500_000_000)

        let versions = discoveryService.versionIndex.versions(for: filePath)
        print("[TimePortal] Found \(versions.count) versions in index for '\(filePath)'")

        // If no versions found with the given path, try without leading slash
        var normalizedPath = filePath
        while normalizedPath.hasPrefix("/") {
            normalizedPath = String(normalizedPath.dropFirst())
        }

        let versionsNormalized = discoveryService.versionIndex.versions(for: normalizedPath)
        print("[TimePortal] Found \(versionsNormalized.count) versions with normalized path '\(normalizedPath)'")

        // Also list all paths in the index for debugging
        let allPaths = discoveryService.versionIndex.pathsWithVersions
        print("[TimePortal] All paths in index: \(allPaths)")

        await MainActor.run {
            // Use whichever found versions
            let finalVersions = versions.isEmpty ? versionsNormalized : versions
            if let latestVersion = finalVersions.first {
                print("[TimePortal] Setting selectedFile to version with originalPath: '\(latestVersion.originalPath)'")
                state.selectedFile = latestVersion
            } else {
                print("[TimePortal] No versions found - creating placeholder FileVersion for path: '\(normalizedPath)'")
                // Create a placeholder FileVersion so the UI can at least try to discover versions
                state.selectedFile = FileVersion(
                    originalPath: normalizedPath,
                    backupPath: "",
                    timestamp: Date(),
                    size: 0,
                    source: .remoteVersioning(remoteName: remoteName)
                )
            }
        }
    }

    // MARK: - FPUI Sync Methods (for File Provider UI Extension context)

    /// Synchronous data loading for FPUI context where async/await doesn't work reliably
    private func loadDataSync() {
        tpLogger.info("[TimePortal-FPUI] loadDataSync called, isSingleFileMode=\(self.isSingleFileMode), selectedFilePath='\(LogRedaction.name(self.selectedFilePath ?? "nil"), privacy: .public)', currentPath='\(LogRedaction.name(self.currentPath), privacy: .public)'")

        // First, detect if currentPath is actually a file (not a folder)
        // This handles the case where FPE context menu passes a file path as currentPath
        if selectedFilePath == nil && detectedFilePath == nil {
            if checkIfPathIsFileSync(currentPath) {
                tpLogger.info("[TimePortal-FPUI] Detected currentPath '\(LogRedaction.name(self.currentPath), privacy: .public)' is a FILE, switching to single-file mode")
                DispatchQueue.main.async {
                    self.detectedFilePath = self.currentPath
                    self.effectiveCurrentPath = (self.currentPath as NSString).deletingLastPathComponent
                }
                // Proceed with single file mode
                tpLogger.info("[TimePortal-FPUI] Calling findVersionsForFileSync with detected file path: '\(LogRedaction.name(self.currentPath), privacy: .public)'")
                findVersionsForFileSync(currentPath)
                return
            }
        }

        if isSingleFileMode {
            // Single file mode - find versions for the specific file
            if let filePath = effectiveFilePath {
                tpLogger.info("[TimePortal-FPUI] Calling findVersionsForFileSync with path: '\(LogRedaction.name(filePath), privacy: .public)'")
                findVersionsForFileSync(filePath)
            } else {
                tpLogger.error("[TimePortal-FPUI] effectiveFilePath is nil but isSingleFileMode is true!")
            }
        } else {
            // Folder browse mode - scan for snapshots
            tpLogger.info("[TimePortal-FPUI] Folder browse mode - calling refreshSnapshotsSync")
            refreshSnapshotsSync()
        }
    }

    /// Synchronous check if a path points to a file (not a directory)
    private func checkIfPathIsFileSync(_ path: String) -> Bool {
        // Normalize path - remove leading slash for rclone
        var normalizedPath = path
        while normalizedPath.hasPrefix("/") {
            normalizedPath = String(normalizedPath.dropFirst())
        }

        // If path is empty or root, it's definitely a folder
        guard !normalizedPath.isEmpty else {
            return false
        }

        // Quick heuristic: if path has a file extension, it's likely a file
        let lastComponent = (normalizedPath as NSString).lastPathComponent
        let ext = (lastComponent as NSString).pathExtension
        if !ext.isEmpty {
            // Has extension - likely a file, verify with rclone
            let parentPath = (normalizedPath as NSString).deletingLastPathComponent

            if let files = listFilesSync(remote: remoteName, path: parentPath) {
                // Look for the file in the listing
                return files.contains { file in
                    let fileName = (file.name as NSString).lastPathComponent
                    return fileName == lastComponent && !file.isDirectory
                }
            }
            // On error, fall back to extension heuristic (assume it's a file)
            return true
        }

        // No extension - likely a folder
        return false
    }

    /// Helper to list files synchronously using semaphore
    private func listFilesSync(remote: String, path: String) -> [DirectRemoteFile]? {
        tpLogger.info("[TimePortal-FPUI] listFilesSync: remote='\(LogRedaction.text(remote), privacy: .public)', path='\(LogRedaction.name(path), privacy: .public)'")
        let semaphore = DispatchSemaphore(value: 0)
        var result: [DirectRemoteFile]?

        DirectRcloneInterface.shared.listFiles(remote: remote, path: path) { listResult in
            switch listResult {
            case .success(let files):
                tpLogger.info("[TimePortal-FPUI] listFilesSync success: \(files.count) files")
                result = files
            case .failure(let error):
                tpLogger.error("[TimePortal-FPUI] listFilesSync error: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                result = nil
            }
            semaphore.signal()
        }

        semaphore.wait()
        return result
    }

    /// Synchronous snapshot refresh for FPUI context
    private func refreshSnapshotsSync() {
        tpLogger.info("[TimePortal-FPUI] refreshSnapshotsSync called for remote=\(LogRedaction.name(self.remoteName), privacy: .public), path=\(LogRedaction.name(self.currentPath), privacy: .public), isBackupDirectoryPath=\(self.isBackupDirectoryPath)")

        // Mark as scanning
        DispatchQueue.main.async {
            self.discoveryService.isScanning = true
        }

        DispatchQueue.global(qos: .userInitiated).async {
            var foundSnapshots: [BackupSnapshot] = []

            // Determine where to look for date-stamped snapshot folders
            let scanPath: String
            if self.isBackupDirectoryPath {
                // currentPath IS the backup directory containing date folders directly
                scanPath = self.currentPath
                tpLogger.info("[TimePortal-FPUI] Scanning backup directory directly at: \(LogRedaction.name(scanPath), privacy: .public)")
            } else {
                // Look for versioning folder pattern: <folder>/.<folder>-versioning
                let pathComponents = self.currentPath.split(separator: "/")
                let topFolder = pathComponents.isEmpty ? "" : String(pathComponents[0])
                let versioningFolderName = ".\(topFolder)-versioning"
                scanPath = topFolder.isEmpty ? versioningFolderName : "\(topFolder)/\(versioningFolderName)"
                tpLogger.info("[TimePortal-FPUI] Looking for versioning folder at: \(LogRedaction.name(scanPath), privacy: .public)")
            }

            // List contents of the scan path to find date-based subfolders
            if let items = self.listFilesSync(remote: self.remoteName, path: scanPath) {
                tpLogger.info("[TimePortal-FPUI] Found \(items.count) items in scan path")

                for item in items {
                    guard item.isDirectory else {
                        continue
                    }

                    let name = item.name
                    tpLogger.info("[TimePortal-SYNC] Found item - name: '\(LogRedaction.name(name), privacy: .public)', path: '\(LogRedaction.name(item.path), privacy: .public)'")

                    // Extract just the folder name (last path component) in case name includes full path
                    let folderName = (name as NSString).lastPathComponent

                    // Try to parse timestamp from folder name
                    if let timestamp = self.parseSnapshotTimestamp(from: folderName) {
                        let snapshotPath = "\(scanPath)/\(folderName)"
                        tpLogger.info("[TimePortal-SYNC] Built snapshot path: \(LogRedaction.name(snapshotPath), privacy: .public)")
                        let snapshot = BackupSnapshot(
                            path: snapshotPath,
                            timestamp: timestamp,
                            source: .remoteVersioning(remoteName: self.remoteName),
                            fileCount: nil,
                            totalSize: nil
                        )
                        foundSnapshots.append(snapshot)
                        tpLogger.info("[TimePortal-SYNC] Found snapshot: \(LogRedaction.name(folderName), privacy: .public) -> \(timestamp)")
                    }
                }

                // Sort by timestamp descending (newest first)
                foundSnapshots.sort { $0.timestamp > $1.timestamp }
            } else {
                tpLogger.error("[TimePortal-FPUI] Failed to list scan path at: \(LogRedaction.name(scanPath), privacy: .public)")
            }

            // Update UI on main thread - clear and replace atomically
            DispatchQueue.main.async {
                self.discoveryService.isScanning = false

                // Clear the index first, then add all snapshots
                // This ensures no accumulation between sessions
                self.discoveryService.versionIndex.clear()
                tpLogger.info("[TimePortal-FPUI] Index cleared, adding \(foundSnapshots.count) snapshots")

                for snapshot in foundSnapshots {
                    self.discoveryService.versionIndex.addSnapshot(snapshot)
                }

                tpLogger.info("[TimePortal-FPUI] Total snapshots found: \(foundSnapshots.count)")

                // Auto-select first snapshot
                if self.state.selectedSnapshot == nil && !foundSnapshots.isEmpty {
                    self.state.selectedSnapshot = foundSnapshots.first
                }
            }
        }
    }

    /// Synchronous version finding for single file mode in FPUI context
    private func findVersionsForFileSync(_ filePath: String) {
        tpLogger.info("[TimePortal-FPUI] findVersionsForFileSync called with: '\(LogRedaction.name(filePath), privacy: .public)'")

        // Mark as scanning
        DispatchQueue.main.async {
            self.discoveryService.isScanning = true
        }

        DispatchQueue.global(qos: .userInitiated).async {
            var normalizedPath = filePath
            while normalizedPath.hasPrefix("/") {
                normalizedPath = String(normalizedPath.dropFirst())
            }
            tpLogger.info("[TimePortal-FPUI] normalizedPath: '\(LogRedaction.name(normalizedPath), privacy: .public)'")

            // Extract folder structure for versioning path
            let pathComponents = normalizedPath.split(separator: "/")
            tpLogger.info("[TimePortal-FPUI] pathComponents: \(LogRedaction.name(pathComponents.map { String($0) }), privacy: .public)")

            guard !pathComponents.isEmpty else {
                tpLogger.error("[TimePortal-FPUI] Invalid file path - no components")
                DispatchQueue.main.async {
                    self.discoveryService.isScanning = false
                }
                return
            }

            let topFolder = String(pathComponents[0])
            let versioningFolderName = ".\(topFolder)-versioning"
            let versioningBasePath = "\(topFolder)/\(versioningFolderName)"

            // The file's relative path within the top folder
            let relativeFilePath = pathComponents.dropFirst().joined(separator: "/")
            let fileName = pathComponents.last.map(String.init) ?? ""

            tpLogger.info("[TimePortal-FPUI] Looking for versions in: \(LogRedaction.text(versioningBasePath), privacy: .public)")
            tpLogger.info("[TimePortal-FPUI] relativeFilePath: '\(LogRedaction.name(relativeFilePath), privacy: .public)', fileName: '\(LogRedaction.name(fileName), privacy: .public)'")

            var foundVersions: [FileVersion] = []

            // List date folders in versioning directory
            tpLogger.info("[TimePortal-FPUI] Listing date folders at: \(LogRedaction.text(versioningBasePath), privacy: .public)")
            if let dateFolders = self.listFilesSync(remote: self.remoteName, path: versioningBasePath) {
                tpLogger.info("[TimePortal-FPUI] Found \(dateFolders.count) date folders")
                for dateFolder in dateFolders {
                    tpLogger.info("[TimePortal-FPUI] Date folder: name='\(LogRedaction.name(dateFolder.name), privacy: .public)', isDir=\(dateFolder.isDirectory)")
                    guard dateFolder.isDirectory else {
                        continue
                    }

                    // Extract just the folder name (last path component)
                    let dateFolderName = (dateFolder.name as NSString).lastPathComponent

                    // Try to parse timestamp from folder name
                    guard let timestamp = self.parseSnapshotTimestamp(from: dateFolderName) else {
                        tpLogger.warning("[TimePortal-FPUI] Could not parse timestamp from: '\(LogRedaction.name(dateFolderName), privacy: .public)'")
                        continue
                    }
                    tpLogger.info("[TimePortal-FPUI] Parsed timestamp: \(timestamp) from '\(LogRedaction.name(dateFolderName), privacy: .public)'")

                    // Build the path to search for the file
                    let searchPath: String
                    if relativeFilePath.isEmpty {
                        searchPath = "\(versioningBasePath)/\(dateFolderName)"
                    } else {
                        // Get parent directory of the file
                        let parentPath = (relativeFilePath as NSString).deletingLastPathComponent
                        if parentPath.isEmpty {
                            searchPath = "\(versioningBasePath)/\(dateFolderName)"
                        } else {
                            searchPath = "\(versioningBasePath)/\(dateFolderName)/\(parentPath)"
                        }
                    }
                    tpLogger.info("[TimePortal-FPUI] Searching for file at: \(LogRedaction.name(searchPath), privacy: .public)")

                    // Check if file exists at this path
                    if let filesInPath = self.listFilesSync(remote: self.remoteName, path: searchPath) {
                        tpLogger.info("[TimePortal-FPUI] Found \(filesInPath.count) files in \(LogRedaction.name(searchPath), privacy: .public)")
                        for file in filesInPath {
                            let fileNameFromResult = (file.name as NSString).lastPathComponent
                            tpLogger.info("[TimePortal-FPUI]   File: '\(LogRedaction.name(file.name), privacy: .public)' -> '\(LogRedaction.name(fileNameFromResult), privacy: .public)', isDir=\(file.isDirectory)")
                            guard !file.isDirectory, fileNameFromResult == fileName else {
                                continue
                            }

                            let size = file.size
                            let backupPath = "\(versioningBasePath)/\(dateFolderName)/\(relativeFilePath.isEmpty ? fileName : relativeFilePath)"

                            let version = FileVersion(
                                originalPath: normalizedPath,
                                backupPath: backupPath,
                                timestamp: timestamp,
                                size: size,
                                source: .remoteVersioning(remoteName: self.remoteName)
                            )
                            foundVersions.append(version)
                            tpLogger.info("[TimePortal-FPUI] Found version: \(LogRedaction.name(backupPath), privacy: .public) @ \(timestamp)")
                        }
                    } else {
                        tpLogger.warning("[TimePortal-FPUI] Failed to list files at: \(LogRedaction.name(searchPath), privacy: .public)")
                    }
                }

                // Sort by timestamp descending (newest first)
                foundVersions.sort { $0.timestamp > $1.timestamp }
            } else {
                tpLogger.error("[TimePortal-FPUI] Failed to list versioning folder at: \(LogRedaction.text(versioningBasePath), privacy: .public)")
            }

            tpLogger.info("[TimePortal-FPUI] Total versions found: \(foundVersions.count)")

            // Update UI on main thread - clear and replace atomically
            DispatchQueue.main.async {
                self.discoveryService.isScanning = false

                // Clear the index first, then add all versions
                // This ensures no accumulation between sessions
                self.discoveryService.versionIndex.clear()
                tpLogger.info("[TimePortal-FPUI] Index cleared, adding \(foundVersions.count) versions")

                for version in foundVersions {
                    self.discoveryService.versionIndex.addVersion(version)
                }

                // Set selected file
                if let latestVersion = foundVersions.first {
                    tpLogger.info("[TimePortal-FPUI] Setting selectedFile to: \(LogRedaction.text(latestVersion.originalPath), privacy: .public)")
                    self.state.selectedFile = latestVersion
                } else {
                    tpLogger.warning("[TimePortal-FPUI] No versions found, creating placeholder for: \(LogRedaction.name(normalizedPath), privacy: .public)")
                    self.state.selectedFile = FileVersion(
                        originalPath: normalizedPath,
                        backupPath: "",
                        timestamp: Date(),
                        size: 0,
                        source: .remoteVersioning(remoteName: self.remoteName)
                    )
                }
            }
        }
    }

    /// Parse timestamp from snapshot folder name supporting all
    /// VersioningDateFormatPreset formats.
    ///
    /// Delegates to `SnapshotTimestampParser` so the remote path and the local
    /// path (added when local destinations became first-class) accept exactly
    /// the same set of directory names — two copies would mean a snapshot that
    /// shows up on one destination kind and not the other.
    private func parseSnapshotTimestamp(from folderName: String) -> Date? {
        SnapshotTimestampParser.parse(folderName)
    }

}

// MARK: - Snapshot List View

struct SnapshotListView: View {
    let snapshots: [BackupSnapshot]
    @Binding var selectedSnapshot: BackupSnapshot?
    let onSelect: (BackupSnapshot) -> Void

    var body: some View {
        if snapshots.isEmpty {
            ContentUnavailableView(
                "No Backups Found",
                systemImage: "clock.badge.questionmark",
                description: Text("No backup snapshots were found. Enable versioning or run a scheduled sync with backup-dir enabled.")
            )
        } else {
            List(snapshots) { snapshot in
                SnapshotRow(snapshot: snapshot, isSelected: selectedSnapshot?.id == snapshot.id)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        selectedSnapshot = snapshot
                        onSelect(snapshot)
                    }
            }
            .listStyle(.plain)
        }
    }
}

struct SnapshotRow: View {
    let snapshot: BackupSnapshot
    let isSelected: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(snapshot.formattedTimestamp)
                    .font(.headline)

                Text(snapshot.relativeTimestamp)
                    .font(.subheadline)
                    .foregroundColor(.secondary)

                HStack(spacing: 12) {
                    if let count = snapshot.fileCount {
                        Label("\(count) files", systemImage: "doc")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }

                    if let size = snapshot.formattedSize {
                        Label(size, systemImage: "externaldrive")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }

            Spacer()

            // Source indicator
            Label(snapshot.source.displayName, systemImage: snapshot.source.iconName)
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(8)
        }
        .padding(.vertical, 4)
        .background(isSelected ? Color.accentColor.opacity(0.1) : Color.clear)
        .cornerRadius(8)
    }
}

// MARK: - Empty State for No Versioning

struct NoVersioningView: View {
    let remoteName: String
    @State private var showingVersioningSettings = false

    var body: some View {
        ContentUnavailableView {
            Label("Versioning Not Enabled", systemImage: "clock.arrow.circlepath")
        } description: {
            Text("Enable file versioning for \(remoteName) to browse and restore previous versions of your files.")
        } actions: {
            Button("Enable Versioning") {
                showingVersioningSettings = true
            }
            .buttonStyle(.borderedProminent)
        }
        .sheet(isPresented: $showingVersioningSettings) {
            RemoteVersioningView(remoteName: remoteName)
        }
    }
}

// MARK: - Preview

#Preview("Folder Browse Mode") {
    TimePortalView(remoteName: "B2", currentPath: "Documents")
}

#Preview("Single File Mode") {
    TimePortalView(remoteName: "B2", currentPath: "Documents", selectedFilePath: "Documents/report.pdf")
}
