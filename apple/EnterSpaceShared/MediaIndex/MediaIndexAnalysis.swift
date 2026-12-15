//
//  MediaIndexAnalysis.swift
//  EnterSpaceShared
//
//  Phase C analysis hooks for the Media Index Core — SKELETON, per
//  docs/PHOTOS-AND-THEATER-PLAN.md. The dHash below is real and tested;
//  the Vision-based passes are protocol stubs Phase C fills in. Nothing
//  here schedules work — the (Phase C) analysis coordinator drives these
//  through ActiveUseGate / charger-aware throttling and writes results
//  back via MediaIndexStore.applyPatch / setSceneLabels / the faces table.
//
//  All analysis is on-device; nothing leaves.
//

import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// MARK: - Protocol hooks (Phase C fills these in)

#if canImport(CoreGraphics)

/// 64-bit perceptual hash for near-duplicate detection.
public nonisolated protocol PerceptualHashing: Sendable {
    func perceptualHash(of image: CGImage) -> UInt64?
}

/// Face detection + embedding for cluster-then-name people browsing.
/// Phase C: VNDetectFaceRectanglesRequest + VNGenerateFaceCaptureQualit- /
/// feature-print embeddings, clustered with the same tiered approach as
/// Doppel similarity; user labels stored encrypted in the `faces` table.
public nonisolated protocol FaceEmbedding: Sendable {
    /// One embedding per detected face, plus its normalized bounding box.
    func faceEmbeddings(in image: CGImage) async throws -> [(embedding: Data, boundingBox: CGRect)]
}

/// Scene classification labels that feed FTS search + category filters.
/// Phase C: VNClassifyImageRequest, thresholded (~0.3 confidence), top N
/// labels written via MediaIndexStore.setSceneLabels.
public nonisolated protocol SceneLabeling: Sendable {
    func sceneLabels(in image: CGImage) async throws -> [(label: String, confidence: Double)]
}

// MARK: - dHash (working implementation)

/// Difference hash: downsample to a 9x8 grayscale grid, emit one bit per
/// horizontally adjacent pair (left < right). Survives rescaling and
/// mild recompression; compare with `hammingDistance` (<= ~10 bits apart
/// is "probably the same picture"). Complements DoppelPerceptual's DCT
/// pHash — dHash is the cheap first-tier cut for the Photos cleanup UI.
public nonisolated struct DHashPerceptualHasher: PerceptualHashing {

    public init() {}

    public func perceptualHash(of image: CGImage) -> UInt64? {
        Self.dHash(of: image)
    }

    public static func dHash(of image: CGImage) -> UInt64? {
        let width = 9
        let height = 8
        // RGBA destination, NOT a grayscale context: CoreGraphics' filtered
        // resampler (medium/high) corrupts the bottom row's right side in
        // 8-bit gray destination contexts on current OSes (repeats a stale
        // value across the tail — reproduced deterministically at several
        // sizes). RGBA renders are clean, and Rec.601 luma from RGB is the
        // more faithful grayscale for color photos anyway.
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }

        // Rec.601 integer luma per cell of the 9x8 grid.
        var luma = [Int](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            let r = Int(pixels[i * 4])
            let g = Int(pixels[i * 4 + 1])
            let b = Int(pixels[i * 4 + 2])
            luma[i] = (299 * r + 587 * g + 114 * b) / 1000
        }

        var bits: UInt64 = 0
        var bitIndex: UInt64 = 0
        for row in 0..<height {
            for col in 0..<(width - 1) {
                if luma[row * width + col] < luma[row * width + col + 1] {
                    bits |= (1 << bitIndex)
                }
                bitIndex += 1
            }
        }
        return bits
    }

    public static func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int {
        (a ^ b).nonzeroBitCount
    }
}

// MARK: - Phase C stubs

/// TODO(Phase C): replace with VNDetectFaceRectanglesRequest +
/// VNFeaturePrintObservation embeddings and an incremental clusterer
/// (budget per PHOTOS-AND-THEATER-PLAN.md: 10k items overnight on
/// iPhone-class hardware). Kept as a throwing stub so the coordinator
/// can be written and tested against the protocol now.
public nonisolated struct UnimplementedFaceEmbedding: FaceEmbedding {
    public init() {}
    public func faceEmbeddings(in image: CGImage) async throws -> [(embedding: Data, boundingBox: CGRect)] {
        throw MediaIndexAnalysisError.notImplemented("face embedding lands in Phase C")
    }
}

/// TODO(Phase C): replace with VNClassifyImageRequest; labels feed
/// MediaIndexStore.setSceneLabels which keeps FTS in sync automatically.
public nonisolated struct UnimplementedSceneLabeling: SceneLabeling {
    public init() {}
    public func sceneLabels(in image: CGImage) async throws -> [(label: String, confidence: Double)] {
        throw MediaIndexAnalysisError.notImplemented("scene labeling lands in Phase C")
    }
}

#endif // canImport(CoreGraphics)

public nonisolated enum MediaIndexAnalysisError: Error, LocalizedError {
    case notImplemented(String)

    public var errorDescription: String? {
        switch self {
        case .notImplemented(let what): return "Not implemented yet: \(what)"
        }
    }
}
