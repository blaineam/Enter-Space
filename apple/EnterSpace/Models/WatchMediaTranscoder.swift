//
//  WatchMediaTranscoder.swift
//  Enter Space
//
//  Phone-side media transcoding for watch sync. Originals NEVER leave
//  the phone through this path (user rule) — every synced item is
//  re-encoded down to watch scale first:
//    photos → HEIC, long edge capped at plan.photoMaxLongEdgePixels
//             (~3x the watch screen long edge) via ImageIO,
//    video  → a WATCH-SIZED 540p .mov via AVAssetExportSession with the
//             plan's preset (AVAssetExportPreset960x540, long edge ≤960px;
//             NOT 1080p — the watch panel is 410x502, so 540p is already
//             oversized for it but a fraction of the bytes and reliable to
//             transfer over WCSession),
//    audio  → AAC ≤128 kbps (plan: 96 kbps / 44.1 kHz / ≤2 ch) via
//             AVAssetReader → AVAssetWriter (.m4a) since export-session
//             presets can't pin an audio bitrate.
//  Inputs are plaintext temp files decrypted from the Keep Offline
//  mirror; outputs are plaintext temp files the caller encrypts and
//  deletes immediately.
//

import Foundation
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

enum WatchTranscodeError: Error, LocalizedError {
    case unreadableImage
    case imageEncodeFailed
    case noAudioTrack
    case exportPresetUnavailable(String)
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .unreadableImage: return "The photo could not be decoded."
        case .imageEncodeFailed: return "The photo could not be re-encoded for the watch."
        case .noAudioTrack: return "The audio file has no audio track."
        case .exportPresetUnavailable(let p): return "Export preset \(p) is unavailable for this asset."
        case .exportFailed(let why): return "Watch transcode failed: \(why)"
        }
    }
}

/// Abstraction so WatchSyncEngine is testable without AVFoundation.
protocol WatchMediaTranscoding: Sendable {
    /// Transcode `input` (plaintext) for the watch; returns a plaintext
    /// temp file the caller owns (and deletes after encrypting).
    func transcode(input: URL, kind: WatchMediaKind, plan: WatchTranscodePlan) async throws -> URL

    /// A small watch-sized poster image (JPEG bytes) for the list row: a
    /// representative frame for video, a downscaled image for photos, nil
    /// for audio. Returns nil rather than throwing — a missing poster must
    /// NEVER fail the item's sync (the row just shows the kind glyph).
    func posterImage(input: URL, kind: WatchMediaKind) async -> Data?
}

extension WatchMediaTranscoding {
    /// Default: no poster (keeps test doubles minimal; the real
    /// transcoder overrides this).
    func posterImage(input: URL, kind: WatchMediaKind) async -> Data? { nil }
}

/// Longest edge of the watch-list poster, in pixels. A list row is ~50pt
/// tall; at 2x that's ~100px, so 160 covers Retina with headroom while
/// keeping each thumbnail to a few KB inside the sealed manifest.
let watchPosterMaxEdgePixels = 160

struct WatchMediaTranscoder: WatchMediaTranscoding {

    private func outputURL(ext: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("watch-transcode-\(UUID().uuidString)")
            .appendingPathExtension(ext)
    }

    func transcode(input: URL, kind: WatchMediaKind, plan: WatchTranscodePlan) async throws -> URL {
        switch kind {
        case .photo: return try transcodePhoto(input: input, plan: plan)
        case .video: return try await transcodeVideo(input: input, plan: plan)
        case .audio: return try await transcodeAudio(input: input, plan: plan)
        }
    }

    // MARK: Poster (watch list thumbnail)

    /// Generate a tiny JPEG poster for the watch list row. Best-effort:
    /// returns nil (never throws) so a poster failure can't fail sync.
    func posterImage(input: URL, kind: WatchMediaKind) async -> Data? {
        switch kind {
        case .photo:
            return posterFromImageSource(input)
        case .video:
            return await posterFromVideo(input)
        case .audio:
            return nil // audio rows show the music glyph
        }
    }

