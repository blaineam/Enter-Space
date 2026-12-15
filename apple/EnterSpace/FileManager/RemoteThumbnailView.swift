//
//  RemoteThumbnailView.swift
//  Enter Space
//
//  Reusable inline thumbnail view for remote files. Used in the Space
//  Inspector and Doppel rows to render small media previews next to
//  filename + size, instead of generic SF Symbols.
//
//  Behaviour overview:
//   - Detects type from extension (image / video / audio / other).
//   - For non-media files (or zero-byte files) renders a typed SF Symbol.
//   - For media files asynchronously fetches a thumbnail via the rclone
//     local HTTP server (Basic Auth, htpasswd-protected). Cached in-
//     memory (NSCache) and on-disk (DiskThumbnailCache.shared).
//   - Concurrent fetches are throttled to 4 in flight via a small actor
//     so scrolling 200 rows doesn't kick off 200 simultaneous downloads.
//   - Cancellation is implicit via SwiftUI's `.task` lifecycle.
//
//  Caveats:
//   - Image decode order (see RemoteThumbnailLoader.fetchImageThumbnail):
//     1. ranged prefix (256 KB / 2 MB RAW) → decode ONLY a provably
//        complete embedded preview (extracted JPEG blob, or HEIF thumb
//        whose iloc extents are verified inside the prefix);
//     2. full-file fetch (≤ fullFetchMaxBytes) → complete-data decode;
//     3. typed SF Symbol placeholder.
//     A truncated main-image decode (the grey-bottom-half artifact) is
//     impossible by construction: every decode runs against bytes we KNOW
//     are complete, never against a raw partial prefix.
//

import SwiftUI
import AVFoundation
import ImageIO
import MediaStream
import os.log

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Concurrency throttle

/// Bounds the number of concurrent thumbnail fetches (inline rows AND the
/// Photos Library grid, which shares `RemoteThumbnailLoader`). 6 keeps a
/// Mac-sized grid viewport filling briskly without saturating the rclone RC
/// server (which also serves the rest of the app).
///
/// FIFO continuation hand-off, not polling. The previous implementation
/// polled `active` in a 50 ms sleep loop, which had two measured costs during
/// fast grid scrolls:
///  1. `Task.sleep` returns IMMEDIATELY once the surrounding task is
///     cancelled (`try?` swallowed the CancellationError), so every waiter
///     whose cell had been reused busy-spun (yield + instant-return sleep)
///     until a slot freed — burning CPU on the cooperative pool exactly while
///     the user was scrolling — and then still consumed a slot before
///     noticing it was cancelled.
///  2. Slot hand-off quantized to the 50 ms poll (and in random waiter
///     order), so visible cells filled late and out of order.
/// Now a cancelled waiter resumes immediately with `false` and never holds a
/// slot, and slots pass to the longest-waiting live request with no latency.
private actor RemoteThumbnailThrottle {
    static let shared = RemoteThumbnailThrottle()
    private var active = 0
    private let maxConcurrent = 6
    private var waiters: [(id: UInt64, continuation: CheckedContinuation<Bool, Never>)] = []
    private var nextWaiterID: UInt64 = 0

    /// True when a slot was acquired (caller MUST `release()` when done);
    /// false when the request was cancelled while queued — no slot is held
    /// and the caller must NOT release.
    func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if active < maxConcurrent {
            active += 1
            return true
        }
        nextWaiterID &+= 1
        let id = nextWaiterID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }

    func release() {
        if !waiters.isEmpty {
            // The slot transfers directly to the next queued request —
            // `active` stays unchanged.
            waiters.removeFirst().continuation.resume(returning: true)
        } else if active > 0 {
            active -= 1
        }
    }
}

// MARK: - In-memory cache

/// In-memory cache shared across every `RemoteThumbnailView` instance.
/// Keys are `"<remote>:<path>:<size>:<targetSize>"`, values are platform
/// images. NSCache evicts under memory pressure automatically.
// Internal (not private) so the reusable `RemoteThumbnailLoader` below can
// expose it in its return type and the Photos adapter can name it.
#if canImport(UIKit)
typealias _PlatformImage = UIImage
#elseif canImport(AppKit)
typealias _PlatformImage = NSImage
#endif

private final class RemoteThumbnailMemoryCache {
    static let shared = RemoteThumbnailMemoryCache()
    private let cache = NSCache<NSString, _PlatformImage>()

    /// 64 MB ceiling on the in-memory thumbnail cache. We bound by total
    /// decoded byte cost rather than entry count — a single 48 MP RAW
    /// thumbnail decodes to ~190 MB of RGBA, so a 512-entry count cap was
    /// effectively no cap at all on memory. NSCache evicts under memory
    /// pressure automatically once a totalCostLimit is set.
    private static let totalCostBytes: Int = 64 * 1024 * 1024

    private init() {
        cache.countLimit = 512
        cache.totalCostLimit = Self.totalCostBytes
    }
    func get(_ key: String) -> _PlatformImage? { cache.object(forKey: key as NSString) }
    func set(_ key: String, _ image: _PlatformImage) {
        // Cost = approximate decoded byte size (RGBA8 = 4 bytes per pixel).
        // Slightly over-estimates compressed formats but matches the actual
        // RAM footprint of the decoded backing store, which is what we
        // care about for eviction decisions.
        let size = image.size
        let pixels = max(1, Int(size.width) * Int(size.height))
        let cost = pixels * 4
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }
}

// MARK: - Logger

private let rtvLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "RemoteThumbnail")

// MARK: - Type classification

enum RemoteThumbnailKind {
    case image
    case video
    case audio
    case other
}

private let rtvImageExts: Set<String> = [
    "jpg", "jpeg", "png", "gif", "heic", "heif", "webp",
    "tif", "tiff", "bmp",
    // RAW: Apple-supported camera RAW all carry an embedded JPEG preview that
    // ImageIO reads. Without these here, RAW classified as `.other` → SF
    // Symbol → the black/blank thumbnail users reported.
    "dng", "cr2", "cr3", "nef", "arw", "orf", "raf", "rw2", "pef", "srw", "x3f",
]

/// Camera RAW extensions — thumbnails come from the embedded JPEG preview,
/// which sits near the start of the file but past the 256 KB prefix a JPEG
/// EXIF thumb fits in, so RAW uses a larger ranged prefix.
private let rtvRawExts: Set<String> = [
    "dng", "cr2", "cr3", "nef", "arw", "orf", "raf", "rw2", "pef", "srw", "x3f",
]

func rtvIsRaw(_ name: String) -> Bool {
    rtvRawExts.contains((name as NSString).pathExtension.lowercased())
}
private let rtvVideoExts: Set<String> = [
    "mp4", "mov", "m4v", "avi", "mkv", "webm", "3gp", "mpg", "mpeg"
]
private let rtvAudioExts: Set<String> = [
    "mp3", "m4a", "aac", "wav", "aiff", "flac", "ogg", "opus", "wma", "alac"
]

func rtvKind(for name: String) -> RemoteThumbnailKind {
    let ext = (name as NSString).pathExtension.lowercased()
    if rtvImageExts.contains(ext) { return .image }
    if rtvVideoExts.contains(ext) { return .video }
    if rtvAudioExts.contains(ext) { return .audio }
    return .other
}

