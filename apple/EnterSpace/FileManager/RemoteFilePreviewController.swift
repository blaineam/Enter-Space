//
//  RemoteFilePreviewController.swift
//  Enter Space
//
//  Created by Claude on 8/24/25.
//

import SwiftUI
import QuickLook
import Foundation
import OSLog
#if canImport(UIKit)
import UIKit
#endif

/// Quick Look preview fetches.
///
/// `os.Logger`, not `print` — Enter Space defines its own `Logger` (the
/// main-thread hang watchdog) so the unqualified name binds to that, and more
/// importantly a GUI app launched by LaunchServices has stdout discarded. Every
/// `print` in this file is invisible in normal use, which is why a preview that
/// fails to download looks identical to one that fails to render.
///
/// Read with:
///   /usr/bin/log stream --predicate 'subsystem == "com.blainemiller.ReSpace.sync"'
let previewLog = os.Logger(subsystem: "com.blainemiller.ReSpace.sync", category: "preview")

@MainActor
class RemoteFilePreviewController: NSObject, ObservableObject {
    private var files: [RemoteFile] = []
    private var remote: String = ""
    /// Cache of downloaded file URLs by index. Stays small in practice
    /// because `cleanupPreviewFile` removes entries as previews close,
    /// but on iOS we also drop the whole cache on memory pressure so a
    /// long preview session over many files can't quietly accumulate.
    private var downloadedURLs: [Int: URL] = [:]
    private var downloadTasks: [Int: Task<URL?, Error>] = [:] // Track download tasks
    private var activePreviewURLs: Set<URL> = [] // Track URLs currently being previewed
    #if canImport(UIKit)
    private var memoryWarningObserver: NSObjectProtocol?
    #endif