    /// Downscaled JPEG from an image file via ImageIO (orientation baked in).
    /// Wrapped in an autoreleasepool: ImageIO returns autoreleased CFData/CGImage
    /// objects that, in an async sync loop, would otherwise accumulate until the
    /// Task suspends — a per-item drain keeps peak memory flat across the batch.
    private func posterFromImageSource(_ input: URL) -> Data? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
                  CGImageSourceGetCount(source) > 0 else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: watchPosterMaxEdgePixels
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return jpegData(from: cg)
        }
    }

    /// A representative frame (~1s in, or the first frame) as a JPEG poster.
    private func posterFromVideo(_ input: URL) async -> Data? {
        let asset = AVURLAsset(url: input)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: watchPosterMaxEdgePixels, height: watchPosterMaxEdgePixels)
        // Aim ~1s in so we skip black lead-in frames; clamp to duration.
        let duration = (try? await asset.load(.duration)) ?? .zero
        let target: CMTime
        if duration.isValid, duration.seconds > 1.2 {
            target = CMTime(seconds: 1, preferredTimescale: 600)
        } else {
            target = .zero
        }
        guard let cg = try? await generator.image(at: target).image else {
            // Retry at the very first frame if the seek failed.
            guard let first = try? await generator.image(at: .zero).image else { return nil }
            return jpegData(from: first)
        }
        return jpegData(from: cg)
    }

    /// Encode a CGImage to compact JPEG bytes.
    private func jpegData(from cg: CGImage) -> Data? {
        autoreleasepool {
            let data = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.6] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            return data as Data
        }
    }

    // MARK: Photo → downscaled HEIC

    private func transcodePhoto(input: URL, plan: WatchTranscodePlan) throws -> URL {
        // autoreleasepool: the decoded thumbnail CGImage + ImageIO destination
        // buffers are autoreleased and would otherwise pile up across a 45-item
        // sync batch (the OOM jetsam path). Draining per photo keeps peak flat.
        try autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
                  CGImageSourceGetCount(source) > 0 else {
                throw WatchTranscodeError.unreadableImage
            }
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, // bake EXIF orientation
                kCGImageSourceThumbnailMaxPixelSize: plan.photoMaxLongEdgePixels
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                throw WatchTranscodeError.unreadableImage
            }
            let out = outputURL(ext: "heic")
            guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.heic.identifier as CFString, 1, nil) else {
                throw WatchTranscodeError.imageEncodeFailed
            }
            let destOptions: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: plan.heicQuality
            ]
            CGImageDestinationAddImage(dest, cgImage, destOptions as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                try? FileManager.default.removeItem(at: out)
                throw WatchTranscodeError.imageEncodeFailed
            }
            return out
        }
    }

    // MARK: Video → HEVC preset export

    private func transcodeVideo(input: URL, plan: WatchTranscodePlan) async throws -> URL {
        let asset = AVURLAsset(url: input)
        guard let session = AVAssetExportSession(asset: asset, presetName: plan.videoExportPreset) else {
            throw WatchTranscodeError.exportPresetUnavailable(plan.videoExportPreset)
        }
        // The 960x540 preset re-encodes to H.264 at a fixed bitrate with NO size
        // ceiling — for already-efficient sources (HEVC, VR/180 clips) that can
        // produce a watch blob LARGER than the original. Cap the export length
        // so the watch copy is always meaningfully smaller than the source.
        // AVFoundation honors fileLengthLimit as a best-effort byte budget,
        // trading bitrate to fit. We target ~50% of the source (and never more
        // than a sane absolute cap) so the wrist copy is genuinely "compact".
        if let attrs = try? FileManager.default.attributesOfItem(atPath: input.path),
           let sourceBytes = (attrs[.size] as? NSNumber)?.int64Value, sourceBytes > 0 {
            let halfSource = sourceBytes / 2
            let absoluteCap: Int64 = 150 * 1024 * 1024 // 150 MiB hard ceiling for the watch
            // Floor so tiny clips still get a usable budget rather than 0.
            let budget = max(2 * 1024 * 1024, min(halfSource, absoluteCap))
            session.fileLengthLimit = budget
        }
        let out = outputURL(ext: "mov")
        do {
            try await session.export(to: out, as: .mov)
        } catch {
            try? FileManager.default.removeItem(at: out)
            throw WatchTranscodeError.exportFailed(error.localizedDescription)
        }
        return out
    }

    // MARK: Audio → AAC (bitrate-pinned)

    /// AVAssetReader first; when it cannot read the file (some MP3s and
    /// FLACs fail part-way with "Invalid sample cursor"), decode it with
    /// AVAudioFile instead, which goes through a different decoder stack.
    private func transcodeAudio(input: URL, plan: WatchTranscodePlan) async throws -> URL {
        do {
            return try await transcodeAudioWithReader(input: input, plan: plan)
        } catch {
            do {
                return try Self.transcodeAudioWithAudioFile(input: input, output: outputURL(ext: "m4a"), plan: plan)
            } catch {
                // Report the reader's reason only when the fallback has none of its own.
            }
            throw error
        }
    }

    /// Decode with AVAudioFile and encode AAC through AVAudioConverter.
    static func transcodeAudioWithAudioFile(input: URL, output: URL, plan: WatchTranscodePlan) throws -> URL {
        let source = try AVAudioFile(forReading: input)
        let inFormat = source.processingFormat
        let channels = max(1, min(Int(inFormat.channelCount), plan.audioChannelLimit))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: plan.audioSampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: min(plan.audioBitrate, WatchTranscodePlan.audioBitrateCap)
        ]
        do {
            let target = try AVAudioFile(forWriting: output, settings: settings,
                                         commonFormat: .pcmFormatFloat32, interleaved: false)
            let outFormat = target.processingFormat
            guard let converter = AVAudioConverter(from: inFormat, to: outFormat),
                  let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: 16_384),
                  let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: 16_384) else {
                throw WatchTranscodeError.exportFailed("audio converter unavailable")
            }
            var readError: Error?
            var wroteFrames: AVAudioFramePosition = 0
            while true {
                outBuffer.frameLength = 0
                var conversionError: NSError?
                let status = converter.convert(to: outBuffer, error: &conversionError) { _, inputStatus in
                    do {
                        inBuffer.frameLength = 0
                        try source.read(into: inBuffer)
                    } catch {
                        readError = error
                    }
                    if readError != nil || inBuffer.frameLength == 0 {
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    inputStatus.pointee = .haveData
                    return inBuffer
                }
                if let conversionError { throw conversionError }
                if outBuffer.frameLength > 0 {
                    try target.write(from: outBuffer)
                    wroteFrames += AVAudioFramePosition(outBuffer.frameLength)
                }
                if status == .endOfStream || status == .error || (status == .inputRanDry && outBuffer.frameLength == 0) { break }
            }
            // A file that decoded to nothing is a failure, not an empty song.
            if wroteFrames == 0 { throw readError ?? WatchTranscodeError.exportFailed("no audio could be decoded") }
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        return output
    }

    private func transcodeAudioWithReader(input: URL, plan: WatchTranscodePlan) async throws -> URL {
        let asset = AVURLAsset(url: input)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw WatchTranscodeError.noAudioTrack
        }

        let reader = try AVAssetReader(asset: asset)
        // AudioMixOutput (not TrackOutput) so the reader itself folds
        // down to the plan's sample rate / channel count.
        let lpcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: plan.audioSampleRate,
            AVNumberOfChannelsKey: plan.audioChannelLimit,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let readerOutput = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: lpcmSettings)
        guard reader.canAdd(readerOutput) else {
            throw WatchTranscodeError.exportFailed("reader output rejected")
        }
        reader.add(readerOutput)

        let out = outputURL(ext: "m4a")
        let writer = try AVAssetWriter(outputURL: out, fileType: .m4a)
        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: plan.audioSampleRate,
            AVNumberOfChannelsKey: plan.audioChannelLimit,
            AVEncoderBitRateKey: min(plan.audioBitrate, WatchTranscodePlan.audioBitrateCap)
        ]
        let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        writerInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(writerInput) else {
            throw WatchTranscodeError.exportFailed("writer input rejected")
        }
        writer.add(writerInput)

        guard reader.startReading() else {
            throw WatchTranscodeError.exportFailed(reader.error?.localizedDescription ?? "reader start failed")
        }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw WatchTranscodeError.exportFailed(writer.error?.localizedDescription ?? "writer start failed")
        }
        writer.startSession(atSourceTime: .zero)

        let queue = DispatchQueue(label: "watch-audio-transcode")
        // AVAssetWriterInput/AVAssetReaderOutput are not Sendable, but
        // the pump closure runs exclusively on `queue` (AVFoundation's
        // documented requestMediaDataWhenReady contract), so handing
        // them across is safe.
        nonisolated(unsafe) let pumpInput = writerInput
        nonisolated(unsafe) let pumpOutput = readerOutput
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            pumpInput.requestMediaDataWhenReady(on: queue) {
                while pumpInput.isReadyForMoreMediaData {
                    // Drain each sample buffer immediately — CMSampleBuffers are
                    // large and autoreleased; without a per-sample pool they pile
                    // up for the whole track before the queue returns to a drain.
                    let done: Bool = autoreleasepool {
                        if let sample = pumpOutput.copyNextSampleBuffer() {
                            pumpInput.append(sample)
                            return false
                        }
                        return true
                    }
                    if done {
                        pumpInput.markAsFinished()
                        cont.resume()
                        return
                    }
                }
            }
        }

        await writer.finishWriting()
        if reader.status == .failed || writer.status == .failed {
            let why = reader.error?.localizedDescription
                ?? writer.error?.localizedDescription ?? "unknown"
            try? FileManager.default.removeItem(at: out)
            throw WatchTranscodeError.exportFailed(why)
        }
        return out
    }
}

/// Lightweight AV probe used by the watch-sync engine to capture playback
/// DURATION and AUDIO-PRESENCE at sync time, so the watch can show a clip's
/// length and a "has sound" glyph while browsing — without downloading the blob.
enum WatchMediaProbe {
    struct Result { var duration: Double?; var hasAudio: Bool? }

    static func inspect(_ url: URL) async -> Result {
        let asset = AVURLAsset(url: url)
        var duration: Double?
        if let d = try? await asset.load(.duration), d.isNumeric {
            let secs = CMTimeGetSeconds(d)
            if secs.isFinite, secs > 0 { duration = secs }
        }
        var hasAudio: Bool?
        if let tracks = try? await asset.loadTracks(withMediaType: .audio) {
            hasAudio = !tracks.isEmpty
        }
        return Result(duration: duration, hasAudio: hasAudio)
    }

    /// True when the image file at `url` is animated (GIF / APNG / animated
    /// HEIC) — i.e. has more than one frame. Cheap ImageIO header read.
    static func isAnimatedImage(_ url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceGetCount(src) > 1
    }
}