func rtvFallbackSymbol(for kind: RemoteThumbnailKind, name: String) -> String {
    switch kind {
    case .image: return "photo"
    case .video: return "film"
    case .audio: return "music.note"
    case .other:
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.richtext"
        case "txt", "md", "log", "rtf": return "doc.text"
        case "zip", "gz", "tar", "7z", "rar": return "doc.zipper"
        default: return "doc"
        }
    }
}

private func rtvFallbackTint(for kind: RemoteThumbnailKind) -> Color {
    switch kind {
    case .image: return .green
    case .video: return .purple
    case .audio: return .orange
    case .other: return .secondary
    }
}

// MARK: - View

/// Inline thumbnail view for a remote file. Renders an SF Symbol while
/// loading (and as the final fallback for non-media or oversized files),
/// otherwise an actual media thumbnail backed by NSCache + DiskThumbnailCache.
struct RemoteThumbnailView: View {
    let remote: String
    let path: String
    let name: String
    let size: CGFloat
    let cornerRadius: CGFloat
    /// File size in bytes — used both for the cache key and to short-
    /// circuit the download for huge files. `nil` is treated as unknown
    /// (we still attempt a fetch).
    let fileSize: Int64?

    /// Files larger than this are not downloaded for thumbnailing.
    /// Picked to comfortably cover phone-camera HEIC/JPEGs and small clips
    /// while skipping multi-GB videos that would saturate the network.
    private static let maxDownloadBytes: Int64 = 25 * 1024 * 1024
    /// Pixel side at which the on-disk thumbnail is rendered. Slightly
    /// larger than the typical row size to look crisp at 2x/3x scale.
    private nonisolated static let renderPixelSize: CGFloat = 96

    @State private var image: _PlatformImage?
    @State private var didLoad = false
    /// Sensitive-content verdict for the loaded thumbnail (nil until
    /// analyzed or when the guard is inactive). Drives a compact blur
    /// shield over flagged media rows; the full interstitial with the
    /// verified-18+ reveal lives on the preview/QuickLook surfaces.
    @State private var sensitiveVerdict: SensitiveContentVerdict?
    @ObservedObject private var sensitiveCenter = SensitiveMediaGuard.shared

    init(remote: String,
         path: String,
         name: String,
         size: CGFloat = 32,
         cornerRadius: CGFloat = 4,
         fileSize: Int64? = nil) {
        self.remote = remote
        self.path = path
        self.name = name
        self.size = size
        self.cornerRadius = cornerRadius
        self.fileSize = fileSize
    }

    private var kind: RemoteThumbnailKind { rtvKind(for: name) }

    /// Stable cache key incorporating remote + path + size + targetSize.
    /// Modification time would be ideal but is not always available at
    /// the call site (SpaceNode / DoppelFile only know size cheaply).
    private var memoryKey: String {
        "\(remote):\(path):\(fileSize ?? 0):\(Int(size))"
    }

    /// Thumbnail-pipeline generation salt for the DISK cache key. Bump this
    /// whenever the decode pipeline changes in a way that could have written
    /// corrupted thumbnails (v2: truncated-prefix decodes could produce
    /// grey-bottom-half thumbs, so every v1 entry is suspect). A new
    /// generation changes every disk key, so poisoned entries are never
    /// served again; they are deleted opportunistically on regeneration
    /// (see `RemoteThumbnailLoader.purgeLegacyCacheEntry`).
    // v4: v3 entries may STILL hold sideways thumbs — the v3 hand-rolled
    // orientation transform got the 90° family wrong (now CIImage.oriented).
    private nonisolated static let diskCacheGeneration = "v4"

    /// Raw (unsalted) key input — shared by the current-generation disk key
    /// and the legacy-entry cleanup so the two can never drift apart.
    private var diskKeyInput: String {
        "\(remote):\(path):\(fileSize ?? 0):\(Int(size))"
    }

    private var diskKey: String {
        DiskThumbnailCache.shared.cacheKey(
            for: "\(Self.diskCacheGeneration):\(diskKeyInput)",
            modificationDate: nil
        )
    }

    var body: some View {
        ZStack {
            if let image {
                #if canImport(UIKit)
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                #elseif canImport(AppKit)
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                #endif
            } else {
                Image(systemName: rtvFallbackSymbol(for: kind, name: name))
                    .font(.system(size: size * 0.55))
                    .foregroundStyle(rtvFallbackTint(for: kind))
            }
        }
        .frame(width: size, height: size)
        .background(Color.secondary.opacity(image == nil ? 0 : 0.08))
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .overlay {
            if shieldPresentation.isShielded {
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(.ultraThinMaterial)
                    Image(systemName: "eye.slash.fill")
                        .font(.system(size: max(10, size * 0.3)))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: memoryKey) {
            await loadIfNeeded()
        }
    }

    /// Compact shield decision for this row thumbnail. No reveal button
    /// at row size — flagged rows stay blurred and the QuickLook/preview
    /// gate offers "Show Anyway" to verified adults only.
    private var shieldPresentation: SensitiveShieldPresentation {
        SensitiveShieldPresentation.decide(
            verdict: sensitiveVerdict,
            guardActive: sensitiveCenter.isGuardActive,
            revealed: sensitiveCenter.isRevealed(shieldKey),
            canReveal: sensitiveCenter.canRevealSensitiveContent
        )
    }

    private var shieldKey: String { "thumb:\(remote):\(path)" }

    /// Analyze a freshly loaded thumbnail and publish it together with
    /// its verdict. FAIL CLOSED: an image we can't hand to the analyzer
    /// counts as flagged for non-adults (analysisFailed) — but only when
    /// the guard is active at all.
    @MainActor
    private func present(_ img: _PlatformImage) async {
        var verdict: SensitiveContentVerdict?
        if SensitiveMediaGuard.shared.isGuardActive {
            if let cg = SensitiveMediaGuard.cgImage(from: img) {
                verdict = await SensitiveMediaGuard.shared.verdict(forKey: shieldKey, image: cg)
            } else {
                verdict = .analysisFailed
            }
        }
        self.image = img
        self.sensitiveVerdict = verdict
    }

    // MARK: - Loading

    private func loadIfNeeded() async {
        // Screenshot automation: use bundled demo art instead of fetching.
        if EnterSpaceScreenshotMode.isActive {
            if let img = EnterSpaceScreenshotMode.demoImage(forPath: path) {
                await MainActor.run { self.image = img }
            }
            return
        }
        // Skip if we already have an image for this key, or if the file
        // is non-media / zero-bytes.
        guard image == nil else { return }
        guard kind != .other else { return }
        if let s = fileSize, s == 0 { return }

        // 1. Memory cache hit.
        if let cached = RemoteThumbnailMemoryCache.shared.get(memoryKey) {
            await present(cached)
            return
        }

        // 2. Disk cache hit. Explicitly off the current actor: the load is
        //    file IO + an AES-GCM decrypt whose key derivation (PBKDF2,
        //    100k iterations — see EnterSpaceEncryptionProvider) costs
        //    ~15 ms of CPU per call, which must never ride a MainActor-
        //    isolated context (tvOS builds this file with MainActor default
        //    isolation).
        let diskKey = self.diskKey
        if let cached = await Task.detached(priority: .userInitiated, operation: {
            DiskThumbnailCache.shared.loadThumbnail(for: diskKey)
        }).value {
            RemoteThumbnailMemoryCache.shared.set(memoryKey, cached)
            await present(cached)
            return
        }

        // 3. Skip oversized files — they'd waste bandwidth and most
        //    likely be slow enough to feel broken in the row anyway.
        //    EXCEPT images: image files (RAW especially, but also big
        //    JPEG/HEIC) start with a ≤2 MB ranged-prefix probe for an
        //    embedded preview, and the loader caps its own full-file
        //    fallback via `fileSizeHint` — so an oversized image with no
        //    embedded thumb costs one small probe and then falls back to
        //    the placeholder icon instead of a corrupted preview.
        if let s = fileSize, s > Self.maxDownloadBytes, kind != .image {
            return
        }

        // Mark that we attempted a load so a transient failure doesn't
        // refire on every body re-evaluation if `task(id:)` re-keys.
        guard !didLoad else { return }
        didLoad = true

        if Task.isCancelled { return }

        // Opportunistic cleanup: this file has no current-generation disk
        // entry, so delete any pre-`diskCacheGeneration` entry left behind
        // by the old pipeline (which could cache truncated grey-bottom
        // decodes). Runs detached; failures are ignored.
        let legacyKey = DiskThumbnailCache.shared.cacheKey(
            for: diskKeyInput, modificationDate: nil)
        Task.detached(priority: .utility) {
            RemoteThumbnailLoader.purgeLegacyCacheEntry(forKey: legacyKey)
        }

        // Reuse the shared loader (download + decode + throttle). The view
        // owns the memory/disk cache lookups above; the loader owns the
        // fetch/decode pipeline so the Photos adapter can share it.
        let generated = await RemoteThumbnailLoader.thumbnail(
            remote: remote,
            path: path,
            kind: kind,
            pointSize: Self.renderPixelSize,
            fileSizeHint: fileSize
        )

        if Task.isCancelled { return }

        if let result = generated {
            RemoteThumbnailMemoryCache.shared.set(memoryKey, result)
            // Same off-actor discipline as the load: the save JPEG-encodes and
            // AES-encrypts (PBKDF2 key derivation per call).
            Task.detached(priority: .utility) {
                DiskThumbnailCache.shared.saveThumbnail(result, for: diskKey)
            }
            await present(result)
        }
    }
}

// MARK: - Reusable thumbnail loader

/// The download + decode pipeline shared by `RemoteThumbnailView` (inline
/// file rows) and the Photos Library's `MediaIndexDataSource` adapter.
///
/// Given a remote + path + kind + target point size it fetches the file
/// from the rclone RC HTTPS listener and produces a downsampled platform
/// image, honoring the same 4-in-flight concurrency throttle so a scrolling
/// gallery never saturates the server. It does NOT touch the memory/disk
/// caches or the sensitive-content guard — callers layer those on (the view
/// already does; the adapter requests raw thumbnails).
enum RemoteThumbnailLoader {

