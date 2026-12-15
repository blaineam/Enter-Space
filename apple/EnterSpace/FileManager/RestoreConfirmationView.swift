//
//  RestoreConfirmationView.swift
//  Enter Space
//
//  Confirmation dialog for file restore operations
//

import SwiftUI
import Combine

// MARK: - What a restore needs from the service

/// The three restore operations the confirmation sheets drive. `RestoreService` is the
/// only production conformer; the seam exists so the sheets' decision logic (which call
/// each mode and destination makes, and what a failure reads like) can run in a test
/// without rclone or a real backup.
protocol FileRestoring {
    @discardableResult
    func restoreInPlace(version: FileVersion, remote: String) async throws -> RestoreOperation
    @discardableResult
    func restoreToNewLocation(version: FileVersion, remote: String, destinationPath: String,
                              destinationRemote: String?) async throws -> RestoreOperation
    @discardableResult
    func restoreToLocalPath(version: FileVersion, sourceRemote: String, localPath: String) async throws -> RestoreOperation
}

extension RestoreService: FileRestoring {}

/// Which service call a single-file restore makes. Pure routing, extracted from the sheet.
enum RestoreConfirmationAction {
    static func perform(version: FileVersion,
                        remoteName: String,
                        mode: RestoreOperation.RestoreMode,
                        destinationType: LocationType,
                        customDestination: String,
                        using service: FileRestoring) async throws {
        switch mode {
        case .inPlace:
            try await service.restoreInPlace(version: version, remote: remoteName)

        case .toNewLocation:
            // Handle different destination types
            switch destinationType {
            case .local:
                // Download from remote to local filesystem
                try await service.restoreToLocalPath(
                    version: version,
                    sourceRemote: remoteName,
                    localPath: customDestination
                )

            case .externalVolume(let volumePath):
                // Download from remote to external volume
                try await service.restoreToLocalPath(
                    version: version,
                    sourceRemote: remoteName,
                    localPath: externalVolumePath(volume: volumePath, relative: customDestination)
                )

            case .remote(let destRemote):
                // Copy from source remote to destination remote
                try await service.restoreToNewLocation(
                    version: version,
                    remote: remoteName,
                    destinationPath: customDestination,
                    destinationRemote: destRemote
                )
            }

        case .entireFolder:
            // Not applicable for single file
            break
        }
    }

    static func externalVolumePath(volume: String, relative: String) -> String {
        volume.hasSuffix("/") ? "\(volume)\(relative)" : "\(volume)/\(relative)"
    }

    /// The "<name>_restored.<ext>" default for the Copy to New Location field.
    static func defaultCopyName(fileName: String, parentPath: String) -> String {
        let baseName = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        let leaf = ext.isEmpty ? "\(baseName)_restored" : "\(baseName)_restored.\(ext)"
        return parentPath.isEmpty ? leaf : "\(parentPath)/\(leaf)"
    }
}

struct RestoreConfirmationView: View {
    let version: FileVersion
    let remoteName: String
    let currentFileExists: Bool
    var remotes: [Remote] = []
    var onRestoreComplete: (() -> Void)? = nil

    @StateObject private var restoreService = RestoreService.shared
    private let restorer: FileRestoring
    @State private var restoreMode: RestoreOperation.RestoreMode
    @State private var customDestination: String = ""
    @State private var isRestoring: Bool
    @State private var restoreComplete: Bool
    @State private var restoreError: String?
    @Environment(\.dismiss) private var dismiss

    /// `service` and the `initial…` parameters exist so a test can inject a fake service and
    /// put the sheet in any state without pressing buttons; the app uses the defaults.
    init(version: FileVersion,
         remoteName: String,
         currentFileExists: Bool,
         remotes: [Remote] = [],
         onRestoreComplete: (() -> Void)? = nil,
         service: FileRestoring? = nil,
         initialMode: RestoreOperation.RestoreMode = .inPlace,
         initialError: String? = nil,
         initialComplete: Bool = false,
         initialRestoring: Bool = false) {
        self.version = version
        self.remoteName = remoteName
        self.currentFileExists = currentFileExists
        self.remotes = remotes
        self.onRestoreComplete = onRestoreComplete
        self.restorer = service ?? RestoreService.shared
        _restoreMode = State(initialValue: initialMode)
        _restoreError = State(initialValue: initialError)
        _restoreComplete = State(initialValue: initialComplete)
        _isRestoring = State(initialValue: initialRestoring)
    }

