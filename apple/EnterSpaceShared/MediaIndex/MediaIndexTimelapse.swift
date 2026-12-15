//
//  MediaIndexTimelapse.swift
//  EnterSpaceShared
//
//  Automatic timelapse grouping for the Media Index Core: detects runs of
//  time-series photos (drone/rig timelapses shot at a FIXED interval) inside
//  a source's already-indexed items and materializes each run as an
//  auto-album (`MediaIndexAlbum.Origin.timelapse`). The existing Albums UI
//  presents them with zero new UI, and every raw frame is preserved — frames
//  stay in the timeline; membership is additive, nothing is hidden/deleted.
//
//  DETECTION IS DELIBERATELY CONSERVATIVE (false groups are worse than
//  missed ones):
//    • ≥ 20 frames (threshold injectable for tests),
//    • one (folder, extension, pixel-dimensions, camera) group — when the
//      camera EXIF is absent, the file-name STEM PATTERN (digit runs
//      collapsed) must match instead, so "DJI_0001…DJI_0400" still group
//      while unrelated same-folder files don't,
//    • consecutive capture timestamps with REGULAR spacing: running median
//      interval ≤ 60s and every gap within ~2× the median (±1.5s jitter for
//      whole-second EXIF timestamps). Ordinary shooting is irregular and
//      splits long before reaching 20 frames.
//
//  This is a pure, store-agnostic grouping kernel — `MediaIndexStore.
//  rebuildTimelapseAlbums(sourceID:)` feeds it decrypted rows and owns the
//  clear+rebuild materialization (deterministic album ids, idempotent across
//  rescans). Everything runs on in-store data: no listing, no ranged reads.
//

#if !FILE_PROVIDER_EXTENSION

import Foundation
import CryptoKit

