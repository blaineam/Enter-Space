//
//  MediaGalleryIntegration.swift
//  Enter Space
//
//  Created by Claude on 12/29/24.
//

import Foundation
import SwiftUI
import MediaStream
import AVFoundation
import ImageIO

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - MediaStream Configuration

/// Thread-safe cache for rclone auth credentials.
/// Avoids hitting Keychain (SecItemCopyMatching XPC) on every SwiftUI body evaluation,
/// which can deadlock the main thread when securityd is busy with iCloud Keychain sync.
private final class CachedAuth: @unchecked Sendable {
    var header: [String: String]?
    var password: String = ""

    @MainActor func refresh() {
        let pw = Rclone.getInstance().sharedPassword
        password = pw
        guard !pw.isEmpty,
              let loginData = "\(defaultUser):\(pw)".data(using: .utf8) else {
            header = nil
            return
        }
        header = ["Authorization": "Basic \(loginData.base64EncodedString())"]
    }

    /// Non-isolated lazy refresh for use in @Sendable closures.
    /// Reads the password directly from Keychain if the cached value is missing.
    func refreshIfNeeded() {
        guard header == nil || password.isEmpty else { return }
        let pw = KeychainManager.shared.getString(forKey: KeychainManager.sharedPasswordKey) ?? ""
        guard !pw.isEmpty else { return }
        password = pw
        guard let loginData = "\(defaultUser):\(pw)".data(using: .utf8) else { return }
        header = ["Authorization": "Basic \(loginData.base64EncodedString())"]
    }
}

/// Sets up MediaStream to use rclone RC server authentication headers
/// Call this early in app startup (e.g., in EnterSpaceApp.init)
@MainActor
public func configureMediaStreamHeaders() {
    let cachedAuth = CachedAuth()
    cachedAuth.refresh()

    // Refresh when password is rolled
    NotificationCenter.default.addObserver(forName: Notification.Name("EnterSpacePasswordRolled"), object: nil, queue: .main) { _ in
        Task { @MainActor in cachedAuth.refresh() }
    }

    // Header provider for AVFoundation/thumbnails — pure in-memory lookup, no I/O
    // Lazily refreshes from Keychain if the header is nil (password wasn't available at init time)
    MediaStreamConfiguration.headerProvider = { url in
        guard url.host == "127.0.0.1" || url.host == "localhost" else {
            return nil
        }
        cachedAuth.refreshIfNeeded()
        return cachedAuth.header
    }

    // In-process ranged reads for `espace-direct://` URLs (remote audio streaming).
    // No localhost server is involved, so playback keeps going when the app is
    // backgrounded — the RC HTTPS listener does not survive suspension.
    MediaStreamConfiguration.directRangeReader = { remote, path, offset, length in
        try await DirectRcloneInterface.shared.readRange(remote: remote, path: path, offset: offset, length: length)
    }
    MediaStreamConfiguration.directAudioStreaming = true
    MediaStreamConfiguration.directSizeProvider = { remote, path in
        try await DirectRcloneInterface.shared.fileSize(remote: remote, path: path)
    }

    // Server-trust evaluator for any MediaStream WKWebView / URLSession that
    // hits our self-signed loopback RC. Without this, WKWebView refuses to
    // load <video src=https://127.0.0.1...>.
    MediaStreamConfiguration.serverTrustEvaluator = { trust, host in
        return CertificateTrustHelper.shouldTrustCertificate(serverTrust: trust, forHost: host)
    }

    // Credential provider for WKWebView Basic Auth challenges — pure in-memory lookup
    MediaStreamConfiguration.credentialProvider = { url in
        guard url.host == "127.0.0.1" || url.host == "localhost" else {
            return nil
        }
        cachedAuth.refreshIfNeeded()
        guard !cachedAuth.password.isEmpty else {
            return nil
        }
        return (username: defaultUser, password: cachedAuth.password)
    }

    // Playback position provider — loads saved position from iCloud KV Store
    MediaStreamConfiguration.positionProvider = { item in
        if let remoteItem = item as? RemoteFileMediaItem {
            return PlaybackPositionStore.load(remote: remoteItem.remote, path: remoteItem.remotePath)
        } else if let audioItem = item as? RemoteFileAudioMediaItem {
            return PlaybackPositionStore.load(remote: audioItem.remote, path: audioItem.remotePath)
        } else if let localItem = item as? LocalFileMediaItem {
            return PlaybackPositionStore.load(remote: "local", path: localItem.url.path)
        } else if let localAudio = item as? LocalFileAudioMediaItem {
            return PlaybackPositionStore.load(remote: "local", path: localAudio.url.path)
        }
        return nil
    }

    // Playback position saver — persists to iCloud KV Store.
    // Always save (even position 0 for completed items) so recently played list is retained.
    MediaStreamConfiguration.positionSaver = { item, position in
        if let remoteItem = item as? RemoteFileMediaItem {
            PlaybackPositionStore.save(remote: remoteItem.remote, path: remoteItem.remotePath, position: position)
        } else if let audioItem = item as? RemoteFileAudioMediaItem {
            PlaybackPositionStore.save(remote: audioItem.remote, path: audioItem.remotePath, position: position)
        } else if let localItem = item as? LocalFileMediaItem {
            PlaybackPositionStore.save(remote: "local", path: localItem.url.path, position: position)
        } else if let localAudio = item as? LocalFileAudioMediaItem {
            PlaybackPositionStore.save(remote: "local", path: localAudio.url.path, position: position)
        }
    }

    print("✅ MediaStream configured with rclone authentication and playback position sync")

    // Sweep any leftover plaintext comic-archive downloads. Build 802 and
    // earlier kept the downloaded `.cbz` / `.cbt` / `.cb7` / `.cbr` around
    // under `tmp/CBZDownloads/` keyed by a content hash, with a 24h TTL —
    // exposing the user's full comic content on disk. 804 deletes each
    // download immediately after extraction, but TestFlight upgraders may
    // still have orphans from previous opens. Wipe the whole folder at
    // startup; no in-flight download can exist at this point.
    Task.detached(priority: .utility) {
        let downloads = FileManager.default.temporaryDirectory
            .appendingPathComponent("CBZDownloads", isDirectory: true)
        if FileManager.default.fileExists(atPath: downloads.path) {
            do {
                try FileManager.default.removeItem(at: downloads)
                print("🧹 Wiped stale comic-archive downloads at \(downloads.path)")
            } catch {
                print("⚠️ Could not wipe CBZDownloads at startup: \(error)")
            }
        }
    }
}

// MARK: - Media File Extensions

private let imageExtensions: Set<String> = [
    // Standard formats
    "jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "webp", "ico", "heic", "heif", "svg", "avif",
    // JPEG variants / aliases
    "jfif", "jfi", "jpe",
    // JPEG 2000 (ImageIO native — macOS 10.6+/iOS 4+)
    "jp2", "j2k", "jpf", "jpx", "j2c", "jpm",
    // JPEG XL (ImageIO native — macOS 14+/iOS 17+)
    "jxl",
    // OpenEXR (ImageIO native — macOS 10.6+/iOS 4+)
    "exr",
    // Radiance HDR (ImageIO native — macOS 10.6+/iOS 4+)
    "hdr", "rgbe",
    // Truevision TGA (ImageIO native)
    "tga",
    // Adobe Photoshop (ImageIO native — flattened/merged layer)
    "psd",
    // Portable Bitmap family (ImageIO native)
    "pbm", "pgm", "ppm", "pnm",
    // Apple Icon (ImageIO native)
    "icns",
    // QuickDraw PICT (ImageIO native — legacy macOS)
    "pct", "pict",
    // Silicon Graphics image (ImageIO native)
    "sgi",
    // Apple-supported RAW formats (ImageIO native support)
    "raw", "dng",                           // Adobe DNG and generic RAW
    "cr2", "cr3", "crw",                    // Canon
    "nef", "nrw",                           // Nikon
    "arw", "srf", "sr2",                    // Sony
    "orf",                                   // Olympus
    "raf",                                   // Fujifilm
    "rw2",                                   // Panasonic
    "pef",                                   // Pentax
    "srw",                                   // Samsung
    "3fr",                                   // Hasselblad
    "iiq",                                   // Phase One
    "rwl",                                   // Leica
    "x3f",                                   // Sigma
    "kdc", "dcr",                            // Kodak
    "mrw",                                   // Minolta
    "erf",                                   // Epson
    "mef", "mos"                             // Mamiya / Leaf
]

// RAW file extensions that require ImageIO processing
private let rawImageExtensions: Set<String> = [
    "raw", "dng", "cr2", "cr3", "crw", "nef", "nrw", "arw", "srf", "sr2",
    "orf", "raf", "rw2", "pef", "srw", "3fr", "iiq", "rwl", "x3f", "kdc", "dcr",
    "mrw", "erf", "mef", "mos"
]

/// Check if file is a RAW image that needs ImageIO processing
func isRawImage(_ filename: String) -> Bool {
    let ext = (filename as NSString).pathExtension.lowercased()
    return rawImageExtensions.contains(ext)
}

/// Load a RAW image using ImageIO (Apple's native RAW support)
/// Works with all camera RAW formats supported by macOS/iOS
private func loadRawImage(from url: URL) async -> PlatformImage? {
    guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil) else {
        return nil
    }
    return await createImageFromSource(imageSource)
}

/// Load a RAW image from data using ImageIO
private func loadRawImage(from data: Data) async -> PlatformImage? {
    guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil) else {
        return nil
    }
    return await createImageFromSource(imageSource)
}

/// Create a platform image from CGImageSource with EXIF orientation correction (used for RAW image loading).
/// Runs heavy ImageIO decoding at utility priority to avoid priority inversion when called from user-initiated contexts.
private func createImageFromSource(_ imageSource: CGImageSource) async -> PlatformImage? {
    return await Task(priority: .utility) {
        createImageFromSourceSync(imageSource)
    }.value
}

/// Synchronous implementation of CGImageSource → PlatformImage conversion.
private func createImageFromSourceSync(_ imageSource: CGImageSource) -> PlatformImage? {
    // Get image dimensions to set max pixel size (this preserves full resolution)
    let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any]
    let pixelWidth = properties?[kCGImagePropertyPixelWidth] as? CGFloat ?? 10000
    let pixelHeight = properties?[kCGImagePropertyPixelHeight] as? CGFloat ?? 10000
    let maxDimension = max(pixelWidth, pixelHeight)

    // Use thumbnail creation with transform option - this automatically applies EXIF orientation
    // Setting maxPixelSize to the actual image size ensures we get full resolution
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        kCGImageSourceCreateThumbnailWithTransform: true,  // Applies EXIF orientation
        kCGImageSourceShouldCacheImmediately: true
    ]

    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary) else {
        // Fallback: try direct image creation without transform
        let fallbackOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldAllowFloat: true
        ]
        guard let fallbackImage = CGImageSourceCreateImageAtIndex(imageSource, 0, fallbackOptions as CFDictionary) else {
            return nil
        }
        #if canImport(UIKit)
        return UIImage(cgImage: fallbackImage)
        #elseif canImport(AppKit)
        return NSImage(cgImage: fallbackImage, size: NSSize(width: fallbackImage.width, height: fallbackImage.height))
        #endif
    }

    #if canImport(UIKit)
    return UIImage(cgImage: cgImage)
    #elseif canImport(AppKit)
    return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    #endif
}

// MARK: - Cross-Platform Image Loading with Orientation

/// Load an image from data with proper EXIF orientation handling
/// UIImage automatically applies orientation, but NSImage does not
private func loadImageWithOrientation(from data: Data) async -> PlatformImage? {
    #if canImport(UIKit)
    // UIImage(data:) automatically applies EXIF orientation
    return UIImage(data: data)
    #elseif canImport(AppKit)
    // NSImage(data:) does NOT apply EXIF orientation, so we use CGImageSource
    guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil) else {
        return NSImage(data: data)  // Fallback
    }
    return await createImageFromSource(imageSource)
    #endif
}

// MARK: - Audio Metadata Helpers

/// Extract album artwork from an audio file using AVFoundation
func extractAudioArtwork(from url: URL) async -> PlatformImage? {
    let asset = AVURLAsset.makeForRCStream(url: url)

    do {
        let metadata = try await asset.load(.commonMetadata)

        for item in metadata {
            if item.commonKey == .commonKeyArtwork {
                if let data = try await item.load(.dataValue) {
                    #if canImport(UIKit)
                    return UIImage(data: data)
                    #elseif canImport(AppKit)
                    return NSImage(data: data)
                    #endif
                }
            }
        }
    } catch {
        print("Failed to load audio metadata: \(error)")
    }

    return nil
}

/// Extract album artwork from audio data using AVFoundation
func extractAudioArtwork(from data: Data, filename: String) async -> PlatformImage? {
    // Write data to temp file for AVFoundation to read
    let tempDir = FileManager.default.temporaryDirectory
    let ext = (filename as NSString).pathExtension
    let tempURL = tempDir.appendingPathComponent(UUID().uuidString + "." + ext)

    do {
        try data.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        return await extractAudioArtwork(from: tempURL)
    } catch {
        return nil
    }
}

/// Extract audio metadata (title, artist, album) from a file
func extractAudioMetadata(from url: URL) async -> AudioMetadata? {
    let asset = AVURLAsset.makeForRCStream(url: url)

    do {
        let metadata = try await asset.load(.commonMetadata)

        var title: String?
        var artist: String?
        var album: String?
        var trackNumber: Int?
        var year: Int?

        for item in metadata {
            switch item.commonKey {
            case .commonKeyTitle:
                title = try? await item.load(.stringValue)
            case .commonKeyArtist:
                artist = try? await item.load(.stringValue)
            case .commonKeyAlbumName:
                album = try? await item.load(.stringValue)
            default:
                break
            }
        }

        // Also check iTunes metadata for track number and year
        let itunesMetadata = try await asset.load(.metadata)
        for item in itunesMetadata {
            if let key = item.key as? String {
                if key.contains("trkn") || key.contains("track") {
                    if let value = try? await item.load(.numberValue) {
                        trackNumber = value.intValue
                    }
                } else if key.contains("year") || key.contains("@day") {
                    if let value = try? await item.load(.stringValue), let yearInt = Int(value.prefix(4)) {
                        year = yearInt
                    }
                }
            }
        }

        if title != nil || artist != nil || album != nil {
            return AudioMetadata(title: title, artist: artist, album: album, trackNumber: trackNumber, year: year)
        }
    } catch {
        print("Failed to extract audio metadata: \(error)")
    }

    return nil
}

