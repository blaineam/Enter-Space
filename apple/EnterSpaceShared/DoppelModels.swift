//
//  DoppelModels.swift
//  EnterSpaceShared
//
//  Models for the Doppel duplicate finder feature.
//
//  Doppel (short for doppelgänger) finds duplicate files in a remote tree,
//  groups them, and lets the user keep one of each via configurable rules.
//
//  v1: exact-match duplicates only (size + content hash).
//  v2: perceptual similarity for media (visual / audio fingerprints) —
//      DoppelMatchType selects the family of comparison the scanner performs.
//

import Foundation

// MARK: - Match type

/// Which similarity branch a Doppel scan should run, and which family of
/// match a particular DoppelGroup represents.
///
/// - exact: Byte-identical content (the v1 default — backend hash or forced rehash).
/// - imagePHash: Two images with pHash Hamming distance ≤ threshold.
/// - videoFrame: Two videos whose start AND end frame pHashes both match.
/// - audioFingerprint: Two audio files with audio-fingerprint Hamming distance ≤ threshold.
public enum DoppelMatchType: String, Codable, CaseIterable, Sendable {
    case exact
    case imagePHash
    case videoFrame
    case audioFingerprint

    public var displayName: String {
        switch self {
        case .exact:             return String(localized: "Exact")
        case .imagePHash:        return String(localized: "Visual (Image)")
        case .videoFrame:        return String(localized: "Visual (Video)")
        case .audioFingerprint:  return String(localized: "Audio")
        }
    }

    /// Short tag shown next to a group's row. Compact for the list view.
    public var shortTag: String {
        switch self {
        case .exact:             return String(localized: "EXACT")
        case .imagePHash:        return String(localized: "VISUAL")
        case .videoFrame:        return String(localized: "VIDEO")
        case .audioFingerprint:  return String(localized: "AUDIO")
        }
    }

    /// Default rank for the `mediaSimilarityType` factor — exact dupes
    /// always win the tiebreak over perceptual matches because they're
    /// guaranteed-identical content.
    public var defaultRank: Int {
        switch self {
        case .exact:            return 0
        case .imagePHash:       return 1
        case .videoFrame:       return 2
        case .audioFingerprint: return 3
        }
    }
}

/// Top-level scan mode chosen by the user from the Doppel toolbar.
///
/// - exact: existing v1 byte-equality scan.
/// - visual: image pHash + video frame matching, applied to image/video files.
///           Other media types fall back to exact matching within the same scan.
/// - audio: audio fingerprinting, applied to audio files only. Non-audio
///          files are skipped entirely.
public enum DoppelScanMode: String, Codable, CaseIterable, Sendable {
    case exact
    case visual
    case audio

    public var displayName: String {
        switch self {
        case .exact:  return String(localized: "Exact")
        case .visual: return String(localized: "Visual")
        case .audio:  return String(localized: "Audio")
        }
    }
}

// MARK: - Media Type

/// Coarse media classification inferred from a file's extension.
/// Used both for displaying icons in the Doppel UI and for the
/// (currently stubbed) perceptual-similarity rule factors.
public enum DoppelMediaType: String, Codable, CaseIterable, Sendable {
    case image
    case video
    case audio
    case document
    case archive
    case other

    public init(extension ext: String) {
        let e = ext.lowercased()
        if Self.imageExts.contains(e) { self = .image }
        else if Self.videoExts.contains(e) { self = .video }
        else if Self.audioExts.contains(e) { self = .audio }
        else if Self.documentExts.contains(e) { self = .document }
        else if Self.archiveExts.contains(e) { self = .archive }
        else { self = .other }
    }

    public var iconName: String {
        switch self {
        case .image:    return "photo"
        case .video:    return "film"
        case .audio:    return "music.note"
        case .document: return "doc.text"
        case .archive:  return "archivebox"
        case .other:    return "doc"
        }
    }

    private static let imageExts: Set<String> = [
        "jpg", "jpeg", "png", "gif", "heic", "heif", "tiff", "tif",
        "bmp", "webp", "svg", "raw", "cr2", "nef", "arw", "dng", "ico"
    ]
    private static let videoExts: Set<String> = [
        "mp4", "mov", "m4v", "avi", "mkv", "webm", "mpg", "mpeg",
        "3gp", "wmv", "flv", "ts", "mts"
    ]
    private static let audioExts: Set<String> = [
        "mp3", "m4a", "aac", "wav", "aiff", "flac", "ogg", "opus",
        "wma", "alac"
    ]
    private static let documentExts: Set<String> = [
        "pdf", "txt", "md", "rtf", "doc", "docx", "xls", "xlsx",
        "ppt", "pptx", "epub", "html", "csv", "json", "xml", "yaml"
    ]
    private static let archiveExts: Set<String> = [
        "zip", "tar", "gz", "bz2", "xz", "7z", "rar", "tgz"
    ]
}

