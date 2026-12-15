//
//  VRFilenameDetector.swift
//  EnterSpaceShared
//
//  Auto-detects VR projection type from filename patterns.
//

import Foundation
#if canImport(MediaStream)
import MediaStream
#endif

struct VRFilenameDetector {

    /// Video file extensions (only detect VR for video, not images)
    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv", "webm"
    ]

    #if canImport(MediaStream)
    /// Detect VR projection from filename. Returns nil for non-VR files.
    /// Only detects on video files — images are not tagged as VR.
    static func detect(filename: String) -> VRProjection? {
        let lower = filename.lowercased()
        let ext = (lower as NSString).pathExtension
        guard videoExtensions.contains(ext) else { return nil }

        let stem = (lower as NSString).deletingPathExtension

        let hasSBS = matches(stem, suffixes: ["_sbs", "-sbs", "_lr", "-lr", "_3dh"])
        let hasTB = matches(stem, suffixes: ["_tb", "-tb", "_ou", "-ou", "_3dv"])
        let hasHSBS = matches(stem, suffixes: ["_hsbs", "-hsbs"])
        let hasHTB = matches(stem, suffixes: ["_htb", "-htb"])
        let has180 = matches(stem, suffixes: ["_180", "-180"]) || lower.contains(".180.")
        let has360 = matches(stem, suffixes: ["_360", "-360"]) || lower.contains(".360.")
        let hasFisheye = matches(stem, suffixes: ["_fisheye", "-fisheye"])

        // Fisheye compound: uses equidistant radial mapping (not equirectangular)
        if hasFisheye {
            if hasSBS || hasHSBS { return .fisheyeSBS }
            if hasTB || hasHTB { return .fisheyeTB }
            return .fisheye180
        }

        // Half SBS/TB flat crop modes (no sphere)
        if hasHSBS { return .hsbs }
        if hasHTB { return .htb }

        // Compound patterns first (most specific):
        // e.g. video_LR_180, video_SBS_180, video_180_sbs
        if hasSBS && has180 { return .sbs180 }
        if hasTB && has180 { return .tb180 }

        // SBS/TB + 360 (or standalone SBS/TB defaults to 360 sphere)
        if hasSBS { return .stereoscopicSBS }
        if hasTB { return .stereoscopicTB }

        // Mono 180/360
        if has180 { return .equirectangular180 }
        if has360 { return .equirectangular360 }

        // Generic VR tag (fallback to 360): _vr, -vr
        if matches(stem, suffixes: ["_vr", "-vr"]) {
            return .equirectangular360
        }

        return nil
    }
    #endif

    private static func matches(_ stem: String, suffixes: [String]) -> Bool {
        for suffix in suffixes {
            if stem.hasSuffix(suffix) { return true }
            // Also check if the suffix appears before additional tags (e.g., "video_360_hd")
            if let range = stem.range(of: suffix) {
                let after = stem[range.upperBound...]
                if after.isEmpty || after.hasPrefix("_") || after.hasPrefix("-") || after.hasPrefix(".") {
                    return true
                }
            }
        }
        return false
    }
}