/// Get audio duration using AVFoundation
func fetchAudioDuration(from url: URL) async -> TimeInterval? {
    let asset = AVURLAsset.makeForRCStream(url: url)

    do {
        let duration = try await asset.load(.duration)
        return CMTimeGetSeconds(duration)
    } catch {
        return nil
    }
}

private let videoExtensions: Set<String> = [
    "mp4", "mov", "avi", "mkv", "wmv", "flv", "webm", "m4v", "mpeg", "mpg", "3gp", "3g2",
    "qt",  // QuickTime legacy container
    "dv"   // Digital Video (DV camcorder)
]

private let audioExtensions: Set<String> = [
    "mp3", "m4a", "aac", "wav", "aiff", "aif", "flac", "alac", "ogg", "wma", "opus", "caf",
    "ac3",  // Dolby Digital (AVFoundation native)
    "eac3", "ec3",  // Dolby Digital Plus (AVFoundation native)
    "m4r",  // iPhone ringtone (AAC/MP4 container)
    "amr",  // Adaptive Multi-Rate (AVFoundation native)
    "au", "snd",  // NeXT/Sun audio
    "adts"  // Audio Data Transport Stream (AAC frames)
]

private let animatedImageExtensions: Set<String> = [
    "gif", "webp", "apng", "heic", "heics"  // heics = HEIF image sequence
]

// MARK: - Helper Functions

func isMediaFile(_ filename: String) -> Bool {
    // Skip macOS resource fork/AppleDouble files (._filename)
    if filename.hasPrefix("._") { return false }
    let ext = (filename as NSString).pathExtension.lowercased()
    return imageExtensions.contains(ext) || videoExtensions.contains(ext) || audioExtensions.contains(ext)
}

func isAudioFile(_ filename: String) -> Bool {
    if filename.hasPrefix("._") { return false }
    let ext = (filename as NSString).pathExtension.lowercased()
    return audioExtensions.contains(ext)
}

func isImageFile(_ filename: String) -> Bool {
    if filename.hasPrefix("._") { return false }
    let ext = (filename as NSString).pathExtension.lowercased()
    return imageExtensions.contains(ext)
}

func isVideoFile(_ filename: String) -> Bool {
    if filename.hasPrefix("._") { return false }
    let ext = (filename as NSString).pathExtension.lowercased()
    return videoExtensions.contains(ext)
}

func isAnimatedImage(_ filename: String) -> Bool {
    if filename.hasPrefix("._") { return false }
    let ext = (filename as NSString).pathExtension.lowercased()
    return animatedImageExtensions.contains(ext)
}

func formatFileSize(_ size: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter.string(fromByteCount: size)
}

func formatDate(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter.string(from: date)
}

/// Formatters are expensive to create (ICU load showed as a 1.8s main-thread
/// stall via `diskCacheKey` across ~400 items), so build them once. The
/// ISO8601DateFormatter / DateFormatter instances are thread-safe for parsing.
private enum ModTimeParsing {
    static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    static let rfc3339Nanos: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSSSSS'Z'"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(abbreviation: "UTC")
        return f
    }()
    static let simple: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(abbreviation: "UTC")
        return f
    }()
    /// diskCacheKey is read many times per item per render; memoize results.
    static let memo: NSCache<NSString, NSDate> = {
        let c = NSCache<NSString, NSDate>()
        c.countLimit = 50_000
        return c
    }()
}

func parseModTime(_ modTime: String) -> Date {
    let key = modTime as NSString
    if let hit = ModTimeParsing.memo.object(forKey: key) { return hit as Date }
    let date = ModTimeParsing.isoFractional.date(from: modTime)
        ?? ModTimeParsing.isoPlain.date(from: modTime)
        ?? ModTimeParsing.rfc3339Nanos.date(from: modTime)
        ?? ModTimeParsing.simple.date(from: modTime)
        ?? Date.distantPast
    ModTimeParsing.memo.setObject(date as NSDate, forKey: key)
    return date
}

// MARK: - Sensitive-gate key surface (per-item reveal)

/// Media items whose gallery bitmap passes through the sensitive-content
/// guard expose their session gate key so the gallery's reveal overlay
/// (build-854 #1) can reveal the exact item the user is viewing.
protocol SensitiveGatedMediaItem {
    var sensitiveGateKey: String { get }
}

/// Bridge every sensitive-gated gallery item to MediaStream's overlay seam
/// (build 862): the gallery cell / slideshow read this key to decide whether to
/// lay a blur OVERLAY over the REAL image (no baked bitmap, no sensitive
/// thumbnail on disk). Same key the rest of the guard uses.
extension SensitiveGatedMediaItem where Self: MediaItem {
    var sensitiveOverlayKey: String? { sensitiveGateKey }
}

extension LocalFileMediaItem: SensitiveOverlayItem {}
extension RemoteFileMediaItem: SensitiveOverlayItem {}

// MARK: - Shared sensitive-gallery affordances overlay (build 861)
//
// The iOS file-browser galleries (RemoteFilesView / LocalFilesView) present
// `MediaGalleryFullView` DIRECTLY — they previously had NO reveal/verify host
// at all, so a flagged item showed a baked blur with zero affordance: a
// verified adult couldn't "Show Anyway", and (the reported bug) an UNVERIFIED-
// but-VERIFIABLE adult got neither a reveal NOR a "Verify Age to Reveal" button.
// This modifier adds, over any MediaGalleryFullView:
//   • bulk-block (shared sensitiveSurfaceBlock) when enough items are flagged;
//   • a per-item "Show Anyway" bar (verified adult);
//   • a per-item "Verify Age to Reveal" bar (undetermined + verifier available)
//     that runs the SAME Declared Age Range request as Settings and, on a
//     verified-18+ result, reveals the whole session;
//   • a Settings fallback affordance when the verifier is unavailable (macOS /
//     pre-26.2) so an adult is NEVER left with a silent dead-end blur.
// Applied at every MediaGalleryFullView call site so all gallery surfaces match.
extension View {
    func sensitiveGalleryAffordances(
        items: Binding<[any MediaItem]>,
        currentIndex: Int,
        bulkBlockKey: String,
        onDismiss: (() -> Void)? = nil,
        rebuild: @escaping (any MediaItem) -> any MediaItem
    ) -> some View {
        modifier(SensitiveGalleryAffordancesModifier(
            items: items, currentIndex: currentIndex,
            bulkBlockKey: bulkBlockKey, onDismiss: onDismiss, rebuild: rebuild))
    }
}

struct SensitiveGalleryAffordancesModifier: ViewModifier {
    @Binding var items: [any MediaItem]
    let currentIndex: Int
    let bulkBlockKey: String
    /// Dismiss the whole gallery presentation. Wired to the gallery's own
    /// `onDismiss` so the persistent Done control below ALWAYS lets the user
    /// leave — even when the full-screen bulk `sensitiveSurfaceBlock` covers
    /// MediaStream's own dismiss bar. ari.guards.gallery-cover-dismiss /
    /// es.guards.gallery-cover-dismiss.
    var onDismiss: (() -> Void)? = nil
    let rebuild: (any MediaItem) -> any MediaItem

    @ObservedObject private var sensitiveGuard = SensitiveMediaGuard.shared
    @State private var isRequestingVerification = false
    @State private var showVerificationFeedback = false

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) { revealBar }
            .overlay(alignment: .bottom) { verifyBar }
            .sensitiveSurfaceBlock(
                blockKey: bulkBlockKey,
                policy: sensitiveGuard,
                flaggedSensitive: shouldBulkBlock
            )
            // PERSISTENT DONE OVER THE BULK COVER (build 870):
            // `sensitiveSurfaceBlock` draws a FULL-SCREEN blur with a "Reveal
            // All" but NO dismiss, and it covers MediaStream's own gallery
            // dismiss bar — trapping the user (the reported bug). This Done
            // is layered AFTER the block so it draws ABOVE the cover and is
            // never auto-hidden; it fires the SAME `onDismiss` the gallery's
            // close button uses, so the user can ALWAYS leave. Only shown
            // while the cover is actually shielding (reveal-gating preserved:
            // tapping Done dismisses, it never reveals).
            .overlay(alignment: .topTrailing) { bulkCoverDoneButton }
            .alert("Age Verification", isPresented: $showVerificationFeedback) {
                Button("OK") { sensitiveGuard.clearVerificationOutcome() }
            } message: {
                Text(sensitiveGuard.verificationFeedbackMessage ?? "")
            }
            .onChange(of: sensitiveGuard.ageStatus) { _, status in
                guard status == .adultVerified else { return }
                sensitiveGuard.revealAll()
                items = items.map(rebuild)
            }
            .onChange(of: sensitiveGuard.revealedAllInSession) { _, all in
                guard all else { return }
                items = items.map(rebuild)
            }
    }

    private var currentGateKey: String? {
        guard items.indices.contains(currentIndex) else { return nil }
        return (items[currentIndex] as? SensitiveGatedMediaItem)?.sensitiveGateKey
    }

    private var shouldBulkBlock: Bool {
        guard sensitiveGuard.isGuardActive else { return false }
        let keys = items.compactMap { ($0 as? SensitiveGatedMediaItem)?.sensitiveGateKey }
        guard !keys.isEmpty else { return false }
        let sensitiveCount = keys.filter { sensitiveGuard.anySensitive(in: [$0]) }.count
        return SensitiveBulkPolicy.shouldBulkBlock(sensitiveCount: sensitiveCount,
                                                   totalCount: keys.count)
    }

    /// True while the full-screen bulk `sensitiveSurfaceBlock` is actively
    /// covering the gallery (flagged + not yet bulk-revealed). The persistent
    /// Done is shown ONLY then, so it sits over the otherwise-undismissable
    /// cover and is absent when MediaStream's own reachable bar is showing.
    private var bulkCoverIsShielding: Bool {
        sensitiveGuard.isGuardActive
            && shouldBulkBlock
            && !sensitiveGuard.isRevealed(bulkBlockKey)
    }

    @ViewBuilder
    private var bulkCoverDoneButton: some View {
        if bulkCoverIsShielding, let onDismiss {
            Button {
                onDismiss()
            } label: {
                Text("Done")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.35), lineWidth: 1))
            }
            .padding(.top, 8)
            .padding(.trailing, 16)
            .accessibilityIdentifier("sensitiveCoverDoneButton")
            .accessibilityLabel("Done")
            .accessibilityHint("Closes the gallery")
        }
    }

    private func currentItemShielded() -> Bool {
        guard let key = currentGateKey, !sensitiveGuard.isRevealed(key) else { return false }
        // PER-ITEM REVEAL FIX (build 862): drive off the SAME overlay verdict the
        // gallery cell uses, not a raw `verdicts[key]` switch. `.analysisFailed`
        // is intentionally NEVER cached in `verdicts` (it's retryable), so the
        // old switch returned false for a fail-closed item and the per-item
        // "Show Anyway" bar silently never appeared even though the cell WAS
        // blurred. `overlayVerdict(forGateKey:)` folds in `galleryAnalysisFailedKeys`
        // so a shielded item (sensitive OR fail-closed) always offers its reveal.
        return sensitiveGuard.overlayVerdict(forGateKey: key).isShielded
    }

    private var currentItemCanReveal: Bool {
        sensitiveGuard.isGuardActive && sensitiveGuard.canRevealSensitiveContent && currentItemShielded()
    }

    private var currentItemCanVerifyAge: Bool {
        sensitiveGuard.isGuardActive && sensitiveGuard.canRequestAgeVerificationFromShield && currentItemShielded()
    }

    private var currentItemNeedsSettingsVerify: Bool {
        sensitiveGuard.isGuardActive
            && !sensitiveGuard.canRevealSensitiveContent
            && sensitiveGuard.ageStatus == .undetermined
            && !sensitiveGuard.isAgeVerifierAvailable
            && currentItemShielded()
    }

    @ViewBuilder
    private var revealBar: some View {
        if currentItemCanReveal {
            Button {
                guard let key = currentGateKey else { return }
                sensitiveGuard.reveal(key)
                guard sensitiveGuard.isRevealed(key) else { return }
                items = items.map(rebuild)
            } label: {
                Label("Show Anyway", systemImage: "eye.fill")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 40)
            .accessibilityIdentifier("gallery-show-anyway")
        }
    }

    @ViewBuilder
    private var verifyBar: some View {
        if currentItemCanVerifyAge {
            Button {
                requestVerification()
            } label: {
                Group {
                    if isRequestingVerification { ProgressView() }
                    else { Label("Verify Age to Reveal", systemImage: "person.badge.shield.checkmark") }
                }
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isRequestingVerification)
            .padding(.bottom, 40)
            .accessibilityIdentifier("gallery-verify-age")
        } else if currentItemNeedsSettingsVerify {
            VStack(spacing: 4) {
                Label("Verify your age in Settings to reveal", systemImage: "person.badge.shield.checkmark")
                    .font(.callout.weight(.semibold))
                Text("Settings › Sensitive Content › Verify Age (18+)")
                    .font(.caption2).foregroundColor(.secondary)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.bottom, 40)
            .accessibilityIdentifier("gallery-verify-in-settings")
        }
    }

    private func requestVerification() {
        guard !isRequestingVerification else { return }
        isRequestingVerification = true
        Task { @MainActor in
            let verified = await sensitiveGuard.requestAdultVerification()
            isRequestingVerification = false
            if !verified {
                showVerificationFeedback = sensitiveGuard.verificationFeedbackMessage != nil
            } else {
                sensitiveGuard.clearVerificationOutcome()
                // ageStatus onChange reveals the session + rebuilds the items.
            }
        }
    }
}

// MARK: - Local File Media Item

/// MediaItem implementation for local files
struct LocalFileMediaItem: MediaItem, SensitiveGatedMediaItem {
    let id: UUID
    let type: MediaType
    let url: URL
    let filename: String
    let fileSize: Int64
    let modificationDate: Date

    /// Stable cache key based on file path and modification date.
    ///
    /// GALLERY-UNBLUR FIX: returns nil while this item is shielded (guard
    /// active, flagged/unknown, not revealed) so a BLURRED thumbnail is never
    /// persisted to the disk cache under the stable key. Otherwise a later
    /// reveal — which rebuilds the item with a fresh in-memory UUID but the
    /// SAME stable disk key — would re-read the stale blur off disk and never
    /// un-blur. Real (safe/revealed) pixels still cache normally.
    var diskCacheKey: String? {
        guard SensitiveMediaGuard.diskCacheable(forKey: sensitiveGateKey) else { return nil }
        return DiskThumbnailCache.shared.cacheKey(for: url.path, modificationDate: modificationDate)
    }

