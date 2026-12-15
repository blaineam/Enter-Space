//
//  MediaIndexTests.swift
//  EnterSpaceTests
//
//  Media Index Core (Phase A):
//  - store schema round-trips (all columns incl. encrypted GPS/path,
//    perceptual hash bit-pattern, ratings join),
//  - encryption at rest (no plaintext paths in the DB file),
//  - timeline section bucketing (year/month/day, nil capture date → the
//    trailing "No Date" section),
//  - filter queries (kind, favorites, album, FTS search),
//  - Apple Photos sidecar parsing (ES backup JSON, XMP incl. DMs GPS
//    coordinates, iPhoto AlbumData.xml catalogs) from inline fixtures,
//  - dHash on synthetic images + Hamming distance,
//  - moov/mvhd prefix parsing,
//  - incremental scan cursor logic against a fake listing (adds /
//    changes / removals / unchanged; deep reads only where needed).
//
//  No network, no keychain: fixed-string KEK, in-memory fake listing,
//  per-test temp directories — the OfflinePinTests discipline.
//

import XCTest
import ImageIO
import CoreGraphics
import CryptoKit
@testable import EnterSpace

final class MediaIndexTests: XCTestCase {

    private var tempDir: URL!
    private let kek: EncryptedSQLiteKEKSource = .stableWithLegacyFallback(
        stable: "media-index-test-kek", legacy: { [] }
    )

