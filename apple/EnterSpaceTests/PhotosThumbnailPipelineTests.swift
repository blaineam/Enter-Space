//
//  PhotosThumbnailPipelineTests.swift
//  EnterSpaceTests
//
//  The Photos thumbnail backfill's preference switches and JPEG encoder, and
//  the rule for which timeline kinds get the video info panel.
//

import XCTest
import CoreGraphics
@testable import EnterSpace

final class PhotosThumbnailPipelineTests: XCTestCase {

    // MARK: Preferences (standard defaults; restored after each test)

    private var savedEnabled: Any?
    private var savedBattery: Any?

    override func setUp() {
        let d = UserDefaults.standard
        savedEnabled = d.object(forKey: PhotosThumbnailBackfillPrefs.enabledKey)
        savedBattery = d.object(forKey: PhotosThumbnailBackfillPrefs.onBatteryKey)
    }

    override func tearDown() {
        let d = UserDefaults.standard
        if let savedEnabled { d.set(savedEnabled, forKey: PhotosThumbnailBackfillPrefs.enabledKey) }
        else { d.removeObject(forKey: PhotosThumbnailBackfillPrefs.enabledKey) }
        if let savedBattery { d.set(savedBattery, forKey: PhotosThumbnailBackfillPrefs.onBatteryKey) }
        else { d.removeObject(forKey: PhotosThumbnailBackfillPrefs.onBatteryKey) }
    }

    func testBackfillDefaultsOnAndBatteryOff() {
        let d = UserDefaults.standard
        d.removeObject(forKey: PhotosThumbnailBackfillPrefs.enabledKey)
        d.removeObject(forKey: PhotosThumbnailBackfillPrefs.onBatteryKey)
        XCTAssertTrue(PhotosThumbnailBackfillPrefs.enabled, "an unset master switch means ON")
        XCTAssertFalse(PhotosThumbnailBackfillPrefs.allowOnBattery, "battery runs are opt-in")
    }

    func testBackfillSwitchesPersistAndCanBeTurnedOff() {
        PhotosThumbnailBackfillPrefs.enabled = false
        XCTAssertFalse(PhotosThumbnailBackfillPrefs.enabled)
        PhotosThumbnailBackfillPrefs.enabled = true
        XCTAssertTrue(PhotosThumbnailBackfillPrefs.enabled)
        PhotosThumbnailBackfillPrefs.allowOnBattery = true
        XCTAssertTrue(PhotosThumbnailBackfillPrefs.allowOnBattery)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: PhotosThumbnailBackfillPrefs.onBatteryKey))
    }

    // MARK: JPEG encoding

    func testJPEGDataEncodesARenderedThumbnail() throws {
        let cg = MediaFixtures.cgImage(.blocks(seed: 3), size: 48)
        #if canImport(UIKit)
        let image = _PlatformImage(cgImage: cg)
        #else
        let image = _PlatformImage(cgImage: cg, size: NSSize(width: 48, height: 48))
        #endif
        let data = try XCTUnwrap(PhotosThumbnailPipeline.jpegData(image))
        XCTAssertEqual(Array(data.prefix(2)), [0xFF, 0xD8], "JPEG SOI marker")
        let decoded = try XCTUnwrap(RemoteThumbnailLoader.downsample(data: data, maxPixelSize: 512))
        #if canImport(UIKit)
        XCTAssertEqual(decoded.cgImage?.width, 48)
        #else
        XCTAssertEqual(decoded.cgImage(forProposedRect: nil, context: nil, hints: nil)?.width, 48)
        #endif
        XCTAssertGreaterThan(PhotosThumbnailPipeline.mirrorPointSize, 0)
    }
}
