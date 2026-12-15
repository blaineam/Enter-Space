//
//  DoppelPerceptual.swift
//  EnterSpaceShared
//
//  Perceptual hashing primitives for Doppel v2.
//
//  Three independent fingerprint families:
//    - Image pHash: 64-bit DCT-on-8x8 hash, compared via Hamming distance.
//      Built from a 32x32 grayscale luminance grid; the top-left 8x8 of the
//      2D DCT is reduced to bits by comparing each coefficient to the median
//      (excluding the DC term). Robust to scaling, mild colour shifts, and
//      moderate JPEG/HEIF compression. Not robust to rotation/cropping by
//      design — that would need ORB/SIFT or a CNN, which is out of scope.
//
//    - Video frame fingerprint: extracts thumbnails from the start (~0.5s)
//      and end (~duration-1.0s) of the file via AVAssetImageGenerator and
//      runs the image pHash on each. Two videos are considered visually
//      similar when BOTH the start and end frames match within Hamming
//      distance <= the configured threshold.
//
//    - Audio fingerprint (simplified): reads the first 30s of mono PCM,
//      windows it into 100 frames, computes the magnitude spectrum per
//      frame on a CPU FFT, bins it into 16 log-spaced energy buckets, and
//      stores 1 bit per bucket per frame (1 = above-median energy in that
//      column). The result is a 1600-bit signature compared via Hamming
//      distance. This is intentionally NOT a Chromaprint clone — it does
//      not survive heavy resampling, transcoding, or pitch shifts. It will
//      catch "same source file re-encoded at a different bitrate".
//      TODO(doppel-v3): real Chromaprint via libchromaprint or a Swift port.
//

import Foundation
import os.log

#if canImport(CoreImage)
import CoreImage
#endif

#if canImport(AVFoundation)
import AVFoundation
#endif

#if canImport(Accelerate)
import Accelerate
#endif

#if canImport(CoreGraphics)
import CoreGraphics
#endif

#if canImport(ImageIO)
import ImageIO
#endif

private let phashLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "DoppelPHash")

// MARK: - Hash types

/// 64-bit perceptual hash for an image (or extracted video frame).
public struct DoppelPHash: Hashable, Codable, Sendable {
    public let bits: UInt64
    public init(bits: UInt64) { self.bits = bits }

    /// Hamming distance between two 64-bit perceptual hashes — count of
    /// differing bits (range 0 ... 64). Used as the similarity metric;
    /// callers compare distance against a threshold.
    public func distance(to other: DoppelPHash) -> Int {
        return (bits ^ other.bits).nonzeroBitCount
    }
}

/// Pair of 64-bit hashes representing the start and end frames of a video.
/// Both are required for a video-similarity match.
public struct DoppelVideoHash: Hashable, Codable, Sendable {
    public let start: DoppelPHash
    public let end: DoppelPHash

    public init(start: DoppelPHash, end: DoppelPHash) {
        self.start = start
        self.end = end
    }

    /// Returns max(start_distance, end_distance) — the worse of the two
    /// frame distances. A pair is considered similar when this is <= threshold.
    public func distance(to other: DoppelVideoHash) -> Int {
        return max(start.distance(to: other.start), end.distance(to: other.end))
    }
}

/// 1600-bit audio signature stored as 25 UInt64s (25 * 64 = 1600).
public struct DoppelAudioFingerprint: Hashable, Codable, Sendable {
    public let words: [UInt64]   // 25 elements

    public init(words: [UInt64]) {
        self.words = words
    }

    public var bitCount: Int { words.count * 64 }

    public func distance(to other: DoppelAudioFingerprint) -> Int {
        let n = min(words.count, other.words.count)
        var d = 0
        for i in 0..<n {
            d += (words[i] ^ other.words[i]).nonzeroBitCount
        }
        return d
    }
}

// MARK: - Image perceptual hashing

public enum DoppelImageHasher {