    /// Source URL for WebView-based animated image display
    var sourceURL: URL? {
        guard type == .animatedImage else { return nil }
        return url
    }

    init(id: UUID = UUID(), url: URL, filename: String, size: Int64, modificationDate: Date) {
        self.id = id
        self.url = url
        self.filename = filename
        self.fileSize = size
        self.modificationDate = modificationDate

        // Determine media type
        if isVideoFile(filename) {
            self.type = .video
        } else if isAnimatedImage(filename) && AnimatedImageHelper.isAnimatedImageFile(url) {
            self.type = .animatedImage
        } else {
            self.type = .image
        }
    }

    /// Sensitive-content gate key shared by this item's thumbnail and
    /// full image so one analysis covers both (session cache).
    var sensitiveGateKey: String { "gallery:\(url.path)" }

    func loadImage() async -> PlatformImage? {
        await SensitiveMediaGuard.shared.gatedGalleryImage(key: sensitiveGateKey, await loadImageUngated())
    }

    private func loadImageUngated() async -> PlatformImage? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            print("LocalFileMediaItem: File does not exist: \(url.path)")
            return nil
        }

        // For animated images, use AnimatedImageHelper to properly extract all frames
        if type == .animatedImage {
            return AnimatedImageHelper.createAnimatedImage(from: url)
        }

        // For RAW images, use ImageIO for proper rendering
        if isRawImage(filename) {
            return await loadRawImage(from: url)
        }

        #if canImport(UIKit)
        return UIImage(contentsOfFile: url.path)
        #elseif canImport(AppKit)
        return NSImage(contentsOfFile: url.path)
        #endif
    }

    func loadThumbnail(targetSize: CGFloat) async -> PlatformImage? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }

        if type == .video {
            // Use ThumbnailCache helper for video thumbnails
            let thumbnail = await ThumbnailCache.createVideoThumbnail(from: url, targetSize: targetSize)
            // QA round-5 #4: gate videos by their decoded POSTER FRAME via
            // verdictForVideo (read straight from the file), not just the
            // rendered thumbnail — flagged videos return a blurred+labeled
            // poster instead of being shown unprotected.
            return await SensitiveMediaGuard.shared.gatedGalleryVideoPoster(
                key: sensitiveGateKey, poster: thumbnail, videoURL: url)
        }
        // Use ImageIO for efficient downsampling
        let thumbnail = ThumbnailCache.createThumbnail(from: url, targetSize: targetSize)
        return await SensitiveMediaGuard.shared.gatedGalleryImage(key: sensitiveGateKey, thumbnail)
    }

    func loadVideoURL() async -> URL? {
        guard type == .video else { return nil }
        return url
    }

    func getAnimatedImageDuration() async -> TimeInterval? {
        guard type == .animatedImage else { return nil }

        // Check disk cache first
        if let cacheKey = diskCacheKey,
           let cached = DiskThumbnailCache.shared.loadMetadata(for: cacheKey),
           let duration = cached.animatedImageDuration {
            return duration
        }

        // Load from source
        let duration = await AnimatedImageHelper.getAnimatedImageDuration(from: url)

        // Cache to disk
        if let cacheKey = diskCacheKey, let duration = duration {
            var metadata = DiskThumbnailCache.shared.loadMetadata(for: cacheKey) ?? CachedMediaMetadata()
            metadata.animatedImageDuration = duration
            DiskThumbnailCache.shared.saveMetadata(metadata, for: cacheKey)
        }

        return duration
    }

    func getVideoDuration() async -> TimeInterval? {
        guard type == .video else { return nil }

        // Check disk cache first
        if let cacheKey = diskCacheKey,
           let cached = DiskThumbnailCache.shared.loadMetadata(for: cacheKey),
           let duration = cached.videoDuration {
            return duration
        }

        // Load from source
        var duration = await VideoMetadata.getVideoDuration(from: url, headers: nil)
        if duration == nil {
            duration = estimateVideoDuration()
        }

        // Cache to disk
        if let cacheKey = diskCacheKey, let dur = duration {
            var metadata = DiskThumbnailCache.shared.loadMetadata(for: cacheKey) ?? CachedMediaMetadata()
            metadata.videoDuration = dur
            DiskThumbnailCache.shared.saveMetadata(metadata, for: cacheKey)
        }

        return duration
    }

    /// Estimate video duration based on file size (fallback for WebM and other formats)
    private func estimateVideoDuration() -> TimeInterval? {
        let ext = (filename as NSString).pathExtension.lowercased()
        let bitrateKbps: Double
        switch ext {
        case "webm":
            bitrateKbps = 1500
        case "mp4", "m4v":
            bitrateKbps = 2000
        case "mov":
            bitrateKbps = 3000
        default:
            bitrateKbps = 2000
        }
        let estimatedSeconds = Double(fileSize) * 8 / (bitrateKbps * 1000)
        return estimatedSeconds > 0 ? estimatedSeconds : nil
    }

    func getShareableItem() async -> Any? {
        return url
    }

    func getCaption() async -> String? {
        let sizeString = formatFileSize(fileSize)
        let dateString = formatDate(modificationDate)
        return "\(filename)\n\(dateString)\n\(sizeString)"
    }

    func hasAudioTrack() async -> Bool {
        guard type == .video else { return false }

        // Check disk cache first
        if let cacheKey = diskCacheKey,
           let cached = DiskThumbnailCache.shared.loadMetadata(for: cacheKey),
           let hasAudio = cached.hasAudio {
            return hasAudio
        }

        // Load from source
        let hasAudio = await GalleryAudioProbe.hasAudioTrack(url: url, headers: nil)

        // Cache to disk
        if let cacheKey = diskCacheKey {
            var metadata = DiskThumbnailCache.shared.loadMetadata(for: cacheKey) ?? CachedMediaMetadata()
            metadata.hasAudio = hasAudio
            DiskThumbnailCache.shared.saveMetadata(metadata, for: cacheKey)
        }

        return hasAudio
    }
}

// MARK: - Local File Audio Media Item

/// MediaItem implementation for local audio files
struct LocalFileAudioMediaItem: MediaItem {
    let id: UUID
    let type: MediaType = .audio
    let url: URL
    let filename: String
    let fileSize: Int64
    let modificationDate: Date

    /// Stable cache key based on file path and modification date
    var diskCacheKey: String? {
        DiskThumbnailCache.shared.cacheKey(for: url.path, modificationDate: modificationDate)
    }

    var sourceURL: URL? { nil }

    init(id: UUID = UUID(), url: URL, filename: String, size: Int64, modificationDate: Date) {
        self.id = id
        self.url = url
        self.filename = filename
        self.fileSize = size
        self.modificationDate = modificationDate
    }

    func loadImage() async -> PlatformImage? {
        // For audio, loadImage returns the album artwork
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return await extractAudioArtwork(from: url)
    }

    func loadThumbnail(targetSize: CGFloat) async -> PlatformImage? {
        guard let artwork = await loadImage() else {
            return nil
        }
        // Run thumbnail generation at userInitiated priority to avoid priority inversion
        // when UI is waiting for thumbnails while background syncs are running
        return await Task(priority: .userInitiated) {
            ThumbnailCache.createThumbnail(from: artwork, targetSize: targetSize)
        }.value
    }

    func loadVideoURL() async -> URL? { nil }

    func loadAudioURL() async -> URL? {
        return url
    }

    func getAnimatedImageDuration() async -> TimeInterval? { nil }

    func getVideoDuration() async -> TimeInterval? { nil }

    func getAudioDuration() async -> TimeInterval? {
        // Check disk cache first
        if let cacheKey = diskCacheKey,
           let cached = DiskThumbnailCache.shared.loadMetadata(for: cacheKey),
           let duration = cached.videoDuration { // Reusing videoDuration field for audio
            return duration
        }

        let duration = await fetchAudioDuration(from: url)

        // Cache to disk
        if let cacheKey = diskCacheKey, let dur = duration {
            var metadata = DiskThumbnailCache.shared.loadMetadata(for: cacheKey) ?? CachedMediaMetadata()
            metadata.videoDuration = dur
            DiskThumbnailCache.shared.saveMetadata(metadata, for: cacheKey)
        }

        return duration
    }

    func getAudioMetadata() async -> AudioMetadata? {
        return await extractAudioMetadata(from: url)
    }

    func getShareableItem() async -> Any? {
        return url
    }

    func getCaption() async -> String? {
        // Try to get metadata-based caption
        if let metadata = await getAudioMetadata() {
            var parts: [String] = []
            if let title = metadata.title { parts.append(title) }
            if let artist = metadata.artist { parts.append(artist) }
            if let album = metadata.album { parts.append(album) }
            if !parts.isEmpty {
                return parts.joined(separator: "\n")
            }
        }
        // Fallback to file info
        let sizeString = formatFileSize(fileSize)
        let dateString = formatDate(modificationDate)
        return "\(filename)\n\(dateString)\n\(sizeString)"
    }

    func hasAudioTrack() async -> Bool {
        true // Audio files always have audio
    }
}

// MARK: - Animation Resolution Storage

/// Thread-safe class reference stored inside RemoteFileMediaItem (a struct) so all
/// copies of the struct share the same resolved animation state. Starts nil (unresolved)
/// and is set once after the first data download verifies the actual frame count.
private final class AnimationResolutionStorage: @unchecked Sendable {
    private let lock = NSLock()
    private var _isAnimated: Bool?

    var isAnimated: Bool? {
        lock.withLock { _isAnimated }
    }

    func resolve(isAnimated: Bool) {
        lock.withLock { _isAnimated = isAnimated }
    }
}

// MARK: - External HTTP Request Queue

/// Limits concurrent HTTP requests to the rclone RC server to avoid connection
/// exhaustion when the media gallery loads many thumbnails/images at once.
/// The RC server is localhost so it can handle high concurrency — this just
/// prevents hundreds of simultaneous URLSession tasks from piling up.
private actor ExternalRequestQueue {
    static let shared = ExternalRequestQueue(maxConcurrent: 20)

    private let maxConcurrent: Int
    private var currentCount: Int = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = maxConcurrent
    }

    private func acquire() async {
        if currentCount < maxConcurrent {
            currentCount += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        currentCount -= 1
        if !waiters.isEmpty && currentCount < maxConcurrent {
            currentCount += 1
            let next = waiters.removeFirst()
            next.resume()
        }
    }

    /// Execute an HTTP request with concurrency limiting
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        await acquire()
        defer { release() }
        return try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
    }
}

// MARK: - Remote File Media Item

/// MediaItem implementation for remote files using HTTP streaming via rclone serve
struct RemoteFileMediaItem: MediaItem, SensitiveGatedMediaItem {
    let id: UUID
    /// Base type set at init. For webp/heic/heif this is `.image` (not animated) until
    /// `_animationStorage` resolves to `.animatedImage` after the first data download.
    private let _baseType: MediaType
    /// Non-nil for extensions that require download to verify animation (webp, heic, heif).
    /// Nil for types that are definitively known at init (gif/apng = always animated,
    /// images/video = never animated).
    private let _animationStorage: AnimationResolutionStorage?

    /// Returns the verified type once a download has resolved it, otherwise the
    /// provisional base type. All struct copies share the same storage reference.
    var type: MediaType {
        if let storage = _animationStorage, let resolved = storage.isAnimated {
            return resolved ? .animatedImage : .image
        }
        return _baseType
    }

    let filename: String
    /// Display-friendly filename (decoded from base64 if applicable)
    let displayFilename: String
    let fileSize: Int64
    let modTime: String

    /// Companion image URL for thumbnail/image loading (from sidecar pairing)
    let thumbnailURL: URL?
    /// Companion JSON sidecar URL, parsed lazily
    let sidecarURL: URL?
    /// Companion thumbnail remote path (used when thumbnailURL is nil and no session)
    let thumbnailRemotePath: String?
    /// Companion sidecar JSON remote path (used when sidecarURL is nil and no session)
    let sidecarRemotePath: String?
    /// VR projection type detected from filename
    let vrProjection: VRProjection?

    /// Session info for the media server (used to construct URLs)
    private let session: MediaServerSession?

    /// Remote name
    let remote: String

    /// Full remote path
    let remotePath: String

    /// Stable cache key based on remote path and modification time.
    ///
    /// GALLERY-UNBLUR FIX: nil while shielded so a blurred thumbnail is never
    /// persisted to disk under the stable key (see LocalFileMediaItem).
    var diskCacheKey: String? {
        guard SensitiveMediaGuard.diskCacheable(forKey: sensitiveGateKey) else { return nil }
        let modDate = parseModTime(modTime)
        return DiskThumbnailCache.shared.cacheKey(for: "\(remote):\(remotePath)", modificationDate: modDate)
    }

    /// Source URL for WebView-based animated image display.
    /// Returned only when the animation is DEFINITIVELY known at init time
    /// (_animationStorage == nil means no lazy resolution is pending).
    /// Covers gif, apng, and webp/heic confirmed animated via the jpg-sibling heuristic.
    var sourceURL: URL? {
        guard _animationStorage == nil else { return nil }
        guard type == .animatedImage else { return nil }
        return getSessionURL()
    }

    /// Actor to manage cached images and sidecar metadata
    private actor ImageCache {
        private var cachedImage: PlatformImage?
        private var cachedData: Data?
        private var loadTask: Task<PlatformImage?, Error>?
        private var dataLoadTask: Task<Data?, Error>?
        private var cachedSidecar: MediaSidecarMetadata?
        private var sidecarLoaded = false

        func getCachedImage() -> PlatformImage? {
            return cachedImage
        }

        func setCachedImage(_ image: PlatformImage?) {
            cachedImage = image
        }

        func getCachedData() -> Data? {
            return cachedData
        }

        func setCachedData(_ data: Data?) {
            cachedData = data
        }

        func getLoadTask() -> Task<PlatformImage?, Error>? {
            return loadTask
        }

        func setLoadTask(_ task: Task<PlatformImage?, Error>?) {
            loadTask = task
        }

        func getDataLoadTask() -> Task<Data?, Error>? {
            return dataLoadTask
        }

        func setDataLoadTask(_ task: Task<Data?, Error>?) {
            dataLoadTask = task
        }

        func getCachedSidecar() -> (loaded: Bool, metadata: MediaSidecarMetadata?) {
            return (sidecarLoaded, cachedSidecar)
        }

        func setCachedSidecar(_ metadata: MediaSidecarMetadata?) {
            cachedSidecar = metadata
            sidecarLoaded = true
        }
    }

