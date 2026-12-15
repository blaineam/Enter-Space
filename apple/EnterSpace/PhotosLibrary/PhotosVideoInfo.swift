//
//  PhotosVideoInfo.swift
//  Enter Space
//
//  Deep metadata for VIDEO items in the Photos Library info panel.
//
//  The ⓘ panel's EXIF path (`PhotosExifLoader`) range-fetches an image
//  header prefix and reads it with CGImageSource — image-oriented, so videos
//  surfaced almost nothing beyond the indexed basics. This loader opens an
//  `AVURLAsset` over the SAME transport precedence the player uses
//  (decrypted offline copy when stored, else the rclone RC HTTPS stream via
//  `makeForRCStream`) and surfaces:
//    • duration, dimensions + aspect ratio, frame rate
//    • codecs (video + audio, human names — "HEVC / AAC"), estimated bitrate
//    • audio channel layout + sample rate
//    • QuickTime creation date, camera make/model, software
//    • GPS from `com.apple.quicktime.location.ISO6709`, parsed to lat/lon so
//      the panel's existing tappable Location row works exactly like photos
//
//  Everything loads through the async `load(...)` APIs — the panel never
//  blocks; rows stream in progressively (transport basics first, container
//  metadata second) behind a redacted placeholder.
//
//  Also home to `PhotosRCStream`, the loopback RC HTTPS URL + Basic-auth
//  helper this folder previously copied into PhotosVideoPlayerView and
//  PhotosExifLoader (both now delegate here).
//
//  iOS/macOS only — excluded from the tvOS surface by the guard below, like
//  the rest of PhotosLibrary/.
//

#if !os(tvOS)

import Foundation
import AVFoundation
import CoreMedia
import MediaStream

// MARK: - RC stream URL + auth (shared helper)

/// Loopback HTTPS URL + Basic-auth header for the rclone RC file server —
/// the single definition for the Photos Library (player, EXIF loader, video
/// info loader). Mirrors RemoteThumbnailLoader.buildHTTPURL/authHeader
/// (private in an out-of-scope file).
enum PhotosRCStream {
    static func url(remote: String, path: String) -> URL? {
        let rclone = Rclone.getInstance()
        // Mirrored library folder: start from the fastest reachable copy.
        // (Fetches through `RCStreamRouting` / the stream loader still fail
        // over to the other copies; plain byte streams take this pick.)
        let routed = MediaMirrorRouter.shared.preferred(remote: remote, path: path)
        let remote = routed.remote
        let path = routed.path
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let encodedPath = cleanPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanPath
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote

        var components = URLComponents()
        components.scheme = "https"
        components.host = "127.0.0.1"
        components.port = Int(rclone.httpsPort)
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        return components.url
    }

    static func authHeader() -> String? {
        let pw = Rclone.getInstance().sharedPassword
        guard !pw.isEmpty,
              let data = "\(defaultUser):\(pw)".data(using: .utf8) else {
            return nil
        }
        return "Basic \(data.base64EncodedString())"
    }
}

// MARK: - Video info loader

enum PhotosVideoInfoLoader {

    /// Cumulative snapshot: the stream yields once with the transport basics
    /// (duration / dimensions / fps / codecs / bitrate / audio) and once more
    /// with the container metadata (created / camera / software / GPS).
    struct Details {
        var rows: [PhotosExifRow] = []
        var coordinate: (lat: Double, lon: Double)?
    }

    /// Video-file extensions a `.pano360` item may carry (Insta360 `.insv`
    /// etc.) — same set the viewer uses to route 360 video vs 360 still.
    private static let videoExtensions: Set<String> =
        ["insv", "mp4", "mov", "m4v", "mkv", "webm", "ts", "m2ts", "mts", "avi", "3gp", "mpg", "mpeg"]

