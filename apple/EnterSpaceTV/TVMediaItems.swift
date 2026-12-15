//
//  TVMediaItems.swift
//  EnterSpaceTV
//
//  MediaItem conformance for remote files on tvOS.
//  Simplified version of RemoteFileMediaItem — uses rclone RC HTTP URL only.
//

import SwiftUI
import MediaStream
import AVFoundation
import CoreMedia
import ImageIO

/// tvOS-compatible media extensions. Mirrors what the iOS/macOS app
/// already accepts (in `EnterSpace/FileManager/MediaGalleryIntegration.swift`)
/// minus formats that genuinely don't work on tvOS — Flash (SWF) and a
/// couple of niche older containers. WebM is included because the
/// gallery falls back to WKWebView for it on every Apple platform.
///
/// If a user sees a known-good media file dropped from the browser,
/// add its extension here.
let tvImageExtensions: Set<String> = [
    // Standard formats
    "jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "webp", "ico",
    "heic", "heif", "svg", "avif",
    // JPEG variants / aliases
    "jfif", "jfi", "jpe",
    // JPEG 2000 (ImageIO native)
    "jp2", "j2k", "jpf", "jpx", "j2c", "jpm",
    // JPEG XL (ImageIO native — tvOS 17+)
    "jxl",
    // OpenEXR (ImageIO native)
    "exr",
    // Radiance HDR (ImageIO native)
    "hdr", "rgbe",
    // Truevision TGA (ImageIO native)
    "tga",
    // Adobe Photoshop (ImageIO native — flattened)
    "psd",
    // Portable Bitmap family
    "pbm", "pgm", "ppm", "pnm",
    // Apple Icon
    "icns",
    // QuickDraw PICT (legacy)
    "pct", "pict",
    // Silicon Graphics image
    "sgi",
    // Apple-supported RAW formats (ImageIO native)
    "raw", "dng",
    "cr2", "cr3", "crw",                    // Canon
    "nef", "nrw",                            // Nikon
    "arw", "srf", "sr2",                     // Sony
    "orf",                                    // Olympus
    "raf",                                    // Fujifilm
    "rw2",                                    // Panasonic
    "pef",                                    // Pentax
    "srw",                                    // Samsung
    "3fr",                                    // Hasselblad
    "iiq",                                    // Phase One
    "rwl",                                    // Leica
    "x3f",                                    // Sigma
    "kdc", "dcr",                             // Kodak
    "mrw",                                    // Minolta
    "erf",                                    // Epson
    "mef", "mos"                              // Mamiya / Leaf
]

let tvVideoExtensions: Set<String> = [
    "mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv",
    "webm",                                   // WebM via WKWebView fallback
    "mpeg", "mpg",                            // MPEG-1/-2 program stream
    "3gp", "3g2",                             // 3GPP / 3GPP2
    "qt",                                     // QuickTime legacy
    "dv"                                      // Digital Video (camcorder)
]

let tvAudioExtensions: Set<String> = [
    "mp3", "m4a", "aac", "wav", "flac", "ogg", "wma",
    "aiff", "aif",                            // AIFF
    "alac",                                   // Apple Lossless
    "opus",                                   // Opus
    "caf",                                    // Core Audio Format
    "ac3",                                    // Dolby Digital (AVFoundation native)
    "eac3", "ec3",                            // Dolby Digital Plus
    "m4r",                                    // iPhone ringtone
    "amr",                                    // Adaptive Multi-Rate
    "au", "snd",                              // NeXT/Sun audio
    "adts"                                    // AAC ADTS frames
]

let tvAnimatedExtensions: Set<String> = [
    // Only formats that are *always* animated. WebP/HEIC/HEIF can be
    // animated but are usually still images — those use the
    // `hasConfirmedAnimation` runtime check (sibling-jpg heuristic) to
    // promote to .animatedImage on a per-file basis.
    "gif", "apng"
]

