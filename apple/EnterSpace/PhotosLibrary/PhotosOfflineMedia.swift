//
//  PhotosOfflineMedia.swift
//  Enter Space
//
//  Photos Library glue over the shared offline-downloads core
//  (EnterSpaceShared/OfflineMediaStore.swift + OfflineDownloadManager.swift):
//
//    • `PhotosOfflineMedia` — the app-wide "photos"-namespace store+manager
//      singleton, request mapping from `MediaIndexItem`, and the
//      download/remove entry points every surface routes through.
//    • `PhotosOfflineImageLoader` — decode a display image straight from the
//      encrypted local ORIGINAL (downsampled via ImageIO; first video frame
//      via AVAssetImageGenerator) so grids and the viewer render downloaded
//      items with zero network.
//    • Reusable UI: the circular progress ring, the grid-cell status icon,
//      the viewer toolbar button, and the aggregate-progress pill + refusal
//      alert modifier.
//
//  iOS/macOS only — excluded from EnterSpaceTV (new PhotosLibrary files are
//  not in the tvOS membership list; the `#if !os(tvOS)` guard is belt and
//  suspenders per folder convention).
//

#if !os(tvOS)

import SwiftUI
import CryptoKit
import ImageIO
import AVFoundation

// MARK: - Shared store + manager (photos namespace)

/// The Photos Library's offline-media environment. One encrypted store under
/// Application Support/offline-media/photos/, one download manager over it.
/// (Theater will construct its own pair with namespace "theater".)
enum PhotosOfflineMedia {

    static let namespace = "photos"

    /// The app-wide manager. Keys resolve lazily via
    /// `MediaIndexStore.offlineMediaKey()` (HKDF over the stable media-index
    /// KEK, info "enter-space-offline-media-v1") — nil while the device is
    /// locked, in which case operations throw and are retried later.
    static let manager = OfflineDownloadManager(
        store: OfflineMediaStore(
            namespace: namespace,
            keyProvider: { await MediaIndexStore.offlineMediaKey() }
        )
    )

    nonisolated static func request(for item: MediaIndexItem) -> OfflineDownloadRequest {
        OfflineDownloadRequest(
            id: item.id,
            remote: item.remote,
            path: item.path,
            kind: item.kind.rawValue,
            expectedBytes: item.size,
            captureTS: item.captureDate?.timeIntervalSince1970,
            duration: item.duration
        )
    }

    /// Queue downloads for `items` through the storage guard. On refusal the
    /// human-readable message (needed vs available) lands in
    /// `manager.noticeMessage`, which `offlineDownloadsStatus()` surfaces as
    /// an alert; it is also returned for callers that present locally.
    @MainActor @discardableResult
    static func download(_ items: [MediaIndexItem]) -> String? {
        guard !items.isEmpty else { return nil }
        do {
            try manager.enqueue(items.map(request(for:)))
            return nil
        } catch {
            let message = error.localizedDescription
            manager.noticeMessage = message
            return message
        }
    }

    @MainActor
    static func removeDownload(_ item: MediaIndexItem) {
        Task { await manager.remove(id: item.id) }
    }

    /// Decrypted plain-file URL when (and only when) the item is stored
    /// offline — the no-network source for players/share/export.
    nonisolated static func fileURLIfStored(_ item: MediaIndexItem) async -> URL? {
        guard await manager.store.isStored(item.id) else { return nil }
        return try? await manager.store.fileURL(for: item.id)
    }
}

// MARK: - Offline image decoding

/// Renders display images from the encrypted local originals. Images are
/// downsampled with ImageIO (streaming, low memory); videos decrypt to the
/// scratch file once and yield their first frame. Results are memory-cached.
enum PhotosOfflineImageLoader {

    private nonisolated(unsafe) static let cache: NSCache<NSString, PLPlatformImage> = {
        let cache = NSCache<NSString, PLPlatformImage>()
        cache.countLimit = 512
        return cache
    }()

    private static let videoExtensions: Set<String> =
        ["insv", "mp4", "mov", "m4v", "mkv", "webm", "ts", "m2ts", "mts", "avi"]

    private nonisolated static func isVideoContent(_ item: MediaIndexItem) -> Bool {
        if item.kind == .video { return true }
        let ext = (item.path as NSString).pathExtension.lowercased()
        return item.kind == .pano360 && videoExtensions.contains(ext)
    }

    /// Decoded image for a stored-offline item, or nil when the item isn't
    /// stored (or can't be decoded). Never touches the network.
    static func image(for item: MediaIndexItem, targetPixels: CGFloat) async -> PLPlatformImage? {
        let bucket = max(Int(targetPixels), 64)
        let key = "\(item.id)|\(bucket)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let url = await PhotosOfflineMedia.fileURLIfStored(item) else { return nil }

        let decoded: PLPlatformImage?
        if isVideoContent(item) {
            decoded = await videoFrame(url: url, targetPixels: CGFloat(bucket))
        } else {
            decoded = await Task.detached(priority: .userInitiated) {
                downsampled(url: url, maxPixels: CGFloat(bucket))
            }.value
        }
        if let decoded { cache.setObject(decoded, forKey: key) }
        return decoded
    }

    private nonisolated static func downsampled(url: URL, maxPixels: CGFloat) -> PLPlatformImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        #if canImport(UIKit)
        return UIImage(cgImage: cgImage)
        #else
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #endif
    }

    private nonisolated static func videoFrame(url: URL, targetPixels: CGFloat) async -> PLPlatformImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: targetPixels, height: targetPixels)
        let time = CMTime(seconds: 0.5, preferredTimescale: 600)
        guard let cgImage = try? await generator.image(at: time).image else { return nil }
        #if canImport(UIKit)
        return UIImage(cgImage: cgImage)
        #else
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #endif
    }
}