    /// Whether the info panel should run the video metadata path for `item`:
    /// genuine videos, Live Photos (their paired motion clip), and 360 VIDEO
    /// (which the image-EXIF path can't read).
    nonisolated static func providesVideoInfo(for item: MediaIndexItem) -> Bool {
        switch item.kind {
        case .video, .live:
            return true
        case .pano360:
            return videoExtensions.contains((item.path as NSString).pathExtension.lowercased())
        case .photo, .raw, .screenshot, .panorama:
            return false
        }
    }

    /// Progressive metadata for one item. Finishes after the final snapshot;
    /// terminating the loop (panel closed / item changed) cancels the load.
    static func details(for item: MediaIndexItem) -> AsyncStream<Details> {
        AsyncStream { continuation in
            let task = Task {
                defer { continuation.finish() }
                guard let asset = await makeAsset(for: item) else { return }
                var details = Details()
                details.rows = await transportRows(asset: asset, item: item)
                guard !Task.isCancelled else { return }
                continuation.yield(details)

                let meta = await metadataDetails(asset: asset)
                guard !Task.isCancelled else { return }
                details.rows += meta.rows
                details.coordinate = meta.coordinate
                continuation.yield(details)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Asset construction (player-identical precedence)

    /// Paths to probe: the item itself, except Live Photos, whose motion
    /// lives in a sibling `.mov` — try the case variants like LivePhotoView.
    private static func candidatePaths(for item: MediaIndexItem) -> [String] {
        guard item.kind == .live else { return [item.path] }
        let ns = item.path as NSString
        let base = ns.deletingPathExtension
        guard base != item.path else { return [] }
        return [base + ".mov", base + ".MOV"]
    }

    private static func makeAsset(for item: MediaIndexItem) async -> AVURLAsset? {
        // OFFLINE-FIRST: a stored download reads from the decrypted local
        // copy — no network, exactly like PhotosVideoPlayerView.makePlayer.
        // (Live Photos store the STILL, so their motion probe stays remote.)
        if item.kind != .live, let offlineURL = await PhotosOfflineMedia.fileURLIfStored(item) {
            return AVURLAsset(url: offlineURL)
        }

        let candidates = candidatePaths(for: item)
        for (index, path) in candidates.enumerated() {
            guard let url = PhotosRCStream.url(remote: item.remote, path: path) else { continue }
            var options: [String: Any] = [
                // Skip the tail seek on non-faststart MP4s — nominal duration
                // is plenty for an info panel.
                AVURLAssetPreferPreciseDurationAndTimingKey: false
            ]
            if let auth = PhotosRCStream.authHeader() {
                options["AVURLAssetHTTPHeaderFieldsKey"] = ["Authorization": auth]
            }
            let asset = AVURLAsset.makeForRCStream(url: url, options: options)
            // Single candidate: hand it back unprobed (the row loads fail
            // soft). Multiple candidates (Live motion): probe so a missing
            // exact-case sibling falls through to the `.MOV` variant.
            if candidates.count == 1 || index == candidates.count - 1 {
                return asset
            }
            if let duration = try? await asset.load(.duration), duration.isNumeric {
                return asset
            }
        }
        return nil
    }

    // MARK: Phase 1 — transport basics

    static func transportRows(asset: AVURLAsset, item: MediaIndexItem) async -> [PhotosExifRow] {
        var rows: [PhotosExifRow] = []
        func add(_ key: String, _ value: String?) {
            if let value, !value.isEmpty { rows.append(PhotosExifRow(key: key, value: value)) }
        }

        let duration = (try? await asset.load(.duration)) ?? .invalid
        let seconds = duration.isNumeric ? duration.seconds : 0
        // The panel already shows the INDEXED duration row when present —
        // only fill the gap.
        if item.duration == nil, seconds > 0 {
            add("Duration", formattedDuration(seconds))
        }

        var videoCodecs: [String] = []
        var audioCodec: String?
        var estimatedBits: Double = 0

        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        if let track = videoTracks.first {
            if let (naturalSize, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                let displaySize = naturalSize.applying(transform)
                let width = Int(abs(displaySize.width).rounded())
                let height = Int(abs(displaySize.height).rounded())
                if width > 0, height > 0 {
                    // The indexed Dimensions row renders when the scanner had
                    // them; otherwise surface the track's.
                    if item.width == nil || item.height == nil {
                        add("Dimensions", "\(width) × \(height)")
                    }
                    add("Aspect Ratio", aspectString(width: width, height: height))
                }
            }
            if let fps = try? await track.load(.nominalFrameRate), fps > 0 {
                add("Frame Rate", String(format: "%g fps", (Double(fps) * 100).rounded() / 100))
            }
        }
        for track in videoTracks {
            guard let descriptions = try? await track.load(.formatDescriptions) else { continue }
            for description in descriptions {
                let name = codecName(fourCC: CMFormatDescriptionGetMediaSubType(description), video: true)
                if !videoCodecs.contains(name) { videoCodecs.append(name) }
            }
            if let rate = try? await track.load(.estimatedDataRate), rate > 0 {
                estimatedBits += Double(rate)
            }
        }

        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        if let track = audioTracks.first,
           let descriptions = try? await track.load(.formatDescriptions),
           let description = descriptions.first {
            audioCodec = codecName(fourCC: CMFormatDescriptionGetMediaSubType(description), video: false)
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
                let channels = Int(asbd.mChannelsPerFrame)
                let channelText: String
                switch channels {
                case 1: channelText = "Mono"
                case 2: channelText = "Stereo"
                default: channelText = "\(channels) channels"
                }
                if asbd.mSampleRate > 0 {
                    add("Audio", "\(channelText) · \(String(format: "%g", asbd.mSampleRate / 1000)) kHz")
                } else {
                    add("Audio", channelText)
                }
            }
        }
        for track in audioTracks {
            if let rate = try? await track.load(.estimatedDataRate), rate > 0 {
                estimatedBits += Double(rate)
            }
        }

        let codecLine = (videoCodecs + (audioCodec.map { [$0] } ?? [])).joined(separator: " / ")
        add("Codec", codecLine.isEmpty ? nil : codecLine)

        // Track-reported rate when available; else whole-file size ÷ duration.
        if estimatedBits <= 0, seconds > 0, item.size > 0 {
            estimatedBits = Double(item.size) * 8 / seconds
        }
        if estimatedBits > 0 {
            add("Bitrate", formattedBitrate(estimatedBits))
        }

        return rows
    }

    // MARK: Phase 2 — container metadata

    static func metadataDetails(asset: AVURLAsset) async -> Details {
        var details = Details()
        func add(_ key: String, _ value: String?) {
            if let value, !value.isEmpty { details.rows.append(PhotosExifRow(key: key, value: value)) }
        }

        // Creation date: the asset-level item (mvhd / QuickTime metadata).
        if let created = try? await asset.load(.creationDate),
           let date = try? await created.load(.dateValue) {
            add("Created", date.formatted(date: .abbreviated, time: .shortened))
        }

        // Common-key metadata covers the QuickTime keys
        // (com.apple.quicktime.make/model/software/location.ISO6709) plus
        // their MP4/iTunes equivalents.
        let common = (try? await asset.load(.commonMetadata)) ?? []
        func firstString(_ key: AVMetadataKey) async -> String? {
            for item in common where item.commonKey == key {
                if let value = try? await item.load(.stringValue), !value.isEmpty {
                    return value
                }
            }
            return nil
        }

        add("Camera Make", await firstString(.commonKeyMake))
        add("Camera Model", await firstString(.commonKeyModel))
        add("Software", await firstString(.commonKeySoftware))

        if let iso6709 = await firstString(.commonKeyLocation),
           let coordinate = parseISO6709(iso6709) {
            details.coordinate = coordinate
        }
        return details
    }

    // MARK: Formatting helpers

    static func formattedDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let m = total / 60, s = total % 60
        if m >= 60 { return String(format: "%d:%02d:%02d", m / 60, m % 60, s) }
        return String(format: "%d:%02d", m, s)
    }

    static func formattedBitrate(_ bitsPerSecond: Double) -> String {
        if bitsPerSecond >= 1_000_000 {
            return String(format: "%.1f Mbps", bitsPerSecond / 1_000_000)
        }
        return String(format: "%.0f kbps", bitsPerSecond / 1_000)
    }

    /// "16:9" for tidy ratios, "2.39:1" for anything cinematic/odd.
    static func aspectString(width: Int, height: Int) -> String? {
        guard width > 0, height > 0 else { return nil }
        func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
        let divisor = gcd(width, height)
        let rw = width / divisor, rh = height / divisor
        if rw <= 40, rh <= 40 { return "\(rw):\(rh)" }
        return String(format: "%.2f:1", Double(width) / Double(height))
    }

    /// Human codec names from CoreMedia four-char codes; unknown codes fall
    /// back to the raw fourCC so the row is still informative.
    static func codecName(fourCC: FourCharCode, video: Bool) -> String {
        let known: [String: String] = video
            ? [
                "avc1": "H.264", "avc3": "H.264",
                "hvc1": "HEVC", "hev1": "HEVC",
                "dvh1": "Dolby Vision HEVC", "dvhe": "Dolby Vision HEVC",
                "av01": "AV1", "vp09": "VP9", "vp08": "VP8",
                "mp4v": "MPEG-4", "jpeg": "Motion JPEG",
                "apch": "ProRes 422 HQ", "apcn": "ProRes 422",
                "apcs": "ProRes 422 LT", "apco": "ProRes 422 Proxy",
                "ap4h": "ProRes 4444", "ap4x": "ProRes 4444 XQ",
            ]
            : [
                "aac ": "AAC", "lpcm": "Linear PCM", "alac": "Apple Lossless",
                "ac-3": "Dolby Digital", "ec-3": "Dolby Digital Plus",
                "opus": "Opus", ".mp3": "MP3", "flac": "FLAC",
                "sowt": "PCM", "twos": "PCM", "mp4a": "AAC",
            ]
        let raw = fourCCString(fourCC)
        return known[raw] ?? known[raw.lowercased()] ?? raw.trimmingCharacters(in: .whitespaces).uppercased()
    }

    static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii) ?? String(code)
    }

    // MARK: ISO 6709 ("+34.0595-118.4460+091.541/") → lat/lon

    /// Parses the QuickTime location string: latitude then longitude as
    /// signed groups (decimal degrees on Apple devices; degrees+minutes
    /// DDMM.m/DDDMM.m per the standard is converted when the plain reading
    /// falls out of range). Altitude/CRS suffixes are ignored.
    static func parseISO6709(_ string: String) -> (lat: Double, lon: Double)? {
        var groups: [Double] = []
        var current = ""
        for character in string {
            if character == "+" || character == "-" {
                if let value = Double(current), !current.isEmpty { groups.append(value) }
                current = String(character)
            } else if character.isNumber || character == "." {
                current.append(character)
            } else {
                break // "/" or CRS id ends the coordinate section
            }
        }
        if let value = Double(current), !current.isEmpty { groups.append(value) }
        guard groups.count >= 2 else { return nil }

        var lat = groups[0]
        var lon = groups[1]
        // Degrees+minutes forms (±DDMM.m / ±DDDMM.m) read as out-of-range
        // decimals — convert.
        if abs(lat) > 90 {
            let sign: Double = lat < 0 ? -1 : 1
            let magnitude = abs(lat)
            lat = sign * ((magnitude / 100).rounded(.down) + magnitude.truncatingRemainder(dividingBy: 100) / 60)
        }
        if abs(lon) > 180 {
            let sign: Double = lon < 0 ? -1 : 1
            let magnitude = abs(lon)
            lon = sign * ((magnitude / 100).rounded(.down) + magnitude.truncatingRemainder(dividingBy: 100) / 60)
        }
        guard abs(lat) <= 90, abs(lon) <= 180, !(lat == 0 && lon == 0) else { return nil }
        return (lat, lon)
    }
}

#endif
