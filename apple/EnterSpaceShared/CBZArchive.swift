//
//  CBZArchive.swift
//  Enter Space
//
//  Minimal pure-Swift reader for CBZ (Comic Book Zip) archives. Parses the
//  ZIP central directory and extracts image entries into a destination
//  folder so the Media Gallery can present them as a normal folder of
//  pages. Supports STORE (method 0) and DEFLATE (method 8) — the only two
//  compression methods used in practice by comic readers. No ZIP64 / no
//  encryption / no spanning — comic archives don't use those.
//

import Foundation
import Compression
import CryptoKit

nonisolated enum CBZArchive {

    enum CBZError: LocalizedError {
        case fileNotFound
        case readFailed
        case invalidArchive
        case unsupportedZip64
        case unsupportedCompression(UInt16)
        case decompressionFailed
        case noPagesFound

        var errorDescription: String? {
            switch self {
            case .fileNotFound: return "CBZ file does not exist"
            case .readFailed: return "Could not read CBZ archive"
            case .invalidArchive: return "File is not a valid CBZ archive"
            case .unsupportedZip64: return "ZIP64 archives are not supported"
            case .unsupportedCompression(let m): return "Unsupported ZIP compression method (\(m))"
            case .decompressionFailed: return "Failed to decompress a page in the CBZ"
            case .noPagesFound: return "No image pages were found in the CBZ"
            }
        }
    }

    /// One entry from the ZIP central directory. Filenames keep their
    /// archive-relative path so the natural-sort step can use the full
    /// path (folder-organised comics put pages under subfolders that
    /// matter for ordering). 64-bit sizes/offset so we transparently
    /// handle ZIP64 archives.
    private struct Entry {
        let archivePath: String
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let compressionMethod: UInt16
        let localHeaderOffset: UInt64
        let isDirectory: Bool
    }

    /// Image extensions recognised as comic pages. Subset of the gallery's
    /// image set on purpose — animated GIF / WEBP pages are common in
    /// motion comics, and RAW / Photoshop files aren't relevant here.
    /// Shared across CBZ / CBT extractors.
    static let pageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "heic", "heif",
        "bmp", "tiff", "tif", "avif", "jxl"
    ]

    // MARK: - Public API

    /// General-purpose extraction: unpack EVERY entry of the zip at `zipURL`
    /// into `destDir`, preserving the archive's relative folder structure.
    /// Returns the list of written relative paths. Used by the Request Files
    /// receiver to unpack an uploaded batch zip into the destination folder.
    /// Path traversal is blocked (entries escaping destDir are skipped).
    static func extractAll(zipURL: URL, into destDir: URL) throws -> [String] {
        let handle = try FileHandle(forReadingFrom: zipURL)
        defer { try? handle.close() }
        let entries = try readCentralDirectory(from: handle)
        var written: [String] = []
        for entry in entries where !entry.isDirectory {
            let name = entry.archivePath
            let lower = (name as NSString).lastPathComponent.lowercased()
            if lower.hasPrefix("._") || lower == ".ds_store" { continue }
            if name.hasPrefix("__MACOSX/") { continue }

            // Zip-slip guard at the NAME level (path-canonicalization is
            // unreliable across the /tmp↔/private/tmp symlink): reject
            // absolute paths and any ".." traversal component.
            let comps = name.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if name.hasPrefix("/") || comps.contains("..") || comps.isEmpty { continue }

            let target = comps.reduce(destDir) { $0.appendingPathComponent($1) }
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try extractEntry(entry, from: handle, to: target, encryptionKey: nil)
            written.append(comps.joined(separator: "/"))
        }
        return written
    }

    /// Returns the cache directory we extract CBZ contents into. Sibling
    /// of the existing MediaStreamCache. The gallery wipes per-archive
    /// folders on close; the TTL sweep is a safety net for crash-orphaned
    /// extractions.
    static func cacheRoot() -> URL? {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("CBZCache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: base.path) {
            do {
                try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            } catch {
                print("CBZArchive: failed to create cache root: \(error)")
                return nil
            }
        }
        cleanupOldArchives(in: base, olderThan: 24 * 3600)
        return base
    }

    /// Extract the CBZ at `zipURL` into a fresh per-open folder under
    /// `cacheRoot()`. Returns (folderURL, orderedPageFilenames). Pages are
    /// written with flattened filenames (path separators in the archive
    /// replaced with `__`) so they sit in a single folder the gallery can
    /// list directly. The returned filenames are sorted using natural
    /// (page-number-aware) ordering so "page2.jpg" comes before
    /// "page10.jpg". The folder is meant to be wiped by the caller on
    /// gallery close — see `MediaGalleryTarget.cleanupPath`.
    ///
    /// When `encryptionKey` is non-nil, each page's plaintext bytes are
    /// AES-GCM-sealed in memory before being written, so the disk never
    /// holds a readable page image. The plaintext file extension is kept
    /// on the on-disk filename only for natural sort + downstream type
    /// detection — the bytes are ciphertext (12-byte nonce + ciphertext +
    /// 16-byte tag, per `AES.GCM.SealedBox.combined`).
    static func extract(zipURL: URL,
                        encryptionKey: SymmetricKey? = nil) throws -> (folderURL: URL, pages: [String]) {
        guard FileManager.default.fileExists(atPath: zipURL.path) else {
            throw CBZError.fileNotFound
        }
        guard let root = cacheRoot() else {
            throw CBZError.readFailed
        }

        // Fresh UUID-named folder per open. Concurrent opens of the same
        // archive don't collide; close-time cleanup deletes exactly the
        // folder it owns.
        let destDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: zipURL)
        } catch {
            throw CBZError.readFailed
        }
        defer { try? handle.close() }

        let entries = try readCentralDirectory(from: handle)
        var extractedPages: [String] = []

        for entry in entries where !entry.isDirectory {
            let nameLower = (entry.archivePath as NSString).lastPathComponent.lowercased()
            // Skip macOS resource forks and dot-underscore companions.
            if nameLower.hasPrefix("._") || nameLower == ".ds_store" { continue }
            // Skip __MACOSX/ entries.
            if entry.archivePath.hasPrefix("__MACOSX/") { continue }
            let ext = (nameLower as NSString).pathExtension
            guard pageExtensions.contains(ext) else { continue }

            let flattened = entry.archivePath
                .replacingOccurrences(of: "/", with: "__")
                .replacingOccurrences(of: "\\", with: "__")
            let pageURL = destDir.appendingPathComponent(flattened)

            do {
                try extractEntry(entry, from: handle, to: pageURL, encryptionKey: encryptionKey)
                extractedPages.append(flattened)
            } catch {
                print("CBZArchive: failed to extract \(entry.archivePath): \(error)")
                // Continue — a single bad page shouldn't tank the whole archive.
            }
        }

        guard !extractedPages.isEmpty else {
            try? FileManager.default.removeItem(at: destDir)
            throw CBZError.noPagesFound
        }

        extractedPages.sort { naturalCompare($0, $1) }
        return (destDir, extractedPages)
    }

    // MARK: - ZIP parsing

    /// Locate the End-of-Central-Directory record by scanning backwards
    /// from the file's tail (the comment field can be up to 64KB). If the
    /// EOCD has ZIP64 sentinel values (0xFFFFFFFF / 0xFFFF), follow the
    /// ZIP64 EOCD Locator (right before the EOCD) to the ZIP64 EOCD
    /// Record for 64-bit central-directory metadata.
    private static func readCentralDirectory(from handle: FileHandle) throws -> [Entry] {
        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
        } catch {
            throw CBZError.readFailed
        }
        guard fileSize >= 22 else { throw CBZError.invalidArchive }

        // Read the last 64KB + 22 bytes to be sure we catch the EOCD even
        // with a maximum-length comment. Plus 20 more for the ZIP64 EOCD
        // Locator that sits immediately before the regular EOCD in ZIP64
        // archives.
        let scanLength = min(fileSize, UInt64(64 * 1024) + 22 + 20)
        let scanStart = fileSize - scanLength
        do {
            try handle.seek(toOffset: scanStart)
        } catch {
            throw CBZError.readFailed
        }
        guard let tail = try? handle.read(upToCount: Int(scanLength)), tail.count == Int(scanLength) else {
            throw CBZError.readFailed
        }

        // Search for the EOCD signature 0x06054b50 (little-endian "PK\x05\x06").
        var eocdOffset: Int? = nil
        let sig: [UInt8] = [0x50, 0x4b, 0x05, 0x06]
        if tail.count >= 4 {
            var i = tail.count - 22
            while i >= 0 {
                if tail[i] == sig[0] && tail[i+1] == sig[1] && tail[i+2] == sig[2] && tail[i+3] == sig[3] {
                    eocdOffset = i
                    break
                }
                i -= 1
            }
        }
        guard let eocdLocal = eocdOffset else { throw CBZError.invalidArchive }
        guard eocdLocal + 22 <= tail.count else { throw CBZError.invalidArchive }

        var totalEntries: UInt64 = UInt64(readUInt16(tail, eocdLocal + 10))
        var cdSize: UInt64 = UInt64(readUInt32(tail, eocdLocal + 12))
        var cdOffset: UInt64 = UInt64(readUInt32(tail, eocdLocal + 16))

        // ZIP64 promotion. Any sentinel value in the regular EOCD means the
        // real number lives in the ZIP64 EOCD Record. The ZIP64 EOCD
        // Locator (sig 0x07064b50, 20 bytes) sits immediately before the
        // regular EOCD and points at the ZIP64 EOCD Record (sig
        // 0x06064b50). Walk that chain to recover the 64-bit values.
        if cdOffset == 0xFFFFFFFF || cdSize == 0xFFFFFFFF || totalEntries == 0xFFFF {
            let locatorLocal = eocdLocal - 20
            guard locatorLocal >= 0 else { throw CBZError.invalidArchive }
            let locSig: [UInt8] = [0x50, 0x4b, 0x06, 0x07]
            guard tail[locatorLocal] == locSig[0],
                  tail[locatorLocal + 1] == locSig[1],
                  tail[locatorLocal + 2] == locSig[2],
                  tail[locatorLocal + 3] == locSig[3] else {
                throw CBZError.invalidArchive
            }
            let zip64EocdOffset = readUInt64(tail, locatorLocal + 8)

            // Read the ZIP64 End of Central Directory Record (56 bytes minimum,
            // plus optional extensible data field that we ignore).
            try handle.seek(toOffset: zip64EocdOffset)
            guard let z64eocd = try? handle.read(upToCount: 56), z64eocd.count == 56 else {
                throw CBZError.readFailed
            }
            let z64Sig: [UInt8] = [0x50, 0x4b, 0x06, 0x06]
            guard z64eocd[0] == z64Sig[0], z64eocd[1] == z64Sig[1],
                  z64eocd[2] == z64Sig[2], z64eocd[3] == z64Sig[3] else {
                throw CBZError.invalidArchive
            }
            totalEntries = readUInt64(z64eocd, 32)
            cdSize = readUInt64(z64eocd, 40)
            cdOffset = readUInt64(z64eocd, 48)
        }

        // Read the central directory in one shot. Cap at Int.max so we
        // don't try to allocate something bonkers on a malformed archive.
        guard cdSize <= UInt64(Int.max) else { throw CBZError.invalidArchive }
        do {
            try handle.seek(toOffset: cdOffset)
        } catch {
            throw CBZError.readFailed
        }
        guard let cdData = try? handle.read(upToCount: Int(cdSize)), cdData.count == Int(cdSize) else {
            throw CBZError.readFailed
        }

        var entries: [Entry] = []
        var p = 0
        let cdSig: [UInt8] = [0x50, 0x4b, 0x01, 0x02]
        while p + 46 <= cdData.count {
            if !(cdData[p] == cdSig[0] && cdData[p+1] == cdSig[1] && cdData[p+2] == cdSig[2] && cdData[p+3] == cdSig[3]) {
                break
            }
            let compressionMethod = readUInt16(cdData, p + 10)
            var compressedSize: UInt64 = UInt64(readUInt32(cdData, p + 20))
            var uncompressedSize: UInt64 = UInt64(readUInt32(cdData, p + 24))
            let nameLen = Int(readUInt16(cdData, p + 28))
            let extraLen = Int(readUInt16(cdData, p + 30))
            let commentLen = Int(readUInt16(cdData, p + 32))
            var localOffset: UInt64 = UInt64(readUInt32(cdData, p + 42))

            guard p + 46 + nameLen + extraLen <= cdData.count else { break }
            let nameRange = (p + 46) ..< (p + 46 + nameLen)
            let nameData = cdData.subdata(in: nameRange)
            let archivePath = String(data: nameData, encoding: .utf8)
                ?? String(data: nameData, encoding: .isoLatin1)
                ?? ""

            // ZIP64 extra field (id 0x0001) carries the real 64-bit values for
            // whichever 32-bit fields were 0xFFFFFFFF, in the fixed order:
            // uncompressed, compressed, localOffset, diskStart.
            if compressedSize == 0xFFFFFFFF || uncompressedSize == 0xFFFFFFFF || localOffset == 0xFFFFFFFF {
                let extraStart = p + 46 + nameLen
                let extraEnd = extraStart + extraLen
                let z64 = findExtraField(in: cdData, start: extraStart, end: extraEnd, headerId: 0x0001)
                if let (z64Offset, z64Len) = z64 {
                    var cursor = z64Offset
                    let limit = z64Offset + z64Len
                    if uncompressedSize == 0xFFFFFFFF, cursor + 8 <= limit {
                        uncompressedSize = readUInt64(cdData, cursor); cursor += 8
                    }
                    if compressedSize == 0xFFFFFFFF, cursor + 8 <= limit {
                        compressedSize = readUInt64(cdData, cursor); cursor += 8
                    }
                    if localOffset == 0xFFFFFFFF, cursor + 8 <= limit {
                        localOffset = readUInt64(cdData, cursor); cursor += 8
                    }
                } else {
                    throw CBZError.invalidArchive
                }
            }

            let isDir = archivePath.hasSuffix("/")
            entries.append(Entry(
                archivePath: archivePath,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                compressionMethod: compressionMethod,
                localHeaderOffset: localOffset,
                isDirectory: isDir
            ))

            p += 46 + nameLen + extraLen + commentLen
            if UInt64(entries.count) >= totalEntries { break }
        }

        return entries
    }

    /// Scan a packed extra-fields blob for the first TLV chunk with the
    /// given header id. Returns (start, length) of the payload inside the
    /// blob, or nil if not found / malformed.
    private static func findExtraField(in data: Data, start: Int, end: Int, headerId: UInt16) -> (Int, Int)? {
        var p = start
        while p + 4 <= end {
            let id = readUInt16(data, p)
            let len = Int(readUInt16(data, p + 2))
            let payloadStart = p + 4
            let payloadEnd = payloadStart + len
            guard payloadEnd <= end else { return nil }
            if id == headerId { return (payloadStart, len) }
            p = payloadEnd
        }
        return nil
    }

    /// Read the local header for an entry to learn its actual file-data
    /// offset (the central-directory offset only points at the header),
    /// then read + decompress + (optionally encrypt) + write the file data.
    private static func extractEntry(_ entry: Entry,
                                     from handle: FileHandle,
                                     to destURL: URL,
                                     encryptionKey: SymmetricKey?) throws {
        // Read the 30-byte local header to discover the variable-length
        // name + extra fields, then seek to the file data.
        try handle.seek(toOffset: entry.localHeaderOffset)
        guard let header = try handle.read(upToCount: 30), header.count == 30 else {
            throw CBZError.readFailed
        }
        let lhSig: [UInt8] = [0x50, 0x4b, 0x03, 0x04]
        guard header[0] == lhSig[0] && header[1] == lhSig[1] && header[2] == lhSig[2] && header[3] == lhSig[3] else {
            throw CBZError.invalidArchive
        }
        let nameLen = Int(readUInt16(header, 26))
        let extraLen = Int(readUInt16(header, 28))
        let dataStart = entry.localHeaderOffset + 30 + UInt64(nameLen) + UInt64(extraLen)
        try handle.seek(toOffset: dataStart)

        // compressedSize can be huge for ZIP64 archives. Cap to Int.max so a
        // malformed archive can't request a multi-petabyte allocation.
        guard entry.compressedSize <= UInt64(Int.max) else { throw CBZError.invalidArchive }
        let compressedCount = Int(entry.compressedSize)
        guard let compressed = try handle.read(upToCount: compressedCount),
              compressed.count == compressedCount else {
            throw CBZError.readFailed
        }

        let uncompressed: Data
        switch entry.compressionMethod {
        case 0:
            uncompressed = compressed
        case 8:
            // expectedSize may exceed Int range only in pathological ZIP64
            // cases; in practice page images are small. Clamp to Int.max.
            let expected = entry.uncompressedSize <= UInt64(Int.max)
                ? Int(entry.uncompressedSize)
                : Int.max
            uncompressed = try inflate(compressed, expectedSize: expected)
        default:
            throw CBZError.unsupportedCompression(entry.compressionMethod)
        }

        try writePageBytes(uncompressed, to: destURL, key: encryptionKey)
    }

    /// Write page bytes to disk, encrypting first when a key is provided.
    /// Encryption uses AES-GCM with a fresh nonce per page (`AES.GCM.seal`
    /// generates one) — the SealedBox.combined format prepends the nonce
    /// and appends the auth tag, so the on-disk blob is self-describing
    /// to `AES.GCM.SealedBox(combined:)` at decrypt time.
    static func writePageBytes(_ plaintext: Data,
                               to destURL: URL,
                               key: SymmetricKey?) throws {
        if let key = key {
            let sealed = try AES.GCM.seal(plaintext, using: key)
            guard let combined = sealed.combined else {
                throw CBZError.readFailed
            }
            try combined.write(to: destURL, options: .atomic)
        } else {
            try plaintext.write(to: destURL, options: .atomic)
        }
    }

    /// Raw DEFLATE decompression via the Compression framework. ZIP uses
    /// the bare deflate stream — no zlib header — which matches
    /// COMPRESSION_ZLIB's expectations for `compression_decode_buffer`.
    private static func inflate(_ data: Data, expectedSize: Int) throws -> Data {
        // Some entries don't have the uncompressed size set (stream descriptors,
        // older writers); pad the output buffer aggressively in that case.
        let outCapacity = max(expectedSize, max(data.count * 8, 64 * 1024))
        var out = Data(count: outCapacity)

        let written: Int = out.withUnsafeMutableBytes { (outBuf: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes { (inBuf: UnsafeRawBufferPointer) -> Int in
                guard let outBase = outBuf.bindMemory(to: UInt8.self).baseAddress,
                      let inBase = inBuf.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_decode_buffer(outBase, outCapacity,
                                                 inBase, data.count,
                                                 nil, COMPRESSION_ZLIB)
            }
        }

        guard written > 0 else {
            throw CBZError.decompressionFailed
        }
        out.removeSubrange(written..<out.count)
        return out
    }

    // MARK: - Helpers

    private static func readUInt16(_ data: Data, _ offset: Int) -> UInt16 {
        let lo = UInt16(data[data.startIndex + offset])
        let hi = UInt16(data[data.startIndex + offset + 1])
        return lo | (hi << 8)
    }

    private static func readUInt32(_ data: Data, _ offset: Int) -> UInt32 {
        let b0 = UInt32(data[data.startIndex + offset])
        let b1 = UInt32(data[data.startIndex + offset + 1])
        let b2 = UInt32(data[data.startIndex + offset + 2])
        let b3 = UInt32(data[data.startIndex + offset + 3])
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    private static func readUInt64(_ data: Data, _ offset: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 {
            v |= UInt64(data[data.startIndex + offset + i]) << (8 * i)
        }
        return v
    }

    /// Page-number-aware compare. Splits each name into alternating digit /
    /// non-digit runs and compares run-by-run, so "page2" < "page10".
    private static func naturalCompare(_ a: String, _ b: String) -> Bool {
        let runsA = splitIntoRuns(a)
        let runsB = splitIntoRuns(b)
        for i in 0..<min(runsA.count, runsB.count) {
            let ra = runsA[i]
            let rb = runsB[i]
            if let ia = Int(ra), let ib = Int(rb) {
                if ia != ib { return ia < ib }
            } else {
                let cmp = ra.localizedCaseInsensitiveCompare(rb)
                if cmp != .orderedSame { return cmp == .orderedAscending }
            }
        }
        return runsA.count < runsB.count
    }

    private static func splitIntoRuns(_ s: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inDigits = false
        for ch in s {
            let isDigit = ch.isASCII && ch.isNumber
            if current.isEmpty {
                current.append(ch)
                inDigits = isDigit
            } else if isDigit == inDigits {
                current.append(ch)
            } else {
                result.append(current)
                current = String(ch)
                inDigits = isDigit
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    static func cleanupOldArchives(in dir: URL, olderThan seconds: TimeInterval) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-seconds)
        for item in items {
            guard let attrs = try? fm.attributesOfItem(atPath: item.path),
                  let mod = attrs[.modificationDate] as? Date else { continue }
            if mod < cutoff {
                try? fm.removeItem(at: item)
            }
        }
    }
}

