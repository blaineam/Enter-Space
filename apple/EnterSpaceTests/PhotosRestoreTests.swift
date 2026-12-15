//
//  PhotosRestoreTests.swift
//  EnterSpaceTests
//
//  Restore to Photos + backup format 2.
//
//  Pure tests (every platform): the sidecar reader, the resolver that puts an
//  asset's files back together from a folder listing (format-2 manifest, the
//  Photos Backup layout, and Apple's own export naming), the scanner folding
//  those companions into one timeline item, the `.pbsdb` migration table, and
//  which album names a restore recreates.
//
//  PhotoKit tests (iOS Simulator only — never run against a Mac's real Photos
//  library). They never DELETE from the library: every PhotoKit delete puts
//  up a confirmation alert nothing can tap during a test run. The Soren
//  suite erases its dedicated simulator before each run instead. a generated Live Photo pair really becomes ONE Live Photo, a
//  mismatched pair falls back to a still with a warning, an edit comes back as
//  an edit, and the duplicate check then finds what was restored. Grant the
//  test host Photos access first:
//    xcrun simctl privacy booted grant photos com.blainemiller.ReSpace
//

import XCTest
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
@testable import EnterSpace
#if os(iOS)
import Photos
#endif

final class PhotosRestoreTests: XCTestCase {

    private typealias File = PhotosAssetBundleResolver.ListingFile

    // MARK: - Sidecar

    func testFormatOneSidecarParsesWithoutManifest() throws {
        let json = """
        {"localIdentifier":"ABC/L0/001","originalFilename":"IMG_0001.HEIC",
         "creationDate":"2024-06-15T10:20:30Z","isFavorite":true,"mediaType":"photo",
         "albums":["Trips","Favorites"],"location":{"latitude":1.5,"longitude":-2.25},
         "pixelWidth":4032,"pixelHeight":3024,"hasAdjustments":false,"representsBurst":false,
         "expectedFileSize":123}
        """
        let sidecar = try XCTUnwrap(PhotosBackupSidecar.parse(Data(json.utf8)))
        XCTAssertEqual(sidecar.formatVersion, 1)
        XCTAssertEqual(sidecar.localIdentifier, "ABC/L0/001")
        XCTAssertEqual(sidecar.isFavorite, true)
        XCTAssertEqual(sidecar.albums, ["Trips", "Favorites"])
        XCTAssertEqual(sidecar.latitude, 1.5)
        XCTAssertEqual(sidecar.pixelWidth, 4032)
        XCTAssertNotNil(sidecar.creationDate)
        XCTAssertTrue(sidecar.resources.isEmpty)
        XCTAssertNil(sidecar.cloudIdentifier)
    }