    /// Fetch + decode a thumbnail for a remote media file. `kind` selects
    /// the image / video-frame / audio-artwork path; `.other` returns nil.
    /// `fileSizeHint` (when the caller knows it cheaply) caps the image
    /// full-file fallback so an oversized file with no embedded thumbnail
    /// shows a placeholder instead of pulling tens of MB per row.
    static func thumbnail(
        remote: String,
        path: String,
        kind: RemoteThumbnailKind,
        pointSize: CGFloat,
        fileSizeHint: Int64? = nil
    ) async -> _PlatformImage? {
        // Cancelled while queued (cell reused mid-scroll): no slot was taken,
        // so bail without releasing.
        guard await RemoteThumbnailThrottle.shared.acquire() else { return nil }
        defer { Task { await RemoteThumbnailThrottle.shared.release() } }

        if Task.isCancelled { return nil }

        // A file that keeps failing (deleted or moved remotely: "object not found")
        // must not be re-requested in a tight loop. One field log showed 13,000
        // identical failed requests for a single path in 30 minutes. Failures back
        // off exponentially per file and stop after a cap.
        let backoffKey = remote + "\u{1}" + path
        guard RemoteFetchBackoff.shared.shouldAttempt(backoffKey) else { return nil }

        let result: _PlatformImage?
        switch kind {
        case .image:
            result = await fetchImageThumbnail(remote: remote, path: path, pointSize: pointSize, fileSizeHint: fileSizeHint)
        case .video:
            result = await fetchVideoThumbnail(remote: remote, path: path, pointSize: pointSize)
        case .audio:
            result = await fetchAudioArtwork(remote: remote, path: path, pointSize: pointSize)
        case .other:
            return nil
        }
        if result != nil { RemoteFetchBackoff.shared.recordSuccess(backoffKey) }
        else if !Task.isCancelled { RemoteFetchBackoff.shared.recordFailure(backoffKey) }
        return result
    }

    /// Convenience: classify by file extension, then thumbnail.
    static func thumbnail(
        remote: String,
        path: String,
        pointSize: CGFloat,
        fileSizeHint: Int64? = nil
    ) async -> _PlatformImage? {
        let name = (path as NSString).lastPathComponent
        return await thumbnail(remote: remote, path: path, kind: rtvKind(for: name), pointSize: pointSize, fileSizeHint: fileSizeHint)
    }

    // MARK: - URL construction

    /// Build the rclone RC URL for this file. After the HTTPS-only
    /// migration the HTTP listener is no longer bound, so we have to
    /// hit `https://127.0.0.1:<httpsPort>` and let the
    /// `sharedTrustingSession` handle the self-signed-cert pin.
    private static func buildHTTPURL(remote: String, path: String) -> URL? {
        let rclone = Rclone.getInstance()
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let encodedPath = cleanPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanPath
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote

        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(rclone.httpsPort)
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        return components.url
    }

    private static func authHeader() -> String? {
        let pw = Rclone.getInstance().sharedPassword
        guard !pw.isEmpty,
              let data = "\(defaultUser):\(pw)".data(using: .utf8) else {
            return nil
        }
        return "Basic \(data.base64EncodedString())"
    }

    // MARK: - Image

    /// Hard ceiling for the full-file fallback fetch (only reached when the
    /// ranged prefix has no verifiable embedded thumbnail). Files larger
    /// than this show the typed placeholder icon instead — never a partial
    /// decode, and never a surprise 60 MB download per grid row.
    private static let fullFetchMaxBytes: Int64 = 40 * 1024 * 1024

