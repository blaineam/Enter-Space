//
//  PhotosRAWLoader.swift
//  Enter Space
//
//  REAL RAW decode for the Photos full-screen viewer.
//
//  The grid (and the viewer's instant first frame) deliberately shows the
//  RAW file's EMBEDDED JPEG preview — RemoteThumbnailView's verified-embedded
//  fast path — because a full RAW develop is far too heavy per cell. But the
//  embedded preview is often half-resolution, over-sharpened, and not the
//  actual raw develop, so the full-screen viewer must not stop there.
//
//  Two pieces live here:
//
//    • `PhotosRAWLoader` — fetch the FULL RAW bytes (offline stored copy
//      first, else the rclone RC HTTPS listener with a byte-progress
//      callback, capped at 150 MB), develop them with CIRAWFilter (proper
//      demosaic at default develop settings, `scaleFactor` sized to the
//      viewer's pixels so a 61 MP file never decodes full-res unless
//      zoomed), fall back to an ImageIO full-image decode for formats
//      CIRAWFilter rejects, and memory-cache the result keyed
//      `id|rawdev|pixels`.
//
//    • `PhotosRAWStillView` — the viewer's `.raw` media content: the
//      embedded preview renders IMMEDIATELY (existing pipeline), a small
//      "Developing RAW…" glass pill shows while the true decode runs, then
//      the developed image cross-fades in. Zooming past ~1.5x re-develops at
//      a higher scale factor for genuine pixel detail.
//
//  iOS/macOS only — excluded from EnterSpaceTV (new PhotosLibrary files are
//  not in the tvOS membership list; the `#if !os(tvOS)` guard is belt and
//  suspenders per folder convention).
//

#if !os(tvOS)

import SwiftUI
import CoreImage
import ImageIO

// MARK: - Loader

/// Fetch + develop pipeline for full-size RAW decodes. Stateless except for
/// the process-wide developed-image cache and the native-size record the
/// info panel reads.
enum PhotosRAWLoader {

    /// Hard ceiling for the full-file fetch. Camera RAW is typically
    /// 20–80 MB; anything past this is refused and the viewer keeps the
    /// embedded preview.
    nonisolated static let maxFetchBytes: Int64 = 150 * 1024 * 1024

    /// Never ask Core Image for more than this on the long side, even fully
    /// zoomed — stays comfortably inside Metal texture limits and keeps a
    /// single develop under ~270 MB of RGBA.
    nonisolated static let maxDecodePixels: CGFloat = 8192

    // MARK: Developed-image memory cache

    /// Keyed `id|rawdev|<longSidePixels>`, cost = decoded pixel bytes.
    /// 256 MB holds a handful of viewer-size develops (a 3200 px develop is
    /// ~27 MB) so stepping back and forth never re-decodes.
    private nonisolated(unsafe) static let cache: NSCache<NSString, PLPlatformImage> = {
        let cache = NSCache<NSString, PLPlatformImage>()
        cache.totalCostLimit = 256 * 1024 * 1024
        return cache
    }()

    private nonisolated static func cacheKey(id: String, pixels: CGFloat) -> NSString {
        "\(id)|rawdev|\(Int(pixels))" as NSString
    }

    /// Synchronous cache probe so a revisited item renders its develop on
    /// the first frame with no async hop.
    nonisolated static func cachedImage(id: String, longSidePixels: CGFloat) -> PLPlatformImage? {
        cache.object(forKey: cacheKey(id: id, pixels: longSidePixels))
    }

    // MARK: Native-size record (info panel)

    /// True sensor dimensions discovered during develop, keyed by item id.
    /// The info panel prefers these over the indexed dimensions when they
    /// differ (the index often carries the embedded preview's size).
    private nonisolated(unsafe) static var nativeSizes: [String: CGSize] = [:]
    private nonisolated static let nativeSizesLock = NSLock()

    nonisolated static func nativeSize(forItemID id: String) -> CGSize? {
        nativeSizesLock.lock()
        defer { nativeSizesLock.unlock() }
        return nativeSizes[id]
    }