    /// Compute a 64-bit pHash for an image at `url`. Returns nil when the
    /// file cannot be read or decoded (e.g. unsupported format, truncated).
    public static func hash(localFile url: URL) -> DoppelPHash? {
        #if canImport(CoreGraphics) && canImport(ImageIO)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, [
                kCGImageSourceShouldCache: false
              ] as CFDictionary)
        else {
            phashLogger.debug("[pHash] could not decode image at \(LogRedaction.name(url.path), privacy: .public)")
            return nil
        }
        return hash(cgImage: cg)
        #else
        return nil
        #endif
    }

    #if canImport(CoreGraphics)
    /// Hash a CGImage directly. Used for video-frame extraction where we
    /// already have the decoded frame in memory.
    public static func hash(cgImage: CGImage) -> DoppelPHash? {
        // 1. Downsample to 32x32 grayscale (one byte per pixel).
        guard let pixels = grayscale32x32(from: cgImage) else { return nil }
        // 2. Run 2D DCT over the 32x32 luminance plane.
        let dct = dct32x32(pixels)
        // 3. Take the top-left 8x8 block (lowest frequencies, where
        //    perceptually meaningful structure lives) and threshold each
        //    coefficient against the median, ignoring DC.
        var coeffs = [Double]()
        coeffs.reserveCapacity(64)
        for y in 0..<8 {
            for x in 0..<8 {
                coeffs.append(dct[y * 32 + x])
            }
        }
        // Drop DC (coeffs[0]) when computing the median so a uniformly bright
        // image doesn't bias every bit toward 1.
        let dcless = Array(coeffs.dropFirst())
        let sorted = dcless.sorted()
        let median = sorted[sorted.count / 2]
        var bits: UInt64 = 0
        for i in 0..<64 {
            if coeffs[i] > median {
                bits |= (UInt64(1) << UInt64(i))
            }
        }
        return DoppelPHash(bits: bits)
    }
    #endif

    // MARK: Internals

    #if canImport(CoreGraphics)
    /// Render `image` into a 32x32 grayscale buffer using CoreGraphics.
    /// Returns 1024 bytes of luminance, row-major.
    private static func grayscale32x32(from image: CGImage) -> [UInt8]? {
        let width = 32
        let height = 32
        let cs = CGColorSpaceCreateDeviceGray()
        // No alpha, 8 bits per component, single byte per pixel.
        let bitmapInfo = CGImageAlphaInfo.none.rawValue
        var buffer = [UInt8](repeating: 0, count: width * height)
        let success = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width,
                    space: cs,
                    bitmapInfo: bitmapInfo
                  )
            else { return false }
            // Use medium-quality scaling — high quality is overkill for hashing
            // and noticeably slower on large source images.
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return success ? buffer : nil
    }
    #endif

    /// Compute a 32x32 2D DCT-II of an UInt8 luminance buffer.
    /// Implementation: row-then-column 1D DCTs via Accelerate when available;
    /// falls back to a pure-Swift O(N^2) per row/column.
    private static func dct32x32(_ pixels: [UInt8]) -> [Double] {
        precondition(pixels.count == 32 * 32)
        var input = [Double](repeating: 0, count: 32 * 32)
        for i in 0..<input.count { input[i] = Double(pixels[i]) }
        var rowOut = [Double](repeating: 0, count: 32 * 32)
        // Row pass
        for r in 0..<32 {
            var row = [Double](repeating: 0, count: 32)
            for c in 0..<32 { row[c] = input[r * 32 + c] }
            let d = dct1D(row)
            for c in 0..<32 { rowOut[r * 32 + c] = d[c] }
        }
        var output = [Double](repeating: 0, count: 32 * 32)
        // Column pass
        for c in 0..<32 {
            var col = [Double](repeating: 0, count: 32)
            for r in 0..<32 { col[r] = rowOut[r * 32 + c] }
            let d = dct1D(col)
            for r in 0..<32 { output[r * 32 + c] = d[r] }
        }
        return output
    }

    /// 1D DCT-II of length 32. Pure Swift; the precomputed cosine table makes
    /// this fast enough that an Accelerate dependency isn't worth the surface area.
    private static func dct1D(_ input: [Double]) -> [Double] {
        let n = input.count
        var output = [Double](repeating: 0, count: n)
        for k in 0..<n {
            var sum = 0.0
            for i in 0..<n {
                sum += input[i] * Self.cosTable[k * n + i]
            }
            output[k] = sum
        }
        return output
    }

    /// Precomputed cos((π/N) * (i + 0.5) * k) table for N = 32.
    /// Hot path: dct1D evaluates this 32*32 = 1024 times per call, twice per hash.
    private static let cosTable: [Double] = {
        let n = 32
        var t = [Double](repeating: 0, count: n * n)
        for k in 0..<n {
            for i in 0..<n {
                t[k * n + i] = cos(.pi / Double(n) * (Double(i) + 0.5) * Double(k))
            }
        }
        return t
    }()
}