    func testFormatTwoSidecarRoundTripsFromTheBackupWriter() throws {
        var metadata = PhotoMetadata(
            localIdentifier: "ABC/L0/001", originalFilename: "IMG_0001.HEIC",
            creationDate: Date(timeIntervalSince1970: 1_718_446_830), modificationDate: nil,
            isFavorite: false, mediaType: "photo", albums: ["Italy", "Live Photos"],
            location: nil, pixelWidth: 10, pixelHeight: 20, duration: nil,
            hasAdjustments: true, burstIdentifier: nil, representsBurst: false,
            expectedFileSize: 99)
        metadata.formatVersion = 2
        metadata.cloudIdentifier = "CLOUD-1"
        metadata.isHidden = true
        metadata.mediaSubtypes = ["photoLive"]
        metadata.albumPaths = [["Trips", "2024", "Italy"]]
        metadata.resources = [
            .init(role: .photo, filename: "IMG_0001.HEIC", originalFilename: "IMG_0001.HEIC", fileSize: 99),
            .init(role: .pairedVideo, filename: "IMG_0001.MOV", originalFilename: "IMG_0001.MOV", fileSize: 50),
            .init(role: .fullSizePhoto, filename: "IMG_0001 Edits/FullSizeRender.HEIC"),
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let sidecar = try XCTUnwrap(PhotosBackupSidecar.parse(try encoder.encode(metadata)))

        XCTAssertEqual(sidecar.formatVersion, 2)
        XCTAssertEqual(sidecar.cloudIdentifier, "CLOUD-1")
        XCTAssertEqual(sidecar.isHidden, true)
        XCTAssertEqual(sidecar.albumPaths, [["Trips", "2024", "Italy"]])
        XCTAssertEqual(sidecar.resources.map(\.role), [.photo, .pairedVideo, .fullSizePhoto])
        XCTAssertEqual(sidecar.resources[1].fileSize, 50)
        XCTAssertTrue(sidecar.isLivePhoto)
        XCTAssertEqual(sidecar.creationDate, Date(timeIntervalSince1970: 1_718_446_830))

        // And the format-1 reader still accepts it.
        guard case .itemMetadata(let meta)? = AppleSidecarIngestion.parse(
            data: try encoder.encode(metadata), filename: "IMG_0001.json") else {
            return XCTFail("format-2 sidecar must still parse as Photos metadata")
        }
        XCTAssertEqual(meta.albums, ["Italy", "Live Photos"])
    }

    func testNonPhotosJSONIsNotASidecar() {
        XCTAssertNil(PhotosBackupSidecar.parse(Data(#"{"caption":"hello"}"#.utf8)))
        XCTAssertNil(PhotosBackupSidecar.parse(Data("not json".utf8)))
    }

    // MARK: - Resolver: Photos Backup layout

    func testLivePhotoWithEditsResolvesFromBackupLayout() {
        let siblings = [
            File(path: "P/2024/06/15/IMG_0001.HEIC", size: 100),
            File(path: "P/2024/06/15/IMG_0001.MOV", size: 50),
            File(path: "P/2024/06/15/IMG_0001.json", size: 1),
            File(path: "P/2024/06/15/IMG_0002.HEIC", size: 100),
        ]
        let edits = [
            File(path: "P/2024/06/15/IMG_0001 Edits/FullSizeRender.HEIC", size: 90),
            File(path: "P/2024/06/15/IMG_0001 Edits/FullSizeRender.mov", size: 40),
            File(path: "P/2024/06/15/IMG_0001 Edits/Adjustments.plist", size: 2),
            File(path: "P/2024/06/15/IMG_0001 Edits/FullSizeRender.json", size: 1),
        ]
        let bundle = PhotosAssetBundleResolver.resolve(
            primaryPath: "P/2024/06/15/IMG_0001.HEIC", siblings: siblings, editsFolderFiles: edits)

        XCTAssertEqual(bundle.primary, PhotosAssetComponent(role: .photo, path: "P/2024/06/15/IMG_0001.HEIC", size: 100))
        XCTAssertEqual(bundle.component(.pairedVideo)?.path, "P/2024/06/15/IMG_0001.MOV")
        XCTAssertEqual(bundle.component(.fullSizePhoto)?.path, "P/2024/06/15/IMG_0001 Edits/FullSizeRender.HEIC")
        XCTAssertEqual(bundle.component(.fullSizePairedVideo)?.path, "P/2024/06/15/IMG_0001 Edits/FullSizeRender.mov")
        XCTAssertEqual(bundle.component(.adjustmentData)?.path, "P/2024/06/15/IMG_0001 Edits/Adjustments.plist")
        XCTAssertEqual(bundle.sidecarPath, "P/2024/06/15/IMG_0001.json")
        XCTAssertTrue(bundle.isLivePhoto)
        XCTAssertTrue(bundle.hasEdits)
        XCTAssertFalse(bundle.hasRAW)
        XCTAssertEqual(bundle.totalSize, 100 + 50 + 90 + 40 + 2)
    }

    func testRAWPlusJPEGResolvesToTheJPEGWithItsRAW() {
        let siblings = [File(path: "d/IMG_0005.JPG", size: 10), File(path: "d/IMG_0005.DNG", size: 80)]
        // Selected by its RAW (an index row from before RAW pairs were folded).
        let bundle = PhotosAssetBundleResolver.resolve(primaryPath: "d/IMG_0005.DNG", siblings: siblings)
        XCTAssertEqual(bundle.primary.path, "d/IMG_0005.JPG")
        XCTAssertEqual(bundle.component(.alternatePhoto)?.path, "d/IMG_0005.DNG")
        XCTAssertTrue(bundle.hasRAW)
        XCTAssertFalse(bundle.isLivePhoto)
    }

    func testRAWOnlyCaptureIsItsOwnPrimary() {
        let bundle = PhotosAssetBundleResolver.resolve(
            primaryPath: "d/IMG_0006.DNG", siblings: [File(path: "d/IMG_0006.DNG", size: 80)])
        XCTAssertEqual(bundle.primary.role, .photo)
        XCTAssertNil(bundle.component(.alternatePhoto))
        XCTAssertTrue(bundle.hasRAW)
    }

    func testEditedVideoResolvesItsRender() {
        let bundle = PhotosAssetBundleResolver.resolve(
            primaryPath: "d/IMG_0009.MOV",
            siblings: [File(path: "d/IMG_0009.MOV", size: 500)],
            editsFolderFiles: [File(path: "d/IMG_0009 Edits/FullSizeRender.MOV", size: 400),
                               File(path: "d/IMG_0009 Edits/Adjustments.plist", size: 2)])
        XCTAssertEqual(bundle.primary.role, .video)
        XCTAssertEqual(bundle.component(.fullSizeVideo)?.path, "d/IMG_0009 Edits/FullSizeRender.MOV")
        XCTAssertNil(bundle.component(.fullSizePairedVideo))
        XCTAssertNil(bundle.component(.pairedVideo), "a video has no Live motion")
    }

    // MARK: - Resolver: Apple export naming

    func testAppleExportEditedCopyAndAAEResolve() {
        let siblings = [
            File(path: "x/IMG_1234.HEIC", size: 10), File(path: "x/IMG_1234.MOV", size: 5),
            File(path: "x/IMG_E1234.JPG", size: 9), File(path: "x/IMG_E1234.MOV", size: 4),
            File(path: "x/IMG_1234.AAE", size: 1),
        ]
        // Selecting the edited copy resolves to the original asset.
        let bundle = PhotosAssetBundleResolver.resolve(primaryPath: "x/IMG_E1234.JPG", siblings: siblings)
        XCTAssertEqual(bundle.primary.path, "x/IMG_1234.HEIC")
        XCTAssertEqual(bundle.component(.pairedVideo)?.path, "x/IMG_1234.MOV")
        XCTAssertEqual(bundle.component(.fullSizePhoto)?.path, "x/IMG_E1234.JPG")
        XCTAssertEqual(bundle.component(.fullSizePairedVideo)?.path, "x/IMG_E1234.MOV")
        XCTAssertEqual(bundle.component(.adjustmentData)?.path, "x/IMG_1234.AAE")
    }

    func testAppleEditedStemShapes() {
        XCTAssertEqual(PhotosAssetBundleResolver.appleEditedStem(forStem: "IMG_1234"), "IMG_E1234")
        XCTAssertNil(PhotosAssetBundleResolver.appleEditedStem(forStem: "holiday"))
        XCTAssertNil(PhotosAssetBundleResolver.appleEditedStem(forStem: "IMG_ABC"))
        XCTAssertEqual(PhotosAssetBundleResolver.appleOriginalStem(forEditedStem: "IMG_E1234"), "IMG_1234")
        XCTAssertNil(PhotosAssetBundleResolver.appleOriginalStem(forEditedStem: "IMG_1234"))
        XCTAssertNil(PhotosAssetBundleResolver.appleOriginalStem(forEditedStem: "IMG_Edinburgh"))
    }

    // MARK: - Resolver: manifest

    func testManifestWinsAndSkipsFilesThatAreNotThere() {
        var sidecar = PhotosBackupSidecar()
        sidecar.formatVersion = 2
        sidecar.resources = [
            .init(role: .photo, filename: "IMG_0010.JPG"),
            .init(role: .alternatePhoto, filename: "IMG_0010.CR3"),   // unusual RAW name for the convention
            .init(role: .pairedVideo, filename: "IMG_0010.MOV"),      // listed but never uploaded
            .init(role: .fullSizePhoto, filename: "IMG_0010 Edits/FullSizeRender.JPG"),
        ]
        let bundle = PhotosAssetBundleResolver.resolve(
            primaryPath: "d/IMG_0010.JPG",
            siblings: [File(path: "d/IMG_0010.JPG", size: 1), File(path: "d/IMG_0010.cr3", size: 2),
                       File(path: "d/IMG_0010.json", size: 1)],
            editsFolderFiles: [File(path: "d/IMG_0010 Edits/FullSizeRender.JPG", size: 3)],
            sidecar: sidecar)
        XCTAssertEqual(bundle.primary.path, "d/IMG_0010.JPG")
        XCTAssertEqual(bundle.component(.alternatePhoto)?.path, "d/IMG_0010.cr3", "matched case-insensitively")
        XCTAssertNil(bundle.component(.pairedVideo), "a manifest entry that isn't on the remote is dropped")
        XCTAssertEqual(bundle.component(.fullSizePhoto)?.size, 3)
        XCTAssertEqual(bundle.sidecarPath, "d/IMG_0010.json")
    }

    func testManifestWithoutAPresentPrimaryFallsBackToConventions() {
        var sidecar = PhotosBackupSidecar()
        sidecar.resources = [.init(role: .photo, filename: "renamed.heic")]
        let bundle = PhotosAssetBundleResolver.resolve(
            primaryPath: "d/IMG_1.HEIC",
            siblings: [File(path: "d/IMG_1.HEIC"), File(path: "d/IMG_1.MOV")], sidecar: sidecar)
        XCTAssertEqual(bundle.primary.path, "d/IMG_1.HEIC")
        XCTAssertTrue(bundle.isLivePhoto)
    }

    // MARK: - Scanner folding

    func testScannerFoldsCompanionsIntoOneTimelineItem() {
        func entry(_ path: String) -> MediaSourceListingEntry {
            MediaSourceListingEntry(path: path, name: (path as NSString).lastPathComponent, size: 10, modTime: nil)
        }
        let result = MediaIndexScanner.classify(entries: [
            entry("p/IMG_1.HEIC"), entry("p/IMG_1.MOV"), entry("p/IMG_1.json"),
            entry("p/IMG_1 Edits/FullSizeRender.HEIC"), entry("p/IMG_1 Edits/FullSizeRender.mov"),
            entry("p/IMG_1 Edits/Adjustments.plist"), entry("p/IMG_1 Edits/FullSizeRender.json"),
            entry("p/IMG_2.JPG"), entry("p/IMG_2.DNG"),             // RAW+JPEG → the RAW is the tile
            entry("p/IMG_3.HEIC"), entry("p/IMG_E3.JPG"),           // Apple edited copy
            entry("p/solo.dng"),                                    // RAW on its own stays
            entry("p/IMG_E9.JPG"),                                  // edited copy with no original stays
            entry("p/Vacation Edits/beach.jpg"),                    // a real folder that happens to end in " Edits"
            entry("p/Orphan Edits/FullSizeRender.HEIC"),            // render with no original next door stays
        ])
        let kinds = Dictionary(uniqueKeysWithValues: result.media.map { ($0.entry.path, $0.kind) })
        XCTAssertEqual(kinds, [
            "p/IMG_1.HEIC": .live,
            "p/IMG_2.DNG": .raw,
            "p/IMG_3.HEIC": .photo,
            "p/solo.dng": .raw,
            "p/IMG_E9.JPG": .photo,
            "p/Vacation Edits/beach.jpg": .photo,
            "p/Orphan Edits/FullSizeRender.HEIC": .photo,
        ])
        XCTAssertEqual(result.sidecars.map(\.path), ["p/IMG_1.json"],
                       "the edits folder's sidecar belongs to the folded render")
    }

    // MARK: - .pbsdb migration table

    func testAssetFormatTableTracksMigrationAndOwnership() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-format-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(PhotosBackupSQLiteStore.filename)

        do {
            let store = try PhotosBackupSQLiteStore(at: url)
            await store.addEntry(identifier: "A/L0/001", path: "2024/06/15/IMG_1.HEIC", fileSize: 1,
                                 originalFilename: "IMG_1.HEIC", mediaType: "photo")
            let unmigrated = await store.assetFormatSignature(identifier: "A/L0/001")
            XCTAssertNil(unmigrated, "a format-1 asset has no row")
            await store.setAssetFormatSignature(identifier: "A/L0/001", signature: "2|0|8")
            let owner = await store.pathOwner("2024/06/15/IMG_1.HEIC")
            XCTAssertEqual(owner, "A/L0/001")
            let stranger = await store.pathOwner("2024/06/15/IMG_9.HEIC")
            XCTAssertNil(stranger)
            await store.addPathAlias("2024/06/15/scanned.heic")
            let scanned = await store.pathOwner("2024/06/15/SCANNED.HEIC")
            XCTAssertEqual(scanned, "", "destination-scan paths have no owner")
            await store.checkpoint()
        }

        // Survives reopen (it's what crosses runs and devices).
        let reopened = try PhotosBackupSQLiteStore(at: url)
        let signature = await reopened.assetFormatSignature(identifier: "A/L0/001")
        XCTAssertEqual(signature, "2|0|8")
        await reopened.removeEntry(identifier: "A/L0/001")
        let afterRemoval = await reopened.assetFormatSignature(identifier: "A/L0/001")
        XCTAssertNil(afterRemoval, "deleting an entry drops its format row too")
    }

    // MARK: - Album selection

    func testAlbumPathsSkipSmartAlbumsAndKeepFolders() {
        var formatOne = PhotosBackupSidecar()
        formatOne.albums = ["Trips", "Favorites", "Live Photos", "trips"]
        XCTAssertEqual(PhotosAlbumRebuilder.albumPaths(from: formatOne, smartTitles: ["favorites", "live photos"]),
                       [["Trips"], ["trips"]])

        var formatTwo = PhotosBackupSidecar()
        formatTwo.formatVersion = 2
        formatTwo.albumPaths = [["Trips", "2024", "Italy"]]
        formatTwo.albums = ["Italy", "Favorites", "Family Shared", "Added In Enter Space", "Videos"]
        formatTwo.otherAlbums = ["Favorites", "Family Shared"]
        // Format 2 trusts its own list: "Videos" here is a real album the
        // user added in Enter Space, even though a smart album shares the name.
        XCTAssertEqual(PhotosAlbumRebuilder.albumPaths(from: formatTwo, smartTitles: ["favorites", "videos"]),
                       [["Trips", "2024", "Italy"], ["Added In Enter Space"], ["Videos"]])
    }

    // MARK: - PhotoKit (iOS Simulator)

    #if os(iOS) && targetEnvironment(simulator)

    /// PhotoKit answers `.notDetermined` until the process asks, even when the
    /// simulator's TCC already holds a grant — so ask, but never let a missing
    /// grant hang the run on the permission alert.
    private func requirePhotosAccess() async throws {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            // A task group would wait for the request even after the timeout
            // won, so race them through a one-shot continuation instead.
            status = await withCheckedContinuation { continuation in
                let once = OneShot()
                PHPhotoLibrary.requestAuthorization(for: .readWrite) { result in
                    if once.claim() { continuation.resume(returning: result) }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                    if once.claim() { continuation.resume(returning: .notDetermined) }
                }
            }
        }
        guard status == .authorized else {
            throw XCTSkip("Photos access is \(status.rawValue); grant it: xcrun simctl privacy booted grant photos com.blainemiller.ReSpace")
        }
    }

    private var workDir: URL!

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory.appendingPathComponent("restore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: workDir)
    }

    func testLivePhotoPairBecomesOneLivePhoto() async throws {
        try await requirePhotosAccess()
        let pairing = UUID().uuidString
        let still = try LivePhotoFixture.writeStill(to: workDir.appendingPathComponent("IMG_7001.JPG"),
                                                    contentIdentifier: pairing, color: (0.9, 0.2, 0.1))
        let motion = try await LivePhotoFixture.writeMotion(to: workDir.appendingPathComponent("IMG_7001.MOV"),
                                                            contentIdentifier: pairing)
        var sidecar = PhotosBackupSidecar()
        sidecar.creationDate = Date(timeIntervalSince1970: 1_500_000_000 + Double.random(in: 0..<10_000_000).rounded())
        sidecar.isFavorite = true

        let result = await PhotosAssetCreator.create(
            files: [.photo: still, .pairedVideo: motion], primaryRole: .photo, sidecar: sidecar,
            fallbackDate: nil, fallbackLocation: nil, fallbackFavorite: false, originalFilename: "IMG_7001.JPG")
        guard case .success(let localIdentifier, let warnings) = result else {
            return XCTFail("creation failed: \(result)")
        }
        XCTAssertEqual(warnings, [])
        let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject)
        XCTAssertTrue(asset.mediaSubtypes.contains(.photoLive), "restored as a Live Photo")
        XCTAssertTrue(asset.isFavorite)
        XCTAssertEqual(asset.creationDate, sidecar.creationDate)
        let roles = Set(PHAssetResource.assetResources(for: asset).map(\.type))
        XCTAssertTrue(roles.contains(.pairedVideo))
        XCTAssertEqual(PHAssetResource.assetResources(for: asset).first { $0.type == .photo }?.originalFilename,
                       "IMG_7001.JPG")

        // The duplicate check now sees it, so a second restore is skipped.
        let found = await PhotosLibraryRestorer.matchingAssetExists(
            date: try XCTUnwrap(sidecar.creationDate), isVideo: false,
            width: asset.pixelWidth, height: asset.pixelHeight, filename: "IMG_7001.JPG")
        XCTAssertTrue(found)
    }

    func testMismatchedLivePairFallsBackToAStillWithAWarning() async throws {
        try await requirePhotosAccess()
        let still = try LivePhotoFixture.writeStill(to: workDir.appendingPathComponent("IMG_7002.JPG"),
                                                    contentIdentifier: UUID().uuidString, color: (0.1, 0.6, 0.2))
        let motion = try await LivePhotoFixture.writeMotion(to: workDir.appendingPathComponent("IMG_7002.MOV"),
                                                            contentIdentifier: UUID().uuidString)
        let result = await PhotosAssetCreator.create(
            files: [.photo: still, .pairedVideo: motion], primaryRole: .photo, sidecar: nil,
            fallbackDate: Date(), fallbackLocation: nil, fallbackFavorite: false, originalFilename: "IMG_7002.JPG")
        guard case .success(let localIdentifier, let warnings) = result else {
            return XCTFail("a still must still be restored: \(result)")
        }
        let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject)
        if asset.mediaSubtypes.contains(.photoLive) {
            // Some OS versions accept any pair; then there's nothing to warn about.
            XCTAssertEqual(warnings, [])
        } else {
            XCTAssertEqual(warnings.count, 1)
        }
    }

