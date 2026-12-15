//
//  MediaSidecarResolver.swift
//  EnterSpaceShared
//
//  Pairs companion files (thumbnails, JSON metadata) with their parent media items.
//

import Foundation

struct MediaSidecarResolver {

    struct PairingResult {
        let thumbnailFilename: String?
        let sidecarFilename: String?
        let isCompanionFile: Bool
    }

    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv", "webm", "ts", "mpg", "mpeg", "3gp"
    ]

    private static let animatedCandidateExtensions: Set<String> = [
        "webp", "gif", "apng", "heic", "heif", "png"
    ]

    private static let thumbnailExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp"
    ]

    private static let jpgExtensions: Set<String> = [
        "jpg", "jpeg"
    ]

    /// Analyze files and return pairing info keyed by filename.
    /// Companion files are marked `isCompanionFile = true` and should be hidden from display.
    static func resolve(filenames: [String]) -> [String: PairingResult] {
        var results = [String: PairingResult]()

        // Build a lookup: lowercased stem → [original filename]
        var stemToFiles = [String: [String]]()
        for name in filenames {
            let stem = (name.lowercased() as NSString).deletingPathExtension
            stemToFiles[stem, default: []].append(name)
        }

        // Track which files are consumed as companions
        var companionFiles = Set<String>()

        // Track thumbnail/sidecar assignments: original filename → (thumbnail, sidecar)
        var assignments = [String: (thumbnail: String?, sidecar: String?)]()

        for (_, group) in stemToFiles {
            guard group.count > 1 else { continue }

            let extMap = Dictionary(grouping: group) { name in
                (name as NSString).pathExtension.lowercased()
            }

            // Find JSON sidecar
            let jsonFile = extMap["json"]?.first

            // Find video files in this stem group
            let videos = group.filter { videoExtensions.contains(($0 as NSString).pathExtension.lowercased()) }

            // Find animated candidates
            let animatedCandidates = group.filter {
                let ext = ($0 as NSString).pathExtension.lowercased()
                return animatedCandidateExtensions.contains(ext)
            }

            // Find jpg/jpeg files (potential thumbnails)
            let jpgFiles = group.filter { jpgExtensions.contains(($0 as NSString).pathExtension.lowercased()) }

            // Find any thumbnail-capable images
            let thumbnailCandidates = group.filter { thumbnailExtensions.contains(($0 as NSString).pathExtension.lowercased()) }

            // Rule 1: Video + image thumbnail
            if !videos.isEmpty {
                // Find the best thumbnail (prefer jpg, then png, then webp)
                let nonVideoThumbs = thumbnailCandidates.filter { !videoExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
                // Don't use animated candidates as thumbnails for videos (except jpg)
                let bestThumb = nonVideoThumbs.first(where: { jpgExtensions.contains(($0 as NSString).pathExtension.lowercased()) })
                    ?? nonVideoThumbs.first(where: { ($0 as NSString).pathExtension.lowercased() == "png" })
                    ?? nonVideoThumbs.first(where: { ($0 as NSString).pathExtension.lowercased() == "webp" })

                for video in videos {
                    var existing = assignments[video] ?? (nil, nil)
                    if let thumb = bestThumb {
                        existing.thumbnail = thumb
                        companionFiles.insert(thumb)
                    }
                    if let json = jsonFile {
                        existing.sidecar = json
                        companionFiles.insert(json)
                    }
                    assignments[video] = existing
                }
            }

            // Rule 2: Animated image + jpg thumbnail (only when no video with same stem)
            if !animatedCandidates.isEmpty && !jpgFiles.isEmpty && videos.isEmpty {
                for animated in animatedCandidates {
                    let ext = (animated as NSString).pathExtension.lowercased()
                    // Only pair non-jpg animated candidates with jpg thumbnails
                    guard !jpgExtensions.contains(ext) else { continue }

                    if let jpg = jpgFiles.first {
                        var existing = assignments[animated] ?? (nil, nil)
                        existing.thumbnail = jpg
                        companionFiles.insert(jpg)
                        assignments[animated] = existing
                    }
                }
            }

            // Rule 2b: When video exists, animated candidates (webp/gif/png) with same stem
            // are alternative thumbnails — mark them as companions so they don't appear separately
            if !videos.isEmpty && !animatedCandidates.isEmpty {
                for animated in animatedCandidates {
                    companionFiles.insert(animated)
                }
            }

            // Rule 3: Any remaining media + JSON sidecar (if not already assigned)
            if let json = jsonFile {
                for file in group {
                    let ext = (file as NSString).pathExtension.lowercased()
                    guard ext != "json" else { continue }
                    guard assignments[file]?.sidecar == nil else { continue }
                    var existing = assignments[file] ?? (nil, nil)
                    existing.sidecar = json
                    companionFiles.insert(json)
                    assignments[file] = existing
                }
            }
        }

        // Build final results
        for name in filenames {
            let assignment = assignments[name]
            let isCompanion = companionFiles.contains(name)
            results[name] = PairingResult(
                thumbnailFilename: assignment?.thumbnail,
                sidecarFilename: assignment?.sidecar,
                isCompanionFile: isCompanion
            )
        }

        return results
    }
}

/// Parsed JSON sidecar data
/// Supports multiple key formats:
///   "metadata"/"caption" → caption
///   "sound"/"has_audio"/"hasAudio" → hasAudio
///   "duration" → duration (seconds)
struct MediaSidecarMetadata: Sendable {
    let caption: String?
    let hasAudio: Bool?
    let duration: Double?

    init(caption: String? = nil, hasAudio: Bool? = nil, duration: Double? = nil) {
        self.caption = caption
        self.hasAudio = hasAudio
        self.duration = duration
    }
}

extension MediaSidecarMetadata: Codable {
    private enum CodingKeys: String, CodingKey {
        case metadata, caption
        case sound, has_audio, hasAudio
        case duration
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        caption = try container.decodeIfPresent(String.self, forKey: .metadata)
            ?? container.decodeIfPresent(String.self, forKey: .caption)

        // Try Bool first, then Int (0/1)
        if let b = try? container.decodeIfPresent(Bool.self, forKey: .sound) {
            hasAudio = b
        } else if let b = try? container.decodeIfPresent(Bool.self, forKey: .has_audio) {
            hasAudio = b
        } else if let b = try? container.decodeIfPresent(Bool.self, forKey: .hasAudio) {
            hasAudio = b
        } else if let i = try? container.decodeIfPresent(Int.self, forKey: .sound) {
            hasAudio = i != 0
        } else if let i = try? container.decodeIfPresent(Int.self, forKey: .has_audio) {
            hasAudio = i != 0
        } else {
            hasAudio = nil
        }

        duration = try container.decodeIfPresent(Double.self, forKey: .duration)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(caption, forKey: .metadata)
        try container.encodeIfPresent(hasAudio, forKey: .sound)
        try container.encodeIfPresent(duration, forKey: .duration)
    }
}