    /// Delete a legacy-generation disk-cache entry (thumbnail + metadata,
    /// encrypted or not). `DiskThumbnailCache` exposes no delete-by-key API,
    /// but its filename layout is stable (`<key>.jpg` / `<key>.jpg.enc`
    /// under Thumbnails, `<key>.json` / `<key>.json.enc` under Metadata)
    /// and it publishes `cacheDirectories` for maintenance like this.
    nonisolated static func purgeLegacyCacheEntry(forKey key: String) {
        guard !key.isEmpty else { return }
        let fm = FileManager.default
        for dir in DiskThumbnailCache.shared.cacheDirectories {
            for ext in ["jpg", "jpg.enc", "json", "json.enc"] {
                let url = dir.appendingPathComponent("\(key).\(ext)")
                if fm.fileExists(atPath: url.path) {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    private static func fetchImageThumbnail(remote: String, path: String, pointSize: CGFloat, fileSizeHint: Int64?) async -> _PlatformImage? {
        guard let url = buildHTTPURL(remote: remote, path: path), let auth = authHeader() else { return nil }

        let isRaw = rtvIsRaw((path as NSString).lastPathComponent)

        // First attempt: range-fetch a prefix and decode ONLY bytes we can
        // PROVE are complete — an embedded JPEG preview blob (SOI…EOI fully
        // inside the prefix) or a HEIF thumbnail item whose iloc extents are
        // verified to sit inside the prefix. JPEG EXIF thumbs live in APP1
        // right at the start, so 256 KB suffices. Camera RAW
        // (CR2/CR3/NEF/ARW/DNG…) carries an embedded JPEG preview further
        // in — a 2 MB prefix covers the common case. The truncated main
        // image is NEVER handed to the decoder (that produced the
        // grey-bottom-half artifact). No verifiable thumb → nil → fall
        // through to the full fetch.
        //
        // Ranged prefix runs for BOTH grid and full-screen when the file is
        // RAW — decoding a full RAW frame is enormous and the embedded preview
        // is what Photos/Finder show anyway. For non-RAW we keep the ≤512 pt
        // grid-only gate so the viewer gets the real full image.
        let prefixBytes = isRaw ? 2 * 1024 * 1024 : 256 * 1024
        let attemptedRanged = isRaw || pointSize <= 512
        if attemptedRanged,
           let img = await fetchImageThumbnailRanged(url: url, auth: auth, prefixBytes: prefixBytes, pointSize: pointSize, path: path) {
            return img
        }

        // Fallback: full fetch for formats with no embedded thumbnail
        // (most PNGs, BMPs) or where the prefix didn't provably contain one.
        // Complete data in hand, the main-image decode is safe. Oversized
        // files stop here and show the placeholder icon — a corrupted
        // preview is worse than no preview.
        if let s = fileSizeHint, s > Self.fullFetchMaxBytes {
            rtvDebug("no embedded thumb, \(s) B exceeds full-fetch cap — placeholder", path)
            return nil
        }
        if attemptedRanged {
            rtvDebug("no embedded thumb in prefix — full-file fallback", path)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = isRaw ? 30 : 15
        request.setValue(auth, forHTTPHeaderField: "Authorization")

        do {
            let (data, response) = try await RCStreamRouting.data(for: request, session: CertificateTrustHelper.sharedTrustingSession)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            return await Task.detached(priority: .utility) {
                downsample(data: data, maxPixelSize: pointSize)
            }.value
        } catch {
            rtvLogger.debug("[RemoteThumbnail] image fetch failed for \(LogRedaction.text(remote), privacy: .public):\(LogRedaction.name(path), privacy: .public)")
            return nil
        }
    }

    /// Try to decode a thumbnail from the first `prefixBytes` of the file
    /// via an HTTP Range request. Returns nil on any failure (network,
    /// server doesn't support ranges, no provably complete embedded
    /// thumbnail in the prefix); caller falls back to a full fetch.
    private static func fetchImageThumbnailRanged(url: URL, auth: String, prefixBytes: Int, pointSize: CGFloat, path: String) async -> _PlatformImage? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.setValue("bytes=0-\(prefixBytes - 1)", forHTTPHeaderField: "Range")

        do {
            let (data, response) = try await RCStreamRouting.data(for: request, session: CertificateTrustHelper.sharedTrustingSession)
            guard let http = response as? HTTPURLResponse else { return nil }
            // 206 Partial Content (range honored) or 200 OK (server returned
            // whole small file) — both are usable. Anything else, abort to
            // fallback so we don't stall the gallery on a misbehaving server.
            guard http.statusCode == 206 || http.statusCode == 200 else { return nil }
            let coversWholeFile = responseCoversWholeFile(http, receivedBytes: data.count)
            // Off the main actor for the ImageIO work — it's heavy enough
            // to cause scroll jank if we let it run inline.
            return await Task.detached(priority: .utility) { () -> _PlatformImage? in
                if coversWholeFile {
                    // The "prefix" is actually the entire file (small file,
                    // or server ignored the Range header) — complete data,
                    // so the plain main-image downsample is safe and we skip
                    // a redundant second fetch.
                    rtvDebug("prefix covered whole file — complete decode", path)
                    return downsample(data: data, maxPixelSize: pointSize)
                }
                if let img = decodeVerifiedEmbeddedThumbnail(prefix: data, maxPixelSize: pointSize) {
                    rtvDebug("verified embedded thumb hit", path)
                    return img
                }
                return nil
            }.value
        } catch {
            return nil
        }
    }

    /// Whether an HTTP response to our `bytes=0-N` request actually covers
    /// the entire file. 200 = server sent the whole body. 206 = compare the
    /// Content-Range total ("bytes 0-N/Total") against what we received.
    /// Unparseable/absent header → assume partial (the conservative answer).
    static func responseCoversWholeFile(_ http: HTTPURLResponse, receivedBytes: Int) -> Bool {
        if http.statusCode == 200 { return true }
        guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              let slash = contentRange.lastIndex(of: "/"),
              let total = Int(contentRange[contentRange.index(after: slash)...]
                                .trimmingCharacters(in: .whitespaces)) else {
            return false
        }
        return receivedBytes >= total
    }

    // MARK: - Complete-data decode

    /// ImageIO downsample for data known to be COMPLETE (full fetch, whole
    /// small file, or an extracted embedded blob) — works for everything
    /// CGImageSource handles (JPEG, PNG, HEIC, GIF, TIFF, WebP, BMP) and
    /// applies EXIF orientation.
    ///
    /// Two integrity guards, both cheap:
    ///  - PRIMARY: `statusComplete` on index 0 — bytes that don't parse to
    ///    a complete image are refused outright rather than pad-decoded.
    ///  - SECONDARY: the produced thumbnail's dimensions must agree with
    ///    the source's reported pixel size (scaled, orientation-swap
    ///    allowed) — catches decoders that report complete but emit a
    ///    short/odd-sized frame.
    /// Truncated JPEG/HEIC entropy data decodes as solid grey WITHOUT
    /// failing, so callers must never pass a raw partial prefix here — use
    /// `decodeVerifiedEmbeddedThumbnail` for ranged data.
    nonisolated static func downsample(data: Data, maxPixelSize: CGFloat) -> _PlatformImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return nil
        }
        guard CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            return nil
        }
        var expectedW = 0
        var expectedH = 0
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            expectedW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
            expectedH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailFromImageAlways: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary),
              cg.width > 0, cg.height > 0 else {
            return nil
        }
        if expectedW > 0, expectedH > 0 {
            let maxDim = CGFloat(max(expectedW, expectedH))
            let scale = min(1.0, maxPixelSize / maxDim)
            let ew = (CGFloat(expectedW) * scale).rounded()
            let eh = (CGFloat(expectedH) * scale).rounded()
            let w = CGFloat(cg.width)
            let h = CGFloat(cg.height)
            let tolerance: CGFloat = 2
            let straight = abs(w - ew) <= tolerance && abs(h - eh) <= tolerance
            let swapped = abs(w - eh) <= tolerance && abs(h - ew) <= tolerance
            guard straight || swapped else { return nil }
        }
        return platformImage(cg)
    }