    func testEditComesBackAsAnEdit() async throws {
        try await requirePhotosAccess()
        let original = try LivePhotoFixture.writeStill(to: workDir.appendingPathComponent("IMG_7003.JPG"),
                                                       contentIdentifier: nil, color: (0.2, 0.2, 0.9))
        let render = try LivePhotoFixture.writeStill(to: workDir.appendingPathComponent("FullSizeRender.JPG"),
                                                     contentIdentifier: nil, color: (0.9, 0.9, 0.1))
        let plist: [String: Any] = [
            "adjustmentFormatIdentifier": "com.blainemiller.ReSpace.tests",
            "adjustmentFormatVersion": "1.0",
            "adjustmentData": Data("tint:yellow".utf8),
        ]
        let adjustments = workDir.appendingPathComponent("Adjustments.plist")
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: adjustments)

        let result = await PhotosAssetCreator.create(
            files: [.photo: original, .fullSizePhoto: render, .adjustmentData: adjustments],
            primaryRole: .photo, sidecar: nil, fallbackDate: Date(), fallbackLocation: nil,
            fallbackFavorite: false, originalFilename: "IMG_7003.JPG")
        guard case .success(let localIdentifier, let warnings) = result else {
            return XCTFail("creation failed: \(result)")
        }
        XCTAssertEqual(warnings, [])
        let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject)
        XCTAssertTrue(asset.hasAdjustments, "restored with its edit applied")
    }

    /// The whole flow against a backup folder: a format-2 Live Photo with an
    /// edit and a folder-nested album, plus a format-1 photo with flat album
    /// names. Restore both, check what Photos got, then check a second pass —
    /// on a fresh ledger, so only PhotoKit evidence counts — skips both.
    func testRestoreFromABackupFolderEndToEnd() async throws {
        try await requirePhotosAccess()
        let root = workDir.appendingPathComponent("backup")
        let day = root.appendingPathComponent("2024/06/15")
        let edits = day.appendingPathComponent("IMG_8001 Edits")
        try FileManager.default.createDirectory(at: edits, withIntermediateDirectories: true)
        let tag = UUID().uuidString.prefix(6)
        let liveDate = Date(timeIntervalSince1970: (1_400_000_000 + Double.random(in: 0..<50_000_000)).rounded())
        let plainDate = liveDate.addingTimeInterval(3600)

        let pairing = UUID().uuidString
        _ = try LivePhotoFixture.writeStill(to: day.appendingPathComponent("IMG_8001.JPG"),
                                           contentIdentifier: pairing, color: (0.8, 0.3, 0.3))
        _ = try await LivePhotoFixture.writeMotion(to: day.appendingPathComponent("IMG_8001.MOV"),
                                                  contentIdentifier: pairing)
        // The edited Live Photo's render, still AND motion, sharing the
        // pairing identifier as Photos' own renders do.
        _ = try LivePhotoFixture.writeStill(to: edits.appendingPathComponent("FullSizeRender.JPG"),
                                           contentIdentifier: pairing, color: (0.3, 0.8, 0.3))
        _ = try await LivePhotoFixture.writeMotion(to: edits.appendingPathComponent("FullSizeRender.mov"),
                                                  contentIdentifier: pairing)
        let envelope: [String: Any] = [
            "adjustmentFormatIdentifier": "com.blainemiller.ReSpace.tests",
            "adjustmentFormatVersion": "1.0",
            "adjustmentData": Data("tint:green".utf8),
        ]
        try PropertyListSerialization.data(fromPropertyList: envelope, format: .xml, options: 0)
            .write(to: edits.appendingPathComponent("Adjustments.plist"))
        let iso = ISO8601DateFormatter()
        let liveSidecar: [String: Any] = [
            "formatVersion": 2, "localIdentifier": "NOT-ON-THIS-DEVICE/L0/001",
            "originalFilename": "IMG_8001.JPG", "creationDate": iso.string(from: liveDate),
            "isFavorite": true, "mediaType": "photo", "pixelWidth": 64, "pixelHeight": 48,
            "hasAdjustments": true, "mediaSubtypes": ["photoLive"],
            "albums": ["Trips \(tag)", "Favorites"],
            "otherAlbums": ["Favorites"],
            "albumPaths": [["ES Restore QA \(tag)", "Trips \(tag)"]],
            "resources": [
                ["role": "photo", "filename": "IMG_8001.JPG", "originalFilename": "IMG_8001.JPG"],
                ["role": "pairedVideo", "filename": "IMG_8001.MOV", "originalFilename": "IMG_8001.MOV"],
                ["role": "fullSizePhoto", "filename": "IMG_8001 Edits/FullSizeRender.JPG"],
                ["role": "fullSizePairedVideo", "filename": "IMG_8001 Edits/FullSizeRender.mov"],
                ["role": "adjustmentData", "filename": "IMG_8001 Edits/Adjustments.plist"],
            ],
        ]
        try JSONSerialization.data(withJSONObject: liveSidecar).write(to: day.appendingPathComponent("IMG_8001.json"))

        _ = try LivePhotoFixture.writeStill(to: day.appendingPathComponent("IMG_8002.JPG"),
                                           contentIdentifier: nil, color: (0.3, 0.3, 0.8))
        let legacySidecar: [String: Any] = [
            "localIdentifier": "NOT-ON-THIS-DEVICE/L0/002", "originalFilename": "IMG_8002.JPG",
            "creationDate": iso.string(from: plainDate), "isFavorite": false, "mediaType": "photo",
            "albums": ["Legacy \(tag)", "Favorites"], "pixelWidth": 64, "pixelHeight": 48,
            "hasAdjustments": false, "representsBurst": false,
        ]
        try JSONSerialization.data(withJSONObject: legacySidecar).write(to: day.appendingPathComponent("IMG_8002.json"))

        let items = [
            MediaIndexItem(id: "qa-1", remote: "qa", path: "2024/06/15/IMG_8001.JPG", kind: .live, size: 1),
            MediaIndexItem(id: "qa-2", remote: "qa", path: "2024/06/15/IMG_8002.JPG", kind: .photo, size: 1),
        ]
        let source = LocalFolderPhotosRestoreSource(root: root)
        let ledger = PhotosRestoreLedger(fileURL: workDir.appendingPathComponent("ledger.json"))

        // Plan.
        let restorer = await PhotosLibraryRestorer(source: source, ledger: ledger)
        await restorer.prepare(items)
        await restorer.waitUntilIdle()
        let plan = await restorer.plan
        XCTAssertEqual(plan.ready.count, 2)
        XCTAssertEqual(plan.liveCount, 1)
        XCTAssertEqual(plan.editedCount, 1)
        XCTAssertTrue(plan.hasAlbums)

        // Restore.
        await restorer.restore(options: PhotosRestoreOptions())
        await restorer.waitUntilIdle()
        let summary = await restorer.summary
        XCTAssertEqual(summary.restored, 2, "failed: \(summary.failed), notes: \(summary.warnings)")
        XCTAssertTrue(summary.failed.isEmpty)

        let recordedLive = await ledger.localIdentifier(
            for: PhotosRestoreLedger.key(remote: "qa", path: "2024/06/15/IMG_8001.JPG"))
        let recordedPlain = await ledger.localIdentifier(
            for: PhotosRestoreLedger.key(remote: "qa", path: "2024/06/15/IMG_8002.JPG"))
        let liveID = try XCTUnwrap(recordedLive)
        let plainID = try XCTUnwrap(recordedPlain)
        let live = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [liveID], options: nil).firstObject)
        XCTAssertTrue(live.mediaSubtypes.contains(.photoLive), "one Live Photo, not a still + a video")
        XCTAssertTrue(live.isFavorite)
        XCTAssertEqual(live.creationDate, liveDate)
        let liveNotes = summary.warnings.filter { $0.name == "IMG_8001.JPG" }.map(\.reason)
        XCTAssertEqual(liveNotes, [])
        XCTAssertTrue(live.hasAdjustments, "restored with its edit — and still Live")

        // Albums: the folder-nested one from format 2, the flat one from
        // format 1, and never a user album copying the "Favorites" smart album.
        let folder = try XCTUnwrap(userCollection(titled: "ES Restore QA \(tag)", in: nil) as? PHCollectionList)
        let trips = try XCTUnwrap(userCollection(titled: "Trips \(tag)", in: folder) as? PHAssetCollection)
        XCTAssertEqual(PHAsset.fetchAssets(in: trips, options: nil).firstObject?.localIdentifier, liveID)
        let legacy = try XCTUnwrap(userCollection(titled: "Legacy \(tag)", in: nil) as? PHAssetCollection)
        XCTAssertEqual(PHAsset.fetchAssets(in: legacy, options: nil).firstObject?.localIdentifier, plainID)
        XCTAssertNil(userCollection(titled: "Favorites", in: nil))

        // Second pass on a FRESH ledger: PhotoKit evidence alone must find both.
        let again = await PhotosLibraryRestorer(
            source: source, ledger: PhotosRestoreLedger(fileURL: workDir.appendingPathComponent("ledger2.json")))
        await again.prepare(items)
        await again.waitUntilIdle()
        let secondPlan = await again.plan
        XCTAssertEqual(secondPlan.ready.count, 0)
        XCTAssertEqual(secondPlan.alreadyInLibrary, 2)

        // Third pass with the index's own metadata (as real library items
        // carry it): items already in Photos are recognised WITHOUT touching
        // the remote at all — the source below fails the test if it's used.
        let indexed = [
            MediaIndexItem(id: "qa-1", remote: "qa", path: "2024/06/15/IMG_8001.JPG", kind: .live, size: 1,
                           captureDate: liveDate, width: 64, height: 48),
            MediaIndexItem(id: "qa-2", remote: "qa", path: "2024/06/15/IMG_8002.JPG", kind: .photo, size: 1,
                           captureDate: plainDate, width: 64, height: 48),
        ]
        let offline = await PhotosLibraryRestorer(
            source: UnreachableRestoreSource(),
            ledger: PhotosRestoreLedger(fileURL: workDir.appendingPathComponent("ledger3.json")))
        await offline.prepare(indexed)
        await offline.waitUntilIdle()
        let thirdPlan = await offline.plan
        XCTAssertEqual(thirdPlan.alreadyInLibrary, 2)
    }

    /// Backup format 2 and the in-place migration, against a local
    /// destination: a fresh backup writes the format-2 layout; a backup
    /// knocked back to format 1 (motion missing, old sidecar, no migration
    /// rows) is brought forward by the next run without re-exporting the
    /// photo itself.
    func testBackupWritesFormatTwoAndMigratesAFormatOneBackup() async throws {
        try await requirePhotosAccess()
        await PhotosBackupManager.shared.checkAuthorization()

        // A Live Photo in the simulator's library.
        let pairing = UUID().uuidString
        let still = try LivePhotoFixture.writeStill(to: workDir.appendingPathComponent("IMG_9001.JPG"),
                                                    contentIdentifier: pairing, color: (0.5, 0.2, 0.7))
        let motion = try await LivePhotoFixture.writeMotion(to: workDir.appendingPathComponent("IMG_9001.MOV"),
                                                            contentIdentifier: pairing)
        let created = Date(timeIntervalSince1970: (1_300_000_000 + Double.random(in: 0..<50_000_000)).rounded())
        var origin = PhotosBackupSidecar()
        origin.creationDate = created
        guard case .success(let localIdentifier, _) = await PhotosAssetCreator.create(
            files: [.photo: still, .pairedVideo: motion], primaryRole: .photo, sidecar: origin,
            fallbackDate: nil, fallbackLocation: nil, fallbackFavorite: false,
            originalFilename: "IMG_9001.JPG") else {
            return XCTFail("couldn't seed the library")
        }

        let destination = workDir.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var sync = ScheduledSync(
            name: "Photos QA", sourcePath: "", sourceRemote: nil,
            destinationPath: destination.path, destinationRemote: nil,
            syncType: .photosBackup, triggers: [])
        sync.photosBackupEdited = true
        sync.photosExportMetadata = true

        let parts = Calendar.current.dateComponents([.year, .month, .day], from: created)
        let day = destination.appendingPathComponent(String(format: "%04d/%02d/%02d",
                                                            parts.year!, parts.month!, parts.day!))
        let primary = day.appendingPathComponent("IMG_9001.JPG")
        let motionFile = day.appendingPathComponent("IMG_9001.MOV")
        let sidecarFile = day.appendingPathComponent("IMG_9001.json")

        // 1. Fresh backup: format 2.
        let first = try await PhotosBackupManager.shared.executePhotosBackup(
            sync: sync, destinationURL: destination, onlyLocalIdentifiers: [localIdentifier])
        XCTAssertEqual(first.errors, 0, first.errorMessage ?? "")
        XCTAssertTrue(FileManager.default.fileExists(atPath: primary.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: motionFile.path))
        let fresh = try XCTUnwrap(PhotosBackupSidecar.parse(Data(contentsOf: sidecarFile)))
        XCTAssertEqual(fresh.formatVersion, 2)
        XCTAssertEqual(Set(fresh.resources.map(\.role)), [.photo, .pairedVideo])
        XCTAssertTrue(fresh.isLivePhoto)
        // Byte-exact: the backed-up still IS the resource Photos holds.
        let resourceSize = PHAssetResource.assetResources(
            for: try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject))
            .first { $0.type == .photo }.flatMap { $0.value(forKey: "fileSize") as? Int64 }
        let backedUpSize = try FileManager.default.attributesOfItem(atPath: primary.path)[.size] as? Int64
        XCTAssertEqual(backedUpSize, resourceSize)

        // 2. Knock it back to format 1.
        try FileManager.default.removeItem(at: motionFile)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sidecarFile)) as? [String: Any])
        for key in ["formatVersion", "cloudIdentifier", "isHidden", "mediaSubtypes", "albumPaths", "resources"] {
            legacy[key] = nil
        }
        try JSONSerialization.data(withJSONObject: legacy).write(to: sidecarFile)
        do {
            let store = try PhotosBackupSQLiteStore(at: destination.appendingPathComponent(PhotosBackupSQLiteStore.filename))
            await store.removeAssetFormatRowsForTesting()
            await store.checkpoint()
        }
        let primaryModified = try FileManager.default.attributesOfItem(atPath: primary.path)[.modificationDate] as? Date

        // 3. The next run migrates it in place.
        let second = try await PhotosBackupManager.shared.executePhotosBackup(
            sync: sync, destinationURL: destination, onlyLocalIdentifiers: [localIdentifier])
        XCTAssertEqual(second.errors, 0, second.errorMessage ?? "")
        XCTAssertEqual(second.exported, 0, "already backed up: nothing is re-exported")
        XCTAssertTrue(FileManager.default.fileExists(atPath: motionFile.path), "missing motion filled in")
        let migrated = try XCTUnwrap(PhotosBackupSidecar.parse(Data(contentsOf: sidecarFile)))
        XCTAssertEqual(migrated.formatVersion, 2)
        XCTAssertEqual(Set(migrated.resources.map(\.role)), [.photo, .pairedVideo])
        let primaryAfter = try FileManager.default.attributesOfItem(atPath: primary.path)[.modificationDate] as? Date
        XCTAssertEqual(primaryAfter, primaryModified, "a correct original is left alone")
        let store = try PhotosBackupSQLiteStore(at: destination.appendingPathComponent(PhotosBackupSQLiteStore.filename))
        let signature = await store.assetFormatSignature(identifier: localIdentifier)
        XCTAssertNotNil(signature, "migration recorded, so the next run doesn't redo it")

        // 4. And restoring that backup gives the Live Photo back (dedupe first:
        //    it's still in the library, so nothing is created).
        let item = MediaIndexItem(id: "mig-1", remote: "qa",
                                  path: primary.path.replacingOccurrences(of: destination.path + "/", with: ""),
                                  kind: .live, size: 1)
        let restorer = await PhotosLibraryRestorer(
            source: LocalFolderPhotosRestoreSource(root: destination),
            ledger: PhotosRestoreLedger(fileURL: workDir.appendingPathComponent("mig-ledger.json")))
        await restorer.prepare([item])
        await restorer.waitUntilIdle()
        let plan = await restorer.plan
        XCTAssertEqual(plan.alreadyInLibrary, 1, "its sidecar's localIdentifier is still in the library")
    }

    /// Integrity verify + repair for Photos Backup, against real PhotoKit: a
    /// clean backup verifies clean; a missing Live Photo motion, a missing
    /// sidecar and a missing still are each reported (and nothing is exported
    /// by the check); repair restores exactly those and a second look agrees.
    func testPhotosIntegrityVerifyFindsMissingCompanionsAndRepairs() async throws {
        try await requirePhotosAccess()
        await PhotosBackupManager.shared.checkAuthorization()

        let pairing = UUID().uuidString
        let still = try LivePhotoFixture.writeStill(to: workDir.appendingPathComponent("IMG_9101.JPG"),
                                                    contentIdentifier: pairing, color: (0.1, 0.6, 0.3))
        let motion = try await LivePhotoFixture.writeMotion(to: workDir.appendingPathComponent("IMG_9101.MOV"),
                                                            contentIdentifier: pairing)
        let created = Date(timeIntervalSince1970: (1_300_000_000 + Double.random(in: 0..<50_000_000)).rounded())
        var origin = PhotosBackupSidecar()
        origin.creationDate = created
        guard case .success(let localIdentifier, _) = await PhotosAssetCreator.create(
            files: [.photo: still, .pairedVideo: motion], primaryRole: .photo, sidecar: origin,
            fallbackDate: nil, fallbackLocation: nil, fallbackFavorite: false,
            originalFilename: "IMG_9101.JPG") else {
            return XCTFail("couldn't seed the library")
        }

        let destination = workDir.appendingPathComponent("integrity-destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var sync = ScheduledSync(
            name: "Photos integrity QA", sourcePath: "", sourceRemote: nil,
            destinationPath: destination.path, destinationRemote: nil,
            syncType: .photosBackup, triggers: [])
        sync.photosBackupEdited = true
        sync.photosExportMetadata = true

        let parts = Calendar.current.dateComponents([.year, .month, .day], from: created)
        let day = destination.appendingPathComponent(String(format: "%04d/%02d/%02d",
                                                            parts.year!, parts.month!, parts.day!))
        let primary = day.appendingPathComponent("IMG_9101.JPG")
        let motionFile = day.appendingPathComponent("IMG_9101.MOV")
        let sidecarFile = day.appendingPathComponent("IMG_9101.json")
        let only: Set<String> = [localIdentifier]
        let fm = FileManager.default

        let backup = try await PhotosBackupManager.shared.executePhotosBackup(
            sync: sync, destinationURL: destination, onlyLocalIdentifiers: only)
        XCTAssertEqual(backup.errors, 0, backup.errorMessage ?? "")
        XCTAssertTrue(fm.fileExists(atPath: motionFile.path))

        let dbFile = destination.appendingPathComponent(PhotosBackupSQLiteStore.filename)
        let dbBeforeChecks = try? Data(contentsOf: dbFile)
        XCTAssertNotNil(dbBeforeChecks, "the backup wrote its database")

        // 1. Clean. Progress must never read as a fraction before the total is final, and
        //    the per-item total is the real item count (here 1), not a counter that tracks done.
        let progressLog = PhotosProgressLog()
        let clean = try await SyncIntegrityService.verifyPhotos(sync, onlyIdentifiers: only) { progressLog.add($0) }
        for p in progressLog.all where !p.totalIsFinal {
            XCTAssertNil(p.fraction, "percentage shown before the total was final: \(p)")
        }
        for p in progressLog.all where p.phase == "Checking every item" {
            XCTAssertTrue(p.totalIsFinal)
            XCTAssertEqual(p.total, 1, "total is the library item count, not the running count")
            XCTAssertLessThanOrEqual(p.done, p.total)
        }
        XCTAssertTrue(progressLog.all.contains { $0.phase == "Checking every item" && $0.total == 1 },
                      "the per-item phase reported a final total")
        XCTAssertEqual(clean.issues.count, 0, "a fresh backup verifies clean: \(clean.issues.map(\.path))")
        XCTAssertGreaterThan(clean.checked, 0)

        // 2. The database says it is backed up; the destination says otherwise.
        //    Verify must trust the destination, report each gap, and export nothing.
        try fm.removeItem(at: motionFile)
        try fm.removeItem(at: sidecarFile)
        let broken = try await SyncIntegrityService.verifyPhotos(sync, onlyIdentifiers: only)
        let paths = Set(broken.issues.map { $0.path.lowercased() })
        XCTAssertTrue(paths.contains { $0.hasSuffix("img_9101.mov") }, "missing Live Photo motion not reported: \(paths)")
        XCTAssertTrue(broken.issues.contains { $0.kind == .sidecarMissing }, "missing sidecar not reported: \(paths)")
        XCTAssertTrue(broken.issues.allSatisfy { $0.localIdentifier == localIdentifier })
        XCTAssertFalse(fm.fileExists(atPath: motionFile.path), "verify must not export")
        XCTAssertFalse(fm.fileExists(atPath: sidecarFile.path), "verify must not write")

        // 3. A missing still is reported too.
        let stillBytes = try Data(contentsOf: primary)
        try fm.removeItem(at: primary)
        let noStill = try await SyncIntegrityService.verifyPhotos(sync, onlyIdentifiers: only)
        XCTAssertTrue(noStill.issues.contains { $0.kind == .missing && $0.path.lowercased().hasSuffix("img_9101.jpg") })

        // 4. Repair restores exactly those, then a second look is clean.
        // The repair starts from the check's findings (no destination scan), and a check or
        // repair never writes the destination's backup database.
        XCTAssertEqual(try? Data(contentsOf: dbFile), dbBeforeChecks, "a check must not replace the destination's .pbsdb")
        try await SyncIntegrityService.repairPhotos(sync, identifiers: only, issues: noStill.issues)
        XCTAssertEqual(try? Data(contentsOf: dbFile), dbBeforeChecks, "a repair must not write a partial .pbsdb over the real one")
        XCTAssertTrue(fm.fileExists(atPath: primary.path), "still restored")
        XCTAssertTrue(fm.fileExists(atPath: motionFile.path), "motion restored")
        XCTAssertTrue(fm.fileExists(atPath: sidecarFile.path), "sidecar restored")
        XCTAssertEqual(try Data(contentsOf: primary).count, stillBytes.count, "restored byte-exact")
        let after = try await SyncIntegrityService.verifyPhotos(sync, onlyIdentifiers: only)
        XCTAssertEqual(after.issues.count, 0, "still broken after repair: \(after.issues.map(\.path))")
    }

    /// A pre-7.1 backup of an edited Live Photo has the still render but no
    /// rendered motion. Applying it would turn the Live Photo into a still, so
    /// the original Live Photo comes back instead, with a note.
    func testEditedLivePhotoWithoutRenderedMotionStaysLive() async throws {
        try await requirePhotosAccess()
        let pairing = UUID().uuidString
        let still = try LivePhotoFixture.writeStill(to: workDir.appendingPathComponent("IMG_7004.JPG"),
                                                    contentIdentifier: pairing, color: (0.6, 0.6, 0.1))
        let motion = try await LivePhotoFixture.writeMotion(to: workDir.appendingPathComponent("IMG_7004.MOV"),
                                                            contentIdentifier: pairing)
        let render = try LivePhotoFixture.writeStill(to: workDir.appendingPathComponent("FullSizeRender.JPG"),
                                                     contentIdentifier: pairing, color: (0.1, 0.6, 0.6))
        let plist: [String: Any] = [
            "adjustmentFormatIdentifier": "com.blainemiller.ReSpace.tests",
            "adjustmentFormatVersion": "1.0",
            "adjustmentData": Data("tint:teal".utf8),
        ]
        let adjustments = workDir.appendingPathComponent("Adjustments.plist")
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: adjustments)

        let result = await PhotosAssetCreator.create(
            files: [.photo: still, .pairedVideo: motion, .fullSizePhoto: render, .adjustmentData: adjustments],
            primaryRole: .photo, sidecar: nil, fallbackDate: Date(), fallbackLocation: nil,
            fallbackFavorite: false, originalFilename: "IMG_7004.JPG")
        guard case .success(let localIdentifier, let warnings) = result else {
            return XCTFail("creation failed: \(result)")
        }
        let asset = try XCTUnwrap(PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject)
        XCTAssertTrue(asset.mediaSubtypes.contains(.photoLive))
        XCTAssertFalse(asset.hasAdjustments)
        XCTAssertEqual(warnings.count, 1, "the skipped edit is reported")
    }

    private func userCollection(titled title: String, in list: PHCollectionList?) -> PHCollection? {
        let children = list.map { PHCollection.fetchCollections(in: $0, options: nil) }
            ?? PHCollection.fetchTopLevelUserCollections(with: nil)
        var match: PHCollection?
        children.enumerateObjects { collection, _, stop in
            if collection.localizedTitle == title { match = collection; stop.pointee = true }
        }
        return match
    }

    #endif
}

