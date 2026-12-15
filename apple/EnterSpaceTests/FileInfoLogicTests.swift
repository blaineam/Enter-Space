//
//  FileInfoLogicTests.swift
//  EnterSpaceTests
//
//  The Get Info sheet's pure half: kind classification, value formatters,
//  ISO 6709 parsing, EXIF extraction from a synthetic ImageIO dictionary, the
//  rclone HTTP URL builder, folder sizing and media-metadata extraction over
//  generated files. No network: reverse geocoding lives in the view, not here.
//

import AVFoundation
import CoreLocation
import ImageIO
import XCTest
@testable import EnterSpace

@MainActor
final class FileInfoLogicTests: XCTestCase {

    private var dir: URL!
    private let fmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-info-logic-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Classification

    func testKindClassificationByExtensionAndMime() {
        XCTAssertTrue(FileInfoLogic.isImage(name: "a.JPG", mimeType: ""))
        XCTAssertTrue(FileInfoLogic.isImage(name: "noext", mimeType: "image/heic"))
        XCTAssertFalse(FileInfoLogic.isImage(name: "a.txt", mimeType: "text/plain"))
        XCTAssertTrue(FileInfoLogic.isVideo(name: "a.mov", mimeType: ""))
        XCTAssertTrue(FileInfoLogic.isVideo(name: "x", mimeType: "video/mp4"))
        XCTAssertFalse(FileInfoLogic.isVideo(name: "a.png", mimeType: "image/png"))
        XCTAssertTrue(FileInfoLogic.isAudio(name: "a.flac", mimeType: ""))
        XCTAssertTrue(FileInfoLogic.isAudio(name: "x", mimeType: "audio/mpeg"))
        XCTAssertFalse(FileInfoLogic.isAudio(name: "a.mov", mimeType: ""))
    }

    func testKindDescription() {
        XCTAssertEqual(FileInfoLogic.kindDescription(name: "Photos", mimeType: "", isDir: true), "Folder")
        XCTAssertFalse(FileInfoLogic.kindDescription(name: "a.png", mimeType: "image/png", isDir: false).isEmpty)
        XCTAssertEqual(FileInfoLogic.kindDescription(name: "", mimeType: "application/x-foo", isDir: false), "application/x-foo")
        XCTAssertEqual(FileInfoLogic.kindDescription(name: "", mimeType: "", isDir: false), "File")
    }

    // MARK: Formatters

    func testDurationFormatting() {
        XCTAssertEqual(FileInfoLogic.formatDuration(0), "0:00")
        XCTAssertEqual(FileInfoLogic.formatDuration(65), "1:05")
        XCTAssertEqual(FileInfoLogic.formatDuration(3_661), "1:01:01")
    }

    func testBitrateFormatting() {
        XCTAssertEqual(FileInfoLogic.formatBitrate(500), "500 bps")
        XCTAssertEqual(FileInfoLogic.formatBitrate(128_000), "128 kbps")
        XCTAssertEqual(FileInfoLogic.formatBitrate(2_500_000), "2.5 Mbps")
    }