    // LocationPathPicker state
    @State private var destinationLocationType: LocationType = .local
    @State private var destinationRemoteName: String? = nil
    @State private var destinationVolumePath: String? = nil
    @State private var volumes: [ExternalVolume] = []

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Version Info Header
                VStack(spacing: 12) {
                    Image(systemName: "arrow.counterclockwise.circle.fill")
                        .font(.system(size: 48))
                        .foregroundColor(.accentColor)

                    Text("Restore Version")
                        .font(.title2)
                        .fontWeight(.semibold)

                    Text(version.fileName)
                        .font(.headline)
                        .foregroundColor(.secondary)

                    HStack(spacing: 16) {
                        Label(version.formattedSize, systemImage: "doc")
                            .font(.caption)
                        Label(version.formattedTimestamp, systemImage: "clock")
                            .font(.caption)
                    }
                    .foregroundColor(.secondary)
                }
                .padding()

                Divider()

                // Restore Options
                Form {
                    Section {
                        Picker("Restore Mode", selection: $restoreMode) {
                            Text("Replace Current File").tag(RestoreOperation.RestoreMode.inPlace)
                            Text("Copy to New Location").tag(RestoreOperation.RestoreMode.toNewLocation)
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } header: {
                        Text("Restore Mode")
                    } footer: {
                        switch restoreMode {
                        case .inPlace:
                            if let restorePath = version.computeRestorePath() {
                                // Scheduled sync - show the actual restore location (source)
                                let locationDesc = restorePath.remote != nil
                                    ? "\(restorePath.remote!):\(restorePath.path)"
                                    : restorePath.path
                                Text("File will be restored to source location: \(locationDesc)")
                            } else if currentFileExists {
                                Text("The current file will be backed up before being replaced. You can undo this later.")
                            } else {
                                Text("The file will be restored to its original location.")
                            }
                        case .toNewLocation:
                            Text("Creates a copy without modifying the current file.")
                        case .entireFolder:
                            Text("Restores the entire folder to this point in time.")
                        }
                    }

                    if restoreMode == .toNewLocation {
                        Section {
                            LocationPathPicker(
                                label: "",
                                locationType: $destinationLocationType,
                                path: $customDestination,
                                remoteName: $destinationRemoteName,
                                volumePath: $destinationVolumePath,
                                remotes: remotes,
                                volumes: volumes,
                                showLocationPicker: true,
                                onBookmarkCreated: nil
                            )
                        } header: {
                            Text("Destination")
                        } footer: {
                            switch destinationLocationType {
                            case .local:
                                Text("Restore to a folder on this \(DeviceIdentifier.kindName).")
                            case .externalVolume:
                                Text("Restore to an external drive.")
                            case .remote:
                                Text("Restore to a different location on a cloud remote.")
                            }
                        }
                    }

                    if currentFileExists && restoreMode == .inPlace {
                        Section {
                            HStack {
                                Image(systemName: "clock.arrow.circlepath")
                                    .foregroundColor(.green)
                                VStack(alignment: .leading) {
                                    Text("Version Created")
                                        .font(.subheadline)
                                        .fontWeight(.medium)
                                    Text("Current file will become a new version in your backup history")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }
                #if os(macOS)
                .formStyle(.grouped)
                #endif

                // Status messages
                if let error = restoreError {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.red)
                        Text(error)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                    .padding(.horizontal)
                    .padding(.bottom)
                }

                if restoreComplete {
                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Text("Restore completed successfully!")
                            .font(.subheadline)
                    }
                    .padding()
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
                    .opacity(restoreComplete ? 0 : 1)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if restoreComplete {
                        Button("Done") {
                            dismiss()
                        }
                    } else {
                        Button {
                            Task {
                                await performRestore()
                            }
                        } label: {
                            if isRestoring {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text("Restore")
                            }
                        }
                        .disabled(isRestoring || (restoreMode == .toNewLocation && customDestination.isEmpty))
                    }
                }
            }
            .onAppear {
                // Remotes are now passed in as a parameter

                // External volumes not yet implemented
                // #if os(macOS)
                // volumes = ExternalVolumeManager.shared.connectedVolumes
                // #endif

                // Default destination to same remote as source
                destinationLocationType = LocationType.remote(name: remoteName)
                destinationRemoteName = remoteName

                // Default destination to original path with "_restored" suffix
                customDestination = RestoreConfirmationAction.defaultCopyName(
                    fileName: version.fileName, parentPath: version.parentPath)
            }
        }
    }