#if os(iOS) && targetEnvironment(simulator)
/// A restore source that must never be reached.
private struct UnreachableRestoreSource: PhotosRestoreSource {
    func list(remote: String, path: String) async throws -> [PhotosRestoreSourceEntry] {
        XCTFail("listed \(path) — an item already in Photos must not touch the remote")
        throw URLError(.notConnectedToInternet)
    }
    func download(remote: String, path: String, to destination: URL, offlineItemID: String?) async throws {
        XCTFail("downloaded \(path) — an item already in Photos must not touch the remote")
        throw URLError(.notConnectedToInternet)
    }
}

private final class PhotosProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [IntegrityProgress] = []
    func add(_ p: IntegrityProgress) { lock.lock(); items.append(p); lock.unlock() }
    var all: [IntegrityProgress] { lock.lock(); defer { lock.unlock() }; return items }
}

private final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// Writes a Live Photo pair the way the camera does: a still whose Apple
/// maker note (key 17) and a movie whose QuickTime metadata carry the same
/// content identifier, plus the still-image-time marker track.
private enum LivePhotoFixture {
    static func writeStill(to url: URL, contentIdentifier: String?, color: (CGFloat, CGFloat, CGFloat)) throws -> URL {
        let width = 64, height = 48
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = context.makeImage()!
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        var properties: [CFString: Any] = [:]
        if let contentIdentifier {
            properties[kCGImagePropertyMakerAppleDictionary] = ["17": contentIdentifier]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "LivePhotoFixture", code: 1)
        }
        return url
    }

    static func writeMotion(to url: URL, contentIdentifier: String) async throws -> URL {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let identifierItem = AVMutableMetadataItem()
        identifierItem.keySpace = .quickTimeMetadata
        identifierItem.key = "com.apple.quicktime.content.identifier" as NSString
        identifierItem.value = contentIdentifier as NSString
        identifierItem.dataType = "com.apple.metadata.datatype.UTF-8"
        writer.metadata = [identifierItem]

        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48,
        ])
        video.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 48,
        ])
        writer.add(video)

        let spec: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
                "mdta/com.apple.quicktime.still-image-time",
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
                "com.apple.metadata.datatype.int8",
        ]
        var description: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: kCFAllocatorDefault, metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &description)
        let metadataInput = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: description)
        let metadataAdaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: metadataInput)
        writer.add(metadataInput)

        guard writer.startWriting() else { throw writer.error ?? NSError(domain: "LivePhotoFixture", code: 2) }
        writer.startSession(atSourceTime: .zero)

        let stillTime = AVMutableMetadataItem()
        stillTime.key = "com.apple.quicktime.still-image-time" as NSString
        stillTime.keySpace = .quickTimeMetadata
        stillTime.value = 0 as NSNumber
        stillTime.dataType = "com.apple.metadata.datatype.int8"
        metadataAdaptor.append(AVTimedMetadataGroup(
            items: [stillTime], timeRange: CMTimeRange(start: CMTime(value: 15, timescale: 30),
                                                       duration: CMTime(value: 1, timescale: 30))))
        metadataInput.markAsFinished()

        for frame in 0..<30 {
            while !video.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            if let buffer {
                CVPixelBufferLockBaseAddress(buffer, [])
                memset(CVPixelBufferGetBaseAddress(buffer), Int32(frame * 8), CVPixelBufferGetDataSize(buffer))
                CVPixelBufferUnlockBaseAddress(buffer, [])
                adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
            }
        }
        video.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? NSError(domain: "LivePhotoFixture", code: 3) }
        return url
    }
}
#endif
