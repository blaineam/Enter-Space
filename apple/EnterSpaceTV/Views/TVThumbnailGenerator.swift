//
//  TVThumbnailGenerator.swift
//  EnterSpaceTV
//
//  On-TV thumbnail generation for Photos grid items whose source never had
//  a peer-published thumb: light/partial publishes carry NO thumbs and TV
//  self-scans publish metadata-only slices, so the pull cache comes back
//  empty and grids used to render placeholders forever. This is the FINAL
//  fallback in `TVPhotosCoordinator.thumbnail(for:)` — generate the
//  thumbnail on the TV from the original file over the loopback rclone RC
//  HTTPS listener (same URL + Basic-auth pattern as TVMediaItems /
//  TVTheaterPlayerModel):
//
//    * images: ranged prefix fetch (256 KB; 2 MB for RAW) and decode ONLY a
//      provably complete embedded preview via `EmbeddedThumbnailDecoder`
//      (JPEG SOI/EOI blob scan, HEIC iloc extent walk — a truncated main-
//      image decode is impossible by construction), else a full-file fetch
//      when the file is ≤ 25 MB, else nil → placeholder;
//    * videos: AVAssetImageGenerator first-frame over the streaming asset
//      (keyframe-tolerant so it never pulls a whole GOP).
//
//  Results return as encoded JPEG `Data` so the coordinator can both decode
//  for display and seal the bytes into the encrypted local mirror (the
//  thumbnail then persists and counts as cached on every later lookup).
//  Concurrency is bounded to 4 in flight (same discipline as the iOS/macOS
//  RemoteThumbnailView throttle) and every await honors task cancellation,
//  so a cell scrolling off-screen abandons its fetch.
//

import Foundation
import UIKit
import AVFoundation
import CoreMedia
import MediaStream

/// Bounds the number of concurrent on-TV thumbnail generations so a
/// fast-scrolling grid can't saturate the loopback rclone server (which
/// also serves playback and the file browser).
private actor TVThumbnailGenerateThrottle {
    static let shared = TVThumbnailGenerateThrottle()
    private var active = 0
    private let maxConcurrent = 4

    func acquire() async {
        while active >= maxConcurrent {
            await Task.yield()
            try? await Task.sleep(nanoseconds: 50_000_000) // 50 ms
        }
        active += 1
    }

    func release() {
        if active > 0 { active -= 1 }
    }
}

enum TVThumbnailGenerator {

    /// Rendered pixel side — comfortably above the 300×200pt grid card so
    /// focus-scaled cards stay crisp.
    nonisolated static let maxPixelSize: CGFloat = 512

    /// JPEG EXIF thumbs live in APP1 right at the start — 256 KB suffices.
    private static let imagePrefixBytes = 256 * 1024
    /// Camera RAW carries its embedded JPEG preview further in — 2 MB
    /// covers the common case.
    private static let rawPrefixBytes = 2 * 1024 * 1024
    /// Ceiling for the full-file fallback fetch (only reached when the
    /// ranged prefix had no verifiable embedded thumbnail). Larger files
    /// show the typed placeholder instead — never a surprise multi-GB
    /// download per grid cell.
    private static let fullFetchMaxBytes: Int64 = 25 * 1024 * 1024

    /// RAW extensions whose embedded preview sits past the 256 KB JPEG
    /// prefix (belt-and-braces alongside `MediaIndexItem.Kind.raw`).
    private static let rawExtensions: Set<String> = [
        "dng", "cr2", "cr3", "nef", "arw", "orf", "raf", "rw2", "pef", "srw", "x3f",
    ]

    /// Generate a thumbnail JPEG for one indexed item. Returns nil when no
    /// safe thumbnail could be produced (caller keeps the placeholder).
    static func thumbnailJPEG(
        remote: String, path: String, kind: MediaIndexItem.Kind, fileSize: Int64
    ) async -> Data? {
        // Screenshot automation never touches the network.
        if EnterSpaceScreenshotMode.isActive { return nil }
        await TVThumbnailGenerateThrottle.shared.acquire()
        defer { Task { await TVThumbnailGenerateThrottle.shared.release() } }
        if Task.isCancelled { return nil }

        switch kind {
        case .video:
            return await videoFirstFrameJPEG(remote: remote, path: path)
        case .photo, .live, .raw, .screenshot, .pano360, .panorama:
            let ext = (path as NSString).pathExtension.lowercased()
            let isRAW = kind == .raw || rawExtensions.contains(ext)
            return await imageThumbnailJPEG(
                remote: remote, path: path, isRAW: isRAW, fileSize: fileSize)
        }
    }