    private nonisolated static func platformImage(_ cg: CGImage) -> _PlatformImage {
        #if canImport(UIKit)
        return UIImage(cgImage: cg)
        #elseif canImport(AppKit)
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }

    // MARK: - Verified embedded-thumbnail decode (partial prefix)

    /// Decode ONLY a provably complete embedded thumbnail out of a PARTIAL
    /// file prefix. This is the sole decode path for ranged data, and it
    /// never touches the (truncated) main image:
    ///
    ///  1. JPEG-family containers (JPEG EXIF/MPF thumbs, TIFF-based RAW
    ///     previews, CR3/RAF previews): scan the prefix for embedded JPEG
    ///     blobs (SOI…EOI both inside the prefix) and decode the blob as a
    ///     standalone complete image — truncation impossible by
    ///     construction, and the `statusComplete` guard inside
    ///     `downsample` rejects false-positive marker pairings.
    ///  2. HEIF/HEIC: parse the container's meta/iref/iloc boxes and only
    ///     hand the prefix to ImageIO's embedded-thumbnail path once the
    ///     thumbnail item's byte extents are verified to lie fully inside
    ///     the prefix (partial HEIC otherwise decodes top tiles only and
    ///     leaves the remainder grey).
    ///
    /// Anything else (no embedded thumb, extents past the prefix, parse
    /// anomalies) → nil, and the caller falls back to a full fetch.
    nonisolated static func decodeVerifiedEmbeddedThumbnail(prefix: Data, maxPixelSize: CGFloat) -> _PlatformImage? {
        let bytes = [UInt8](prefix)

        // The HOST container's EXIF orientation. An embedded preview blob is
        // decoded STANDALONE below, so ImageIO's WithTransform only sees the
        // blob's own (usually absent) orientation — camera files store the
        // rotate-90 flag on the container, and skipping it rendered those
        // thumbnails sideways. Read it from the prefix and re-apply.
        let hostOrientation = Self.exifOrientation(ofPrefix: prefix)

        for range in embeddedJPEGBlobCandidates(in: bytes) {
            let blob = Data(bytes[range])
            if let img = downsample(data: blob, maxPixelSize: maxPixelSize) {
                // DOUBLE-ROTATION GUARD: some cameras (notably Fuji RAF /
                // some Sony ARW previews) embed a preview JPEG that carries
                // its OWN EXIF orientation tag. `downsample` already applied
                // it (WithTransform) — baking the host orientation on top
                // would rotate the thumb a second time (sideways/upside-down
                // grid thumbs that view correctly full-screen). Only bake
                // the host orientation into blobs that are orientation-less.
                let blobOrientation = Self.exifOrientation(ofPrefix: blob)
                if blobOrientation != 1 { return img }
                return applyExifOrientation(hostOrientation, to: img)
            }
        }

        // HEIF/HEIC: no explicit orientation bake here — empirically verified
        // (offline probe over 150 real iPhone HEIC originals, orientations
        // 1/3/6/8, decoding the exact 256 KB production prefix) that
        // ImageIO's WithTransform DOES apply the container orientation to
        // the embedded-thumbnail decode even on truncated data (the meta box
        // carrying irot/imir is fully inside the verified prefix). Baking on
        // top of it would double-rotate.
        if isBMFFPrefix(bytes),
           RTVHeifThumbCheck.thumbnailFullyContained(in: bytes),
           let img = decodeEmbeddedThumbnailUnchecked(data: prefix, maxPixelSize: maxPixelSize) {
            return img
        }

        return nil
    }

    /// EXIF orientation (1–8) of the container whose bytes start `prefix`.
    /// ImageIO first, then the TIFF IFD0 tag (truncated camera-RAW prefixes
    /// often don't parse as an image, which used to read as upright and
    /// rendered portrait RAW thumbnails sideways). Defaults to 1.
    nonisolated static func exifOrientation(ofPrefix prefix: Data) -> Int {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        if let source = CGImageSourceCreateWithData(prefix as CFData, opts as CFDictionary),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let raw = props[kCGImagePropertyOrientation] as? UInt32,
           (1...8).contains(Int(raw)) {
            return Int(raw)
        }
        return tiffOrientation(in: prefix) ?? cr3Orientation(in: prefix) ?? 1
    }

    /// Orientation from a Canon CR3 (ISO-BMFF) prefix: the camera's rotation
    /// lives in the `CMT1` box, whose payload is a TIFF block (IFD0 carries
    /// the Orientation tag). ImageIO can't parse a truncated CR3, and the
    /// embedded PRVW preview is stored unrotated, so without this R5/R6/R3
    /// portrait shots render sideways in the grid.
    nonisolated static func cr3Orientation(in data: Data) -> Int? {
        let b = [UInt8](data.prefix(1 << 20))
        guard b.count > 16, b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 else { return nil } // 'ftyp'
        var i = 8
        while i + 4 <= b.count - 8 {
            if b[i] == 0x43, b[i + 1] == 0x4D, b[i + 2] == 0x54, b[i + 3] == 0x31 { // 'CMT1'
                return tiffOrientation(in: Data(b[(i + 4)...]))
            }
            i += 1
        }
        return nil
    }

