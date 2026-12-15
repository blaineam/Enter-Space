//
//  SpotlightContentExtractorTests.swift
//  EnterSpaceTests
//
//  The local-disk text extractors behind Spotlight full-text indexing:
//  plain-text allowlist and binary sniffing, byte cap without splitting a
//  UTF-8 character, the size gate, and the PDF path (text layer, blank page,
//  garbage, and the audit that keeps a non-embedded downloadable font from
//  triggering a font-download prompt). Temp files only.
//

import XCTest
import CoreGraphics
#if canImport(PDFKit)
import PDFKit
#endif
@testable import EnterSpace

final class SpotlightContentExtractorTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spotlight-extract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func write(_ name: String, _ data: Data) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func write(_ name: String, _ text: String) throws -> URL {
        try write(name, Data(text.utf8))
    }

    // MARK: Registry

    func testRegistryKnowsTextAndPDFExtensionsCaseInsensitively() {
        for ext in ["txt", "MD", "Swift", "json", "yaml", "log", "pdf", "PDF"] {
            XCTAssertTrue(SpotlightContentExtractors.canExtract(fileExtension: ext), ext)
        }
        for ext in ["png", "mov", "zip", "docx", "sqlite", ""] {
            XCTAssertFalse(SpotlightContentExtractors.canExtract(fileExtension: ext), "'\(ext)'")
        }
    }

    func testUnknownExtensionYieldsNilEvenForTextBytes() throws {
        let url = try write("notes.weird", "plain words")
        XCTAssertNil(SpotlightContentExtractors.extractText(from: url))
    }

    func testMissingFileYieldsNil() {
        XCTAssertNil(SpotlightContentExtractors.extractText(from: dir.appendingPathComponent("gone.txt")))
    }

    // MARK: Plain text

    func testPlainTextIsReturnedTrimmed() throws {
        let url = try write("a.md", "\n\n  # Title\nbody line  \n\n")
        XCTAssertEqual(SpotlightContentExtractors.extractText(from: url), "# Title\nbody line")
    }

    func testEmptyAndWhitespaceOnlyFilesYieldNil() throws {
        XCTAssertNil(SpotlightContentExtractors.extractText(from: try write("empty.txt", "")))
        XCTAssertNil(SpotlightContentExtractors.extractText(from: try write("blank.txt", " \n\t \n")))
    }

    func testNulByteMeansBinaryDespiteTextExtension() throws {
        var data = Data("SQLite format 3".utf8)
        data.append(0)
        data.append(Data("rest of a database".utf8))
        XCTAssertNil(SpotlightContentExtractors.extractText(from: try write("renamed.txt", data)))
    }

    func testNulPastTheSniffWindowDoesNotMakeItBinary() throws {
        // Only the first 8 KiB is sniffed; a NUL beyond it is not consulted.
        var data = Data(repeating: UInt8(ascii: "a"), count: 9000)
        data.append(0)
        let out = try XCTUnwrap(SpotlightContentExtractors.extractText(from: try write("late.txt", data)))
        XCTAssertTrue(out.hasPrefix("aaaa"))
    }

    func testInvalidUTF8YieldsNil() throws {
        let url = try write("latin.txt", Data([0xFF, 0xFE, 0xFD, 0xFC, 0xFB]))
        XCTAssertNil(SpotlightContentExtractors.extractText(from: url))
    }

    func testCapCutsAtByteBudget() throws {
        let url = try write("long.log", String(repeating: "abcdefghij", count: 100))
        let out = try XCTUnwrap(SpotlightContentExtractors.extractText(from: url, maxBytes: 25))
        XCTAssertEqual(out, "abcdefghijabcdefghijabcde")
    }

    func testCapInsideAMultiByteCharacterTrimsInsteadOfFailing() throws {
        // "é" is two bytes; a 5-byte cap lands inside the third one.
        let url = try write("accents.txt", "ééééé")
        let out = try XCTUnwrap(SpotlightContentExtractors.extractText(from: url, maxBytes: 5))
        XCTAssertEqual(out, "éé")
    }

    func testCapInsideAFourByteEmojiTrimsAllContinuationBytes() throws {
        // 1 + 4-byte emoji; cap at 4 leaves "a" + three continuation-less bytes.
        let url = try write("emoji.txt", "a😀b")
        let out = try XCTUnwrap(SpotlightContentExtractors.extractText(from: url, maxBytes: 4))
        XCTAssertEqual(out, "a")
    }

    func testPlainTextExtractorDirectUse() throws {
        let extractor = PlainTextSpotlightExtractor()
        XCTAssertTrue(extractor.canExtract(fileExtension: "GITIGNORE"))
        XCTAssertFalse(extractor.canExtract(fileExtension: "pdf"))
        XCTAssertEqual(extractor.extractText(from: try write("x.csv", "a,b\n1,2"), maxBytes: 1000), "a,b\n1,2")
    }

    func testExtractionLimitsAreTheDocumentedOnes() {
        XCTAssertEqual(SpotlightContentExtractors.maxTextBytes, 1_000_000)
        XCTAssertEqual(SpotlightContentExtractors.maxFileSizeForExtraction, 512 * 1024 * 1024)
    }

    // MARK: PDF

    #if canImport(PDFKit)

    /// A one-page PDF with a real text layer (Helvetica, so a standard font).
    private func textPDF(_ lines: [String]) -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 300, height: 300)
        let consumer = CGDataConsumer(data: data)!
        let ctx = CGContext(consumer: consumer, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        var y: CGFloat = 250
        for line in lines {
            let attributed = NSAttributedString(string: line, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ])
            let ctLine = CTLineCreateWithAttributedString(attributed)
            ctx.textPosition = CGPoint(x: 20, y: y)
            CTLineDraw(ctLine, ctx)
            y -= 24
        }
        ctx.endPDFPage()
        ctx.closePDF()
        return data as Data
    }

    /// A hand-built PDF whose only font is NOT embedded, named `baseFont`.
    private func handBuiltPDF(baseFont: String, embedded: Bool = false) -> Data {
        let content = "BT /F1 12 Tf 20 100 Td (Hello Spotlight) Tj ET"
        let descriptor = embedded
            ? "<< /Type /FontDescriptor /FontName /\(baseFont) /FontFile2 6 0 R >>"
            : "<< /Type /FontDescriptor /FontName /\(baseFont) >>"
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
            "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream",
            "<< /Type /Font /Subtype /TrueType /BaseFont /\(baseFont) /FontDescriptor \(descriptor) >>",
        ]
        if embedded { objects.append("<< /Length 4 >>\nstream\nAAAA\nendstream") }
        var pdf = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (i, body) in objects.enumerated() {
            offsets.append(pdf.utf8.count)
            pdf += "\(i + 1) 0 obj\n\(body)\nendobj\n"
        }
        let xrefStart = pdf.utf8.count
        pdf += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for off in offsets { pdf += String(format: "%010d 00000 n \n", off) }
        pdf += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xrefStart)\n%%EOF\n"
        return Data(pdf.utf8)
    }

    func testPDFTextLayerIsExtracted() throws {
        let url = try write("doc.pdf", textPDF(["Quarterly invoice", "Total due 42"]))
        let out = try XCTUnwrap(SpotlightContentExtractors.extractText(from: url))
        XCTAssertTrue(out.contains("Quarterly invoice"), out)
        XCTAssertTrue(out.contains("Total due 42"), out)
    }

    func testPDFTextIsCappedToTheByteBudget() throws {
        let lines = (0..<10).map { "Line number \($0) with some words" }
        let url = try write("big.pdf", textPDF(lines))
        let full = try XCTUnwrap(SpotlightContentExtractors.extractText(from: url))
        let capped = try XCTUnwrap(SpotlightContentExtractors.extractText(from: url, maxBytes: 20))
        XCTAssertLessThanOrEqual(capped.utf8.count, 20)
        XCTAssertLessThan(capped.utf8.count, full.utf8.count)
        XCTAssertTrue(full.hasPrefix(capped), "the cap keeps a prefix of the full text")
    }

    func testPDFWithoutATextLayerYieldsNil() throws {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 100, height: 100)
        let ctx = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 10, y: 10, width: 50, height: 50))
        ctx.endPDFPage()
        ctx.closePDF()
        XCTAssertNil(SpotlightContentExtractors.extractText(from: try write("scan.pdf", data as Data)))
    }

    func testGarbageWithPDFExtensionYieldsNil() throws {
        XCTAssertNil(SpotlightContentExtractors.extractText(from: try write("junk.pdf", "this is not a pdf")))
    }

    func testStandardFontNotEmbeddedIsStillExtracted() throws {
        let url = try write("std.pdf", handBuiltPDF(baseFont: "Helvetica"))
        let out = try XCTUnwrap(SpotlightContentExtractors.extractText(from: url))
        XCTAssertTrue(out.contains("Hello Spotlight"), out)
    }

    func testNonEmbeddedDownloadableFontIsIndexedByMetadataOnly() throws {
        // STHeiti is a name macOS fetches on demand; resolving it would pop a
        // font-download prompt during a background crawl, so the file is skipped.
        let url = try write("heiti.pdf", handBuiltPDF(baseFont: "STHeiti-Light"))
        XCTAssertNil(SpotlightContentExtractors.extractText(from: url))
        let doc = try XCTUnwrap(CGPDFDocument(url as CFURL))
        XCTAssertTrue(PDFSpotlightExtractor.referencesNonEmbeddedNonStandardFont(doc))
    }

    func testEmbeddedFontIsNeverFlagged() throws {
        let url = try write("emb.pdf", handBuiltPDF(baseFont: "STHeiti-Light", embedded: true))
        let doc = try XCTUnwrap(CGPDFDocument(url as CFURL))
        XCTAssertFalse(PDFSpotlightExtractor.referencesNonEmbeddedNonStandardFont(doc))
    }

    func testSubsetTaggedStandardFontIsNotFlagged() throws {
        let url = try write("subset.pdf", handBuiltPDF(baseFont: "ABCDEF+Helvetica-Bold"))
        let doc = try XCTUnwrap(CGPDFDocument(url as CFURL))
        XCTAssertFalse(PDFSpotlightExtractor.referencesNonEmbeddedNonStandardFont(doc))
    }

    func testGeneratedHelveticaPDFIsNotFlagged() throws {
        let url = try write("gen.pdf", textPDF(["abc"]))
        let doc = try XCTUnwrap(CGPDFDocument(url as CFURL))
        XCTAssertFalse(PDFSpotlightExtractor.referencesNonEmbeddedNonStandardFont(doc))
    }

    func testPDFExtractorAdvertisesOnlyPDF() {
        XCTAssertEqual(PDFSpotlightExtractor().supportedExtensions, ["pdf"])
    }

    #endif
}
