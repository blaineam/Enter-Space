//
//  RemoteThumbnailDecodeTests.swift
//  EnterSpaceTests
//
//  The pure decode half of the remote thumbnail loader: ImageIO downsampling of
//  complete data, extraction of a complete embedded JPEG out of a larger
//  container prefix (the ranged-read path), and EXIF orientation baking.
//  Generated images only; no network, no rclone listener.
//

import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import EnterSpace

final class RemoteThumbnailDecodeTests: XCTestCase {

    private func encoded(_ cg: CGImage, type: UTType = .jpeg, orientation: Int? = nil) -> Data {
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
        var props: [CFString: Any] = [:]
        if let orientation { props[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func pixels(_ image: _PlatformImage) -> (w: Int, h: Int) {
        #if canImport(UIKit)
        guard let cg = image.cgImage else { return (0, 0) }
        #else
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return (0, 0) }
        #endif
        return (cg.width, cg.height)
    }

    /// A wide, textured image (so JPEG isn't degenerate) of the requested pixel size.
    private func wide(_ w: Int, _ h: Int) -> CGImage {
        var px = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4
            px[i] = UInt8(x & 255); px[i + 1] = UInt8(y & 255); px[i + 2] = UInt8((x * y) & 255)
        } }
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    func testDownsampleShrinksToMaxPixelSizePreservingAspect() throws {
        let jpeg = encoded(wide(400, 200))
        let out = try XCTUnwrap(RemoteThumbnailLoader.downsample(data: jpeg, maxPixelSize: 100))
        let p = pixels(out)
        XCTAssertEqual(p.w, 100)
        XCTAssertEqual(p.h, 50)
    }

    func testDownsampleDoesNotUpscaleAndHandlesPNG() throws {
        let png = encoded(wide(64, 32), type: .png)
        let p = pixels(try XCTUnwrap(RemoteThumbnailLoader.downsample(data: png, maxPixelSize: 512)))
        XCTAssertEqual(p.w, 64)
        XCTAssertEqual(p.h, 32)
    }

    func testDownsampleAppliesExifOrientation() throws {
        // Stored 80x40 with orientation 6 (rotate 90): displays 40x80.
        let rotated = encoded(wide(80, 40), orientation: 6)
        let p = pixels(try XCTUnwrap(RemoteThumbnailLoader.downsample(data: rotated, maxPixelSize: 512)))
        XCTAssertEqual(p.w, 40)
        XCTAssertEqual(p.h, 80)
    }

    func testDownsampleRejectsGarbageAndEmpty() {
        XCTAssertNil(RemoteThumbnailLoader.downsample(data: Data(repeating: 7, count: 100), maxPixelSize: 100))
        XCTAssertNil(RemoteThumbnailLoader.downsample(data: Data(), maxPixelSize: 100))
    }

    func testEmbeddedJPEGIsExtractedFromALargerContainerPrefix() throws {
        // A container whose own bytes are opaque, with a COMPLETE JPEG somewhere inside it —
        // the shape of a RAW/MPF file's embedded preview within a ranged prefix.
        let blob = encoded(wide(300, 150))
        var container = Data(repeating: 0x11, count: 256)
        container.append(blob)
        container.append(Data(repeating: 0x22, count: 512))
        let out = try XCTUnwrap(RemoteThumbnailLoader.decodeVerifiedEmbeddedThumbnail(prefix: container, maxPixelSize: 100))
        let p = pixels(out)
        XCTAssertEqual(p.w, 100)
        XCTAssertEqual(p.h, 50)
    }

    /// A truncated TIFF-structured RAW whose IFD0 says "rotate 90" but that ImageIO
    /// can't parse as an image: the orientation must still be read from the tag.
    private func tiffRawPrefix(orientation: UInt16, littleEndian: Bool, blob: Data) -> Data {
        func u16(_ v: UInt16) -> [UInt8] { littleEndian ? [UInt8(v & 0xFF), UInt8(v >> 8)] : [UInt8(v >> 8), UInt8(v & 0xFF)] }
        func u32(_ v: UInt32) -> [UInt8] {
            littleEndian ? [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)]
                         : [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }
        var d = Data(littleEndian ? [0x49, 0x49] : [0x4D, 0x4D])
        d.append(contentsOf: u16(42)); d.append(contentsOf: u32(8))
        d.append(contentsOf: u16(1))                               // one IFD entry
        d.append(contentsOf: u16(0x0112)); d.append(contentsOf: u16(3))
        d.append(contentsOf: u32(1)); d.append(contentsOf: u16(orientation)); d.append(contentsOf: [0, 0])
        d.append(contentsOf: u32(0))                               // no next IFD
        d.append(Data(repeating: 0x11, count: 64))
        d.append(blob)
        d.append(Data(repeating: 0x22, count: 128))
        return d
    }

    func testRawPrefixOrientationFromTiffTagWhenImageIOCannotParse() throws {
        for little in [true, false] {
            let prefix = tiffRawPrefix(orientation: 6, littleEndian: little, blob: encoded(wide(300, 150)))
            XCTAssertEqual(RemoteThumbnailLoader.tiffOrientation(in: prefix), 6)
            // The orientation-less 300x150 preview must come out upright-rotated: 50x100.
            let out = try XCTUnwrap(RemoteThumbnailLoader.decodeVerifiedEmbeddedThumbnail(prefix: prefix, maxPixelSize: 100))
            let p = pixels(out)
            XCTAssertEqual(p.w, 50)
            XCTAssertEqual(p.h, 100)
        }
        XCTAssertNil(RemoteThumbnailLoader.tiffOrientation(in: Data(repeating: 0x33, count: 64)))
    }

    func testCR3OrientationFromCMT1Box() throws {
        // ftyp + a CMT1 box whose payload is a little TIFF (orientation 6), then an unrotated preview.
        let tiff = tiffRawPrefix(orientation: 6, littleEndian: true, blob: Data())
        var d = Data([0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, 0x63, 0x72, 0x78, 0x20, 0, 0, 0, 1, 0x63, 0x72, 0x78, 0x20, 0x69, 0x73, 0x6F, 0x6D])
        d.append(Data([0, 0, 0, 0x40, 0x43, 0x4D, 0x54, 0x31]))
        d.append(tiff)
        d.append(encoded(wide(300, 150)))
        d.append(Data(repeating: 0x22, count: 64))
        XCTAssertEqual(RemoteThumbnailLoader.cr3Orientation(in: d), 6)
        let out = try XCTUnwrap(RemoteThumbnailLoader.decodeVerifiedEmbeddedThumbnail(prefix: d, maxPixelSize: 100))
        let p = pixels(out)
        XCTAssertEqual(p.w, 50)
        XCTAssertEqual(p.h, 100)
    }

    func testNoCompleteEmbeddedThumbnailMeansNilSoTheCallerFullFetches() {
        XCTAssertNil(RemoteThumbnailLoader.decodeVerifiedEmbeddedThumbnail(prefix: Data(repeating: 0x33, count: 4096), maxPixelSize: 100))
        XCTAssertNil(RemoteThumbnailLoader.decodeVerifiedEmbeddedThumbnail(prefix: Data(), maxPixelSize: 100))
        // A JPEG cut off before its end-of-image marker is not a COMPLETE embedded blob.
        let blob = encoded(wide(300, 150))
        var truncated = Data(repeating: 0x11, count: 64)
        truncated.append(blob.prefix(blob.count / 2))
        XCTAssertNil(RemoteThumbnailLoader.decodeVerifiedEmbeddedThumbnail(prefix: truncated, maxPixelSize: 100))
    }

    func testExifOrientedSwapsAxesForQuarterTurnsAndPassesThroughOtherwise() throws {
        let cg = wide(40, 20)
        let identity = try XCTUnwrap(RemoteThumbnailLoader.exifOriented(cg, orientation: 1))
        XCTAssertEqual(identity.width, 40)
        for o in [5, 6, 7, 8] {
            let r = try XCTUnwrap(RemoteThumbnailLoader.exifOriented(cg, orientation: o))
            XCTAssertEqual(r.width, 20, "orientation \(o) is a quarter turn")
            XCTAssertEqual(r.height, 40)
        }
        for o in [2, 3, 4] {
            let r = try XCTUnwrap(RemoteThumbnailLoader.exifOriented(cg, orientation: o))
            XCTAssertEqual(r.width, 40, "orientation \(o) keeps the axes")
        }
        XCTAssertEqual(try XCTUnwrap(RemoteThumbnailLoader.exifOriented(cg, orientation: 9)).width, 40, "out-of-range tags are ignored")
    }
}

// MARK: - Type classification and ranged-response rules

final class RemoteThumbnailClassificationTests: XCTestCase {