// MARK: - DoppelFile

/// A single file participating in a duplicate group.
public struct DoppelFile: Identifiable, Hashable, Codable, Sendable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let size: Int64
    public let modTime: Date?
    public let `extension`: String
    public let mediaType: DoppelMediaType
    /// True when this member is the chosen "winner" of its group.
    /// Mutually exclusive within a DoppelGroup — exactly one member
    /// should be marked `keep == true` after rule evaluation.
    public var keep: Bool
    /// For perceptual-match groups: distance to the group's reference member
    /// (the keeper). 0 for exact matches and for the keeper itself; >0 for
    /// other members in a perceptual group. Nil when not yet computed (e.g.
    /// scan mode = exact, no distance metric applies).
    public var distance: Int?
    /// Cached probe info populated when a rule needs codec/resolution. Nil
    /// when the file hasn't been probed (or probing failed). Lives on the
    /// file struct so the rules engine can read it without re-touching disk.
    public var mediaInfo: DoppelMediaInfo?
    /// Watermark heuristic result populated during the visual scan for image
    /// candidates. Nil when not probed (audio scans, exact scans, non-image
    /// files, or when detection failed). Read by the `watermarkScore` rule
    /// factor and the UI's warning badge.
    public var watermark: DoppelWatermark?

    public init(
        path: String,
        name: String,
        size: Int64,
        modTime: Date?,
        extension ext: String,
        mediaType: DoppelMediaType,
        keep: Bool = false,
        distance: Int? = nil,
        mediaInfo: DoppelMediaInfo? = nil,
        watermark: DoppelWatermark? = nil
    ) {
        self.path = path
        self.name = name
        self.size = size
        self.modTime = modTime
        self.extension = ext
        self.mediaType = mediaType
        self.keep = keep
        self.distance = distance
        self.mediaInfo = mediaInfo
        self.watermark = watermark
    }
}

// MARK: - DoppelGroup

/// A set of files that share the same content hash + size — i.e. exact duplicates,
/// or for v2 a set of files that match perceptually within the configured threshold.
public struct DoppelGroup: Identifiable, Hashable, Codable, Sendable {
    public var id: String { hash }
    /// The hash (or synthetic key) that ties these files together. For exact
    /// groups this is a backend-native or forced content hash; for perceptual
    /// groups it's a synthetic key like "PHASH:<hex>" derived from the group
    /// representative's hash.
    public let hash: String
    /// Hash type label ("MD5", "SHA-1", "QUICKXORHASH", "SIZE+CONTENT",
    /// "PHASH", "VHASH", "AHASH"). Drives the badge in the group detail view.
    public let hashType: String
    public let size: Int64
    public var members: [DoppelFile]
    /// Which similarity branch produced this group. Lets the UI tag groups
    /// (EXACT vs VISUAL vs AUDIO) and lets the `mediaSimilarityType` rule
    /// factor read a per-group classification.
    public var matchType: DoppelMatchType

    /// Bytes that could be reclaimed by deleting all but one member.
    /// For perceptual groups the per-member sizes can vary (different
    /// resolutions / encodings of the same content), so we compute it as
    /// "total bytes minus the largest single member" rather than the v1
    /// shortcut of `size * (count - 1)`.
    public var wastedBytes: Int64 {
        guard members.count > 1 else { return 0 }
        let total = members.reduce(Int64(0)) { $0 + $1.size }
        let largest = members.map { $0.size }.max() ?? 0
        return total - largest
    }

    public init(
        hash: String,
        hashType: String,
        size: Int64,
        members: [DoppelFile],
        matchType: DoppelMatchType = .exact
    ) {
        self.hash = hash
        self.hashType = hashType
        self.size = size
        self.members = members
        self.matchType = matchType
    }
}

// MARK: - DoppelRule

