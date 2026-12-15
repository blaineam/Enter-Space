//
//  DoppelWatermark.swift
//  EnterSpaceShared
//
//  Cheap watermark heuristic for Doppel's visual scan.
//
//  Algorithm (v1, easily swappable for an ML model later):
//    Slice the image into top / bottom / left / right edge strips
//    (each ~12% of the corresponding dimension) and a center strip,
//    run Vision's VNRecognizeTextRequest on each, and score "watermark
//    likely" when text appears in an edge strip but NOT in the center.
//    Catches the common "© Photographer 2024" / "DRAFT" / "Shutterstock"
//    / "stock-photo-12345" patterns that distinguish a watermarked copy
//    from a clean one in a duplicate group.
//
//  Trade-offs:
//    - False positives: photos with prominent edge text (book covers,
//      signs, store-front photos, screenshots, comic panels) will read
//      as "watermarked". The score is just one rule factor in a chain;
//      the keep/delete decision is still the user's. The UI surfaces the
//      reason so the user can spot a misclassification at a glance.
//    - False negatives: image-only watermarks (translucent logos, faint
//      diagonal patterns) won't be caught because Vision's text recognizer
//      ignores them. Future work: add a CIEdges variance check on the
//      corners as a second signal, or swap the whole thing for a small
//      CV model.
//
//  Persisted via DoppelHashStore alongside the perceptual hashes so
//  re-scans don't re-run Vision over already-analysed files.
//

import Foundation
import os.log

#if canImport(Vision)
// @preconcurrency: Vision still ships non-Sendable types
// (VNRecognizeTextRequest, VNImageRequestHandler) that we capture in
// detached Tasks. Marking the import preconcurrency suppresses the
// Swift 6 Sendable warnings without changing runtime behavior — the
// captures are read-only after construction.
@preconcurrency import Vision
#endif

#if canImport(CoreGraphics)
import CoreGraphics
#endif

#if canImport(ImageIO)
import ImageIO
#endif

private let watermarkLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "DoppelWatermark")

// MARK: - Result struct

/// Watermark-likelihood score for a single image. Persisted on DoppelFile
/// so the rules engine and UI can read it without re-touching disk.
public struct DoppelWatermark: Codable, Hashable, Sendable {
    /// 0.0 (clean) → 1.0 (definitely watermarked). The current heuristic
    /// produces a coarse three-step score (0.0 / ~0.6 / ~0.85) — kept as
    /// Double so a future model can return a continuous probability without
    /// breaking the schema.
    public let score: Double
    /// Short human-readable explanation, e.g. "text in bottom strip".
    /// Surfaced in the UI tooltip so the user can quickly spot false positives.
    public let reason: String?

    public init(score: Double, reason: String? = nil) {
        self.score = score
        self.reason = reason
    }

    /// Threshold at which we treat the image as "likely watermarked" for UI
    /// flagging and rule scoring. Tuned conservatively — single-edge text
    /// alone is enough.
    public var isLikelyWatermarked: Bool { score >= 0.5 }

    public static let clean = DoppelWatermark(score: 0.0, reason: nil)
}

// MARK: - Detector

public enum DoppelWatermarkDetector {

