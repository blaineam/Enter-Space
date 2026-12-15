//
//  FileInfoLogic.swift
//  Enter Space
//
//  The pure, UI-free half of the Get Info sheet: file-kind classification,
//  EXIF / media-metadata extraction and the value formatters. Kept out of
//  `FileInfoView` so it can be unit-tested directly with synthetic image
//  properties and tiny generated media files.
//

import Foundation
import ImageIO
import UniformTypeIdentifiers
import CoreLocation
import AVFoundation
import MediaStream

enum FileInfoLogic {

    // MARK: Classification

    static let imageExtensions = ["jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "tiff", "tif", "bmp", "raw", "cr2", "nef", "arw", "dng"]
    static let videoExtensions = ["mp4", "mov", "m4v", "avi", "mkv", "webm", "wmv", "flv", "3gp"]
    static let audioExtensions = ["mp3", "m4a", "aac", "wav", "flac", "ogg", "wma", "aiff"]

    private static func ext(of name: String) -> String {
        name.lowercased().split(separator: ".").last.map(String.init) ?? ""
    }

    static func isImage(name: String, mimeType: String) -> Bool {
        imageExtensions.contains(ext(of: name)) || mimeType.hasPrefix("image/")
    }

    static func isVideo(name: String, mimeType: String) -> Bool {
        videoExtensions.contains(ext(of: name)) || mimeType.hasPrefix("video/")
    }

    static func isAudio(name: String, mimeType: String) -> Bool {
        audioExtensions.contains(ext(of: name)) || mimeType.hasPrefix("audio/")
    }

    static func kindDescription(name: String, mimeType: String, isDir: Bool) -> String {
        if isDir {
            return "Folder"
        }
        // Try to get human-readable type from UTType
        if let ext = name.split(separator: ".").last,
           let uti = UTType(filenameExtension: String(ext)) {
            return uti.localizedDescription ?? mimeType
        }
        if !mimeType.isEmpty {
            return mimeType
        }
        return "File"
    }

    // MARK: Formatters

    static func formatSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    static func formatDuration(_ seconds: Double) -> String {
        let hours = Int(seconds) / 3600
        let minutes = (Int(seconds) % 3600) / 60
        let secs = Int(seconds) % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        } else {
            return String(format: "%d:%02d", minutes, secs)
        }
    }

    static func formatBitrate(_ bps: Float) -> String {
        if bps >= 1_000_000 {
            return String(format: "%.1f Mbps", bps / 1_000_000)
        } else if bps >= 1_000 {
            return String(format: "%.0f kbps", bps / 1_000)
        } else {
            return String(format: "%.0f bps", bps)
        }
    }

    static func fourCCToString(_ code: FourCharCode) -> String {
        let chars: [Character] = [
            Character(UnicodeScalar((code >> 24) & 0xFF)!),
            Character(UnicodeScalar((code >> 16) & 0xFF)!),
            Character(UnicodeScalar((code >> 8) & 0xFF)!),
            Character(UnicodeScalar(code & 0xFF)!)
        ]
        let rawString = String(chars).trimmingCharacters(in: .whitespaces)

        // Map common codecs to readable names
        switch rawString {
        case "avc1": return "H.264"
        case "hvc1", "hev1": return "H.265 (HEVC)"
        case "mp4a": return "AAC"
        case "ac-3": return "AC-3 (Dolby)"
        case "ec-3": return "E-AC-3 (Dolby)"
        case "alac": return "Apple Lossless"
        case "lpcm": return "Linear PCM"
        case ".mp3": return "MP3"
        case "alaw": return "A-Law"
        case "ulaw": return "µ-Law"
        case "vp09": return "VP9"
        case "av01": return "AV1"
        default: return rawString
        }
    }

