//
//  CBRArchive.swift
//  Enter Space
//
//  CBR (Comic Book RAR) extractor backed by UnrarKit (RARLAB unrar library,
//  wrapped in BSD-2-licensed Objective-C). Mirrors CBZArchive's contract:
//  per-open UUID folder under CBZArchive.cacheRoot, flattened filenames,
//  natural-sorted page list. Pages get cleaned up by the gallery's
//  `cleanupPath` mechanism when the user closes the window.
//
//  The UnrarKit import is guarded so this file still compiles in extension
//  targets (EnterSpaceFiles, EnterSpaceFilesUI) that don't link the
//  library — those targets don't open galleries, but the file lives in
//  the shared `FileManager` source folder.
//

import Foundation
import CryptoKit

#if canImport(UnrarKit)
import UnrarKit
#endif

nonisolated enum CBRArchive {

    enum CBRError: LocalizedError {
        case fileNotFound
        case readFailed
        case noPagesFound
        case notSupported
        case openFailed(String)
        case extractFailed(String)
        case passwordRequired

        var errorDescription: String? {
            switch self {
            case .fileNotFound: return "CBR file does not exist"
            case .readFailed: return "Could not read CBR archive"
            case .noPagesFound: return "No image pages were found in the CBR"
            case .notSupported: return "RAR support is not available in this build"
            case .openFailed(let msg): return "Failed to open CBR archive: \(msg)"
            case .extractFailed(let msg): return "Failed to extract CBR page: \(msg)"
            case .passwordRequired: return "Password-protected CBR archives are not supported"
            }
        }
    }

    /// Extract a CBR (RAR) archive into a fresh per-open folder under
    /// CBZArchive's cache root. Returns (folderURL, orderedPageFilenames)
    /// with flattened names sorted in natural reading order.
    ///
    /// When `encryptionKey` is non-nil, page bytes are accumulated in
    /// memory (one page at a time via UnrarKit's buffered streaming
    /// callback), AES-GCM-sealed, then written. Peak memory is one
    /// page; plaintext never lands on disk.
    static func extract(rarURL: URL,
                        encryptionKey: SymmetricKey? = nil) throws -> (folderURL: URL, pages: [String]) {
        #if canImport(UnrarKit)
        guard FileManager.default.fileExists(atPath: rarURL.path) else {
            throw CBRError.fileNotFound
        }
        guard let root = CBZArchive.cacheRoot() else {
            throw CBRError.readFailed
        }
        let destDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)

        do {
            let archive: URKArchive
            do {
                archive = try URKArchive(url: rarURL)
            } catch {
                throw CBRError.openFailed(error.localizedDescription)
            }

            if archive.isPasswordProtected() {
                // We don't surface a password prompt yet; bail with a clear error.
                throw CBRError.passwordRequired
            }

            let entries: [URKFileInfo]
            do {
                entries = try archive.listFileInfo()
            } catch {
                throw CBRError.openFailed(error.localizedDescription)
            }

            // Filter to image pages and skip junk entries up front. URKFileInfo
            // bridges `filename` as `String?` because its Obj-C property isn't
            // marked nonnull — drop any entry without a name.
            let pageEntries: [URKFileInfo] = entries.filter { entry in
                if entry.isDirectory { return false }
                guard let name = entry.filename else { return false }
                let lower = (name as NSString).lastPathComponent.lowercased()
                if lower.hasPrefix("._") || lower == ".ds_store" { return false }
                if name.hasPrefix("__MACOSX/") { return false }
                let ext = (lower as NSString).pathExtension
                return CBZArchive.pageExtensions.contains(ext)
            }

            guard !pageEntries.isEmpty else {
                try? FileManager.default.removeItem(at: destDir)
                throw CBRError.noPagesFound
            }

            // Two paths, both per-page memory-bounded:
            //  • plaintext: stream UnrarKit's chunks straight into a
            //    FileHandle so peak memory is one decompression chunk
            //    (~64-128 KB), not the whole page.
            //  • encrypted: collect chunks into a single Data, AES-GCM
            //    seal once, then write the ciphertext. AES-GCM needs the
            //    whole plaintext at once to compute the tag, so we trade
            //    chunk-level streaming for per-page memory.
            var flattenedNames: [String] = []
            for entry in pageEntries {
                guard let archivePath = entry.filename else { continue }
                let flattened = archivePath
                    .replacingOccurrences(of: "/", with: "__")
                    .replacingOccurrences(of: "\\", with: "__")
                let pageURL = destDir.appendingPathComponent(flattened)

                if let key = encryptionKey {
                    var buffer = Data()
                    if let estimate = entry.uncompressedSize as Int64?, estimate > 0, estimate < 1_073_741_824 {
                        buffer.reserveCapacity(Int(estimate))
                    }
                    do {
                        try archive.extractBufferedData(fromFile: archivePath) { chunk, _ in
                            buffer.append(chunk)
                        }
                    } catch {
                        print("CBRArchive: failed to extract \(archivePath): \(error)")
                        continue
                    }
                    do {
                        try CBZArchive.writePageBytes(buffer, to: pageURL, key: key)
                        flattenedNames.append(flattened)
                    } catch {
                        try? FileManager.default.removeItem(at: pageURL)
                        print("CBRArchive: failed to seal+write \(flattened): \(error)")
                    }
                } else {
                    FileManager.default.createFile(atPath: pageURL.path, contents: nil)
                    guard let handle = try? FileHandle(forWritingTo: pageURL) else {
                        print("CBRArchive: failed to open \(flattened) for writing")
                        try? FileManager.default.removeItem(at: pageURL)
                        continue
                    }
                    var writeError: Error? = nil
                    do {
                        try archive.extractBufferedData(fromFile: archivePath) { chunk, _ in
                            guard writeError == nil else { return }
                            do {
                                try handle.write(contentsOf: chunk)
                            } catch {
                                writeError = error
                            }
                        }
                    } catch {
                        try? handle.close()
                        try? FileManager.default.removeItem(at: pageURL)
                        print("CBRArchive: failed to extract \(archivePath): \(error)")
                        continue
                    }
                    try? handle.close()
                    if let writeError = writeError {
                        try? FileManager.default.removeItem(at: pageURL)
                        print("CBRArchive: failed to stream \(flattened) to disk: \(writeError)")
                        continue
                    }
                    flattenedNames.append(flattened)
                }
            }

            guard !flattenedNames.isEmpty else {
                try? FileManager.default.removeItem(at: destDir)
                throw CBRError.noPagesFound
            }

            flattenedNames.sort { naturalCompare($0, $1) }
            return (destDir, flattenedNames)
        } catch let err as CBRError {
            try? FileManager.default.removeItem(at: destDir)
            throw err
        } catch {
            try? FileManager.default.removeItem(at: destDir)
            throw CBRError.extractFailed(error.localizedDescription)
        }
        #else
        throw CBRError.notSupported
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
