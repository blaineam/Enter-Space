//
//  CBTArchive.swift
//  Enter Space
//
//  Minimal pure-Swift reader for CBT (Comic Book TAR) archives. POSIX
//  ustar format with 512-byte headers + 512-byte-aligned file blocks.
//  CBT files almost always store images uncompressed (the JPEG/PNG bytes
//  are already compressed), so no entry-level decompression step is
//  required. Two consecutive zero blocks mark the end of the archive.
//

import Foundation
import CryptoKit

nonisolated enum CBTArchive {

    enum CBTError: LocalizedError {
        case fileNotFound
        case readFailed
        case invalidArchive
        case noPagesFound

        var errorDescription: String? {
            switch self {
            case .fileNotFound: return "CBT file does not exist"
            case .readFailed: return "Could not read CBT archive"
            case .invalidArchive: return "File is not a valid CBT archive"
            case .noPagesFound: return "No image pages were found in the CBT"
            }
        }
    }

    /// Extract a CBT archive into a fresh per-open folder under CBZ's cache
    /// root (so on-close cleanup and the TTL sweep treat both formats the
    /// same). Returns (folderURL, orderedPageFilenames). Filenames are
    /// flattened (path separators replaced with `__`) and naturally sorted.
    ///
    /// `encryptionKey` is forwarded to `writeEntry` so that — when
    /// non-nil — each page's plaintext bytes are sealed via AES-GCM
    /// before being written to disk. See `CBZArchive.writePageBytes`.
    static func extract(tarURL: URL,
                        encryptionKey: SymmetricKey? = nil) throws -> (folderURL: URL, pages: [String]) {
        guard FileManager.default.fileExists(atPath: tarURL.path) else {
            throw CBTError.fileNotFound
        }
        guard let root = CBZArchive.cacheRoot() else {
            throw CBTError.readFailed
        }
        let destDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: tarURL)
        } catch {
            throw CBTError.readFailed
        }
        defer { try? handle.close() }

        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
        } catch {
            throw CBTError.readFailed
        }

        var extractedPages: [String] = []
        var pendingLongName: String? = nil   // For GNU 'L' typeflag entries
        var offset: UInt64 = 0
        var consecutiveZeroBlocks = 0

        while offset + 512 <= fileSize {
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 512), header.count == 512 else {
                throw CBTError.readFailed
            }

            // End of archive: two consecutive 512-byte all-zero blocks.
            if header.allSatisfy({ $0 == 0 }) {
                consecutiveZeroBlocks += 1
                offset += 512
                if consecutiveZeroBlocks >= 2 { break }
                continue
            }
            consecutiveZeroBlocks = 0

            let entryName = pendingLongName ?? parseName(from: header)
            pendingLongName = nil
            let sizeBytes = parseSize(from: header)
            // TAR header layout: typeflag lives at byte offset 156
            // (0:name 100, 100:mode 8, 108:uid 8, 116:gid 8, 124:size 12,
            //  136:mtime 12, 148:checksum 8, 156:typeflag 1, ...).
            let typeflag = header[header.startIndex + 156]

            // 512-byte alignment of data area.
            let dataBlocks = (sizeBytes + 511) / 512
            let entryDataOffset = offset + 512
            let nextOffset = entryDataOffset + UInt64(dataBlocks) * 512

            switch typeflag {
            case 0x4C: // 'L' — GNU long filename: data is the actual entry name.
                if sizeBytes > 0 && sizeBytes < 8192 {
                    try handle.seek(toOffset: entryDataOffset)
                    if let nameData = try handle.read(upToCount: Int(sizeBytes)) {
                        // Strip trailing NULs.
                        let trimmed = nameData.prefix(while: { $0 != 0 })
                        pendingLongName = String(data: Data(trimmed), encoding: .utf8)
                            ?? String(data: Data(trimmed), encoding: .isoLatin1)
                    }
                }
            default:
                // Regular file ('0' or '\0' or '7'). Directories ('5'), symlinks ('1'/'2'),
                // and other types are skipped.
                let isRegular = (typeflag == 0 || typeflag == 0x30 || typeflag == 0x37)
                if isRegular,
                   let _ = entryName,
                   shouldExtract(name: entryName!) {
                    let nameLower = (entryName! as NSString).lastPathComponent.lowercased()
                    if !nameLower.hasPrefix("._") && nameLower != ".ds_store" {
                        let flattened = entryName!
                            .replacingOccurrences(of: "/", with: "__")
                            .replacingOccurrences(of: "\\", with: "__")
                        let pageURL = destDir.appendingPathComponent(flattened)
                        do {
                            try writeEntry(handle: handle,
                                           dataOffset: entryDataOffset,
                                           size: Int(sizeBytes),
                                           to: pageURL,
                                           encryptionKey: encryptionKey)
                            extractedPages.append(flattened)
                        } catch {
                            print("CBTArchive: failed to extract \(entryName!): \(error)")
                        }
                    }
                }
            }

            offset = nextOffset
        }

        guard !extractedPages.isEmpty else {
            try? FileManager.default.removeItem(at: destDir)
            throw CBTError.noPagesFound
        }

        extractedPages.sort { naturalCompare($0, $1) }
        return (destDir, extractedPages)
    }

    // MARK: - Header parsing

    /// Parse the entry name from a 512-byte TAR header. Supports both the
    /// legacy 100-byte name field and the POSIX ustar prefix (chars 345-500)
    /// for paths up to ~256 bytes. Long names beyond that go through the
    /// GNU 'L' typeflag path handled in the main loop.
    private static func parseName(from header: Data) -> String? {
        let nameField = header.subdata(in: 0..<100)
        let name = cString(from: nameField)

        // ustar magic at offset 257 = "ustar\0".
        let magicRange = 257..<263
        let isUstar = header.subdata(in: magicRange).starts(with: [0x75, 0x73, 0x74, 0x61, 0x72]) // "ustar"

        if isUstar {
            let prefixField = header.subdata(in: 345..<500)
            let prefix = cString(from: prefixField)
            if !prefix.isEmpty {
                return "\(prefix)/\(name)"
            }
        }
        return name.isEmpty ? nil : name
    }

    /// Parse the entry size from the 12-byte size field (offset 124). The
    /// field is normally octal ASCII, but GNU/star use base-256 when the
    /// high bit of byte 0 is set.
    private static func parseSize(from header: Data) -> UInt64 {
        let raw = header.subdata(in: 124..<136)
        let first = raw[raw.startIndex]
        if first & 0x80 != 0 {
            // Base-256 encoding: top bit + 11 bytes big-endian.
            var v: UInt64 = UInt64(first & 0x7F)
            for i in 1..<12 {
                v = (v << 8) | UInt64(raw[raw.startIndex + i])
            }
            return v
        }
        return parseOctal(raw)
    }

    /// Read a NUL/space-terminated octal ASCII number from a TAR field.
    private static func parseOctal(_ data: Data) -> UInt64 {
        var v: UInt64 = 0
        for byte in data {
            // Skip leading whitespace; stop on NUL or space terminator.
            if byte == 0 || byte == 0x20 { if v == 0 { continue } else { break } }
            guard byte >= 0x30 && byte <= 0x37 else { break }
            v = v * 8 + UInt64(byte - 0x30)
        }
        return v
    }

    private static func cString(from data: Data) -> String {
        let bytes = data.prefix(while: { $0 != 0 })
        return String(data: Data(bytes), encoding: .utf8)
            ?? String(data: Data(bytes), encoding: .isoLatin1)
            ?? ""
    }

    private static func shouldExtract(name: String) -> Bool {
        if name.hasPrefix("./") { /* fall through */ }
        if name.hasPrefix("__MACOSX/") || name.hasPrefix("PaxHeader/") { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return CBZArchive.pageExtensions.contains(ext)
    }

    private static func writeEntry(handle: FileHandle,
                                   dataOffset: UInt64,
                                   size: Int,
                                   to destURL: URL,
                                   encryptionKey: SymmetricKey?) throws {
        try handle.seek(toOffset: dataOffset)
        guard let payload = try handle.read(upToCount: size), payload.count == size else {
            throw CBTError.readFailed
        }
        try CBZArchive.writePageBytes(payload, to: destURL, key: encryptionKey)
    }

    // MARK: - Natural compare (shared semantics with CBZArchive)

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
}
