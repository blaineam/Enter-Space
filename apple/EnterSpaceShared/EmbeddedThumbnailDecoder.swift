//
//  EmbeddedThumbnailDecoder.swift
//  EnterSpaceShared
//
//  Platform-neutral (ImageIO-only) thumbnail decoding for PARTIAL file
//  prefixes and complete image data — the shared reimplementation of the
//  verified-embedded techniques that live in the iOS/macOS-only
//  `EnterSpace/FileManager/RemoteThumbnailView.swift` loader, extracted so
//  the tvOS target can generate grid thumbnails on-device (the TV never
//  compiles that file).
//
//  The safety contract is identical to the original:
//   * `jpegThumbnail(fromComplete:)` decodes ONLY data known to be a whole
//     file — guarded by ImageIO's `statusComplete` plus a produced-size
//     sanity check, because truncated JPEG/HEIC entropy data decodes as
//     solid grey WITHOUT failing.
//   * `jpegThumbnail(fromVerifiedPrefix:)` decodes ONLY a provably complete
//     embedded thumbnail out of a ranged prefix: an embedded JPEG blob whose
//     SOI…EOI both sit inside the prefix, or a HEIF/HEIC thumbnail item
//     whose `iloc` extents are verified to lie fully inside the prefix. The
//     truncated main image is never handed to the decoder.
//
//  Results come back as encoded JPEG `Data` (not CGImage) so callers can
//  hop the decode off the main actor without moving a non-Sendable image
//  across isolation boundaries, and can seal the bytes straight into the
//  encrypted thumbnail mirror.
//

import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers

nonisolated enum EmbeddedThumbnailDecoder {

    // MARK: - Public API

    /// Downsampled JPEG thumbnail from data known to be a COMPLETE file
    /// (full fetch, or a ranged response that covered the whole file).
    /// Returns nil when the data doesn't parse to a complete image or the
    /// produced thumbnail's dimensions disagree with the source's reported
    /// pixel size (a decoder that padded a short frame).
    static func jpegThumbnail(fromComplete data: Data, maxPixelSize: CGFloat) -> Data? {
        guard let cg = downsampleComplete(data: data, maxPixelSize: maxPixelSize) else {
            return nil
        }
        return jpegData(cg)
    }

    /// Downsampled JPEG thumbnail decoded ONLY from a provably complete
    /// embedded preview inside a PARTIAL file prefix (see header). Returns
    /// nil when no verifiable embedded thumbnail exists in the prefix —
    /// callers then fall back to a full fetch or a placeholder.
    static func jpegThumbnail(fromVerifiedPrefix prefix: Data, maxPixelSize: CGFloat) -> Data? {
        let bytes = [UInt8](prefix)

        // The HOST container's EXIF orientation. An embedded preview blob is
        // decoded STANDALONE below, so ImageIO's WithTransform only sees the
        // blob's own (usually absent) orientation — camera files store the
        // rotate-90 flag on the container, and skipping it renders those
        // thumbnails sideways. Metadata parses fine from truncated data; the
        // upright pixels are baked BEFORE the JPEG re-encode so callers that
        // seal the bytes into a mirror persist the corrected image.
        let hostOrientation = exifOrientation(ofPrefix: prefix)

        // 1. JPEG-family containers (JPEG EXIF/MPF thumbs, TIFF-based RAW
        //    previews, CR3/RAF previews): every embedded SOI…EOI blob fully
        //    inside the prefix decodes as a standalone complete image.
        for range in embeddedJPEGBlobCandidates(in: bytes) {
            if let cg = downsampleComplete(data: Data(bytes[range]), maxPixelSize: maxPixelSize) {
                return jpegData(applyExifOrientation(hostOrientation, to: cg))
            }
        }

        // 2. HEIF/HEIC: only hand the prefix to ImageIO's embedded-thumbnail
        //    path once the thumbnail item's byte extents are verified to sit
        //    inside the prefix (partial HEIC otherwise decodes top tiles
        //    only and leaves the remainder grey).
        if isBMFFPrefix(bytes),
           HeifThumbContainmentCheck.thumbnailFullyContained(in: bytes),
           let cg = decodeEmbeddedThumbnailUnchecked(data: prefix, maxPixelSize: maxPixelSize) {
            return jpegData(cg)
        }

        return nil
    }

    /// EXIF orientation (1–8) of the container whose bytes start `prefix`.
    /// ImageIO first; when it can't report one (a truncated camera-RAW
    /// prefix often fails to parse as an image at all, which used to read as
    /// "upright" and rendered portrait shots sideways in the grid) the TIFF
    /// IFD0 Orientation tag is read directly. Defaults to 1 (upright).
    /// Mirrors RemoteThumbnailView.exifOrientation(ofPrefix:).
    static func exifOrientation(ofPrefix prefix: Data) -> Int {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        if let source = CGImageSourceCreateWithData(prefix as CFData, opts as CFDictionary),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let raw = props[kCGImagePropertyOrientation] as? UInt32,
           (1...8).contains(Int(raw)) {
            return Int(raw)
        }
        return tiffOrientation(in: prefix) ?? cr3Orientation(in: prefix) ?? 1
    }

    /// Orientation from a Canon CR3 (ISO-BMFF) prefix: the camera's rotation
    /// lives in the `CMT1` box, whose payload is a TIFF block (IFD0 carries
    /// the Orientation tag). ImageIO can't parse a truncated CR3, and the
    /// embedded PRVW preview is stored unrotated, so without this R5/R6/R3
    /// portrait shots render sideways in the grid.
    static func cr3Orientation(in data: Data) -> Int? {
        let b = [UInt8](data.prefix(1 << 20))
        guard b.count > 16, b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 else { return nil } // 'ftyp'
        var i = 8
        while i + 4 <= b.count - 8 {
            if b[i] == 0x43, b[i + 1] == 0x4D, b[i + 2] == 0x54, b[i + 3] == 0x31 { // 'CMT1'
                return tiffOrientation(in: Data(b[(i + 4)...]))
            }
            i += 1
        }
        return nil
    }

    /// Orientation (1–8) from a TIFF-structured header's IFD0 (CR2, NEF, ARW,
    /// DNG, ORF, RW2, PEF…). Pure byte parse — needs only the first IFD, so it
    /// works on a truncated prefix. nil when the data isn't TIFF-structured
    /// or IFD0 has no valid Orientation tag.
    static func tiffOrientation(in data: Data) -> Int? {
        let b = [UInt8](data.prefix(1 << 20))
        guard b.count >= 8 else { return nil }
        let little: Bool
        if b[0] == 0x49, b[1] == 0x49 { little = true }
        else if b[0] == 0x4D, b[1] == 0x4D { little = false }
        else { return nil }
        func u16(_ o: Int) -> Int? {
            guard o >= 0, o + 2 <= b.count else { return nil }
            return little ? Int(b[o]) | Int(b[o + 1]) << 8
                          : Int(b[o]) << 8 | Int(b[o + 1])
        }
        func u32(_ o: Int) -> Int? {
            guard o >= 0, o + 4 <= b.count else { return nil }
            return little
                ? Int(b[o]) | Int(b[o + 1]) << 8 | Int(b[o + 2]) << 16 | Int(b[o + 3]) << 24
                : Int(b[o]) << 24 | Int(b[o + 1]) << 16 | Int(b[o + 2]) << 8 | Int(b[o + 3])
        }
        guard let ifd = u32(4), let count = u16(ifd), count > 0, count < 512 else { return nil }
        for i in 0..<count {
            let e = ifd + 2 + i * 12
            guard let tag = u16(e) else { return nil }
            if tag == 0x0112 {
                guard let v = u16(e + 8), (1...8).contains(v) else { return nil }
                return v
            }
        }
        return nil
    }

    /// Bakes an EXIF orientation into the pixels. Orientation 1 returns the
    /// image untouched. Uses CoreImage's `oriented(forExifOrientation:)` —
    /// Apple's canonical mapping for all 8 cases. The previous hand-rolled
    /// CGAffineTransform table (mirrored from RemoteThumbnailView, since
    /// fixed the same way) got the 90°-rotation family subtly wrong, which
    /// rotated-wrong every portrait phone photo — orientation 6 is the
    /// single most common tag in the wild.
    private static let orientationContext = CIContext(options: [.cacheIntermediates: false])

    private static func applyExifOrientation(_ orientation: Int, to image: CGImage) -> CGImage {
        guard orientation != 1, (1...8).contains(orientation) else { return image }
        let oriented = CIImage(cgImage: image).oriented(forExifOrientation: Int32(orientation))
        return orientationContext.createCGImage(oriented, from: oriented.extent) ?? image
    }

    /// Whether an HTTP response to a `bytes=0-N` request actually covers the
    /// entire file. 200 = server sent the whole body. 206 = compare the
    /// Content-Range total ("bytes 0-N/Total") against what was received.
    /// Unparseable/absent header → assume partial (the conservative answer).
    static func responseCoversWholeFile(_ http: HTTPURLResponse, receivedBytes: Int) -> Bool {
        if http.statusCode == 200 { return true }
        guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              let slash = contentRange.lastIndex(of: "/"),
              let total = Int(contentRange[contentRange.index(after: slash)...]
                                .trimmingCharacters(in: .whitespaces)) else {
            return false
        }
        return receivedBytes >= total
    }

    // MARK: - Complete-data decode

    /// ImageIO downsample for data known to be COMPLETE. Two integrity
    /// guards, both cheap: `statusComplete` on index 0 (bytes that don't
    /// parse to a complete image are refused rather than pad-decoded), and
    /// the produced thumbnail's dimensions must agree with the source's
    /// reported pixel size (scaled, orientation-swap allowed).
    private static func downsampleComplete(data: Data, maxPixelSize: CGFloat) -> CGImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return nil
        }
        guard CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            return nil
        }
        var expectedW = 0
        var expectedH = 0
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            expectedW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
            expectedH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailFromImageAlways: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary),
              cg.width > 0, cg.height > 0 else {
            return nil
        }
        if expectedW > 0, expectedH > 0 {
            let maxDim = CGFloat(max(expectedW, expectedH))
            let scale = min(1.0, maxPixelSize / maxDim)
            let ew = (CGFloat(expectedW) * scale).rounded()
            let eh = (CGFloat(expectedH) * scale).rounded()
            let w = CGFloat(cg.width)
            let h = CGFloat(cg.height)
            let tolerance: CGFloat = 2
            let straight = abs(w - ew) <= tolerance && abs(h - eh) <= tolerance
            let swapped = abs(w - eh) <= tolerance && abs(h - ew) <= tolerance
            guard straight || swapped else { return nil }
        }
        return cg
    }

    /// Embedded-thumbnail-only ImageIO decode — NEITHER `FromImageAlways`
    /// NOR `FromImageIfAbsent` is set, so `CGImageSourceCreateThumbnailAtIndex`
    /// returns only a present embedded thumbnail and never decodes the main
    /// image. Callers MUST have verified the thumbnail bytes are fully
    /// contained in `data` first (ImageIO itself happily pad-decodes a
    /// truncated thumbnail item).
    private static func decodeEmbeddedThumbnailUnchecked(data: Data, maxPixelSize: CGFloat) -> CGImage? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary),
              cg.width > 0, cg.height > 0 else {
            return nil
        }
        return cg
    }

    /// Encode a decoded thumbnail back to JPEG so it can cross isolation
    /// boundaries as `Data` and be sealed into the encrypted mirror.
    private static func jpegData(_ image: CGImage, quality: CGFloat = 0.85) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: - Embedded JPEG blob scan

    /// Candidate byte ranges of complete embedded JPEGs inside a prefix:
    /// every SOI marker (0xFFD8FF, excluding offset 0 — that's the
    /// container's own truncated main image when the file is a JPEG) paired
    /// with the next few EOI markers (0xFFD9) after it. FF bytes inside JPEG
    /// entropy-coded data are always escaped (FF00/RSTn), so genuine SOI/EOI
    /// markers can only appear in metadata (rare false positives, e.g.
    /// MakerNote) — the validating decode weeds those out. Sorted
    /// largest-first so the highest-resolution preview wins.
    private static func embeddedJPEGBlobCandidates(in bytes: [UInt8]) -> [Range<Int>] {
        let n = bytes.count
        guard n > 8 else { return [] }
        var sois: [Int] = []
        var eois: [Int] = []
        var i = 1 // skip offset 0: the container's own SOI when the file is a JPEG
        while i < n - 1 {
            if bytes[i] == 0xFF {
                let marker = bytes[i + 1]
                if marker == 0xD8, i + 2 < n, bytes[i + 2] == 0xFF {
                    if sois.count < 32 { sois.append(i) }
                } else if marker == 0xD9 {
                    if eois.count < 64 { eois.append(i) }
                }
            }
            i += 1
        }
        guard !sois.isEmpty, !eois.isEmpty else { return [] }

        var ranges: [Range<Int>] = []
        for soi in sois {
            var paired = 0
            for eoi in eois where eoi > soi {
                let range = soi..<(eoi + 2)
                // A real thumbnail can't fit in fewer than ~128 bytes.
                if range.count >= 128 { ranges.append(range) }
                paired += 1
                if paired >= 3 { break }
            }
        }
        ranges.sort { $0.count > $1.count }
        if ranges.count > 10 { ranges.removeLast(ranges.count - 10) }
        return ranges
    }

    /// True when the data starts with an ISO-BMFF `ftyp` box (HEIF/HEIC
    /// family — also CR3/AVIF, for which the thumb check simply fails closed
    /// and the caller full-fetches).
    private static func isBMFFPrefix(_ bytes: [UInt8]) -> Bool {
        bytes.count >= 12 &&
        bytes[4] == 0x66 && bytes[5] == 0x74 && bytes[6] == 0x79 && bytes[7] == 0x70 // "ftyp"
    }
}