    private let imageCache = ImageCache()

    init(id: UUID = UUID(), session: MediaServerSession?, remote: String, remotePath: String, filename: String, displayFilename: String? = nil, size: Int64, modTime: String, hasConfirmedAnimation: Bool = false, thumbnailURL: URL? = nil, sidecarURL: URL? = nil, thumbnailRemotePath: String? = nil, sidecarRemotePath: String? = nil, vrProjection: VRProjection? = nil) {
        self.id = id
        self.session = session
        self.remote = remote
        self.remotePath = remotePath
        self.filename = filename
        self.displayFilename = displayFilename ?? filename
        self.fileSize = size
        self.modTime = modTime
        self.thumbnailURL = thumbnailURL
        self.sidecarURL = sidecarURL
        self.thumbnailRemotePath = thumbnailRemotePath
        self.sidecarRemotePath = sidecarRemotePath
        self.vrProjection = vrProjection

        // Determine media type.
        // gif/apng are always animated — set definitively at init.
        // webp/heic/heif: if a sibling .jpg exists in the same folder the caller
        // passes hasConfirmedAnimation=true and we set animatedImage immediately (no download needed).
        // Otherwise we default to .image and lazily resolve via _animationStorage when data is first downloaded.
        let ext = (filename as NSString).pathExtension.lowercased()
        if isVideoFile(filename) {
            self._baseType = .video
            self._animationStorage = nil
        } else if ["gif", "apng"].contains(ext) {
            self._baseType = .animatedImage
            self._animationStorage = nil
        } else if ["webp", "heic", "heif"].contains(ext) {
            if hasConfirmedAnimation {
                self._baseType = .animatedImage
                self._animationStorage = nil
            } else {
                self._baseType = .image
                self._animationStorage = AnimationResolutionStorage()
            }
        } else {
            self._baseType = .image
            self._animationStorage = nil
        }
    }

    /// Get the URL for this file using the media server session
    private func getSessionURL() -> URL? {
        guard let session = session else { return nil }
        // Use just the filename since the server is rooted at the folder
        return session.urlForFile(filename)
    }

    /// Fallback: Constructs the HTTPS URL to access the file via rclone RC server (authenticated)
    private func getRcloneHTTPURL() async -> URL? {
        let rcUrl = await Rclone.getInstance().getRcUrl()
        return buildRcUrl(base: rcUrl)
    }

    /// AVPlayer / AVURLAsset-bound URL. Returns the standard HTTPS RC URL —
    /// `AVURLAsset.makeForRCStream` (in MediaStream) rewrites loopback
    /// HTTPS URLs to the `espace-rc-https://` sentinel scheme and attaches
    /// `RCStreamingResourceLoader` so byte fetches go through our
    /// trusting `URLSession`. AVPlayer never directly speaks TLS, so the
    /// self-signed cert isn't a problem.
    private func getAVPlayerStreamingURL() async -> URL? {
        let rcUrl = await Rclone.getInstance().getRcUrl()
        return buildRcUrl(base: rcUrl)
    }

    private func buildRcUrl(base: URL) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            print("RemoteFileMediaItem: Failed to get URL components")
            return nil
        }
        let cleanPath = remotePath.hasPrefix("/") ? String(remotePath.dropFirst()) : remotePath
        let encodedPath = cleanPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanPath
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        return components.url
    }

    /// Loads image data from media server session URL (no auth needed)
    private func loadImageFromSession() async -> PlatformImage? {
        guard let url = getSessionURL() else { return nil }

        print("📺 Loading image from session: \(filename)")

        var request = URLRequest(url: url)
        request.timeoutInterval = 30

        do {
            let (data, response) = try await ExternalRequestQueue.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else {
                let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
                print("📺 Session error loading image - status: \(statusCode)")
                return nil
            }

            // Use helper function that applies EXIF orientation
            return await loadImageWithOrientation(from: data)
        } catch {
            print("📺 Failed to load image from session: \(error)")
            return nil
        }
    }

    /// Loads image data, preferring session URL, falling back to authenticated HTTP
    private func loadImageFromHTTP() async -> PlatformImage? {
        // Check cache first
        if let cached = await imageCache.getCachedImage() {
            return cached
        }

        // Check if load already in progress
        if let existingTask = await imageCache.getLoadTask() {
            return try? await existingTask.value
        }

        // Start new load
        let task = Task<PlatformImage?, Error> { () -> PlatformImage? in
            // Try session URL first (no auth needed)
            if session != nil {
                if let image = await self.loadImageFromSession() {
                    await imageCache.setCachedImage(image)
                    return image
                }
            }

            // Fall back to authenticated HTTP
            return await self.loadImageFromAuthenticatedHTTP()
        }

        await imageCache.setLoadTask(task)
        let result = try? await task.value
        await imageCache.setLoadTask(nil)

        return result
    }

    /// Fallback: Loads image using authenticated HTTP URL
    private func loadImageFromAuthenticatedHTTP() async -> PlatformImage? {
        guard let httpURL = await getRcloneHTTPURL() else {
            return nil
        }

        print("RemoteFileMediaItem: Loading image from \(httpURL)")

        var request = URLRequest(url: httpURL)
        request.timeoutInterval = 30

        if let headers = await MediaStreamConfiguration.headersAsync(for: httpURL) {
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }

        do {
            let (data, response) = try await ExternalRequestQueue.shared.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else {
                return nil
            }

            // Use helper function that applies EXIF orientation
            let image = await loadImageWithOrientation(from: data)
            await imageCache.setCachedImage(image)
            return image
        } catch {
            print("RemoteFileMediaItem: Failed to load image: \(error)")
            return nil
        }
    }

    /// Build an authenticated rclone HTTP URL for a given remote path
    private func buildCompanionRcloneURL(remotePath companionPath: String) async -> URL? {
        let rcUrl = await Rclone.getInstance().getRcUrl()
        guard var components = URLComponents(url: rcUrl, resolvingAgainstBaseURL: false) else { return nil }
        let cleanPath = companionPath.hasPrefix("/") ? String(companionPath.dropFirst()) : companionPath
        let encodedPath = cleanPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanPath
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        return components.url
    }

    /// Sensitive-content gate key shared by this item's thumbnail and
    /// full image so one analysis covers both (session cache).
    var sensitiveGateKey: String { "gallery:\(remote):\(remotePath)" }

    func loadImage() async -> PlatformImage? {
        await SensitiveMediaGuard.shared.gatedGalleryImage(key: sensitiveGateKey, await loadImageUngated())
    }

    private func loadImageUngated() async -> PlatformImage? {
        if EnterSpaceScreenshotMode.isActive { return EnterSpaceScreenshotMode.demoImage(forPath: remotePath) }
        // If companion thumbnail URL is set, load that instead
        if let thumbURL = thumbnailURL {
            return await loadImageFromURL(thumbURL)
        }
        // If companion thumbnail remote path is set, build URL and load
        if let thumbPath = thumbnailRemotePath, let url = await buildCompanionRcloneURL(remotePath: thumbPath) {
            return await loadImageFromURL(url)
        }

        // For webp/heic/heif with deferred animation check: download data first,
        // which resolves _animationStorage as a side effect, then render appropriately.
        if _animationStorage != nil {
            guard let data = await loadImageData() else { return nil }
            // loadImageData() has now resolved _animationStorage; re-read type
            if type == .animatedImage {
                return AnimatedImageHelper.createAnimatedImage(from: data)
            }
            return await loadImageWithOrientation(from: data)
        }

        // For known animated types (gif, apng)
        if type == .animatedImage {
            guard let data = await loadImageData() else { return nil }
            return AnimatedImageHelper.createAnimatedImage(from: data)
        }

        // For RAW images, load data and use ImageIO for proper rendering
        if isRawImage(filename) {
            guard let data = await loadImageData() else { return nil }
            return await loadRawImage(from: data)
        }

        return await loadImageFromHTTP()
    }

    /// Load image from a specific URL (used for companion thumbnails)
    private func loadImageFromURL(_ url: URL) async -> PlatformImage? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        if let headers = await MediaStreamConfiguration.headersAsync(for: url) {
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        do {
            let (data, response) = try await ExternalRequestQueue.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return nil }
            return await loadImageWithOrientation(from: data)
        } catch {
            return nil
        }
    }

    /// Load and parse the JSON sidecar metadata (cached after first load)
    private func loadSidecarMetadata() async -> MediaSidecarMetadata? {
        // Return cached result if already loaded
        let cached = await imageCache.getCachedSidecar()
        if cached.loaded { return cached.metadata }

        // Try URL first, then path-based
        var url: URL?
        if let sidecarURL = sidecarURL {
            url = sidecarURL
        } else if let sidecarPath = sidecarRemotePath {
            url = await buildCompanionRcloneURL(remotePath: sidecarPath)
        }
        guard let url = url else {
            await imageCache.setCachedSidecar(nil)
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        if let headers = await MediaStreamConfiguration.headersAsync(for: url) {
            for (key, value) in headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }
        do {
            let (data, response) = try await ExternalRequestQueue.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else {
                await imageCache.setCachedSidecar(nil)
                return nil
            }
            let metadata = try JSONDecoder().decode(MediaSidecarMetadata.self, from: data)
            await imageCache.setCachedSidecar(metadata)
            return metadata
        } catch {
            await imageCache.setCachedSidecar(nil)
            return nil
        }
    }

    /// Load raw image data (used for animated images to preserve animation)
    private func loadImageData() async -> Data? {
        // Check cache first
        if let cached = await imageCache.getCachedData() {
            return cached
        }

        // Check if load already in progress
        if let existingTask = await imageCache.getDataLoadTask() {
            return try? await existingTask.value
        }

        // Start new load
        let task = Task<Data?, Error> { () -> Data? in
            // Try session URL first
            if let url = getSessionURL() {
                var request = URLRequest(url: url)
                request.timeoutInterval = 30
                if let (data, response) = try? await ExternalRequestQueue.shared.data(for: request),
                   let httpResponse = response as? HTTPURLResponse,
                   httpResponse.statusCode == 200 {
                    await imageCache.setCachedData(data)
                    _animationStorage?.resolve(isAnimated: AnimatedImageHelper.isAnimatedImage(data))
                    return data
                }
            }

            // Fallback to authenticated HTTP
            guard let httpURL = await getRcloneHTTPURL() else { return nil }
            var request = URLRequest(url: httpURL)
            request.timeoutInterval = 30

            if let headers = await MediaStreamConfiguration.headersAsync(for: httpURL) {
                for (key, value) in headers {
                    request.setValue(value, forHTTPHeaderField: key)
                }
            }

            if let (data, response) = try? await ExternalRequestQueue.shared.data(for: request),
               let httpResponse = response as? HTTPURLResponse,
               httpResponse.statusCode == 200 {
                await imageCache.setCachedData(data)
                _animationStorage?.resolve(isAnimated: AnimatedImageHelper.isAnimatedImage(data))
                return data
            }

            return nil
        }

        await imageCache.setDataLoadTask(task)
        let result = try? await task.value
        await imageCache.setDataLoadTask(nil)
        return result
    }

    /// Attempts to load embedded artwork (e.g. album art / cover art) from a video or audio file
    private func loadEmbeddedArtwork() async -> PlatformImage? {
        guard type == .video || type == .audio else { return nil }

        // Resolve the URL to use for AVURLAsset. AVPlayer can't trust our
        // self-signed cert without a resource-loader delegate, so we route
        // its URL through the loopback HTTP listener (same bytes, no TLS).
        let url: URL?
        if let sessionURL = getSessionURL() {
            url = sessionURL
        } else {
            url = await getAVPlayerStreamingURL()
        }
        guard let assetURL = url else { return nil }

        let headers = await MediaStreamConfiguration.headersAsync(for: assetURL)
        let asset = AVURLAsset.makeForRCStream(url: assetURL, options: headers != nil ? ["AVURLAssetHTTPHeaderFieldsKey": headers!] : nil)

        do {
            let metadata = try await asset.load(.commonMetadata)
            let artworkItems = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork)
            if let artworkItem = artworkItems.first, let data = try await artworkItem.load(.dataValue) {
                return PlatformImage(data: data)
            }
        } catch {
            // Artwork extraction failed — fall through to video frame
        }
        return nil
    }

    func loadThumbnail(targetSize: CGFloat) async -> PlatformImage? {
        let thumb = await loadThumbnailUngated(targetSize: targetSize)
        // QA round-5 #4: route VIDEO thumbnails through the video poster
        // gate. Remote videos have no local file handle, so the gate
        // analyzes the rendered poster pixels — but the path is now the
        // explicit video gate, returning a blurred+labeled poster when
        // flagged instead of leaving the video unprotected.
        if type == .video {
            return await SensitiveMediaGuard.shared.gatedGalleryVideoPoster(
                key: sensitiveGateKey, poster: thumb, videoURL: nil)
        }
        return await SensitiveMediaGuard.shared.gatedGalleryImage(
            key: sensitiveGateKey, thumb)
    }

    private func loadThumbnailUngated(targetSize: CGFloat) async -> PlatformImage? {
        // Use companion thumbnail if available
        if let thumbURL = thumbnailURL {
            if let image = await loadImageFromURL(thumbURL) {
                return ThumbnailCache.createThumbnail(from: image, targetSize: targetSize)
            }
        }
        // Use companion thumbnail remote path if available
        if let thumbPath = thumbnailRemotePath, let url = await buildCompanionRcloneURL(remotePath: thumbPath) {
            if let image = await loadImageFromURL(url) {
                return ThumbnailCache.createThumbnail(from: image, targetSize: targetSize)
            }
        }

        if type == .video || type == .audio {
            // Try embedded artwork first (album art / cover art)
            if let artwork = await loadEmbeddedArtwork() {
                return ThumbnailCache.createThumbnail(from: artwork, targetSize: targetSize)
            }
        }

        if type == .video {
            // Use session URL if available
            if let url = getSessionURL() {
                return await ThumbnailCache.createVideoThumbnail(from: url, targetSize: targetSize)
            }

            // Fallback to loopback HTTP URL — AVURLAsset path.
            guard let httpURL = await getAVPlayerStreamingURL() else {
                return nil
            }
            return await ThumbnailCache.createVideoThumbnail(from: httpURL, targetSize: targetSize)
        }

        // For webp/heic/heif: route through loadImageData() to resolve _animationStorage
        // as a side effect, then create a static thumbnail from the downloaded data.
        if _animationStorage != nil {
            guard let data = await loadImageData() else { return nil }
            guard let image = await loadImageWithOrientation(from: data) else { return nil }
            return ThumbnailCache.createThumbnail(from: image, targetSize: targetSize)
        }

        // For images, load from HTTP and create thumbnail
        guard let fullImage = await loadImageFromHTTP() else {
            return nil
        }

        return ThumbnailCache.createThumbnail(from: fullImage, targetSize: targetSize)
    }

    func loadVideoURL() async -> URL? {
        guard type == .video else { return nil }

        // Use session URL if available (works with VLC, no auth needed)
        if let url = getSessionURL() {
            return url
        }

        // AVPlayer-bound — must use HTTP loopback because AVURLAsset can't
        // trust our self-signed cert.
        return await getAVPlayerStreamingURL()
    }

    func loadAnimatedImageData() async -> Data? {
        // For webp/heic/heif with deferred animation check: trigger resolution via
        // loadImageData(), then return data only if resolved as animated.
        if _animationStorage != nil {
            guard let data = await loadImageData() else { return nil }
            // _animationStorage is now resolved; type reflects the actual animation state
            return type == .animatedImage ? data : nil
        }
        // For known animated types (gif, apng)
        guard type == .animatedImage else { return nil }
        return await loadImageData()
    }

    /// Returns a URL that WKWebView can load directly with auth headers injected
    /// at the URLRequest level (proactive Basic Auth, no 401/challenge round-trip needed).
    /// Prefers the session URL (no auth required), then falls back to the RC URL.
    /// For unresolved formats, triggers resolution first via the cached data load.
    func loadAnimatedImageURL() async -> URL? {
        // Trigger lazy resolution for webp/heic/heif if not yet resolved.
        // loadImageData() is cached so this is a cheap cache hit on repeat calls.
        if _animationStorage != nil {
            _ = await loadImageData()
        }
        guard type == .animatedImage else { return nil }
        // Session URL requires no auth; RC URL auth is injected proactively via
        // URLRequest headers in WebViewAnimatedImageController.startAnimating()
        if let sessionURL = getSessionURL() { return sessionURL }
        return await getRcloneHTTPURL()
    }

    func getAnimatedImageDuration() async -> TimeInterval? {
        guard type == .animatedImage else { return nil }

        // Load the image data to calculate actual duration
        guard let data = await loadImageData() else { return 2.0 }

        // Use AnimatedImageHelper to get actual duration from data
        return await AnimatedImageHelper.getAnimatedImageDuration(from: data)
    }

    func getVideoDuration() async -> TimeInterval? {
        guard type == .video else { return nil }

        // Use sidecar duration if available
        if let meta = await loadSidecarMetadata(), let duration = meta.duration {
            return duration
        }

        // Check cache first
        if let cacheKey = diskCacheKey,
           let cached = DiskThumbnailCache.shared.loadMetadata(for: cacheKey),
           let duration = cached.videoDuration {
            return duration
        }

        var duration: TimeInterval?

        // Use session URL if available
        if let url = getSessionURL() {
            duration = await VideoMetadata.getVideoDuration(from: url, headers: nil)
        } else if let httpURL = await getAVPlayerStreamingURL() {
            // AVURLAsset-backed probe — loopback HTTP for the same self-signed
            // cert reason as elsewhere.
            let headers = await MediaStreamConfiguration.headersAsync(for: httpURL)
            duration = await VideoMetadata.getVideoDuration(from: httpURL, headers: headers)
        }

        // Cache the result
        if let cacheKey = diskCacheKey {
            var metadata = DiskThumbnailCache.shared.loadMetadata(for: cacheKey) ?? CachedMediaMetadata()
            metadata.videoDuration = duration ?? estimateVideoDuration()
            DiskThumbnailCache.shared.saveMetadata(metadata, for: cacheKey)
        }

        return duration ?? estimateVideoDuration()
    }

    /// Estimate video duration based on file size
    private func estimateVideoDuration() -> TimeInterval? {
        let ext = (filename as NSString).pathExtension.lowercased()
        let bitrateKbps: Double
        switch ext {
        case "webm":
            bitrateKbps = 1500
        case "mp4", "m4v":
            bitrateKbps = 2000
        case "mov":
            bitrateKbps = 3000
        default:
            bitrateKbps = 2000
        }
        let estimatedSeconds = Double(fileSize) * 8 / (bitrateKbps * 1000)
        return estimatedSeconds > 0 ? estimatedSeconds : nil
    }

    func getShareableItem() async -> Any? {
        // Download the file to a temp location for sharing
        let tempDir = FileManager.default.temporaryDirectory
        let tempURL = tempDir.appendingPathComponent(filename)

        // Remove existing temp file if any
        try? FileManager.default.removeItem(at: tempURL)

        // Try session URL first (no auth needed)
        if let url = getSessionURL() {
            do {
                let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(from: url)
                guard let httpResponse = response as? HTTPURLResponse,
                      httpResponse.statusCode == 200 else {
                    return nil
                }
                try data.write(to: tempURL)
                return tempURL
            } catch {
                print("Failed to download for sharing: \(error)")
            }
        }

        // Fall back to authenticated HTTP
        if let httpURL = await getRcloneHTTPURL() {
            do {
                var request = URLRequest(url: httpURL)
                if let headers = await MediaStreamConfiguration.headersAsync(for: httpURL) {
                    for (key, value) in headers {
                        request.setValue(value, forHTTPHeaderField: key)
                    }
                }
                let (data, response) = try await ExternalRequestQueue.shared.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse,
                      httpResponse.statusCode == 200 else {
                    return nil
                }
                try data.write(to: tempURL)
                return tempURL
            } catch {
                print("Failed to download for sharing: \(error)")
            }
        }

        return nil
    }

    func getCaption() async -> String? {
        // Use sidecar caption if available
        if let meta = await loadSidecarMetadata(), let caption = meta.caption {
            return caption
        }
        let sizeString = formatFileSize(fileSize)
        let date = parseModTime(modTime)
        let dateString = formatDate(date)
        return "\(displayFilename)\n\(dateString)\n\(sizeString)"
    }

    func hasAudioTrack() async -> Bool {
        guard type == .video else { return false }

        // Use sidecar metadata if available
        if let meta = await loadSidecarMetadata(), let hasAudio = meta.hasAudio {
            return hasAudio
        }

        // Check cache first
        if let cacheKey = diskCacheKey,
           let cached = DiskThumbnailCache.shared.loadMetadata(for: cacheKey),
           let hasAudio = cached.hasAudio {
            return hasAudio
        }

        var hasAudio = false

        // Use session URL if available
        if let url = getSessionURL() {
            hasAudio = await GalleryAudioProbe.hasAudioTrack(url: url, headers: nil)
        } else if let httpURL = await getAVPlayerStreamingURL() {
            // AVURLAsset-backed probe → loopback HTTP.
            let headers = await MediaStreamConfiguration.headersAsync(for: httpURL)
            hasAudio = await GalleryAudioProbe.hasAudioTrack(url: httpURL, headers: headers)
        }

        // Cache the result
        if let cacheKey = diskCacheKey {
            var metadata = DiskThumbnailCache.shared.loadMetadata(for: cacheKey) ?? CachedMediaMetadata()
            metadata.hasAudio = hasAudio
            DiskThumbnailCache.shared.saveMetadata(metadata, for: cacheKey)
        }

        return hasAudio
    }
}