    private nonisolated static func recordNativeSize(_ size: CGSize, forItemID id: String) {
        guard size.width > 0, size.height > 0 else { return }
        nativeSizesLock.lock()
        nativeSizes[id] = size
        nativeSizesLock.unlock()
    }

    // MARK: Entry point

    /// Develop `item`'s RAW data at (up to) `longSidePixels` on the long
    /// side. Bytes come from the offline stored original when present, else
    /// a full-file fetch over the RC listener (`onProgress` receives the
    /// download fraction 0…1). Returns nil on any failure — the caller keeps
    /// showing the embedded preview. Cancellation-safe: the fetch aborts
    /// promptly and no state is left behind.
    nonisolated static func developedImage(
        for item: MediaIndexItem,
        longSidePixels: CGFloat,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> PLPlatformImage? {
        let target = min(max(longSidePixels, 256), maxDecodePixels)
        let key = cacheKey(id: item.id, pixels: target)
        if let hit = cache.object(forKey: key) { return hit }

        // Bytes: offline stored decrypted original first (zero network),
        // else the full-file fetch. The URL variant lets Core Image stream
        // from disk instead of holding the whole file in memory.
        var localURL: URL?
        var data: Data?
        localURL = await PhotosOfflineMedia.fileURLIfStored(item)
        if localURL == nil {
            data = await fetchFullFile(item: item, onProgress: onProgress)
            guard data != nil else { return nil }
        }
        if Task.isCancelled { return nil }

        let itemID = item.id
        let developed = await Task.detached(priority: .userInitiated) { () -> PLPlatformImage? in
            develop(localURL: localURL, data: data, itemID: itemID, longSidePixels: target)
        }.value

        if let developed {
            cache.setObject(developed, forKey: key, cost: pixelCost(of: developed))
        }
        return developed
    }

    private nonisolated static func pixelCost(of image: PLPlatformImage) -> Int {
        let size = image.size
        return max(1, Int(size.width) * Int(size.height)) * 4
    }

    // MARK: Fetch (full file, byte progress)

    /// Full-file download over the RC HTTPS listener, streamed in chunks so
    /// the caller gets byte progress and cancellation aborts mid-transfer.
    /// Refuses files past `maxFetchBytes` (both up-front from the index size
    /// and defensively while streaming).
    private nonisolated static func fetchFullFile(
        item: MediaIndexItem,
        onProgress: (@Sendable (Double) -> Void)?
    ) async -> Data? {
        if item.size > maxFetchBytes { return nil }
        guard let url = PhotosRCStream.url(remote: item.remote, path: item.path),
              let auth = PhotosRCStream.authHeader() else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        do {
            let (bytes, response) = try await CertificateTrustHelper.sharedTrustingSession.bytes(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else { return nil }
            let expected = response.expectedContentLength
            let total = expected > 0 ? expected : (item.size > 0 ? item.size : 0)
            if total > maxFetchBytes { return nil }

            var data = Data()
            data.reserveCapacity(total > 0 ? Int(total) : 8 << 20)
            var chunk = [UInt8]()
            let chunkSize = 128 * 1024
            chunk.reserveCapacity(chunkSize)
            for try await byte in bytes {
                chunk.append(byte)
                if chunk.count >= chunkSize {
                    data.append(contentsOf: chunk)
                    chunk.removeAll(keepingCapacity: true)
                    if Int64(data.count) > maxFetchBytes { return nil }
                    if total > 0 {
                        onProgress?(min(Double(data.count) / Double(total), 1))
                    }
                }
            }
            data.append(contentsOf: chunk)
            if Int64(data.count) > maxFetchBytes { return nil }
            onProgress?(1)
            return data
        } catch {
            // Cancellation lands here too — nil means "keep the preview".
            return nil
        }
    }

    // MARK: Develop

    /// Shared Core Image context (Metal-backed on both platforms). No
    /// intermediate caching: every develop is a one-shot render.
    private nonisolated static let ciContext =
        CIContext(options: [.cacheIntermediates: false])

    /// CIRAWFilter develop (proper demosaic, default develop settings) with
    /// an ImageIO full-image fallback for formats it rejects. Runs off the
    /// main actor (see the detached hop in `developedImage`).
    private nonisolated static func develop(
        localURL: URL?, data: Data?, itemID: String, longSidePixels: CGFloat
    ) -> PLPlatformImage? {
        let filter: CIRAWFilter?
        if let localURL {
            filter = CIRAWFilter(imageURL: localURL)
        } else if let data {
            filter = CIRAWFilter(imageData: data, identifierHint: nil)
        } else {
            filter = nil
        }

        if let filter {
            let native = filter.nativeSize
            let nativeLong = max(native.width, native.height)
            if nativeLong > 0 {
                recordNativeSize(native, forItemID: itemID)
                filter.scaleFactor = Float(min(1, longSidePixels / nativeLong))
            }
            if let output = filter.outputImage {
                let extent = output.extent.integral
                if !extent.isEmpty, extent.width < 1e6, extent.height < 1e6,
                   let cg = ciContext.createCGImage(output, from: extent) {
                    return platformImage(cg)
                }
            }
        }

        // Fallback: ImageIO full-image decode (FromImageAlways = the MAIN
        // image, never the embedded preview) for RAW flavors CIRAWFilter
        // won't take. WithTransform applies EXIF orientation.
        let source: CGImageSource?
        if let localURL {
            source = CGImageSourceCreateWithURL(localURL as CFURL, nil)
        } else if let data {
            source = CGImageSourceCreateWithData(data as CFData, nil)
        } else {
            source = nil
        }
        guard let source else { return nil }
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? Int,
           let h = props[kCGImagePropertyPixelHeight] as? Int {
            recordNativeSize(CGSize(width: w, height: h), forItemID: itemID)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longSidePixels,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              cg.width > 0, cg.height > 0 else {
            return nil
        }
        return platformImage(cg)
    }

    private nonisolated static func platformImage(_ cg: CGImage) -> PLPlatformImage {
        #if canImport(UIKit)
        return UIImage(cgImage: cg)
        #else
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }
}

// MARK: - Viewer media content for `.raw`

/// The full-screen viewer's `.raw` still: embedded preview instantly
/// (current pipeline), true RAW develop cross-faded in when ready, with the
/// zoom container intact — zooming past ~1.5x re-develops at a higher scale
/// factor so pixel-peeping shows real sensor detail.
struct PhotosRAWStillView: View {
    let item: MediaIndexItem
    let library: any PhotosLibraryDataSource
    var isCurrent: Bool = true
    var onSingleTap: (() -> Void)? = nil

    @Environment(\.displayScale) private var displayScale

    @State private var developed: PLPlatformImage?
    /// Long-side pixels of the current `developed` image (0 = none yet).
    @State private var developedPixels: CGFloat = 0
    /// Download fraction while the full file transfers; nil = local/offline
    /// bytes or not yet known (indeterminate spinner).
    @State private var fetchFraction: Double?
    @State private var developing = false
    /// The base develop failed (unsupported/oversized/offline-and-gone) —
    /// stop retrying and keep the embedded preview for this visit.
    @State private var failed = false
    /// In-flight zoom re-develop, replaced when the user zooms further.
    @State private var redevelopTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geo in
            PhotosZoomableView(
                isCurrent: isCurrent,
                onSingleTap: onSingleTap,
                onZoomScaleChanged: { scale in
                    redevelopForZoom(scale, viewport: geo.size)
                }
            ) {
                ZStack {
                    // Embedded preview — identical to the non-RAW still path,
                    // so the first frame matches what shipped before.
                    PhotosThumbImage(item: item, library: library, targetSize: 1024, fit: true)
                    if let developed {
                        RAWDevelopedLayer(image: developed)
                            .aspectRatio(contentMode: .fit)
                            .transition(.opacity)
                    }
                }
            }
            .overlay(alignment: .bottom) { statusPill }
            .task(id: baseTaskKey(viewport: geo.size)) {
                await developBase(viewport: geo.size)
            }
        }
        .onChange(of: isCurrent) { _, current in
            if !current {
                redevelopTask?.cancel()
                redevelopTask = nil
            }
        }
        .onDisappear {
            redevelopTask?.cancel()
            redevelopTask = nil
        }
    }

    // MARK: Status pill

    /// Small glass pill while the true decode is on its way: a byte-progress
    /// ring during the download, an indeterminate spinner while developing.
    @ViewBuilder
    private var statusPill: some View {
        if developing && developed == nil {
            HStack(spacing: 8) {
                if let fraction = fetchFraction, fraction < 1 {
                    OfflineProgressRing(fraction: fraction, size: 14, lineWidth: 2)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
                Text("Developing RAW…")
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .padding(.bottom, 24)
            .allowsHitTesting(false)
            .transition(.opacity)
        }
    }

    // MARK: Develop orchestration

    /// Viewer-size decode target: the viewport's long side in PIXELS,
    /// bucketed to 512 so window resizes don't thrash the cache.
    private func baseTargetPixels(viewport: CGSize) -> CGFloat {
        let longSide = max(viewport.width, viewport.height) * max(displayScale, 1)
        let clamped = min(max(longSide, 1024), 4096)
        return (clamped / 512).rounded(.up) * 512
    }

    private func baseTaskKey(viewport: CGSize) -> String {
        "\(item.id)|\(isCurrent)|\(Int(baseTargetPixels(viewport: viewport)))"
    }

    private func developBase(viewport: CGSize) async {
        // Only the CURRENT page develops (the iOS pager builds neighbors
        // too — those must not each pull a 60 MB file).
        guard isCurrent, viewport.width > 0, viewport.height > 0 else { return }
        let target = baseTargetPixels(viewport: viewport)
        if developed != nil, developedPixels >= target { return }
        if let hit = PhotosRAWLoader.cachedImage(id: item.id, longSidePixels: target) {
            developed = hit
            developedPixels = target
            return
        }
        guard !failed else { return }

        developing = true
        fetchFraction = nil
        defer { developing = false }
        let image = await PhotosRAWLoader.developedImage(
            for: item,
            longSidePixels: target,
            onProgress: { fraction in
                Task { @MainActor in fetchFraction = fraction }
            }
        )
        guard !Task.isCancelled else { return }
        if let image {
            withAnimation(.easeInOut(duration: 0.35)) {
                developed = image
            }
            developedPixels = target
        } else {
            failed = true
        }
    }

    /// Zooming past ~1.5x re-develops at a higher scale factor (capped at
    /// the sensor's native size and the global decode ceiling). The current
    /// develop stays up until the sharper one lands.
    private func redevelopForZoom(_ scale: CGFloat, viewport: CGSize) {
        guard scale > 1.5, developed != nil, !failed else { return }
        var target = baseTargetPixels(viewport: viewport) * scale
        if let native = PhotosRAWLoader.nativeSize(forItemID: item.id) {
            target = min(target, max(native.width, native.height))
        }
        target = min((target / 512).rounded(.up) * 512, PhotosRAWLoader.maxDecodePixels)
        guard target > developedPixels else { return }

        redevelopTask?.cancel()
        let item = self.item
        redevelopTask = Task { @MainActor in
            let image = await PhotosRAWLoader.developedImage(
                for: item, longSidePixels: target
            )
            guard !Task.isCancelled, let image else { return }
            developed = image
            developedPixels = target
        }
    }
}

/// Renders the developed image with the SAME layout as the preview
/// (`PhotosThumbImage(fit: true)`): whole image at its own aspect ratio. It
/// used to aspect-FILL into a GeometryReader frame, which cropped every
/// developed RAW to the (square-ish) proposed frame.
private struct RAWDevelopedLayer: View {
    let image: PLPlatformImage

    var body: some View {
        plImage(image)
            .resizable()
            .aspectRatio(contentMode: .fit)
    }

    private func plImage(_ img: PLPlatformImage) -> Image {
        #if canImport(UIKit)
        return Image(uiImage: img)
        #else
        return Image(nsImage: img)
        #endif
    }
}

#endif
