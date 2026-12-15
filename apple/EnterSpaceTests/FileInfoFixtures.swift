//
//  FileInfoFixtures.swift
//  EnterSpaceTests
//
//  Tiny, deterministic media for the Get Info tests: a JPEG carrying EXIF /
//  TIFF properties, a PCM WAV, an MP3 with an ID3 tag, and in-memory metadata
//  items. (The movie fixture is MediaFixtures.writeBlocksClip: AVAssetWriter's
//  input API is deprecated on macOS 27 and this target treats warnings as errors.)
//

import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest

enum FileInfoFixtures {

    /// 16x16 solid-colour JPEG with the given ImageIO property dictionaries merged in.
    static func jpeg(width: Int = 16, height: Int = 16, properties: [CFString: Any] = [:]) -> Data {
        let space = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = ctx.makeImage()!
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    static let cameraProperties: [CFString: Any] = [
        kCGImagePropertyExifDictionary: [
            kCGImagePropertyExifDateTimeOriginal: "2026:03:14 09:26:53",
            kCGImagePropertyExifExposureTime: 0.004,
            kCGImagePropertyExifFNumber: 2.8,
            kCGImagePropertyExifISOSpeedRatings: [200],
            kCGImagePropertyExifFocalLength: 35.0,
            kCGImagePropertyExifFocalLenIn35mmFilm: 52,
            kCGImagePropertyExifFlash: 1,
            kCGImagePropertyExifWhiteBalance: 0,
            kCGImagePropertyExifLensModel: "Test Lens 35mm"
        ] as [CFString: Any],
        kCGImagePropertyTIFFDictionary: [
            kCGImagePropertyTIFFMake: "Acme",
            kCGImagePropertyTIFFModel: "Cam 1",
            kCGImagePropertyTIFFSoftware: "Fixture 1.0"
        ] as [CFString: Any]
    ]

    /// Mono 16-bit PCM WAV of silence.
    static func wav(seconds: Double = 0.5, sampleRate: Int = 8000) -> Data {
        let frames = Int(seconds * Double(sampleRate))
        let dataSize = frames * 2
        var d = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataSize)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataSize)
        d.append(Data(count: dataSize))
        return d
    }

    /// An MP3 made of silent MPEG-1 Layer III frames behind an ID3v2.3 tag.
    static func mp3(title: String, artist: String, album: String, frames: Int = 40) -> Data {
        func frame(_ id: String, _ text: String) -> Data {
            var body = Data([0x00])             // ISO-8859-1
            body.append(Data(text.utf8))
            var f = Data(id.utf8)
            var size = UInt32(body.count).bigEndian
            f.append(Data(bytes: &size, count: 4))
            f.append(Data([0, 0]))
            f.append(body)
            return f
        }
        var tagBody = Data()
        tagBody.append(frame("TIT2", title))
        tagBody.append(frame("TPE1", artist))
        tagBody.append(frame("TALB", album))
        let n = tagBody.count
        let syncsafe = [UInt8((n >> 21) & 0x7F), UInt8((n >> 14) & 0x7F), UInt8((n >> 7) & 0x7F), UInt8(n & 0x7F)]
        var out = Data("ID3".utf8)
        out.append(contentsOf: [0x03, 0x00, 0x00])
        out.append(contentsOf: syncsafe)
        out.append(tagBody)
        // 128 kbps, 44.1 kHz, no padding: 417-byte frames.
        for _ in 0..<frames {
            out.append(contentsOf: [0xFF, 0xFB, 0x90, 0x00])
            out.append(Data(count: 413))
        }
        return out
    }

    /// A metadata item in the common key space (what `commonKey` reports).
    static func commonItem(_ key: AVMetadataKey, _ value: Any, type: String = "com.apple.metadata.datatype.UTF-8") -> AVMutableMetadataItem {
        let item = AVMutableMetadataItem()
        item.keySpace = .common
        item.key = key.rawValue as NSString
        item.dataType = type
        item.value = value as? (NSCopying & NSObjectProtocol)
        return item
    }

    /// A metadata item addressed by identifier (QuickTime keys).
    static func identifiedItem(_ identifier: AVMetadataIdentifier, _ value: Any, type: String = "com.apple.metadata.datatype.UTF-8") -> AVMutableMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.dataType = type
        item.value = value as? (NSCopying & NSObjectProtocol)
        return item
    }
}
