//
//  MenuBarGlyphTests.swift
//  EnterSpaceTests
//
//  The menu-bar icon must stay sharp while spinning. The old renderer baked a
//  bitmap and rotated it, so App Store / TestFlight builds showed a soft icon.
//  The glyph is now drawn from the vector symbol at whatever pixel density the
//  menu bar asks for; these tests pin that, and the indicator formatting.
//

#if os(macOS)
import AppKit
import XCTest
@testable import EnterSpace

final class MenuBarGlyphTests: XCTestCase {

    private func source() throws -> MenuBarGlyph.Source {
        try XCTUnwrap(MenuBarGlyph.source(named: "MenuBarSyncSymbol"), "sync symbol missing from the asset catalog")
    }

    /// Draw `image` into a bitmap of `scale`x pixel density and return alpha values.
    private func render(_ image: NSImage, scale: Int) throws -> (alpha: [UInt8], w: Int, h: Int) {
        let w = Int(image.size.width) * scale, h = Int(image.size.height) * scale
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        var alpha = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w { alpha[y * w + x] = UInt8((rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) * 255) } }
        return (alpha, w, h)
    }

    /// Share of the glyph's pixels that are anti-aliased edge (neither empty nor solid).
    private func edgeFraction(_ a: [UInt8]) -> Double {
        let covered = a.filter { $0 > 8 }.count
        guard covered > 0 else { return 1 }
        return Double(a.filter { $0 > 8 && $0 < 247 }.count) / Double(covered)
    }

    func testGlyphIsATemplateOfMenuBarHeight() throws {
        let img = MenuBarGlyph.image(try source(), degrees: 0, badges: [])
        XCTAssertTrue(img.isTemplate, "the menu bar must tint it for light / dark")
        XCTAssertEqual(img.size.height, MenuBarGlyph.height)
        XCTAssertEqual(img.size.width, MenuBarGlyph.height, "no badges: square")
    }

    func testBadgesWidenTheImage() throws {
        let src = try source()
        let none = MenuBarGlyph.image(src, degrees: 0, badges: []).size.width
        let two = MenuBarGlyph.image(src, degrees: 0, badges: ["circle.fill", "pause.fill"]).size.width
        XCTAssertGreaterThan(two, none)
    }

    func testSpinnerFramesAreRedrawnSharpAtEveryDensity() throws {
        let src = try source()
        for degrees in [0.0, 15.0, 45.0, 90.0, 137.0] {
            let img = MenuBarGlyph.image(src, degrees: CGFloat(degrees), badges: [])
            let one = try render(img, scale: 1), three = try render(img, scale: 3)
            XCTAssertGreaterThan(one.alpha.filter { $0 > 8 }.count, 0, "frame at \(degrees)° drew nothing")
            XCTAssertGreaterThan(three.alpha.filter { $0 > 8 }.count, 0)
            // Vector drawing: edge length grows with scale, area with scale², so the
            // anti-aliased share FALLS as density rises. A cached/rotated bitmap that
            // is merely scaled up keeps (or raises) it — that is the soft icon.
            XCTAssertLessThan(edgeFraction(three.alpha), edgeFraction(one.alpha),
                              "frame at \(degrees)° is not drawn natively at 3x — it would look soft")
        }
    }

    func testRotationActuallyMovesThePixels() throws {
        let src = try source()
        let a = try render(MenuBarGlyph.image(src, degrees: 0, badges: []), scale: 2).alpha
        let b = try render(MenuBarGlyph.image(src, degrees: 30, badges: []), scale: 2).alpha
        XCTAssertNotEqual(a, b)
    }

    func testIndicatorFormattingIsWholeNumbersWithOneLetter() {
        XCTAssertEqual(MenuBarStatusModel.compact(0), "0B")
        XCTAssertEqual(MenuBarStatusModel.compact(950), "950B")
        XCTAssertEqual(MenuBarStatusModel.compact(12_000), "12K")
        XCTAssertEqual(MenuBarStatusModel.compact(3_400_000), "3M", "no decimals: 3.4M rounds to 3M")
        XCTAssertEqual(MenuBarStatusModel.compact(3_600_000), "4M")
        XCTAssertEqual(MenuBarStatusModel.compact(12_900_000), "13M")
        XCTAssertEqual(MenuBarStatusModel.compact(327_400_000), "327M")
        XCTAssertEqual(MenuBarStatusModel.compact(2_000_000_000), "2G")
        XCTAssertEqual(MenuBarStatusModel.compact(1_250_000_000_000), "1T")
        XCTAssertEqual(MenuBarStatusModel.compact(4_000_000_000_000_000), "4P")
        XCTAssertEqual(MenuBarStatusModel.compact(999_600), "1M", "rolls over instead of reading 1000K")
        XCTAssertEqual(MenuBarStatusModel.compact(999.6), "1K")
        XCTAssertEqual(MenuBarStatusModel.compact(9e18), "9000P", "beyond P stays P")
        for v in [0.0, 999, 1_500, 80_000_000, 5e9, 7e14] {
            let text = MenuBarStatusModel.compact(v)
            XCTAssertFalse(text.contains(" "))
            XCTAssertFalse(text.contains("."), "whole numbers only")
        }
    }

    func testSpeedHasPerSecondAndTotalsDoNot() {
        XCTAssertEqual(MenuBarStatusModel.rate(12_900_000), "13M/s")
        XCTAssertEqual(MenuBarStatusModel.size(327_400_000), "327M")
        XCTAssertFalse(MenuBarStatusModel.size(327_400_000).contains("/"))
    }

    func testStackedTextWidensTheImageAndDrawsInk() throws {
        let src = try source()
        let plain = MenuBarGlyph.image(src, degrees: 0, badges: [])
        let stacked = MenuBarGlyph.image(src, degrees: 0, badges: [],
                                         columns: [["↑13M/s", "↓3M/s"], ["↑327M", "↓80M"]])
        XCTAssertGreaterThan(stacked.size.width, plain.size.width + 30)
        XCTAssertEqual(stacked.size.height, MenuBarGlyph.height, "two lines must fit the bar")
        // Ink in BOTH halves of the text area: upload on top, download below.
        let r = try render(stacked, scale: 2)
        let textStart = Int(plain.size.width) * 2 + 4
        func inkRows(_ rows: Range<Int>) -> Int {
            var n = 0
            for y in rows { for x in textStart..<r.w where r.alpha[y * r.w + x] > 8 { n += 1 } }
            return n
        }
        XCTAssertGreaterThan(inkRows(0..<(r.h / 2)), 20, "top line missing")
        XCTAssertGreaterThan(inkRows((r.h / 2)..<r.h), 20, "bottom line missing")
    }

    func testEveryIndicatorKeyIsDistinctAndNamed() {
        let keys = [MenuBarIndicatorKey.banners, MenuBarIndicatorKey.failedSyncs, MenuBarIndicatorKey.paused,
                    MenuBarIndicatorKey.speed, MenuBarIndicatorKey.totals24h]
        XCTAssertEqual(Set(keys).count, keys.count)
        XCTAssertTrue(keys.allSatisfy { $0.hasPrefix("menuBarShow") })
    }
}
#endif