/// A single ranking criterion used to pick a "winner" within a duplicate group.
public struct DoppelRule: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var factor: Factor
    public var order: Order

    public init(id: UUID = UUID(), factor: Factor, order: Order) {
        self.id = id
        self.factor = factor
        self.order = order
    }

    /// What attribute of a file the rule compares.
    public enum Factor: String, Codable, CaseIterable, Sendable {
        // Built-ins — no media probe required
        case size
        case modificationDate
        case fileNameLength
        case format            // alias for `extension` — uses lowercase ext
        case extensionPriority // like `format` but uses an explicit per-rule ranking
        /// Falls back to `mediaInfo.creationDate` when a probe was performed
        /// (visual / audio scans), then to `modTime` for backends that don't
        /// expose a distinct creation timestamp.
        case creationDate

        // v2 — backed by DoppelMediaProbe / DoppelMatchType
        case codec             // AVURLAsset format-description FourCC
        case resolution        // AVURLAsset / ImageIO width*height
        case mediaSimilarityType // which DoppelMatchType the group represents
        /// Prefer the un-watermarked copy. Backed by DoppelWatermark (Vision-based
        /// edge-text heuristic) populated during the visual scan. Files without a
        /// score (unprobed) tie at the lowest rank — neither winning nor losing.
        case watermarkScore
        /// Prefer the video that has a NON-SILENT audio track. Backed by
        /// DoppelMediaInfo.hasAudibleAudio populated during video probing.
        /// Differs from raw "has audio track" — a video with silent audio
        /// loses to one with real sound.
        case audioContent
        /// AVAsset duration in seconds — video / audio track length. Useful
        /// when one copy is a trim of the other.
        case duration
        /// AVAsset estimated combined data rate (bits per second). "Larger"
        /// means higher-bitrate / higher-quality re-encode.
        case bitrate

        public var displayName: String {
            switch self {
            case .size:                return "File Size"
            case .modificationDate:    return "Modification Date"
            case .fileNameLength:      return "File Name Length"
            case .format:              return "File Format (extension)"
            case .extensionPriority:   return "Preferred Extensions"
            case .creationDate:        return "Creation Date"
            case .codec:               return "Media Codec"
            case .resolution:          return "Media Resolution"
            case .mediaSimilarityType: return "Match Type (Exact vs Similar)"
            case .watermarkScore:      return "Watermark"
            case .audioContent:        return "Audio Content"
            case .duration:            return "Track / Video Duration"
            case .bitrate:             return "Media Bitrate"
            }
        }

        /// One-line explanation surfaced in the rules sheet so the user knows
        /// what each factor actually does.
        public var helpText: String {
            switch self {
            case .size:                return "Compare files by raw byte size."
            case .modificationDate:    return "Compare files by their modified-date timestamp."
            case .fileNameLength:      return "Compare files by how long their name is."
            case .format:              return "Compare files by extension (deprecated — use Preferred Extensions)."
            case .extensionPriority:   return "Pick the file whose extension comes first in your priority list."
            case .creationDate:        return "Compare by EXIF/AVAsset creation date if available, else modification date."
            case .codec:               return "Pick the file with the modern (or your preferred) video/audio codec."
            case .resolution:          return "Pick the file with the larger or smaller pixel dimensions."
            case .mediaSimilarityType: return "When the same group has both byte-identical and only-visually-similar files, decide which kind to keep. (Visual scans often find both — exact matches survive re-encodes losslessly, similar matches survive resize / re-encode.)"
            case .watermarkScore:      return "Pick the un-watermarked or watermarked copy when Doppel detects a watermark."
            case .audioContent:        return "Pick the video that has audible audio (vs. silent) — or the silent one if you prefer."
            case .duration:            return "Pick the longer or shorter track — useful when one copy is a trimmed version."
            case .bitrate:             return "Pick the higher-bitrate (better quality) or lower-bitrate (smaller) re-encode."
            }
        }

        /// True when this factor is implemented in the current build.
        /// All factors are now supported; kept for source compatibility with
        /// the rules sheet which still surfaces a per-factor support badge.
        public var isV1Supported: Bool { true }

        /// True when this factor needs a media probe (codec / resolution /
        /// creationDate via EXIF) — UI uses this to caveat that the factor
        /// only applies to files the scanner actually probed.
        public var requiresMediaProbe: Bool {
            switch self {
            case .codec, .resolution, .creationDate, .mediaSimilarityType, .watermarkScore, .audioContent, .duration, .bitrate:
                return true
            default:
                return false
            }
        }
    }

    /// Direction / preference applied by the factor.
    public enum Order: String, Codable, CaseIterable, Sendable {
        case preferLarger
        case preferSmaller
        case preferNewer
        case preferOlder
        case preferShorter
        case preferLonger
        /// For `extensionPriority`: pick based on the rule's `preferredExtensions` list.
        case preferByList

        public var displayName: String {
            switch self {
            case .preferLarger:   return "Prefer Larger"
            case .preferSmaller:  return "Prefer Smaller"
            case .preferNewer:    return "Prefer Newer"
            case .preferOlder:    return "Prefer Older"
            case .preferShorter:  return "Prefer Shorter"
            case .preferLonger:   return "Prefer Longer"
            case .preferByList:   return "Prefer From List"
            }
        }

        /// Per-factor display label so the picker reads naturally —
        /// "Without Watermark" beats a confusing "Prefer Smaller" for the
        /// watermark factor; "With Sound" beats "Prefer Larger" for audio.
        public func displayName(for factor: Factor) -> String {
            switch (factor, self) {
            case (.watermarkScore, .preferSmaller): return "Without Watermark"
            case (.watermarkScore, .preferLarger):  return "With Watermark"
            case (.audioContent,   .preferLarger):  return "With Sound"
            case (.audioContent,   .preferSmaller): return "Silent / No Sound"
            case (.mediaSimilarityType, .preferSmaller): return "Prefer Exact Match"
            case (.mediaSimilarityType, .preferLarger):  return "Prefer Visually Similar"
            case (.duration, .preferLarger):  return "Longer Track / Video"
            case (.duration, .preferSmaller): return "Shorter Track / Video"
            case (.bitrate,  .preferLarger):  return "Higher Bitrate (Better Quality)"
            case (.bitrate,  .preferSmaller): return "Lower Bitrate (Smaller File)"
            default: return displayName
            }
        }

        /// Orders that are sensible for a given factor.
        public static func valid(for factor: Factor) -> [Order] {
            switch factor {
            case .size, .resolution:
                return [.preferLarger, .preferSmaller]
            case .modificationDate, .creationDate:
                return [.preferNewer, .preferOlder]
            case .fileNameLength:
                return [.preferShorter, .preferLonger]
            case .format:
                return [.preferByList]
            case .codec:
                return [.preferByList, .preferLarger, .preferSmaller]
            case .mediaSimilarityType:
                return [.preferSmaller, .preferLarger]
            case .extensionPriority:
                return [.preferByList]
            case .watermarkScore:
                // Lower score = cleaner. preferSmaller = "Without Watermark".
                // preferLarger lets the user explicitly invert (e.g. find and
                // delete CLEAN copies that they want gone instead).
                return [.preferSmaller, .preferLarger]
            case .audioContent:
                // preferLarger = "With Sound" (audible wins over silent).
                // preferSmaller = "Silent / No Sound" lets the user keep silent.
                return [.preferLarger, .preferSmaller]
            case .duration, .bitrate:
                return [.preferLarger, .preferSmaller]
            }
        }
    }

    /// For `extensionPriority` factor — explicit ranking, lowest-index wins.
    /// For other factors this is ignored.
    public var preferredExtensions: [String] = []
}