// MARK: - Remote File Audio Media Item

/// MediaItem implementation for remote audio files using HTTP streaming via rclone serve
struct RemoteFileAudioMediaItem: MediaItem {
    let id: UUID
    let type: MediaType = .audio
    let filename: String
    /// Display-friendly filename (decoded from base64 if applicable)
    let displayFilename: String
    let fileSize: Int64
    let modTime: String

    /// Session info for the media server (used to construct URLs)
    private let session: MediaServerSession?

    /// Remote name (for fallback when no session)
    let remote: String

    /// Full remote path (for fallback when no session)
    let remotePath: String

    /// Stable cache key based on remote path and modification time
    var diskCacheKey: String? {
        let modDate = parseModTime(modTime)
        return DiskThumbnailCache.shared.cacheKey(for: "\(remote):\(remotePath)", modificationDate: modDate)
    }

    var sourceURL: URL? { nil }

    /// Actor to manage cached data
    private actor DataCache {
        private var cachedData: Data?
        private var cachedArtwork: PlatformImage?
        private var loadTask: Task<Data?, Error>?

        func getCachedData() -> Data? { cachedData }
        func setCachedData(_ data: Data?) { cachedData = data }
        func getCachedArtwork() -> PlatformImage? { cachedArtwork }
        func setCachedArtwork(_ artwork: PlatformImage?) { cachedArtwork = artwork }
        func getLoadTask() -> Task<Data?, Error>? { loadTask }
        func setLoadTask(_ task: Task<Data?, Error>?) { loadTask = task }
    }

    private let dataCache = DataCache()

    init(id: UUID = UUID(), session: MediaServerSession?, remote: String, remotePath: String, filename: String, displayFilename: String? = nil, size: Int64, modTime: String) {
        self.id = id
        self.session = session
        self.remote = remote
        self.remotePath = remotePath
        self.filename = filename
        self.displayFilename = displayFilename ?? filename
        self.fileSize = size
        self.modTime = modTime
    }

    /// Get the URL for this file using the media server session
    private func getSessionURL() -> URL? {
        guard let session = session else { return nil }
        return session.urlForFile(filename)
    }

    /// HTTPS URL for URLSession-based fetches (artwork data, metadata).
    private func getRcloneHTTPURL() async -> URL? {
        let rcUrl = await Rclone.getInstance().getRcUrl()
        return buildRcUrl(base: rcUrl)
    }

    /// HTTPS URL for AVPlayer / AVURLAsset paths. The resource loader
    /// in MediaStream rewrites the loopback HTTPS URL to the sentinel
    /// scheme and proxies fetches through our trusting URLSession.
    private func getAVPlayerStreamingURL() async -> URL? {
        let rcUrl = await Rclone.getInstance().getRcUrl()
        return buildRcUrl(base: rcUrl)
    }