    /// Fixed calendar so bucketing/titles don't depend on the machine.
    private var calendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        cal.locale = Locale(identifier: "en_US_POSIX")
        return cal
    }()

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaIndexTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    /// Poll `condition` until true or the deadline passes.
    ///
    /// For asserting on work the production code deliberately does off the
    /// caller's thread (e.g. `RemoteThumbnailMirror`'s detached
    /// generation sweep). Polling is not a workaround here — the alternative
    /// is either a race or forcing the production code to be synchronous for
    /// the tests' benefit, which is what the detachment exists to avoid.
    private func waitUntil(
        _ what: String,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for: \(what)", file: file, line: line)
    }

    private func makeStore(file: String = "index.sqlite") throws -> MediaIndexStore {
        try MediaIndexStore(
            at: tempDir.appendingPathComponent(file),
            kekSource: kek,
            calendar: calendar
        )
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        var comps = DateComponents()
        comps.year = year; comps.month = month; comps.day = day; comps.hour = hour
        return calendar.date(from: comps)!
    }

    @discardableResult
    private func ingest(
        _ store: MediaIndexStore,
        path: String,
        kind: MediaIndexItem.Kind = .photo,
        size: Int64 = 1000,
        capture: Date?,
        latitude: Double? = nil,
        longitude: Double? = nil,
        favorite: Bool = false,
        phash: UInt64? = nil,
        remote: String = "testremote",
        width: Int? = nil,
        height: Int? = nil,
        camera: String? = nil,
        sourceID: String = "test-source"
    ) async throws -> String {
        let id = MediaIndexStore.stableID(remote: remote, path: path)
        let record = MediaIndexIngestRecord(
            item: MediaIndexItem(
                id: id, remote: remote, path: path, kind: kind, size: size,
                captureDate: capture, latitude: latitude, longitude: longitude,
                width: width, height: height,
                favorite: favorite, perceptualHash: phash
            ),
            sourceID: sourceID,
            mtime: capture,
            camera: camera
        )
        try await store.upsert([record], generation: 1)
        return id
    }

    // MARK: - Schema round-trip + encryption at rest

    func testItemRoundTrip() async throws {
        let store = try makeStore()
        let capture = date(2024, 6, 15)
        // Bit 63 set: catches Int64 bit-pattern mishandling in the phash column.
        let phash: UInt64 = 0x8000_0000_DEAD_BEEF
        let id = try await ingest(
            store, path: "Photos/2024/IMG_0001.HEIC", kind: .live, size: 123_456,
            capture: capture, latitude: 37.7749, longitude: -122.4194,
            favorite: true, phash: phash
        )
        try await store.applyPatch(itemID: id, patch: MediaIndexMetadataPatch(
            width: 4032, height: 3024, duration: 2.5, camera: "iPhone 17 Pro Max"
        ))
        try await store.setRating(itemID: id, rating: 4)

        let item = try await store.item(id: id)
        let loaded = try XCTUnwrap(item)
        XCTAssertEqual(loaded.id, id)
        XCTAssertEqual(loaded.remote, "testremote")
        XCTAssertEqual(loaded.path, "Photos/2024/IMG_0001.HEIC")
        XCTAssertEqual(loaded.kind, .live)
        XCTAssertEqual(loaded.size, 123_456)
        XCTAssertEqual(loaded.captureDate!.timeIntervalSince1970,
                       capture.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(loaded.latitude!, 37.7749, accuracy: 0.000001)
        XCTAssertEqual(loaded.longitude!, -122.4194, accuracy: 0.000001)
        XCTAssertEqual(loaded.width, 4032)
        XCTAssertEqual(loaded.height, 3024)
        XCTAssertEqual(loaded.duration!, 2.5, accuracy: 0.001)
        XCTAssertTrue(loaded.favorite)
        XCTAssertEqual(loaded.rating, 4)
        XCTAssertEqual(loaded.perceptualHash, phash)

        // Rating removal round-trips too.
        try await store.setRating(itemID: id, rating: nil)
        let unrated = try await store.item(id: id)
        XCTAssertNil(unrated?.rating)
    }

    func testPathsAreEncryptedAtRest() async throws {
        let url = tempDir.appendingPathComponent("enc.sqlite")
        let store = try MediaIndexStore(at: url, kekSource: kek, calendar: calendar)
        let marker = "TopSecretVacationFolder"
        try await ingest(store, path: "\(marker)/IMG_9999.jpg", capture: date(2024, 1, 1))
        _ = try await store.addSource(remote: "testremote", path: "\(marker)/sub")
        await store.checkpoint()
        await store.close()

        let raw = try Data(contentsOf: url)
        XCTAssertNil(raw.range(of: Data(marker.utf8)),
                     "item/source paths must never appear in the DB file in clear")
        // The filename stem is deliberately clear inside FTS (documented
        // trade-off in MediaIndexStore's header) — the directory is not.
        XCTAssertNotNil(raw.range(of: Data("IMG 9999".utf8)))
    }

    // MARK: - Timeline sections

    func testSectionBucketing() async throws {
        let store = try makeStore()
        try await ingest(store, path: "a/one.jpg", capture: date(2024, 6, 15))
        try await ingest(store, path: "a/two.jpg", capture: date(2024, 6, 20))
        try await ingest(store, path: "a/three.jpg", capture: date(2024, 5, 1))
        try await ingest(store, path: "a/four.jpg", capture: date(2023, 1, 10))
        try await ingest(store, path: "a/undated.jpg", capture: nil)

        let years = try await store.sections(zoom: .year, filter: .all)
        XCTAssertEqual(years.map(\.id), ["year:2024", "year:2023", TimelineSection.noDateID])
        XCTAssertEqual(years.map(\.itemCount), [3, 1, 1])
        XCTAssertEqual(years[0].title, "2024")
        XCTAssertEqual(years[2].title, "No Date")
        XCTAssertNil(years[2].startDate)

        let months = try await store.sections(zoom: .month, filter: .all)
        XCTAssertEqual(months.map(\.id),
                       ["month:2024-06", "month:2024-05", "month:2023-01", TimelineSection.noDateID])
        XCTAssertEqual(months.map(\.itemCount), [2, 1, 1, 1])
        XCTAssertEqual(months[0].title, "June 2024")
        // Date range covers the bucket's observed items.
        XCTAssertEqual(months[0].startDate, date(2024, 6, 15))
        XCTAssertEqual(months[0].endDate, date(2024, 6, 20))

        let days = try await store.sections(zoom: .day, filter: .all)
        XCTAssertEqual(days.count, 5)
        XCTAssertEqual(days[0].id, "day:2024-06-20")
        XCTAssertEqual(days[0].title, "June 20, 2024")

        // Section membership round-trips through the id.
        let june = try await store.items(inSection: "month:2024-06", filter: .all)
        XCTAssertEqual(june.map(\.path), ["a/two.jpg", "a/one.jpg"]) // newest first

        let noDate = try await store.items(inSection: TimelineSection.noDateID, filter: .all)
        XCTAssertEqual(noDate.map(\.path), ["a/undated.jpg"])
    }

    // MARK: - Filters

    func testFilterQueries() async throws {
        let store = try makeStore()
        let beach = try await ingest(store, path: "lib/Beach_Sunset.jpg",
                                     capture: date(2024, 3, 1), favorite: true)
        try await ingest(store, path: "lib/Mountain.heic", capture: date(2024, 3, 2))
        try await ingest(store, path: "lib/Clip.mp4", kind: .video, capture: date(2024, 3, 3))
        try await ingest(store, path: "lib/Located.jpg", capture: date(2024, 3, 4),
                         latitude: 40.0, longitude: -105.0)

        // Kind filter
        let videosOnly = MediaFilter(kinds: [.video])
        let videoSections = try await store.sections(zoom: .year, filter: videosOnly)
        XCTAssertEqual(videoSections.map(\.itemCount), [1])
        let videos = try await store.items(inSection: "year:2024", filter: videosOnly)
        XCTAssertEqual(videos.map(\.path), ["lib/Clip.mp4"])

        // Favorites
        let favorites = try await store.items(inSection: "year:2024",
                                              filter: MediaFilter(favoritesOnly: true))
        XCTAssertEqual(favorites.map(\.id), [beach])

        // FTS search: stem normalization ("Beach_Sunset" → "beach sunset")
        // + per-token prefix match.
        let search = try await store.items(inSection: "year:2024",
                                           filter: MediaFilter(searchText: "beach sun"))
        XCTAssertEqual(search.map(\.id), [beach])
        let noHit = try await store.items(inSection: "year:2024",
                                          filter: MediaFilter(searchText: "volcano"))
        XCTAssertTrue(noHit.isEmpty)

        // GPS query honors the composed filter.
        let gps = try await store.allGPSItems(filter: .all)
        XCTAssertEqual(gps.map(\.path), ["lib/Located.jpg"])
        XCTAssertEqual(gps[0].latitude!, 40.0, accuracy: 0.000001)
        let gpsVideos = try await store.allGPSItems(filter: videosOnly)
        XCTAssertTrue(gpsVideos.isEmpty)
    }

    func testAlbumsAndMembership() async throws {
        let store = try makeStore()
        let a = try await ingest(store, path: "x/a.jpg", capture: date(2024, 2, 2))
        let b = try await ingest(store, path: "x/b.jpg", capture: date(2024, 2, 3))
        try await ingest(store, path: "x/c.jpg", capture: date(2024, 2, 4))

        let albumID = try await store.ensureAlbum(title: "Trip to Rome", origin: .sidecar)
        // ensureAlbum is idempotent (sidecar reingestion path).
        let sameAlbumID = try await store.ensureAlbum(title: "Trip to Rome", origin: .sidecar)
        XCTAssertEqual(sameAlbumID, albumID)
        try await store.addToAlbum(albumID: albumID, itemIDs: [a, b])

        let albums = try await store.albums()
        XCTAssertEqual(albums.count, 1)
        XCTAssertEqual(albums[0].title, "Trip to Rome")
        XCTAssertEqual(albums[0].origin, .sidecar)
        XCTAssertEqual(albums[0].itemCount, 2)

        let members = try await store.items(inAlbum: albumID)
        XCTAssertEqual(Set(members.map(\.id)), [a, b])

        // Album filter composes with sections.
        let filtered = try await store.items(inSection: "year:2024",
                                             filter: MediaFilter(albumID: albumID))
        XCTAssertEqual(Set(filtered.map(\.id)), [a, b])

        // Album titles are searchable text for their members.
        let byAlbum = try await store.items(inSection: "year:2024",
                                            filter: MediaFilter(searchText: "rome"))
        XCTAssertEqual(Set(byAlbum.map(\.id)), [a, b])
    }

    // MARK: - Excluded-path junk (repair pass + import/export filters)

    /// One `RemoteCacheItem` for the import/export filter tests.
    private func remoteCacheItem(
        path: String, remote: String = "testremote", mtime: Double? = nil
    ) -> RemoteCacheItem {
        RemoteCacheItem(
            id: MediaIndexStore.stableID(remote: remote, path: path),
            remote: remote, path: path, kind: "photo", size: 1000,
            mtime: mtime, captureTS: nil, width: nil, height: nil, duration: nil,
            latitude: nil, longitude: nil, camera: nil, favorite: false,
            phash: nil, contentHash: nil, exifDone: false, rating: nil,
            albums: [], sceneLabels: []
        )
    }

    func testPurgeExcludedPathItems() async throws {
        let store = try makeStore()
        // Junk: pre-exclusion scans ingested the app's own published thumbs
        // (`.enterspace/media-index/thumbs/*.jpg`) and other dot-dir content.
        let junkThumb = try await ingest(
            store, path: "Photos/.enterspace/media-index/thumbs/abc123.jpg",
            capture: date(2024, 5, 1), favorite: true)
        let junkHidden = try await ingest(
            store, path: ".hidden/IMG_0007.jpg", capture: nil)
        // Any dot-prefixed component counts — hidden FILES too (matches the
        // scanner's listing filter exactly, same predicate).
        let junkDotFile = try await ingest(store, path: "Photos/.hidden-file.jpg",
                                           capture: date(2024, 5, 3))
        // Clean rows survive; dots INSIDE a component are fine.
        let keep = try await ingest(store, path: "Photos/2024/IMG_0001.jpg",
                                    capture: date(2024, 5, 2))
        let keepInnerDot = try await ingest(store, path: "Photos/v1.2 trip/IMG_0004.jpg",
                                            capture: date(2024, 5, 4))

        // Give a junk row every cascading satellite: album membership,
        // rating, scene labels (FTS text rides along automatically).
        let albumID = try await store.ensureAlbum(title: "Mixed", origin: .user)
        try await store.addToAlbum(albumID: albumID, itemIDs: [junkThumb, keep])
        try await store.setRating(itemID: junkThumb, rating: 5)
        try await store.setSceneLabels(itemID: junkThumb, labels: [("beach", 0.9)])

        let purged = try await store.purgeExcludedPathItems()
        XCTAssertEqual(Set(purged), Set([junkThumb, junkHidden, junkDotFile]))

        // Junk rows are gone; clean rows survive untouched.
        let junkItem = try await store.item(id: junkThumb)
        XCTAssertNil(junkItem)
        let hiddenItem = try await store.item(id: junkHidden)
        XCTAssertNil(hiddenItem)
        let dotFileItem = try await store.item(id: junkDotFile)
        XCTAssertNil(dotFileItem)
        let keptItem = try await store.item(id: keep)
        XCTAssertNotNil(keptItem)
        let keptInnerDotItem = try await store.item(id: keepInnerDot)
        XCTAssertNotNil(keptInnerDotItem,
                        "dots INSIDE a component never mark a path excluded")

        // Cascade: album membership, FTS text, and the album count all
        // reflect the deletion (no orphaned satellite rows keep it findable).
        let members = try await store.items(inAlbum: albumID)
        XCTAssertEqual(members.map(\.id), [keep])
        let albums = try await store.albums()
        XCTAssertEqual(albums.first?.itemCount, 1)
        let ftsHit = try await store.items(inSection: "year:2024",
                                           filter: MediaFilter(searchText: "abc123"))
        XCTAssertTrue(ftsHit.isEmpty, "purged items must leave no FTS residue")

        // Idempotent: a second pass finds nothing.
        let secondPass = try await store.purgeExcludedPathItems()
        XCTAssertTrue(secondPass.isEmpty)
    }

    func testImportSliceDropsExcludedPaths() async throws {
        let store = try makeStore()
        let junk = remoteCacheItem(path: ".enterspace/media-index/thumbs/def456.jpg")
        let clean = remoteCacheItem(path: "Photos/2024/IMG_0002.jpg")
        let manifest = RemoteCacheManifest(
            schemaVersion: RemoteCacheManifest.currentSchemaVersion,
            sourceID: "test-source", generation: 3,
            publishedAt: Date(), items: [junk, clean]
        )

        // A stale manifest from a pre-fix peer must not re-introduce junk.
        let merged = try await store.importSlice(manifest, sourceID: "test-source")
        XCTAssertEqual(merged, 1, "only the clean row merges")
        let junkItem = try await store.item(id: junk.id)
        XCTAssertNil(junkItem)
        let cleanItem = try await store.item(id: clean.id)
        XCTAssertNotNil(cleanItem)
    }

    func testExportSliceOmitsExcludedPaths() async throws {
        let store = try makeStore()
        try await ingest(store, path: ".enterspace/media-index/thumbs/ghi789.jpg",
                         capture: date(2024, 6, 1))
        try await ingest(store, path: "Photos/2024/IMG_0003.jpg",
                         capture: date(2024, 6, 2))

        // A not-yet-repaired index must not propagate its junk to peers.
        let slice = try await store.exportSlice(sourceID: "test-source")
        XCTAssertEqual(slice.items.map(\.path), ["Photos/2024/IMG_0003.jpg"])
    }

    // MARK: - Sidecar parsing

    func testSidecarJSONParsing() throws {
        // Exactly the shape PhotosBackupManager.exportMetadataSidecar writes.
        let fixture = """
        {
          "localIdentifier" : "ABC-123",
          "originalFilename" : "IMG_0042.HEIC",
          "creationDate" : "2024-06-15T14:30:00Z",
          "modificationDate" : "2024-06-16T09:00:00Z",
          "isFavorite" : true,
          "mediaType" : "photo",
          "albums" : ["Trip to Rome", "Favorites"],
          "location" : { "latitude" : 41.9028, "longitude" : 12.4964, "altitude" : 21.0 },
          "pixelWidth" : 4032,
          "pixelHeight" : 3024,
          "hasAdjustments" : false,
          "representsBurst" : false,
          "expectedFileSize" : 2048576
        }
        """
        let result = AppleSidecarIngestion.parse(data: Data(fixture.utf8), filename: "IMG_0042.json")
        guard case .itemMetadata(let meta)? = result else {
            return XCTFail("expected itemMetadata, got \(String(describing: result))")
        }
        XCTAssertEqual(meta.originalFilename, "IMG_0042.HEIC")
        XCTAssertEqual(meta.favorite, true)
        XCTAssertEqual(meta.mediaType, "photo")
        XCTAssertEqual(meta.albums, ["Trip to Rome", "Favorites"])
        XCTAssertEqual(meta.latitude!, 41.9028, accuracy: 0.00001)
        XCTAssertEqual(meta.longitude!, 12.4964, accuracy: 0.00001)
        XCTAssertEqual(meta.pixelWidth, 4032)
        XCTAssertEqual(meta.pixelHeight, 3024)
        var comps = DateComponents()
        comps.year = 2024; comps.month = 6; comps.day = 15; comps.hour = 14; comps.minute = 30
        XCTAssertEqual(meta.captureDate, calendar.date(from: comps))

        // Unrelated .json companions (caption sidecars etc.) must not parse.
        let caption = #"{"caption": "a video", "sound": 1, "duration": 3.5}"#
        XCTAssertNil(AppleSidecarIngestion.parse(data: Data(caption.utf8), filename: "clip.json"))

        // Garbage must not throw or parse.
        XCTAssertNil(AppleSidecarIngestion.parse(data: Data("not json".utf8), filename: "x.json"))
    }

    func testSidecarXMPParsing() throws {
        let fixture = """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about=""
                xmlns:exif="http://ns.adobe.com/exif/1.0/"
                xmlns:xmp="http://ns.adobe.com/xap/1.0/"
                xmlns:GPano="http://ns.google.com/photos/1.0/panorama/"
                xmp:Rating="5">
              <exif:DateTimeOriginal>2024-06-15T14:30:00</exif:DateTimeOriginal>
              <exif:GPSLatitude>37,46.4940N</exif:GPSLatitude>
              <exif:GPSLongitude>122,25.1640W</exif:GPSLongitude>
              <GPano:ProjectionType>equirectangular</GPano:ProjectionType>
            </rdf:Description>
          </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
        let result = AppleSidecarIngestion.parse(data: Data(fixture.utf8), filename: "IMG_0042.xmp")
        guard case .itemMetadata(let meta)? = result else {
            return XCTFail("expected itemMetadata, got \(String(describing: result))")
        }
        XCTAssertNotNil(meta.captureDate)
        XCTAssertEqual(meta.rating, 5)
        XCTAssertEqual(meta.favorite, true) // 5 stars = favorite convention
        // 37°46.494' = 37.7749; W hemisphere negates.
        XCTAssertEqual(meta.latitude!, 37.7749, accuracy: 0.0001)
        XCTAssertEqual(meta.longitude!, -122.4194, accuracy: 0.0001)
        XCTAssertTrue(meta.isEquirectangular)
    }

    func testXMPCoordinateForms() {
        // DMs + hemisphere
        XCTAssertEqual(AppleSidecarIngestion.parseXMPCoordinate("51,30.0000N", negativeSuffix: "S")!,
                       51.5, accuracy: 0.00001)
        XCTAssertEqual(AppleSidecarIngestion.parseXMPCoordinate("51,30.0000S", negativeSuffix: "S")!,
                       -51.5, accuracy: 0.00001)
        // Plain decimal, signed
        XCTAssertEqual(AppleSidecarIngestion.parseXMPCoordinate("-122.4194", negativeSuffix: "W")!,
                       -122.4194, accuracy: 0.00001)
        XCTAssertNil(AppleSidecarIngestion.parseXMPCoordinate("garbage", negativeSuffix: "S"))
    }

    func testAlbumDataXMLParsing() throws {
        let fixture = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>List of Albums</key>
            <array>
                <dict>
                    <key>AlbumName</key><string>Summer 2024</string>
                    <key>KeyList</key>
                    <array><string>1</string><string>2</string></array>
                </dict>
                <dict>
                    <key>AlbumName</key><string>Empty Album</string>
                    <key>KeyList</key>
                    <array/>
                </dict>
            </array>
            <key>Master Image List</key>
            <dict>
                <key>1</key>
                <dict><key>ImagePath</key><string>/Users/x/Pictures/IMG_0001.JPG</string></dict>
                <key>2</key>
                <dict><key>ImagePath</key><string>/Users/x/Pictures/IMG_0002.JPG</string></dict>
            </dict>
        </dict>
        </plist>
        """
        let result = AppleSidecarIngestion.parse(data: Data(fixture.utf8), filename: "AlbumData.xml")
        guard case .albumCatalog(let albums)? = result else {
            return XCTFail("expected albumCatalog, got \(String(describing: result))")
        }
        XCTAssertEqual(albums.count, 2)
        XCTAssertEqual(albums[0].name, "Summer 2024")
        XCTAssertEqual(albums[0].imagePaths,
                       ["/Users/x/Pictures/IMG_0001.JPG", "/Users/x/Pictures/IMG_0002.JPG"])
        XCTAssertEqual(albums[1].imagePaths, [])

        // Non-plist XML must not throw or parse.
        XCTAssertNil(AppleSidecarIngestion.parse(data: Data("<foo/>".utf8), filename: "foo.xml"))
    }

    // MARK: - dHash

    private func makeImage(width: Int, height: Int, pixel: (Int, Int) -> UInt8) -> CGImage {
        var pixels = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                pixels[y * width + x] = pixel(x, y)
            }
        }
        return pixels.withUnsafeMutableBytes { raw in
            let context = CGContext(
                data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            )!
            return context.makeImage()!
        }
    }

    func testDHash() throws {
        // Strictly increasing left→right gradient: every adjacent pair has
        // left < right after downsampling, so all 64 bits are set.
        let gradient = makeImage(width: 90, height: 8) { x, _ in UInt8(min(255, x * 255 / 89)) }
        XCTAssertEqual(DHashPerceptualHasher.dHash(of: gradient), UInt64.max)

        // Flat image: no pair differs → zero hash.
        let flat = makeImage(width: 90, height: 8) { _, _ in 128 }
        XCTAssertEqual(DHashPerceptualHasher.dHash(of: flat), 0)

        // Reversed gradient is maximally distant from the forward one.
        let reversed = makeImage(width: 90, height: 8) { x, _ in UInt8(min(255, (89 - x) * 255 / 89)) }
        let a = DHashPerceptualHasher.dHash(of: gradient)!
        let b = DHashPerceptualHasher.dHash(of: reversed)!
        XCTAssertEqual(DHashPerceptualHasher.hammingDistance(a, b), 64)
        XCTAssertEqual(DHashPerceptualHasher.hammingDistance(a, a), 0)

        // Scale invariance: same gradient at 4x resolution hashes close.
        let big = makeImage(width: 360, height: 32) { x, _ in UInt8(min(255, x * 255 / 359)) }
        let c = DHashPerceptualHasher.dHash(of: big)!
        XCTAssertLessThanOrEqual(DHashPerceptualHasher.hammingDistance(a, c), 4)
    }

    // MARK: - moov/mvhd parsing

    /// - Parameters:
    ///   - extraMoovBoxes: (type, payload) boxes appended INSIDE moov after
    ///     mvhd — how the spherical-video fixtures plant sv3d/st3d/uuid.
    ///   - trailing: bytes appended AFTER moov (an mdat stand-in) — markers
    ///     placed here must NOT be honored by the moov-bounded scan.
    private func makeMovPrefix(
        creationUnix: TimeInterval, timescale: UInt32, durationTicks: UInt32,
        extraMoovBoxes: [(type: String, payload: [UInt8])] = [],
        trailing: [UInt8] = []
    ) -> Data {
        func be32(_ v: UInt32) -> [UInt8] {
            [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
        }
        func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            be32(UInt32(8 + payload.count)) + Array(type.utf8) + payload
        }
        let qtCreation = UInt32(creationUnix + 2_082_844_800)
        var mvhdPayload: [UInt8] = [0, 0, 0, 0]      // version 0 + flags
        mvhdPayload += be32(qtCreation)              // creation_time
        mvhdPayload += be32(qtCreation)              // modification_time
        mvhdPayload += be32(timescale)
        mvhdPayload += be32(durationTicks)
        var moovPayload = box("mvhd", mvhdPayload)
        for extra in extraMoovBoxes {
            moovPayload += box(extra.type, extra.payload)
        }
        let moov = box("moov", moovPayload)
        // Realism: an ftyp box in front, like every actual MP4/MOV.
        let ftyp = box("ftyp", Array("isom".utf8) + be32(512) + Array("isomiso2".utf8))
        return Data(ftyp + moov + trailing)
    }

    func testMovParser() throws {
        let creation = date(2024, 6, 15).timeIntervalSince1970
        let data = makeMovPrefix(creationUnix: creation, timescale: 600, durationTicks: 3000)
        let result = try XCTUnwrap(MediaIndexMovParser.parse(prefix: data))
        XCTAssertEqual(result.creationDate!.timeIntervalSince1970, creation, accuracy: 1.0)
        XCTAssertEqual(result.duration!, 5.0, accuracy: 0.001)

        // Tail-moov (prefix without moov) → nil, caller falls back to mtime.
        XCTAssertNil(MediaIndexMovParser.parse(prefix: Data("mdat garbage".utf8)))
        XCTAssertNil(MediaIndexMovParser.parse(prefix: Data()))
    }

    /// moov whose mvhd creation is 0 (unset camera) but which carries the
    /// Apple `com.apple.quicktime.creationdate` mdta metadata.
    private func makeQTMetaMovPrefix(iso: String) -> Data {
        func be32(_ v: UInt32) -> [UInt8] {
            [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]
        }
        func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
            be32(UInt32(8 + payload.count)) + Array(type.utf8) + payload
        }
        let key = Array("com.apple.quicktime.creationdate".utf8)
        let keysPayload: [UInt8] = [0, 0, 0, 0] // version + flags
            + be32(1)                           // entry_count
            + be32(UInt32(8 + key.count)) + Array("mdta".utf8) + key
        let dataAtom = box("data", be32(1) + be32(0) + Array(iso.utf8)) // UTF-8, no locale
        let ilstChild = be32(UInt32(8 + dataAtom.count)) + be32(1) + dataAtom // type = key index 1
        var mvhdPayload: [UInt8] = [0, 0, 0, 0]
        mvhdPayload += be32(0) + be32(0)        // creation/modification: UNSET
        mvhdPayload += be32(600) + be32(3000)   // timescale + duration
        let moov = box("moov", box("mvhd", mvhdPayload)
            + box("meta", box("keys", keysPayload) + box("ilst", ilstChild))) // QT plain meta
        return Data(box("ftyp", Array("qt  ".utf8)) + moov)
    }

    func testQuickTimeMetadataCreationDate() throws {
        let data = makeQTMetaMovPrefix(iso: "2019-08-30T12:34:56+0200") // Apple's no-colon offset
        let expected = ISO8601DateFormatter().date(from: "2019-08-30T12:34:56+02:00")!

        let parsed = try XCTUnwrap(MediaIndexMovParser.metadataCreationDate(prefix: data))
        XCTAssertEqual(parsed.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 1.0)

        // Deep-pass ladder: mvhd creation is unset → the mdta date fills in.
        let patch = MediaIndexScanner.deepPatch(for: .video, data: data)
        let patchDate = try XCTUnwrap(patch.captureDate)
        XCTAssertEqual(patchDate.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 1.0)
        XCTAssertEqual(patch.duration ?? 0, 5.0, accuracy: 0.001)

        XCTAssertNil(MediaIndexMovParser.metadataCreationDate(prefix: Data("mdat".utf8)))
        XCTAssertNil(MediaIndexMovParser.metadataCreationDate(prefix: Data()))
    }

    // MARK: - EXIF date parsing (offset-time tags)

    func testEXIFDateOffsetParsing() {
        // OffsetTime* present → exact instant.
        let expected = ISO8601DateFormatter().date(from: "2021-02-03T04:05:06+02:00")!
        let zoned = MediaIndexEXIF.exifDate("2021:02:03 04:05:06", offset: "+02:00")
        XCTAssertEqual(zoned!.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 1.0)

        // No offset → capture-local reading (existing behavior).
        let cal = Calendar(identifier: .gregorian) // current zone, like the parser
        let local = cal.date(from: DateComponents(
            year: 2021, month: 2, day: 3, hour: 4, minute: 5, second: 6))!
        let plain = MediaIndexEXIF.exifDate("2021:02:03 04:05:06")
        XCTAssertEqual(plain!.timeIntervalSince1970, local.timeIntervalSince1970, accuracy: 1.0)

        // A malformed offset must not lose the date — falls back to zone-less.
        XCTAssertNotNil(MediaIndexEXIF.exifDate("2021:02:03 04:05:06", offset: "garbage"))
        XCTAssertNil(MediaIndexEXIF.exifDate("not a date", offset: "+02:00"))
    }

    // MARK: - Filename-embedded capture dates

    func testFilenameDateParsing() {
        let utc = TimeZone(identifier: "UTC")!
        let now = date(2026, 7, 9)
        func parsed(_ name: String) -> Date? {
            MediaIndexFilenameDate.date(from: name, timeZone: utc, now: now)
        }
        func expected(_ y: Int, _ mo: Int, _ d: Int,
                      _ h: Int = 0, _ mi: Int = 0, _ s: Int = 0) -> Date {
            calendar.date(from: DateComponents(
                year: y, month: mo, day: d, hour: h, minute: mi, second: s))!
        }

        // Compact date+time (camera/app conventions).
        XCTAssertEqual(parsed("IMG_20230412_123456.jpg"), expected(2023, 4, 12, 12, 34, 56))
        XCTAssertEqual(parsed("PXL_20230412_123456789.jpg"), expected(2023, 4, 12, 12, 34, 56))
        XCTAssertEqual(parsed("VID_20230412_123456.mp4"), expected(2023, 4, 12, 12, 34, 56))
        XCTAssertEqual(parsed("20230412_123456.heic"), expected(2023, 4, 12, 12, 34, 56))
        XCTAssertEqual(parsed("20230412-123456.jpg"), expected(2023, 4, 12, 12, 34, 56))
        XCTAssertEqual(parsed("20230412123456.jpg"), expected(2023, 4, 12, 12, 34, 56))

        // Dashed / dotted date+time.
        XCTAssertEqual(parsed("2023-04-12 12.34.56.png"), expected(2023, 4, 12, 12, 34, 56))
        XCTAssertEqual(parsed("2023-04-12-123456.jpg"), expected(2023, 4, 12, 12, 34, 56))
        XCTAssertEqual(parsed("Screenshot 2023-04-12 at 12.34.56.png"),
                       expected(2023, 4, 12, 12, 34, 56))
        XCTAssertEqual(parsed("signal-2023-04-12-12-34-56.jpg"), expected(2023, 4, 12, 12, 34, 56))
        XCTAssertEqual(parsed("2023-04-12_12-34-56.mov"), expected(2023, 4, 12, 12, 34, 56))

        // Unix epoch tokens (absolute instants, zone-independent).
        XCTAssertEqual(parsed("1681303496000.jpg"), Date(timeIntervalSince1970: 1_681_303_496))
        XCTAssertEqual(parsed("1681303496.mp4"), Date(timeIntervalSince1970: 1_681_303_496))

        // Date only → midnight (time-of-day unknown).
        XCTAssertEqual(parsed("IMG-20230412-WA0001.jpg"), expected(2023, 4, 12))
        XCTAssertEqual(parsed("2023-04-12.jpg"), expected(2023, 4, 12))

        // Non-dates must not parse.
        XCTAssertNil(parsed("IMG_0001.jpg"))
        XCTAssertNil(parsed("vacation photo.jpg"))
        XCTAssertNil(parsed("Screenshot 2024.png"))     // bare year is not a date
        XCTAssertNil(parsed("DSC04858.arw"))            // camera serial counter

        // Out-of-range / invalid candidates fall through to nil.
        XCTAssertNil(parsed("IMG_19891231_120000.jpg")) // pre-1990
        XCTAssertNil(parsed("IMG_20990412_123456.jpg")) // beyond now + 1 day
        XCTAssertNil(parsed("IMG_20230230_120000.jpg")) // Feb 30
        XCTAssertNil(parsed("IMG_20231345_123456.jpg")) // month 13
        XCTAssertNil(parsed("9999999999999.jpg"))       // 13-digit, year 2286
        XCTAssertNil(parsed("0123456789.jpg"))          // epoch 1973 < 2000 window
    }

    /// The full capture ladder through the scanner, plus the poisoned-row
    /// repair: files re-uploaded by a sync carry TODAY as their remote mtime;
    /// filename dates must beat that, embedded EXIF must beat the filename,
    /// and a deep Rescan must repair rows indexed before the ladder existed.
    func testCaptureDateLadderAndDeepRescanRepair() async throws {
        let store = try makeStore()
        let listing = FakeMediaListing()
        let scanner = MediaIndexScanner(store: store, listing: listing, maxConcurrentReads: 2)
        let source = try await store.addSource(remote: "testremote", path: "sync")

        // The parser reads filename/EXIF dates capture-local by default.
        let local = Calendar(identifier: .gregorian)
        func localDate(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int, _ s: Int) -> Date {
            local.date(from: DateComponents(
                year: y, month: mo, day: d, hour: h, minute: mi, second: s))!
        }
        let uploadTime = Date() // the sync stamped every mtime with "now"

        func entry(_ path: String, size: Int64) -> MediaSourceListingEntry {
            MediaSourceListingEntry(path: path, name: (path as NSString).lastPathComponent,
                                    size: size, modTime: uploadTime)
        }
        func capture(_ path: String) async throws -> Date? {
            try await store.item(
                id: MediaIndexStore.stableID(remote: "testremote", path: path))?.captureDate
        }

        let exifJPEG = try makeEXIFJPEG(dateOriginal: "2021:02:03 04:05:06",
                                        latitude: 1.0, longitude: 2.0)
        listing.entries = [
            entry("sync/IMG_20230412_123456.jpg", size: 100),                     // filename only
            entry("sync/IMG_20230412_123456 copy.jpg", size: Int64(exifJPEG.count)), // EXIF beats name
            entry("sync/no-date-here.jpg", size: 50),                             // mtime last resort
        ]
        listing.setFile("sync/IMG_20230412_123456.jpg", data: Data([0x00, 0x01]))
        listing.setFile("sync/IMG_20230412_123456 copy.jpg", data: exifJPEG)
        listing.setFile("sync/no-date-here.jpg", data: Data([0x00, 0x01]))

        try await scanner.scan(source: source)

        let nameDate = localDate(2023, 4, 12, 12, 34, 56)
        let exifDate = localDate(2021, 2, 3, 4, 5, 6)
        let fromNameLoaded = try await capture("sync/IMG_20230412_123456.jpg")
        let fromName = try XCTUnwrap(fromNameLoaded)
        XCTAssertEqual(fromName.timeIntervalSince1970, nameDate.timeIntervalSince1970, accuracy: 1.0)
        let fromEXIFLoaded = try await capture("sync/IMG_20230412_123456 copy.jpg")
        let fromEXIF = try XCTUnwrap(fromEXIFLoaded)
        XCTAssertEqual(fromEXIF.timeIntervalSince1970, exifDate.timeIntervalSince1970, accuracy: 1.0)
        let fromMTimeLoaded = try await capture("sync/no-date-here.jpg")
        let fromMTime = try XCTUnwrap(fromMTimeLoaded)
        XCTAssertEqual(fromMTime.timeIntervalSince1970, uploadTime.timeIntervalSince1970, accuracy: 1.0)

        // --- Poisoned row: indexed by an older app version with capture ---
        // --- = upload mtime and exif_done set (so normal scans skip it). ---
        let poisonedPath = "sync/IMG_20230412_123456.jpg"
        let poisonedID = MediaIndexStore.stableID(remote: "testremote", path: poisonedPath)
        try await store.upsert([MediaIndexIngestRecord(
            item: MediaIndexItem(id: poisonedID, remote: "testremote", path: poisonedPath,
                                 kind: .photo, size: 100, captureDate: uploadTime),
            sourceID: source.id, mtime: uploadTime, exifDone: true
        )], generation: 2)

        // An ordinary incremental scan sees it unchanged → poison persists.
        try await scanner.scan(source: source)
        let stillPoisonedLoaded = try await capture(poisonedPath)
        let stillPoisoned = try XCTUnwrap(stillPoisonedLoaded)
        XCTAssertEqual(stillPoisoned.timeIntervalSince1970,
                       uploadTime.timeIntervalSince1970, accuracy: 1.0)

        // One deep Rescan repairs it from the filename ladder.
        try await scanner.scan(source: source, deepRescan: true)
        let repairedLoaded = try await capture(poisonedPath)
        let repaired = try XCTUnwrap(repairedLoaded)
        XCTAssertEqual(repaired.timeIntervalSince1970, nameDate.timeIntervalSince1970, accuracy: 1.0)
        // …and the EXIF-bearing sibling still prefers its embedded date.
        let exifKeptLoaded = try await capture("sync/IMG_20230412_123456 copy.jpg")
        let exifKept = try XCTUnwrap(exifKeptLoaded)
        XCTAssertEqual(exifKept.timeIntervalSince1970, exifDate.timeIntervalSince1970, accuracy: 1.0)
    }

    // MARK: - Path-derived capture dates

    /// THE REPORTED CASE, verbatim. An iPhoto-era scan: no EXIF
    /// DateTimeOriginal, "03221508" is not a parseable YYYYMMDD, so the ladder
    /// fell through to the remote mtime and the photo claimed to be taken on
    /// the day it was synced. The path says 2015/03/22 and the filename says
    /// 03/22 at 15:08.
    func testPathDateRecoversIPhotoExportFromFolders() throws {
        let d = try XCTUnwrap(MediaIndexPathDate.date(
            from: "Backup/Photos/2015/03/22/03221508.JPG"
        ))
        let cal = Calendar(identifier: .gregorian)
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: d)
        XCTAssertEqual([c.year, c.month, c.day, c.hour, c.minute], [2015, 3, 22, 15, 8])
    }

    func testPathDateAcceptsCommonExportShapes() throws {
        func ymd(_ path: String) throws -> [Int?] {
            let d = try XCTUnwrap(MediaIndexPathDate.date(from: path), path)
            let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: d)
            return [c.year, c.month, c.day]
        }
        XCTAssertEqual(try ymd("Photos/2015/03/22/x.jpg"), [2015, 3, 22])
        XCTAssertEqual(try ymd("Photos/2015-03-22/x.jpg"), [2015, 3, 22])
        XCTAssertEqual(try ymd("Photos/2015_03_22/x.jpg"), [2015, 3, 22])
        XCTAssertEqual(try ymd("Photos/2015/2015-03-22/x.jpg"), [2015, 3, 22])
        // Year+month only → the month's 1st. A wrong DAY still files it in the
        // right month; the upload date gets the year wrong entirely.
        XCTAssertEqual(try ymd("Photos/2015/03/x.jpg"), [2015, 3, 1])
    }

    /// The filename supplies the day when the path stops at the month.
    func testPathDateTakesDayFromIPhotoNameWhenPathLacksIt() throws {
        let d = try XCTUnwrap(MediaIndexPathDate.date(from: "Photos/2015/03/03221508.JPG"))
        let c = Calendar(identifier: .gregorian).dateComponents([.month, .day, .hour], from: d)
        XCTAssertEqual([c.month, c.day, c.hour], [3, 22, 15])
    }

    /// An 8-digit name that DISAGREES with the path must not move the date —
    /// it's a coincidence, not a timestamp.
    func testPathDateIgnoresDisagreeingFilenameStamp() throws {
        let d = try XCTUnwrap(MediaIndexPathDate.date(from: "Photos/2015/03/22/11055959.JPG"))
        let c = Calendar(identifier: .gregorian).dateComponents([.month, .day, .hour], from: d)
        XCTAssertEqual([c.month, c.day, c.hour], [3, 22, 0], "path wins; a mismatched stamp is ignored")
    }

    func testPathDateRejectsNonDates() {
        // A year alone is as often an album name — and Jan 1st of a guess is a
        // bigger lie than a help.
        XCTAssertNil(MediaIndexPathDate.date(from: "Photos/2015/x.jpg"))
        // Album titles that merely start with digits.
        XCTAssertNil(MediaIndexPathDate.date(from: "Photos/2015 Vacation/x.jpg"))
        XCTAssertNil(MediaIndexPathDate.date(from: "Albums/Wedding/x.jpg"))
        // Impossible month.
        XCTAssertNil(MediaIndexPathDate.date(from: "Photos/2015/13/x.jpg"))
        // No directories at all.
        XCTAssertNil(MediaIndexPathDate.date(from: "x.jpg"))
        // Absurdly old / future years.
        XCTAssertNil(MediaIndexPathDate.date(from: "Photos/1200/03/x.jpg"))
        XCTAssertNil(MediaIndexPathDate.date(from: "Photos/2999/03/x.jpg"))
    }

    /// The ladder's ORDER: a filename timestamp is more specific than the
    /// folder, so it must win when both are present.
    func testFilenameDateOutranksPathDate() throws {
        let entry = MediaSourceListingEntry(
            path: "Photos/2015/03/22/IMG_20230412_123456.jpg",
            name: "IMG_20230412_123456.jpg", size: 10, modTime: date(2026, 7, 5)
        )
        let key = MediaIndexScanner.ingestOrderKey(entry)
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: key)
        XCTAssertEqual([c.year, c.month], [2023, 4], "the filename timestamp is the more specific tier")
    }

    /// The value we SORT by and the value we STORE must be the same ladder.
    /// They drifted the moment the path tier was added to the ingest site but
    /// not to `ingestOrderKey` — ingestion sorted by upload time while
    /// capture_ts got the real date, silently defeating newest-first.
    func testIngestOrderKeyMatchesStoredCaptureLadder() {
        let cases = [
            // filename tier
            MediaSourceListingEntry(path: "a/IMG_20230412_123456.jpg",
                                    name: "IMG_20230412_123456.jpg", size: 10,
                                    modTime: date(2026, 7, 5)),
            // path tier
            MediaSourceListingEntry(path: "Backup/Photos/2015/03/22/03221508.JPG",
                                    name: "03221508.JPG", size: 10, modTime: date(2026, 7, 5)),
            // mtime tier
            MediaSourceListingEntry(path: "a/random.jpg", name: "random.jpg", size: 10,
                                    modTime: date(2020, 3, 4)),
        ]
        for entry in cases {
            XCTAssertEqual(
                MediaIndexScanner.ingestOrderKey(entry),
                MediaIndexScanner.cheapCaptureDate(for: entry),
                "sort key and stored capture must come from ONE ladder (\(entry.name))"
            )
        }
    }

    /// …and the folder outranks mtime, which for a synced library is the
    /// UPLOAD time, not a capture signal at all.
    func testPathDateOutranksMTimeInIngestOrder() throws {
        let entry = MediaSourceListingEntry(
            path: "Backup/Photos/2015/03/22/03221508.JPG",
            name: "03221508.JPG", size: 10, modTime: date(2026, 7, 5)
        )
        let key = MediaIndexScanner.ingestOrderKey(entry)
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: key)
        XCTAssertEqual([c.year, c.month, c.day], [2015, 3, 22],
                       "an upload-time mtime must never beat the path's date folders")
    }

    // MARK: - Remote-nickname identity (index inflation)

    /// mtime and capture are SEPARATE on purpose: file mtime is when the bytes
    /// landed, capture is when the shutter fired. Conflating them makes a peer
    /// row look stale and `importSlice`'s content-LWW guard (rightly) skips it.
    private func cacheItem(
        remote: String, path: String, favorite: Bool = false,
        capture: Date? = nil, mtime: Date? = nil
    ) -> RemoteCacheItem {
        RemoteCacheItem(
            id: MediaIndexStore.stableID(remote: remote, path: path),
            remote: remote, path: path, kind: "photo", size: 10,
            mtime: (mtime ?? capture)?.timeIntervalSince1970,
            captureTS: capture?.timeIntervalSince1970,
            width: nil, height: nil, duration: nil,
            latitude: nil, longitude: nil, camera: nil, favorite: favorite,
            phash: nil, contentHash: nil, exifDone: true, rating: nil,
            albums: [], sceneLabels: []
        )
    }

    private func manifest(
        sourceID: String, generation: Int64, publishedAt: Date, items: [RemoteCacheItem]
    ) -> RemoteCacheManifest {
        RemoteCacheManifest(
            schemaVersion: RemoteCacheManifest.currentSchemaVersion,
            sourceID: sourceID, generation: generation,
            publishedAt: publishedAt, items: items
        )
    }

    /// A peer publishes the same folder under ITS OWN remote nickname. Because
    /// stableID hashes "<remote>|<path>", importing those ids verbatim minted a
    /// SECOND row for every file — the index sat at a permanent multiple of its
    /// true size (125,955 rows for a ~28k library on the reporter's Mac).
    /// Re-keying to the local nickname makes them MERGE.
    func testImportSliceRekeysPeerRemoteNicknameToLocal() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "Fortified", path: "photos")

        // Our own scan indexed the file under OUR nickname.
        let localID = MediaIndexStore.stableID(remote: "Fortified", path: "photos/a.jpg")
        try await store.upsert([
            MediaIndexIngestRecord(
                item: MediaIndexItem(id: localID, remote: "Fortified", path: "photos/a.jpg",
                                     kind: .photo, size: 10, captureDate: date(2024, 1, 1)),
                sourceID: source.id, mtime: date(2024, 1, 1), exifDone: true
            ),
        ], generation: 1)
        let before = try await store.itemCount()
        XCTAssertEqual(before, 1)

        // The peer calls the same storage "PCloud Syncs" — same file, same path.
        let peerItem = cacheItem(remote: "PCloud Syncs", path: "photos/a.jpg",
                                 favorite: true, capture: date(2024, 1, 1))
        XCTAssertNotEqual(peerItem.id, localID, "precondition: the nickname changes the id")
        _ = try await store.importSlice(
            manifest(sourceID: source.id, generation: 2, publishedAt: Date(), items: [peerItem]),
            sourceID: source.id
        )

        let after = try await store.itemCount()
        XCTAssertEqual(after, 1, "a peer's row for the same file must MERGE, not duplicate")
        // And it merged onto OUR id, carrying the peer's user-state.
        let item = try await store.item(id: localID)
        XCTAssertNotNil(item)
        XCTAssertEqual(item?.remote, "Fortified", "the row must keep OUR nickname")
        XCTAssertEqual(item?.favorite, true, "the peer's favorite must still apply")
    }

    /// A peer that hasn't finished its own EXIF pass publishes blanks. Merging
    /// those over our locally-read values is data loss — and it never
    /// converges: the pull wipes, the scan re-reads, the next pull wipes again.
    /// Observed live at ~40 resets/sec against a scan reading ~55/sec.
    func testImportSliceNeverDowngradesLocalExif() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "Fortified", path: "photos")
        let id = MediaIndexStore.stableID(remote: "Fortified", path: "photos/a.jpg")

        // We already did the deep read: dimensions, capture date, exif_done.
        try await store.upsert([
            MediaIndexIngestRecord(
                item: MediaIndexItem(id: id, remote: "Fortified", path: "photos/a.jpg",
                                     kind: .photo, size: 10, captureDate: date(2015, 3, 22),
                                     width: 4032, height: 3024),
                sourceID: source.id, mtime: date(2024, 1, 1), exifDone: true
            ),
        ], generation: 1)

        // The peer hasn't: no dimensions, no capture date, exif_done false.
        var blank = cacheItem(remote: "Fortified", path: "photos/a.jpg")
        blank.width = nil
        blank.height = nil
        blank.captureTS = nil
        blank.exifDone = false
        blank.mtime = date(2024, 1, 1).timeIntervalSince1970  // same content
        _ = try await store.importSlice(
            manifest(sourceID: source.id, generation: 2, publishedAt: Date(), items: [blank]),
            sourceID: source.id
        )

        let item = try await store.item(id: id)
        XCTAssertEqual(item?.width, 4032, "a peer's blank must not erase our dimensions")
        XCTAssertEqual(item?.height, 3024)
        XCTAssertEqual(item?.captureDate?.timeIntervalSince1970 ?? 0,
                       date(2015, 3, 22).timeIntervalSince1970, accuracy: 1,
                       "a peer's missing capture date must not erase ours")
        let cursor = try await store.cursorEntries(sourceID: source.id)
        XCTAssertEqual(cursor[id]?.exifDone, true,
                       "exif_done must never go 1 -> 0, or the file re-enters the repair queue forever")
    }

    /// …but a peer that read something we HAVEN'T must still fill it in — the
    /// pool is the union of what either device learned.
    func testImportSliceAdoptsPeerExifWeLack() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "Fortified", path: "photos")
        let id = MediaIndexStore.stableID(remote: "Fortified", path: "photos/b.jpg")

        // We only did the cheap pass: no dimensions, exif_done false.
        try await store.upsert([
            MediaIndexIngestRecord(
                item: MediaIndexItem(id: id, remote: "Fortified", path: "photos/b.jpg",
                                     kind: .photo, size: 10, captureDate: nil),
                sourceID: source.id, mtime: date(2024, 1, 1), exifDone: false
            ),
        ], generation: 1)

        // Same file (same mtime) — the peer just got further with its EXIF.
        var rich = cacheItem(remote: "Fortified", path: "photos/b.jpg",
                             capture: date(2015, 3, 22), mtime: date(2024, 1, 1))
        rich.width = 4032
        rich.height = 3024
        rich.exifDone = true
        _ = try await store.importSlice(
            manifest(sourceID: source.id, generation: 2, publishedAt: Date(), items: [rich]),
            sourceID: source.id
        )

        let item = try await store.item(id: id)
        XCTAssertEqual(item?.width, 4032, "the peer's EXIF must fill what we lack")
        XCTAssertNotNil(item?.captureDate)
        let cursor = try await store.cursorEntries(sourceID: source.id)
        XCTAssertEqual(cursor[id]?.exifDone, true, "the peer read it, so it's read")
    }

    /// Same nickname on both sides → nothing is re-keyed, ids already agree.
    func testImportSliceLeavesMatchingRemoteAlone() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "Fortified", path: "photos")
        let id = MediaIndexStore.stableID(remote: "Fortified", path: "photos/b.jpg")
        _ = try await store.importSlice(
            manifest(sourceID: source.id, generation: 1, publishedAt: Date(),
                     items: [cacheItem(remote: "Fortified", path: "photos/b.jpg",
                                       capture: date(2024, 1, 1))]),
            sourceID: source.id
        )
        let item = try await store.item(id: id)
        XCTAssertNotNil(item, "an already-matching id must import under that id")
        let count = try await store.itemCount()
        XCTAssertEqual(count, 1)
    }

    /// The repair for indexes already inflated by the bug above.
    func testPurgeUnclaimedItemsDropsOrphansAndStaleRemotes() async throws {
        let store = try makeStore()
        let live = try await store.addSource(remote: "Fortified", path: "photos")

        func record(_ id: String, remote: String, sourceID: String) -> MediaIndexIngestRecord {
            MediaIndexIngestRecord(
                item: MediaIndexItem(id: id, remote: remote, path: "photos/x.jpg",
                                     kind: .photo, size: 10, captureDate: date(2024, 1, 1)),
                sourceID: sourceID, mtime: nil, exifDone: true
            )
        }
        try await store.upsert([
            record("keep", remote: "Fortified", sourceID: live.id),          // good
            record("stale", remote: "PCloud Syncs", sourceID: live.id),      // wrong nickname
            record("orphan", remote: "Fortified", sourceID: "gone-source"),  // source deleted
        ], generation: 1)
        let seeded = try await store.itemCount()
        XCTAssertEqual(seeded, 3)

        let removed = try await store.purgeUnclaimedItems()
        XCTAssertEqual(removed, 2)
        let keep = try await store.item(id: "keep")
        let stale = try await store.item(id: "stale")
        let orphan = try await store.item(id: "orphan")
        XCTAssertNotNil(keep, "a live source's own rows must survive")
        XCTAssertNil(stale)
        XCTAssertNil(orphan)
    }

    /// Idempotent — a clean index loses nothing.
    func testPurgeUnclaimedItemsIsNoOpOnCleanIndex() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "Fortified", path: "photos")
        try await store.upsert([
            MediaIndexIngestRecord(
                item: MediaIndexItem(id: "a", remote: "Fortified", path: "photos/a.jpg",
                                     kind: .photo, size: 10, captureDate: date(2024, 1, 1)),
                sourceID: source.id, mtime: nil, exifDone: true
            ),
        ], generation: 1)
        let purged = try await store.purgeUnclaimedItems()
        XCTAssertEqual(purged, 0)
        let remaining = try await store.itemCount()
        XCTAssertEqual(remaining, 1)
    }

    // MARK: - Sidecar writing (album write-back)

    /// The reason we patch a dictionary instead of round-tripping through a
    /// Codable struct: unknown keys MUST survive. `expectedFileSize` is a real
    /// example — PhotosBackupManager still reads it, and a struct round-trip
    /// would silently drop it (and every other key it doesn't model).
    func testSidecarPatchPreservesUnknownKeys() throws {
        let original: [String: Any] = [
            "localIdentifier": "ABC-123",
            "originalFilename": "IMG_0001.HEIC",
            "creationDate": "2024-06-15T12:00:00Z",
            "isFavorite": true,
            "mediaType": "photo",
            "albums": ["Old Album"],
            "expectedFileSize": 123_456,
            "burstIdentifier": "burst-9",
            "someFutureKey": ["nested": true],
        ]
        let data = try JSONSerialization.data(withJSONObject: original)
        let patched = try AppleSidecarWriter.patched(
            existing: data,
            albums: ["New Album", "Another"],
            synthesis: AppleSidecarWriter.Synthesis(originalFilename: "IMG_0001.HEIC")
        )
        let dict = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: patched) as? [String: Any]
        )
        // Only `albums` changed.
        XCTAssertEqual(dict["albums"] as? [String], ["Another", "New Album"])
        XCTAssertEqual(dict["localIdentifier"] as? String, "ABC-123")
        XCTAssertEqual(dict["expectedFileSize"] as? Int, 123_456)
        XCTAssertEqual(dict["burstIdentifier"] as? String, "burst-9")
        XCTAssertEqual(dict["isFavorite"] as? Bool, true)
        XCTAssertNotNil(dict["someFutureKey"], "unknown keys must survive a patch")
    }

    /// A sidecar we author from scratch must clear the ingestion authenticity
    /// gate — otherwise the parser rejects it and the user's albums silently
    /// vanish on the next scan. It must also round-trip back through `parse`.
    func testSynthesizedSidecarClearsAuthenticityGateAndRoundTrips() throws {
        let data = try AppleSidecarWriter.patched(
            existing: nil,
            albums: ["Vacation"],
            synthesis: AppleSidecarWriter.Synthesis(
                originalFilename: "IMG_0002.JPG",
                mediaType: "photo",
                creationDate: date(2024, 6, 15),
                pixelWidth: 4032,
                pixelHeight: 3024,
                isFavorite: true
            )
        )
        let parsed = AppleSidecarIngestion.parse(data: data, filename: "IMG_0002.json")
        guard case .itemMetadata(let meta)? = parsed else {
            return XCTFail("a synthesized sidecar must parse as item metadata")
        }
        XCTAssertEqual(meta.originalFilename, "IMG_0002.JPG")
        XCTAssertEqual(meta.albums, ["Vacation"])
        XCTAssertEqual(meta.favorite, true)
        XCTAssertEqual(meta.pixelWidth, 4032)
        XCTAssertEqual(meta.captureDate?.timeIntervalSince1970 ?? 0,
                       date(2024, 6, 15).timeIntervalSince1970, accuracy: 1.0)

        // We must NOT invent fields we don't know.
        let dict = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(dict["localIdentifier"], "never fabricate a Photos local identifier")
        XCTAssertNil(dict["hasAdjustments"])
        XCTAssertNil(dict["representsBurst"])
    }

    /// Albums are a set: deduped and stably ordered, so repeated edits don't
    /// churn the file.
    func testSidecarAlbumsAreDedupedAndSorted() throws {
        let data = try AppleSidecarWriter.patched(
            existing: nil,
            albums: ["B", "A", "B"],
            synthesis: AppleSidecarWriter.Synthesis(originalFilename: "x.jpg")
        )
        XCTAssertEqual(AppleSidecarWriter.albums(in: data), ["A", "B"])
    }

    func testSidecarPathMatchesMediaStem() {
        XCTAssertEqual(
            AppleSidecarWriter.sidecarPath(forMediaPath: "a/b/IMG_1.HEIC"),
            "a/b/IMG_1.json"
        )
    }

    // MARK: - Album edit gate

    private func sync(
        name: String,
        type: ScheduledSync.SyncType = .copy,
        sourceRemote: String? = nil, sourcePath: String = "",
        destRemote: String? = nil, destPath: String = "",
        enabled: Bool = true
    ) -> ScheduledSync {
        ScheduledSync(
            name: name,
            sourcePath: sourcePath,
            sourceRemote: sourceRemote,
            destinationPath: destPath,
            destinationRemote: destRemote,
            syncType: type,
            triggers: [],
            isEnabled: enabled
        )
    }

    func testEditGateBlocksSyncWritingIntoTheFolder() {
        let syncs = [sync(name: "Nightly Backup", destRemote: "gdrive", destPath: "Photos")]
        let block = PhotosAlbumEditGate.block(
            forItemPath: "Photos/2024/IMG_1.jpg", remote: "gdrive", syncs: syncs
        )
        XCTAssertEqual(block?.syncName, "Nightly Backup")
        XCTAssertTrue(block?.reason.contains("Nightly Backup") == true,
                      "the reason must name the blocking job")
    }

    /// A job that only READS the folder can't clobber an edit. If this blocked,
    /// every backup job would disable editing on the library it backs up.
    func testEditGateAllowsSyncReadingFromTheFolder() {
        let syncs = [sync(name: "Upload", sourceRemote: "gdrive", sourcePath: "Photos",
                          destRemote: "s3", destPath: "backup")]
        XCTAssertNil(PhotosAlbumEditGate.block(
            forItemPath: "Photos/2024/IMG_1.jpg", remote: "gdrive", syncs: syncs
        ))
    }

    /// Bisync writes BOTH directions, so a bisync whose SOURCE is the folder
    /// can revert an edit just as easily as one whose destination is.
    func testEditGateBlocksBisyncOnSourceSide() {
        let syncs = [sync(name: "Two Way", type: .bisync,
                          sourceRemote: "gdrive", sourcePath: "Photos",
                          destRemote: "s3", destPath: "mirror")]
        XCTAssertEqual(
            PhotosAlbumEditGate.block(
                forItemPath: "Photos/2024/IMG_1.jpg", remote: "gdrive", syncs: syncs
            )?.syncName,
            "Two Way"
        )
    }

    /// Component boundary: "PhotosOld" must not match "Photos". A bare
    /// hasPrefix would block editing on a folder no sync touches.
    func testEditGateRespectsComponentBoundaries() {
        let syncs = [sync(name: "Job", destRemote: "gdrive", destPath: "Photos")]
        XCTAssertNil(PhotosAlbumEditGate.block(
            forItemPath: "PhotosOld/IMG_1.jpg", remote: "gdrive", syncs: syncs
        ))
        XCTAssertNotNil(PhotosAlbumEditGate.block(
            forItemPath: "Photos/IMG_1.jpg", remote: "gdrive", syncs: syncs
        ))
    }

    func testEditGateIgnoresDisabledSyncsAndOtherRemotes() {
        let disabled = [sync(name: "Off", destRemote: "gdrive", destPath: "Photos", enabled: false)]
        XCTAssertNil(PhotosAlbumEditGate.block(
            forItemPath: "Photos/IMG_1.jpg", remote: "gdrive", syncs: disabled
        ))
        let otherRemote = [sync(name: "Elsewhere", destRemote: "s3", destPath: "Photos")]
        XCTAssertNil(PhotosAlbumEditGate.block(
            forItemPath: "Photos/IMG_1.jpg", remote: "gdrive", syncs: otherRemote
        ))
    }

    /// A LOCAL destination (nil remote) can never contain a remote item.
    func testEditGateIgnoresLocalDestinationSyncs() {
        let syncs = [sync(name: "To Disk", destRemote: nil, destPath: "Photos")]
        XCTAssertNil(PhotosAlbumEditGate.block(
            forItemPath: "Photos/IMG_1.jpg", remote: "gdrive", syncs: syncs
        ))
    }

    /// An empty destination path is the remote ROOT, which contains everything.
    func testEditGateTreatsEmptyDestinationAsRemoteRoot() {
        let syncs = [sync(name: "Whole Remote", destRemote: "gdrive", destPath: "")]
        XCTAssertNotNil(PhotosAlbumEditGate.block(
            forItemPath: "anything/IMG_1.jpg", remote: "gdrive", syncs: syncs
        ))
    }

    // MARK: - Path matching

    func testPathPrefixIsComponentAnchored() {
        XCTAssertTrue(PhotosPathMatch.hasPathPrefix("Photos/2024/a.jpg", "Photos"))
        XCTAssertTrue(PhotosPathMatch.hasPathPrefix("Photos", "Photos"))
        XCTAssertTrue(PhotosPathMatch.hasPathPrefix("anything", ""), "empty prefix = remote root")
        XCTAssertFalse(PhotosPathMatch.hasPathPrefix("PhotosOld/a.jpg", "Photos"))
        // Leading/trailing slash styles must not change the answer.
        XCTAssertTrue(PhotosPathMatch.hasPathPrefix("/Photos/2024/a.jpg", "Photos/"))
    }

    /// Both containment directions count: a sync may write a SUBfolder of a
    /// source, or a PARENT that contains it.
    func testOverlapsMatchesBothContainmentDirections() {
        // Write inside the source.
        XCTAssertTrue(PhotosPathMatch.overlaps(
            writeRemote: "gdrive", writePath: "Photos/2024/07",
            sourceRemote: "gdrive", sourcePath: "Photos"
        ))
        // Write to a parent containing the source.
        XCTAssertTrue(PhotosPathMatch.overlaps(
            writeRemote: "gdrive", writePath: "Photos",
            sourceRemote: "gdrive", sourcePath: "Photos/2024"
        ))
        // Unrelated sibling.
        XCTAssertFalse(PhotosPathMatch.overlaps(
            writeRemote: "gdrive", writePath: "Documents",
            sourceRemote: "gdrive", sourcePath: "Photos"
        ))
        // Local destination.
        XCTAssertFalse(PhotosPathMatch.overlaps(
            writeRemote: nil, writePath: "Photos",
            sourceRemote: "gdrive", sourcePath: "Photos"
        ))
    }

    // MARK: - Ingest ordering (newest-first)

    /// The ladder: a timestamp in the FILENAME beats the remote mtime (syncs
    /// stamp mtime with the upload time), mtime is the fallback, and neither
    /// sorts last rather than crashing.
    func testIngestOrderKeyLadder() throws {
        func entry(_ name: String, mtime: Date?) -> MediaSourceListingEntry {
            MediaSourceListingEntry(path: "a/\(name)", name: name, size: 10, modTime: mtime)
        }
        // Filename date wins over a wildly different mtime — the whole point:
        // a sync stamps mtime with the UPLOAD time, so mtime alone would order
        // a freshly-synced 2005 photo as if it were new.
        let filenameDated = entry("IMG_20240615_120000.jpg", mtime: date(2001, 1, 1))
        let fromName = try XCTUnwrap(MediaIndexFilenameDate.date(from: "IMG_20240615_120000.jpg"))
        XCTAssertEqual(MediaIndexScanner.ingestOrderKey(filenameDated), fromName)
        // No filename date → mtime.
        let mtimeOnly = entry("random.jpg", mtime: date(2020, 3, 4))
        XCTAssertEqual(MediaIndexScanner.ingestOrderKey(mtimeOnly), date(2020, 3, 4))
        // Neither → distantPast (sorts last, never crashes).
        XCTAssertEqual(MediaIndexScanner.ingestOrderKey(entry("random.jpg", mtime: nil)), .distantPast)
    }

    /// The deep pass must read NEW media before re-verifying already-indexed
    /// media, and must work newest-first within each phase. This is the whole
    /// point of the two-phase split: on a 63k-item library, a photo added today
    /// should not queue behind repair work on the 2003 archive.
    func testDeepPassOrdersNewMediaFirstNewestFirst() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "testremote", path: "order")
        let listing = FakeMediaListing()

        func entry(_ name: String, mtime: Date) -> MediaSourceListingEntry {
            MediaSourceListingEntry(path: "order/\(name)", name: name, size: 10, modTime: mtime)
        }
        // Deliberately listed OLDEST-first, so passing the test can't be an
        // accident of the listing order.
        let old = entry("old.jpg", mtime: date(2005, 1, 1))
        let mid = entry("mid.jpg", mtime: date(2015, 1, 1))
        let new = entry("new.jpg", mtime: date(2024, 1, 1))
        listing.entries = [old, mid, new]
        // Give every file bytes to read. Without them `readPrefix` returns
        // empty, the deep pass bails BEFORE stamping exif_done, and every file
        // stays a repair target forever — which silently defeats the phase
        // split this test exists to check.
        for path in ["order/old.jpg", "order/mid.jpg", "order/new.jpg"] {
            listing.setFile(path, data: Data([0xFF, 0xD8, 0xFF, 0xE0]))
        }

        // maxConcurrentReads: 1 — the deep pass runs a sliding window of
        // concurrent reads, so with the default (4) the recorded read ORDER is
        // genuinely racy and this assertion would flake. Serializing pins the
        // submission order, which is exactly what's under test here; the
        // phase split below is order-independent either way.
        let scanner = MediaIndexScanner(store: store, listing: listing, maxConcurrentReads: 1)
        _ = try await scanner.scan(source: source)

        // First scan: everything is new, so all three are phase 1 — newest-first.
        XCTAssertEqual(listing.readPaths, ["order/new.jpg", "order/mid.jpg", "order/old.jpg"])

        // Now mark the two older rows as needing deep repair (exif_done = 0,
        // the interrupted-scan state) and add a brand-new file.
        for path in ["order/old.jpg", "order/mid.jpg"] {
            let id = MediaIndexStore.stableID(remote: "testremote", path: path)
            try await store.applyPatch(itemID: id, patch: MediaIndexMetadataPatch(exifDone: false))
        }
        let newest = entry("newest.jpg", mtime: date(2025, 6, 1))
        listing.setFile("order/newest.jpg", data: Data([0xFF, 0xD8, 0xFF, 0xE0]))
        listing.entries = [old, mid, new, newest]
        listing.resetReads()
        _ = try await scanner.scan(source: source)

        // The new file (phase 1) precedes BOTH repair targets (phase 2), and
        // the repairs run newest-first among themselves.
        XCTAssertEqual(listing.readPaths, ["order/newest.jpg", "order/mid.jpg", "order/old.jpg"])
    }

    /// A still paired with a same-named movie only because of the name is not
    /// a Live Photo: the deep pass demotes it once its own metadata proves it
    /// (not an Apple camera, or Apple's maker note without the Live
    /// identifier), and the next scan gives the movie its own timeline item.
    /// A real Live Photo (maker-note key 17) keeps its pairing.
    func testFalseLivePairIsDemotedAndItsMovieResurfaces() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "testremote", path: "lp")
        let listing = FakeMediaListing()
        func entry(_ name: String) -> MediaSourceListingEntry {
            MediaSourceListingEntry(path: "lp/\(name)", name: name, size: 10, modTime: date(2024, 1, 1))
        }
        listing.entries = [entry("IMG_1.JPG"), entry("IMG_1.MOV"), entry("IMG_2.JPG"), entry("IMG_2.MOV")]
        listing.setFile("lp/IMG_1.JPG", data: try Self.jpeg(make: "Canon", liveIdentifier: nil))
        listing.setFile("lp/IMG_2.JPG", data: try Self.jpeg(make: "Apple", liveIdentifier: UUID().uuidString))
        listing.setFile("lp/IMG_1.MOV", data: Data([0, 0, 0, 8]))
        listing.setFile("lp/IMG_2.MOV", data: Data([0, 0, 0, 8]))
        let scanner = MediaIndexScanner(store: store, listing: listing, maxConcurrentReads: 1)

        func kind(_ name: String) async throws -> MediaIndexItem.Kind? {
            try await store.item(id: MediaIndexStore.stableID(remote: "testremote", path: "lp/\(name)"))?.kind
        }

        _ = try await scanner.scan(source: source)
        let falseLive = try await kind("IMG_1.JPG")
        let realLive = try await kind("IMG_2.JPG")
        XCTAssertEqual(falseLive, .photo, "a non-Apple still can't be a Live Photo")
        XCTAssertEqual(realLive, .live)

        _ = try await scanner.scan(source: source)
        let stillAfter = try await kind("IMG_1.JPG")
        let freedMovie = try await kind("IMG_1.MOV")
        let pairedMovie = try await kind("IMG_2.MOV")
        XCTAssertEqual(stillAfter, .photo, "the verdict survives the cheap pass")
        XCTAssertEqual(freedMovie, .video, "the unrelated movie is its own item again")
        XCTAssertNil(pairedMovie, "a real Live Photo's motion stays folded into its still")
    }

    func testLiveEvidenceOnlyDemotesOnCertainNegatives() throws {
        XCTAssertEqual(MediaIndexEXIF.liveEvidence(in: try Self.jpeg(make: "Apple", liveIdentifier: "ABC")), .live)
        XCTAssertEqual(MediaIndexEXIF.liveEvidence(in: try Self.jpeg(make: "Apple", liveIdentifier: nil, makerNote: true)), .notLive)
        XCTAssertEqual(MediaIndexEXIF.liveEvidence(in: try Self.jpeg(make: "NIKON CORPORATION", liveIdentifier: nil)), .notLive)
        XCTAssertEqual(MediaIndexEXIF.liveEvidence(in: try Self.jpeg(make: "Apple", liveIdentifier: nil)), .unknown,
                       "an Apple photo whose maker note isn't in the bytes read is NOT demoted")
        XCTAssertEqual(MediaIndexEXIF.liveEvidence(in: Data([0xFF, 0xD8])), .unknown)
    }

    /// A tiny JPEG with a camera make and, optionally, Apple's maker note.
    private static func jpeg(make: String, liveIdentifier: String?, makerNote: Bool = false) throws -> Data {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil)!
        var properties: [CFString: Any] = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: make]]
        if let liveIdentifier {
            properties[kCGImagePropertyMakerAppleDictionary] = ["17": liveIdentifier]
        } else if makerNote {
            properties[kCGImagePropertyMakerAppleDictionary] = ["8": 1]
        }
        CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw NSError(domain: "jpeg", code: 1) }
        return data as Data
    }

    /// A deep rescan treats everything as new, so phase 2 is empty and the
    /// whole library flows through phase 1 newest-first. This is the case where
    /// the two-phase split carries a 63k-file walk.
    func testDeepRescanRunsEverythingNewestFirst() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "testremote", path: "deep")
        let listing = FakeMediaListing()
        func entry(_ name: String, mtime: Date) -> MediaSourceListingEntry {
            MediaSourceListingEntry(path: "deep/\(name)", name: name, size: 10, modTime: mtime)
        }
        listing.entries = [
            entry("a.jpg", mtime: date(2005, 1, 1)),
            entry("b.jpg", mtime: date(2024, 1, 1)),
        ]
        // Serialized so the recorded read order is deterministic — see
        // testDeepPassOrdersNewMediaFirstNewestFirst.
        let scanner = MediaIndexScanner(store: store, listing: listing, maxConcurrentReads: 1)
        _ = try await scanner.scan(source: source)

        listing.resetReads()
        _ = try await scanner.scan(source: source, deepRescan: true)
        XCTAssertEqual(listing.readPaths, ["deep/b.jpg", "deep/a.jpg"])
    }

    // MARK: - Sidecar album reconcile (replace semantics)

    /// Membership is REPLACE, not union — which is the only way a removal can
    /// converge. Rewrite the sidecar without an album, rescan, and the stale
    /// membership must be gone. Under the old additive `addToAlbum` this row
    /// would survive every rescan forever.
    func testSidecarAlbumRemovalConvergesOnRescan() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "testremote", path: "alb")
        let listing = FakeMediaListing()

        let photo = MediaSourceListingEntry(
            path: "alb/IMG_1.jpg", name: "IMG_1.jpg", size: 10, modTime: date(2024, 1, 1)
        )
        var sidecar = MediaSourceListingEntry(
            path: "alb/IMG_1.json", name: "IMG_1.json", size: 100, modTime: date(2024, 1, 1)
        )
        listing.entries = [photo, sidecar]

        // size MUST be the REAL byte count: the scanner reads a sidecar with
        // `maxBytes: min(size, 4MB)`, so an understated size silently
        // TRUNCATES the JSON and the parse just fails (returning no albums,
        // which looks exactly like a reconcile bug).
        func writeSidecar(albums: [String], mtime: Date) throws {
            let data = try AppleSidecarWriter.patched(
                existing: nil, albums: albums,
                synthesis: AppleSidecarWriter.Synthesis(
                    originalFilename: "IMG_1.jpg", mediaType: "photo"
                )
            )
            listing.setFile("alb/IMG_1.json", data: data)
            sidecar = MediaSourceListingEntry(
                path: "alb/IMG_1.json", name: "IMG_1.json",
                size: Int64(data.count), modTime: mtime
            )
            listing.entries = [photo, sidecar]
        }

        try writeSidecar(albums: ["Trip", "Family"], mtime: date(2024, 1, 1))
        let scanner = MediaIndexScanner(store: store, listing: listing)
        _ = try await scanner.scan(source: source)

        let itemID = MediaIndexStore.stableID(remote: "testremote", path: "alb/IMG_1.jpg")
        var titles = try await store.sidecarAlbumTitles(itemIDs: [itemID])
        XCTAssertEqual(titles, ["Family", "Trip"])

        // The user removes "Family": the sidecar is rewritten (new size/mtime,
        // so the cursor re-parses it).
        try writeSidecar(albums: ["Trip"], mtime: date(2024, 1, 2))
        _ = try await scanner.scan(source: source)

        titles = try await store.sidecarAlbumTitles(itemIDs: [itemID])
        XCTAssertEqual(titles, ["Trip"], "a removed album must not survive the rescan")
    }

    /// An item whose sidecar was NOT re-parsed this pass (unchanged, so the
    /// cursor skips it) must keep its membership. Replace semantics applied to
    /// an unread item would read as "no albums" and wipe real data.
    func testUnchangedSidecarKeepsAlbumMembership() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "testremote", path: "keep")
        let listing = FakeMediaListing()
        let photo = MediaSourceListingEntry(
            path: "keep/IMG_1.jpg", name: "IMG_1.jpg", size: 10, modTime: date(2024, 1, 1)
        )
        let sidecarData = try AppleSidecarWriter.patched(
            existing: nil, albums: ["Trip"],
            synthesis: AppleSidecarWriter.Synthesis(originalFilename: "IMG_1.jpg")
        )
        // Real byte count — the scanner reads `maxBytes: min(size, 4MB)`, so a
        // made-up size truncates the JSON and the parse silently fails.
        let sidecar = MediaSourceListingEntry(
            path: "keep/IMG_1.json", name: "IMG_1.json",
            size: Int64(sidecarData.count), modTime: date(2024, 1, 1)
        )
        listing.entries = [photo, sidecar]
        listing.setFile("keep/IMG_1.json", data: sidecarData)
        let scanner = MediaIndexScanner(store: store, listing: listing)
        _ = try await scanner.scan(source: source)

        let itemID = MediaIndexStore.stableID(remote: "testremote", path: "keep/IMG_1.jpg")
        let initial = try await store.sidecarAlbumTitles(itemIDs: [itemID])
        XCTAssertEqual(initial, ["Trip"])

        // Rescan with nothing changed — the sidecar is skipped by the cursor.
        _ = try await scanner.scan(source: source)
        let afterRescan = try await store.sidecarAlbumTitles(itemIDs: [itemID])
        XCTAssertEqual(afterRescan, ["Trip"], "an unread sidecar must never reset membership")
    }

    // MARK: - Removal (replaces the generation sweep)

    /// A file gone from the listing is deleted from the index. This replaced
    /// touchGeneration + pruneItems; the scanner now diffs the cursor against
    /// the listing in memory and deletes exactly the ids that vanished.
    func testVanishedFileIsRemoved() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "testremote", path: "gone")
        let listing = FakeMediaListing()
        func entry(_ name: String) -> MediaSourceListingEntry {
            MediaSourceListingEntry(path: "gone/\(name)", name: name, size: 10, modTime: date(2024, 1, 1))
        }
        listing.entries = [entry("keep.jpg"), entry("bye.jpg")]
        let scanner = MediaIndexScanner(store: store, listing: listing)
        _ = try await scanner.scan(source: source)

        let byeID = MediaIndexStore.stableID(remote: "testremote", path: "gone/bye.jpg")
        let keepID = MediaIndexStore.stableID(remote: "testremote", path: "gone/keep.jpg")
        let beforeBye = try await store.item(id: byeID)
        XCTAssertNotNil(beforeBye)

        listing.entries = [entry("keep.jpg")]
        let summary = try await scanner.scan(source: source)
        XCTAssertEqual(summary.removed, 1)
        let afterBye = try await store.item(id: byeID)
        let afterKeep = try await store.item(id: keepID)
        XCTAssertNil(afterBye)
        XCTAssertNotNil(afterKeep, "an unrelated file must survive")
    }

    /// The nightmare case: a backend answers "empty" for a populated folder.
    /// Removal is driven by "in the cursor but not in the listing", so trusting
    /// that would wipe the entire source. It must throw and delete NOTHING.
    func testEmptyListingForPopulatedSourceDeletesNothing() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "testremote", path: "empty")
        let listing = FakeMediaListing()
        listing.entries = [
            MediaSourceListingEntry(path: "empty/a.jpg", name: "a.jpg", size: 10, modTime: date(2024, 1, 1)),
        ]
        let scanner = MediaIndexScanner(store: store, listing: listing)
        _ = try await scanner.scan(source: source)
        let id = MediaIndexStore.stableID(remote: "testremote", path: "empty/a.jpg")
        let before = try await store.item(id: id)
        XCTAssertNotNil(before)

        listing.entries = []
        do {
            _ = try await scanner.scan(source: source)
            XCTFail("an empty listing for a populated source must throw, not wipe it")
        } catch {
            // Expected.
        }
        let after = try await store.item(id: id)
        XCTAssertNotNil(after, "nothing may be deleted on a suspicious listing")

        // The escape hatch: a DEEP rescan is the explicit user "Rescan"
        // action, so it's allowed to confirm that the folder really is empty.
        // Without this, someone who genuinely deleted everything would be
        // stuck with a stale index forever.
        let summary = try await scanner.scan(source: source, deepRescan: true)
        XCTAssertEqual(summary.removed, 1)
        let afterDeep = try await store.item(id: id)
        XCTAssertNil(afterDeep, "an explicit Rescan must be able to confirm an emptied folder")
    }

    /// A genuinely empty source is not suspicious — only an empty listing for a
    /// source we already hold rows for is.
    func testEmptyListingForEmptySourceIsFine() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "testremote", path: "fresh")
        let listing = FakeMediaListing()
        listing.entries = []
        let scanner = MediaIndexScanner(store: store, listing: listing)
        let summary = try await scanner.scan(source: source)
        XCTAssertEqual(summary.added, 0)
        XCTAssertEqual(summary.removed, 0)
    }

    // MARK: - itemCount / sections invariant

    /// `itemCount()` is the cheap heartbeat the 500ms scan poll uses in place
    /// of `sections()`. They must agree — INCLUDING undated rows, which
    /// `sections` buckets into a trailing "No Date" section. If a filter is
    /// ever added to `sections`, this is what catches the divergence.
    func testItemCountMatchesSectionsSumIncludingUndatedRows() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "testremote", path: "count")
        func record(_ path: String, capture: Date?) -> MediaIndexIngestRecord {
            MediaIndexIngestRecord(
                item: MediaIndexItem(
                    id: MediaIndexStore.stableID(remote: "testremote", path: path),
                    remote: "testremote", path: path, kind: .photo, size: 10,
                    captureDate: capture
                ),
                sourceID: source.id, mtime: nil, exifDone: true
            )
        }
        try await store.upsert([
            record("count/a.jpg", capture: date(2024, 1, 1)),
            record("count/b.jpg", capture: date(2023, 5, 2)),
            record("count/undated.jpg", capture: nil),
        ], generation: 1)

        let sections = try await store.sections(zoom: .month, filter: .all)
        let sum = sections.reduce(0) { $0 + $1.itemCount }
        let count = try await store.itemCount()
        XCTAssertEqual(count, 3)
        XCTAssertEqual(count, sum, "itemCount must equal the sections sum incl. the No Date bucket")
    }

    // MARK: - Kind classification

    func testKindClassification() {
        func entry(_ path: String, size: Int64 = 10) -> MediaSourceListingEntry {
            MediaSourceListingEntry(path: path, name: (path as NSString).lastPathComponent,
                                    size: size, modTime: nil)
        }
        let result = MediaIndexScanner.classify(entries: [
            entry("a/IMG_1.heic"), entry("a/IMG_1.mov"),          // Live pair → one .live
            entry("a/movie.mp4"), entry("a/movie.jpg"),           // poster pair → one .video
            entry("a/Screenshot 2024-06-15.png"),                 // screenshot
            entry("a/photo.dng"),                                 // raw
            entry("a/clip.mkv"),                                  // video
            entry("a/notes.txt"),                                 // ignored
            entry("a/IMG_1.json"), entry("a/meta.xmp"),           // sidecars
            entry("a/edit.aae"),                                  // ignored
        ])
        let kinds = Dictionary(uniqueKeysWithValues: result.media.map { ($0.entry.path, $0.kind) })
        XCTAssertEqual(kinds, [
            "a/IMG_1.heic": .live,
            "a/movie.mp4": .video,
            "a/Screenshot 2024-06-15.png": .screenshot,
            "a/photo.dng": .raw,
            "a/clip.mkv": .video,
        ])
        XCTAssertEqual(Set(result.sidecars.map(\.path)), ["a/IMG_1.json", "a/meta.xmp"])
    }

    // MARK: - Incremental scan

    /// In-memory listing double — records every ranged read so the tests
    /// can assert the scanner only fetches what actually changed.
    private final class FakeMediaListing: MediaSourceListing, @unchecked Sendable {
        private let lock = NSLock()
        private var _entries: [MediaSourceListingEntry] = []
        private var _fileData: [String: Data] = [:]
        private var _readPaths: [String] = []

        var entries: [MediaSourceListingEntry] {
            get { lock.lock(); defer { lock.unlock() }; return _entries }
            set { lock.lock(); defer { lock.unlock() }; _entries = newValue }
        }

        func setFile(_ path: String, data: Data) {
            lock.lock(); defer { lock.unlock() }
            _fileData[path] = data
        }

        var readPaths: [String] {
            lock.lock(); defer { lock.unlock() }; return _readPaths
        }

        func resetReads() {
            lock.lock(); defer { lock.unlock() }
            _readPaths = []
        }

        func listRecursive(remote: String, path: String) async throws -> [MediaSourceListingEntry] {
            entries
        }

        func readPrefix(remote: String, path: String, maxBytes: Int) async throws -> Data {
            let data = recordRead(path)
            return data.count > maxBytes ? data.prefix(maxBytes) : data
        }

        private func recordRead(_ path: String) -> Data {
            lock.lock(); defer { lock.unlock() }
            _readPaths.append(path)
            return _fileData[path] ?? Data()
        }
    }

    private func makeEXIFJPEG(
        dateOriginal: String, latitude: Double, longitude: Double,
        width: Int = 32, height: Int = 32
    ) throws -> Data {
        let image = makeImage(width: width, height: height) { x, y in UInt8((x * 8 + y) % 256) }
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: dateOriginal,
            ],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: abs(latitude),
                kCGImagePropertyGPSLatitudeRef: latitude < 0 ? "S" : "N",
                kCGImagePropertyGPSLongitude: abs(longitude),
                kCGImagePropertyGPSLongitudeRef: longitude < 0 ? "W" : "E",
            ],
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    func testIncrementalScanCursorLogic() async throws {
        let store = try makeStore()
        let listing = FakeMediaListing()
        let scanner = MediaIndexScanner(store: store, listing: listing, maxConcurrentReads: 2)
        let source = try await store.addSource(remote: "testremote", path: "src")

        func entry(_ path: String, size: Int64, mtime: Date) -> MediaSourceListingEntry {
            MediaSourceListingEntry(path: path, name: (path as NSString).lastPathComponent,
                                    size: size, modTime: mtime)
        }

        let mtime = date(2024, 6, 1)
        let jpegData = try makeEXIFJPEG(dateOriginal: "2024:06:15 14:30:00",
                                        latitude: 37.7749, longitude: -122.4194)
        let movieData = makeMovPrefix(creationUnix: date(2024, 5, 5).timeIntervalSince1970,
                                      timescale: 600, durationTicks: 6000)
        let sidecar = """
        {
          "originalFilename" : "IMG_001.jpg",
          "creationDate" : "2020-01-02T03:04:05Z",
          "isFavorite" : true,
          "mediaType" : "photo",
          "albums" : ["Trip"]
        }
        """

        listing.entries = [
            entry("src/IMG_001.jpg", size: Int64(jpegData.count), mtime: mtime),
            entry("src/IMG_001.json", size: Int64(sidecar.utf8.count), mtime: mtime),
            entry("src/Movie_01.mp4", size: Int64(movieData.count), mtime: mtime),
            entry("src/Screenshot 2024.png", size: 500, mtime: mtime),
            entry("src/IMG_002.heic", size: 900, mtime: mtime),
            entry("src/IMG_002.mov", size: 4000, mtime: mtime),
        ]
        listing.setFile("src/IMG_001.jpg", data: jpegData)
        listing.setFile("src/IMG_001.json", data: Data(sidecar.utf8))
        listing.setFile("src/Movie_01.mp4", data: movieData)
        listing.setFile("src/Screenshot 2024.png", data: Data([0x89, 0x50, 0x4E, 0x47]))
        listing.setFile("src/IMG_002.heic", data: Data([0x00, 0x01, 0x02]))

        // --- First scan: everything is new -------------------------------
        let first = try await scanner.scan(source: source)
        XCTAssertEqual(first.added, 4) // jpg, mp4, screenshot, live pair (mov folded in)
        XCTAssertEqual(first.updated, 0)
        XCTAssertEqual(first.unchanged, 0)
        XCTAssertEqual(first.removed, 0)
        XCTAssertEqual(first.sidecarsParsed, 1)

        let jpgID = MediaIndexStore.stableID(remote: "testremote", path: "src/IMG_001.jpg")
        let jpgLoaded = try await store.item(id: jpgID)
        let jpg = try XCTUnwrap(jpgLoaded)
        // Sidecar capture date wins over the JPEG's own EXIF date.
        XCTAssertEqual(jpg.captureDate!.timeIntervalSince1970,
                       ISO8601DateFormatter().date(from: "2020-01-02T03:04:05Z")!.timeIntervalSince1970,
                       accuracy: 1.0)
        XCTAssertTrue(jpg.favorite)
        // EXIF GPS survives (the sidecar had none).
        XCTAssertEqual(jpg.latitude!, 37.7749, accuracy: 0.001)
        XCTAssertEqual(jpg.longitude!, -122.4194, accuracy: 0.001)
        XCTAssertEqual(jpg.width, 32)

        let albums = try await store.albums()
        XCTAssertEqual(albums.map(\.title), ["Trip"])
        let tripMembers = try await store.items(inAlbum: albums[0].id)
        XCTAssertEqual(tripMembers.map(\.id), [jpgID])

        let movieID = MediaIndexStore.stableID(remote: "testremote", path: "src/Movie_01.mp4")
        let movieLoaded = try await store.item(id: movieID)
        let movie = try XCTUnwrap(movieLoaded)
        XCTAssertEqual(movie.kind, .video)
        XCTAssertEqual(movie.captureDate!.timeIntervalSince1970,
                       date(2024, 5, 5).timeIntervalSince1970, accuracy: 1.0)
        XCTAssertEqual(movie.duration!, 10.0, accuracy: 0.001)

        let liveID = MediaIndexStore.stableID(remote: "testremote", path: "src/IMG_002.heic")
        let liveItem = try await store.item(id: liveID)
        XCTAssertEqual(liveItem?.kind, .live)
        let shotID = MediaIndexStore.stableID(remote: "testremote", path: "src/Screenshot 2024.png")
        let shotItem = try await store.item(id: shotID)
        XCTAssertEqual(shotItem?.kind, .screenshot)
        // The Live pair's .mov must not be indexed as its own item.
        let movID = MediaIndexStore.stableID(remote: "testremote", path: "src/IMG_002.mov")
        let movItem = try await store.item(id: movID)
        XCTAssertNil(movItem)

        // --- Second scan: nothing changed → no reads, no writes ----------
        listing.resetReads()
        let second = try await scanner.scan(source: source)
        XCTAssertEqual(second.added, 0)
        XCTAssertEqual(second.updated, 0)
        XCTAssertEqual(second.unchanged, 4)
        XCTAssertEqual(second.removed, 0)
        XCTAssertEqual(second.sidecarsParsed, 0)
        XCTAssertTrue(listing.readPaths.isEmpty,
                      "unchanged files must not be re-fetched, got \(listing.readPaths)")

        // --- Third scan: one changed, one added, one removed --------------
        listing.resetReads()
        let laterMTime = date(2024, 7, 1)
        listing.entries = [
            entry("src/IMG_001.jpg", size: Int64(jpegData.count), mtime: mtime),
            entry("src/IMG_001.json", size: Int64(sidecar.utf8.count), mtime: mtime),
            entry("src/Movie_01.mp4", size: Int64(movieData.count) + 50, mtime: laterMTime), // changed
            entry("src/IMG_003.jpg", size: Int64(jpegData.count), mtime: laterMTime),        // added
            entry("src/IMG_002.heic", size: 900, mtime: mtime),
            entry("src/IMG_002.mov", size: 4000, mtime: mtime),
            // screenshot removed
        ]
        listing.setFile("src/IMG_003.jpg", data: jpegData)

        let third = try await scanner.scan(source: source)
        XCTAssertEqual(third.added, 1)
        XCTAssertEqual(third.updated, 1)
        XCTAssertEqual(third.unchanged, 2)
        XCTAssertEqual(third.removed, 1)
        let prunedShot = try await store.item(id: shotID)
        XCTAssertNil(prunedShot, "removed file must be pruned")
        let addedItem = try await store.item(
            id: MediaIndexStore.stableID(remote: "testremote", path: "src/IMG_003.jpg"))
        XCTAssertNotNil(addedItem)
        // Deep reads: only the changed movie + the new jpg (and no sidecar
        // re-read — it didn't change and IMG_001.jpg didn't either).
        XCTAssertEqual(Set(listing.readPaths), ["src/Movie_01.mp4", "src/IMG_003.jpg"])
    }

    // MARK: - Store-level cursor primitives

    func testCursorEntriesAndScanState() async throws {
        let store = try makeStore()
        let source = try await store.addSource(remote: "testremote", path: "cursor")
        let id = try await ingest(store, path: "cursor/a.jpg", capture: date(2024, 1, 1))
        // ingest() helper writes sourceID "test-source"; move it under the
        // real source by re-upserting.
        let record = MediaIndexIngestRecord(
            item: MediaIndexItem(id: id, remote: "testremote", path: "cursor/a.jpg",
                                 kind: .photo, size: 1000, captureDate: date(2024, 1, 1)),
            sourceID: source.id,
            mtime: date(2024, 1, 1),
            exifDone: true
        )
        try await store.upsert([record], generation: 3)

        let cursor = try await store.cursorEntries(sourceID: source.id)
        XCTAssertEqual(cursor.count, 1)
        let entry = try XCTUnwrap(cursor[id])
        XCTAssertEqual(entry.size, 1000)
        XCTAssertTrue(entry.exifDone)
        XCTAssertEqual(entry.mtime!.timeIntervalSince1970,
                       date(2024, 1, 1).timeIntervalSince1970, accuracy: 0.001)

        // scan_state round-trip incl. encrypted cursor JSON.
        let emptyState = try await store.scanState(sourceID: source.id)
        XCTAssertNil(emptyState)
        let payload = Data(#"{"sidecars":{}}"#.utf8)
        try await store.setScanState(sourceID: source.id, generation: 3,
                                     lastScan: date(2024, 1, 2), cursorJSON: payload)
        let stateLoaded = try await store.scanState(sourceID: source.id)
        let state = try XCTUnwrap(stateLoaded)
        XCTAssertEqual(state.generation, 3)
        let cursorJSON = try await store.cursorJSON(sourceID: source.id)
        XCTAssertEqual(cursorJSON, payload)

        // deleteItems removes by id, and only the ids named. (This replaced
        // the touchGeneration + pruneItems generation sweep — the scanner now
        // diffs the cursor against the listing in memory and passes the exact
        // vanished ids.)
        let deletedNone = try await store.deleteItems(ids: [])
        XCTAssertEqual(deletedNone, 0)
        let survivor = try await store.item(id: id)
        XCTAssertNotNil(survivor)

        let deletedOther = try await store.deleteItems(ids: ["some-other-id"])
        XCTAssertEqual(deletedOther, 0)
        let stillThere = try await store.item(id: id)
        XCTAssertNotNil(stillThere)

        let deleted = try await store.deleteItems(ids: [id])
        XCTAssertEqual(deleted, 1)
        let gone = try await store.item(id: id)
        XCTAssertNil(gone)
    }

    // MARK: - Timezone conventions across the capture ladder

    /// Zone-less stamps are LOCAL WALL TIME; zoned/epoch stamps are exact
    /// instants; mvhd is UTC by spec. Every tier must agree — see the
    /// TIMEZONE CONVENTION block on `MediaIndexEXIF`.
    func testCaptureDateTimezoneConventions() throws {
        // 1) Zone-less EXIF → wall clock in the device zone.
        let exif = try XCTUnwrap(MediaIndexEXIF.exifDate("2021:02:03 04:05:06"))
        let local = Calendar(identifier: .gregorian) // .current zone
        let comps = local.dateComponents([.year, .month, .day, .hour, .minute, .second], from: exif)
        XCTAssertEqual([comps.year, comps.month, comps.day, comps.hour, comps.minute, comps.second],
                       [2021, 2, 3, 4, 5, 6])

        // 2) OffsetTime-paired EXIF → the exact instant; the original wall
        //    time reads back when viewed in that same +02:00 zone.
        let zoned = try XCTUnwrap(MediaIndexEXIF.exifDate("2021:02:03 04:05:06", offset: "+02:00"))
        XCTAssertEqual(zoned, ISO8601DateFormatter().date(from: "2021-02-03T04:05:06+02:00"))
        var plusTwo = Calendar(identifier: .gregorian)
        plusTwo.timeZone = TimeZone(secondsFromGMT: 7200)!
        XCTAssertEqual(plusTwo.component(.hour, from: zoned), 4)

        // 3) Filename timestamps → local wall time. The SAME name parses to
        //    DIFFERENT instants in different zones but the SAME wall clock
        //    in each — proving no hidden UTC pin.
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        let denver = TimeZone(identifier: "America/Denver")!
        let now = date(2026, 7, 9)
        let inTokyo = try XCTUnwrap(MediaIndexFilenameDate.date(
            from: "IMG_20230412_123456.jpg", timeZone: tokyo, now: now))
        let inDenver = try XCTUnwrap(MediaIndexFilenameDate.date(
            from: "IMG_20230412_123456.jpg", timeZone: denver, now: now))
        XCTAssertNotEqual(inTokyo, inDenver)
        XCTAssertEqual(inDenver.timeIntervalSince(inTokyo),
                       Double(tokyo.secondsFromGMT(for: inTokyo) - denver.secondsFromGMT(for: inDenver)),
                       accuracy: 1.0)
        var tokyoCal = Calendar(identifier: .gregorian); tokyoCal.timeZone = tokyo
        var denverCal = Calendar(identifier: .gregorian); denverCal.timeZone = denver
        XCTAssertEqual(tokyoCal.component(.hour, from: inTokyo), 12)
        XCTAssertEqual(denverCal.component(.hour, from: inDenver), 12)

        //    …but epoch tokens are ABSOLUTE: identical instants in any zone.
        XCTAssertEqual(MediaIndexFilenameDate.date(from: "1681303496.jpg", timeZone: tokyo, now: now),
                       Date(timeIntervalSince1970: 1_681_303_496))
        XCTAssertEqual(MediaIndexFilenameDate.date(from: "1681303496.jpg", timeZone: denver, now: now),
                       Date(timeIntervalSince1970: 1_681_303_496))

        // 4) mvhd is UTC by spec: a fixture built from a known UTC instant
        //    round-trips exactly — no local-zone offset creeps in on either
        //    side (builder adds the 1904 constant, parser subtracts it).
        let utcInstant = ISO8601DateFormatter().date(from: "2024-06-15T12:00:00Z")!
        let mov = makeMovPrefix(creationUnix: utcInstant.timeIntervalSince1970,
                                timescale: 600, durationTicks: 600)
        let parsed = try XCTUnwrap(MediaIndexMovParser.parse(prefix: mov))
        XCTAssertEqual(parsed.creationDate!.timeIntervalSince1970,
                       utcInstant.timeIntervalSince1970, accuracy: 1.0)

        //    com.apple.quicktime.creationdate carries an ISO offset → exact
        //    instant (already covered by testQuickTimeMetadataCreationDate).

        // 5) Sidecar consistency: a zone-less XMP DateTimeOriginal must agree
        //    with the EXIF tier's reading of the same wall time — both local.
        XCTAssertEqual(AppleSidecarIngestion.parseXMPDate("2021-02-03T04:05:06"), exif)
        XCTAssertEqual(AppleSidecarIngestion.parseXMPDate("2021:02:03 04:05:06"), exif)
        //    Zoned sidecar dates stay exact instants.
        XCTAssertEqual(AppleSidecarIngestion.parseXMPDate("2021-02-03T04:05:06+02:00"), zoned)
    }

    // MARK: - Timelapse grouping (detection kernel)

    private func tlFrames(
        _ count: Int, start: Date, interval: TimeInterval,
        folder: String = "flight", prefix: String = "DJI_", ext: String = "jpg",
        width: Int? = 4000, height: Int? = 3000, camera: String? = "DJI Mavic 3",
        firstIndex: Int = 1
    ) -> [MediaIndexTimelapseGrouper.Frame] {
        (0..<count).map { i in
            let name = prefix + String(format: "%04d", firstIndex + i) + "." + ext
            let path = folder + "/" + name
            return MediaIndexTimelapseGrouper.Frame(
                id: MediaIndexStore.stableID(remote: "testremote", path: path),
                path: path,
                captureDate: start.addingTimeInterval(Double(i) * interval),
                width: width, height: height, camera: camera
            )
        }
    }

    func testTimelapseIntervalRegularity() {
        let start = date(2024, 6, 15, 6)

        // Fixed 5s interval → one run with every frame.
        let fixed = MediaIndexTimelapseGrouper.detectRuns(frames: tlFrames(25, start: start, interval: 5))
        XCTAssertEqual(fixed.count, 1)
        XCTAssertEqual(fixed[0].frames.count, 25)
        XCTAssertEqual(fixed[0].startDate, start)

        // Whole-second EXIF jitter around a 5s cadence (4s/6s alternating)
        // stays within the tolerance window → still one run.
        var jittered = tlFrames(25, start: start, interval: 5)
        for i in jittered.indices where i % 2 == 1 {
            jittered[i].captureDate = jittered[i].captureDate.addingTimeInterval(1)
        }
        XCTAssertEqual(MediaIndexTimelapseGrouper.detectRuns(frames: jittered).count, 1)

        // Ordinary shooting: irregular gaps must NOT group.
        var walkDate = start
        var irregular: [MediaIndexTimelapseGrouper.Frame] = []
        let gaps: [TimeInterval] = [3, 47, 9, 110, 15, 6, 200, 31, 4, 75]
        for i in 0..<30 {
            irregular.append(tlFrames(1, start: walkDate, interval: 0, firstIndex: i + 1)[0])
            walkDate = walkDate.addingTimeInterval(gaps[i % gaps.count])
        }
        XCTAssertTrue(MediaIndexTimelapseGrouper.detectRuns(frames: irregular).isEmpty,
                      "irregular spacing must never form a timelapse run")

        // Regular but SLOW (90s median > 60s cap) → rejected.
        let slow = MediaIndexTimelapseGrouper.detectRuns(frames: tlFrames(25, start: start, interval: 90))
        XCTAssertTrue(slow.isEmpty, "median interval above 60s is not a timelapse")

        // Two sessions separated by an hour split into two runs.
        let morning = tlFrames(22, start: start, interval: 5)
        let evening = tlFrames(23, start: start.addingTimeInterval(3600 * 4), interval: 5, firstIndex: 100)
        let sessions = MediaIndexTimelapseGrouper.detectRuns(frames: morning + evening)
        XCTAssertEqual(sessions.map(\.frames.count), [22, 23])
    }

    func testTimelapseFrameThreshold() {
        let start = date(2024, 6, 15, 6)
        XCTAssertTrue(MediaIndexTimelapseGrouper.detectRuns(frames: tlFrames(19, start: start, interval: 5)).isEmpty,
                      "19 frames is below the >= 20 threshold")
        XCTAssertEqual(MediaIndexTimelapseGrouper.detectRuns(frames: tlFrames(20, start: start, interval: 5)).count, 1)
    }

    func testTimelapseGroupSplits() {
        let start = date(2024, 6, 15, 6)

        // Two cameras interleaved in one folder: each groups separately.
        let camA = tlFrames(20, start: start, interval: 5, camera: "DJI Mavic 3")
        let camB = tlFrames(20, start: start.addingTimeInterval(2), interval: 5,
                            prefix: "GOPRO_", camera: "GoPro HERO12", firstIndex: 1)
        let byCamera = MediaIndexTimelapseGrouper.detectRuns(frames: camA + camB)
        XCTAssertEqual(byCamera.count, 2)
        XCTAssertTrue(byCamera.allSatisfy { $0.frames.count == 20 })

        // Same camera, different pixel dimensions → separate groups.
        let big = tlFrames(20, start: start, interval: 5, width: 4000, height: 3000)
        let small = tlFrames(20, start: start.addingTimeInterval(2), interval: 5,
                             width: 1920, height: 1080, firstIndex: 200)
        XCTAssertEqual(MediaIndexTimelapseGrouper.detectRuns(frames: big + small).count, 2)

        // No camera EXIF: the file-name stem PATTERN must match instead.
        let dji = tlFrames(20, start: start, interval: 5, camera: nil)
        let img = tlFrames(20, start: start.addingTimeInterval(2), interval: 5,
                           prefix: "IMG_", camera: nil, firstIndex: 1)
        let byStem = MediaIndexTimelapseGrouper.detectRuns(frames: dji + img)
        XCTAssertEqual(byStem.count, 2, "nil-camera frames group by stem pattern")
        // …and 10+10 mixed stems never reach the 20-frame threshold.
        let mixed = MediaIndexTimelapseGrouper.detectRuns(
            frames: tlFrames(10, start: start, interval: 5, camera: nil)
                + tlFrames(10, start: start.addingTimeInterval(2), interval: 5,
                           prefix: "XYZ_", camera: nil, firstIndex: 1))
        XCTAssertTrue(mixed.isEmpty)
    }

    // MARK: - Timelapse rebuild vs suspension (0xdead10cc)

    /// Answers `false` for the first `allowed` checks, then `true`: the app
    /// leaving the foreground part-way through a write.
    private final class SuspendsAfter: @unchecked Sendable {
        private let lock = NSLock()
        private let allowed: Int
        private var checks = 0
        init(_ allowed: Int) { self.allowed = allowed }
        func stop() -> Bool {
            lock.lock(); defer { lock.unlock() }
            checks += 1
            return checks > allowed
        }
    }

    /// The 1265 crash: killed inside the rebuild's INSERT loop. The rebuild is
    /// one transaction, so it must notice suspension INSIDE it, give the write
    /// lock up at once, and leave the previous albums exactly as they were.
    func testTimelapseRebuildRollsBackWhenSuspensionLandsMidTransaction() async throws {
        let store = try makeStore()
        let start = date(2024, 6, 15, 6)
        func addFrames(_ range: ClosedRange<Int>) async throws {
            for i in range {
                try await ingest(store, path: "flight/" + String(format: "DJI_%04d.JPG", i),
                                 capture: start.addingTimeInterval(Double(i - 1) * 10),
                                 width: 4000, height: 3000, camera: "DJI Mavic 3")
            }
        }
        try await addFrames(1...22)
        try await store.rebuildTimelapseAlbums(sourceID: "test-source")
        try await addFrames(23...25)

        // Foreground at the pre-check, backgrounded a few frames into the write.
        let gate = SuspendsAfter(5)
        let made = try await store.rebuildTimelapseAlbums(sourceID: "test-source",
                                                          shouldStop: { gate.stop() })
        XCTAssertEqual(made, 0, "a rebuild cut short materialized nothing")
        var albums = try await store.albums().filter { $0.origin == .timelapse }
        XCTAssertEqual(albums.map(\.itemCount), [22], "the previous album must survive intact")
        XCTAssertEqual(albums.first?.title, "Timelapse — June 15, 2024 (22 frames)")

        // Nothing is left half-open, and the next foreground pass finishes the job.
        try await store.rebuildTimelapseAlbums(sourceID: "test-source")
        albums = try await store.albums().filter { $0.origin == .timelapse }
        XCTAssertEqual(albums.map(\.itemCount), [25])
    }

    // MARK: - Timelapse album materialization (store)

    func testTimelapseAlbumMaterializationAndIdempotency() async throws {
        let store = try makeStore()
        let start = date(2024, 6, 15, 6)
        func framePath(_ i: Int) -> String { "flight/" + String(format: "DJI_%04d.JPG", i) }

        // 22 regular frames + 2 bystanders that must never join.
        for i in 1...22 {
            try await ingest(store, path: framePath(i),
                             capture: start.addingTimeInterval(Double(i - 1) * 10),
                             width: 4000, height: 3000, camera: "DJI Mavic 3")
        }
        try await ingest(store, path: "flight/DJI_9999.JPG", capture: date(2024, 6, 16),
                         width: 4000, height: 3000, camera: "DJI Mavic 3")
        try await ingest(store, path: "unrelated/IMG_0001.jpg", capture: date(2024, 6, 15, 7))

        let made = try await store.rebuildTimelapseAlbums(sourceID: "test-source")
        XCTAssertEqual(made, 1)
        var albums = try await store.albums().filter { $0.origin == .timelapse }
        XCTAssertEqual(albums.count, 1)
        XCTAssertEqual(albums[0].itemCount, 22)
        XCTAssertEqual(albums[0].title, "Timelapse — June 15, 2024 (22 frames)")
        let albumID = albums[0].id
        XCTAssertEqual(albumID, MediaIndexTimelapseGrouper.albumID(
            remote: "testremote", folder: "flight",
            firstFrameID: MediaIndexStore.stableID(remote: "testremote", path: framePath(1))))

        // Idempotent: a second rebuild neither duplicates nor re-titles.
        try await store.rebuildTimelapseAlbums(sourceID: "test-source")
        albums = try await store.albums().filter { $0.origin == .timelapse }
        XCTAssertEqual(albums.map(\.id), [albumID])
        XCTAssertEqual(albums[0].itemCount, 22)

        // A grown run (3 frames appended at the tail) EXTENDS the same album
        // — the id keys off the FIRST frame — and refreshes the title count.
        for i in 23...25 {
            try await ingest(store, path: framePath(i),
                             capture: start.addingTimeInterval(Double(i - 1) * 10),
                             width: 4000, height: 3000, camera: "DJI Mavic 3")
        }
        try await store.rebuildTimelapseAlbums(sourceID: "test-source")
        albums = try await store.albums().filter { $0.origin == .timelapse }
        XCTAssertEqual(albums.map(\.id), [albumID])
        XCTAssertEqual(albums[0].itemCount, 25)
        XCTAssertEqual(albums[0].title, "Timelapse — June 15, 2024 (25 frames)")
        let members = try await store.items(inAlbum: albumID)
        XCTAssertEqual(members.count, 25)
        XCTAssertFalse(members.contains { $0.path.hasSuffix("DJI_9999.JPG") })
        XCTAssertFalse(members.contains { $0.path.contains("unrelated") })

        // Frames are PRESERVED in the timeline (albums are additive views).
        let june = try await store.items(inSection: "month:2024-06", filter: .all)
        XCTAssertEqual(june.count, 27)

        // Album title feeds member search text.
        let viaSearch = try await store.items(inSection: "year:2024",
                                              filter: MediaFilter(searchText: "timelapse"))
        XCTAssertEqual(viaSearch.count, 25)

        // Clear path: when detection no longer yields the run (threshold
        // raised), the stale album vanishes and search text is scrubbed.
        let cleared = try await store.rebuildTimelapseAlbums(sourceID: "test-source", minFrames: 50)
        XCTAssertEqual(cleared, 0)
        let after = try await store.albums().filter { $0.origin == .timelapse }
        XCTAssertTrue(after.isEmpty)
        let searchAfter = try await store.items(inSection: "year:2024",
                                                filter: MediaFilter(searchText: "timelapse"))
        XCTAssertTrue(searchAfter.isEmpty, "cleared membership must leave no FTS residue")

        // Timelapse membership never publishes in slices (origin is unknown
        // to old builds; every device re-derives locally instead).
        try await store.rebuildTimelapseAlbums(sourceID: "test-source")
        let slice = try await store.exportSlice(sourceID: "test-source")
        XCTAssertFalse(slice.items.flatMap(\.albums).contains { $0.origin == "timelapse" })
    }

    func testScannerBuildsTimelapseAlbums() async throws {
        let store = try makeStore()
        let listing = FakeMediaListing()
        let scanner = MediaIndexScanner(store: store, listing: listing, maxConcurrentReads: 2)
        let source = try await store.addSource(remote: "testremote", path: "src")
        let mtime = date(2024, 6, 1)

        // 20 drone frames, EXIF dates 5s apart (camera EXIF absent → the
        // stem-pattern grouping carries it), plus one unrelated photo.
        var entries: [MediaSourceListingEntry] = []
        for i in 1...20 {
            let name = String(format: "DJI_%04d.JPG", i)
            let seconds = (i - 1) * 5
            let stamp = String(format: "2023:05:01 06:%02d:%02d", seconds / 60, seconds % 60)
            let jpeg = try makeEXIFJPEG(dateOriginal: stamp, latitude: 1, longitude: 2)
            entries.append(MediaSourceListingEntry(
                path: "src/\(name)", name: name, size: Int64(jpeg.count) + Int64(i), modTime: mtime))
            listing.setFile("src/\(name)", data: jpeg)
        }
        let bystander = try makeEXIFJPEG(dateOriginal: "2023:05:01 09:00:00", latitude: 1, longitude: 2)
        entries.append(MediaSourceListingEntry(
            path: "src/vacation.jpg", name: "vacation.jpg",
            size: Int64(bystander.count), modTime: mtime))
        listing.setFile("src/vacation.jpg", data: bystander)
        listing.entries = entries

        try await scanner.scan(source: source)
        var albums = try await store.albums().filter { $0.origin == .timelapse }
        XCTAssertEqual(albums.count, 1)
        XCTAssertEqual(albums[0].itemCount, 20)
        let albumID = albums[0].id

        // Incremental rescan (nothing changed) and a deep rescan both leave
        // exactly one album with a stable id.
        try await scanner.scan(source: source)
        try await scanner.scan(source: source, deepRescan: true)
        albums = try await store.albums().filter { $0.origin == .timelapse }
        XCTAssertEqual(albums.map(\.id), [albumID])
        XCTAssertEqual(albums[0].itemCount, 20)
        let members = try await store.items(inAlbum: albumID)
        XCTAssertFalse(members.contains { $0.path.hasSuffix("vacation.jpg") })
    }

    // MARK: - 360 detection (videos, extensions, Insta360 export names)

    func testSphericalVideoMarkers() throws {
        let creation = date(2024, 6, 15).timeIntervalSince1970

        // Spherical Video V2 boxes inside moov promote.
        for fourcc in ["sv3d", "st3d"] {
            let data = makeMovPrefix(creationUnix: creation, timescale: 600, durationTicks: 3000,
                                     extraMoovBoxes: [(fourcc, [0, 0, 0, 0])])
            XCTAssertTrue(MediaIndexScanner.sphericalVideoMarker(in: data), fourcc)
            let patch = MediaIndexScanner.deepPatch(for: .video, data: data, path: "a/clip.mp4")
            XCTAssertEqual(patch.kind, .pano360, fourcc)
            // The video branch still parses dates/durations alongside.
            XCTAssertEqual(patch.duration ?? 0, 5.0, accuracy: 0.001)
            XCTAssertEqual(patch.captureDate!.timeIntervalSince1970, creation, accuracy: 1.0)
        }

        // Spherical V1 XML in a moov uuid box promotes.
        let v1XML = Array("""
        <?xml version="1.0"?><rdf:SphericalVideo><GSpherical:Spherical>true</GSpherical:Spherical>\
        <GSpherical:ProjectionType>equirectangular</GSpherical:ProjectionType></rdf:SphericalVideo>
        """.utf8)
        let v1 = makeMovPrefix(creationUnix: creation, timescale: 600, durationTicks: 3000,
                               extraMoovBoxes: [("uuid", v1XML)])
        XCTAssertTrue(MediaIndexScanner.sphericalVideoMarker(in: v1))
        XCTAssertEqual(MediaIndexScanner.deepPatch(for: .video, data: v1, path: "a/clip.mp4").kind, .pano360)

        // Plain video: no markers → no promotion (and a prior false-positive
        // DEMOTES on deep rescan because the cheap pass reset the kind).
        let plain = makeMovPrefix(creationUnix: creation, timescale: 600, durationTicks: 3000)
        XCTAssertFalse(MediaIndexScanner.sphericalVideoMarker(in: plain))
        XCTAssertNil(MediaIndexScanner.deepPatch(for: .video, data: plain, path: "a/clip.mp4").kind)

        // Marker bytes OUTSIDE moov (mdat noise) must NOT promote.
        let noisy = makeMovPrefix(creationUnix: creation, timescale: 600, durationTicks: 3000,
                                  trailing: Array("mdat sv3d st3d equirectangular".utf8))
        XCTAssertFalse(MediaIndexScanner.sphericalVideoMarker(in: noisy))

        // Tail-moov prefix (no moov visible) → undetectable, stays video.
        XCTAssertFalse(MediaIndexScanner.sphericalVideoMarker(in: Data("mdat sv3d".utf8)))

        // Promoted 360 VIDEOS route through the moov parser (dates/duration
        // used to be lost to the EXIF branch for .insv/.360 items).
        let promoted = MediaIndexScanner.deepPatch(for: .pano360, data: plain, path: "a/clip.insv")
        XCTAssertEqual(promoted.duration ?? 0, 5.0, accuracy: 0.001)
        XCTAssertEqual(promoted.captureDate!.timeIntervalSince1970, creation, accuracy: 1.0)
    }

    func testPano360ExtensionsAndInsta360Names() throws {
        func entry(_ path: String) -> MediaSourceListingEntry {
            MediaSourceListingEntry(path: path, name: (path as NSString).lastPathComponent,
                                    size: 10, modTime: nil)
        }
        // GoPro MAX .360 and Insta360 containers classify as 360 cheaply.
        let result = MediaIndexScanner.classify(entries: [
            entry("a/GS010023.360"), entry("a/VID_20230412_123456.insv"), entry("a/still.insp"),
        ])
        XCTAssertTrue(result.media.allSatisfy { $0.kind == .pano360 })
        XCTAssertEqual(result.media.count, 3)

        // Insta360 EXPORT stem: full shape only.
        for accepted in ["x/IMG_20230412_123456_00_118.jpg",
                         "x/VID_20230412_123456_00_004.mp4",
                         "x/img_20230412_123456_00_1.dng"] {
            XCTAssertTrue(MediaIndexScanner.insta360ExportNameHint(path: accepted), accepted)
        }
        for rejected in ["x/IMG_20230101_120000.jpg",          // plain Android naming
                         "x/IMG_20230412_123456_01_118.jpg",   // wrong sequence marker
                         "x/VID_1234_00_004.mp4",              // timestamp shape missing
                         "x/MY_IMG_20230412_123456_00_118.jpg" // anchored at stem start
        ] {
            XCTAssertFalse(MediaIndexScanner.insta360ExportNameHint(path: rejected), rejected)
        }

        // Deep pass, stills: 2:1 dimensions promote; non-2:1 stays photo;
        // unreadable prefix (unknown dims) promotes on the name alone.
        let equirect = try makeEXIFJPEG(dateOriginal: "2023:04:12 12:34:56",
                                        latitude: 1, longitude: 2, width: 64, height: 32)
        XCTAssertEqual(MediaIndexScanner.deepPatch(
            for: .photo, data: equirect, path: "x/IMG_20230412_123456_00_118.jpg").kind, .pano360)
        let squarish = try makeEXIFJPEG(dateOriginal: "2023:04:12 12:34:56",
                                        latitude: 1, longitude: 2, width: 32, height: 24)
        XCTAssertNil(MediaIndexScanner.deepPatch(
            for: .photo, data: squarish, path: "x/IMG_20230412_123456_00_118.jpg").kind)
        XCTAssertEqual(MediaIndexScanner.deepPatch(
            for: .photo, data: Data([0x00, 0x01]), path: "x/IMG_20230412_123456_00_118.jpg").kind, .pano360)
        // The name alone must NOT promote a generic camera file.
        XCTAssertNil(MediaIndexScanner.deepPatch(
            for: .photo, data: Data([0x00, 0x01]), path: "x/IMG_20230412_123456.jpg").kind)

        // Deep pass, videos: export name promotes (video dims are never
        // parsed), regular names don't.
        let plainMov = makeMovPrefix(creationUnix: date(2024, 1, 1).timeIntervalSince1970,
                                     timescale: 600, durationTicks: 600)
        XCTAssertEqual(MediaIndexScanner.deepPatch(
            for: .video, data: plainMov, path: "x/VID_20230412_123456_00_004.mp4").kind, .pano360)
        XCTAssertNil(MediaIndexScanner.deepPatch(
            for: .video, data: plainMov, path: "x/VID_20230412_123456.mp4").kind)
    }

    func testReclassifyPano360NewRules() async throws {
        let store = try makeStore()
        // Insta360 export video (no dims) → promotes.
        let vid = try await ingest(store, path: "v/VID_20230412_123456_00_004.mp4",
                                   kind: .video, capture: date(2023, 4, 12))
        // Insta360 export still with 2:1 dims → promotes.
        let flat = try await ingest(store, path: "v/IMG_20230412_123456_00_118.jpg",
                                    capture: date(2023, 4, 12), width: 6080, height: 3040)
        // Same name shape but 4:3 dims → precision gate holds.
        let reframed = try await ingest(store, path: "v/IMG_20230412_123457_00_119.jpg",
                                        capture: date(2023, 4, 12), width: 4000, height: 3000)
        // Insta360 export DNG (raw, no dims) → promotes via the export rule.
        let dng = try await ingest(store, path: "v/IMG_20230412_123458_00_120.dng",
                                   kind: .raw, capture: date(2023, 4, 12))
        // Ordinary raw stays raw.
        let plainRaw = try await ingest(store, path: "v/DSC04858.dng", kind: .raw,
                                        capture: date(2023, 4, 12))
        // GoPro MAX .360 stored as video by an older build → extension hint.
        let gopro = try await ingest(store, path: "v/GS010023.360", kind: .video,
                                     capture: date(2023, 4, 12))

        let promoted = try await store.reclassifyPano360()
        XCTAssertEqual(promoted, 4)
        for (id, expected) in [vid: MediaIndexItem.Kind.pano360,
                               flat: .pano360,
                               reframed: .photo,
                               dng: .pano360,
                               plainRaw: .raw,
                               gopro: .pano360] {
            let item = try await store.item(id: id)
            XCTAssertEqual(item?.kind, expected, item?.path ?? id)
        }
    }

    /// End-to-end demotion/promotion through a deep rescan: the cheap pass
    /// resets the kind from the listing and the deep pass re-promotes ONLY
    /// on markers — so a video mislabeled 360 by an older build corrects
    /// itself, and a genuine spherical video promotes, in the same Rescan.
    func testDeepRescan360VideoRepair() async throws {
        let store = try makeStore()
        let listing = FakeMediaListing()
        let scanner = MediaIndexScanner(store: store, listing: listing, maxConcurrentReads: 2)
        let source = try await store.addSource(remote: "testremote", path: "src")
        let mtime = date(2024, 6, 1)
        let creation = date(2024, 5, 5).timeIntervalSince1970

        let plainMov = makeMovPrefix(creationUnix: creation, timescale: 600, durationTicks: 3000)
        let sphericalMov = makeMovPrefix(creationUnix: creation, timescale: 600, durationTicks: 3000,
                                         extraMoovBoxes: [("sv3d", [0, 0, 0, 0])])
        listing.entries = [
            MediaSourceListingEntry(path: "src/holiday.mp4", name: "holiday.mp4",
                                    size: Int64(plainMov.count), modTime: mtime),
            MediaSourceListingEntry(path: "src/sphere.mp4", name: "sphere.mp4",
                                    size: Int64(sphericalMov.count), modTime: mtime),
        ]
        listing.setFile("src/holiday.mp4", data: plainMov)
        listing.setFile("src/sphere.mp4", data: sphericalMov)

        // Seed the plain video as a FALSE-POSITIVE pano360 from an older
        // build (exif_done so incremental scans would skip it).
        let holidayID = MediaIndexStore.stableID(remote: "testremote", path: "src/holiday.mp4")
        try await store.upsert([MediaIndexIngestRecord(
            item: MediaIndexItem(id: holidayID, remote: "testremote", path: "src/holiday.mp4",
                                 kind: .pano360, size: Int64(plainMov.count)),
            sourceID: source.id, mtime: mtime, exifDone: true
        )], generation: 1)

        try await scanner.scan(source: source, deepRescan: true)

        let holiday = try await store.item(id: holidayID)
        XCTAssertEqual(holiday?.kind, .video, "false positive must DEMOTE on deep rescan")
        let sphere = try await store.item(
            id: MediaIndexStore.stableID(remote: "testremote", path: "src/sphere.mp4"))
        XCTAssertEqual(sphere?.kind, .pano360, "sv3d marker must promote")
        XCTAssertEqual(sphere?.duration ?? 0, 5.0, accuracy: 0.001)
    }

    // MARK: - Thumbnail render-generation salt

    func testThumbnailMirrorGenerationSalt() async throws {
        let dir = tempDir.appendingPathComponent("mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Plant pre-fix artifacts: the unsalted original name and an older
        // generation. Both are sideways-thumb suspects and must be orphaned.
        let legacy = dir.appendingPathComponent("abc123.jpg.enc")
        try Data([1, 2, 3]).write(to: legacy)
        let oldGeneration = dir.appendingPathComponent("abc123@g1.jpg.enc")
        try Data([4, 5, 6]).write(to: oldGeneration)

        let mirror = RemoteThumbnailMirror(directory: dir, crypto: RemoteCacheCrypto(key: SymmetricKey(size: .bits256)))

        // Stale names are invisible (miss ⇒ regeneration) …
        let miss = await mirror.jpeg(stableID: "abc123")
        XCTAssertNil(miss)
        let missHas = await mirror.has(stableID: "abc123")
        XCTAssertFalse(missHas)
        // … and the first access sweeps them off disk.
        //
        // The sweep is a DETACHED task by design — doing it synchronously
        // froze Apple TV for minutes on the g2→g3 bump — so this must wait for
        // it rather than assert instantly. Asserting straight after the access
        // is a race that only passes when the machine is idle.
        try await waitUntil("legacy artifacts swept") {
            !FileManager.default.fileExists(atPath: legacy.path)
                && !FileManager.default.fileExists(atPath: oldGeneration.path)
        }

        // Round-trip under the salted current-generation name.
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01])
        await mirror.store(jpeg: jpeg, stableID: "abc123")
        let hit = await mirror.jpeg(stableID: "abc123")
        XCTAssertEqual(hit, jpeg)
        let saltedName = "abc123@g\(RemoteThumbnailMirror.thumbGeneration).jpg.enc"
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(saltedName).path))
        XCTAssertEqual(RemoteThumbnailMirror.entryName("abc123"), saltedName)

        // The remote layer shares the same generation constant through its
        // single name builder (publish, GC expectations, pull fetches).
        XCTAssertEqual(RemoteSliceCache.thumbFileName("abc123"),
                       "abc123@g\(RemoteThumbnailMirror.thumbGeneration).jpg")
    }
}
