//
//  WatchTranscodePlan.swift
//  WatchSyncKit
//
//  Pure transcode-parameter logic (no AVFoundation import) so the
//  numbers are unit-testable and identical on every platform.
//
//  User rules encoded here:
//    - photos  → HEIC, downscaled to ~3x the watch screen's long edge
//    - video   → a WATCH-SIZED export. The Ultra 3 panel is only 410x502,
//                so 1080p was a huge waste that bloated blobs and made
//                WCSession transfers fail. We now downscale to ≈540p
//                (AVAssetExportPreset960x540 → a 540p H.264 .mov, long
//                edge ≤960px ≈ 1.3x the watch width — plenty crisp on the
//                wrist, a fraction of the bytes, and a format every watch
//                decodes). The previous HEVC1920x1080 preset is gone.
//    - audio   → AAC at ≤128 kbps (96 kbps stereo chosen)
//    - originals are NEVER sent by the sync path; streaming (phone
//      reachable) is the only path that moves originals.
//

import Foundation

// MARK: - Screen class

/// Coarse Apple Watch display buckets, by physical long edge in pixels.
/// Reference panels: 40mm 324x394, 41mm 352x430, 42mm 374x446,
/// 44mm 368x448 (compact) · 45mm 396x484, 46mm 416x496 (regular) ·
/// Ultra 49mm 410x502 (ultra).
public enum WatchScreenClass: String, Codable, Sendable, CaseIterable {
    case compact
    case regular
    case ultra

    /// Bucket a display by its longest edge in pixels.
    public init(longestEdgePixels: Int) {
        switch longestEdgePixels {
        case ..<449: self = .compact
        case ..<497: self = .regular
        default: self = .ultra
        }
    }

    /// The long edge (pixels) of the largest panel in the bucket —
    /// the basis for the 3x photo target.
    public var longestEdgePixels: Int {
        switch self {
        case .compact: return 448
        case .regular: return 496
        case .ultra: return 502
        }
    }
}

// MARK: - Quality tier

/// Per-selection quality tier for "Sync to Watch" filters. Scales the
/// photo target, HEIC quality, and AAC bitrate; video always uses the
/// smallest HEVC preset Apple ships (≤1080p) — there is no smaller one.
public enum WatchSyncQuality: String, Codable, Sendable, CaseIterable, Identifiable {
    /// Smallest on-watch footprint (2x photo target, 64 kbps audio).
    case compact
    /// The default — the original plan's numbers.
    case balanced
    /// Crispest zoom + best audio the caps allow (4x photo, 128 kbps).
    case high

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .compact: return "Compact"
        case .balanced: return "Balanced"
        case .high: return "High"
        }
    }
}

// MARK: - Plan

public struct WatchTranscodePlan: Equatable, Sendable {
    /// Photos are downscaled so their long edge is at most this many
    /// pixels (3x the screen long edge — crisp under zoom, tiny on disk).
    public let photoMaxLongEdgePixels: Int
    /// HEIC lossy quality (0...1).
    public let heicQuality: Double
    /// AVAssetExportSession preset name. A WATCH-SIZED preset — 540p
    /// (long edge ≤960px) — NOT 1080p. The Ultra 3 panel is 410x502, so a
    /// 540p export is already ~1.3x the watch width: visibly crisp but a
    /// fraction of the bytes, which is what made on-wrist playback and
    /// WCSession transfer reliable. H.264 in a .mov, decodable on every
    /// watchOS device.
    public let videoExportPreset: String
    /// The video output's long-edge cap in pixels, for reporting/labels
    /// (the preset enforces it at export). 540p ⇒ 960px long edge.
    public let videoMaxLongEdgePixels: Int
    /// AAC bitrate for standalone audio files. User cap is 128 kbps.
    public let audioBitrate: Int
    public let audioSampleRate: Double
    /// Channel ceiling — multichannel sources fold down to stereo.
    public let audioChannelLimit: Int

    public static let audioBitrateCap = 128_000

    /// The plan for a given screen class. Only the photo target varies
    /// by class today; video/audio parameters are class-independent
    /// because the preset table and the AAC cap don't subdivide further.
    public static func plan(for screenClass: WatchScreenClass) -> WatchTranscodePlan {
        plan(for: screenClass, quality: .balanced)
    }

    /// Quality-tiered plan (per-selection sync filters). `balanced` is
    /// bit-identical to the original single plan; `compact`/`high` scale
    /// the photo edge multiplier, HEIC quality, and AAC bitrate within
    /// the user's caps (audio never exceeds `audioBitrateCap`).
    public static func plan(for screenClass: WatchScreenClass, quality: WatchSyncQuality) -> WatchTranscodePlan {
        let edgeMultiplier: Int
        let heic: Double
        let audio: Int
        switch quality {
        case .compact:
            edgeMultiplier = 2; heic = 0.6; audio = 64_000
        case .balanced:
            edgeMultiplier = 3; heic = 0.75; audio = 96_000
        case .high:
            edgeMultiplier = 4; heic = 0.85; audio = audioBitrateCap
        }
        return WatchTranscodePlan(
            photoMaxLongEdgePixels: screenClass.longestEdgePixels * edgeMultiplier,
            heicQuality: heic,
            videoExportPreset: Self.watchVideoPreset,
            videoMaxLongEdgePixels: Self.watchVideoLongEdgePixels,
            audioBitrate: min(audio, audioBitrateCap),
            audioSampleRate: 44_100,
            audioChannelLimit: 2
        )
    }

    /// 540p H.264 .mov — the watch-sized video preset. Replaces the old
    /// HEVC 1080p preset that produced blobs far too large for the panel
    /// and for reliable WCSession transfer.
    public static let watchVideoPreset = "AVAssetExportPreset960x540"
    /// Long edge (px) the 540p preset produces.
    public static let watchVideoLongEdgePixels = 960
}