    private func buildRcUrl(base: URL) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let cleanPath = remotePath.hasPrefix("/") ? String(remotePath.dropFirst()) : remotePath
        let encodedPath = cleanPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanPath
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        return components.url
    }

    /// Whole file through the direct range reader, in 2 MB chunks. nil when the
    /// direct route is unavailable or fails, so callers fall back to RC/session.
    private func loadAudioDataDirect() async -> Data? {
        guard await MainActor.run(body: { MediaStreamConfiguration.backgroundAudioEnabled }),
              let reader = MediaStreamConfiguration.directRangeReader,
              let sizer = MediaStreamConfiguration.directSizeProvider,
              let total = try? await sizer(remote, remotePath), total > 0 else { return nil }
        var data = Data()
        data.reserveCapacity(Int(total))
        do {
            while Int64(data.count) < total {
                try Task.checkCancellation()
                let chunk = try await reader(remote, remotePath, Int64(data.count), 2 * 1024 * 1024)
                if chunk.isEmpty { break }
                data.append(chunk)
            }
        } catch {
            return nil
        }
        return Int64(data.count) == total ? data : nil
    }

    /// Download audio data (for extracting artwork and metadata)
    private func loadAudioData() async -> Data? {
        if let cached = await dataCache.getCachedData() {
            return cached
        }

        if let existingTask = await dataCache.getLoadTask() {
            return try? await existingTask.value
        }

        let task = Task<Data?, Error> { () -> Data? in
            // In-process ranged reads first: no RC server, so artwork and metadata
            // still load while the app is backgrounded.
            if let data = await loadAudioDataDirect() {
                await dataCache.setCachedData(data)
                return data
            }

            // Try session URL first
            if let url = getSessionURL() {
                var request = URLRequest(url: url)
                request.timeoutInterval = 60
                if let (data, response) = try? await ExternalRequestQueue.shared.data(for: request),
                   let httpResponse = response as? HTTPURLResponse,
                   httpResponse.statusCode == 200 {
                    await dataCache.setCachedData(data)
                    return data
                }
            }

            // Fallback to authenticated HTTP
            guard let httpURL = await getRcloneHTTPURL() else { return nil }
            var request = URLRequest(url: httpURL)
            request.timeoutInterval = 60

            if let headers = await MediaStreamConfiguration.headersAsync(for: httpURL) {
                for (key, value) in headers {
                    request.setValue(value, forHTTPHeaderField: key)
                }
            }

            if let (data, response) = try? await ExternalRequestQueue.shared.data(for: request),
               let httpResponse = response as? HTTPURLResponse,
               httpResponse.statusCode == 200 {
                await dataCache.setCachedData(data)
                return data
            }

            return nil
        }

        await dataCache.setLoadTask(task)
        let result = try? await task.value
        await dataCache.setLoadTask(nil)
        return result
    }

    /// Embedded artwork read through AVFoundation over the direct reader. AVFoundation asks only for
    /// the tag (a few small ranges), unlike downloading the whole song — which, after every
    /// skip, competed with playback for the same reads and stalled it.
    private func loadArtworkViaDirectAsset() async -> PlatformImage? {
        guard let url = DirectStreamingURL.make(remote: remote, path: remotePath) else { return nil }
        let asset = AVURLAsset.makeForRCStream(url: url)
        guard let items = try? await asset.load(.commonMetadata) else { return nil }
        let art = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork)
        guard let item = art.first, let data = try? await item.load(.dataValue) else { return nil }
        return PlatformImage(data: data)
    }

    private var directRouteActive: Bool {
        get async {
            await MainActor.run { MediaStreamConfiguration.backgroundAudioEnabled && MediaStreamConfiguration.directRangeReader != nil }
        }
    }

    func loadImage() async -> PlatformImage? {
        // Check cached artwork first
        if let cached = await dataCache.getCachedArtwork() {
            return cached
        }

        if await directRouteActive {
            let art = await loadArtworkViaDirectAsset()
            if let art { await dataCache.setCachedArtwork(art) }
            return art
        }

        // Download audio and extract artwork
        guard let data = await loadAudioData() else { return nil }
        let artwork = await extractAudioArtwork(from: data, filename: filename)
        if let artwork = artwork {
            await dataCache.setCachedArtwork(artwork)
        }
        return artwork
    }

    func loadThumbnail(targetSize: CGFloat) async -> PlatformImage? {
        guard let artwork = await loadImage() else {
            return nil
        }
        // Run thumbnail generation at userInitiated priority to avoid priority inversion
        // when UI is waiting for thumbnails while background syncs are running
        return await Task(priority: .userInitiated) {
            ThumbnailCache.createThumbnail(from: artwork, targetSize: targetSize)
        }.value
    }

    func loadVideoURL() async -> URL? { nil }

    func loadAudioURL() async -> URL? {
        // Stream in-process through librclone ranged reads when background audio
        // is allowed: no RC HTTPS server on the path, so it survives backgrounding.
        // (Encrypt-downloads turns background audio off, and that keeps the RC route.)
        if await MainActor.run(body: { MediaStreamConfiguration.backgroundAudioEnabled }),
           let direct = DirectStreamingURL.make(remote: remote, path: remotePath) {
            return direct
        }

        // Use session URL if available
        if let url = getSessionURL() {
            print("[RemoteFileAudioMediaItem] Using session URL: \(url)")
            return url
        }

        // AVPlayer-bound — loopback HTTP because AVURLAsset can't trust our
        // self-signed cert.
        let rcUrl = await getAVPlayerStreamingURL()
        if let rcUrl = rcUrl {
            print("[RemoteFileAudioMediaItem] Generated RC URL: \(rcUrl)")
        } else {
            print("[RemoteFileAudioMediaItem] ❌ Failed to generate RC URL for: \(filename)")
        }
        return rcUrl
    }

    func getAnimatedImageDuration() async -> TimeInterval? { nil }

    func getVideoDuration() async -> TimeInterval? { nil }

    func getAudioDuration() async -> TimeInterval? {
        // Check cache first
        if let cacheKey = diskCacheKey,
           let cached = DiskThumbnailCache.shared.loadMetadata(for: cacheKey),
           let duration = cached.videoDuration { // Reusing videoDuration field for audio
            return duration
        }

        // Get duration from URL
        guard let url = await loadAudioURL() else { return nil }
        let headers = await MediaStreamConfiguration.headersAsync(for: url)
        let asset: AVURLAsset
        if let headers = headers, !headers.isEmpty {
            asset = AVURLAsset.makeForRCStream(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        } else {
            asset = AVURLAsset.makeForRCStream(url: url)
        }

        do {
            let duration = try await asset.load(.duration)
            let seconds = CMTimeGetSeconds(duration)

            // Cache the result
            if let cacheKey = diskCacheKey {
                var metadata = DiskThumbnailCache.shared.loadMetadata(for: cacheKey) ?? CachedMediaMetadata()
                metadata.videoDuration = seconds
                DiskThumbnailCache.shared.saveMetadata(metadata, for: cacheKey)
            }

            return seconds
        } catch {
            return nil
        }
    }

    func getAudioMetadata() async -> AudioMetadata? {
        guard let url = await loadAudioURL() else { return nil }
        let headers = await MediaStreamConfiguration.headersAsync(for: url)
        let asset: AVURLAsset
        if let headers = headers, !headers.isEmpty {
            asset = AVURLAsset.makeForRCStream(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        } else {
            asset = AVURLAsset.makeForRCStream(url: url)
        }

        do {
            let metadata = try await asset.load(.commonMetadata)

            var title: String?
            var artist: String?
            var album: String?

            for item in metadata {
                switch item.commonKey {
                case .commonKeyTitle:
                    title = try? await item.load(.stringValue)
                case .commonKeyArtist:
                    artist = try? await item.load(.stringValue)
                case .commonKeyAlbumName:
                    album = try? await item.load(.stringValue)
                default:
                    break
                }
            }

            if title != nil || artist != nil || album != nil {
                return AudioMetadata(title: title, artist: artist, album: album)
            }
        } catch {
            // Ignore errors
        }

        return nil
    }

    func getShareableItem() async -> Any? {
        // Download to temp for sharing
        guard let data = await loadAudioData() else { return nil }

        let tempDir = FileManager.default.temporaryDirectory
        let tempURL = tempDir.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: tempURL)

        do {
            try data.write(to: tempURL)
            return tempURL
        } catch {
            return nil
        }
    }

    func getCaption() async -> String? {
        // Try metadata-based caption
        if let metadata = await getAudioMetadata() {
            var parts: [String] = []
            if let title = metadata.title { parts.append(title) }
            if let artist = metadata.artist { parts.append(artist) }
            if let album = metadata.album { parts.append(album) }
            if !parts.isEmpty {
                return parts.joined(separator: "\n")
            }
        }

        // Fallback to file info
        let sizeString = formatFileSize(fileSize)
        let date = parseModTime(modTime)
        let dateString = formatDate(date)
        return "\(displayFilename)\n\(dateString)\n\(sizeString)"
    }

    func hasAudioTrack() async -> Bool {
        true // Audio files always have audio
    }
}

// MARK: - Audio Track Probe

/// Whether a video has sound. AVFoundation's answer is final for a file it can
/// read; the web player is asked only about formats it can't. The web player
/// answers "has audio" when it isn't ready in time, so asking it about a silent
/// clip gives a wrong answer on a busy device.
private enum GalleryAudioProbe {
    static func hasAudioTrack(url: URL, headers: [String: String]?) async -> Bool {
        let options = headers.flatMap { $0.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": $0] }
        let asset = AVURLAsset.makeForRCStream(url: url, options: options)
        if let video = try? await asset.loadTracks(withMediaType: .video), !video.isEmpty,
           let audio = try? await asset.loadTracks(withMediaType: .audio) {
            return !audio.isEmpty
        }
        return await VideoMetadata.hasAudioTrack(url: url, headers: headers)
    }
}

// MARK: - Temp Directory Helper

private func getMediaStreamTempDirectory() -> URL? {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("MediaStreamCache")

    if !FileManager.default.fileExists(atPath: tempDir.path) {
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            print("Failed to create MediaStream temp directory: \(error)")
            return nil
        }
    }

    // Clean up old files (older than 1 hour)
    cleanupOldCacheFiles(in: tempDir, olderThan: 3600)

    return tempDir
}

private func cleanupOldCacheFiles(in directory: URL, olderThan seconds: TimeInterval) {
    let fileManager = FileManager.default
    let cutoffDate = Date().addingTimeInterval(-seconds)

    guard let files = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) else {
        return
    }

    for file in files {
        guard let attributes = try? fileManager.attributesOfItem(atPath: file.path),
              let modDate = attributes[.modificationDate] as? Date else {
            continue
        }

        if modDate < cutoffDate {
            try? fileManager.removeItem(at: file)
        }
    }
}


// MARK: - Media Gallery Window Support

/// Target for opening a media gallery window (macOS) or ephemeral sheet (iOS).
/// Conforms to Hashable and Codable for use with WindowGroup.
struct MediaGalleryTarget: Hashable, Codable, Identifiable {
    let id: UUID
    let isRemote: Bool
    let remoteName: String?
    let remotePath: String?           // Folder path for remote
    let localFolderPath: String?      // Folder path for local (URL.path)
    let initialFileName: String?      // File to start on (optional)
    let windowTitle: String
    /// Sort order from remote files view — "name", "date", or "size" (optional for backward compat)
    let sortOrderRaw: String?
    /// Sort direction from remote files view (optional for backward compat)
    let sortAscending: Bool?
    /// Whether to decode base64-encoded filenames for display
    let decodeBase64Names: Bool?
    /// If set, the gallery is scoped to *exactly* these filenames in this
    /// exact order — used so opening the gallery from a search-filtered or
    /// custom-sorted files view shows the same items in the same order
    /// the user was looking at. When nil, the gallery loads the full
    /// folder and falls back to `sortOrderRaw` / `sortAscending`.
    /// File names are matched case-sensitively against the loaded folder
    /// (after `decodeBase64Names` if applicable).
    let orderedFileNames: [String]?

    /// Pre-resolved file list for the cross-folder case (search results).
    /// `MediaGalleryWindowView`'s loader normally re-lists a single folder
    /// from the rclone RC; that doesn't work for a search whose hits live
    /// across many folders, so when this is set the loader skips the
    /// directory listing and feeds these entries straight into MediaItem
    /// construction. Order is preserved.
    let prebuiltEntries: [GalleryEntry]?

    /// Optional filesystem path to remove when the gallery window closes.
    /// Used by CBZ / CBT (and other ad-hoc archive extracts) so the
    /// expanded pages don't linger in the temp cache after viewing.
    /// Removed in `MediaGalleryWindowView.onDisappear`. Safe to leave nil.
    let cleanupPath: String?

    /// Optional handle into `ComicSessionRegistry`. When set, the gallery
    /// loader builds `EncryptedComicPageMediaItem` instances using the
    /// registered session key + page list, instead of enumerating files
    /// from `localFolderPath`. The session is unregistered when the
    /// gallery closes.
    let comicSessionID: UUID?

    /// Stable cross-device identity of the SOURCE comic archive (not the
    /// per-session extract folder). Used by `PlaybackPositionStore` to
    /// persist the current page across devices via iCloud KVS. For local
    /// comic files, remote is `"local"` and path is the file URL's
    /// `.path`. For remote comic archives, remote is the rclone remote
    /// name and path is the file's remote-relative path. Both nil for
    /// non-comic galleries.
    let comicSourceRemote: String?
    let comicSourcePath: String?

    /// Lightweight Codable+Hashable mirror of the file fields the gallery
    /// needs. Defined here (not as `RemoteFile`) so the target stays
    /// `Hashable` for `WindowGroup`'s `value:` requirement.
    struct GalleryEntry: Hashable, Codable, Sendable {
        let path: String
        let name: String
        let size: Int64
        let modTime: String
        let mimeType: String
    }

    /// Build a MediaGalleryTarget directly from a freshly-extracted
    /// `ComicSession`. Convenience wrapper used by the iOS/macOS comic
    /// open paths (RemoteFilesView/LocalFilesView). tvOS skips this and
    /// drives `TVComicGalleryView` straight from the ComicSession.
    static func forComic(_ session: ComicSession) -> MediaGalleryTarget {
        MediaGalleryTarget.local(
            folderPath: session.folderURL.path,
            title: session.title,
            initialFile: session.pages.first,
            orderedFileNames: session.pages,
            cleanupPath: session.cleanupPath,
            comicSessionID: session.sessionID,
            comicSourceRemote: session.sourceRemote,
            comicSourcePath: session.sourcePath
        )
    }

    /// Create a target for a local folder
    static func local(folderPath: String, title: String, initialFile: String? = nil, orderedFileNames: [String]? = nil, cleanupPath: String? = nil, comicSessionID: UUID? = nil, comicSourceRemote: String? = nil, comicSourcePath: String? = nil) -> MediaGalleryTarget {
        MediaGalleryTarget(
            id: UUID(),
            isRemote: false,
            remoteName: nil,
            remotePath: nil,
            localFolderPath: folderPath,
            initialFileName: initialFile,
            windowTitle: title.isEmpty ? "Media Gallery" : title,
            sortOrderRaw: nil,
            sortAscending: nil,
            decodeBase64Names: nil,
            orderedFileNames: orderedFileNames,
            prebuiltEntries: nil,
            cleanupPath: cleanupPath,
            comicSessionID: comicSessionID,
            comicSourceRemote: comicSourceRemote,
            comicSourcePath: comicSourcePath
        )
    }

    /// Create a target for a remote folder
    static func remote(name: String, path: String, title: String, initialFile: String? = nil, sortOrderRaw: String? = nil, sortAscending: Bool? = nil, decodeBase64Names: Bool = false, orderedFileNames: [String]? = nil) -> MediaGalleryTarget {
        MediaGalleryTarget(
            id: UUID(),
            isRemote: true,
            remoteName: name,
            remotePath: path,
            localFolderPath: nil,
            initialFileName: initialFile,
            windowTitle: title.isEmpty ? "Media Gallery" : title,
            sortOrderRaw: sortOrderRaw,
            sortAscending: sortAscending,
            decodeBase64Names: decodeBase64Names,
            orderedFileNames: orderedFileNames,
            prebuiltEntries: nil,
            cleanupPath: nil,
            comicSessionID: nil,
            comicSourceRemote: nil,
            comicSourcePath: nil
        )
    }

    /// Cross-folder remote target — used for search results whose hits
    /// live in different parent folders. The window loader skips its
    /// `RemoteFiles.load(folder:)` call and consumes `prebuiltEntries`
    /// directly so the order and full paths come through unchanged.
    static func remoteSearch(name: String, title: String, initialFile: String?, decodeBase64Names: Bool, entries: [GalleryEntry]) -> MediaGalleryTarget {
        MediaGalleryTarget(
            id: UUID(),
            isRemote: true,
            remoteName: name,
            remotePath: nil,
            localFolderPath: nil,
            initialFileName: initialFile,
            windowTitle: title.isEmpty ? "Media Gallery" : title,
            sortOrderRaw: nil,
            sortAscending: nil,
            decodeBase64Names: decodeBase64Names,
            orderedFileNames: nil,
            prebuiltEntries: entries,
            cleanupPath: nil,
            comicSessionID: nil,
            comicSourceRemote: nil,
            comicSourcePath: nil
        )
    }
}

/// Self-contained view for displaying a media gallery in its own window (macOS) or sheet (iOS).
/// Loads files based on target folder and manages its own state.
struct MediaGalleryWindowView: View {
    let target: MediaGalleryTarget
    /// Optional callback invoked when the gallery requests dismissal from within
    /// (e.g. iOS sheet close button). On macOS the user closes via window controls.
    var onDismiss: (() -> Void)? = nil

    @State private var mediaItems: [any MediaItem] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var mediaServerSession: MediaServerSession?
    @State private var initialSlideshowIndex: Int? = nil