    private func performRestore() async {
        isRestoring = true
        restoreError = nil

        do {
            try await RestoreConfirmationAction.perform(
                version: version, remoteName: remoteName, mode: restoreMode,
                destinationType: destinationLocationType, customDestination: customDestination,
                using: restorer)

            restoreComplete = true
            // Notify parent to refresh
            onRestoreComplete?()

        } catch {
            restoreError = error.localizedDescription
        }

        isRestoring = false
    }
}

// MARK: - Folder Restore Confirmation

/// One file a folder restore will bring back.
struct FolderRestoreItem: Equatable {
    let name: String
    let backupPath: String
    let originalPath: String
    let size: Int64
    let isDeleted: Bool  // true = was deleted, false = was modified
}

/// Everything a folder restore reads from and writes to. `DirectFolderRestoreSource` is the
/// production implementation (the in-process rclone bridge and `RestoreService`); a test supplies
/// an in-memory one so the plan and the run can be checked without a remote.
protocol FolderRestoreSource {
    /// Entries of the versioning folder, as listed (never throws: a listing that fails is empty).
    func listVersioningFolder(remote: String, path: String) async -> [(name: String, isDirectory: Bool)]
    func listBackupContents(remote: String, snapshotPath: String) async throws -> [BackupContentItem]
    /// One directory of the live tree (a listing that fails is empty).
    func listCurrent(remote: String, path: String) async -> [BackupContentItem]
    func restore(version: FileVersion, remote: String) async throws
    func delete(remote: String, path: String) async throws
}

struct DirectFolderRestoreSource: FolderRestoreSource {
    func listVersioningFolder(remote: String, path: String) async -> [(name: String, isDirectory: Bool)] {
        await withCheckedContinuation { continuation in
            DirectRcloneInterface.shared.listFiles(remote: remote, path: path) { result in
                switch result {
                case .success(let files):
                    continuation.resume(returning: files.map { ($0.name, $0.isDirectory) })
                case .failure(let error):
                    print("[FolderRestore] loadAllSnapshots failed: \(error)")
                    continuation.resume(returning: [])
                }
            }
        }
    }

    func listBackupContents(remote: String, snapshotPath: String) async throws -> [BackupContentItem] {
        try await DirectRcloneInterface.shared.listBackupContents(remote: remote, snapshotPath: snapshotPath)
    }

    func listCurrent(remote: String, path: String) async -> [BackupContentItem] {
        await withCheckedContinuation { (continuation: CheckedContinuation<[BackupContentItem], Never>) in
            DirectRcloneInterface.shared.listFiles(remote: remote, path: path) { result in
                switch result {
                case .success(let files):
                    continuation.resume(returning: files.map { file in
                        BackupContentItem(path: file.path, name: file.name, isDir: file.isDirectory,
                                          size: file.size, modTime: file.modTime)
                    })
                case .failure:
                    continuation.resume(returning: [])
                }
            }
        }
    }

    func restore(version: FileVersion, remote: String) async throws {
        try await RestoreService.shared.restoreInPlace(version: version, remote: remote)
    }

    func delete(remote: String, path: String) async throws {
        try await DirectRcloneInterface.shared.delete(remote: remote, path: path, isDirectory: false)
    }
}

/// The decisions behind a folder restore, with no I/O.
enum FolderRestorePlanner {

    /// `topLevelFolder` and the versioning folder's name, from a snapshot path like
    /// "lestone/.lestone-versioning/2026-01-18_21-07-57".
    static func versioningBase(forSnapshotPath path: String) -> (topLevelFolder: String, versioningBasePath: String) {
        let components = path.split(separator: "/")
        let topLevelFolder = components.first.map(String.init) ?? ""
        var versioningFolder = ""
        for comp in components {
            if comp.hasPrefix(".") && comp.hasSuffix("-versioning") {
                versioningFolder = String(comp)
                break
            }
        }
        let base = topLevelFolder.isEmpty ? versioningFolder : "\(topLevelFolder)/\(versioningFolder)"
        return (topLevelFolder, base)
    }

