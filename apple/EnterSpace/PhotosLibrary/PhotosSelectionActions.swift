//
//  PhotosSelectionActions.swift
//  Enter Space
//
//  The Delete + Share actions for a Photos Library selection, plus the
//  floating selection toolbar UI. Kept out of the selection *model* so the
//  model stays pure state.
//
//  DELETE  — removes the file(s) from the remote via
//            `DirectRcloneInterface.shared.delete(remote:path:isDirectory:)`
//            after an explicit confirmation alert (NEVER silent), then asks
//            the coordinator to reconcile the index (rescan-prune, since the
//            read-only store has no per-id delete).
//  SHARE   — downloads the file(s) to a temp dir via
//            `DirectRcloneInterface.shared.downloadFile(remote:remotePath:localPath:)`
//            then presents the platform share UI (NSSharingServicePicker on
//            macOS, a ShareLink/activity sheet on iOS).
//
//  iOS/macOS only (excluded from EnterSpaceTV).
//

#if !os(tvOS)

import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Action runner

@MainActor
final class PhotosSelectionActions: ObservableObject {

    /// Files currently being prepared for share (download in flight).
    @Published var isPreparingShare = false
    /// URLs ready to hand to the platform share UI (iOS ShareLink binding).
    @Published var shareURLs: [URL] = []
    /// Presents the iOS share sheet.
    @Published var showingShareSheet = false
    /// Non-nil surfaces an error alert to the user.
    @Published var errorMessage: String?

    private let rclone = DirectRcloneInterface.shared

    // MARK: Delete

    /// Delete the given items from their remotes, then reconcile the index.
    /// Returns the ids that were successfully removed so the caller can prune
    /// its selection. Errors are collected and surfaced but don't abort the
    /// batch (best-effort, like Finder).
    func delete(
        _ items: [MediaIndexItem],
        reconcile: @escaping ([MediaIndexItem]) -> Void
    ) async -> [MediaIndexItem.ID] {
        var deleted: [MediaIndexItem] = []
        var firstError: String?
        for item in items {
            do {
                try await rclone.delete(
                    remote: item.remote,
                    path: item.path,
                    isDirectory: false
                )
                deleted.append(item)
                // Take the paired `<stem>.json` with it. `try?` because most
                // media has no sidecar — a miss is normal and must not pollute
                // `firstError`, and a failure here is cosmetic (an orphan
                // sidecar matches no media, so the scanner skips it).
                //
                // This is not just tidiness: an orphaned sidecar keeps its
                // cursor stamp forever, so re-uploading a file with the same
                // name later would re-fire the DEAD item's metadata onto the
                // new one.
                try? await rclone.delete(
                    remote: item.remote,
                    path: AppleSidecarWriter.sidecarPath(forMediaPath: item.path),
                    isDirectory: false
                )
            } catch {
                if firstError == nil {
                    firstError = error.localizedDescription
                }
            }
        }
        if !deleted.isEmpty {
            reconcile(deleted)
        }
        if let firstError {
            errorMessage = deleted.isEmpty
                ? "Couldn't delete the selected item\(items.count == 1 ? "" : "s"): \(firstError)"
                : "Deleted \(deleted.count) of \(items.count). First failure: \(firstError)"
        }
        return deleted.map(\.id)
    }

    // MARK: Album editing

    /// Progress for a running album edit (done, total), for a determinate bar.
    @Published var albumEditProgress: (done: Int, total: Int)?

    enum AlbumEdit {
        case add(title: String)
        case remove(title: String)
    }

    /// Apply an album change to `items`, writing each item's `<stem>.json`
    /// sidecar on the remote and then mirroring the result into the index.
    ///
    /// REMOTE FIRST, STORE SECOND — deliberately. The sidecar is the durable
    /// record and the thing a rescan reads back; if the upload fails, the store
    /// must not claim an edit the remote refused, or the next scan would
    /// silently revert it and look like data loss.
    ///
    /// Best-effort per item, mirroring `delete`: one unreachable file doesn't
    /// abandon the rest of the batch. There is no cross-file atomicity to be
    /// had here — these are N independent remote objects — but each individual
    /// sidecar write is atomic, since rclone's copyTo replaces whole objects.
    @discardableResult
    func editAlbum(
        _ edit: AlbumEdit,
        items: [MediaIndexItem],
        store: MediaIndexStore
    ) async -> Int {
        guard !items.isEmpty else { return 0 }
        albumEditProgress = (0, items.count)
        defer { albumEditProgress = nil }

        var succeeded = 0
        var firstError: String?
        for (index, item) in items.enumerated() {
            defer { albumEditProgress = (index + 1, items.count) }
            do {
                let titles = try await writeSidecar(edit, for: item)
                try await store.setSidecarAlbums(itemID: item.id, titles: titles)
                succeeded += 1
            } catch {
                if firstError == nil { firstError = error.localizedDescription }
            }
        }

        if let firstError {
            errorMessage = succeeded == 0
                ? "Couldn't update the selected item\(items.count == 1 ? "" : "s"): \(firstError)"
                : "Updated \(succeeded) of \(items.count). First failure: \(firstError)"
        }
        return succeeded
    }