    /// Long date + medium time, the style the sheet shows every date in.
    static func makeDateFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateStyle = .long
        formatter.timeStyle = .medium
        return formatter
    }

    static func formatExifDate(_ exifDate: String, using dateFormatter: DateFormatter) -> String {
        // EXIF dates are in format "YYYY:MM:DD HH:MM:SS"
        let exifFormatter = DateFormatter()
        exifFormatter.locale = Locale(identifier: "en_US_POSIX")
        exifFormatter.dateFormat = "yyyy:MM:dd HH:mm:ss"

        if let date = exifFormatter.date(from: exifDate) {
            return dateFormatter.string(from: date)
        }
        return exifDate
    }

    static func formatDate(_ isoString: String, using dateFormatter: DateFormatter) -> String {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        if let date = isoFormatter.date(from: isoString) {
            return dateFormatter.string(from: date)
        }

        // Try without fractional seconds
        isoFormatter.formatOptions = [.withInternetDateTime]
        if let date = isoFormatter.date(from: isoString) {
            return dateFormatter.string(from: date)
        }

        return isoString
    }

    // MARK: Locations

    /// Parse ISO 6709 location string (e.g., "+34.0522-118.2437+100.000/" or "+34.0522-118.2437/")
    static func parseISO6709Location(_ string: String) -> CLLocationCoordinate2D? {
        // ISO 6709 format: ±DD.DDDD±DDD.DDDD±AAA.AAA/ (latitude, longitude, optional altitude)
        var workingString = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if workingString.hasSuffix("/") {
            workingString = String(workingString.dropLast())
        }

        // Find latitude (starts at beginning, ends at second +/-)
        guard let firstChar = workingString.first, (firstChar == "+" || firstChar == "-") else {
            return nil
        }

        // Find the second +/- which starts longitude
        var longitudeStartIndex: String.Index?
        for (index, char) in workingString.dropFirst().enumerated() {
            if char == "+" || char == "-" {
                longitudeStartIndex = workingString.index(workingString.startIndex, offsetBy: index + 1)
                break
            }
        }

        guard let lonStart = longitudeStartIndex else {
            return nil
        }

        let latString = String(workingString[..<lonStart])
        var lonString = String(workingString[lonStart...])

        // Remove altitude if present (third +/- and everything after)
        for (index, char) in lonString.dropFirst().enumerated() {
            if char == "+" || char == "-" {
                lonString = String(lonString[..<lonString.index(lonString.startIndex, offsetBy: index + 1)])
                break
            }
        }

        guard let latitude = Double(latString), let longitude = Double(lonString) else {
            return nil
        }

        // Validate ranges
        guard latitude >= -90 && latitude <= 90 && longitude >= -180 && longitude <= 180 else {
            return nil
        }

        return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    /// URL of a remote file on the app's own rclone HTTP server:
    /// `<base>/[remote:]/path`.
    static func rcloneHTTPURL(base baseURL: URL, remote: String, path: String) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }

        // Clean up the path - remove leading slash if present
        var cleanPath = path
        if cleanPath.hasPrefix("/") {
            cleanPath = String(cleanPath.dropFirst())
        }

        // Decode first in case the path is already percent-encoded, then re-encode
        let decodedPath = cleanPath.removingPercentEncoding ?? cleanPath
        let encodedPath = decodedPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? decodedPath
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote

        // %5B = [, %5D = ]
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        return components.url
    }

    /// `Authorization` header for the app's own rclone server, or nil when no
    /// password is set.
    static func basicAuthHeader(user: String, password: String) -> String? {
        guard !password.isEmpty,
              let loginData = "\(user):\(password)".data(using: .utf8) else { return nil }
        return "Basic \(loginData.base64EncodedString())"
    }

    // MARK: EXIF

    struct ExifResult {
        var items: [ExifData]
        var coordinate: CLLocationCoordinate2D?
    }

    /// Turn an ImageIO properties dictionary into the rows of the "Image Details" section.
    static func exifItems(from properties: [String: Any], using dateFormatter: DateFormatter) -> ExifResult {
        var items: [ExifData] = []
        var extractedCoordinate: CLLocationCoordinate2D?

        // Basic image properties
        if let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
           let height = properties[kCGImagePropertyPixelHeight as String] as? Int {
            items.append(ExifData(key: "Dimensions", value: "\(width) × \(height) pixels"))
        }

        if let colorModel = properties[kCGImagePropertyColorModel as String] as? String {
            items.append(ExifData(key: "Color Model", value: colorModel))
        }

        if let depth = properties[kCGImagePropertyDepth as String] as? Int {
            items.append(ExifData(key: "Bit Depth", value: "\(depth) bits"))
        }

        if let dpiWidth = properties[kCGImagePropertyDPIWidth as String] as? Double {
            items.append(ExifData(key: "DPI", value: String(format: "%.0f", dpiWidth)))
        }

        // EXIF data
        if let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            if let dateOriginal = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String {
                items.append(ExifData(key: "Date Taken", value: formatExifDate(dateOriginal, using: dateFormatter)))
            }

            if let exposureTime = exif[kCGImagePropertyExifExposureTime as String] as? Double {
                let formatted = exposureTime >= 1 ? String(format: "%.1f sec", exposureTime) : "1/\(Int(1/exposureTime)) sec"
                items.append(ExifData(key: "Exposure", value: formatted))
            }

            if let fNumber = exif[kCGImagePropertyExifFNumber as String] as? Double {
                items.append(ExifData(key: "Aperture", value: String(format: "ƒ/%.1f", fNumber)))
            }

            if let iso = exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Int], let firstISO = iso.first {
                items.append(ExifData(key: "ISO", value: "\(firstISO)"))
            }

            if let focalLength = exif[kCGImagePropertyExifFocalLength as String] as? Double {
                items.append(ExifData(key: "Focal Length", value: String(format: "%.1f mm", focalLength)))
            }

            // 35mm equivalent focal length
            if let focalLength35mm = exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? Int {
                items.append(ExifData(key: "35mm Equivalent", value: "\(focalLength35mm) mm"))
            }

            if let flash = exif[kCGImagePropertyExifFlash as String] as? Int {
                items.append(ExifData(key: "Flash", value: flash > 0 ? "Fired" : "Did not fire"))
            }

            if let whiteBalance = exif[kCGImagePropertyExifWhiteBalance as String] as? Int {
                items.append(ExifData(key: "White Balance", value: whiteBalance == 0 ? "Auto" : "Manual"))
            }

            // Lens info
            if let lensModel = exif[kCGImagePropertyExifLensModel as String] as? String {
                items.append(ExifData(key: "Lens", value: lensModel))
            }
        }

        // TIFF data (camera info)
        if let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            if let make = tiff[kCGImagePropertyTIFFMake as String] as? String {
                items.append(ExifData(key: "Camera Make", value: make))
            }

            if let model = tiff[kCGImagePropertyTIFFModel as String] as? String {
                items.append(ExifData(key: "Camera Model", value: model))
            }

            if let software = tiff[kCGImagePropertyTIFFSoftware as String] as? String {
                items.append(ExifData(key: "Software", value: software))
            }
        }

        // DNG-specific data
        if let dng = properties[kCGImagePropertyDNGDictionary as String] as? [String: Any] {
            if let version = dng[kCGImagePropertyDNGVersion as String] as? [Int] {
                let versionStr = version.map { String($0) }.joined(separator: ".")
                items.append(ExifData(key: "DNG Version", value: versionStr))
            }
        }

        // GPS data
        if let gps = properties[kCGImagePropertyGPSDictionary as String] as? [String: Any] {
            if let lat = gps[kCGImagePropertyGPSLatitude as String] as? Double,
               let latRef = gps[kCGImagePropertyGPSLatitudeRef as String] as? String,
               let lon = gps[kCGImagePropertyGPSLongitude as String] as? Double,
               let lonRef = gps[kCGImagePropertyGPSLongitudeRef as String] as? String {
                let latValue = latRef == "S" ? -lat : lat
                let lonValue = lonRef == "W" ? -lon : lon
                items.append(ExifData(key: "Coordinates", value: String(format: "%.6f, %.6f", latValue, lonValue)))
                extractedCoordinate = CLLocationCoordinate2D(latitude: latValue, longitude: lonValue)
            }

            if let altitude = gps[kCGImagePropertyGPSAltitude as String] as? Double {
                let altRef = gps[kCGImagePropertyGPSAltitudeRef as String] as? Int ?? 0
                let altValue = altRef == 1 ? -altitude : altitude
                items.append(ExifData(key: "Altitude", value: String(format: "%.1f m", altValue)))
            }
        }

        return ExifResult(items: items, coordinate: extractedCoordinate)
    }

    // MARK: Media metadata

    struct MediaDetails {
        var items: [ExifData] = []
        var location: CLLocationCoordinate2D?
        var audioTitle: String?
        var audioArtist: String?
        var audioAlbum: String?
        var artworkData: Data?
    }

    /// Read duration, track details and common metadata from `asset`. Never
    /// throws: when loading fails part-way the rows gathered so far are returned.
    static func mediaDetails(of asset: AVURLAsset, isAudio: Bool, using dateFormatter: DateFormatter) async -> MediaDetails {
        var result = MediaDetails()
        var items: [ExifData] = []

        do {
            // Load duration
            let duration = try await asset.load(.duration)
            let seconds = CMTimeGetSeconds(duration)
            if seconds.isFinite && seconds > 0 {
                items.append(ExifData(key: "Duration", value: formatDuration(seconds)))
            }

            // Load tracks for video/audio details
            let tracks = try await asset.load(.tracks)

            var hasVideoTrack = false
            var hasAudioTrack = false
            var audioTrackCount = 0

            for track in tracks {
                let mediaType = track.mediaType

                if mediaType == .video {
                    hasVideoTrack = true
                    let size = try await track.load(.naturalSize)
                    let transform = try await track.load(.preferredTransform)
                    let isPortrait = abs(transform.b) == 1 && abs(transform.c) == 1
                    let width = isPortrait ? Int(size.height) : Int(size.width)
                    let height = isPortrait ? Int(size.width) : Int(size.height)
                    items.append(ExifData(key: "Resolution", value: "\(width) × \(height)"))

                    let frameRate = try await track.load(.nominalFrameRate)
                    if frameRate > 0 {
                        items.append(ExifData(key: "Frame Rate", value: String(format: "%.2f fps", frameRate)))
                    }

                    let formatDescriptions = try await track.load(.formatDescriptions)
                    if let formatDesc = formatDescriptions.first {
                        let codecType = CMFormatDescriptionGetMediaSubType(formatDesc)
                        items.append(ExifData(key: "Video Codec", value: fourCCToString(codecType)))
                    }

                    let bitRate = try await track.load(.estimatedDataRate)
                    if bitRate > 0 {
                        items.append(ExifData(key: "Video Bitrate", value: formatBitrate(bitRate)))
                    }
                }

                if mediaType == .audio {
                    hasAudioTrack = true
                    audioTrackCount += 1

                    let formatDescriptions = try await track.load(.formatDescriptions)
                    if let formatDesc = formatDescriptions.first {
                        if let basicDesc = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) {
                            let sampleRate = basicDesc.pointee.mSampleRate
                            items.append(ExifData(key: "Sample Rate", value: String(format: "%.0f Hz", sampleRate)))

                            let channels = basicDesc.pointee.mChannelsPerFrame
                            let channelStr = channels == 1 ? "Mono" : channels == 2 ? "Stereo" : "\(channels) channels"
                            items.append(ExifData(key: "Channels", value: channelStr))
                        }

                        let codecType = CMFormatDescriptionGetMediaSubType(formatDesc)
                        items.append(ExifData(key: "Audio Codec", value: fourCCToString(codecType)))
                    }

                    let bitRate = try await track.load(.estimatedDataRate)
                    if bitRate > 0 {
                        items.append(ExifData(key: "Audio Bitrate", value: formatBitrate(bitRate)))
                    }
                }
            }

            // For video files, show audio track info
            if hasVideoTrack {
                if hasAudioTrack {
                    let trackText = audioTrackCount == 1 ? "Yes (1 track)" : "Yes (\(audioTrackCount) tracks)"
                    items.append(ExifData(key: "Audio", value: trackText))
                } else {
                    items.append(ExifData(key: "Audio", value: "No audio track"))
                }
            }

            // Extract all available metadata
            let metadata = try await asset.load(.metadata)
            var extractedLocation: CLLocationCoordinate2D?
            try await absorbCommonMetadata(metadata, isAudio: isAudio, using: dateFormatter,
                                           items: &items, result: &result, location: &extractedLocation)

            // Also check QuickTime metadata for additional info
            let qtMetadata = try await asset.load(.metadata)
            try await absorbQuickTimeMetadata(qtMetadata, items: &items, location: &extractedLocation)

            result.location = extractedLocation
        } catch {
            // Failed to load media metadata: keep what was gathered.
        }

        result.items = items
        return result
    }


    /// Common-key metadata (creation date, make, model, software, location,
    /// title, artist, album, artwork, description) into rows / audio fields.
    static func absorbCommonMetadata(
        _ metadata: [AVMetadataItem],
        isAudio: Bool,
        using dateFormatter: DateFormatter,
        items: inout [ExifData],
        result: inout MediaDetails,
        location extractedLocation: inout CLLocationCoordinate2D?
    ) async throws {
        for item in metadata {
            if item.commonKey == .commonKeyCreationDate {
                if let dateValue = try await item.load(.dateValue) {
                    items.append(ExifData(key: "Created", value: dateFormatter.string(from: dateValue)))
                }
            }

            if item.commonKey == .commonKeyMake {
                if let stringValue = try await item.load(.stringValue) {
                    items.append(ExifData(key: "Camera Make", value: stringValue))
                }
            }

            if item.commonKey == .commonKeyModel {
                if let stringValue = try await item.load(.stringValue) {
                    items.append(ExifData(key: "Camera Model", value: stringValue))
                }
            }

            if item.commonKey == .commonKeySoftware {
                if let stringValue = try await item.load(.stringValue) {
                    items.append(ExifData(key: "Software", value: stringValue))
                }
            }

            // Location - check for GPS metadata
            if item.commonKey == .commonKeyLocation {
                if let stringValue = try await item.load(.stringValue) {
                    if let coordinate = parseISO6709Location(stringValue) {
                        extractedLocation = coordinate
                        items.append(ExifData(key: "Coordinates", value: String(format: "%.6f, %.6f", coordinate.latitude, coordinate.longitude)))
                    }
                }
            }

            if item.commonKey == .commonKeyTitle {
                if let stringValue = try await item.load(.stringValue), !stringValue.isEmpty {
                    items.append(ExifData(key: "Title", value: stringValue))
                    if isAudio { result.audioTitle = stringValue }
                }
            }

            if item.commonKey == .commonKeyArtist {
                if let stringValue = try await item.load(.stringValue), !stringValue.isEmpty, isAudio {
                    result.audioArtist = stringValue
                }
            }

            if item.commonKey == .commonKeyAlbumName {
                if let stringValue = try await item.load(.stringValue), !stringValue.isEmpty, isAudio {
                    result.audioAlbum = stringValue
                }
            }

            if item.commonKey == .commonKeyArtwork, isAudio {
                if let dataValue = try await item.load(.dataValue) {
                    result.artworkData = dataValue
                }
            }

            if item.commonKey == .commonKeyDescription {
                if let stringValue = try await item.load(.stringValue), !stringValue.isEmpty {
                    items.append(ExifData(key: "Description", value: stringValue))
                }
            }
        }

    }

    /// QuickTime-specific metadata: ISO 6709 location, creation date and camera id.
    static func absorbQuickTimeMetadata(
        _ qtMetadata: [AVMetadataItem],
        items: inout [ExifData],
        location extractedLocation: inout CLLocationCoordinate2D?
    ) async throws {
        for item in qtMetadata {
            guard let identifier = item.identifier else { continue }

            if identifier == .quickTimeMetadataLocationISO6709 {
                if let stringValue = try await item.load(.stringValue), extractedLocation == nil {
                    if let coordinate = parseISO6709Location(stringValue) {
                        extractedLocation = coordinate
                        items.append(ExifData(key: "Coordinates", value: String(format: "%.6f, %.6f", coordinate.latitude, coordinate.longitude)))
                    }
                }
            }

            if identifier == .quickTimeMetadataCreationDate && !items.contains(where: { $0.key == "Created" }) {
                if let stringValue = try await item.load(.stringValue) {
                    items.append(ExifData(key: "Created", value: stringValue))
                }
            }

            if identifier == .quickTimeMetadataCameraIdentifier {
                if let stringValue = try await item.load(.stringValue) {
                    items.append(ExifData(key: "Camera ID", value: stringValue))
                }
            }
        }

    }

    // MARK: Folder size

    /// Total size of every non-hidden file under `url`.
    static func folderSize(at url: URL) -> Int64 {
        var totalSize: Int64 = 0

        if let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) {
            while let fileURL = enumerator.nextObject() as? URL {
                if let resourceValues = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
                   let fileSize = resourceValues.fileSize {
                    totalSize += Int64(fileSize)
                }
            }
        }

        return totalSize
    }
}