// MARK: - HEIF thumbnail containment check

/// Minimal ISO-BMFF (HEIF/HEIC) walk that answers ONE question: does this
/// (possibly truncated) file prefix fully contain the bytes of the embedded
/// thumbnail item — i.e. the item carrying a `thmb` reference to the primary
/// item? Only then is it safe to let ImageIO's embedded-thumbnail path
/// decode the prefix. Every parse anomaly (unknown construction method,
/// external data reference, malformed/truncated boxes, 64-bit overflow bait)
/// fails CLOSED (`false`) — the caller then falls back to fetching the full
/// file, which is always safe, just slower.
private nonisolated enum HeifThumbContainmentCheck {

    static func thumbnailFullyContained(in bytes: [UInt8]) -> Bool {
        // The `meta` box (which holds pitm/iref/iloc) must itself be fully
        // inside the prefix.
        guard let meta = findTopLevelBoxPayload(type: "meta", in: bytes) else { return false }
        // `meta` is a FullBox — 4 bytes of version/flags precede its children.
        guard meta.count > 4 else { return false }
        let children = childBoxPayloads(in: bytes, range: (meta.lowerBound + 4)..<meta.upperBound)
        guard let pitm = children["pitm"],
              let iref = children["iref"],
              let iloc = children["iloc"],
              let primaryID = parsePrimaryItemID(bytes, pitm),
              let thumbID = parseThumbItemID(bytes, iref, primaryID: primaryID) else {
            return false
        }
        return thumbExtentsContained(bytes, iloc, itemID: thumbID, prefixSize: bytes.count)
    }

    // MARK: Box walking

    private static func readU32(_ b: [UInt8], _ p: Int) -> Int? {
        guard p >= 0, p + 4 <= b.count else { return nil }
        return (Int(b[p]) << 24) | (Int(b[p + 1]) << 16) | (Int(b[p + 2]) << 8) | Int(b[p + 3])
    }

    private static func read4CC(_ b: [UInt8], _ p: Int) -> String? {
        guard p >= 0, p + 4 <= b.count else { return nil }
        return String(bytes: b[p..<(p + 4)], encoding: .ascii)
    }

    /// 64-bit big-endian read, refused if it wouldn't fit in Int (corrupt
    /// or adversarial sizes).
    private static func readU64(_ b: [UInt8], _ p: Int) -> Int? {
        guard p >= 0, p + 8 <= b.count, b[p] == 0, b[p + 1] < 0x80 else { return nil }
        var v = 0
        for i in 0..<8 { v = (v << 8) | Int(b[p + i]) }
        return v
    }

    /// Payload range (after the box header) of the first fully-contained
    /// top-level box of `type`. Nil if the box is absent or truncated by the
    /// prefix.
    private static func findTopLevelBoxPayload(type: String, in bytes: [UInt8]) -> Range<Int>? {
        var pos = 0
        let n = bytes.count
        while pos + 8 <= n {
            guard let size32 = readU32(bytes, pos), let t = read4CC(bytes, pos + 4) else { return nil }
            var header = 8
            var boxSize = size32
            if size32 == 1 {
                guard let large = readU64(bytes, pos + 8) else { return nil }
                boxSize = large
                header = 16
            } else if size32 == 0 {
                // "Extends to end of file" — unknowable from a prefix.
                return nil
            }
            guard boxSize >= header else { return nil }
            if t == type {
                guard pos <= n - boxSize else { return nil } // truncated by prefix
                return (pos + header)..<(pos + boxSize)
            }
            guard n - pos >= boxSize else { return nil } // next box starts past prefix
            pos += boxSize
        }
        return nil
    }

    /// Payload ranges of the direct child boxes inside `range`, keyed by 4CC
    /// (first occurrence wins — pitm/iref/iloc appear at most once).
    private static func childBoxPayloads(in bytes: [UInt8], range: Range<Int>) -> [String: Range<Int>] {
        var result: [String: Range<Int>] = [:]
        var pos = range.lowerBound
        while pos + 8 <= range.upperBound {
            guard let size32 = readU32(bytes, pos), let t = read4CC(bytes, pos + 4) else { break }
            var header = 8
            var boxSize = size32
            if size32 == 1 {
                guard let large = readU64(bytes, pos + 8) else { break }
                boxSize = large
                header = 16
            } else if size32 == 0 {
                boxSize = range.upperBound - pos
            }
            guard boxSize >= header, range.upperBound - pos >= boxSize else { break }
            if result[t] == nil {
                result[t] = (pos + header)..<(pos + boxSize)
            }
            pos += boxSize
        }
        return result
    }

    // MARK: Item boxes

    /// `pitm` — primary item id (u16 in version 0, u32 in version 1+).
    private static func parsePrimaryItemID(_ bytes: [UInt8], _ payload: Range<Int>) -> Int? {
        guard payload.count >= 6 else { return nil }
        let version = bytes[payload.lowerBound]
        if version == 0 {
            return (Int(bytes[payload.lowerBound + 4]) << 8) | Int(bytes[payload.lowerBound + 5])
        }
        return readU32(bytes, payload.lowerBound + 4)
    }

    /// `iref` — find the item that carries a `thmb` reference TO the primary
    /// item; that item is the embedded thumbnail.
    private static func parseThumbItemID(_ bytes: [UInt8], _ payload: Range<Int>, primaryID: Int) -> Int? {
        guard payload.count >= 4 else { return nil }
        let version = bytes[payload.lowerBound]
        let idSize = version == 0 ? 2 : 4
        func readID(_ p: Int) -> Int? {
            if idSize == 2 {
                guard p + 2 <= payload.upperBound else { return nil }
                return (Int(bytes[p]) << 8) | Int(bytes[p + 1])
            }
            guard p + 4 <= payload.upperBound else { return nil }
            return readU32(bytes, p)
        }
        var pos = payload.lowerBound + 4
        while pos + 8 <= payload.upperBound {
            guard let boxSize = readU32(bytes, pos), let t = read4CC(bytes, pos + 4),
                  boxSize >= 8, payload.upperBound - pos >= boxSize else { return nil }
            if t == "thmb" {
                let inner = pos + 8
                guard let fromID = readID(inner),
                      inner + idSize + 2 <= payload.upperBound else { return nil }
                let count = (Int(bytes[inner + idSize]) << 8) | Int(bytes[inner + idSize + 1])
                var toPos = inner + idSize + 2
                for _ in 0..<min(count, 64) {
                    guard let toID = readID(toPos) else { return nil }
                    if toID == primaryID { return fromID }
                    toPos += idSize
                }
            }
            pos += boxSize
        }
        return nil
    }

    /// `iloc` — locate `itemID`'s extents and check every one of them ends
    /// within the prefix. Construction method 0 (file offsets) is checked
    /// against the prefix length; method 1 (idat — lives inside the already
    /// fully-contained meta box) passes; method 2 / external data references
    /// / zero-length ("to EOF") extents fail closed.
    private static func thumbExtentsContained(_ bytes: [UInt8], _ payload: Range<Int>, itemID: Int, prefixSize: Int) -> Bool {
        var r = BigEndianByteReader(bytes, payload)
        guard let versionByte = r.u8(), r.skip(3),
              let sizesA = r.u8(), let sizesB = r.u8() else { return false }
        let version = versionByte
        let offsetSize = sizesA >> 4
        let lengthSize = sizesA & 0xF
        let baseOffsetSize = sizesB >> 4
        let indexSize = sizesB & 0xF
        guard [0, 4, 8].contains(offsetSize),
              [0, 4, 8].contains(lengthSize),
              [0, 4, 8].contains(baseOffsetSize) else { return false }

        let itemCount: Int
        if version < 2 {
            guard let c = r.uint(2) else { return false }
            itemCount = c
        } else {
            guard let c = r.uint(4) else { return false }
            itemCount = c
        }
        guard itemCount >= 0, itemCount < 4096 else { return false }

        for _ in 0..<itemCount {
            let id: Int
            if version < 2 {
                guard let v = r.uint(2) else { return false }
                id = v
            } else {
                guard let v = r.uint(4) else { return false }
                id = v
            }
            var constructionMethod = 0
            if version == 1 || version == 2 {
                guard let cm = r.uint(2) else { return false }
                constructionMethod = cm & 0xF
            }
            guard let dataRefIndex = r.uint(2),
                  let baseOffset = r.uint(baseOffsetSize),
                  let extentCount = r.uint(2),
                  extentCount >= 0, extentCount < 256 else { return false }

            let isTarget = (id == itemID)
            if isTarget {
                // Method 1 = extents live in the idat box inside meta, which
                // we already verified is fully contained. Method 2
                // (item-relative) is exotic — fail closed.
                if constructionMethod == 2 { return false }
                if dataRefIndex != 0 { return false } // external file
                if extentCount == 0 { return false }
            }
            for _ in 0..<extentCount {
                if (version == 1 || version == 2), indexSize > 0 {
                    guard r.skip(Int(indexSize)) else { return false }
                }
                guard let extentOffset = r.uint(Int(offsetSize)),
                      let extentLength = r.uint(Int(lengthSize)) else { return false }
                if isTarget, constructionMethod == 0 {
                    if extentLength == 0 { return false } // "to end of file"
                    // Cap each term before summing so hostile iloc values
                    // can't overflow Int (which would trap). Anything past
                    // 1 TiB is garbage for our purposes anyway.
                    let cap = 1 << 40
                    if baseOffset > cap || extentOffset > cap || extentLength > cap { return false }
                    if baseOffset + extentOffset + extentLength > prefixSize { return false }
                }
            }
            if isTarget { return true }
        }
        return false
    }
}

/// Bounds-checked big-endian reader over a byte range. Reads that would
/// cross the range end (or overflow Int) return nil so BMFF parsing on
/// corrupt input degrades to "not verifiable" instead of trapping.
private nonisolated struct BigEndianByteReader {
    private let bytes: [UInt8]
    private var pos: Int
    private let end: Int

    init(_ bytes: [UInt8], _ range: Range<Int>) {
        self.bytes = bytes
        self.pos = range.lowerBound
        self.end = range.upperBound
    }

    mutating func u8() -> Int? {
        guard pos < end else { return nil }
        defer { pos += 1 }
        return Int(bytes[pos])
    }

    mutating func skip(_ n: Int) -> Bool {
        guard n >= 0, end - pos >= n else { return false }
        pos += n
        return true
    }

    /// Big-endian unsigned integer of `n` bytes (0 → 0). Refuses values that
    /// would not fit in a non-negative Int.
    mutating func uint(_ n: Int) -> Int? {
        guard n >= 0, n <= 8, end - pos >= n else { return nil }
        var value = 0
        for i in 0..<n {
            guard value <= (Int.max >> 8) else { return nil }
            value = (value << 8) | Int(bytes[pos + i])
        }
        pos += n
        return value
    }
}