    /// Orientation (1–8) from a TIFF-structured header's IFD0 (CR2, NEF, ARW,
    /// DNG, ORF, RW2, PEF…). Pure byte parse — needs only the first IFD, so it
    /// works on a truncated prefix. nil when the data isn't TIFF-structured
    /// or IFD0 has no valid Orientation tag.
    nonisolated static func tiffOrientation(in data: Data) -> Int? {
        let b = [UInt8](data.prefix(1 << 20))
        guard b.count >= 8 else { return nil }
        let little: Bool
        if b[0] == 0x49, b[1] == 0x49 { little = true }
        else if b[0] == 0x4D, b[1] == 0x4D { little = false }
        else { return nil }
        func u16(_ o: Int) -> Int? {
            guard o >= 0, o + 2 <= b.count else { return nil }
            return little ? Int(b[o]) | Int(b[o + 1]) << 8
                          : Int(b[o]) << 8 | Int(b[o + 1])
        }
        func u32(_ o: Int) -> Int? {
            guard o >= 0, o + 4 <= b.count else { return nil }
            return little
                ? Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24
                : Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3])
        }
        guard let ifd = u32(4), let count = u16(ifd), count > 0, count < 512 else { return nil }
        for i in 0..<count {
            let e = ifd + 2 + i * 12
            guard let tag = u16(e) else { return nil }
            if tag == 0x0112 {
                guard let v = u16(e + 8), (1...8).contains(v) else { return nil }
                return v
            }
        }
        return nil
    }

    /// Bakes an EXIF orientation into the pixels. Orientation 1 returns the
    /// image untouched. Uses CoreImage's `oriented(forExifOrientation:)` —
    /// Apple's canonical mapping for all 8 cases. The previous hand-rolled
    /// CGAffineTransform table got the 90°-rotation family subtly wrong,
    /// which ROTATED-WRONG every portrait phone photo (orientation 6 is the
    /// single most common tag in the wild) — "sideways media still occurs
    /// way way way too much".
    private nonisolated static func applyExifOrientation(_ orientation: Int, to image: _PlatformImage) -> _PlatformImage {
        guard orientation != 1 else { return image }
        #if canImport(UIKit)
        guard let cg = image.cgImage else { return image }
        #else
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        #endif
        guard let rotated = Self.exifOriented(cg, orientation: orientation) else { return image }
        #if canImport(UIKit)
        return UIImage(cgImage: rotated)
        #else
        return NSImage(cgImage: rotated, size: NSSize(width: rotated.width, height: rotated.height))
        #endif
    }

    private nonisolated static let orientationContext = CIContext(options: [.cacheIntermediates: false])

    /// CGImage flavor: CoreImage bakes the orientation, we render it back.
    nonisolated static func exifOriented(_ cg: CGImage, orientation: Int) -> CGImage? {
        guard orientation != 1, (1...8).contains(orientation) else { return cg }
        let oriented = CIImage(cgImage: cg).oriented(forExifOrientation: Int32(orientation))
        return orientationContext.createCGImage(oriented, from: oriented.extent)
    }

    /// Candidate byte ranges of complete embedded JPEGs inside a prefix:
    /// every SOI marker (0xFFD8FF, excluding offset 0 — that's the
    /// container's own truncated main image when the file is a JPEG) paired
    /// with the next few EOI markers (0xFFD9) after it. FF bytes inside
    /// JPEG entropy-coded data are always escaped (FF00/RSTn), so genuine
    /// SOI/EOI markers can only appear in metadata (rare false positives,
    /// e.g. MakerNote) — the validating decode weeds those out. Sorted
    /// largest-first so the highest-resolution preview wins.
    private nonisolated static func embeddedJPEGBlobCandidates(in bytes: [UInt8]) -> [Range<Int>] {
        let n = bytes.count
        guard n > 8 else { return [] }
        var sois: [Int] = []
        var eois: [Int] = []
        var i = 1 // skip offset 0: the container's own SOI when the file is a JPEG
        while i < n - 1 {
            if bytes[i] == 0xFF {
                let marker = bytes[i + 1]
                if marker == 0xD8, i + 2 < n, bytes[i + 2] == 0xFF {
                    if sois.count < 32 { sois.append(i) }
                } else if marker == 0xD9 {
                    if eois.count < 64 { eois.append(i) }
                }
            }
            i += 1
        }
        guard !sois.isEmpty, !eois.isEmpty else { return [] }

        var ranges: [Range<Int>] = []
        for soi in sois {
            var paired = 0
            for eoi in eois where eoi > soi {
                let range = soi..<(eoi + 2)
                // A real thumbnail can't fit in fewer than ~128 bytes.
                if range.count >= 128 { ranges.append(range) }
                paired += 1
                if paired >= 3 { break }
            }
        }
        ranges.sort { $0.count > $1.count }
        if ranges.count > 10 { ranges.removeLast(ranges.count - 10) }
        return ranges
    }

    /// True when the data starts with an ISO-BMFF `ftyp` box (HEIF/HEIC
    /// family — also CR3/AVIF, for which the thumb check simply fails
    /// closed and the caller full-fetches).
    private nonisolated static func isBMFFPrefix(_ bytes: [UInt8]) -> Bool {
        bytes.count >= 12 &&
        bytes[4] == 0x66 && bytes[5] == 0x74 && bytes[6] == 0x79 && bytes[7] == 0x70 // "ftyp"
    }

    /// Embedded-thumbnail-only ImageIO decode — NEITHER
    /// `FromImageAlways` NOR `FromImageIfAbsent` is set, so
    /// `CGImageSourceCreateThumbnailAtIndex` returns only a present embedded
    /// thumbnail and never decodes the main image. Callers MUST have
    /// verified the thumbnail bytes are fully contained in `data` first
    /// (ImageIO itself happily pad-decodes a truncated thumbnail item).
    private nonisolated static func decodeEmbeddedThumbnailUnchecked(data: Data, maxPixelSize: CGFloat) -> _PlatformImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary),
              cg.width > 0, cg.height > 0 else {
            return nil
        }
        return platformImage(cg)
    }

    // MARK: - Video

    private static func fetchVideoThumbnail(remote: String, path: String, pointSize: CGFloat) async -> _PlatformImage? {
        guard let url = buildHTTPURL(remote: remote, path: path), let auth = authHeader() else { return nil }

        // AVURLAsset supports per-asset HTTP headers via this option.
        // `AVURLAssetPreferPreciseDurationAndTimingKey: false` skips the
        // precise-duration metadata fetch, which on a non-faststart MP4
        // (moov atom at end of file) means we DON'T have to seek to the
        // tail of a multi-GB file just to populate a thumbnail.
        // makeForRCStream rewrites loopback HTTPS to the sentinel scheme
        // so RCStreamingResourceLoader handles the self-signed-cert TLS.
        let asset = AVURLAsset.makeForRCStream(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": ["Authorization": auth],
            AVURLAssetPreferPreciseDurationAndTimingKey: false
        ])

        // Try embedded artwork first — covers movie posters / album art
        // for video files that ship with one, and avoids a frame decode.
        if let artwork = await loadEmbeddedArtwork(from: asset) {
            return downsample(image: artwork, maxPixelSize: pointSize)
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: pointSize * 2, height: pointSize * 2)
        // Allow the generator to pick ANY nearby keyframe instead of doing
        // a precise seek + B-frame walk to land on exactly the requested
        // time. For thumbnails, the user can't tell whether the frame is
        // at second 1.0 vs second 0.7 — but the network cost difference
        // is enormous: precise seeking on a remote MP4 means pulling an
        // entire GOP (typically 1–2 seconds of bytes), while infinite
        // tolerance lets the decoder use the next available keyframe
        // it has already streamed.
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity

        // Aim at one second in. With infinite tolerance the generator
        // will land on whatever keyframe is closest — for most videos
        // that's frame 0 or the first I-frame, which is what we want.
        let time = CMTime(seconds: 1.0, preferredTimescale: 600)

        do {
            let cg: CGImage = try await withCheckedThrowingContinuation { cont in
                generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, image, _, _, error in
                    if let image {
                        cont.resume(returning: image)
                    } else {
                        cont.resume(throwing: error ?? NSError(domain: "RemoteThumbnail", code: -1))
                    }
                }
            }
            #if canImport(UIKit)
            return UIImage(cgImage: cg)
            #elseif canImport(AppKit)
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            #endif
        } catch {
            rtvLogger.debug("[RemoteThumbnail] video frame failed for \(LogRedaction.text(remote), privacy: .public):\(LogRedaction.name(path), privacy: .public)")
            return nil
        }
    }

    // MARK: - Audio

    private static func fetchAudioArtwork(remote: String, path: String, pointSize: CGFloat) async -> _PlatformImage? {
        guard let url = buildHTTPURL(remote: remote, path: path), let auth = authHeader() else { return nil }

        // Same precise-timing skip as fetchVideoThumbnail — for embedded
        // artwork we don't need duration accuracy, so don't pay the
        // tail-seek cost on large audio files (FLAC, lossless ALAC, etc.).
        let asset = AVURLAsset.makeForRCStream(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": ["Authorization": auth],
            AVURLAssetPreferPreciseDurationAndTimingKey: false
        ])

        if let artwork = await loadEmbeddedArtwork(from: asset) {
            return downsample(image: artwork, maxPixelSize: pointSize)
        }
        return nil
    }

    /// Pull common-key artwork (album art, movie poster) from an AVAsset.
    /// Returns nil for assets without embedded artwork.
    private static func loadEmbeddedArtwork(from asset: AVURLAsset) async -> _PlatformImage? {
        do {
            let metadata = try await asset.load(.commonMetadata)
            for item in metadata where item.commonKey == .commonKeyArtwork {
                if let data = try await item.load(.dataValue) {
                    #if canImport(UIKit)
                    return UIImage(data: data)
                    #elseif canImport(AppKit)
                    return NSImage(data: data)
                    #endif
                }
            }
        } catch {
            // Not all backends / formats expose metadata cleanly — silent fail.
        }
        return nil
    }

    /// Downsample an already-decoded platform image via ImageIO. Used
    /// for embedded artwork which arrives as a fully-decoded UIImage /
    /// NSImage but is often much larger than the row needs.
    private nonisolated static func downsample(image: _PlatformImage, maxPixelSize: CGFloat) -> _PlatformImage? {
        #if canImport(UIKit)
        guard let data = image.jpegData(compressionQuality: 0.9) ?? image.pngData() else {
            return image
        }
        return downsample(data: data, maxPixelSize: maxPixelSize) ?? image
        #elseif canImport(AppKit)
        guard let tiff = image.tiffRepresentation else { return image }
        return downsample(data: tiff, maxPixelSize: maxPixelSize) ?? image
        #endif
    }
}