/// MediaItem implementation for tvOS remote files
struct TVRemoteFileMediaItem: MediaItem {
    let id: UUID
    let type: MediaType
    let filename: String
    let displayFilename: String
    let fileSize: Int64
    let modTime: String

    let remote: String
    let remotePath: String

    /// Companion image URL for thumbnail/image loading
    let thumbnailURL: URL?
    /// Companion JSON sidecar URL, parsed lazily
    let sidecarURL: URL?
    /// VR projection type detected from filename
    let vrProjection: VRProjection?
    /// Whether animation was confirmed by sibling heuristic
    let hasConfirmedAnimation: Bool

    /// Lazily parsed sidecar metadata
    private var _sidecarMetadata: MediaSidecarMetadata?
    private var _sidecarLoaded = false

    var diskCacheKey: String? {
        DiskThumbnailCache.shared.cacheKey(for: "\(remote):\(remotePath)", modificationDate: nil)
    }

    var sourceURL: URL? {
        guard type == .animatedImage else { return nil }
        return buildHTTPURL()
    }

    init(remote: String, file: RemoteFile, basePath: String,
         thumbnailURL: URL? = nil, sidecarURL: URL? = nil,
         vrProjection: VRProjection? = nil, hasConfirmedAnimation: Bool = false) {
        self.id = UUID()
        self.remote = remote
        self.filename = file.name
        self.displayFilename = file.decodedDisplayName
        self.fileSize = file.size
        self.modTime = file.modTime
        self.thumbnailURL = thumbnailURL
        self.sidecarURL = sidecarURL
        self.vrProjection = vrProjection
        self.hasConfirmedAnimation = hasConfirmedAnimation

        // Build full remote path
        if basePath == "/" || basePath.isEmpty {
            self.remotePath = file.name
        } else {
            let clean = basePath.hasPrefix("/") ? String(basePath.dropFirst()) : basePath
            self.remotePath = "\(clean)/\(file.name)"
        }

        // Determine media type
        let ext = (file.name as NSString).pathExtension.lowercased()
        if tvVideoExtensions.contains(ext) {
            self.type = .video
        } else if tvAudioExtensions.contains(ext) {
            self.type = .audio
        } else if tvAnimatedExtensions.contains(ext) {
            self.type = .animatedImage
        } else if hasConfirmedAnimation && ["webp", "heic", "heif"].contains(ext) {
            self.type = .animatedImage
        } else {
            self.type = .image
        }
    }

    // MARK: - URL Construction

    private func buildHTTPURL() -> URL? {
        // No user:password in the URL — AVFoundation's resource loader
        // path doesn't propagate URL credentials through the sentinel
        // rewrite, and URLSession callers attach an Authorization header
        // explicitly via `buildAuthHeaders()`. Embedding user:pw in the
        // URL just confuses AVPlayer on tvOS without adding any auth.
        let rclone = Rclone.getInstance()
        let port = rclone.httpsPort

        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(port)
        components.path = "/[\(remote):]/\(remotePath)"

        return components.url
    }

    private func buildAuthHeaders() -> [String: String] {
        let password = Rclone.getInstance().sharedPassword
        let loginString = "\(defaultUser):\(password)"
        guard let loginData = loginString.data(using: .utf8) else { return [:] }
        let base64 = loginData.base64EncodedString()
        return ["Authorization": "Basic \(base64)"]
    }

    // MARK: - Sidecar Metadata