    func testKindClassifiesByExtensionCaseInsensitively() {
        XCTAssertEqual(rtvKind(for: "IMG_0001.HEIC"), .image)
        XCTAssertEqual(rtvKind(for: "a.jpeg"), .image)
        XCTAssertEqual(rtvKind(for: "raw.CR3"), .image, "RAW is an image (embedded preview)")
        XCTAssertEqual(rtvKind(for: "clip.MKV"), .video)
        XCTAssertEqual(rtvKind(for: "song.flac"), .audio)
        XCTAssertEqual(rtvKind(for: "report.pdf"), .other)
        XCTAssertEqual(rtvKind(for: "noextension"), .other)
        XCTAssertEqual(rtvKind(for: ""), .other)
    }

    func testRawDetectionIsLimitedToCameraRawExtensions() {
        for name in ["a.dng", "a.CR2", "a.nef", "a.ARW", "a.raf", "a.x3f"] {
            XCTAssertTrue(rtvIsRaw(name), name)
        }
        for name in ["a.jpg", "a.heic", "a.tiff", "dng", "a.mov"] {
            XCTAssertFalse(rtvIsRaw(name), name)
        }
    }

    func testFallbackSymbolFollowsKindThenDocumentType() {
        XCTAssertEqual(rtvFallbackSymbol(for: .image, name: "x.png"), "photo")
        XCTAssertEqual(rtvFallbackSymbol(for: .video, name: "x.mp4"), "film")
        XCTAssertEqual(rtvFallbackSymbol(for: .audio, name: "x.mp3"), "music.note")
        XCTAssertEqual(rtvFallbackSymbol(for: .other, name: "x.PDF"), "doc.richtext")
        XCTAssertEqual(rtvFallbackSymbol(for: .other, name: "x.md"), "doc.text")
        XCTAssertEqual(rtvFallbackSymbol(for: .other, name: "x.7z"), "doc.zipper")
        XCTAssertEqual(rtvFallbackSymbol(for: .other, name: "x.bin"), "doc")
    }