    // PER-ITEM REVEAL (build-854 #1): the gallery/slideshow renders a baked
    // blurred bitmap for sensitive items (we can't put a button INSIDE the
    // MediaStream slideshow), so this overlay provides the "Show Anyway"
    // reveal for a VERIFIED-18+ user. It reveals the current item's gate key
    // and rebuilds the item list with fresh identities so MediaStream
    // re-requests loadImage() and gets the now-unblurred bitmap. Minors /
    // undetermined users never see the button (canRevealSensitiveContent is
    // false) and reveal(_:) refuses them even if it were tapped.
    @State private var currentIndex: Int = 0
    @ObservedObject private var sensitiveGuard = SensitiveMediaGuard.shared
    /// Drives the per-item "Verify Age to Reveal" affordance (build 861): an
    /// UNVERIFIED-but-VERIFIABLE adult could previously get a baked-blur gallery
    /// item with NO reveal AND NO verify button (the reported dead-end). This
    /// surfaces the Declared Age Range request right on the slideshow; on a
    /// verified-18+ result the whole session reveals (revealAll) like Settings.
    @State private var isRequestingVerification = false
    @State private var showVerificationFeedback = false

    var body: some View {
        // A gallery of one remote's files; a local one has no remote name.
        RemoteLockdownGate(remote: target.remoteName ?? "", onClose: onDismiss) {
            unlockedBody
        }
    }

