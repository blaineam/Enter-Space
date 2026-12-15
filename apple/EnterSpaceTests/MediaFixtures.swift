//
//  MediaFixtures.swift
//  EnterSpaceTests
//
//  Tiny generated images / audio / video for the Doppel + media tests. All
//  fixtures are written under a per-test temp directory, never real data.
//

import XCTest
import CoreGraphics
import ImageIO
import AVFoundation
import UniformTypeIdentifiers

enum MediaFixtures {

    enum Pattern { case hGradient, vGradient, checker, solid(UInt8), blocks(seed: UInt32) }

    static func tempDir(_ name: String = "media-fixture") -> URL {
        let u = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func cgImage(_ pattern: Pattern, size: Int = 64) -> CGImage {
        var px = [UInt8](repeating: 0, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let v: UInt8
                switch pattern {
                case .hGradient: v = UInt8(x * 255 / max(1, size - 1))
                case .vGradient: v = UInt8(y * 255 / max(1, size - 1))
                case .checker: v = ((x / (size / 8)) + (y / (size / 8))) % 2 == 0 ? 255 : 0
                case .solid(let s): v = s
                case .blocks(let seed):
                    // 8x8 grid of seeded pseudo-random gray cells: rich low-frequency structure
                    // (so the DCT hash is well-conditioned) that scales exactly with image size.
                    let cell = max(1, size / 8)
                    var h = seed &* 2_654_435_761 &+ UInt32(x / cell) &* 40_503 &+ UInt32(y / cell) &* 9_973
                    h ^= h >> 13; h = h &* 1_274_126_177; h ^= h >> 16
                    v = UInt8(h & 0xFF)
                }
                let i = (y * size + x) * 4
                px[i] = v; px[i + 1] = v; px[i + 2] = v; px[i + 3] = 255
            }
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: &px, width: size, height: size, bitsPerComponent: 8,
                            bytesPerRow: size * 4, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    @discardableResult
    static func writePNG(_ image: CGImage, to url: URL) -> URL {
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
        return url
    }

    /// Mono 16-bit WAV with a sine of `frequency` Hz.
    /// `endFrequency` (when set) makes it a linear chirp from `frequency` to `endFrequency`,
    /// which gives the audio fingerprint real temporal structure to hash.
    static func writeWAV(to url: URL, seconds: Double, frequency: Double, endFrequency: Double? = nil,
                         sampleRate: Double = 16_000, amplitude: Float = 0.5) throws {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true)!
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let n = AVAudioFrameCount(seconds * sampleRate)
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: n)!
        buf.frameLength = n
        let p = buf.floatChannelData![0]
        let f1 = endFrequency ?? frequency
        var phase = 0.0
        for i in 0..<Int(n) {
            let f = frequency + (f1 - frequency) * Double(i) / Double(max(1, Int(n) - 1))
            phase += 2 * Double.pi * f / sampleRate
            p[i] = amplitude * Float(sin(phase))
        }
        try file.write(from: buf)
    }

    /// A 64x64, 4 s, 4-frame H.264 QuickTime clip of 8x8 seeded gray blocks (`Pattern.blocks(seed: 7)`), embedded as
    /// bytes. (Generated once with AVAssetWriter; the writer's input-adaptor API is deprecated on
    /// macOS 27 and this target treats warnings as errors, so the fixture is data, not code.)
    static let blocksClipBase64 = "AAAAFGZ0eXBxdCAgAAAAAHF0ICAAAAAId2lkZQAAAbZtZGF0AAAANQYFLUdWStxcTEM/lO/FETzRQ6gBAAADAAEDAAADAAECAAYagAsAAAMAAAMAAJ4+DAORKwGAAAAA3yW4IAP/oGsEZJ/zK2UtxZKfJtgvLSPirS02ewXDIAO6WVUeRSmlbIwPRgZrtN0o+rqAK0PUaypOQ1C0t21gBITbD4Em0SmAjmSXeXZMeWlGCpLtgAQpvJhWK8jjsQh6TGXw7YDRSCcPNsqnwxvoBrlu1DRFqGePBA2ga/Hbi8xvAWcOz6nLZBTb7EQJR0+J9QSxoxwQddGt9xJHtOf07ULf1JCU1M01AC6QHf2GgF0alwP4BJ+AQieUPWmfzkoOxF0Y9V27S0UfN0UT00C0Cyd35+FUIwAAX2S0DAnwj4AAAAA1IeEMQj/xDKp3Pk/Vyg4B2atciwR1BSXqE7pVVff2KmdpfoBSh7/5UrNoc+oCAS9T2CNdhLQAAAAxIaiChCf/hR8DiuZTStzw0kQPmVy3OG9nK3TXT6ywHyWHCUSYk/Nv8XYPAsihVFssCAAAACABqMGI/5M743A8g5Wm3gaWjLtYI2m1qraSJRewXCCNnQAAA5Ztb292AAAAbG12aGQAAAAA5vMTcObzE3AAAAJYAAAJYAABAAABAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAADInRyYWsAAABcdGtoZAAAAA/m8xNw5vMTcAAAAAEAAAAAAAAJYAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAQAAAAEAAAAAAAER0YXB0AAAAFGNsZWYAAAAAAEAAAABAAAAAAAAUcHJvZgAAAAAAQAAAAEAAAAAAABRlbm9mAAAAAABAAAAAQAAAAAAAJGVkdHMAAAAcZWxzdAAAAAAAAAABAAAJYAAAAAAAAQAAAAACVm1kaWEAAAAgbWRoZAAAAADm8xNw5vMTcAAAAlgAAAlgVcQAAAAAADFoZGxyAAAAAG1obHJ2aWRlYXBwbAAAAAAAAAAAEENvcmUgTWVkaWEgVmlkZW8AAAH9bWluZgAAABR2bWhkAAAAAQBAgACAAIAAAAAAOGhkbHIAAAAAZGhscmFsaXNhcHBsAAAAAAAAAAAXQ29yZSBNZWRpYSBEYXRhIEhhbmRsZXIAAAAkZGluZgAAABxkcmVmAAAAAAAAAAEAAAAMYWxpcwAAAAEAAAGFc3RibAAAAJFzdHNkAAAAAAAAAAEAAACBYXZjMQAAAAAAAAABAAAAAAAAAAAAAAIAAAACAABAAEAASAAAAEgAAAAAAAAAAQVILjI2NAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABj//wAAACdhdmNDAWQADP/hAAwnZAAMrFZQw3gQYRQBAAQo7jyw/fj4AAAAAAAAAAAYc3R0cwAAAAAAAAABAAAABAAAAlgAAAAwY3R0cwAAAAAAAAAEAAAAAQAAAAAAAAABAAAEsAAAAAEAAAAAAAAAAf//+1AAAAAgY3NsZwAAAAAAAASw///7UAAABLAAAAAAAAAJYAAAABRzdHNzAAAAAAAAAAEAAAABAAAAEHNkdHAAAAAAIBAQGAAAABxzdHNjAAAAAAAAAAEAAAABAAAAAQAAAAEAAAAkc3RzegAAAAAAAAAAAAAABAAAARwAAAA5AAAANQAAACQAAAAgc3RjbwAAAAAAAAAEAAAAJAAAAUAAAAF5AAABrg=="

    @discardableResult
    static func writeBlocksClip(to url: URL) throws -> URL {
        try Data(base64Encoded: blocksClipBase64)!.write(to: url)
        return url
    }
}
