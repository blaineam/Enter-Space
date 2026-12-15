//
//  EncryptedComicPageMediaItem.swift
//  Enter Space
//
//  MediaItem implementation backed by an AES-GCM-encrypted page file. The
//  ciphertext on disk is opaque — only readable when paired with the
//  in-memory session key held by `ComicSessionRegistry`. Decryption
//  happens just-in-time per `loadImage` / `loadThumbnail` call, and the
//  plaintext bytes never touch disk (unless the user explicitly hits
//  Share, in which case we write a one-shot decrypted temp file with
//  cleanup-on-pop).
//
//  Disk caching is intentionally disabled (`diskCacheKey` returns nil)
//  so the MediaStream thumbnail cache can't persist plaintext PNGs of
//  the comic pages.
//

import Foundation
import CryptoKit
import MediaStream
import ImageIO

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

struct EncryptedComicPageMediaItem: MediaItem {
    let id: UUID
    let type: MediaType
    let encryptedURL: URL
    /// Original page filename as it appeared in the archive — used for
    /// display / share filenames. The encrypted file on disk lives at
    /// `encryptedURL` and has an opaque name.
    let filename: String
    let fileSize: Int64
    /// In-memory key for this comic session. Released when the session is
    /// unregistered after the gallery closes.
    let sessionKey: SymmetricKey

    /// Never cache thumbnails to disk — the cache would contain plaintext
    /// page renders, defeating the encryption-at-rest guarantee.
    var diskCacheKey: String? { nil }
    /// No source URL — the file at `encryptedURL` is ciphertext, not a
    /// renderable image. Forces the gallery's MediaItem-protocol code
    /// paths to call `loadImage()` / `loadThumbnail()`, which decrypt.
    var sourceURL: URL? { nil }
    /// Comic pages are never VR.
    var vrProjection: VRProjection? { nil }

    init(encryptedURL: URL,
         filename: String,
         sessionKey: SymmetricKey,
         id: UUID = UUID()) {
        self.id = id
        self.encryptedURL = encryptedURL
        self.filename = filename
        self.sessionKey = sessionKey
        let attrs = try? FileManager.default.attributesOfItem(atPath: encryptedURL.path)
        self.fileSize = (attrs?[.size] as? Int64) ?? 0

        // Pick a media type from the original extension. Animated images
        // (GIF/APNG) still get the animated path; everything else is a
        // still image. We don't currently support animated WebP/HEIC in
        // encrypted comics — that would need a decrypt-to-temp dance for
        // the WKWebView player, which leaks plaintext to disk. Treat
        // those as still images instead (first frame).
        let lower = (filename as NSString).pathExtension.lowercased()
        if ["gif", "apng"].contains(lower) {
            self.type = .animatedImage
        } else {
            self.type = .image
        }
    }

    // MARK: - Decryption

    /// AES-GCM-open the encrypted page. Returns nil on missing file,
    /// truncated ciphertext, or any auth-tag mismatch. Logs nothing —
    /// the gallery would just silently show a placeholder, which is fine
    /// for our threat model (we don't want decrypt-failure logs leaking
    /// page existence to other apps via unified logging).
    private func decryptedData() -> Data? {
        guard let ciphertext = try? Data(contentsOf: encryptedURL) else { return nil }
        guard let box = try? AES.GCM.SealedBox(combined: ciphertext) else { return nil }
        return try? AES.GCM.open(box, using: sessionKey)
    }

    // MARK: - MediaItem image path

    func loadImage() async -> PlatformImage? {
        guard let data = decryptedData() else { return nil }
        #if canImport(UIKit)
        return UIImage(data: data)
        #elseif canImport(AppKit)
        // Use CGImageSource so EXIF orientation is honored.
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let cg = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCacheImmediately: true
           ] as CFDictionary) {
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        return NSImage(data: data)
        #endif
    }

    func loadThumbnail(targetSize: CGFloat) async -> PlatformImage? {
        guard let data = decryptedData() else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: targetSize * 2,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        #if canImport(UIKit)
        return UIImage(cgImage: cg)
        #elseif canImport(AppKit)
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }

    // MARK: - Non-image accessors (no-op for comic pages)

    func loadVideoURL() async -> URL? { nil }
    func loadImageURL() async -> URL? { nil }
    func loadAnimatedImageData() async -> Data? {
        // Animated GIF / APNG playback: hand the plaintext bytes to the
        // gallery, which uses them in-memory for WKWebView display.
        guard type == .animatedImage else { return nil }
        return decryptedData()
    }
    func getAnimatedImageDuration() async -> TimeInterval? { nil }
    func getVideoDuration() async -> TimeInterval? { nil }
    func getCaption() async -> String? { filename }
    func hasAudioTrack() async -> Bool { false }
    func loadAudioURL() async -> URL? { nil }
    func getAudioDuration() async -> TimeInterval? { nil }
    func getAudioMetadata() async -> AudioMetadata? { nil }

    // MARK: - Share

    /// User explicitly hit Share — write a one-shot decrypted copy with
    /// the original filename so the share sheet shows the right name.
    /// Lives under a UUID subfolder of the temp dir; the gallery will
    /// clean it up on close along with the encrypted archive cache.
    func getShareableItem() async -> Any? {
        guard let data = decryptedData() else { return nil }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ComicShare-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(filename)
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