    func testFourCCNames() {
        func code(_ s: String) -> FourCharCode { s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) } }
        let table: [(String, String)] = [
            ("avc1", "H.264"), ("hvc1", "H.265 (HEVC)"), ("hev1", "H.265 (HEVC)"), ("mp4a", "AAC"),
            ("ac-3", "AC-3 (Dolby)"), ("ec-3", "E-AC-3 (Dolby)"), ("alac", "Apple Lossless"), ("lpcm", "Linear PCM"),
            (".mp3", "MP3"), ("alaw", "A-Law"), ("ulaw", "µ-Law"), ("vp09", "VP9"), ("av01", "AV1"), ("zzzz", "zzzz")
        ]
        for (raw, name) in table { XCTAssertEqual(FileInfoLogic.fourCCToString(code(raw)), name, raw) }
        // Trailing spaces are trimmed from unknown codes.
        XCTAssertEqual(FileInfoLogic.fourCCToString(code("ab  ")), "ab")
    }

    func testSizeFormattingAndDates() {
        XCTAssertTrue(FileInfoLogic.formatSize(2_000_000).contains("MB"))
        XCTAssertEqual(FileInfoLogic.formatExifDate("2026:03:14 09:26:53", using: fmt), "2026-03-14 09:26:53")
        XCTAssertEqual(FileInfoLogic.formatExifDate("not a date", using: fmt), "not a date")
        let instant = Date(timeIntervalSince1970: 1_773_480_413)   // 2026-03-14T09:26:53Z
        XCTAssertEqual(FileInfoLogic.formatDate("2026-03-14T09:26:53Z", using: fmt), fmt.string(from: instant))
        XCTAssertEqual(FileInfoLogic.formatDate("2026-03-14T09:26:53.250Z", using: fmt), fmt.string(from: instant))
        XCTAssertEqual(FileInfoLogic.formatDate("yesterday", using: fmt), "yesterday")
        XCTAssertFalse(FileInfoLogic.makeDateFormatter().string(from: Date()).isEmpty)
    }

    // MARK: Locations

    func testISO6709Parsing() throws {
        let a = try XCTUnwrap(FileInfoLogic.parseISO6709Location("+34.0522-118.2437/"))
        XCTAssertEqual(a.latitude, 34.0522, accuracy: 1e-9)
        XCTAssertEqual(a.longitude, -118.2437, accuracy: 1e-9)
        let b = try XCTUnwrap(FileInfoLogic.parseISO6709Location(" -33.8688+151.2093+012.500/ "))
        XCTAssertEqual(b.latitude, -33.8688, accuracy: 1e-9)
        XCTAssertEqual(b.longitude, 151.2093, accuracy: 1e-9)
        XCTAssertNotNil(FileInfoLogic.parseISO6709Location("+10.0+20.0"))
        for bad in ["", "34.0-118.0", "+34.0", "+95.0+10.0/", "+10.0+190.0/", "+a.b+c.d/", "garbage"] {
            XCTAssertNil(FileInfoLogic.parseISO6709Location(bad), bad)
        }
    }

    func testRcloneHTTPURLEncodesRemoteAndPath() throws {
        let base = try XCTUnwrap(URL(string: "http://127.0.0.1:5572"))
        let url = try XCTUnwrap(FileInfoLogic.rcloneHTTPURL(base: base, remote: "my remote", path: "/Photos/a b.jpg"))
        XCTAssertEqual(url.absoluteString, "http://127.0.0.1:5572/%5Bmy%20remote:%5D/Photos/a%20b.jpg")
        // An already percent-encoded path is not double-encoded.
        let again = try XCTUnwrap(FileInfoLogic.rcloneHTTPURL(base: base, remote: "r", path: "Photos/a%20b.jpg"))
        XCTAssertEqual(again.absoluteString, "http://127.0.0.1:5572/%5Br:%5D/Photos/a%20b.jpg")
    }

    func testBasicAuthHeader() {
        XCTAssertNil(FileInfoLogic.basicAuthHeader(user: "u", password: ""))
        XCTAssertEqual(FileInfoLogic.basicAuthHeader(user: "u", password: "p"), "Basic dTpw")
    }

    // MARK: EXIF

    func testExifItemsFromACameraDictionary() throws {
        var props: [String: Any] = [
            kCGImagePropertyPixelWidth as String: 4032,
            kCGImagePropertyPixelHeight as String: 3024,
            kCGImagePropertyColorModel as String: "RGB",
            kCGImagePropertyDepth as String: 8,
            kCGImagePropertyDPIWidth as String: 72.0,
            kCGImagePropertyDNGDictionary as String: [kCGImagePropertyDNGVersion as String: [1, 4, 0, 0]],
            kCGImagePropertyGPSDictionary as String: [
                kCGImagePropertyGPSLatitude as String: 34.5, kCGImagePropertyGPSLatitudeRef as String: "S",
                kCGImagePropertyGPSLongitude as String: 118.25, kCGImagePropertyGPSLongitudeRef as String: "W",
                kCGImagePropertyGPSAltitude as String: 100.0, kCGImagePropertyGPSAltitudeRef as String: 1
            ]
        ]
        for (k, v) in FileInfoFixtures.cameraProperties { props[k as String] = v }
        let result = FileInfoLogic.exifItems(from: props, using: fmt)
        let byKey = Dictionary(uniqueKeysWithValues: result.items.map { ($0.key, $0.value) })
        XCTAssertEqual(byKey["Dimensions"], "4032 × 3024 pixels")
        XCTAssertEqual(byKey["Color Model"], "RGB")
        XCTAssertEqual(byKey["Bit Depth"], "8 bits")
        XCTAssertEqual(byKey["DPI"], "72")
        XCTAssertEqual(byKey["Date Taken"], "2026-03-14 09:26:53")
        XCTAssertEqual(byKey["Exposure"], "1/250 sec")
        XCTAssertEqual(byKey["Aperture"], "ƒ/2.8")
        XCTAssertEqual(byKey["ISO"], "200")
        XCTAssertEqual(byKey["Focal Length"], "35.0 mm")
        XCTAssertEqual(byKey["35mm Equivalent"], "52 mm")
        XCTAssertEqual(byKey["Flash"], "Fired")
        XCTAssertEqual(byKey["White Balance"], "Auto")
        XCTAssertEqual(byKey["Lens"], "Test Lens 35mm")
        XCTAssertEqual(byKey["Camera Make"], "Acme")
        XCTAssertEqual(byKey["Camera Model"], "Cam 1")
        XCTAssertEqual(byKey["Software"], "Fixture 1.0")
        XCTAssertEqual(byKey["DNG Version"], "1.4.0.0")
        XCTAssertEqual(byKey["Coordinates"], "-34.500000, -118.250000")
        XCTAssertEqual(byKey["Altitude"], "-100.0 m")
        let coord = try XCTUnwrap(result.coordinate)
        XCTAssertEqual(coord.latitude, -34.5, accuracy: 1e-9)
        XCTAssertEqual(coord.longitude, -118.25, accuracy: 1e-9)
    }

    func testExifVariantsAndEmptyInput() {
        XCTAssertTrue(FileInfoLogic.exifItems(from: [:], using: fmt).items.isEmpty)
        let slowExif: [String: Any] = [
            kCGImagePropertyExifExposureTime as String: 2.5,
            kCGImagePropertyExifFlash as String: 0,
            kCGImagePropertyExifWhiteBalance as String: 1
        ]
        let slow: [String: Any] = [kCGImagePropertyExifDictionary as String: slowExif]
        let byKey = Dictionary(uniqueKeysWithValues: FileInfoLogic.exifItems(from: slow, using: fmt).items.map { ($0.key, $0.value) })
        XCTAssertEqual(byKey["Exposure"], "2.5 sec")
        XCTAssertEqual(byKey["Flash"], "Did not fire")
        XCTAssertEqual(byKey["White Balance"], "Manual")
        // GPS north/east with positive altitude keeps its sign; missing reference means no coordinate.
        let northGPS: [String: Any] = [
            kCGImagePropertyGPSLatitude as String: 10.0, kCGImagePropertyGPSLatitudeRef as String: "N",
            kCGImagePropertyGPSLongitude as String: 20.0, kCGImagePropertyGPSLongitudeRef as String: "E",
            kCGImagePropertyGPSAltitude as String: 5.0
        ]
        let north: [String: Any] = [kCGImagePropertyGPSDictionary as String: northGPS]
        let r = FileInfoLogic.exifItems(from: north, using: fmt)
        XCTAssertEqual(r.coordinate?.latitude, 10.0)
        XCTAssertTrue(r.items.contains { $0.key == "Altitude" && $0.value == "5.0 m" })
        let partialGPS: [String: Any] = [kCGImagePropertyGPSLatitude as String: 10.0]
        let partial: [String: Any] = [kCGImagePropertyGPSDictionary as String: partialGPS]
        XCTAssertNil(FileInfoLogic.exifItems(from: partial, using: fmt).coordinate)
    }

    func testExifRoundTripsThroughARealJPEG() throws {
        let url = dir.appendingPathComponent("cam.jpg")
        try FileInfoFixtures.jpeg(width: 24, height: 12, properties: FileInfoFixtures.cameraProperties).write(to: url)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        let byKey = Dictionary(uniqueKeysWithValues: FileInfoLogic.exifItems(from: props, using: fmt).items.map { ($0.key, $0.value) })
        XCTAssertEqual(byKey["Dimensions"], "24 × 12 pixels")
        XCTAssertEqual(byKey["Camera Make"], "Acme")
        XCTAssertEqual(byKey["Date Taken"], "2026-03-14 09:26:53")
    }

    // MARK: Folder size

    func testFolderSizeCountsNestedFilesAndSkipsHidden() throws {
        try Data(count: 1_000).write(to: dir.appendingPathComponent("a.bin"))
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub/deeper"), withIntermediateDirectories: true)
        try Data(count: 2_000).write(to: dir.appendingPathComponent("sub/b.bin"))
        try Data(count: 4_000).write(to: dir.appendingPathComponent("sub/deeper/c.bin"))
        try Data(count: 9_999).write(to: dir.appendingPathComponent(".hidden"))
        XCTAssertEqual(FileInfoLogic.folderSize(at: dir), 7_000)
        XCTAssertEqual(FileInfoLogic.folderSize(at: dir.appendingPathComponent("missing")), 0)
    }

    // MARK: Media metadata

    func testWavDurationSampleRateAndChannels() async throws {
        let url = dir.appendingPathComponent("tone.wav")
        try FileInfoFixtures.wav(seconds: 0.5, sampleRate: 8000).write(to: url)
        let details = await FileInfoLogic.mediaDetails(of: AVURLAsset(url: url), isAudio: true, using: fmt)
        let byKey = Dictionary(uniqueKeysWithValues: details.items.map { ($0.key, $0.value) })
        XCTAssertEqual(byKey["Duration"], "0:00")
        XCTAssertEqual(byKey["Sample Rate"], "8000 Hz")
        XCTAssertEqual(byKey["Channels"], "Mono")
        XCTAssertEqual(byKey["Audio Codec"], "Linear PCM")
        XCTAssertNil(byKey["Resolution"])
        XCTAssertNil(details.location)
    }

    func testMP3TagsFillTheAudioDetails() async throws {
        let url = dir.appendingPathComponent("song.mp3")
        try FileInfoFixtures.mp3(title: "Fixture Song", artist: "The Fixtures", album: "Greatest Tests").write(to: url)
        let audio = await FileInfoLogic.mediaDetails(of: AVURLAsset(url: url), isAudio: true, using: fmt)
        XCTAssertEqual(audio.audioTitle, "Fixture Song")
        XCTAssertEqual(audio.audioArtist, "The Fixtures")
        XCTAssertEqual(audio.audioAlbum, "Greatest Tests")
        XCTAssertTrue(audio.items.contains { $0.key == "Title" && $0.value == "Fixture Song" })
        // The same file read as non-audio keeps the generic Title row but not the audio-only fields.
        let generic = await FileInfoLogic.mediaDetails(of: AVURLAsset(url: url), isAudio: false, using: fmt)
        XCTAssertNil(generic.audioTitle)
        XCTAssertNil(generic.audioArtist)
        XCTAssertNil(generic.audioAlbum)
    }

    func testMovieReportsResolutionCodecAndMissingAudio() async throws {
        let url = dir.appendingPathComponent("clip.mov")
        try MediaFixtures.writeBlocksClip(to: url)
        let details = await FileInfoLogic.mediaDetails(of: AVURLAsset(url: url), isAudio: false, using: fmt)
        let byKey = Dictionary(details.items.map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(byKey["Resolution"], "64 × 64")
        XCTAssertEqual(byKey["Video Codec"], "H.264")
        XCTAssertEqual(byKey["Audio"], "No audio track")
        XCTAssertNotNil(byKey["Duration"])
        XCTAssertNotNil(byKey["Frame Rate"])
        XCTAssertNil(details.location)
    }

    func testCommonMetadataBecomesRowsAndAudioFields() async throws {
        let created = Date(timeIntervalSince1970: 1_780_000_000)
        let metadata: [AVMetadataItem] = [
            FileInfoFixtures.commonItem(.commonKeyCreationDate, created as NSDate, type: "com.apple.metadata.datatype.date"),
            FileInfoFixtures.commonItem(.commonKeyMake, "Acme"),
            FileInfoFixtures.commonItem(.commonKeyModel, "Cam 1"),
            FileInfoFixtures.commonItem(.commonKeySoftware, "Fixture 1.0"),
            FileInfoFixtures.commonItem(.commonKeyLocation, "+34.0522-118.2437/"),
            FileInfoFixtures.commonItem(.commonKeyTitle, "A Title"),
            FileInfoFixtures.commonItem(.commonKeyArtist, "An Artist"),
            FileInfoFixtures.commonItem(.commonKeyAlbumName, "An Album"),
            FileInfoFixtures.commonItem(.commonKeyArtwork, Data([1, 2, 3]) as NSData, type: "com.apple.metadata.datatype.raw-data"),
            FileInfoFixtures.commonItem(.commonKeyDescription, "A description"),
            FileInfoFixtures.commonItem(.commonKeyDescription, "")
        ]
        for isAudio in [true, false] {
            var items: [ExifData] = []
            var result = FileInfoLogic.MediaDetails()
            var location: CLLocationCoordinate2D?
            try await FileInfoLogic.absorbCommonMetadata(metadata, isAudio: isAudio, using: fmt, items: &items,
                                                         result: &result, location: &location)
            let byKey = Dictionary(items.map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
            XCTAssertEqual(byKey["Created"], fmt.string(from: created))
            XCTAssertEqual(byKey["Camera Make"], "Acme")
            XCTAssertEqual(byKey["Camera Model"], "Cam 1")
            XCTAssertEqual(byKey["Software"], "Fixture 1.0")
            XCTAssertEqual(byKey["Title"], "A Title")
            XCTAssertEqual(byKey["Description"], "A description")
            XCTAssertEqual(byKey["Coordinates"], "34.052200, -118.243700")
            XCTAssertEqual(try XCTUnwrap(location).longitude, -118.2437, accuracy: 1e-6)
            XCTAssertEqual(result.audioTitle, isAudio ? "A Title" : nil)
            XCTAssertEqual(result.audioArtist, isAudio ? "An Artist" : nil)
            XCTAssertEqual(result.audioAlbum, isAudio ? "An Album" : nil)
            XCTAssertEqual(result.artworkData, isAudio ? Data([1, 2, 3]) : nil)
        }
    }

    func testQuickTimeMetadataFillsLocationDateAndCameraId() async throws {
        var items: [ExifData] = []
        var location: CLLocationCoordinate2D?
        let metadata: [AVMetadataItem] = [
            FileInfoFixtures.identifiedItem(.quickTimeMetadataLocationISO6709, "+10.5+20.25+3.0/"),
            FileInfoFixtures.identifiedItem(.quickTimeMetadataCreationDate, "2026-03-14T09:26:53+0000"),
            FileInfoFixtures.identifiedItem(.quickTimeMetadataCameraIdentifier, "Back Camera"),
            FileInfoFixtures.commonItem(.commonKeyTitle, "no identifier here")
        ]
        try await FileInfoLogic.absorbQuickTimeMetadata(metadata, items: &items, location: &location)
        let byKey = Dictionary(items.map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(byKey["Coordinates"], "10.500000, 20.250000")
        XCTAssertEqual(byKey["Created"], "2026-03-14T09:26:53+0000")
        XCTAssertEqual(byKey["Camera ID"], "Back Camera")
        XCTAssertEqual(location?.latitude, 10.5)

        // A location already found is not overwritten, and an existing "Created" row wins.
        var kept: CLLocationCoordinate2D? = CLLocationCoordinate2D(latitude: 1, longitude: 2)
        var existing = [ExifData(key: "Created", value: "earlier")]
        try await FileInfoLogic.absorbQuickTimeMetadata(metadata, items: &existing, location: &kept)
        XCTAssertEqual(kept?.latitude, 1)
        XCTAssertEqual(existing.filter { $0.key == "Created" }.count, 1)
        XCTAssertFalse(existing.contains { $0.key == "Coordinates" })
    }

    func testUnreadableMediaYieldsNoRowsInsteadOfThrowing() async throws {
        let url = dir.appendingPathComponent("broken.mp4")
        try Data("not media".utf8).write(to: url)
        let details = await FileInfoLogic.mediaDetails(of: AVURLAsset(url: url), isAudio: false, using: fmt)
        XCTAssertNil(details.location)
        XCTAssertFalse(details.items.contains { $0.key == "Resolution" })
    }
}
