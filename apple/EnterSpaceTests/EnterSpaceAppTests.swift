//
//  EnterSpaceAppTests.swift
//  EnterSpaceTests
//
//  App-shell pieces that can run without launching services: the menu-bar
//  template image trimming and the AppDelegate's test-host detection.
//

#if os(macOS)
import AppKit
import XCTest
@testable import EnterSpace

@MainActor
final class EnterSpaceAppTests: XCTestCase {

    func testTrimmedTemplateImageIsASquareTemplateAroundTheGlyph() throws {
        let image = try XCTUnwrap(MenuBarLogoView.trimmedTemplateImage(named: "EnterSpaceSideBarSymbol"))
        XCTAssertTrue(image.isTemplate, "menu-bar glyphs must tint with the bar")
        XCTAssertGreaterThan(image.size.width, 0)
        XCTAssertEqual(image.size.width, image.size.height, accuracy: 0.001, "canvas is square")
    }

    func testTrimmedTemplateImagePaddingGrowsTheCanvas() throws {
        let tight = try XCTUnwrap(MenuBarLogoView.trimmedTemplateImage(named: "EnterSpaceSideBarSymbol", edgePaddingFraction: 0))
        let loose = try XCTUnwrap(MenuBarLogoView.trimmedTemplateImage(named: "EnterSpaceSideBarSymbol", edgePaddingFraction: 0.25))
        XCTAssertGreaterThan(loose.size.width, tight.size.width)
        XCTAssertEqual(loose.size.width / tight.size.width, 1.5, accuracy: 0.01, "side * (1 + 2 * 0.25)")
    }

    func testTrimmedTemplateImageForAMissingAssetIsNil() {
        XCTAssertNil(MenuBarLogoView.trimmedTemplateImage(named: "NoSuchAssetAnywhere"))
    }

    func testTheUnitTestHostIsRecognisedSoItNeverTouchesProductionServices() {
        XCTAssertTrue(AppDelegate.isXCTestHost)
    }
}
#endif