    private func response(status: Int, contentRange: String? = nil) -> HTTPURLResponse {
        var headers: [String: String] = [:]
        if let contentRange { headers["Content-Range"] = contentRange }
        return HTTPURLResponse(url: URL(string: "https://127.0.0.1/x")!, statusCode: status,
                               httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    func testFullBodyResponseAlwaysCoversTheWholeFile() {
        XCTAssertTrue(RemoteThumbnailLoader.responseCoversWholeFile(response(status: 200), receivedBytes: 10))
    }

    func testPartialResponseCoversTheFileOnlyWhenReceivedReachesTheTotal() {
        let partial = response(status: 206, contentRange: "bytes 0-1023/1024")
        XCTAssertTrue(RemoteThumbnailLoader.responseCoversWholeFile(partial, receivedBytes: 1024))
        XCTAssertFalse(RemoteThumbnailLoader.responseCoversWholeFile(partial, receivedBytes: 512))
        let bigger = response(status: 206, contentRange: "bytes 0-262143/5000000")
        XCTAssertFalse(RemoteThumbnailLoader.responseCoversWholeFile(bigger, receivedBytes: 262_144))
    }

    func testMissingOrUnparseableContentRangeIsTreatedAsPartial() {
        XCTAssertFalse(RemoteThumbnailLoader.responseCoversWholeFile(response(status: 206), receivedBytes: 99))
        XCTAssertFalse(RemoteThumbnailLoader.responseCoversWholeFile(
            response(status: 206, contentRange: "bytes 0-9/*"), receivedBytes: 10), "unknown total is the conservative answer")
        XCTAssertFalse(RemoteThumbnailLoader.responseCoversWholeFile(
            response(status: 206, contentRange: "garbage"), receivedBytes: 10))
    }
}