    override init() {
        super.init()
        #if canImport(UIKit)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // The cache only holds (Int → URL) pairs (not the file bytes
            // themselves — those are on disk and managed separately), but
            // on memory pressure there's no harm dropping it. Items
            // currently being previewed stay tracked via activePreviewURLs;
            // if the user scrolls back to a previously-downloaded file
            // we'll re-resolve from the temp file path lookup.
            Task { @MainActor [weak self] in
                self?.downloadedURLs.removeAll(keepingCapacity: false)
            }
        }
        #endif
    }

    // MARK: - Published Progress State
    @Published var isDownloading: Bool = false
    @Published var downloadProgress: Double = 0.0
    @Published var downloadingFileName: String = ""

    private var currentProgress: Progress?
    private var progressObservation: NSKeyValueObservation?
    private var isCancelled: Bool = false
    
    func setup(files: [RemoteFile], remote: String) {
        self.files = files
        self.remote = remote
        self.downloadedURLs.removeAll()
        self.downloadTasks.removeAll()
        self.isCancelled = false
        // Don't clear activePreviewURLs here - they should only be cleared when previews close
    }

    // MARK: - Cancellation

    func cancelDownload() {
        print("🚫 Cancelling QuickLook preview download...")
        isCancelled = true
        currentProgress?.cancel()

        // Cancel any active download tasks
        for (_, task) in downloadTasks {
            task.cancel()
        }
        downloadTasks.removeAll()

        // Reset UI state
        DispatchQueue.main.async {
            self.isDownloading = false
            self.downloadProgress = 0.0
            self.downloadingFileName = ""
        }

        // Clean up observation
        progressObservation?.invalidate()
        progressObservation = nil
        currentProgress = nil
    }
    
    func downloadFile(at index: Int) async throws -> URL? {
        guard index < files.count else { return nil }

        // Check if already downloaded
        if let existingURL = downloadedURLs[index] {
            return existingURL
        }

        // Check if download is in progress
        if let existingTask = downloadTasks[index] {
            return try await existingTask.value
        }

        let file = files[index]

        // Set up UI state for progress tracking
        await MainActor.run {
            self.isDownloading = true
            self.downloadProgress = 0.0
            self.downloadingFileName = file.name
            self.isCancelled = false
        }

        // Create download task
        let task = Task<URL?, Error> { () -> URL? in
            // Check for cancellation
            if self.isCancelled {
                return nil
            }

            guard let tempDir = getQuickLookTempDirectory() else {
                throw NSError(domain: "RemoteFilePreviewController", code: -1, userInfo: [NSLocalizedDescriptionKey: "Cannot access QuickLook temp directory"])
            }

            // Clean up old files before creating new ones
            cleanupOldQuickLookFiles()

            let tempURL = tempDir.appendingPathComponent(file.name)

            // Check if file already exists with correct size
            if FileManager.default.fileExists(atPath: tempURL.path) {
                if let attributes = try? FileManager.default.attributesOfItem(atPath: tempURL.path),
                   let fileSize = attributes[.size] as? Int64,
                   fileSize == file.size {
                    await MainActor.run {
                        self.downloadedURLs[index] = tempURL
                        self.isDownloading = false
                        self.downloadProgress = 0.0
                        self.downloadingFileName = ""
                    }
                    return tempURL
                }
            }

            print("📥 Downloading \(file.name) for QuickLook preview...")

            // Download the file
            return await withCheckedContinuation { continuation in
                let progress = Progress(totalUnitCount: 100)

                // Store progress for cancellation and observation
                Task { @MainActor [self] in
                    self.currentProgress = progress

                    // Observe progress changes
                    self.progressObservation = progress.observe(\.fractionCompleted, options: [.new]) { [weak self] _, change in
                        guard let self = self, let fraction = change.newValue else { return }
                        DispatchQueue.main.async {
                            self.downloadProgress = fraction
                        }
                    }
                }

                // For remote paths, use URL(string:) with percent encoding
                // URL(fileURLWithPath:) resolves against current directory which breaks remote paths
                let encodedPath = file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path
                guard let pathURL = URL(string: encodedPath) else {
                    print("❌ Invalid file path for preview: \(file.path)")
                    Task { @MainActor in
                        self.isDownloading = false
                        self.downloadProgress = 0.0
                        self.downloadingFileName = ""
                    }
                    continuation.resume(returning: nil)
                    return
                }

                RemoteFiles.download(
                    remote: self.remote,
                    path: pathURL,
                    destination: tempURL,
                    progress: progress
                ) { error in
                    // Clean up progress observation
                    Task { @MainActor in
                        self.progressObservation?.invalidate()
                        self.progressObservation = nil
                        self.currentProgress = nil
                        self.isDownloading = false
                        self.downloadProgress = 0.0
                        self.downloadingFileName = ""
                    }

                    if self.isCancelled {
                        print("🚫 Download cancelled for \(file.name)")
                        previewLog.notice("🚫 preview cancelled: \(LogRedaction.name(file.name), privacy: .public)")
                        // Clean up partial file
                        try? FileManager.default.removeItem(at: tempURL)
                        continuation.resume(returning: nil)
                    } else if let error = error {
                        print("❌ Failed to download \(file.name): \(error)")
                        previewLog.error("""
                            ❌ preview download FAILED remote=\(LogRedaction.text(self.remote), privacy: .public) \
                            path=\(LogRedaction.name(file.path), privacy: .public) size=\(LogRedaction.text(file.size), privacy: .public) \
                            → temp=\(LogRedaction.name(tempURL.path), privacy: .public) \
                            error=\(LogRedaction.text(String(describing: error)), privacy: .public)
                            """)
                        continuation.resume(returning: nil)
                    } else {
                        let landed = (try? FileManager.default.attributesOfItem(atPath: tempURL.path)[.size] as? Int64) ?? nil
                        previewLog.notice("""
                            ✅ preview downloaded \(LogRedaction.name(file.name), privacy: .public): \
                            expected=\(LogRedaction.text(file.size), privacy: .public) bytes, \
                            onDisk=\(LogRedaction.text(landed.map(String.init) ?? "missing"), privacy: .public)
                            """)
                        print("✅ Downloaded \(file.name) for QuickLook preview")
                        Task { @MainActor in
                            self.downloadedURLs[index] = tempURL
                            self.startPreview(for: tempURL)
                        }
                        continuation.resume(returning: tempURL)
                    }
                }
            }
        }

        downloadTasks[index] = task

        do {
            let result = try await task.value
            _ = await MainActor.run {
                self.downloadTasks.removeValue(forKey: index)
            }
            return result
        } catch {
            _ = await MainActor.run {
                self.downloadTasks.removeValue(forKey: index)
                self.isDownloading = false
                self.downloadProgress = 0.0
                self.downloadingFileName = ""
            }
            throw error
        }
    }
    
    func getCachedURL(for index: Int) -> URL? {
        return downloadedURLs[index]
    }
    
    // MARK: - Preview Lifecycle Management
    
    func startPreview(for url: URL) {
        activePreviewURLs.insert(url)
        print("🔍 Started QuickLook preview for: \(url.lastPathComponent)")
    }
    
    func endPreview(for url: URL) {
        activePreviewURLs.remove(url)
        print("🔍 Ended QuickLook preview for: \(url.lastPathComponent)")
        
        // Clean up the file since preview is closed
        Task {
            await cleanupPreviewFile(url)
        }
    }
    
    func cleanupAllPreviews() {
        print("🧹 Cleaning up all QuickLook preview files...")
        let urlsToCleanup = Array(activePreviewURLs)
        activePreviewURLs.removeAll()
        
        Task {
            for url in urlsToCleanup {
                await cleanupPreviewFile(url)
            }
        }
    }
    
    private func cleanupPreviewFile(_ url: URL) async {
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
                print("🗑️ Cleaned up QuickLook preview file: \(url.lastPathComponent)")
            }
            
            // Also remove from our cache
            await MainActor.run {
                if let index = downloadedURLs.first(where: { $0.value == url })?.key {
                    downloadedURLs.removeValue(forKey: index)
                }
            }
        } catch {
            print("❌ Failed to cleanup preview file \(url.lastPathComponent): \(error)")
        }
    }
    
    // Cleanup when the controller is deallocated
    deinit {
        #if canImport(UIKit)
        if let token = memoryWarningObserver {
            NotificationCenter.default.removeObserver(token)
        }
        #endif
        print("🧹 RemoteFilePreviewController deinit - cleaning up remaining preview files")
        let urlsToCleanup = Array(activePreviewURLs)

        Task {
            for url in urlsToCleanup {
                do {
                    if FileManager.default.fileExists(atPath: url.path) {
                        try FileManager.default.removeItem(at: url)
                        print("🗑️ Cleaned up preview file on deinit: \(url.lastPathComponent)")
                    }
                } catch {
                    print("❌ Failed to cleanup preview file on deinit: \(error)")
                }
            }
        }
    }
}
