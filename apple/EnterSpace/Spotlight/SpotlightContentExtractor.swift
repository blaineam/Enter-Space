//
//  SpotlightContentExtractor.swift
//  Enter Space
//
//  Extracts searchable plain text from locally available files so Core
//  Spotlight can find them by what's inside them — not just their names.
//
//  Design:
//  - `SpotlightContentExtractor` is the extension point: each extractor
//    declares which file extensions it understands and produces capped
//    plain text. New formats (e.g. docx, epub) plug in by appending to
//    `SpotlightContentExtractors.all`.
//  - All extractors are strictly local-disk readers. They must NEVER reach
//    out over the network: callers only hand them URLs of files that are
//    already materialized on disk.
//  - Output is capped (default 1 MB of UTF-8 text) so a giant log file
//    can't bloat the Spotlight index.
//  - Binary / unrecognized types yield nil — those files are indexed by
//    name + metadata only.
//

import Foundation
#if canImport(PDFKit)
import PDFKit
import CoreGraphics
#endif

// MARK: - Protocol

protocol SpotlightContentExtractor {
    /// Lowercased file extensions this extractor can handle.
    var supportedExtensions: Set<String> { get }

    /// Extract searchable plain text from a local file, capped at
    /// `maxBytes` of UTF-8. Returns nil when the file turns out to be
    /// binary/undecodable (callers fall back to metadata-only indexing).
    func extractText(from url: URL, maxBytes: Int) -> String?
}

extension SpotlightContentExtractor {
    func canExtract(fileExtension: String) -> Bool {
        supportedExtensions.contains(fileExtension.lowercased())
    }
}

// MARK: - Plain text / source code / markup

/// Handles anything that is fundamentally UTF-8 text on disk: plain text,
/// Markdown, source code, JSON, CSV, config files, logs, etc.
struct PlainTextSpotlightExtractor: SpotlightContentExtractor {

    // A deliberately broad allowlist — text-like formats users actually
    // search for. Anything not listed here is treated as binary.
    let supportedExtensions: Set<String> = [
        // Plain text & docs
        "txt", "text", "md", "markdown", "mdown", "rst", "org", "adoc", "tex",
        // Data / config
        "json", "jsonl", "csv", "tsv", "xml", "yml", "yaml", "toml", "ini",
        "conf", "cfg", "env", "plist", "properties", "lock",
        // Web
        "html", "htm", "css", "scss", "sass", "less", "svg",
        // Source code
        "swift", "m", "mm", "h", "hpp", "c", "cc", "cpp", "cxx",
        "js", "jsx", "ts", "tsx", "mjs", "cjs", "vue", "svelte",
        "py", "rb", "go", "rs", "java", "kt", "kts", "scala", "groovy",
        "php", "pl", "pm", "lua", "r", "jl", "dart", "cs", "fs", "vb",
        "sh", "zsh", "bash", "fish", "bat", "ps1",
        "sql", "graphql", "proto", "gradle", "cmake", "make", "mk",
        // Logs & misc
        "log", "diff", "patch", "gitignore", "gitattributes", "editorconfig",
        "srt", "vtt", "ics", "eml",
    ]

    func extractText(from url: URL, maxBytes: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard var data = try? handle.read(upToCount: maxBytes), !data.isEmpty else { return nil }

        // NUL bytes early in the stream mean "binary with a text extension"
        // (e.g. a renamed sqlite file). Don't index garbage.
        if data.prefix(8192).contains(0) { return nil }

        // The cap may have cut a multi-byte UTF-8 sequence in half; trim up
        // to 3 trailing continuation bytes before giving up on decoding.
        for _ in 0..<4 {
            if let text = String(data: data, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            data = data.dropLast()
        }
        return nil
    }
}

// MARK: - PDF (via PDFKit)

#if canImport(PDFKit)
/// Extracts the text layer of PDFs with PDFKit. Scanned/image-only PDFs
/// produce no text and fall back to metadata-only indexing.
struct PDFSpotlightExtractor: SpotlightContentExtractor {