public nonisolated enum MediaIndexTimelapseGrouper {

    /// One candidate frame — a decrypted projection of an `items` row.
    public struct Frame: Sendable, Equatable {
        public var id: String
        public var path: String
        public var captureDate: Date
        public var width: Int?
        public var height: Int?
        public var camera: String?

        public init(id: String, path: String, captureDate: Date,
                    width: Int? = nil, height: Int? = nil, camera: String? = nil) {
            self.id = id
            self.path = path
            self.captureDate = captureDate
            self.width = width
            self.height = height
            self.camera = camera
        }

        var folder: String { (path as NSString).deletingLastPathComponent }
    }

    /// One detected run, frames in capture order.
    public struct Run: Sendable, Equatable {
        public var frames: [Frame]
        public var startDate: Date { frames[0].captureDate }
        public var folder: String { frames[0].folder }
    }

    /// Median interval above which a series is "someone taking pictures",
    /// not a timelapse rig.
    public static let maxMedianInterval: TimeInterval = 60
    /// Runs shorter than this are far more likely bursts of ordinary
    /// shooting that happened to be evenly spaced.
    public static let defaultMinFrames = 20
    /// Whole-second EXIF timestamps quantize sub-second cadences — allow
    /// this much absolute slack around the 2×-median regularity window.
    static let jitterTolerance: TimeInterval = 1.5

    // MARK: - Detection

    /// Detect timelapse runs among a single source's frames. Frames without
    /// a capture date must be excluded by the caller (the store query does).
    public static func detectRuns(
        frames: [Frame],
        minFrames: Int = defaultMinFrames,
        maxMedianInterval: TimeInterval = maxMedianInterval
    ) -> [Run] {
        guard frames.count >= minFrames, minFrames >= 2 else { return [] }

        // Group by (folder, extension, dimensions, camera-or-stem-pattern):
        // a rig shoots one camera at one resolution into one folder, and the
        // grouping key keeps a sibling camera's shots (or the same shoot's
        // JPG+DNG pairs) from corrupting each other's gap statistics.
        var groups: [String: [Frame]] = [:]
        for frame in frames {
            let name = (frame.path as NSString).lastPathComponent
            let ext = (name as NSString).pathExtension.lowercased()
            let dims: String
            if let w = frame.width, let h = frame.height {
                dims = "\(w)x\(h)"
            } else {
                dims = "?" // dimensions unknown (deep pass pending) — group together
            }
            let cameraKey: String
            if let camera = frame.camera?.trimmingCharacters(in: .whitespaces),
               !camera.isEmpty {
                cameraKey = "cam:\(camera.lowercased())"
            } else {
                // No camera EXIF: require the same file-name stem PATTERN
                // instead (digit runs collapsed — "DJI_0042" → "dji_#").
                cameraKey = "stem:\(stemPattern((name as NSString).deletingPathExtension))"
            }
            let key = "\(frame.folder)|\(ext)|\(dims)|\(cameraKey)"
            groups[key, default: []].append(frame)
        }

        var runs: [Run] = []
        for group in groups.values where group.count >= minFrames {
            let sorted = group.sorted {
                ($0.captureDate, $0.path) < ($1.captureDate, $1.path)
            }
            runs.append(contentsOf: regularRuns(
                in: sorted, minFrames: minFrames, maxMedianInterval: maxMedianInterval))
        }
        return runs.sorted { ($0.startDate, $0.frames[0].id) < ($1.startDate, $1.frames[0].id) }
    }

    /// Split one sorted group at irregular gaps and keep the regular
    /// stretches that qualify. Regularity is judged against the RUNNING
    /// median of the accepted gaps — timelapse rigs shoot at a fixed
    /// interval, so genuine runs converge immediately, while hand shooting
    /// trips the 2×-median window within a few frames.
    private static func regularRuns(
        in frames: [Frame], minFrames: Int, maxMedianInterval: TimeInterval
    ) -> [Run] {
        var runs: [Run] = []
        var current: [Frame] = [frames[0]]
        var gaps: [TimeInterval] = []

        func flush() {
            if current.count >= minFrames,
               !gaps.isEmpty,
               median(gaps) <= maxMedianInterval {
                runs.append(Run(frames: current))
            }
        }

        for frame in frames.dropFirst() {
            let gap = frame.captureDate.timeIntervalSince(current[current.count - 1].captureDate)
            let accepted: Bool
            if gaps.isEmpty {
                // Seeding gap: anything a ≤60s-median run could still absorb.
                accepted = gap <= 2 * maxMedianInterval + jitterTolerance
            } else {
                let med = median(gaps)
                accepted = gap <= 2 * med + jitterTolerance
                    && gap + jitterTolerance >= med / 2
            }
            if accepted {
                current.append(frame)
                gaps.append(gap)
            } else {
                flush()
                current = [frame]
                gaps = []
            }
        }
        flush()
        return runs
    }

    private static func median(_ values: [TimeInterval]) -> TimeInterval {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[mid - 1] + sorted[mid]) / 2
        }
        return sorted[mid]
    }

    /// File-name stem with every digit run collapsed to "#": the pattern
    /// key that stands in for the camera when EXIF make/model is absent.
    /// "DJI_0042" and "DJI_0999" share "dji_#"; "IMG_0042" does not.
    static func stemPattern(_ stem: String) -> String {
        var out = ""
        var inDigits = false
        for ch in stem.lowercased() {
            if ch.isNumber {
                if !inDigits { out.append("#") }
                inDigits = true
            } else {
                out.append(ch)
                inDigits = false
            }
        }
        return out
    }

    // MARK: - Materialization identity

    /// Deterministic album id from (remote, folder, first-frame id) — the
    /// same run always maps to the same album, so rescans UPDATE membership
    /// (and the title's frame count) instead of duplicating. A run that
    /// grows at the tail keeps its id; only a change of FIRST frame mints a
    /// new one, and the clear+rebuild in `rebuildTimelapseAlbums` retires
    /// the old id in the same pass.
    public static func albumID(remote: String, folder: String, firstFrameID: String) -> String {
        let digest = SHA256.hash(
            data: Data("album|timelapse|\(remote)|\(folder)|\(firstFrameID)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// "Timelapse — June 15, 2024 (240 frames)" (start date of the run).
    public static func title(startDate: Date, frameCount: Int, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = calendar.locale ?? .current
        formatter.setLocalizedDateFormatFromTemplate("MMMMdyyyy")
        return "Timelapse — \(formatter.string(from: startDate)) (\(frameCount) frames)"
    }
}

#endif // !FILE_PROVIDER_EXTENSION