    /// Read-modify-write one sidecar; returns the album titles now recorded.
    ///
    /// A missing sidecar is the COMMON case (media that never came from a
    /// Photos Backup export has none), so a failed download means "author a new
    /// one", not "fail".
    private func writeSidecar(_ edit: AlbumEdit, for item: MediaIndexItem) async throws -> [String] {
        let sidecarPath = AppleSidecarWriter.sidecarPath(forMediaPath: item.path)
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("sidecar-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }

        var existing: Data?
        do {
            try await rclone.downloadFile(
                remote: item.remote, remotePath: sidecarPath, localPath: tmp.path
            )
            existing = try? Data(contentsOf: tmp)
        } catch {
            existing = nil  // No sidecar yet — author one.
        }

        var titles = Set(existing.flatMap { AppleSidecarWriter.albums(in: $0) } ?? [])
        switch edit {
        case .add(let title): titles.insert(title)
        case .remove(let title): titles.remove(title)
        }
        let sorted = titles.sorted()

        let patched = try AppleSidecarWriter.patched(
            existing: existing,
            albums: sorted,
            synthesis: AppleSidecarWriter.Synthesis(
                originalFilename: item.name,
                mediaType: item.kind == .video ? "video" : "photo",
                creationDate: item.captureDate,
                pixelWidth: item.width,
                pixelHeight: item.height,
                duration: item.duration,
                isFavorite: item.favorite
            )
        )
        try patched.write(to: tmp)
        try await rclone.uploadFile(
            localPath: tmp.path, remote: item.remote, remotePath: sidecarPath
        )
        return sorted
    }

    // MARK: Share

    /// Download the selection to a temp dir and present the platform share UI.
    func share(_ items: [MediaIndexItem], anchorRect: CGRect? = nil) async {
        guard !items.isEmpty else { return }
        isPreparingShare = true
        defer { isPreparingShare = false }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photos-share-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        var urls: [URL] = []
        var firstError: String?
        let offlineStore = PhotosOfflineMedia.manager.store
        for item in items {
            let dest = dir.appendingPathComponent(item.name)
            // OFFLINE-FIRST: an item stored in the OfflineMediaStore exports
            // its decrypted bytes locally — no network round-trip to share
            // something that's already on the device.
            if await offlineStore.isStored(item.id) {
                do {
                    try await offlineStore.export(item.id, to: dest)
                    if FileManager.default.fileExists(atPath: dest.path) {
                        urls.append(dest)
                        continue
                    }
                } catch {
                    // Fall through to the network download below.
                }
            }
            do {
                try await rclone.downloadFile(
                    remote: item.remote,
                    remotePath: item.path,
                    localPath: dest.path
                )
                if FileManager.default.fileExists(atPath: dest.path) {
                    urls.append(dest)
                }
            } catch {
                if firstError == nil { firstError = error.localizedDescription }
            }
        }

        guard !urls.isEmpty else {
            errorMessage = String(localized: "Couldn't prepare the selection for sharing.")
                + (firstError.map { " (\($0))" } ?? "")
            return
        }

        #if os(macOS)
        presentMacShare(urls: urls, anchorRect: anchorRect)
        #else
        shareURLs = urls
        showingShareSheet = true
        #endif
    }

    #if os(macOS)
    private func presentMacShare(urls: [URL], anchorRect: CGRect?) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow,
              let contentView = window.contentView else { return }
        let picker = NSSharingServicePicker(items: urls)
        let rect = anchorRect ?? CGRect(
            x: contentView.bounds.midX, y: contentView.bounds.midY,
            width: 1, height: 1
        )
        picker.show(relativeTo: rect, of: contentView, preferredEdge: .minY)
    }
    #endif
}

// MARK: - iOS activity sheet wrapper

#if os(iOS)
struct PhotosShareSheet: UIViewControllerRepresentable {
    let items: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
#endif

#endif
