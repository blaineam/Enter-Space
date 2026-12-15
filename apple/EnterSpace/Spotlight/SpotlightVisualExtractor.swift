//
//  SpotlightVisualExtractor.swift
//  Enter Space
//
//  On-device visual content extraction for Spotlight: Vision OCR (text
//  recognized in the picture) + scene classification labels ("dog",
//  "beach", "receipt") so media files become findable by what's IN them.
//
//  Rules:
//  - Strictly opt-in: callers must check
//    SpotlightSettings.indexImageContents before invoking (the extractor
//    also re-checks, defense in depth).
//  - Strictly local: only ever handed URLs of bytes already on this
//    device (local folders, pinned mirrors, opened/downloaded files).
//    Nothing is ever fetched to analyze it.
//  - Videos are analyzed via a single poster frame — cheap, and enough
//    for "that clip with the whiteboard" recall.
//  - All Vision work is bounded: images are decoded through a capped
//    thumbnail (4 MP equivalent) and output text is capped like every
//    other Spotlight extractor.
//

import Foundation
import ImageIO
#if canImport(Vision)
import Vision
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif

enum SpotlightVisualExtractor {

    /// Image formats the visual extractor understands.
    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "gif", "bmp", "tiff", "tif", "webp", "dng",
    ]
    /// Video formats (poster-frame analysis).
    static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mpg", "mpeg", "avi", "mkv", "webm",
    ]

    /// Decode cap fed to Vision — full-res 48 MP decodes are pointless
    /// for OCR/classification and expensive.
    static let analysisMaxPixelSize = 2_048
    /// Output cap, matching the text extractors' spirit.
    static let maxOutputBytes = 16_384
    /// Classification labels below this confidence are noise.
    static let minLabelConfidence: Float = 0.6

    static func canExtract(fileExtension: String) -> Bool {
        let ext = fileExtension.lowercased()
        return imageExtensions.contains(ext) || videoExtensions.contains(ext)
    }

    /// Visual text for a LOCAL media file, or nil when the toggle is off,
    /// the format is not media, or analysis found nothing.
    static func extractVisualText(from url: URL) -> String? {
        guard SpotlightSettings.indexImageContents else { return nil }
        let ext = url.pathExtension.lowercased()
        if imageExtensions.contains(ext) {
            guard let cgImage = boundedImage(at: url) else { return nil }
            return analyze(cgImage: cgImage)
        }
        if videoExtensions.contains(ext) {
            guard let poster = posterFrame(for: url) else { return nil }
            return analyze(cgImage: poster)
        }
        return nil
    }

    /// Pure combiner — unit-testable without Vision.
    static func combinedVisualText(recognizedText: [String], labels: [String]) -> String? {
        var parts: [String] = []
        let text = recognizedText.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { parts.append(text) }
        if !labels.isEmpty { parts.append(labels.joined(separator: ", ")) }
        guard !parts.isEmpty else { return nil }
        var combined = parts.joined(separator: "\n")
        if combined.utf8.count > maxOutputBytes {
            combined = String(combined.prefix(maxOutputBytes / 4)) // conservative char cut
        }
        return combined
    }

    // MARK: - Vision plumbing

    private static func analyze(cgImage: CGImage) -> String? {
        #if canImport(Vision)
        let textRequest = VNRecognizeTextRequest()
        textRequest.recognitionLevel = .accurate
        textRequest.usesLanguageCorrection = true
        let classifyRequest = VNClassifyImageRequest()

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try? handler.perform([textRequest, classifyRequest])

        let recognized = (textRequest.results ?? []).compactMap {
            $0.topCandidates(1).first?.string
        }
        let labels = (classifyRequest.results ?? [])
            .filter { $0.confidence >= minLabelConfidence }
            .prefix(12)
            .map { $0.identifier.replacingOccurrences(of: "_", with: " ") }

        return combinedVisualText(recognizedText: recognized, labels: Array(labels))
        #else
        return nil
        #endif
    }

    /// Bounded thumbnail decode (never the full-resolution bitmap).
    private static func boundedImage(at url: URL) -> CGImage? {
        let sourceOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOpts) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: analysisMaxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary)
    }

    /// Synchronous poster-frame extraction. Callers are always off the
    /// main thread (crawl pass 2 / upgrade queue), so the bounded wait on
    /// the async generator API is safe.
    private static func posterFrame(for url: URL) -> CGImage? {
        #if canImport(AVFoundation)
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: analysisMaxPixelSize, height: analysisMaxPixelSize)

        let semaphore = DispatchSemaphore(value: 0)
        let box = PosterBox()
        generator.generateCGImageAsynchronously(for: .zero) { image, _, _ in
            box.image = image
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 10)
        return box.image
        #else
        return nil
        #endif
    }

    /// Tiny reference box so the completion can hand the frame across.
    private final class PosterBox: @unchecked Sendable {
        var image: CGImage?
    }
}
