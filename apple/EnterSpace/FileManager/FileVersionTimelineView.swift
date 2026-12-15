//
//  FileVersionTimelineView.swift
//  Enter Space
//
//  View showing version history for a single file
//

import SwiftUI
import os.log

private let fvtLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "FileVersionTimeline")

struct FileVersionTimelineView: View {
    let file: FileVersion
    let remoteName: String
    /// Whether to show the inline Done button in the header (for standalone popover use)
    /// Set to false when embedded in TimePortalView which has its own toolbar Done button
    var showsDismissButton: Bool = true
    /// When set alongside an open catalog, history comes from the catalog
    /// instead of a recursive live scan of dated directories — which is both
    /// faster and the only way to see versions whose dated directory has since
    /// been pruned. Nil keeps the pre-catalog scan.
    var syncID: UUID? = nil

    // FPUI detection via environment
    @Environment(\.fpuiDismissAction) private var fpuiDismissAction
    @Environment(\.dismiss) private var dismiss
    private var isInFPUI: Bool { fpuiDismissAction != nil }

    // Per-view instance — same reasoning as TimePortalView. Sharing the
    // singleton meant a second timeline view's scan would clobber the
    // first one's results.
    @StateObject private var discoveryService = VersionDiscoveryService()
    @State private var selectedVersionForRestore: FileVersion?
    @State private var currentFileInfo: [String: Any]?
    @State private var isLoadingCurrentInfo = true
    @State private var isDiscoveringVersions = true
    @State private var versions: [FileVersion] = []
    @State private var remotes: [Remote] = []
    @State private var hasStartedLoading = false

