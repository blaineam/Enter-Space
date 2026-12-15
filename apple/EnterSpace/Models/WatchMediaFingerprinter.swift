//
//  WatchMediaFingerprinter.swift
//  Enter Space
//
//  Two pre-sync gates for watch media:
//
//   1. VR / 360 detection — the watchOS player can't render spherical or
//      stereoscopic (SBS / over-under / fisheye / equirect) projections, so a
//      VR clip on the wrist is just a warped mess. We detect VR by filename
//      convention (free) and, for video, by spherical metadata + extreme aspect
//      ratio, and skip those items entirely.
//
//   2. Perceptual de-duplication — libraries often hold the same shot many
//      times (re-exports, alternate crops, format variants). A 64-bit dHash of
//      the image (or a representative video frame) lets the engine keep one copy
//      and drop visually-identical siblings, so the watch isn't filled with
//      duplicates.
//
//  Fingerprints are cached on disk keyed by remote|path|version so the
//  decode-once cost isn't paid every sync.
//

import Foundation
import AVFoundation
import ImageIO
import CoreGraphics

public struct WatchMediaFingerprint: Codable, Sendable {
    /// The watch can't render this (spherical / stereoscopic) — skip it.
    public var isVR: Bool
    /// 64-bit perceptual hash (dHash) of the image / representative frame.
    /// 0 means "couldn't compute" — never deduplicated against.
    public var phash: UInt64

    public init(isVR: Bool, phash: UInt64) { self.isVR = isVR; self.phash = phash }
}

enum WatchMediaFingerprinter {

    // MARK: VR / 360 detection

    /// Filename markers that reliably indicate a VR/stereoscopic/360 asset.
    /// Deliberately conservative tokens (with separators) so a normal clip named
    /// e.g. "trip_180.mp4" isn't a false positive — the strong markers below are
    /// the ones VR tooling actually emits.
    private static let vrFilenameMarkers: [String] = [
        "_sbs", "-sbs", "sbs_", "half_sbs", "full_sbs", "half-sbs",
        "_ou_", "-ou-", "over_under", "over-under", "overunder", "_tb_", "-tb-",
        "fisheye", "equirect", "_eac", "_mkx",
        "vr180", "vr360", "_vr_", "-vr-",
        "_lr_180", "_lr180", "_tb_180", "_slr", "_lrf", "_360x180", "_180x180",
        "monoscopic", "stereoscopic", "_3dh", "_3dv", "_mono_360", "_stereo_360",
    ]

    static func filenameSuggestsVR(_ name: String) -> Bool {
        let n = name.lowercased()
        return vrFilenameMarkers.contains { n.contains($0) }
    }

    /// Deep video check: spherical metadata, OR an extreme aspect ratio that
    /// only SBS / over-under / equirect produce. Best-effort; never throws.
    static func videoLooksVR(asset: AVURLAsset) async -> Bool {
        // Spherical metadata (Google "Spherical Video" / RICOH / Insta360 etc).
        if let md = try? await asset.load(.metadata) {
            for item in md {
                let key = (item.key as? String) ?? item.identifier?.rawValue ?? ""
                let k = key.lowercased()
                if k.contains("spherical") || k.contains("stereo") || k.contains("projection") {
                    return true
                }
            }
        }
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize),
              size.width > 0, size.height > 0 else { return false }
        let aspect = Double(size.width / size.height)
        // SBS/equirect run ≥ ~2.4:1; over-under runs ≤ ~0.6:1. Normal video is
        // ~1.0–1.9. (2.0 equirect-mono is borderline, so require a little more.)
        return aspect >= 2.4 || aspect <= 0.6
    }

    // MARK: Perceptual hash (dHash)

    /// dHash: downscale to 9x8 grayscale, then each row's 8 adjacent-pixel
    /// comparisons become 8 bits → a 64-bit fingerprint. Robust to scale, mild
    /// compression, and small edits; cheap to compute and compare.
    static func dHash(_ cg: CGImage) -> UInt64 {
        let w = 9, h = 8
        var pixels = [UInt8](repeating: 0, count: w * h)
        let cs = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 0 }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var hash: UInt64 = 0
        var bit = 0
        for row in 0..<h {
            for col in 0..<(w - 1) {
                if pixels[row * w + col] < pixels[row * w + col + 1] { hash |= (1 << UInt64(bit)) }
                bit += 1
            }
        }
        return hash
    }

    /// Hamming distance between two dHashes (number of differing bits).
    static func hamming(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }

    private static func photoThumbnail(_ url: URL) -> CGImage? {
        autoreleasepool {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 32,
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        }
    }

    private static func photoThumbnail(data: Data) -> CGImage? {
        autoreleasepool {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 32,
            ]
            return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        }
    }

    private static func videoFrame(_ asset: AVURLAsset) async -> CGImage? {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 64, height: 64)
        let duration = (try? await asset.load(.duration)) ?? .zero
        let t = (duration.isValid && duration.seconds > 1.2)
            ? CMTime(seconds: 1, preferredTimescale: 600) : .zero
        if let img = try? await gen.image(at: t).image { return img }
        return try? await gen.image(at: .zero).image
    }

    // MARK: Fingerprint one file

    /// Compute the fingerprint for a plaintext media file. Best-effort: VR is
    /// detected first (cheap), and the perceptual hash is only computed for
    /// non-VR items (VR is skipped regardless, so its hash is irrelevant).
    static func fingerprint(fileURL: URL, name: String, kind: WatchMediaKind) async -> WatchMediaFingerprint {
        switch kind {
        case .audio:
            return WatchMediaFingerprint(isVR: false, phash: 0) // audio: no projection, no visual hash
        case .photo:
            if filenameSuggestsVR(name) { return WatchMediaFingerprint(isVR: true, phash: 0) }
            let cg = photoThumbnail(fileURL)
            return WatchMediaFingerprint(isVR: false, phash: cg.map(dHash) ?? 0)
        case .video:
            if filenameSuggestsVR(name) { return WatchMediaFingerprint(isVR: true, phash: 0) }
            let asset = AVURLAsset(url: fileURL)
            if await videoLooksVR(asset: asset) { return WatchMediaFingerprint(isVR: true, phash: 0) }
            let cg = await videoFrame(asset)
            return WatchMediaFingerprint(isVR: false, phash: cg.map(dHash) ?? 0)
        }
    }

    /// Fingerprint a still held in memory. ImageIO only ever reads the header
    /// and one downsampled thumbnail, so a still never needs to exist as a
    /// plaintext file on disk — decrypting it to a temp file dirtied the whole
    /// original's worth of pages per item and blew the process's daily
    /// disk-write allowance. Videos still need a seekable URL (AVFoundation),
    /// so they keep the file path.
    static func fingerprint(data: Data, name: String, kind: WatchMediaKind) -> WatchMediaFingerprint {
        switch kind {
        case .audio:
            return WatchMediaFingerprint(isVR: false, phash: 0)
        case .video:
            // Callers route videos to the fileURL variant; nothing to hash here.
            return WatchMediaFingerprint(isVR: filenameSuggestsVR(name), phash: 0)
        case .photo:
            if filenameSuggestsVR(name) { return WatchMediaFingerprint(isVR: true, phash: 0) }
            let cg = photoThumbnail(data: data)
            return WatchMediaFingerprint(isVR: false, phash: cg.map(dHash) ?? 0)
        }
    }
}