    // MARK: - URL / auth (mirrors TVRemoteFileMediaItem)

    /// Loopback rclone RC HTTPS URL for the original file. The HTTP listener
    /// is no longer bound (HTTPS-only migration), so this hits
    /// `https://127.0.0.1:<httpsPort>` and lets `sharedTrustingSession`
    /// handle the self-signed-cert pin.
    private static func buildURL(remote: String, path: String) -> URL? {
        let rclone = Rclone.getInstance()
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path

        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(rclone.httpsPort)
        components.path = "/[\(remote):]/\(cleanPath)"
        return components.url
    }

    private static func authHeader() -> String? {
        let password = Rclone.getInstance().sharedPassword
        guard !password.isEmpty,
              let data = "\(defaultUser):\(password)".data(using: .utf8) else {
            return nil
        }
        return "Basic \(data.base64EncodedString())"
    }

    // MARK: - Image

    private static func imageThumbnailJPEG(
        remote: String, path: String, isRAW: Bool, fileSize: Int64
    ) async -> Data? {
        guard let url = buildURL(remote: remote, path: path),
              let auth = authHeader() else { return nil }

        // 1) Ranged prefix probe — decode ONLY a provably complete embedded
        //    preview (or the whole file, when the range response turns out
        //    to cover it).
        let prefixBytes = isRAW ? rawPrefixBytes : imagePrefixBytes
        var rangedRequest = URLRequest(url: url)
        rangedRequest.timeoutInterval = 15
        rangedRequest.setValue(auth, forHTTPHeaderField: "Authorization")
        rangedRequest.setValue("bytes=0-\(prefixBytes - 1)", forHTTPHeaderField: "Range")

        if let (data, response) = try? await CertificateTrustHelper.sharedTrustingSession
            .data(for: rangedRequest),
           let http = response as? HTTPURLResponse,
           http.statusCode == 206 || http.statusCode == 200 {
            let coversWholeFile = EmbeddedThumbnailDecoder.responseCoversWholeFile(
                http, receivedBytes: data.count)
            // ImageIO work off the main actor — heavy enough to jank focus
            // scrolling otherwise. JPEG Data crosses back, never a CGImage.
            let jpeg = await Task.detached(priority: .utility) { () -> Data? in
                if coversWholeFile {
                    return EmbeddedThumbnailDecoder.jpegThumbnail(
                        fromComplete: data, maxPixelSize: maxPixelSize)
                }
                return EmbeddedThumbnailDecoder.jpegThumbnail(
                    fromVerifiedPrefix: data, maxPixelSize: maxPixelSize)
            }.value
            if let jpeg { return jpeg }
        }
        if Task.isCancelled { return nil }

        // 2) Full-file fallback for formats with no embedded thumbnail (most
        //    PNGs) or where the prefix didn't provably contain one — capped
        //    so a huge file shows the placeholder instead.
        guard fileSize > 0, fileSize <= fullFetchMaxBytes else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = isRAW ? 30 : 15
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession
                .data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else { return nil }
            return await Task.detached(priority: .utility) {
                EmbeddedThumbnailDecoder.jpegThumbnail(
                    fromComplete: data, maxPixelSize: maxPixelSize)
            }.value
        } catch {
            return nil
        }
    }

    // MARK: - Video

    /// First-frame JPEG over the streaming asset. `makeForRCStream` rewrites
    /// loopback HTTPS to the sentinel scheme so the resource loader handles
    /// the self-signed-cert TLS; skipping precise timing avoids the
    /// tail-seek on non-faststart MP4s, and infinite tolerance lets the
    /// generator use the nearest keyframe instead of pulling a whole GOP.
    private static func videoFirstFrameJPEG(remote: String, path: String) async -> Data? {
        guard let url = buildURL(remote: remote, path: path),
              let auth = authHeader() else { return nil }

        let asset = AVURLAsset.makeForRCStream(url: url, options: [
            "AVURLAssetHTTPHeaderFieldsKey": ["Authorization": auth],
            AVURLAssetPreferPreciseDurationAndTimingKey: false
        ])
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity

        let time = CMTime(seconds: 1.0, preferredTimescale: 600)
        do {
            let (cg, _) = try await generator.image(at: time)
            return UIImage(cgImage: cg).jpegData(compressionQuality: 0.85)
        } catch {
            return nil
        }
    }
}