    let supportedExtensions: Set<String> = ["pdf"]

    func extractText(from url: URL, maxBytes: Int) -> String? {
        // PDFKit resolves every font a page uses when it lays out text for
        // `PDFPage.string`. A font the file does not embed is looked up by
        // NAME, and when that name is one macOS ships as a downloadable asset
        // — STHeiti and the other CJK families — CoreText puts up
        // "EnterSpace.app needs to download the font …" in the middle of a
        // background crawl (2026-09-10 17:45: the iCloud Drive source, a
        // business-card PDF in an archive folder). The crawler has no business
        // asking the owner for 9 MB so one file can be full-text searched:
        // such a document is indexed by its metadata only. The audit walks
        // the PDF's own dictionaries with CGPDF, which resolves nothing.
        if let cg = CGPDFDocument(url as CFURL), Self.referencesNonEmbeddedNonStandardFont(cg) {
            return nil
        }
        guard let document = PDFDocument(url: url) else { return nil }
        // Encrypted documents we can't open get metadata-only treatment.
        if document.isLocked { return nil }

        var text = ""
        text.reserveCapacity(min(maxBytes, 1 << 16))
        for pageIndex in 0..<document.pageCount {
            autoreleasepool {
                if let pageText = document.page(at: pageIndex)?.string, !pageText.isEmpty {
                    text += pageText
                    text += "\n"
                }
            }
            if text.utf8.count >= maxBytes { break }
        }

        // Cap to maxBytes of UTF-8 without splitting a character.
        if text.utf8.count > maxBytes {
            var cut = text.utf8.index(text.utf8.startIndex, offsetBy: maxBytes)
            while cut > text.utf8.startIndex, String.Index(cut, within: text) == nil {
                cut = text.utf8.index(before: cut)
            }
            if let charIndex = String.Index(cut, within: text) {
                text = String(text[..<charIndex])
            }
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// PDF's standard 14 and the aliases every viewer maps onto them. A
    /// non-embedded font outside this set is a name CoreText will try to
    /// resolve — and, for the families Apple ships on demand, to download.
    private static let standardFontPrefixes = ["Helvetica", "Times", "Courier", "Symbol", "ZapfDingbats", "Arial"]

    /// True when any page (or Form XObject it draws) uses a font that is
    /// neither embedded nor one of the standard 14.
    static func referencesNonEmbeddedNonStandardFont(_ document: CGPDFDocument) -> Bool {
        guard document.numberOfPages > 0 else { return false }
        for index in 1...document.numberOfPages {
            guard let page = document.page(at: index), let dictionary = page.dictionary else { continue }
            if pageReferencesNonEmbeddedFont(dictionary) { return true }
        }
        return false
    }

    private static func pageReferencesNonEmbeddedFont(_ pageDictionary: CGPDFDictionaryRef) -> Bool {
        // Resources may be inherited from any ancestor in the Pages tree.
        var node: CGPDFDictionaryRef? = pageDictionary
        var resources: CGPDFDictionaryRef?
        var hops = 0
        while let current = node, hops < 32 {
            if CGPDFDictionaryGetDictionary(current, "Resources", &resources), resources != nil { break }
            var parent: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(current, "Parent", &parent) else { break }
            node = parent
            hops += 1
        }
        guard let resources else { return false }
        return resourcesReferenceNonEmbeddedFont(resources, depth: 0)
    }

    private static func resourcesReferenceNonEmbeddedFont(_ resources: CGPDFDictionaryRef, depth: Int) -> Bool {
        var hit = false
        var fonts: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(resources, "Font", &fonts), let fonts {
            CGPDFDictionaryApplyBlock(fonts, { _, object, _ in
                var font: CGPDFDictionaryRef?
                if CGPDFObjectGetValue(object, .dictionary, &font), let font, fontIsNonEmbeddedNonStandard(font) {
                    hit = true
                    return false
                }
                return true
            }, nil)
        }
        if hit || depth >= 4 { return hit }
        // Form XObjects carry their own resources.
        var xobjects: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(resources, "XObject", &xobjects), let xobjects {
            CGPDFDictionaryApplyBlock(xobjects, { _, object, _ in
                var stream: CGPDFStreamRef?
                guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
                      let dictionary = CGPDFStreamGetDictionary(stream) else { return true }
                var subtype: UnsafePointer<CChar>?
                guard CGPDFDictionaryGetName(dictionary, "Subtype", &subtype), let subtype,
                      String(cString: subtype) == "Form" else { return true }
                var inner: CGPDFDictionaryRef?
                if CGPDFDictionaryGetDictionary(dictionary, "Resources", &inner), let inner,
                   resourcesReferenceNonEmbeddedFont(inner, depth: depth + 1) {
                    hit = true
                    return false
                }
                return true
            }, nil)
        }
        return hit
    }

    private static func fontIsNonEmbeddedNonStandard(_ font: CGPDFDictionaryRef) -> Bool {
        var subtypePointer: UnsafePointer<CChar>?
        let subtype = CGPDFDictionaryGetName(font, "Subtype", &subtypePointer) && subtypePointer != nil
            ? String(cString: subtypePointer!) : ""
        if subtype == "Type3" { return false }   // the file draws its own glyphs
        var descriptorHolder: CGPDFDictionaryRef = font
        if subtype == "Type0" {
            var descendants: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(font, "DescendantFonts", &descendants), let descendants,
                  CGPDFArrayGetCount(descendants) > 0 else { return false }
            var first: CGPDFDictionaryRef?
            guard CGPDFArrayGetDictionary(descendants, 0, &first), let first else { return false }
            descriptorHolder = first
        }
        var descriptor: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(descriptorHolder, "FontDescriptor", &descriptor), let descriptor {
            var stream: CGPDFStreamRef?
            for key in ["FontFile", "FontFile2", "FontFile3"] where CGPDFDictionaryGetStream(descriptor, key, &stream) {
                return false   // embedded: nothing to resolve
            }
        }
        var basePointer: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(font, "BaseFont", &basePointer), let basePointer else { return false }
        var base = String(cString: basePointer)
        // Subset tag: six uppercase letters and a plus.
        if base.count > 7, base[base.index(base.startIndex, offsetBy: 6)] == "+" {
            base = String(base.dropFirst(7))
        }
        return !standardFontPrefixes.contains { base.hasPrefix($0) }
    }
}
#endif

// MARK: - Registry

enum SpotlightContentExtractors {

    /// ~1 MB of text per file, per the indexing design cap.
    static let maxTextBytes = 1_000_000

    /// Files larger than this aren't even opened for text extraction —
    /// nothing a human searches for lives in a 512 MB "txt" file, and the
    /// extractors would only read the first 1 MB of it anyway.
    static let maxFileSizeForExtraction: Int64 = 512 * 1024 * 1024

    static let all: [SpotlightContentExtractor] = {
        var extractors: [SpotlightContentExtractor] = [PlainTextSpotlightExtractor()]
        #if canImport(PDFKit)
        extractors.append(PDFSpotlightExtractor())
        #endif
        return extractors
    }()

    /// Whether any extractor understands this file extension.
    static func canExtract(fileExtension: String) -> Bool {
        all.contains { $0.canExtract(fileExtension: fileExtension) }
    }

    /// Extract capped plain text for a local file, or nil for binary /
    /// unknown / unreadable files (metadata-only indexing applies then).
    static func extractText(from url: URL, maxBytes: Int = maxTextBytes) -> String? {
        let ext = url.pathExtension
        guard let extractor = all.first(where: { $0.canExtract(fileExtension: ext) }) else {
            return nil
        }
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
           Int64(size) > maxFileSizeForExtraction {
            return nil
        }
        return extractor.extractText(from: url, maxBytes: maxBytes)
    }
}