// MARK: - Video frame hashing

#if canImport(AVFoundation)
public enum DoppelVideoHasher {

    /// Extract a thumbnail at the given absolute time from a local video file
    /// and pHash it. Returns nil on any AVFoundation error (missing track,
    /// codec we can't decode, etc.).
    public static func hashFrame(localFile url: URL, atSeconds seconds: Double) async -> DoppelPHash? {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        // Modest size — the hasher will downscale to 32x32 anyway, so a
        // 256-wide thumbnail is more than enough and keeps memory tiny.
        gen.maximumSize = CGSize(width: 256, height: 256)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter  = CMTime(seconds: 0.5, preferredTimescale: 600)
        let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        do {
            let (cg, _) = try await gen.image(at: time)
            return DoppelImageHasher.hash(cgImage: cg)
        } catch {
            phashLogger.debug("[VideoHash] frame at \(seconds)s failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            return nil
        }
    }

    /// Hash both endpoints of a video. Returns nil if either frame extraction
    /// fails OR the asset has no usable duration.
    public static func hash(localFile url: URL) async -> DoppelVideoHash? {
        let asset = AVURLAsset(url: url)
        let duration: Double
        do {
            let cmDuration = try await asset.load(.duration)
            duration = CMTimeGetSeconds(cmDuration)
        } catch {
            phashLogger.debug("[VideoHash] duration load failed for \(LogRedaction.name(url.lastPathComponent), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            return nil
        }
        guard duration.isFinite, duration > 0 else { return nil }

        // For very short clips (< 2s), sample at 0 and at duration/2 instead.
        let startT: Double
        let endT: Double
        if duration < 2.0 {
            startT = 0.0
            endT = max(0.0, duration * 0.5)
        } else {
            startT = 0.5
            endT = max(0.0, duration - 1.0)
        }

        async let s = hashFrame(localFile: url, atSeconds: startT)
        async let e = hashFrame(localFile: url, atSeconds: endT)
        guard let sv = await s, let ev = await e else { return nil }
        return DoppelVideoHash(start: sv, end: ev)
    }
}
#endif

// MARK: - Audio fingerprinting

#if canImport(AVFoundation)
public enum DoppelAudioHasher {

    /// Number of frames sampled across the audio window. We've evolved
    /// from 100 → 50 → 32; 32 is enough for "same audio, different
    /// re-encode" detection (the mp3-to-mp3 case the user actually has)
    /// while keeping per-file CPU cost in the ~50-100 ms range.
    public static let frameCount = 32
    /// Number of frequency bins per frame.
    public static let bandCount = 8
    /// Total bits in the resulting fingerprint (frameCount * bandCount).
    public static let bitCount = frameCount * bandCount   // 256

    /// Read up to `maxSeconds` (default 30) of `url` as mono float PCM,
    /// resample to a fixed rate, then build a coarse-spectrogram
    /// fingerprint of size `bitCount`. Returns nil on read/decode failure
    /// or when the file is too short to produce even a partial fingerprint.
    ///
    /// Two non-obvious choices:
    ///   1. We force-resample everything to `targetSampleRate` (16 kHz).
    ///      Without this two re-encodes of the same source at different
    ///      sample rates would window differently → different per-band
    ///      energies → fingerprint mismatch even though they sound identical.
    ///   2. We pad / loop short audio so the produced fingerprint is always
    ///      `bitCount` bits long. Otherwise short clips produced trailing
    ///      all-zero frames which collapsed every short clip into "matches
    ///      every other short clip" buckets via the median threshold.
    public static func hash(localFile url: URL, maxSeconds: Double = 5.0) async -> DoppelAudioFingerprint? {
        // Pre-check: if this file is in an iCloud-managed location and NOT
        // yet materialized to disk, opening AVAudioFile will block while
        // macOS downloads the whole file from iCloud — for 45 audio files
        // at ~50 MB each that's gigabytes of network. Skip with a clear
        // signal so the UI can surface "download in iCloud Drive first"
        // rather than silently chugging.
        if let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus,
           status != .current {
            print("☁️ [DoppelAudio] iCloud not-current — skipping (file would block on macOS download): \(url.lastPathComponent) status=\(status.rawValue)")
            phashLogger.debug("[AudioHash] iCloud not-current for \(LogRedaction.name(url.lastPathComponent), privacy: .public)")
            return nil
        }
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            phashLogger.debug("[AudioHash] open failed for \(LogRedaction.name(url.lastPathComponent), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            return nil
        }

        let sourceFormat = file.processingFormat
        let sourceRate = sourceFormat.sampleRate
        guard sourceRate > 0 else {
            phashLogger.debug("[AudioHash] zero sample rate for \(LogRedaction.name(url.lastPathComponent), privacy: .public)")
            return nil
        }

        // Skip the first ~10s of "intro" content so re-encodes of the same
        // recording aren't dominated by shared bumper music / silence /
        // stand-up-and-greet ambience that's identical across files. Skip
        // is bounded by what the file actually contains — short clips
        // start at frame 0.
        let totalFramesAvailable = file.length
        let skipFramesDesired = AVAudioFramePosition(introSkipSeconds * sourceRate)
        let maxByTime = AVAudioFramePosition(maxSeconds * sourceRate)
        // If the file isn't at least 2x the skip, don't skip — for short
        // clips the fingerprint should cover the whole thing.
        let skipFrames = (totalFramesAvailable >= skipFramesDesired * 2) ? skipFramesDesired : 0
        let remainingAfterSkip = totalFramesAvailable - skipFrames
        let totalFrames = AVAudioFrameCount(min(remainingAfterSkip, maxByTime))
        if totalFrames < AVAudioFrameCount(sourceRate / 4) {
            phashLogger.debug("[AudioHash] too short (\(LogRedaction.text(totalFrames), privacy: .public) frames) for \(LogRedaction.name(url.lastPathComponent), privacy: .public)")
            return nil
        }

        // Seek past the skipped intro before reading.
        if skipFrames > 0 {
            file.framePosition = skipFrames
        }

        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: totalFrames) else {
            phashLogger.debug("[AudioHash] alloc input buffer failed for \(LogRedaction.name(url.lastPathComponent), privacy: .public)")
            return nil
        }
        do {
            try file.read(into: inBuffer, frameCount: totalFrames)
        } catch {
            phashLogger.debug("[AudioHash] read failed for \(LogRedaction.name(url.lastPathComponent), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            return nil
        }

        // Resample → fixed-rate mono float so the rest of the pipeline is
        // sample-rate-agnostic. AVAudioConverter handles channel mixdown +
        // sample-rate conversion in one shot.
        guard let mono = resampleToMono(inBuffer, targetSampleRate: targetSampleRate) else {
            phashLogger.debug("[AudioHash] resample failed for \(LogRedaction.name(url.lastPathComponent), privacy: .public)")
            return nil
        }
        if mono.isEmpty {
            phashLogger.debug("[AudioHash] empty mono buffer for \(LogRedaction.name(url.lastPathComponent), privacy: .public)")
            return nil
        }

        // 512-sample FFT at 16 kHz = 32ms windows. Coarser frequency
        // resolution than 1024 but 2x faster and still differentiates
        // speech bands well enough for the per-band-median threshold.
        let fftLen = 512
        // Pad / loop the mono buffer so we have exactly frameCount * fftLen
        // samples available. Looping (vs zero-padding) keeps the per-band
        // energy distribution sane for short clips — silence rows would
        // otherwise drag the median floor down to zero and corrupt the
        // threshold.
        let needed = frameCount * fftLen
        var padded: [Float]
        if mono.count >= needed {
            padded = mono
        } else {
            // Repeat the buffer until we hit the target length. Reserve the
            // exact final size up-front so the inner copy is one allocation
            // and one memmove instead of N separate appends — the previous
            // append-in-a-while-loop was O(N²) on amplification factor.
            padded = []
            padded.reserveCapacity(needed)
            let monoCount = mono.count
            while padded.count + monoCount <= needed {
                padded.append(contentsOf: mono)
            }
            let remaining = needed - padded.count
            if remaining > 0 {
                padded.append(contentsOf: mono.prefix(remaining))
            }
        }

        // Per-frame, per-band energy matrix (frameCount x bandCount).
        // Windows step by needed/frameCount (NOT fftLen) so they're spread
        // across the whole audio rather than clustered at the start.
        let stride = padded.count / frameCount
        var energy = [[Double]](repeating: [Double](repeating: 0, count: bandCount), count: frameCount)
        for f in 0..<frameCount {
            let start = f * stride
            let end = min(padded.count, start + fftLen)
            guard end - start >= fftLen else {
                // Short tail — slide back so we still get a full window.
                let backstart = max(0, padded.count - fftLen)
                let frame = Array(padded[backstart..<padded.count])
                if frame.count == fftLen {
                    energy[f] = bandEnergies(magnitudes: fftMagnitudes(frame), bandCount: bandCount)
                }
                continue
            }
            let frame = Array(padded[start..<end])
            energy[f] = bandEnergies(magnitudes: fftMagnitudes(frame), bandCount: bandCount)
        }

        // Threshold each band against the median across all frames in that
        // band — flips one bit per (frame, band). 1 bit when above median.
        var bits = [UInt64](repeating: 0, count: (bitCount + 63) / 64)
        for b in 0..<bandCount {
            var col = [Double](repeating: 0, count: frameCount)
            for f in 0..<frameCount { col[f] = energy[f][b] }
            let sorted = col.sorted()
            let median = sorted[sorted.count / 2]
            for f in 0..<frameCount {
                if energy[f][b] > median {
                    let idx = f * bandCount + b
                    bits[idx / 64] |= (UInt64(1) << UInt64(idx % 64))
                }
            }
        }
        return DoppelAudioFingerprint(words: bits)
    }

    /// Target sample rate for fingerprinting. Speech-band-friendly and cheap
    /// to FFT. Anything above ~8 kHz audio bandwidth doesn't help similarity
    /// matching for music either.
    private static let targetSampleRate: Double = 16_000

    /// Skip this much of the file before sampling — keeps shared intros /
    /// bumper music from dominating the fingerprint and producing false
    /// positives across unrelated tracks. Falls back to zero for short
    /// clips that wouldn't have meaningful content past the skip.
    private static let introSkipSeconds: Double = 10

    /// Convert any AVAudioPCMBuffer to a mono Float array at the given
    /// sample rate via AVAudioConverter. Handles channel mixdown + rate
    /// conversion in one pass. Returns nil on conversion failure.
    private static func resampleToMono(_ input: AVAudioPCMBuffer, targetSampleRate: Double) -> [Float]? {
        guard let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ) else { return nil }
        guard let converter = AVAudioConverter(from: input.format, to: outFormat) else {
            return nil
        }
        // Estimate output capacity — converter rounds up internally.
        let ratio = targetSampleRate / input.format.sampleRate
        let outCapacity = AVAudioFrameCount(Double(input.frameLength) * ratio + 1024)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCapacity) else {
            return nil
        }
        var inputDelivered = false
        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if inputDelivered {
                outStatus.pointee = .endOfStream
                return nil
            }
            inputDelivered = true
            outStatus.pointee = .haveData
            return input
        }
        if status == .error || error != nil {
            phashLogger.debug("[AudioHash] convert failed: \(LogRedaction.text(error?.localizedDescription ?? "unknown"), privacy: .public)")
            return nil
        }
        let frameLen = Int(outBuffer.frameLength)
        guard frameLen > 0, let ptr = outBuffer.floatChannelData?[0] else {
            return nil
        }
        return Array(UnsafeBufferPointer(start: ptr, count: frameLen))
    }

    // MARK: Internals

    /// Collapse an AVAudioPCMBuffer to a single mono Float channel.
    /// Handles both interleaved and non-interleaved buffers; sums channels
    /// equally and divides by channel count.
    private static func monoSamples(from buffer: AVAudioPCMBuffer) -> [Float]? {
        let frameLen = Int(buffer.frameLength)
        if frameLen == 0 { return nil }
        let channels = Int(buffer.format.channelCount)
        if channels == 0 { return nil }
        guard let floatChannelData = buffer.floatChannelData else {
            // Could be Int16 PCM — convert manually.
            if let int16Channels = buffer.int16ChannelData {
                var out = [Float](repeating: 0, count: frameLen)
                for c in 0..<channels {
                    let p = int16Channels[c]
                    for i in 0..<frameLen {
                        out[i] += Float(p[i]) / Float(Int16.max)
                    }
                }
                let inv = 1.0 / Float(channels)
                for i in 0..<frameLen { out[i] *= inv }
                return out
            }
            return nil
        }
        var out = [Float](repeating: 0, count: frameLen)
        for c in 0..<channels {
            let p = floatChannelData[c]
            for i in 0..<frameLen { out[i] += p[i] }
        }
        let inv = 1.0 / Float(channels)
        for i in 0..<frameLen { out[i] *= inv }
        return out
    }

    /// Compute the magnitude spectrum of `frame` via Accelerate's vDSP FFT.
    /// `frame.count` must be a power of two >= 32.
    private static func fftMagnitudes(_ frame: [Float]) -> [Float] {
        #if canImport(Accelerate)
        let n = frame.count
        let log2n = vDSP_Length(log2(Double(n)).rounded())
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else {
            return []
        }
        defer { vDSP_destroy_fftsetup(setup) }

        var windowed = [Float](repeating: 0, count: n)
        // Hann window — cheap and reasonable for fingerprinting.
        var window = [Float](repeating: 0, count: n)
        vDSP_hann_window(&window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        vDSP_vmul(frame, 1, window, 1, &windowed, 1, vDSP_Length(n))

        var realp = [Float](repeating: 0, count: n / 2)
        var imagp = [Float](repeating: 0, count: n / 2)
        var mags = [Float](repeating: 0, count: n / 2)
        realp.withUnsafeMutableBufferPointer { rp in
            imagp.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                windowed.withUnsafeBufferPointer { wp in
                    wp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { ptr in
                        vDSP_ctoz(ptr, 2, &split, 1, vDSP_Length(n / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(n / 2))
            }
        }
        // sqrt(mags) so we get magnitude rather than power; not strictly
        // necessary for a thresholded fingerprint, but keeps numbers from
        // becoming pathologically peaky.
        var roots = [Float](repeating: 0, count: n / 2)
        var cnt = Int32(n / 2)
        vvsqrtf(&roots, mags, &cnt)
        return roots
        #else
        // Naive DFT fallback if Accelerate isn't around (shouldn't happen on
        // any platform we actually target).
        let n = frame.count
        var mags = [Float](repeating: 0, count: n / 2)
        for k in 0..<(n / 2) {
            var re = 0.0
            var im = 0.0
            for i in 0..<n {
                let theta = -2.0 * .pi * Double(k) * Double(i) / Double(n)
                re += Double(frame[i]) * cos(theta)
                im += Double(frame[i]) * sin(theta)
            }
            mags[k] = Float(sqrt(re * re + im * im))
        }
        return mags
        #endif
    }

    /// Reduce a magnitude array into `bandCount` log-spaced energy bins.
    private static func bandEnergies(magnitudes: [Float], bandCount: Int) -> [Double] {
        var out = [Double](repeating: 0, count: bandCount)
        if magnitudes.isEmpty { return out }
        // Use log spacing across [1, magnitudes.count] so low bins are
        // narrower (most musical energy lives in the lower half of the spectrum).
        let n = magnitudes.count
        let minLog = log(1.0)
        let maxLog = log(Double(n))
        let step = (maxLog - minLog) / Double(bandCount)
        for b in 0..<bandCount {
            let lo = Int(exp(minLog + step * Double(b)))
            let hi = Int(exp(minLog + step * Double(b + 1)))
            let l = max(0, min(n - 1, lo))
            let h = max(l + 1, min(n, hi))
            var sum = 0.0
            for i in l..<h { sum += Double(magnitudes[i]) }
            out[b] = sum / Double(h - l)
        }
        return out
    }
}
#endif