    /// Best-effort watermark probe on a local image file. Returns
    /// `DoppelWatermark.clean` rather than nil on failure so the caller can
    /// always cache something — re-running Vision on a file we already
    /// failed to read is wasted work.
    public static func detect(localFile url: URL) async -> DoppelWatermark {
        #if canImport(Vision) && canImport(CoreGraphics) && canImport(ImageIO)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, [
                kCGImageSourceShouldCache: false
              ] as CFDictionary)
        else {
            watermarkLogger.debug("[Watermark] could not decode \(LogRedaction.name(url.lastPathComponent), privacy: .public)")
            return .clean
        }
        return await detect(cgImage: cg)
        #else
        return .clean
        #endif
    }

    #if canImport(Vision) && canImport(CoreGraphics)
    /// Run Vision text recognition on five regions (top/bottom/left/right
    /// strips + center) and score based on where text was found. Only the
    /// edge-vs-center contrast matters; raw text content is discarded.
    public static func detect(cgImage: CGImage) async -> DoppelWatermark {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 32, height > 32 else { return .clean }

        // Strip thickness — 12% of the corresponding dimension. Big enough
        // to catch a typical "© Photographer 2024" caption while small enough
        // that incidental edge content (sky, blur) doesn't dominate.
        let edgeFraction: CGFloat = 0.12
        let topH = Int(CGFloat(height) * edgeFraction)
        let bottomH = topH
        let leftW = Int(CGFloat(width) * edgeFraction)
        let rightW = leftW
        // Center strip: middle 60% in both dimensions. We don't want it to
        // touch the edge strips; otherwise a watermark straddling the
        // boundary would also count as "center text" and cancel itself out.
        let centerInsetW = Int(CGFloat(width) * 0.2)
        let centerInsetH = Int(CGFloat(height) * 0.2)

        let topRect    = CGRect(x: 0,                     y: 0,                     width: width,        height: topH)
        let bottomRect = CGRect(x: 0,                     y: height - bottomH,      width: width,        height: bottomH)
        let leftRect   = CGRect(x: 0,                     y: topH,                  width: leftW,        height: max(0, height - topH - bottomH))
        let rightRect  = CGRect(x: width - rightW,        y: topH,                  width: rightW,       height: max(0, height - topH - bottomH))
        let centerRect = CGRect(x: centerInsetW,          y: centerInsetH,          width: max(0, width - 2 * centerInsetW), height: max(0, height - 2 * centerInsetH))

        async let topText    = textPresent(in: cgImage, region: topRect)
        async let bottomText = textPresent(in: cgImage, region: bottomRect)
        async let leftText   = textPresent(in: cgImage, region: leftRect)
        async let rightText  = textPresent(in: cgImage, region: rightRect)
        async let centerText = textPresent(in: cgImage, region: centerRect)

        let top = await topText
        let bottom = await bottomText
        let left = await leftText
        let right = await rightText
        let center = await centerText

        var hits: [String] = []
        if top    { hits.append("top") }
        if bottom { hits.append("bottom") }
        if left   { hits.append("left") }
        if right  { hits.append("right") }

        guard !hits.isEmpty else { return .clean }

        // Edge-only text → strong watermark signal. Edge + center text
        // (e.g. a photo of a sign, a screenshot) → weak signal; we still
        // record it but score below the 0.5 cutoff so it doesn't auto-tag.
        if center {
            return DoppelWatermark(
                score: 0.3,
                reason: "text on \(hits.joined(separator: ", ")) and in center (mixed)"
            )
        }
        // Two opposing edges (top+bottom or left+right) is a very common
        // watermark layout (header + footer) — bump the score.
        let opposingPair = (top && bottom) || (left && right)
        let score: Double = opposingPair ? 0.85 : 0.6
        return DoppelWatermark(
            score: score,
            reason: "text in \(hits.joined(separator: ", ")) strip\(hits.count == 1 ? "" : "s")"
        )
    }

    /// Run VNRecognizeTextRequest on a sub-rect of `cgImage`. Returns true
    /// if any text observation came back with reasonable confidence.
    private static func textPresent(in cgImage: CGImage, region: CGRect) async -> Bool {
        guard region.width >= 16, region.height >= 16 else { return false }
        // Crop to the region so Vision doesn't see the full image and
        // attribute corner text to the center.
        let intRect = CGRect(
            x: region.origin.x.rounded(),
            y: region.origin.y.rounded(),
            width: region.width.rounded(),
            height: region.height.rounded()
        ).integral
        guard let cropped = cgImage.cropping(to: intRect) else { return false }

        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let request = VNRecognizeTextRequest { req, err in
                if let err = err {
                    watermarkLogger.debug("[Watermark] Vision error: \(LogRedaction.text(err.localizedDescription), privacy: .public)")
                    cont.resume(returning: false)
                    return
                }
                let observations = (req.results as? [VNRecognizedTextObservation]) ?? []
                // Require at least one observation with a top candidate of
                // confidence >= 0.4 AND >= 2 characters. Single-char hits
                // are too noisy (specks of dirt that look like a "1").
                for obs in observations {
                    if let top = obs.topCandidates(1).first,
                       top.confidence >= 0.4,
                       top.string.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 {
                        cont.resume(returning: true)
                        return
                    }
                }
                cont.resume(returning: false)
            }
            // .fast keeps each request well under ~50ms on typical Apple
            // Silicon — this runs once per image-strip, five strips per file.
            request.recognitionLevel = .fast
            request.usesLanguageCorrection = false
            // No region of interest — we already cropped the CGImage.
            let handler = VNImageRequestHandler(cgImage: cropped, options: [:])
            // VNImageRequestHandler is synchronous; offload to a utility queue
            // so we don't block the calling actor.
            DispatchQueue.global(qos: .utility).async {
                do {
                    try handler.perform([request])
                } catch {
                    watermarkLogger.debug("[Watermark] perform failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
                    cont.resume(returning: false)
                }
            }
        }
    }
    #endif
}

// MARK: - Hash store extension

extension DoppelHashStore {
    private static let watermarkLock = NSLock()
    // We piggy-back on the existing per-scanner store rather than introducing
    // a parallel cache — the watermark probe shares the (remote, path,
    // modTime, size) cache key already used by the perceptual hashes, so a
    // re-scan reuses the result for free. Storage lives in an associated
    // object to avoid changing DoppelHashStore's stored properties.
    private static var storage: [ObjectIdentifier: [DoppelHashCacheKey: DoppelWatermark]] = [:]

    public func watermark(for key: DoppelHashCacheKey) -> DoppelWatermark? {
        Self.watermarkLock.lock(); defer { Self.watermarkLock.unlock() }
        return Self.storage[ObjectIdentifier(self)]?[key]
    }

    public func setWatermark(_ w: DoppelWatermark, for key: DoppelHashCacheKey) {
        Self.watermarkLock.lock(); defer { Self.watermarkLock.unlock() }
        var dict = Self.storage[ObjectIdentifier(self)] ?? [:]
        dict[key] = w
        Self.storage[ObjectIdentifier(self)] = dict
    }
}
