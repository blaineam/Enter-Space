//
//  DoppelMediaProbe.swift
//  EnterSpaceShared
//
//  Lightweight metadata probe used by Doppel rules (codec, resolution).
//
//  Operates on a local file URL — for remote files, the caller is expected to
//  have already downloaded the file (via DoppelDownloadManager) so that
//  AVFoundation can open it directly.
//
//  Resolution is a single Int = width * height (so ".preferLarger" maps to
//  "biggest pixel area"). Codec is reduced to a small enum-like ranking so
//  rules can express preferences like "prefer h265 over h264".
//

import Foundation
import os.log

#if canImport(AVFoundation)
import AVFoundation
import CoreMedia
#endif

#if canImport(ImageIO)
import ImageIO
#endif

private let probeLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "DoppelProbe")

/// Coarse codec identifier. Order matters: lower rawValue == "more preferred"
/// for the default `codec` factor when no explicit list is provided.
public enum DoppelCodec: String, Codable, CaseIterable, Sendable {
    // Video — modern first
    case av1
    case h265
    case vp9
    case h264
    case vp8
    case mpeg4
    case mpeg2
    // Audio — lossless first
    case flac
    case alac
    case wav
    case opus
    case aac
    case mp3
    case wma
    case unknown

    public var displayName: String {
        switch self {
        case .av1: return "AV1"
        case .h265: return "H.265 / HEVC"
        case .vp9: return "VP9"
        case .h264: return "H.264 / AVC"
        case .vp8: return "VP8"
        case .mpeg4: return "MPEG-4 Part 2"
        case .mpeg2: return "MPEG-2"
        case .flac: return "FLAC"
        case .alac: return "ALAC (Apple Lossless)"
        case .wav: return "WAV / PCM"
        case .opus: return "Opus"
        case .aac: return "AAC"
        case .mp3: return "MP3"
        case .wma: return "WMA"
        case .unknown: return "Unknown"
        }
    }

    /// Default rank for "prefer modern / higher-fidelity". Lower wins.
    public var defaultRank: Int {
        if let idx = Self.defaultOrder.firstIndex(of: self) { return idx }
        return Int.max
    }

    /// Built-in preference order used when no explicit `preferredExtensions`
    /// list is supplied for a codec rule.
    private static let defaultOrder: [DoppelCodec] = [
        .av1, .h265, .vp9, .h264, .vp8, .mpeg4, .mpeg2,
        .flac, .alac, .wav, .opus, .aac, .mp3, .wma, .unknown
    ]
}

/// Result of probing a media file for codec + pixel dimensions.
public struct DoppelMediaInfo: Hashable, Codable, Sendable {
    public let codec: DoppelCodec
    public let width: Int
    public let height: Int
    /// Asset creation date if available — used to back the `.creationDate` rule
    /// when the underlying remote doesn't surface one. Falls back to nil when
    /// the asset has no metadata creation date.
    public let creationDate: Date?
    /// True when the file has at least one audio track AND that track contains
    /// non-silent audio. We sample the first ~5s of audio and compute peak +
    /// RMS; values below the silence threshold count as "no audible content".
    /// nil = unprobed (file isn't video/audio, or probe failed).
    public let hasAudibleAudio: Bool?

    /// Track / video duration in seconds. Nil for stills + probe failures.
    /// Backs the `.duration` rule and is rendered inline so the user sees
    /// each candidate's length when picking a keeper.
    public let durationSeconds: Double?

    /// Estimated combined media bitrate in bits-per-second. Backs the
    /// `.bitrate` rule (preferLarger == "highest quality"). Nil for stills.
    public let bitrateBitsPerSecond: Int?

    public var pixelArea: Int { width * height }

    public init(codec: DoppelCodec, width: Int, height: Int, creationDate: Date? = nil, hasAudibleAudio: Bool? = nil, durationSeconds: Double? = nil, bitrateBitsPerSecond: Int? = nil) {
        self.codec = codec
        self.width = width
        self.height = height
        self.creationDate = creationDate
        self.hasAudibleAudio = hasAudibleAudio
        self.durationSeconds = durationSeconds
        self.bitrateBitsPerSecond = bitrateBitsPerSecond
    }

    public static let unknown = DoppelMediaInfo(codec: .unknown, width: 0, height: 0)
}

public enum DoppelMediaProbe {