// MARK: - DoppelRuleSet

/// Ordered list of rules. Applied in sequence: each rule narrows the
/// candidate "keepers" within a group; ties advance to the next rule.
/// If all rules tie, the first member (by index) wins.
public struct DoppelRuleSet: Codable, Hashable, Sendable {
    public var rules: [DoppelRule]

    public init(rules: [DoppelRule] = DoppelRuleSet.defaultRules) {
        self.rules = rules
    }

    /// Default ruleset: prefer the un-watermarked copy first (no-op for files
    /// that weren't probed — a tie just falls through to the next rule), then
    /// larger size → newer modTime → shorter file name. The watermark check
    /// up-front means a clean original beats a watermarked copy of the same
    /// resolution / mtime, while still letting size/date win otherwise.
    public static var defaultRules: [DoppelRule] {
        [
            DoppelRule(factor: .watermarkScore, order: .preferSmaller),
            DoppelRule(factor: .size, order: .preferLarger),
            DoppelRule(factor: .modificationDate, order: .preferNewer),
            DoppelRule(factor: .fileNameLength, order: .preferShorter)
        ]
    }
}

// MARK: - Scan Progress

/// Snapshot of the scanner's progress, suitable for a SwiftUI view to render.
public struct DoppelScanProgress: Sendable {
    public var phase: Phase = .idle
    public var filesDiscovered: Int = 0
    public var bytesDiscovered: Int64 = 0
    public var foldersScanned: Int = 0
    public var currentPath: String = ""
    public var hashedFiles: Int = 0
    public var hashTotal: Int = 0

    public enum Phase: String, Sendable {
        case idle = "Idle"
        case listing = "Scanning folders"
        case grouping = "Grouping by size"
        case hashing = "Computing hashes"
        case finalizing = "Finalizing groups"
        case done = "Done"
        case cancelled = "Cancelled"
        case error = "Error"
    }

    public init() {}
}