// MARK: - DEBUG diagnostics

/// DEBUG-only decision-tree diagnostics: logs embedded-thumb hits vs
/// full-file fallbacks vs placeholder skips so a future
/// corruption/bandwidth report can be triaged from the console. Compiles
/// to nothing in release.
private nonisolated func rtvDebug(_ event: @autoclosure () -> String, _ path: @autoclosure () -> String) {
    #if DEBUG
    // Logger interpolation is an escaping autoclosure — materialize the
    // non-escaping parameters first.
    let eventText = event()
    let pathText = path()
    rtvLogger.debug("[RemoteThumbnail] \(LogRedaction.text(eventText), privacy: .public) — \(LogRedaction.name(pathText), privacy: .public)")
    #endif
}

// MARK: - HEIF thumbnail containment check

/// Minimal ISO-BMFF (HEIF/HEIC) walk that answers ONE question: does this
/// (possibly truncated) file prefix fully contain the bytes of the embedded
/// thumbnail item — i.e. the item carrying a `thmb` reference to the primary
/// item? Only then is it safe to let ImageIO's embedded-thumbnail path
/// decode the prefix; a thumbnail whose `iloc` extents run past the prefix
/// decodes its available top tiles and pads the remainder grey.
///
/// Every parse anomaly (unknown construction method, external data
/// reference, malformed/truncated boxes, 64-bit overflow bait) fails CLOSED
/// (`false`) — the caller then falls back to fetching the full file, which
/// is always safe, just slower.
private enum RTVHeifThumbCheck {

    static func thumbnailFullyContained(in bytes: [UInt8]) -> Bool {
        // The `meta` box (which holds pitm/iref/iloc) must itself be fully
        // inside the prefix.
        guard let meta = findTopLevelBoxPayload(type: "meta", in: bytes) else { return false }
        // `meta` is a FullBox — 4 bytes of version/flags precede its children.
        guard meta.count > 4 else { return false }
        let children = childBoxPayloads(in: bytes, range: (meta.lowerBound + 4)..<meta.upperBound)
        guard let pitm = children["pitm"],
              let iref = children["iref"],
              let iloc = children["iloc"],
              let primaryID = parsePrimaryItemID(bytes, pitm),
              let thumbID = parseThumbItemID(bytes, iref, primaryID: primaryID) else {
            return false
        }
        return thumbExtentsContained(bytes, iloc, itemID: thumbID, prefixSize: bytes.count)
    }

    // MARK: Box walking

    private static func readU32(_ b: [UInt8], _ p: Int) -> Int? {
        guard p >= 0, p + 4 <= b.count else { return nil }
        return (Int(b[p]) << 24) | (Int(b[p + 1]) << 16) | (Int(b[p + 2]) << 8) | Int(b[p + 3])
    }

    private static func read4CC(_ b: [UInt8], _ p: Int) -> String? {
        guard p >= 0, p + 4 <= b.count else { return nil }
        return String(bytes: b[p..<(p + 4)], encoding: .ascii)
    }

    /// 64-bit big-endian read, refused if it wouldn't fit in Int (corrupt
    /// or adversarial sizes).
    private static func readU64(_ b: [UInt8], _ p: Int) -> Int? {
        guard p >= 0, p + 8 <= b.count, b[p] == 0, b[p + 1] < 0x80 else { return nil }
        var v = 0
        for i in 0..<8 { v = (v << 8) | Int(b[p + i]) }
        return v
    }

    /// Payload range (after the box header) of the first fully-contained
    /// top-level box of `type`. Nil if the box is absent or truncated by
    /// the prefix.
    private static func findTopLevelBoxPayload(type: String, in bytes: [UInt8]) -> Range<Int>? {
        var pos = 0
        let n = bytes.count
        while pos + 8 <= n {
            guard let size32 = readU32(bytes, pos), let t = read4CC(bytes, pos + 4) else { return nil }
            var header = 8
            var boxSize = size32
            if size32 == 1 {
                guard let large = readU64(bytes, pos + 8) else { return nil }
                boxSize = large
                header = 16
            } else if size32 == 0 {
                // "Extends to end of file" — unknowable from a prefix.
                return nil
            }
            guard boxSize >= header else { return nil }
            if t == type {
                guard pos <= n - boxSize else { return nil } // truncated by prefix
                return (pos + header)..<(pos + boxSize)
            }
            guard n - pos >= boxSize else { return nil } // next box starts past prefix
            pos += boxSize
        }
        return nil
    }

    /// Payload ranges of the direct child boxes inside `range`, keyed by
    /// 4CC (first occurrence wins — pitm/iref/iloc appear at most once).
    private static func childBoxPayloads(in bytes: [UInt8], range: Range<Int>) -> [String: Range<Int>] {
        var result: [String: Range<Int>] = [:]
        var pos = range.lowerBound
        while pos + 8 <= range.upperBound {
            guard let size32 = readU32(bytes, pos), let t = read4CC(bytes, pos + 4) else { break }
            var header = 8
            var boxSize = size32
            if size32 == 1 {
                guard let large = readU64(bytes, pos + 8) else { break }
                boxSize = large
                header = 16
            } else if size32 == 0 {
                boxSize = range.upperBound - pos
            }
            guard boxSize >= header, range.upperBound - pos >= boxSize else { break }
            if result[t] == nil {
                result[t] = (pos + header)..<(pos + boxSize)
            }
            pos += boxSize
        }
        return result
    }

    // MARK: Item boxes

    /// `pitm` — primary item id (u16 in version 0, u32 in version 1+).
    private static func parsePrimaryItemID(_ bytes: [UInt8], _ payload: Range<Int>) -> Int? {
        guard payload.count >= 6 else { return nil }
        let version = bytes[payload.lowerBound]
        if version == 0 {
            return (Int(bytes[payload.lowerBound + 4]) << 8) | Int(bytes[payload.lowerBound + 5])
        }
        return readU32(bytes, payload.lowerBound + 4)
    }