    /// The restore items and the files to delete, from the three listings.
    ///
    /// - selected: files in the chosen snapshot, keyed by path inside the snapshot.
    /// - later: files found only in later snapshots (earliest later snapshot wins).
    /// - current: the live tree, keyed by path relative to the top-level folder.
    static func plan(snapshot: BackupSnapshot,
                     topLevelFolder: String,
                     selected: [String: BackupContentItem],
                     later: [String: (snapshotPath: String, fileInfo: BackupContentItem)],
                     current: [String: BackupContentItem])
        -> (restore: [FolderRestoreItem], delete: [String]) {

        var restoreItems: [FolderRestoreItem] = []
        var deleteItems: [String] = []

        // 1. Files in the selected snapshot - restore from the selected snapshot.
        for (backupPath, backupItem) in selected {
            let fileName = (backupPath as NSString).lastPathComponent
            let fullOriginalPath = topLevelFolder.isEmpty ? backupPath : "\(topLevelFolder)/\(backupPath)"
            let currentExists = current[backupPath] != nil
            let currentSize = current[backupPath]?.size ?? 0
            if !currentExists || currentSize != backupItem.size {
                restoreItems.append(FolderRestoreItem(
                    name: fileName, backupPath: "\(snapshot.path)/\(backupPath)",
                    originalPath: fullOriginalPath, size: backupItem.size, isDeleted: !currentExists))
            }
        }

        // 2. Files NOT in the selected snapshot but in LATER snapshots: they existed at the
        //    selected time and were modified after, so restore from the earliest later snapshot.
        for (filePath, laterInfo) in later {
            if selected[filePath] != nil { continue }
            let backupSize = laterInfo.fileInfo.size
            let fileName = (filePath as NSString).lastPathComponent
            let fullOriginalPath = topLevelFolder.isEmpty ? filePath : "\(topLevelFolder)/\(filePath)"
            let currentExists = current[filePath] != nil
            let currentSize = current[filePath]?.size ?? 0
            if !currentExists || currentSize != backupSize {
                restoreItems.append(FolderRestoreItem(
                    name: fileName, backupPath: "\(laterInfo.snapshotPath)/\(filePath)",
                    originalPath: fullOriginalPath, size: backupSize, isDeleted: !currentExists))
            }
        }

        // 3. Files in the live tree that are in no snapshot: delete the ones created after the
        //    selected snapshot (judged by modification time).
        let formatter = ISO8601DateFormatter()
        for (currentPath, currentItem) in current {
            guard selected[currentPath] == nil, later[currentPath] == nil else { continue }
            if let modTime = formatter.date(from: currentItem.modTime), modTime > snapshot.timestamp {
                deleteItems.append(topLevelFolder.isEmpty ? currentPath : "\(topLevelFolder)/\(currentPath)")
            }
        }

        // Dictionaries iterate in random order; list the plan the same way every time.
        restoreItems.sort { $0.originalPath < $1.originalPath }
        deleteItems.sort()
        return (restoreItems, deleteItems)
    }

    /// Whether a folder entry is a versioning store that must never be walked or restored.
    static func isVersioningFolderName(_ name: String) -> Bool {
        name.hasPrefix(".") && name.hasSuffix("-versioning")
    }

    /// Snapshot folders in a versioning folder listing: anything whose name parses as a date,
    /// whether or not the backend reports it as a directory.
    static func snapshots(inListing files: [(name: String, isDirectory: Bool)],
                          versioningPath: String, remote: String) -> [BackupSnapshot] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        var out: [BackupSnapshot] = []
        for file in files {
            if let date = formatter.date(from: file.name) {
                out.append(BackupSnapshot(path: "\(versioningPath)/\(file.name)", timestamp: date,
                                          source: .remoteVersioning(remoteName: remote),
                                          fileCount: 0, totalSize: 0))
            }
        }
        return out
    }
}

/// State and work behind `FolderRestoreConfirmationView`.
@MainActor
final class FolderRestoreModel: ObservableObject {
    let snapshot: BackupSnapshot
    let remoteName: String
    private let source: FolderRestoreSource

    @Published var isLoading = true
    @Published var loadError: String?
    @Published var filesToRestore: [FolderRestoreItem] = []
    @Published var filesToDelete: [String] = []
    @Published var isRestoring = false
    @Published var restoreComplete = false
    @Published var restoredCount = 0
    @Published var deletedCount = 0
    @Published var totalCount = 0
    @Published var restoreError: String?
    @Published var currentOperation: String = ""