    @ViewBuilder
    private var unlockedBody: some View {
        Group {
            if isLoading {
                VStack(spacing: 16) {
                    ProgressView()
                        .scaleEffect(1.5)
                    Text("Loading media files...")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = errorMessage {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 48))
                        .foregroundColor(.orange)
                    Text(error)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if mediaItems.isEmpty {
                VStack(spacing: 16) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text("No media files found")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MediaGalleryFullView(
                    mediaItems: mediaItems,
                    configuration: MediaGalleryConfiguration(
                        slideshowDuration: 5.0,
                        onVRProjectionChange: { mediaItem, projection in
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
                            for (i, item) in mediaItems.enumerated() {
                                if item.type == .video,
                                   let remoteItem = item as? RemoteFileMediaItem,
                                   let saved = VRProjectionStore.load(remote: remoteItem.remote, path: remoteItem.remotePath) {
                                    overrides[i] = saved
                                }
                            }
                            return overrides
                        }(),
                        // OVERLAY-not-baked (build 862).
                        sensitiveOverlay: SensitiveMediaGuard.shared.sharedOverlayController()
                    ),
                    initialSlideshowIndex: initialSlideshowIndex,
                    onDismiss: {
                        // macOS: window close handled by user. iOS: forward to ephemeral presenter.
                        // Also broadcast a pause — closing the player counts as
                        // "navigated away from playing item" for every ZoomableMediaView.
                        NotificationCenter.default.post(
                            name: MediaPlaybackService.externalPauseNotification,
                            object: nil
                        )
                        onDismiss?()
                    },
                    onIndexChange: { newIndex in
                        // Broadcast a pause so every ZoomableMediaView whose AVPlayer
                        // (or WebView controller) is currently playing stops itself.
                        // We avoid mutating MediaPlaybackService's @Published state
                        // here — that would trigger SwiftUI re-renders across the
                        // gallery and lock the app up.
                        NotificationCenter.default.post(
                            name: MediaPlaybackService.externalPauseNotification,
                            object: nil
                        )
                        // Comic bookmark: persist the current page so it
                        // resumes on next open across devices via iCloud
                        // KVS. Only fires for comic galleries
                        // (comicSessionID + comicSource* set by
                        // CBZGalleryOpener); plain media galleries skip.
                        if let cRemote = target.comicSourceRemote,
                           let cPath = target.comicSourcePath {
                            PlaybackPositionStore.saveComicPage(
                                remote: cRemote, path: cPath, page: newIndex
                            )
                        }
                        currentIndex = newIndex
                    }
                )
                .overlay(alignment: .bottom) { sensitiveRevealBar }
                .overlay(alignment: .bottom) { sensitiveVerifyAgeBar }
            }
        }
        .alert("Age Verification", isPresented: $showVerificationFeedback) {
            Button("OK") { sensitiveGuard.clearVerificationOutcome() }
        } message: {
            Text(sensitiveGuard.verificationFeedbackMessage ?? "")
        }
        // A successful verification flips the whole session's reveal capability
        // on (like Settings "Verify Age"): rebuild every item with a fresh
        // identity so MediaStream re-pulls the now-unblurred bitmaps.
        .onChange(of: sensitiveGuard.ageStatus) { _, status in
            guard status == .adultVerified else { return }
            sensitiveGuard.revealAll()
            mediaItems = mediaItems.map { rebuiltItem($0) }
        }
        // GALLERY BULK-BLOCK (shared MediaStream policy): when a non-trivial
        // fraction of the open gallery is sensitive, cover the WHOLE gallery
        // with ONE block; a verified adult's single "Reveal All" bulk-reveals
        // every item (revealAll). Minors never get bulk reveal. Identical
        // behavior to Ari's gallery bulk-block.
        .sensitiveSurfaceBlock(
            blockKey: galleryBulkBlockKey,
            policy: sensitiveGuard,
            flaggedSensitive: galleryShouldBulkBlock
        )
        // PERSISTENT DONE OVER THE BULK COVER (build 870): the full-screen
        // `sensitiveSurfaceBlock` above has a "Reveal All" but NO dismiss and
        // it covers MediaGalleryFullView's own close bar — trapping the user
        // (the reported bug). This Done is layered AFTER the block so it draws
        // ABOVE the cover and is never auto-hidden; it fires the SAME
        // `onDismiss` the gallery's close button uses. Only shown while the
        // cover is actually shielding (reveal-gating preserved: Done dismisses,
        // it never reveals). es.guards.gallery-cover-dismiss.
        .overlay(alignment: .topTrailing) { bulkCoverDoneButton }
        .navigationTitle(target.windowTitle)
        .onChange(of: sensitiveGuard.revealedAllInSession) { _, revealedAll in
            // A verified adult's bulk "Reveal All" reveals every key — rebuild
            // every item with a fresh identity so MediaStream's per-item image
            // cache misses and re-pulls the now-unblurred bitmaps.
            guard revealedAll else { return }
            mediaItems = mediaItems.map { rebuiltItem($0) }
        }
        .task {
            await loadFiles()
        }
        .onDisappear {
            // Stop any in-flight playback when the window goes away. Covers
            // both the SwiftUI dismiss path and the macOS red-X close (which
            // doesn't fire `onDismiss`). Cached + background-audio-enabled
            // items will have already opted out of pause via the listener
            // gating — see `MediaStreamConfiguration.backgroundAudioEnabled`.
            NotificationCenter.default.post(
                name: MediaPlaybackService.externalPauseNotification,
                object: nil
            )
            // Clean up media server session when window closes
            if let session = mediaServerSession {
                Task {
                    await MediaServerManager.shared.stopSession(session)
                    print("📺 Media server session stopped after gallery window closed")
                }
            }
            // Comic-archive cleanup — wipe the extracted pages folder for
            // CBZ/CBT/CB7/CBR galleries so the temp cache doesn't
            // accumulate, and drop the session key from memory so the
            // ciphertext that may have leaked into a memory dump is
            // unrecoverable. Runs off the main thread because rm -r on a
            // folder of images can hit the disk hard and we don't want
            // to block the close.
            let cleanupPath = target.cleanupPath
            let sessionID = target.comicSessionID
            if cleanupPath != nil || sessionID != nil {
                Task.detached(priority: .utility) {
                    if let sessionID = sessionID {
                        ComicSessionRegistry.shared.unregister(sessionID)
                        print("🔐 Unregistered comic session \(sessionID)")
                    }
                    if let cleanupPath = cleanupPath {
                        let url = URL(fileURLWithPath: cleanupPath)
                        do {
                            try FileManager.default.removeItem(at: url)
                            print("🧹 Cleaned up extracted comic folder: \(cleanupPath)")
                        } catch {
                            print("⚠️ Failed to clean up \(cleanupPath): \(error)")
                        }
                    }
                }
            }
        }
    }

    /// Gate key of the item currently on screen, when it participates in
    /// the sensitive-content guard.
    private var currentGateKey: String? {
        guard mediaItems.indices.contains(currentIndex) else { return nil }
        return (mediaItems[currentIndex] as? SensitiveGatedMediaItem)?.sensitiveGateKey
    }

    /// Stable bulk-block key for this open gallery (distinct namespace so the
    /// bulk reveal doesn't collide with per-item gate keys).
    private var galleryBulkBlockKey: String {
        "gallery-bulk:\(target.windowTitle)"
    }

    /// True when enough of the open gallery's items have ALREADY analyzed
    /// sensitive to warrant ONE bulk block instead of per-item shields (shared
    /// SensitiveBulkPolicy threshold). Cache-read only — never triggers
    /// analysis; flips on as items are analyzed during scroll/slideshow.
    private var galleryShouldBulkBlock: Bool {
        guard sensitiveGuard.isGuardActive else { return false }
        let keys = mediaItems.compactMap { ($0 as? SensitiveGatedMediaItem)?.sensitiveGateKey }
        guard !keys.isEmpty else { return false }
        let sensitiveCount = keys.filter { sensitiveGuard.anySensitive(in: [$0]) }.count
        return SensitiveBulkPolicy.shouldBulkBlock(sensitiveCount: sensitiveCount,
                                                   totalCount: keys.count)
    }

    /// True while the full-screen bulk `sensitiveSurfaceBlock` is actively
    /// covering this gallery (flagged + not yet bulk-revealed). The persistent
    /// Done shows ONLY then, so it sits over the otherwise-undismissable cover.
    private var bulkCoverIsShielding: Bool {
        sensitiveGuard.isGuardActive
            && galleryShouldBulkBlock
            && !sensitiveGuard.isRevealed(galleryBulkBlockKey)
    }

    @ViewBuilder
    private var bulkCoverDoneButton: some View {
        if bulkCoverIsShielding {
            Button {
                NotificationCenter.default.post(
                    name: MediaPlaybackService.externalPauseNotification,
                    object: nil
                )
                onDismiss?()
            } label: {
                Text("Done")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.35), lineWidth: 1))
            }
            .padding(.top, 8)
            .padding(.trailing, 16)
            .accessibilityIdentifier("sensitiveCoverDoneButton")
            .accessibilityLabel("Done")
            .accessibilityHint("Closes the gallery")
        }
    }

    /// True when the current item is shielded (flagged sensitive and not yet
    /// revealed) AND the viewer is a verified adult who may reveal it.
    private var currentItemCanReveal: Bool {
        guard sensitiveGuard.isGuardActive, sensitiveGuard.canRevealSensitiveContent,
              let key = currentGateKey, !sensitiveGuard.isRevealed(key) else { return false }
        // Only offer reveal when this item actually has (or fails) a
        // sensitive verdict — safe items are never shielded.
        switch sensitiveGuard.verdicts[key] {
        case .sensitive: return true
        case .safe:      return false
        case .analysisFailed: return true // failed-closed item is shielded too
        case .none:      return false // not yet analyzed → no stale button
        }
    }

    /// "Show Anyway" affordance for the gallery/slideshow (build-854 #1).
    /// Verified adults only; reveals the current item and rebuilds the item
    /// list with fresh identities so MediaStream re-pulls the now-unblurred
    /// bitmap (its per-item ImageCache is keyed to the item's UUID).
    @ViewBuilder
    private var sensitiveRevealBar: some View {
        if currentItemCanReveal {
            Button {
                revealCurrentItem()
            } label: {
                Label("Show Anyway", systemImage: "eye.fill")
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 40)
            .transition(.opacity)
            .accessibilityIdentifier("gallery-show-anyway")
        }
    }

    private func revealCurrentItem() {
        guard let key = currentGateKey else { return }
        sensitiveGuard.reveal(key)
        guard sensitiveGuard.isRevealed(key) else { return } // refused (non-adult)
        // Rebuild items with fresh UUIDs so the slideshow's per-item image
        // cache misses and re-requests loadImage() — which now returns the
        // real bitmap because the key is revealed.
        mediaItems = mediaItems.map { rebuiltItem($0) }
    }

    /// True when the current item is shielded AND the viewer is an UNVERIFIED
    /// adult whose age is undetermined and who CAN run the Declared Age Range
    /// request — the case that previously dead-ended with no affordance.
    private var currentItemCanVerifyAge: Bool {
        guard sensitiveGuard.isGuardActive,
              sensitiveGuard.canRequestAgeVerificationFromShield,
              let key = currentGateKey, !sensitiveGuard.isRevealed(key) else { return false }
        switch sensitiveGuard.verdicts[key] {
        case .sensitive, .analysisFailed: return true
        case .safe, .none:                return false
        }
    }

    /// True for an adult who CANNOT use the in-gallery Declared Age Range
    /// request (verifier unavailable — macOS / pre-26.2) yet is still
    /// undetermined: rather than a silent dead-end blur, point them at the
    /// Settings verification path. Never takes the user's word for their age.
    private var currentItemNeedsSettingsVerify: Bool {
        guard sensitiveGuard.isGuardActive,
              !sensitiveGuard.canRevealSensitiveContent,
              sensitiveGuard.ageStatus == .undetermined,
              !sensitiveGuard.isAgeVerifierAvailable,
              let key = currentGateKey, !sensitiveGuard.isRevealed(key) else { return false }
        switch sensitiveGuard.verdicts[key] {
        case .sensitive, .analysisFailed: return true
        case .safe, .none:                return false
        }
    }

    /// "Verify Age to Reveal" affordance for the gallery/slideshow (build 861).
    /// Runs the SAME Declared Age Range request the Settings "Verify Age (18+)"
    /// row uses; a verified-18+ result reveals the session (handled by the
    /// ageStatus onChange above). Undetermined-but-verifiable adults only.
    /// When the verifier is unavailable, falls back to a Settings affordance —
    /// an adult is never left with a blur and zero way through.
    @ViewBuilder
    private var sensitiveVerifyAgeBar: some View {
        if currentItemCanVerifyAge {
            Button {
                requestVerificationForGallery()
            } label: {
                Group {
                    if isRequestingVerification {
                        ProgressView()
                    } else {
                        Label("Verify Age to Reveal", systemImage: "person.badge.shield.checkmark")
                    }
                }
                .font(.callout.weight(.semibold))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isRequestingVerification)
            .padding(.bottom, 40)
            .transition(.opacity)
            .accessibilityIdentifier("gallery-verify-age")
        } else if currentItemNeedsSettingsVerify {
            VStack(spacing: 4) {
                Label("Verify your age in Settings to reveal", systemImage: "person.badge.shield.checkmark")
                    .font(.callout.weight(.semibold))
                Text("Settings › Sensitive Content › Verify Age (18+)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.bottom, 40)
            .transition(.opacity)
            .accessibilityIdentifier("gallery-verify-in-settings")
        }
    }

    private func requestVerificationForGallery() {
        guard !isRequestingVerification else { return }
        isRequestingVerification = true
        Task { @MainActor in
            let verified = await sensitiveGuard.requestAdultVerification()
            isRequestingVerification = false
            if !verified {
                showVerificationFeedback = sensitiveGuard.verificationFeedbackMessage != nil
            } else {
                sensitiveGuard.clearVerificationOutcome()
                // The ageStatus onChange handler reveals the session + rebuilds.
            }
        }
    }

    /// Re-instantiate a media item with a new identity to bust MediaStream's
    /// per-item cache; non-gated types are returned unchanged.
    private func rebuiltItem(_ item: any MediaItem) -> any MediaItem {
        if let remote = item as? RemoteFileMediaItem {
            return RemoteFileMediaItem(
                session: mediaServerSession, remote: remote.remote, remotePath: remote.remotePath,
                filename: remote.filename, displayFilename: remote.displayFilename,
                size: remote.fileSize, modTime: remote.modTime,
                thumbnailURL: remote.thumbnailURL, sidecarURL: remote.sidecarURL,
                thumbnailRemotePath: remote.thumbnailRemotePath,
                sidecarRemotePath: remote.sidecarRemotePath,
                vrProjection: remote.vrProjection
            )
        }
        if let local = item as? LocalFileMediaItem {
            return LocalFileMediaItem(
                url: local.url, filename: local.filename,
                size: local.fileSize, modificationDate: local.modificationDate
            )
        }
        return item
    }

    private func loadFiles() async {
        if target.isRemote {
            await loadRemoteFiles()
        } else {
            await loadLocalFiles()
        }
    }

    private func loadLocalFiles() async {
        // Encrypted-comic branch: pages on disk are AES-GCM ciphertext, so
        // we can't enumerate the folder with NSImage(contentsOfFile:). Pull
        // the page list + session key from the registry instead and build
        // EncryptedComicPageMediaItems that decrypt on demand.
        if let sessionID = target.comicSessionID,
           let session = ComicSessionRegistry.shared.session(for: sessionID) {
            let items: [any MediaItem] = session.pages.map { page in
                EncryptedComicPageMediaItem(
                    encryptedURL: page.encryptedURL,
                    filename: page.displayFilename,
                    sessionKey: session.key
                )
            }

            // Resume from saved page when we have one. The saved bookmark
            // follows the SOURCE archive (remote+path), not the per-open
            // temp folder, so it survives across devices via iCloud KVS.
            // Special-case: if the saved page is the last page, start at
            // page 0 instead — the user reached the end last time and
            // probably wants to re-read from the beginning rather than
            // get stuck at the back cover.
            var startIndex: Int? = nil
            if let comicRemote = target.comicSourceRemote,
               let comicPath = target.comicSourcePath,
               let savedPage = PlaybackPositionStore.loadComicPage(remote: comicRemote, path: comicPath) {
                let lastIndex = max(0, session.pages.count - 1)
                if savedPage >= 0 && savedPage < session.pages.count && savedPage != lastIndex {
                    startIndex = savedPage
                }
            }
            // Fallback: honour explicit initialFileName if provided (e.g.
            // tapping a specific page from another surface). The saved
            // bookmark wins over this because it represents the user's
            // most recent intent.
            if startIndex == nil, let initialFile = target.initialFileName {
                startIndex = session.pages.firstIndex(where: { $0.displayFilename == initialFile })
            }
            await MainActor.run {
                mediaItems = items
                initialSlideshowIndex = startIndex
                isLoading = false
            }
            return
        }

        guard let folderPath = target.localFolderPath else {
            await MainActor.run {
                errorMessage = String(localized: "Invalid folder path")
                isLoading = false
            }
            return
        }

        let folderURL = URL(fileURLWithPath: folderPath)
        let fileManager = FileManager.default

        do {
            let contents = try fileManager.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )

            var localFiles: [(url: URL, name: String, size: Int64, modDate: Date)] = []

            for url in contents {
                let resourceValues = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                let isDirectory = resourceValues.isDirectory ?? false

                if !isDirectory && isMediaFile(url.lastPathComponent) {
                    let size = Int64(resourceValues.fileSize ?? 0)
                    let modDate = resourceValues.contentModificationDate ?? Date.distantPast
                    localFiles.append((url, url.lastPathComponent, size, modDate))
                }
            }

            if let ordered = target.orderedFileNames, !ordered.isEmpty {
                // Mirror the calling files view exactly — restrict to the
                // listed names in the listed order.
                let allow = Set(ordered)
                let restricted = localFiles.filter { allow.contains($0.name) }
                if restricted.isEmpty && !localFiles.isEmpty {
                    // Same fallback as the remote loader — orderedFileNames
                    // didn't match anything in this folder (most likely a
                    // recursive-search list with matches in subfolders),
                    // so show the full folder rather than nothing.
                    localFiles.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                } else {
                    localFiles = restricted
                    // First-occurrence wins so duplicate filenames in the
                    // ordered list don't trap. Same reason as the remote
                    // path above.
                    var priority: [String: Int] = [:]
                    for (i, name) in ordered.enumerated() where priority[name] == nil {
                        priority[name] = i
                    }
                    localFiles.sort {
                        (priority[$0.name] ?? Int.max) < (priority[$1.name] ?? Int.max)
                    }
                }
            } else {
                localFiles.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }

            let items: [any MediaItem] = localFiles.map { file in
                if isAudioFile(file.name) {
                    return LocalFileAudioMediaItem(
                        url: file.url,
                        filename: file.name,
                        size: file.size,
                        modificationDate: file.modDate
                    )
                } else {
                    return LocalFileMediaItem(
                        url: file.url,
                        filename: file.name,
                        size: file.size,
                        modificationDate: file.modDate
                    )
                }
            }

            // Find initial index if initialFileName is specified
            var foundIndex: Int? = nil
            if let initialFile = target.initialFileName {
                foundIndex = localFiles.firstIndex(where: { $0.name == initialFile })
            }

            await MainActor.run {
                mediaItems = items
                initialSlideshowIndex = foundIndex
                isLoading = false
            }
        } catch {
            await MainActor.run {
                errorMessage = String(localized: "Failed to load files: \(error.localizedDescription)")
                isLoading = false
            }
        }
    }

    private func loadRemoteFiles() async {
        guard let remoteName = target.remoteName else {
            await MainActor.run {
                errorMessage = String(localized: "Invalid remote configuration")
                isLoading = false
            }
            return
        }

        // Use RC server URL with basic auth instead of starting separate HTTP servers
        let session: MediaServerSession? = nil
        print("📺 Using RC server for macOS gallery window (basic auth)")

        await MainActor.run {
            mediaServerSession = session
        }

        // Cross-folder search-result branch: feed the prebuilt entries
        // straight into MediaItem construction so we don't try to list a
        // single folder. Order mirrors the array, sidecar resolution is
        // skipped (search hits are already final).
        if let prebuilt = target.prebuiltEntries, !prebuilt.isEmpty {
            let shouldDecode = target.decodeBase64Names ?? false
            let items: [any MediaItem] = prebuilt.compactMap { entry in
                guard isMediaFile(entry.name) else { return nil }
                let dispName = shouldDecode
                    ? Base64FileNameHelper.displayName(for: entry.name, isDir: false)
                    : entry.name
                if isAudioFile(entry.name) {
                    return RemoteFileAudioMediaItem(
                        session: session,
                        remote: remoteName,
                        remotePath: entry.path,
                        filename: entry.name,
                        displayFilename: dispName,
                        size: entry.size,
                        modTime: entry.modTime
                    )
                }
                let vr: VRProjection? = isVideoFile(entry.name)
                    ? VRFilenameDetector.detect(filename: entry.name)
                    : nil
                return RemoteFileMediaItem(
                    session: session,
                    remote: remoteName,
                    remotePath: entry.path,
                    filename: entry.name,
                    displayFilename: dispName,
                    size: entry.size,
                    modTime: entry.modTime,
                    vrProjection: vr
                )
            }
            await MainActor.run {
                if let initialFile = target.initialFileName {
                    initialSlideshowIndex = items.firstIndex(where: {
                        if let r = $0 as? RemoteFileMediaItem { return r.filename == initialFile }
                        if let a = $0 as? RemoteFileAudioMediaItem { return a.filename == initialFile }
                        return false
                    })
                }
                mediaItems = items
                isLoading = false
            }
            return
        }
        guard let remotePath = target.remotePath else {
            await MainActor.run {
                errorMessage = String(localized: "Invalid remote configuration")
                isLoading = false
            }
            return
        }

        // List files from remote using callback-based API
        let pathURL = URL.remotePath(remotePath)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            RemoteFiles.load(remote: remoteName, path: pathURL) { error, files in
                DispatchQueue.main.async {
                    if let error = error {
                        self.errorMessage = String(localized: "Failed to load remote files: \(error.localizedDescription)")
                        self.isLoading = false
                        continuation.resume()
                        return
                    }

                    // Filter to media files only.
                    let allMediaFiles = files.filter { !$0.isDir && isMediaFile($0.name) }
                    var mediaFiles = allMediaFiles

                    if let ordered = self.target.orderedFileNames, !ordered.isEmpty {
                        // The caller (RemoteFilesView) already applied search
                        // + sort. Restrict to that exact set in that exact
                        // order — sortOrderRaw is ignored so the gallery
                        // mirrors the visible list 1:1.
                        let allow = Set(ordered)
                        let restricted = allMediaFiles.filter { allow.contains($0.name) }

                        // Safety fallback: if `orderedFileNames` was provided
                        // but produces an empty result (e.g. it came from a
                        // recursive search whose matches live in deeper
                        // folders, so they don't appear in this folder's
                        // listing), fall back to the full folder media list
                        // so the gallery has something to show. Better an
                        // unfiltered view than a blank "No media files
                        // found" screen.
                        if restricted.isEmpty && !allMediaFiles.isEmpty {
                            print("🎬 orderedFileNames produced 0 of \(allMediaFiles.count) media files in this folder — falling back to full folder listing")
                            mediaFiles = allMediaFiles
                            // Apply the caller's sort (or default by name) so
                            // we still match SOMETHING the user expects.
                            let ascending = self.target.sortAscending ?? true
                            switch self.target.sortOrderRaw ?? "name" {
                            case "date":
                                mediaFiles.sort {
                                    let d1 = parseModTime($0.modTime)
                                    let d2 = parseModTime($1.modTime)
                                    return ascending ? d1 < d2 : d1 > d2
                                }
                            case "size":
                                mediaFiles.sort { ascending ? $0.size < $1.size : $0.size > $1.size }
                            default:
                                mediaFiles.sort {
                                    let cmp = $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                                    return ascending ? cmp : !cmp
                                }
                            }
                        } else {
                            mediaFiles = restricted
                            // Search results can include the same filename
                            // multiple times (matches in different folders),
                            // so `uniqueKeysWithValues:` would trap. Keep
                            // the first index for each name — that matches
                            // the visible order the user is looking at.
                            var priority: [String: Int] = [:]
                            for (i, name) in ordered.enumerated() where priority[name] == nil {
                                priority[name] = i
                            }
                            mediaFiles.sort {
                                (priority[$0.name] ?? Int.max) < (priority[$1.name] ?? Int.max)
                            }
                        }
                    } else {
                        let ascending = self.target.sortAscending ?? true
                        switch self.target.sortOrderRaw ?? "name" {
                        case "date":
                            mediaFiles.sort {
                                let d1 = parseModTime($0.modTime)
                                let d2 = parseModTime($1.modTime)
                                return ascending ? d1 < d2 : d1 > d2
                            }
                        case "size":
                            mediaFiles.sort { ascending ? $0.size < $1.size : $0.size > $1.size }
                        default: // "name"
                            mediaFiles.sort {
                                let cmp = $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                                return ascending ? cmp : !cmp
                            }
                        }
                    }

                    // Run sidecar resolver on all files in the folder
                    let allFilenames = files.filter { !$0.isDir }.map { $0.name }
                    let pairings = MediaSidecarResolver.resolve(filenames: allFilenames)

                    // Re-filter media files excluding companion files
                    mediaFiles = mediaFiles.filter { !(pairings[$0.name]?.isCompanionFile ?? false) }

                    let shouldDecode = self.target.decodeBase64Names ?? false
                    let items: [any MediaItem] = mediaFiles.map { file in
                        let dispName = shouldDecode ? file.decodedDisplayName : file.name
                        let pairing = pairings[file.name]

                        if isAudioFile(file.name) {
                            return RemoteFileAudioMediaItem(
                                session: session,
                                remote: remoteName,
                                remotePath: file.path,
                                filename: file.name,
                                displayFilename: dispName,
                                size: file.size,
                                modTime: file.modTime
                            )
                        } else {
                            let ext = (file.name as NSString).pathExtension.lowercased()
                            let confirmedAnimated = ["webp", "heic", "heif"].contains(ext) && pairing?.thumbnailFilename != nil

                            let thumbPath: String? = pairing?.thumbnailFilename.map { thumbName in
                                let dir = (file.path as NSString).deletingLastPathComponent
                                return dir.isEmpty ? thumbName : "\(dir)/\(thumbName)"
                            }
                            let sidecarPath: String? = pairing?.sidecarFilename.map { sidecarName in
                                let dir = (file.path as NSString).deletingLastPathComponent
                                return dir.isEmpty ? sidecarName : "\(dir)/\(sidecarName)"
                            }
                            let vr: VRProjection? = isVideoFile(file.name) ? VRFilenameDetector.detect(filename: file.name) : nil

                            let thumbURL: URL? = pairing?.thumbnailFilename.flatMap { session?.urlForFile($0) }
                            let sidecarURL: URL? = pairing?.sidecarFilename.flatMap { session?.urlForFile($0) }

                            return RemoteFileMediaItem(
                                session: session,
                                remote: remoteName,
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

                    // Find initial index if initialFileName is specified
                    if let initialFile = self.target.initialFileName {
                        self.initialSlideshowIndex = mediaFiles.firstIndex(where: { $0.name == initialFile })
                    }

                    self.mediaItems = items
                    self.isLoading = false
                    continuation.resume()
                }
            }
        }
    }
}