    /// `iref` — find the item that carries a `thmb` reference TO the
    /// primary item; that item is the embedded thumbnail.
    private static func parseThumbItemID(_ bytes: [UInt8], _ payload: Range<Int>, primaryID: Int) -> Int? {
        guard payload.count >= 4 else { return nil }
        let version = bytes[payload.lowerBound]
        let idSize = version == 0 ? 2 : 4
        func readID(_ p: Int) -> Int? {
            if idSize == 2 {
                guard p + 2 <= payload.upperBound else { return nil }
                return (Int(bytes[p]) << 8) | Int(bytes[p + 1])
            }
            guard p + 4 <= payload.upperBound else { return nil }
            return readU32(bytes, p)
        }
        var pos = payload.lowerBound + 4
        while pos + 8 <= payload.upperBound {
            guard let boxSize = readU32(bytes, pos), let t = read4CC(bytes, pos + 4),
                  boxSize >= 8, payload.upperBound - pos >= boxSize else { return nil }
            if t == "thmb" {
                let inner = pos + 8
                guard let fromID = readID(inner),
                      inner + idSize + 2 <= payload.upperBound else { return nil }
                let count = (Int(bytes[inner + idSize]) << 8) | Int(bytes[inner + idSize + 1])
                var toPos = inner + idSize + 2
                for _ in 0..<min(count, 64) {
                    guard let toID = readID(toPos) else { return nil }
                    if toID == primaryID { return fromID }
                    toPos += idSize
                }
            }
            pos += boxSize
        }
        return nil
    }

    /// `iloc` — locate `itemID`'s extents and check every one of them ends
    /// within the prefix. Construction method 0 (file offsets) is checked
    /// against the prefix length; method 1 (idat — lives inside the already
    /// fully-contained meta box) passes; method 2 / external data
    /// references / zero-length ("to EOF") extents fail closed.
    private static func thumbExtentsContained(_ bytes: [UInt8], _ payload: Range<Int>, itemID: Int, prefixSize: Int) -> Bool {
        var r = RTVBEReader(bytes, payload)
        guard let versionByte = r.u8(), r.skip(3),
              let sizesA = r.u8(), let sizesB = r.u8() else { return false }
        let version = versionByte
        let offsetSize = sizesA >> 4
        let lengthSize = sizesA & 0xF
        let baseOffsetSize = sizesB >> 4
        let indexSize = sizesB & 0xF
        guard [0, 4, 8].contains(offsetSize),
              [0, 4, 8].contains(lengthSize),
              [0, 4, 8].contains(baseOffsetSize) else { return false }

        let itemCount: Int
        if version < 2 {
            guard let c = r.uint(2) else { return false }
            itemCount = c
        } else {
            guard let c = r.uint(4) else { return false }
            itemCount = c
        }
        guard itemCount >= 0, itemCount < 4096 else { return false }

        for _ in 0..<itemCount {
            let id: Int
            if version < 2 {
                guard let v = r.uint(2) else { return false }
                id = v
            } else {
                guard let v = r.uint(4) else { return false }
                id = v
            }
            var constructionMethod = 0
            if version == 1 || version == 2 {
                guard let cm = r.uint(2) else { return false }
                constructionMethod = cm & 0xF
            }
            guard let dataRefIndex = r.uint(2),
                  let baseOffset = r.uint(baseOffsetSize),
                  let extentCount = r.uint(2),
                  extentCount >= 0, extentCount < 256 else { return false }

            let isTarget = (id == itemID)
            if isTarget {
                // Method 1 = extents live in the idat box inside meta,
                // which we already verified is fully contained. Method 2
                // (item-relative) is exotic — fail closed.
                if constructionMethod == 2 { return false }
                if dataRefIndex != 0 { return false } // external file
                if extentCount == 0 { return false }
            }
            for _ in 0..<extentCount {
                if (version == 1 || version == 2), indexSize > 0 {
                    guard r.skip(Int(indexSize)) else { return false }
                }
                guard let extentOffset = r.uint(Int(offsetSize)),
                      let extentLength = r.uint(Int(lengthSize)) else { return false }
                if isTarget, constructionMethod == 0 {
                    if extentLength == 0 { return false } // "to end of file"
                    // Cap each term before summing so hostile iloc values
                    // can't overflow Int (which would trap). Anything past
                    // 1 TiB is garbage for our purposes anyway.
                    let cap = 1 << 40
                    if baseOffset > cap || extentOffset > cap || extentLength > cap { return false }
                    if baseOffset + extentOffset + extentLength > prefixSize { return false }
                }
            }
            if isTarget { return true }
        }
        return false
    }
}

/// Bounds-checked big-endian reader over a byte range. Reads that would
/// cross the range end (or overflow Int) return nil so BMFF parsing on
/// corrupt input degrades to "not verifiable" instead of trapping.
private struct RTVBEReader {
    private let bytes: [UInt8]
    private var pos: Int
    private let end: Int

    init(_ bytes: [UInt8], _ range: Range<Int>) {
        self.bytes = bytes
        self.pos = range.lowerBound
        self.end = range.upperBound
    }

    mutating func u8() -> Int? {
        guard pos < end else { return nil }
        defer { pos += 1 }
        return Int(bytes[pos])
    }

    mutating func skip(_ n: Int) -> Bool {
        guard n >= 0, end - pos >= n else { return false }
        pos += n
        return true
    }

    /// Big-endian unsigned integer of `n` bytes (0 → 0). Refuses values
    /// that would not fit in a non-negative Int.
    mutating func uint(_ n: Int) -> Int? {
        guard n >= 0, n <= 8, end - pos >= n else { return nil }
        var value = 0
        for i in 0..<n {
            guard value <= (Int.max >> 8) else { return nil }
            value = (value << 8) | Int(bytes[pos + i])
        }
        pos += n
        return value
    }
}


// MARK: - Per-file retry backoff

/// Exponential backoff with a retry cap, per key (remote + path). Used so a file
/// that no longer exists (or never decodes) is not requested again and again.
nonisolated final class RemoteFetchBackoff: @unchecked Sendable {
    static let shared = RemoteFetchBackoff()

    private let lock = NSLock()
    private var failures: [String: (count: Int, last: Date)] = [:]
    let baseDelay: TimeInterval
    let maxDelay: TimeInterval
    let maxFailures: Int
    private let maxTracked = 5000

    init(baseDelay: TimeInterval = 15, maxDelay: TimeInterval = 3600, maxFailures: Int = 8) {
        self.baseDelay = baseDelay; self.maxDelay = maxDelay; self.maxFailures = maxFailures
    }

    /// Seconds to wait after `count` consecutive failures.
    func delay(afterFailures count: Int) -> TimeInterval {
        guard count > 0 else { return 0 }
        return min(maxDelay, baseDelay * pow(2, Double(count - 1)))
    }

    func shouldAttempt(_ key: String, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let f = failures[key] else { return true }
        if f.count >= maxFailures { return false }   // gave up until the app restarts
        return now.timeIntervalSince(f.last) >= delay(afterFailures: f.count)
    }

    func recordFailure(_ key: String, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        if failures.count >= maxTracked, failures[key] == nil { failures.removeAll(keepingCapacity: true) }
        failures[key] = ((failures[key]?.count ?? 0) + 1, now)
    }

    func recordSuccess(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        failures[key] = nil
    }
}