    init(snapshot: BackupSnapshot, remoteName: String, source: FolderRestoreSource) {
        self.snapshot = snapshot
        self.remoteName = remoteName
        self.source = source
    }

    func loadRestorePlan() async {
        isLoading = true
        loadError = nil

        do {
            print("[FolderRestore] Loading restore plan for snapshot: \(snapshot.path)")

            // Extract top-level folder and versioning folder from snapshot path
            let (topLevelFolder, versioningBasePath) = FolderRestorePlanner.versioningBase(forSnapshotPath: snapshot.path)
            print("[FolderRestore] Top level folder: \(topLevelFolder)")
            print("[FolderRestore] Versioning base path: \(versioningBasePath)")

            // Load ALL snapshots to handle files modified after selected snapshot
            let allSnapshots = await loadAllSnapshots(versioningPath: versioningBasePath)
            print("[FolderRestore] Found \(allSnapshots.count) total snapshots")

            // Sort snapshots by date and find index of selected snapshot
            let sortedSnapshots = allSnapshots.sorted { $0.timestamp < $1.timestamp }
            guard let selectedIndex = sortedSnapshots.firstIndex(where: { $0.path == snapshot.path }) else {
                throw NSError(domain: "FolderRestore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Selected snapshot not found"])
            }
            print("[FolderRestore] Selected snapshot is at index \(selectedIndex) of \(sortedSnapshots.count)")

            // Load backup contents from selected snapshot
            let selectedBackupContents = try await source.listBackupContents(
                remote: remoteName,
                snapshotPath: snapshot.path
            )
            print("[FolderRestore] Selected snapshot has \(selectedBackupContents.count) items")

            // Build map of files in selected snapshot. Reserve capacity
            // so the dictionary doesn't rehash through power-of-two
            // growth on giant snapshots.
            var selectedBackupFiles: [String: BackupContentItem] = [:]
            selectedBackupFiles.reserveCapacity(selectedBackupContents.count)
            for item in selectedBackupContents where !item.isDir {
                selectedBackupFiles[item.path] = item
            }

            // Load backup contents from ALL LATER snapshots (for files modified after selected snapshot)
            // Key: file path, Value: (snapshot path, file info) - earliest later snapshot containing the file
            var laterSnapshotFiles: [String: (snapshotPath: String, fileInfo: BackupContentItem)] = [:]
            for i in (selectedIndex + 1)..<sortedSnapshots.count {
                let laterSnapshot = sortedSnapshots[i]
                let laterContents = try await source.listBackupContents(
                    remote: remoteName,
                    snapshotPath: laterSnapshot.path
                )
                for item in laterContents where !item.isDir {
                    if laterSnapshotFiles[item.path] == nil {
                        // First (earliest) later snapshot containing this file
                        laterSnapshotFiles[item.path] = (laterSnapshot.path, item)
                        print("[FolderRestore] File '\(item.path)' found in later snapshot: \(laterSnapshot.path)")
                    }
                }
            }

            // Load current files
            let currentContents = await loadCurrentContentsRecursive(basePath: topLevelFolder)
            print("[FolderRestore] Loaded \(currentContents.count) current files")

            var currentFilesByPath: [String: BackupContentItem] = [:]
            currentFilesByPath.reserveCapacity(currentContents.count)
            for item in currentContents where !item.isDir {
                currentFilesByPath[item.path] = item
            }

            let plan = FolderRestorePlanner.plan(
                snapshot: snapshot, topLevelFolder: topLevelFolder,
                selected: selectedBackupFiles, later: laterSnapshotFiles, current: currentFilesByPath)

            filesToRestore = plan.restore
            filesToDelete = plan.delete
            totalCount = plan.restore.count + plan.delete.count
            isLoading = false

            print("[FolderRestore] Restore plan complete: \(plan.restore.count) files to restore, \(plan.delete.count) files to delete")

        } catch {
            print("[FolderRestore] Error loading restore plan: \(error)")
            loadError = error.localizedDescription
            isLoading = false
        }
    }

    /// Load all snapshots from the versioning folder
    private func loadAllSnapshots(versioningPath: String) async -> [BackupSnapshot] {
        let files = await source.listVersioningFolder(remote: remoteName, path: versioningPath)
        print("[FolderRestore] loadAllSnapshots: Found \(files.count) items in \(versioningPath)")
        let snapshots = FolderRestorePlanner.snapshots(inListing: files, versioningPath: versioningPath, remote: remoteName)
        print("[FolderRestore] loadAllSnapshots: Returning \(snapshots.count) snapshots")
        return snapshots
    }

    /// Load current files recursively, returning paths relative to basePath
    private func loadCurrentContentsRecursive(basePath: String) async -> [BackupContentItem] {
        var allFiles: [BackupContentItem] = []

        // Use a queue for BFS traversal
        var pathsToVisit = [basePath]
        var visitedPaths: Set<String> = []

        while !pathsToVisit.isEmpty {
            let currentPath = pathsToVisit.removeFirst()
            if visitedPaths.contains(currentPath) {
                continue
            }
            visitedPaths.insert(currentPath)

            let items = await source.listCurrent(remote: remoteName, path: currentPath)

            for item in items {
                let name = item.name
                let isDir = item.isDir

                // Skip versioning folders
                if FolderRestorePlanner.isVersioningFolderName(name) {
                    continue
                }

                // Calculate relative path (relative to basePath)
                let fullPath = currentPath.isEmpty ? name : "\(currentPath)/\(name)"
                let relativePath: String
                if basePath.isEmpty {
                    relativePath = fullPath
                } else if fullPath.hasPrefix(basePath + "/") {
                    relativePath = String(fullPath.dropFirst(basePath.count + 1))
                } else {
                    relativePath = fullPath
                }

                if isDir {
                    // Add directory to visit queue
                    pathsToVisit.append(fullPath)
                } else {
                    // Re-emit with relative path so consumers index by it.
                    allFiles.append(BackupContentItem(
                        path: relativePath,
                        name: item.name,
                        isDir: false,
                        size: item.size,
                        modTime: item.modTime
                    ))
                }
            }
        }

        return allFiles
    }

    func performFolderRestore() async {
        isRestoring = true
        restoreError = nil
        restoredCount = 0
        deletedCount = 0

        do {
            // First, restore files from backup
            for item in filesToRestore {
                currentOperation = "Restoring \(item.name)..."

                let version = FileVersion(
                    originalPath: item.originalPath,
                    backupPath: item.backupPath,
                    timestamp: snapshot.timestamp,
                    size: item.size,
                    source: snapshot.source
                )

                try await source.restore(version: version, remote: remoteName)
                restoredCount += 1
            }

            // Then, delete files created after snapshot
            for filePath in filesToDelete {
                currentOperation = "Deleting \((filePath as NSString).lastPathComponent)..."
                try await source.delete(remote: remoteName, path: filePath)
                deletedCount += 1
            }

            restoreComplete = true

        } catch {
            restoreError = error.localizedDescription
        }

        isRestoring = false
    }
}