    private func loadSidecarMetadata() async -> MediaSidecarMetadata? {
        guard let url = sidecarURL else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        for (key, value) in buildAuthHeaders() {
            request.setValue(value, forHTTPHeaderField: key)
        }

        do {
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return nil }
            return try JSONDecoder().decode(MediaSidecarMetadata.self, from: data)
        } catch {
            return nil
        }
    }

    // MARK: - Embedded Artwork

    /// Attempts to load embedded artwork (album art / cover art) from a video or audio file
    private func loadEmbeddedArtwork() async -> PlatformImage? {
        guard type == .video || type == .audio else { return nil }
        guard let url = buildHTTPURL() else { return nil }

        let headers = buildAuthHeaders()
        let asset = AVURLAsset.makeForRCStream(url: url, options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers])
        return await Self.extractArtwork(from: asset)
    }

    /// Pull cover art / movie poster out of an asset, trying every metadata
    /// container that real-world MP4/M4V/audio files use. `.commonMetadata`
    /// alone misses .m4v iTunes-style artwork because AVFoundation does not
    /// always surface the `covr` atom through the common-key bridge.
    static func extractArtwork(from asset: AVAsset) async -> PlatformImage? {
        // 1. Common metadata — fast path, works for most properly-tagged audio.
        if let img = await artworkFrom(asset: asset, identifier: .commonIdentifierArtwork) { return img }

        // 2. iTunes-style metadata (M4V, M4A, M4B). The `covr` atom that
        // Handbrake/MetaX/iTunes write lives here. Apple's identifier for
        // it is `.iTunesMetadataCoverArt`.
        if let img = await artworkFrom(asset: asset, identifier: .iTunesMetadataCoverArt) { return img }

        // 3. QuickTime metadata artwork — older .mov / pre-iTunes-9 .m4v files.
        if let img = await artworkFrom(asset: asset, identifier: .quickTimeMetadataArtwork) { return img }

        // 4. ID3 (rare in MP4 but used by some transcoders that embed ID3v2
        // tags in the MP4 metadata atom). `.id3MetadataAttachedPicture`.
        if let img = await artworkFrom(asset: asset, identifier: .id3MetadataAttachedPicture) { return img }

        // 5. Last resort: walk every metadata format the file advertises
        // and pick the first item that decodes as an image. Catches files
        // whose artwork is under a non-standard identifier (e.g. some
        // custom Handbrake presets emit raw QuickTime metadata).
        if let formats = try? await asset.load(.availableMetadataFormats) {
            for format in formats {
                guard let items = try? await asset.loadMetadata(for: format) else { continue }
                for item in items {
                    guard let data = try? await item.load(.dataValue),
                          let image = PlatformImage(data: data) else { continue }
                    // Reject anything tiny — those are almost always covers
                    // mis-classified as raw PCM blobs or 1x1 placeholders.
                    if image.size.width >= 64 && image.size.height >= 64 {
                        return image
                    }
                }
            }
        }
        return nil
    }

    private static func artworkFrom(asset: AVAsset, identifier: AVMetadataIdentifier) async -> PlatformImage? {
        do {
            let items: [AVMetadataItem]
            if identifier == .commonIdentifierArtwork {
                items = try await asset.load(.commonMetadata)
                    .filter { $0.identifier == .commonIdentifierArtwork }
            } else {
                items = AVMetadataItem.metadataItems(
                    from: try await asset.load(.metadata),
                    filteredByIdentifier: identifier
                )
            }
            for item in items {
                if let data = try? await item.load(.dataValue),
                   let image = PlatformImage(data: data) {
                    return image
                }
            }
        } catch { }
        return nil
    }

    func loadThumbnail(targetSize: CGFloat) async -> PlatformImage? {
        if EnterSpaceScreenshotMode.isActive { return EnterSpaceScreenshotMode.demoImage(forPath: remotePath) }
        // Use companion thumbnail if available
        if let thumbURL = thumbnailURL {
            if let image = await loadImageFromURL(thumbURL) {
                return image
            }
        }

        // Try embedded artwork for video/audio
        if type == .video || type == .audio {
            if let artwork = await loadEmbeddedArtwork() {
                return artwork
            }
        }

        // For video, try extracting a frame
        if type == .video, let url = buildHTTPURL() {
            let headers = buildAuthHeaders()
            let asset = AVURLAsset.makeForRCStream(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: targetSize, height: targetSize)
            do {
                let (image, _) = try await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600))
                return UIImage(cgImage: image)
            } catch {
                return nil
            }
        }

        return nil
    }

    private func loadImageFromURL(_ url: URL) async -> PlatformImage? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        for (key, value) in buildAuthHeaders() {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return nil }
            return PlatformImage(data: data)
        } catch {
            return nil
        }
    }

    // MARK: - MediaItem Protocol

    func loadImage() async -> PlatformImage? {
        if EnterSpaceScreenshotMode.isActive { return EnterSpaceScreenshotMode.demoImage(forPath: remotePath) }
        // Use companion thumbnail if available
        let url: URL?
        if let thumbnailURL = thumbnailURL {
            url = thumbnailURL
        } else {
            url = buildHTTPURL()
        }
        guard let url = url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        for (key, value) in buildAuthHeaders() {
            request.setValue(value, forHTTPHeaderField: key)
        }

        do {
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return nil }
            return PlatformImage(data: data)
        } catch {
            return nil
        }
    }

    func loadVideoURL() async -> URL? {
        guard type == .video || type == .audio else { return nil }
        return buildHTTPURL()
    }

    func loadAudioURL() async -> URL? {
        guard type == .audio else { return nil }
        return buildHTTPURL()
    }

    func hasAudioTrack() async -> Bool {
        if let meta = await loadSidecarMetadata(), let hasAudio = meta.hasAudio {
            return hasAudio
        }
        return type == .audio || type == .video
    }

    func getCaption() async -> String? {
        if let meta = await loadSidecarMetadata(), let caption = meta.caption {
            return caption
        }
        // Try embedded title metadata
        if type == .video || type == .audio, let url = buildHTTPURL() {
            let headers = buildAuthHeaders()
            let asset = AVURLAsset.makeForRCStream(url: url, options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers])
            if let metadata = try? await asset.load(.commonMetadata) {
                let titleItems = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierTitle)
                if let titleItem = titleItems.first, let title = try? await titleItem.load(.stringValue), !title.isEmpty {
                    return title
                }
            }
        }
        return displayFilename
    }

    func getShareableItem() async -> Any? { nil }
    func loadAnimatedImageURL() async -> URL? { sourceURL }
    func loadAnimatedImageData() async -> Data? { nil }

    func getAnimatedImageDuration() async -> TimeInterval? {
        guard type == .animatedImage, let url = buildHTTPURL() else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        for (key, value) in buildAuthHeaders() {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (data, _) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let count = CGImageSourceGetCount(source)
            guard count > 1 else { return nil }
            var total: TimeInterval = 0
            for i in 0..<count {
                if let props = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [String: Any],
                   let gif = props[kCGImagePropertyGIFDictionary as String] as? [String: Any],
                   let delay = gif[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double ?? gif[kCGImagePropertyGIFDelayTime as String] as? Double {
                    total += delay
                } else {
                    total += 0.1
                }
            }
            return total > 0 ? total : nil
        } catch {
            return nil
        }
    }

    func getVideoDuration() async -> TimeInterval? {
        if let meta = await loadSidecarMetadata(), let duration = meta.duration {
            return duration
        }
        guard type == .video, let url = buildHTTPURL() else { return nil }
        let headers = buildAuthHeaders()
        let asset = AVURLAsset.makeForRCStream(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        do {
            let duration = try await asset.load(.duration)
            return duration.isNumeric ? duration.seconds : nil
        } catch {
            return nil
        }
    }

    func getAudioDuration() async -> TimeInterval? {
        guard type == .audio, let url = buildHTTPURL() else { return nil }
        let headers = buildAuthHeaders()
        let asset = AVURLAsset.makeForRCStream(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        do {
            let duration = try await asset.load(.duration)
            return duration.isNumeric ? duration.seconds : nil
        } catch {
            return nil
        }
    }

    func getAudioMetadata() async -> AudioMetadata? { nil }
}
