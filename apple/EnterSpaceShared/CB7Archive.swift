//
//  CB7Archive.swift
//  Enter Space
//
//  CB7 (Comic Book 7-Zip) extractor backed by PLzmaSDK. Mirrors
//  CBZArchive's contract: per-open UUID folder under CBZArchive.cacheRoot,
//  flattened filenames, natural-sorted page list. Pages get cleaned up by
//  the gallery's `cleanupPath` mechanism when the user closes the window.
//
//  The PLzmaSDK import is guarded so this file still compiles in extension
//  targets (EnterSpaceFiles, EnterSpaceFilesUI) that don't link the
//  library — those targets don't open galleries, but the file lives in
//  the shared `FileManager` source folder.
//

import Foundation
import CryptoKit

#if canImport(PLzmaSDK)
import PLzmaSDK
#endif

nonisolated enum CB7Archive {

    enum CB7Error: LocalizedError {
        case fileNotFound
        case readFailed
        case noPagesFound
        case notSupported
        case decoderFailure(String)

        var errorDescription: String? {
            switch self {
            case .fileNotFound: return "CB7 file does not exist"
            case .readFailed: return "Could not read CB7 archive"
            case .noPagesFound: return "No image pages were found in the CB7"
            case .notSupported: return "7-Zip support is not available in this build"
            case .decoderFailure(let msg): return "Failed to decode CB7 archive: \(msg)"
            }
        }
    }

    /// Extract a CB7 (7-Zip) archive into a fresh per-open folder under
    /// CBZArchive's cache root. Returns (folderURL, orderedPageFilenames)
    /// with flattened names sorted in natural reading order.
    ///
    /// When `encryptionKey` is non-nil, pages are extracted into memory
    /// (one at a time, via a per-page memory-backed PLzmaSDK `OutStream`)
    /// and then AES-GCM-sealed before being written to disk. Plaintext
    /// page bytes never touch the filesystem. Without a key we use the
    /// faster file-backed `OutStream(path:)` path that lets PLzmaSDK
    /// stream straight to disk.
    static func extract(sevenZipURL: URL,
                        encryptionKey: SymmetricKey? = nil) throws -> (folderURL: URL, pages: [String]) {
        #if canImport(PLzmaSDK)
        guard FileManager.default.fileExists(atPath: sevenZipURL.path) else {
            throw CB7Error.fileNotFound
        }
        guard let root = CBZArchive.cacheRoot() else {
            throw CB7Error.readFailed
        }
        let destDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        do {
            // PLzmaSDK opens via an InStream. The path-based initializer
            // memory-maps the archive so we avoid loading the whole file
            // into Swift Data.
            let inStream = try InStream(path: try Path(sevenZipURL.path))
            let decoder = try Decoder(stream: inStream, fileType: .sevenZ)
            guard try decoder.open() else {
                try? FileManager.default.removeItem(at: destDir)
                throw CB7Error.decoderFailure("decoder.open() returned false")
            }

            let items = try decoder.items()
            var extracted: [(name: String, index: Size)] = []
            for i in 0..<items.count {
                let item = try items.item(at: i)
                if item.isDir { continue }
                let path = try item.path().description
                let lower = (path as NSString).lastPathComponent.lowercased()
                if lower.hasPrefix("._") || lower == ".ds_store" { continue }
                if path.hasPrefix("__MACOSX/") { continue }
                let ext = (lower as NSString).pathExtension
                guard CBZArchive.pageExtensions.contains(ext) else { continue }
                extracted.append((path, i))
            }

            guard !extracted.isEmpty else {
                try? FileManager.default.removeItem(at: destDir)
                throw CB7Error.noPagesFound
            }

            var flattenedNames: [String] = []
            if encryptionKey == nil {
                // Plaintext path. File-backed OutStreams so PLzmaSDK writes
                // each page directly to its target file as it decodes —
                // peak memory is the per-block decode buffer regardless of
                // total archive size or page count. Important for Apple TV.
                let array = try ItemOutStreamArray()
                for entry in extracted {
                    let flattened = entry.name
                        .replacingOccurrences(of: "/", with: "__")
                        .replacingOccurrences(of: "\\", with: "__")
                    let pageURL = destDir.appendingPathComponent(flattened)
                    let item = try items.item(at: entry.index)
                    let out = try OutStream(path: try Path(pageURL.path))
                    try array.add(item: item, stream: out)
                    flattenedNames.append(flattened)
                }
                _ = try decoder.extract(itemsToStreams: array)
            } else {
                // Encrypted path. PLzmaSDK can't seal the bytes inside its
                // file-backed OutStream, and AES-GCM needs the whole
                // plaintext to compute the auth tag, so we extract each
                // page through a memory-backed OutStream, seal in memory,
                // then write the ciphertext to disk. Peak memory is one
                // page (typically a few MB) regardless of archive size —
                // still OOM-safe on Apple TV.
                for entry in extracted {
                    let flattened = entry.name
                        .replacingOccurrences(of: "/", with: "__")
                        .replacingOccurrences(of: "\\", with: "__")
                    let pageURL = destDir.appendingPathComponent(flattened)
                    let item = try items.item(at: entry.index)
                    let out = try OutStream()
                    let array = try ItemOutStreamArray()
                    try array.add(item: item, stream: out)
                    _ = try decoder.extract(itemsToStreams: array)
                    let plaintext = try out.copyContent()
                    try CBZArchive.writePageBytes(plaintext, to: pageURL, key: encryptionKey)
                    flattenedNames.append(flattened)
                }
            }

            flattenedNames.sort { naturalCompare($0, $1) }
            return (destDir, flattenedNames)
        } catch let err as CB7Error {
            throw err
        } catch {
            try? FileManager.default.removeItem(at: destDir)
            throw CB7Error.decoderFailure(error.localizedDescription)
        }
        #else
        throw CB7Error.notSupported
        #endif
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