    var body: some View {
        VStack(spacing: 0) {
            // Compact File Header with close button integrated
            HStack(spacing: 12) {
                Image(systemName: "doc.text")
                    .font(.title3)
                    .foregroundColor(.accentColor)

                VStack(alignment: .leading, spacing: 2) {
                    Text(file.fileName)
                        .font(.headline)
                    Text("\(remoteName): \(file.parentPath.isEmpty ? "/" : file.parentPath)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                Text("\(versions.count) version\(versions.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(12)

                // Done button for standalone popover context (no toolbar available)
                if showsDismissButton {
                    Button {
                        if let fpuiDismiss = fpuiDismissAction {
                            fpuiDismiss()
                        } else {
                            dismiss()
                        }
                    } label: {
                        Text("Done")
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular, in: .capsule)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 10)

            Divider()

            // Current Version (compact, inline with loading)
            if isLoadingCurrentInfo {
                HStack {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading...")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
            } else if let info = currentFileInfo {
                CurrentVersionRow(fileInfo: info)
                    .padding(.horizontal)
                    .padding(.vertical, 6)
            }

            Divider()

            // Version List
            let _ = fvtLogger.info("[FileVersionTimeline] Rendering: isDiscoveringVersions=\(self.isDiscoveringVersions), versions.count=\(self.versions.count)")
            if isDiscoveringVersions {
                VStack(spacing: 16) {
                    ProgressView()
                        .controlSize(.large)
                    Text("Finding versions...")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if versions.isEmpty {
                ContentUnavailableView(
                    "No Versions Found",
                    systemImage: "clock.badge.questionmark",
                    description: Text("No previous versions of this file were found in the backup.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(Array(versions.enumerated()), id: \.element.id) { index, version in
                        VersionRow(
                            version: version,
                            isNewest: index == 0,
                            isLast: index == versions.count - 1
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            selectedVersionForRestore = version
                        }
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                    }
                }
                .listStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 500)
        #endif
        .task {
            // Use async loading for main app only
            fvtLogger.info("[FileVersionTimeline] .task fired, isInFPUI=\(self.isInFPUI)")
            if !isInFPUI {
                fvtLogger.info("[FileVersionTimeline] Using ASYNC loading")
                await loadCurrentFileInfo()
                await discoverVersions()
                // Load remotes using the shared filtering logic
                await loadRemotes()
            }
        }
        .onAppear {
            // Use sync loading for FPUI
            fvtLogger.info("[FileVersionTimeline] .onAppear fired, isInFPUI=\(self.isInFPUI), hasStartedLoading=\(self.hasStartedLoading)")
            if isInFPUI && !hasStartedLoading {
                hasStartedLoading = true
                fvtLogger.info("[FileVersionTimeline] Using SYNC loading")
                loadDataSync()
            }
        }
        .sheet(item: $selectedVersionForRestore) { version in
            RestoreConfirmationView(
                version: version,
                remoteName: remoteName,
                currentFileExists: currentFileInfo != nil,
                remotes: remotes,
                onRestoreComplete: {
                    // Trigger refresh after restore completes
                    refreshAfterRestore()
                }
            )
        }
    }

    /// Refresh data after a restore operation
    private func refreshAfterRestore() {
        fvtLogger.info("[FileVersionTimeline] refreshAfterRestore called")
        if isInFPUI {
            // In FPUI, we need to re-discover versions (not just read from cache)
            discoverVersionsSync()
        } else {
            Task {
                await loadCurrentFileInfo()
                await discoverVersions()
            }
        }
    }

    private func loadCurrentFileInfo() async {
        isLoadingCurrentInfo = true
        do {
            currentFileInfo = try await DirectRcloneInterface.shared.getFileInfo(
                remote: remoteName,
                path: file.originalPath
            )
        } catch {
            print("Failed to load current file info: \(error)")
            currentFileInfo = nil
        }
        isLoadingCurrentInfo = false
    }

    /// Load remotes using the shared filtering logic from SharedData.
    /// This ensures consistency with the main remotes tab.
    private func loadRemotes() async {
        remotes = SharedData.loadFilteredRemotesForDisplay()
        fvtLogger.info("[FileVersionTimeline] Loaded \(remotes.count) filtered remotes")
    }

    /// Async wrapper for the completion-based listFiles API
    private func listFilesAsync(remote: String, path: String) async throws -> [DirectRemoteFile] {
        try await withCheckedThrowingContinuation { continuation in
            DirectRcloneInterface.shared.listFiles(remote: remote, path: path) { result in
                switch result {
                case .success(let files):
                    continuation.resume(returning: files)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Catalog-backed history for this path.
    ///
    /// `PointInTimeResolver.history` knows every version the runs recorded,
    /// including ones whose bytes retention has since removed — those come back
    /// with no `contentFs`, and are shown as "existed, unavailable" rather than
    /// silently omitted the way the directory scan omits them.
    /// Returns nil when there is no catalog, and the live scan runs instead.
    private func catalogVersions() -> [FileVersion]? {
        #if FILE_PROVIDER_EXTENSION
        return nil
        #else
        guard let syncID, let catalog = BackupCatalog.shared else { return nil }
        let resolved = PointInTimeResolver(catalog: catalog)
            .history(syncID: syncID, path: file.originalPath)
        guard !resolved.isEmpty else { return nil }
        return resolved.map { item in
            FileVersion(
                originalPath: file.originalPath,
                backupPath: item.contentFs ?? "",
                timestamp: item.modTime,
                size: item.size,
                source: file.source,
                catalogRelativePath: item.path,
                contentFs: item.contentFs
            )
        }
        #endif
    }

    private func discoverVersions() async {
        isDiscoveringVersions = true

        // Catalog first — it is authoritative and needs no network.
        if let catalogged = catalogVersions() {
            fvtLogger.info("[FileVersionTimeline] Catalog history: \(catalogged.count) versions")
            versions = catalogged
            isDiscoveringVersions = false
            return
        }

        // Clear existing index to avoid duplicates on rescan
        discoveryService.clearIndex()

        // Normalize the file path
        var normalizedPath = file.originalPath
        while normalizedPath.hasPrefix("/") {
            normalizedPath = String(normalizedPath.dropFirst())
        }

        // Extract top-level folder from the file path
        let pathComponents = normalizedPath.split(separator: "/")
        guard !pathComponents.isEmpty else {
            print("[FileVersionTimeline] Invalid file path: \(file.originalPath)")
            isDiscoveringVersions = false
            return
        }

        let topLevelFolder = String(pathComponents[0])
        let versioningFolderName = ".\(topLevelFolder)-versioning"
        let versioningBasePath = "\(topLevelFolder)/\(versioningFolderName)"

        // The file's relative path within the top folder
        let relativeFilePath = pathComponents.dropFirst().joined(separator: "/")
        let fileName = pathComponents.last.map(String.init) ?? ""

        print("[FileVersionTimeline] Looking for versions in: \(versioningBasePath)")
        print("[FileVersionTimeline] File: \(fileName), relative path: \(relativeFilePath)")

        var foundVersions: [FileVersion] = []

        // List date folders in versioning directory
        do {
            let dateFolders = try await listFilesAsync(remote: remoteName, path: versioningBasePath)

            for dateFolder in dateFolders {
                guard dateFolder.isDirectory else { continue }

                let dateFolderName = (dateFolder.name as NSString).lastPathComponent

                // Try to parse timestamp from folder name
                guard let timestamp = parseSnapshotTimestamp(from: dateFolderName) else {
                    continue
                }

                // Build the path to search for the file
                let searchPath: String
                if relativeFilePath.isEmpty {
                    searchPath = "\(versioningBasePath)/\(dateFolderName)"
                } else {
                    let parentPath = (relativeFilePath as NSString).deletingLastPathComponent
                    if parentPath.isEmpty {
                        searchPath = "\(versioningBasePath)/\(dateFolderName)"
                    } else {
                        searchPath = "\(versioningBasePath)/\(dateFolderName)/\(parentPath)"
                    }
                }

                // Check if file exists at this path
                do {
                    let filesInPath = try await listFilesAsync(remote: remoteName, path: searchPath)
                    for file in filesInPath {
                        let fileNameFromResult = (file.name as NSString).lastPathComponent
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
                            source: .remoteVersioning(remoteName: remoteName)
                        )
                        foundVersions.append(version)
                    }
                } catch {
                    // Folder doesn't exist or error listing - continue to next
                    print("[FileVersionTimeline] Could not list \(searchPath): \(error.localizedDescription)")
                }
            }

            // Sort by timestamp descending (newest first)
            foundVersions.sort { $0.timestamp > $1.timestamp }
            versions = foundVersions
            print("[FileVersionTimeline] Discovered \(versions.count) versions for \(file.originalPath)")

        } catch {
            print("[FileVersionTimeline] Error listing versioning folder \(versioningBasePath): \(error.localizedDescription)")
            // Versioning folder doesn't exist - no versions available
            versions = []
        }

        isDiscoveringVersions = false
    }

    // MARK: - FPUI Sync Loading Methods

    /// Synchronous data loading for FPUI context
    /// Discovers versions directly instead of relying on cached index
    private func loadDataSync() {
        fvtLogger.info("[FileVersionTimeline-SYNC] loadDataSync called, delegating to discoverVersionsSync")
        discoverVersionsSync()
    }

    /// Synchronous current file info loading
    private func loadCurrentFileInfoSync() {
        fvtLogger.info("[FileVersionTimeline-SYNC] loadCurrentFileInfoSync for: \(LogRedaction.name(self.file.originalPath), privacy: .public)")

        var fileInfo: [String: Any]?
        do {
            fileInfo = try DirectRcloneInterface.shared.getFileInfoSync(remote: remoteName, path: file.originalPath)
            fvtLogger.info("[FileVersionTimeline-SYNC] Got file info")
        } catch {
            fvtLogger.error("[FileVersionTimeline-SYNC] Failed to get file info: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            fileInfo = nil
        }

        DispatchQueue.main.async {
            self.currentFileInfo = fileInfo
            self.isLoadingCurrentInfo = false
        }
    }

    /// Synchronous version discovery for FPUI (re-scans instead of using cached index)
    private func discoverVersionsSync() {
        fvtLogger.info("[FileVersionTimeline-SYNC] discoverVersionsSync called for: \(LogRedaction.name(self.file.originalPath), privacy: .public)")

        DispatchQueue.main.async {
            self.isLoadingCurrentInfo = true
            self.isDiscoveringVersions = true
        }

        DispatchQueue.global(qos: .userInitiated).async {
            // Load current file info
            self.loadCurrentFileInfoSync()

            var normalizedPath = self.file.originalPath
            while normalizedPath.hasPrefix("/") {
                normalizedPath = String(normalizedPath.dropFirst())
            }

            // Extract folder structure for versioning path
            let pathComponents = normalizedPath.split(separator: "/")
            guard !pathComponents.isEmpty else {
                fvtLogger.error("[FileVersionTimeline-SYNC] Invalid file path")
                DispatchQueue.main.async {
                    self.isDiscoveringVersions = false
                }
                return
            }

            let topFolder = String(pathComponents[0])
            let versioningFolderName = ".\(topFolder)-versioning"
            let versioningBasePath = "\(topFolder)/\(versioningFolderName)"

            // The file's relative path within the top folder
            let relativeFilePath = pathComponents.dropFirst().joined(separator: "/")
            let fileName = pathComponents.last.map(String.init) ?? ""

            fvtLogger.info("[FileVersionTimeline-SYNC] Looking for versions in: \(LogRedaction.text(versioningBasePath), privacy: .public)")

            var foundVersions: [FileVersion] = []

            // List date folders in versioning directory
            if let dateFolders = self.listFilesSync(path: versioningBasePath) {
                for dateFolder in dateFolders {
                    guard dateFolder.isDirectory else { continue }

                    let dateFolderName = (dateFolder.name as NSString).lastPathComponent

                    // Try to parse timestamp from folder name
                    guard let timestamp = self.parseSnapshotTimestamp(from: dateFolderName) else {
                        continue
                    }

                    // Build the path to search for the file
                    let searchPath: String
                    if relativeFilePath.isEmpty {
                        searchPath = "\(versioningBasePath)/\(dateFolderName)"
                    } else {
                        let parentPath = (relativeFilePath as NSString).deletingLastPathComponent
                        if parentPath.isEmpty {
                            searchPath = "\(versioningBasePath)/\(dateFolderName)"
                        } else {
                            searchPath = "\(versioningBasePath)/\(dateFolderName)/\(parentPath)"
                        }
                    }

                    // Check if file exists at this path
                    if let filesInPath = self.listFilesSync(path: searchPath) {
                        for file in filesInPath {
                            let fileNameFromResult = (file.name as NSString).lastPathComponent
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
                        }
                    }
                }

                // Sort by timestamp descending (newest first)
                foundVersions.sort { $0.timestamp > $1.timestamp }
            }

            fvtLogger.info("[FileVersionTimeline-SYNC] Found \(foundVersions.count) versions")

            // Load remotes using the shared filtering logic from SharedData
            let loadedRemotes = SharedData.loadFilteredRemotesForDisplay()
            fvtLogger.info("[FileVersionTimeline-SYNC] Loaded \(loadedRemotes.count) filtered remotes")

            // Update UI on main thread
            DispatchQueue.main.async {
                self.versions = foundVersions
                self.remotes = loadedRemotes
                self.isDiscoveringVersions = false
                fvtLogger.info("[FileVersionTimeline-SYNC] UI updated with \(self.versions.count) versions and \(self.remotes.count) remotes")
            }
        }
    }

    /// Helper to list files synchronously
    private func listFilesSync(path: String) -> [DirectRemoteFile]? {
        let semaphore = DispatchSemaphore(value: 0)
        var result: [DirectRemoteFile]?

        DirectRcloneInterface.shared.listFiles(remote: remoteName, path: path) { listResult in
            switch listResult {
            case .success(let files):
                result = files
            case .failure:
                result = nil
            }
            semaphore.signal()
        }

        semaphore.wait()
        return result
    }

    /// Parse timestamp from snapshot folder name
    private func parseSnapshotTimestamp(from folderName: String) -> Date? {
        let dateFormats = [
            "yyyy-MM-dd'T'HH-mm-ss",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd_HH-mm-ss",
            "yyyyMMdd'T'HHmmss",
            "yyyyMMddHHmmss",
            "yyyy-MM-dd",
            "yyyyMMdd",
        ]

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")

        for format in dateFormats {
            formatter.dateFormat = format
            if let date = formatter.date(from: folderName) {
                return date
            }
        }

        return nil
    }
}

// MARK: - File Version Header

struct FileVersionHeader: View {
    let fileName: String
    let path: String
    let versionCount: Int

    var body: some View {
        HStack {
            Image(systemName: "doc.text")
                .font(.title2)
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(fileName)
                    .font(.headline)
                Text(path.isEmpty ? "/" : path)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            Text("\(versionCount) version\(versionCount == 1 ? "" : "s")")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(16)
        }
    }
}

// MARK: - Current Version Row

struct CurrentVersionRow: View {
    let fileInfo: [String: Any]

    var size: String {
        if let bytes = fileInfo["size"] as? Int64 {
            return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        }
        return "Unknown"
    }

    var modTime: String {
        if let dateStr = fileInfo["modTime"] as? String {
            let formatter = ISO8601DateFormatter()
            if let date = formatter.date(from: dateStr) {
                let displayFormatter = DateFormatter()
                displayFormatter.dateStyle = .medium
                displayFormatter.timeStyle = .short
                return displayFormatter.string(from: date)
            }
        }
        return "Unknown"
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("Current")
                .font(.caption)
                .fontWeight(.medium)

            Text("LIVE")
                .font(.caption2)
                .fontWeight(.bold)
                .foregroundColor(.white)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color.green)
                .cornerRadius(3)

            Text("•")
                .foregroundColor(.secondary)
                .font(.caption2)

            Text(size)
                .font(.caption)
                .foregroundColor(.secondary)

            Text("•")
                .foregroundColor(.secondary)
                .font(.caption2)

            Text(modTime)
                .font(.caption)
                .foregroundColor(.secondary)

            Spacer()
        }
    }
}

// MARK: - Version Row

struct VersionRow: View {
    let version: FileVersion
    let isNewest: Bool
    let isLast: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            // Restore icon on left
            Image(systemName: "arrow.counterclockwise")
                .foregroundColor(.accentColor)

            // Version info
            VStack(alignment: .leading, spacing: 2) {
                Text(version.formattedTimestamp)
                    .font(.subheadline)

                Text(version.formattedSize)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()
        }
        .padding(.vertical, 8)
    }
}

// MARK: - File Versions Context Menu

struct FileVersionsContextMenu: View {
    let path: String
    let remoteName: String
    @Binding var showingVersionsSheet: Bool

    var hasVersions: Bool {
        VersionDiscoveryService.shared.hasVersions(for: path)
    }

    var body: some View {
        if hasVersions {
            Button {
                showingVersionsSheet = true
            } label: {
                Label("Time Portal", systemImage: "clock.arrow.circlepath")
            }
        }
    }
}

// MARK: - Version Indicator Badge

struct VersionIndicatorBadge: View {
    let path: String

    var hasVersions: Bool {
        VersionDiscoveryService.shared.hasVersions(for: path)
    }

    var versionCount: Int {
        VersionDiscoveryService.shared.getVersions(for: path).count
    }

    var body: some View {
        if hasVersions {
            Image(systemName: "clock.arrow.circlepath")
                .font(.caption2)
                .foregroundColor(.secondary)
                .help("\(versionCount) version\(versionCount == 1 ? "" : "s") available")
        }
    }
}

// MARK: - Preview

#if DEBUG
struct FileVersionTimelineView_Previews: PreviewProvider {
    static var previews: some View {
        let sampleVersion = FileVersion(
            originalPath: "Documents/report.pdf",
            backupPath: ".backups/2024-01-15/Documents/report.pdf",
            timestamp: Date().addingTimeInterval(-86400),
            size: 1024 * 512,
            source: .remoteVersioning(remoteName: "B2")
        )

        FileVersionTimelineView(
            file: sampleVersion,
            remoteName: "B2"
        )
    }
}
#endif