// MARK: - Circular progress ring

/// The small download-progress ring (Apple Photos style): a faint full track
/// with a solid fraction arc. Colors come from the current foreground style.
struct OfflineProgressRing: View {
    let fraction: Double
    var size: CGFloat = 14
    var lineWidth: CGFloat = 2

    var body: some View {
        ZStack {
            Circle()
                .stroke(.primary.opacity(0.25), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(CGFloat(fraction), 0.02))
                .stroke(.primary, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .animation(.linear(duration: 0.25), value: fraction)
        .accessibilityLabel("Downloading, \(Int(fraction * 100)) percent")
    }
}

// MARK: - Grid-cell status icon

/// Bottom-right cell affordance: a progress ring while the item downloads, a
/// pause glyph while it is stopped, a warning while it has failed, and a
/// subtle arrow-down badge once it's stored offline. Sits inside the cell's
/// white-on-shadow badge row so it never collides with the heart.
///
/// It reads `status`, not `itemFractions`, precisely so a STOPPED item does
/// not sit there wearing a frozen progress ring that says it is still going.
struct OfflineCellStatusIcon: View {
    @ObservedObject var manager: OfflineDownloadManager
    let itemID: String

    var body: some View {
        if let status = manager.status(itemID) {
            switch status.phase {
            case .queued, .downloading:
                OfflineProgressRing(fraction: status.fraction ?? 0, size: 12, lineWidth: 1.8)
                    .foregroundStyle(.white)
            case .paused:
                Image(systemName: "pause.circle.fill")
                    .font(.caption2)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
            }
        } else if manager.storedIDs.contains(itemID) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.caption2)
        }
    }
}

// MARK: - Viewer toolbar button

/// The viewer's download control. Tapping is always the non-destructive
/// move — start, pause/stop, resume/retry — and the right-click / long-press
/// menu carries the rest, including the two destructive actions.
struct OfflineViewerButton: View {
    @ObservedObject var manager: OfflineDownloadManager
    let item: MediaIndexItem

    var body: some View {
        content
            .contextMenu {
                OfflineDownloadMenuItems(
                    manager: manager,
                    ids: [item.id],
                    isStored: manager.storedIDs.contains(item.id),
                    onDownload: { PhotosOfflineMedia.download([item]) },
                    onRemove: { PhotosOfflineMedia.removeDownload(item) })
            }
    }

    @ViewBuilder
    private var content: some View {
        if let status = manager.status(item.id) {
            switch status.phase {
            case .queued, .downloading:
                Button {
                    manager.pause(id: item.id)
                } label: {
                    OfflineProgressRing(fraction: status.fraction ?? 0, size: 17, lineWidth: 2)
                }
                .help(status.resumable
                      ? Text("Downloading… Tap to pause.")
                      : Text("Downloading… Tap to stop."))
            case .paused:
                Button {
                    manager.resume(id: item.id)
                } label: {
                    Label(OfflineDownloadCopy.startVerb(resumable: status.resumable),
                          systemImage: "pause.circle")
                }
                .help(OfflineDownloadCopy.pausedHelp(status))
            case .failed:
                Button {
                    manager.resume(id: item.id)
                } label: {
                    Label("Retry", systemImage: "exclamationmark.arrow.circlepath")
                }
                .help(Text(status.failureReason ?? String(localized: "Download failed. Try again.")))
            }
        } else if manager.storedIDs.contains(item.id) {
            Menu {
                Button(role: .destructive) {
                    PhotosOfflineMedia.removeDownload(item)
                } label: {
                    Label("Remove Download", systemImage: "trash")
                }
            } label: {
                Label("Downloaded", systemImage: "arrow.down.circle.fill")
            }
            .menuIndicator(.hidden)
            .help("Downloaded for offline use — open for options")
        } else {
            Button {
                PhotosOfflineMedia.download([item])
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
            }
            .help("Keep an encrypted offline copy on this device")
        }
    }
}

// MARK: - Aggregate pill + refusal alert

/// Attaches (1) the unobtrusive aggregate progress pill — ring + "n of m" +
/// cancel — shown bottom-trailing while the queue is active, and (2) the
/// alert that surfaces storage-guard refusals and mid-queue halts.
struct OfflineDownloadsStatusModifier: ViewModifier {
    @ObservedObject var manager: OfflineDownloadManager
    /// Lift the pill clear of bottom chrome (zoom toolbar / bottom bar).
    var bottomPadding: CGFloat = 72

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottomTrailing) { pill }
            .alert(
                "Offline Downloads",
                isPresented: Binding(
                    get: { manager.noticeMessage != nil },
                    set: { if !$0 { manager.noticeMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) { manager.noticeMessage = nil }
            } message: {
                Text(manager.noticeMessage ?? "")
            }
            .task { await manager.ensureLoaded() }
    }

    @ViewBuilder
    private var pill: some View {
        if manager.isActive {
            HStack(spacing: 8) {
                OfflineProgressRing(fraction: manager.overallFraction, size: 16, lineWidth: 2.5)
                Text("\(manager.batchCompleted) of \(manager.batchTotal)")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                Button {
                    manager.cancelAll()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Cancel all downloads")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .padding(.trailing, 14)
            .padding(.bottom, bottomPadding)
            .transition(.move(edge: .trailing).combined(with: .opacity))
            .animation(.spring(duration: 0.3), value: manager.isActive)
        }
    }
}

extension View {
    /// Photos-surface hook for the offline-downloads pill + refusal alert.
    func offlineDownloadsStatus(bottomPadding: CGFloat = 72) -> some View {
        modifier(OfflineDownloadsStatusModifier(
            manager: PhotosOfflineMedia.manager,
            bottomPadding: bottomPadding
        ))
    }
}

#endif