    /// Probe a local image file via ImageIO — width/height + (best-effort)
    /// EXIF DateTimeOriginal for `creationDate`. Codec mapped from the file
    /// extension since ImageIO doesn't expose it directly.
    public static func probeImage(localFile url: URL, fileExtension: String) -> DoppelMediaInfo {
        var width = 0
        var height = 0
        var creationDate: Date? = nil
        #if canImport(ImageIO)
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            if let w = props[kCGImagePropertyPixelWidth] as? Int { width = w }
            if let h = props[kCGImagePropertyPixelHeight] as? Int { height = h }
            // EXIF block holds the most reliable original timestamp.
            if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
               let s = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
                creationDate = exifDateFormatter.date(from: s)
            }
            // TIFF DateTime as a secondary source.
            if creationDate == nil,
               let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
               let s = tiff[kCGImagePropertyTIFFDateTime] as? String {
                creationDate = exifDateFormatter.date(from: s)
            }
        }
        #endif
        // Map the extension to a codec for the `codec` factor — for stills
        // this is mostly a container/format identifier.
        let codec = imageCodec(forExtension: fileExtension)
        return DoppelMediaInfo(codec: codec, width: width, height: height, creationDate: creationDate)
    }

    /// Probe a local video file via AVFoundation. Returns codec + natural
    /// dimensions of the first video track and the asset's creation date if
    /// the container exposes one.
    public static func probeVideo(localFile url: URL) async -> DoppelMediaInfo {
        #if canImport(AVFoundation)
        let asset = AVURLAsset(url: url)
        var width = 0
        var height = 0
        var codec: DoppelCodec = .unknown
        var creationDate: Date? = nil
        var hasAudibleAudio: Bool? = nil
        var durationSeconds: Double? = nil
        var bitrateBitsPerSecond: Int? = nil

        do {
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            if let track = videoTracks.first {
                let size = try await track.load(.naturalSize)
                width = Int(abs(size.width))
                height = Int(abs(size.height))
                let descriptions = try await track.load(.formatDescriptions)
                if let cmDesc = descriptions.first {
                    let fourCC = CMFormatDescriptionGetMediaSubType(cmDesc)
                    codec = videoCodec(forFourCC: fourCC)
                }
                let videoRate = try await track.load(.estimatedDataRate)
                if videoRate.isFinite && videoRate > 0 {
                    bitrateBitsPerSecond = Int(videoRate)
                }
            }
            // Add audio track bitrate so "bitrate" reflects the full file, not
            // just the video plane.
            let audioTracksForRate = try await asset.loadTracks(withMediaType: .audio)
            if let aTrack = audioTracksForRate.first {
                let aRate = try await aTrack.load(.estimatedDataRate)
                if aRate.isFinite && aRate > 0 {
                    bitrateBitsPerSecond = (bitrateBitsPerSecond ?? 0) + Int(aRate)
                }
            }
            let metas = try await asset.load(.commonMetadata)
            for m in metas where m.commonKey == .commonKeyCreationDate {
                if let date = try await m.load(.dateValue) {
                    creationDate = date
                    break
                }
            }
            let cmDuration = try await asset.load(.duration)
            if cmDuration.isValid && cmDuration.isNumeric {
                let s = CMTimeGetSeconds(cmDuration)
                if s.isFinite && s > 0 { durationSeconds = s }
            }
            // Audible-audio probe: cheap binary signal "does this video have a
            // real audio track or is it silent?" — used by the audioContent
            // rule so a video with sound wins over a silent one.
            hasAudibleAudio = await isAudible(asset: asset)
        } catch {
            probeLogger.debug("[Probe] video probe failed for \(LogRedaction.name(url.lastPathComponent), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
        }
        return DoppelMediaInfo(codec: codec, width: width, height: height, creationDate: creationDate, hasAudibleAudio: hasAudibleAudio, durationSeconds: durationSeconds, bitrateBitsPerSecond: bitrateBitsPerSecond)
        #else
        return .unknown
        #endif
    }

    /// True iff the asset has at least one audio track AND that track contains
    /// non-silent samples within the first ~5s. Reads via AVAssetReader at low
    /// sample rate so we don't actually decode the full file. Returns false
    /// when there's no audio track at all.
    #if canImport(AVFoundation)
    private static func isAudible(asset: AVURLAsset) async -> Bool {
        do {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard let track = tracks.first else { return false }

            let reader = try AVAssetReader(asset: asset)
            // Cap to the first 5 seconds — silence checks past that are diminishing returns.
            reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: 5, preferredTimescale: 600))

            let outputSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false,
                AVNumberOfChannelsKey: 1,
                AVSampleRateKey: 8000   // tiny — only need amplitude info
            ]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
            reader.add(output)
            guard reader.startReading() else { return false }

            // Peak-detection: any sample whose absolute value exceeds the
            // silence threshold (~-50 dBFS = ~103/32767) marks audible.
            // Most "silent" tracks are dead 0s; we tolerate some background hiss.
            let silenceThresholdAbs: Int16 = 100
            while let buf = output.copyNextSampleBuffer() {
                guard let blockBuf = CMSampleBufferGetDataBuffer(buf) else { continue }
                var length = 0
                var dataPtr: UnsafeMutablePointer<Int8>? = nil
                CMBlockBufferGetDataPointer(blockBuf, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPtr)
                guard let dataPtr else { continue }
                let sampleCount = length / 2
                let samples = UnsafeBufferPointer(start: UnsafeRawPointer(dataPtr).bindMemory(to: Int16.self, capacity: sampleCount), count: sampleCount)
                for s in samples {
                    if abs(Int(s)) > Int(silenceThresholdAbs) {
                        return true
                    }
                }
            }
            return false
        } catch {
            return false
        }
    }
    #endif

    /// Probe a local audio file via AVFoundation. Width/height are 0; codec
    /// is reduced from the first audio track's format description.
    public static func probeAudio(localFile url: URL) async -> DoppelMediaInfo {
        #if canImport(AVFoundation)
        let asset = AVURLAsset(url: url)
        var codec: DoppelCodec = .unknown
        var creationDate: Date? = nil
        var durationSeconds: Double? = nil
        var bitrateBitsPerSecond: Int? = nil
        var hasAudibleAudio: Bool? = nil
        do {
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            if let track = audioTracks.first {
                let descriptions = try await track.load(.formatDescriptions)
                if let cmDesc = descriptions.first {
                    let fourCC = CMFormatDescriptionGetMediaSubType(cmDesc)
                    codec = audioCodec(forFourCC: fourCC)
                }
                let rate = try await track.load(.estimatedDataRate)
                if rate.isFinite && rate > 0 { bitrateBitsPerSecond = Int(rate) }
            }
            let metas = try await asset.load(.commonMetadata)
            for m in metas where m.commonKey == .commonKeyCreationDate {
                if let date = try await m.load(.dateValue) {
                    creationDate = date
                    break
                }
            }
            let cmDuration = try await asset.load(.duration)
            if cmDuration.isValid && cmDuration.isNumeric {
                let s = CMTimeGetSeconds(cmDuration)
                if s.isFinite && s > 0 { durationSeconds = s }
            }
            hasAudibleAudio = await isAudible(asset: asset)
        } catch {
            probeLogger.debug("[Probe] audio probe failed for \(LogRedaction.name(url.lastPathComponent), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
        }
        return DoppelMediaInfo(codec: codec, width: 0, height: 0, creationDate: creationDate, hasAudibleAudio: hasAudibleAudio, durationSeconds: durationSeconds, bitrateBitsPerSecond: bitrateBitsPerSecond)
        #else
        return .unknown
        #endif
    }

    // MARK: - Internals

    private static func imageCodec(forExtension ext: String) -> DoppelCodec {
        // Image codec is largely a placeholder for the rules engine — we
        // don't enumerate every image format here, just return .unknown.
        // Resolution and creation date are the load-bearing fields for stills.
        _ = ext
        return .unknown
    }

    #if canImport(AVFoundation)
    private static func videoCodec(forFourCC fourCC: FourCharCode) -> DoppelCodec {
        // FourCCs as written in CoreMedia. Hex literals chosen for grep-ability
        // against AVFoundation docs / WWDC samples.
        switch fourCC {
        case kCMVideoCodecType_HEVC, kCMVideoCodecType_HEVCWithAlpha:
            return .h265
        case kCMVideoCodecType_H264:
            return .h264
        case kCMVideoCodecType_AV1:
            return .av1
        case kCMVideoCodecType_VP9:
            return .vp9
        case kCMVideoCodecType_MPEG4Video:
            return .mpeg4
        case kCMVideoCodecType_MPEG2Video:
            return .mpeg2
        default:
            return .unknown
        }
    }

    private static func audioCodec(forFourCC fourCC: FourCharCode) -> DoppelCodec {
        // CoreAudio FourCC constants; only the ones we actually rank.
        switch fourCC {
        case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_LD:
            return .aac
        case kAudioFormatMPEGLayer3:
            return .mp3
        case kAudioFormatAppleLossless:
            return .alac
        case kAudioFormatFLAC:
            return .flac
        case kAudioFormatLinearPCM:
            return .wav
        case kAudioFormatOpus:
            return .opus
        default:
            return .unknown
        }
    }
    #endif

    /// EXIF dates are formatted "YYYY:MM:DD HH:mm:ss" and use device-local
    /// time without an offset. We treat them as UTC-ish — good enough for
    /// "prefer newer" tiebreaking, which only needs ordering.
    private static let exifDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        return f
    }()
}