struct FolderRestoreConfirmationView: View {
    let snapshot: BackupSnapshot
    let remoteName: String
    let folderPath: String
    let currentItems: [VirtualFolderItem]

    @StateObject private var model: FolderRestoreModel
    @Environment(\.dismiss) private var dismiss

    init(snapshot: BackupSnapshot, remoteName: String, folderPath: String, currentItems: [VirtualFolderItem],
         source: FolderRestoreSource = DirectFolderRestoreSource()) {
        self.snapshot = snapshot
        self.remoteName = remoteName
        self.folderPath = folderPath
        self.currentItems = currentItems
        _model = StateObject(wrappedValue: FolderRestoreModel(snapshot: snapshot, remoteName: remoteName, source: source))
    }

    /// Testability seam: host the sheet over a model a test has already driven.
    init(snapshot: BackupSnapshot, remoteName: String, folderPath: String, currentItems: [VirtualFolderItem],
         model: FolderRestoreModel) {
        self.snapshot = snapshot
        self.remoteName = remoteName
        self.folderPath = folderPath
        self.currentItems = currentItems
        _model = StateObject(wrappedValue: model)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Header
                VStack(spacing: 12) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 40))
                        .foregroundColor(.accentColor)

                    Text("Restore to \(snapshot.formattedTimestamp)")
                        .font(.headline)

                    Text(snapshot.relativeTimestamp)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding()

                Divider()

                if model.isLoading {
                    VStack {
                        ProgressView()
                        Text("Analyzing restore plan...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error = model.loadError {
                    VStack {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                            .foregroundColor(.orange)
                        Text("Error: \(error)")
                            .font(.caption)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Form {
                        // Summary
                        Section("What will happen") {
                            let modifiedCount = model.filesToRestore.filter { !$0.isDeleted }.count
                            let deletedCount = model.filesToRestore.filter { $0.isDeleted }.count

                            if modifiedCount > 0 {
                                HStack(alignment: .top) {
                                    Image(systemName: "arrow.counterclockwise")
                                        .foregroundColor(.orange)
                                    Text("Restore \(modifiedCount) modified file\(modifiedCount == 1 ? "" : "s") to previous version")
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer()
                                }
                            }

                            if deletedCount > 0 {
                                HStack(alignment: .top) {
                                    Image(systemName: "plus.circle")
                                        .foregroundColor(.green)
                                    Text("Restore \(deletedCount) deleted file\(deletedCount == 1 ? "" : "s")")
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer()
                                }
                            }

                            if !model.filesToDelete.isEmpty {
                                HStack(alignment: .top) {
                                    Image(systemName: "trash")
                                        .foregroundColor(.red)
                                    Text("Delete \(model.filesToDelete.count) file\(model.filesToDelete.count == 1 ? "" : "s") created after snapshot")
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer()
                                }
                            }

                            if model.filesToRestore.isEmpty && model.filesToDelete.isEmpty {
                                HStack(alignment: .top) {
                                    Image(systemName: "checkmark.circle")
                                        .foregroundColor(.green)
                                    Text("Folder is already at this point in time")
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer()
                                }
                            }
                        }

                        // Info
                        Section {
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: "info.circle.fill")
                                    .foregroundColor(.blue)
                                Text("This will restore the folder to exactly how it was at \(snapshot.formattedTimestamp). Current versions of modified files will be backed up first.")
                                    .font(.caption)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.horizontal)
                }

                Spacer()

                // Progress
                if model.isRestoring {
                    VStack(spacing: 12) {
                        ProgressView(value: Double(model.restoredCount + model.deletedCount), total: Double(max(model.totalCount, 1)))
                            .padding(.horizontal)

                        Text(model.currentOperation)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding()
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(12)
                    .padding(.horizontal)
                }

                // Completion
                if model.restoreComplete {
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title)
                            .foregroundColor(.green)
                        Text("Restore Complete")
                            .font(.headline)
                        Text("\(model.restoredCount) files restored, \(model.deletedCount) files deleted")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding()
                }

                // Error
                if let error = model.restoreError {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                        .padding()
                }

                // Actions
                HStack(spacing: 16) {
                    Button("Cancel") { dismiss() }
                        .buttonStyle(.bordered)
                        .disabled(model.isRestoring)

                    if model.restoreComplete {
                        Button("Done") { dismiss() }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Restore") {
                            Task { await model.performFolderRestore() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isRestoring || model.isLoading || (model.filesToRestore.isEmpty && model.filesToDelete.isEmpty))
                    }
                }
                .padding()
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 450, minHeight: 500)
        #endif
        .task {
            await model.loadRestorePlan()
        }
    }
}

// MARK: - Preview

#if DEBUG
struct RestoreConfirmationView_Previews: PreviewProvider {
    static var previews: some View {
        let sampleVersion = FileVersion(
            originalPath: "Documents/report.pdf",
            backupPath: ".backups/2024-01-15/Documents/report.pdf",
            timestamp: Date().addingTimeInterval(-86400),
            size: 1024 * 512,
            source: .remoteVersioning(remoteName: "B2")
        )

        RestoreConfirmationView(
            version: sampleVersion,
            remoteName: "B2",
            currentFileExists: true
        )
        .previewDisplayName("Single File Restore")
    }
}

struct FolderRestoreConfirmationView_Previews: PreviewProvider {
    static var previews: some View {
        let sampleSnapshot = BackupSnapshot(
            path: ".backups/2024-01-15",
            timestamp: Date().addingTimeInterval(-86400),
            source: .remoteVersioning(remoteName: "B2"),
            fileCount: 42,
            totalSize: 1024 * 1024 * 100
        )

        FolderRestoreConfirmationView(
            snapshot: sampleSnapshot,
            remoteName: "B2",
            folderPath: "Documents",
            currentItems: []
        )
        .previewDisplayName("Folder Restore")
    }
}
#endif
