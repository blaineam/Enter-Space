//
//  SpotlightIndexingTests.swift
//  EnterSpaceTests
//
//  Unit + integration tests for the Core Spotlight full-content indexing
//  pipeline: content extractors, settings defaults, identifier scheme,
//  rclone.conf source discovery, and an end-to-end "index a sample file,
//  find it by its CONTENT via a Spotlight query" smoke test.
//

import XCTest
import CoreSpotlight
import PDFKit
@testable import EnterSpace

final class SpotlightIndexingTests: XCTestCase {

    private var tempDir: URL!

    // Private settings store — see SpotlightSettingsIsolation. Never touch
    // the shared App Group suite: parallel test processes race on it.
    private var settings: SpotlightSettingsIsolation!

    override func setUpWithError() throws {
        try super.setUpWithError()
        settings = SpotlightSettingsIsolation()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpotlightTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        settings.tearDown()
        settings = nil
        try super.tearDownWithError()
    }

    private func writeTemp(_ name: String, _ contents: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    // MARK: - Content extractors

    func testPlainTextExtraction() throws {
        let url = try writeTemp("notes.txt", "The launch codes are stored in the blue folder.")
        let text = SpotlightContentExtractors.extractText(from: url)
        XCTAssertNotNil(text)
        XCTAssertTrue(text!.contains("launch codes"))
    }

    func testMarkdownAndSourceCodeAreExtractable() throws {
        let md = try writeTemp("readme.md", "# Heading\nfindable-markdown-token")
        XCTAssertTrue(SpotlightContentExtractors.extractText(from: md)!.contains("findable-markdown-token"))

        let swift = try writeTemp("main.swift", "let secretConstant = 42 // findable-swift-token")
        XCTAssertTrue(SpotlightContentExtractors.extractText(from: swift)!.contains("findable-swift-token"))

        let json = try writeTemp("config.json", "{\"key\": \"findable-json-token\"}")
        XCTAssertTrue(SpotlightContentExtractors.extractText(from: json)!.contains("findable-json-token"))

        let csv = try writeTemp("data.csv", "name,city\nAlice,findable-csv-token")
        XCTAssertTrue(SpotlightContentExtractors.extractText(from: csv)!.contains("findable-csv-token"))
    }

    func testBinaryFileWithTextExtensionIsSkipped() throws {
        let url = tempDir.appendingPathComponent("fake.txt")
        var bytes = Data(repeating: 0x41, count: 64)
        bytes.append(contentsOf: [0x00, 0x00, 0x01, 0xFF]) // NULs => binary
        bytes.append(Data(repeating: 0x42, count: 64))
        try bytes.write(to: url)
        XCTAssertNil(SpotlightContentExtractors.extractText(from: url))
    }

    func testUnknownBinaryTypeYieldsNoText() throws {
        let url = tempDir.appendingPathComponent("image.dat")
        try Data([0xDE, 0xAD, 0xBE, 0xEF]).write(to: url)
        XCTAssertNil(SpotlightContentExtractors.extractText(from: url))
        XCTAssertFalse(SpotlightContentExtractors.canExtract(fileExtension: "dat"))
    }

    func testExtractionIsCappedAtMaxBytes() throws {
        // 2 MB of text must come back capped at ~1 MB.
        let big = String(repeating: "abcdefghij", count: 200_000) // 2,000,000 bytes
        let url = try writeTemp("big.log", big)
        let text = SpotlightContentExtractors.extractText(from: url)
        XCTAssertNotNil(text)
        XCTAssertLessThanOrEqual(text!.utf8.count, SpotlightContentExtractors.maxTextBytes)
        XCTAssertGreaterThan(text!.utf8.count, SpotlightContentExtractors.maxTextBytes - 16)
    }

    func testCapDoesNotBreakMultibyteCharacters() throws {
        // "é" is 2 bytes in UTF-8; an odd-byte cap lands mid-character.
        let url = try writeTemp("accents.txt", String(repeating: "é", count: 100))
        let extractor = PlainTextSpotlightExtractor()
        let text = extractor.extractText(from: url, maxBytes: 11)
        XCTAssertNotNil(text)
        XCTAssertEqual(text, String(repeating: "é", count: 5)) // 10 bytes decode cleanly
    }

    func testPDFTextExtraction() throws {
        #if canImport(UIKit)
        // Render a one-page PDF with a text layer.
        let pdfURL = tempDir.appendingPathComponent("doc.pdf")
        let bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let renderer = UIGraphicsPDFRenderer(bounds: bounds)
        try renderer.writePDF(to: pdfURL) { context in
            context.beginPage()
            let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 24)]
            ("Quarterly report findable-pdf-token" as NSString)
                .draw(at: CGPoint(x: 72, y: 72), withAttributes: attributes)
        }

        let text = SpotlightContentExtractors.extractText(from: pdfURL)
        XCTAssertNotNil(text, "PDFKit should extract the text layer")
        XCTAssertTrue(text!.contains("findable-pdf-token"))
        #else
        // The fixture renderer (UIGraphicsPDFRenderer) is UIKit-only; the
        // extractor itself is covered by the iOS run.
        throw XCTSkip("PDF fixture rendering requires UIKit")
        #endif
    }

    /// A one-page PDF with a real text layer whose only font is `baseFont`,
    /// referenced but never embedded — built by hand with a correct xref so
    /// CGPDF and PDFKit parse it strictly, not by a renderer (which would
    /// embed the font and defeat the point).
    private func minimalPDF(nonEmbeddedFont baseFont: String) -> Data {
        let content = "BT /F1 24 Tf 72 700 Td (findable-token) Tj ET"
        let objects: [String] = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R >>",
            "<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream",
            "<< /Type /Font /Subtype /TrueType /BaseFont /\(baseFont) /FirstChar 32 /LastChar 126 /Encoding /WinAnsiEncoding /FontDescriptor 6 0 R >>",
            "<< /Type /FontDescriptor /FontName /\(baseFont) /Flags 32 /FontBBox [0 -200 1000 900] /ItalicAngle 0 /Ascent 900 /Descent -200 /CapHeight 700 /StemV 80 >>",
        ]
        var out = "%PDF-1.4\n"
        var offsets: [Int] = []
        for (index, body) in objects.enumerated() {
            offsets.append(out.utf8.count)
            out += "\(index + 1) 0 obj\n\(body)\nendobj\n"
        }
        let xref = out.utf8.count
        out += "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for offset in offsets { out += String(format: "%010d 00000 n \n", offset) }
        out += "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"
        return Data(out.utf8)
    }

    /// PDFKit resolves a non-embedded font by name when it lays out a page's
    /// text, and for a name macOS ships as a downloadable asset (STHeiti) that
    /// is a "needs to download the font" dialog — in the middle of a background
    /// Spotlight crawl. The extractor audits the PDF's font dictionaries with
    /// CGPDF first, which resolves nothing, and indexes such a file by name
    /// only. A file whose non-embedded fonts are all standard is unaffected.
    func testPDFReferencingADownloadableFontIsNotLaidOut() throws {
        let cjk = tempDir.appendingPathComponent("cards.pdf")
        try minimalPDF(nonEmbeddedFont: "STHeiti").write(to: cjk)
        let cjkDocument = try XCTUnwrap(CGPDFDocument(cjk as CFURL), "the hand-built PDF must parse")
        XCTAssertTrue(PDFSpotlightExtractor.referencesNonEmbeddedNonStandardFont(cjkDocument))
        XCTAssertNil(SpotlightContentExtractors.extractText(from: cjk), "indexed by name only — no font resolution")

        let plain = tempDir.appendingPathComponent("plain.pdf")
        try minimalPDF(nonEmbeddedFont: "Helvetica").write(to: plain)
        let plainDocument = try XCTUnwrap(CGPDFDocument(plain as CFURL))
        XCTAssertFalse(PDFSpotlightExtractor.referencesNonEmbeddedNonStandardFont(plainDocument))
        let text = SpotlightContentExtractors.extractText(from: plain)
        XCTAssertEqual(text?.contains("findable-token"), true, "a standard font is laid out and extracted as before")
    }

    // MARK: - Settings

    func testIndexingDefaultsToOn() {
        // Clear the backing keys: the absence of any stored value must mean
        // "index file contents" ON and "names only" OFF.
        SpotlightSettings.defaults.removeObject(forKey: "spotlightIndexingDisabled")
        SpotlightSettings.defaults.removeObject(forKey: "spotlightNamesOnly")
        SpotlightSettings.defaults.removeObject(forKey: "spotlightDisabledSources")
        SpotlightSettings.defaults.removeObject(forKey: "spotlightEnabledEncryptedSources")

        XCTAssertTrue(SpotlightSettings.indexingEnabled)
        XCTAssertFalse(SpotlightSettings.namesOnly)
        XCTAssertTrue(SpotlightSettings.disabledSources.isEmpty)
        XCTAssertTrue(SpotlightSettings.isSourceEnabled("AnySource"))
        XCTAssertTrue(
            SpotlightSettings.enabledEncryptedSources.isEmpty,
            "No encrypted remote may be opted in by default"
        )
        XCTAssertFalse(SpotlightSettings.isEncryptedSourceOptedIn("AnyVault"))
    }

    func testPerSourceToggleRoundTrip() {
        SpotlightSettings.setSource("Dropbox", enabled: false)
        XCTAssertFalse(SpotlightSettings.isSourceEnabled("Dropbox"))
        XCTAssertTrue(SpotlightSettings.isSourceEnabled("GoogleDrive"))
        SpotlightSettings.setSource("Dropbox", enabled: true)
        XCTAssertTrue(SpotlightSettings.isSourceEnabled("Dropbox"))
    }

    func testSettingsChangePostsNotification() {
        let expectation = expectation(forNotification: .spotlightIndexingSettingsChanged, object: nil)
        SpotlightSettings.namesOnly = !SpotlightSettings.namesOnly
        wait(for: [expectation], timeout: 2)
    }

    // MARK: - Identifier scheme

    func testIdentifierRoundTrip() {
        let id = SpotlightIndexManager.identifier(remote: "B2", path: "Documents/taxes 2025/return.pdf")
        let parsed = SpotlightIndexManager.parseIdentifier(id)
        XCTAssertEqual(parsed?.remote, "B2")
        XCTAssertEqual(parsed?.path, "Documents/taxes 2025/return.pdf")
    }

    func testIdentifierRoundTripWithPipeInPath() {
        let id = SpotlightIndexManager.identifier(remote: "Drive", path: "weird|name|file.txt")
        let parsed = SpotlightIndexManager.parseIdentifier(id)
        XCTAssertEqual(parsed?.remote, "Drive")
        XCTAssertEqual(parsed?.path, "weird|name|file.txt")
    }

    func testParseRejectsForeignIdentifiers() {
        XCTAssertNil(SpotlightIndexManager.parseIdentifier("some-other-app-id"))
        XCTAssertNil(SpotlightIndexManager.parseIdentifier("esfile|"))
    }

    // MARK: - Source discovery (rclone.conf parsing)

    func testConfParsingAndLocalPathResolution() {
        let conf = """
        [LocalDocs]
        type = alias
        remote = /Users/test/Documents

        [ChainedLocal]
        type = alias
        remote = LocalDocs:

        [CryptOnLocal]
        type = crypt
        remote = LocalDocs:vault
        password = xxx

        [Cloud]
        type = drive
        token = {"access_token":"x"}
        """
        let sections = SpotlightIndexManager.parseConfString(conf)
        XCTAssertEqual(sections.count, 4)
        XCTAssertEqual(sections["LocalDocs"]?["type"], "alias")

        // Direct alias to a local path resolves.
        XCTAssertEqual(SpotlightIndexManager.resolveLocalPath(for: "LocalDocs", in: sections), "/Users/test/Documents")
        // Alias → alias chain resolves.
        XCTAssertEqual(SpotlightIndexManager.resolveLocalPath(for: "ChainedLocal", in: sections), "/Users/test/Documents")
        // Crypt must NOT resolve (on-disk bytes are ciphertext).
        XCTAssertNil(SpotlightIndexManager.resolveLocalPath(for: "CryptOnLocal", in: sections))
        // Cloud remotes are not local.
        XCTAssertNil(SpotlightIndexManager.resolveLocalPath(for: "Cloud", in: sections))
    }

    // MARK: - Crawl pipeline (mocked index — never touches real Spotlight)

    /// Manager wired to a mock index (see SpotlightPrivacyGateTests) and a
    /// temp catalog dir: hermetic, deterministic, no system Spotlight.
    private func makeManager() -> (SpotlightIndexManager, MockSearchableIndex) {
        let mock = MockSearchableIndex()
        // Separate from tempDir: tempDir gets crawled and catalogs must not
        // show up as indexable files.
        let catalogDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpotlightTestCatalogs-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: catalogDir) }
        let manager = SpotlightIndexManager(
            indexName: "test-\(UUID().uuidString)",
            index: mock,
            catalogDirectory: catalogDir
        )
        return (manager, mock)
    }

    func testIndexedFileIsFindableByContent() async throws {
        SpotlightSettings.namesOnly = false

        // A token that cannot collide with anything else.
        let token = "zq" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        _ = try writeTemp("meeting-notes.md", "Agenda item one: discuss \(token) budget line.")

        // Index through the real crawl path, into the mock index.
        let (manager, mock) = makeManager()
        let source = SpotlightSource(
            name: "UnitTestSource",
            displayName: "UnitTestSource",
            type: "alias",
            localPath: tempDir.path
        )
        try await manager.crawlLocalSource(source, rootPath: tempDir.path)

        // The catalog must reflect a content-indexed file.
        let entries = manager.catalogEntries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.name, "meeting-notes.md")
        XCTAssertTrue(entries.first?.contentIndexed == true)

        // The emitted searchable item must carry the file's CONTENT in its
        // textContent attribute — that is what makes it findable by what is
        // INSIDE the file, not just its name.
        let expectedID = SpotlightIndexManager.identifier(remote: "UnitTestSource", path: "meeting-notes.md")
        let item = try XCTUnwrap(mock.item(withIdentifier: expectedID), "Crawl must index the file")
        XCTAssertEqual(item.domainIdentifier, SpotlightIndexManager.domainIdentifier(for: "UnitTestSource"))
        XCTAssertTrue(
            item.attributeSet.textContent?.contains(token) == true,
            "Indexed item must carry the file content so Spotlight can match it"
        )
    }

    func testNamesOnlyModeOmitsContent() async throws {
        SpotlightSettings.namesOnly = true
        _ = try writeTemp("notes.txt", "super secret body text")

        let (manager, mock) = makeManager()
        let source = SpotlightSource(
            name: "UnitTestSource", displayName: "UnitTestSource",
            type: "alias", localPath: tempDir.path
        )
        try await manager.crawlLocalSource(source, rootPath: tempDir.path)

        let item = try XCTUnwrap(mock.indexedItems.first)
        XCTAssertEqual(item.attributeSet.displayName, "notes.txt")
        XCTAssertNil(item.attributeSet.textContent, "Names-only mode must never index file contents")
        XCTAssertEqual(manager.catalogEntries().first?.contentIndexed, false)
    }

    func testDeletedFileIsRemovedFromCatalogOnRecrawl() async throws {
        _ = try writeTemp("keep.txt", "keep me")
        let removeURL = try writeTemp("remove.txt", "remove me")

        let (manager, mock) = makeManager()
        let source = SpotlightSource(
            name: "UnitTestSource",
            displayName: "UnitTestSource",
            type: "alias",
            localPath: tempDir.path
        )
        try await manager.crawlLocalSource(source, rootPath: tempDir.path)
        XCTAssertEqual(manager.catalogEntries().count, 2)

        try FileManager.default.removeItem(at: removeURL)
        try await manager.crawlLocalSource(source, rootPath: tempDir.path)

        let names = manager.catalogEntries().map(\.name)
        XCTAssertEqual(names, ["keep.txt"], "Vanished file must be dropped from the catalog and the index")
        XCTAssertTrue(
            mock.deletedIdentifiers.contains(
                SpotlightIndexManager.identifier(remote: "UnitTestSource", path: "remove.txt")
            ),
            "The vanished file's item must be deleted from the index"
        )
    }

    func testRebuildReemitsUnchangedFiles() async throws {
        // Build-851 regression: "Rebuild Index Now" ran a forced crawl,
        // but the catalog's freshness check skipped every unchanged file
        // — so when the system index had lost items, rebuild emitted
        // NOTHING. markCatalogStaleForRebuild (the rebuildIndex core)
        // must force every item to be re-emitted.
        SpotlightSettings.namesOnly = true
        _ = try writeTemp("a.txt", "aa")
        _ = try writeTemp("b.txt", "bb")

        let (manager, mock) = makeManager()
        let source = SpotlightSource(
            name: "UnitTestSource", displayName: "UnitTestSource",
            type: "alias", localPath: tempDir.path
        )
        try await manager.crawlLocalSource(source, rootPath: tempDir.path)
        XCTAssertEqual(mock.indexedItems.count, 2)

        // Unchanged re-crawl: nothing new is emitted (freshness skip).
        try await manager.crawlLocalSource(source, rootPath: tempDir.path)
        XCTAssertEqual(mock.indexedItems.count, 2, "unchanged files are skipped on a normal re-crawl")

        // Rebuild: freshness is forgotten → EVERYTHING re-emits.
        manager.markCatalogStaleForRebuild()
        try await manager.crawlLocalSource(source, rootPath: tempDir.path)
        XCTAssertEqual(mock.indexedItems.count, 4, "rebuild must re-emit every item")
    }

    // MARK: - Remote (cloud) recursion (QA round-5 #6)

    /// PROVES the recursive REMOTE crawl emits searchable items for nested
    /// folder AND file NAMES. 852's "recursive remote name crawl" fix was
    /// never verifiable because the crawl hit the live rclone RC server;
    /// the new `remoteListerOverride` seam feeds a nested fixture so we can
    /// DUMP exactly what reached the index and assert the deep names appear.
    func testRemoteCrawlRecursivelyEmitsNestedFolderAndFileNames() async throws {
        SpotlightSettings.namesOnly = true // names-only must SUFFICE for cloud remotes

        // A nested remote tree. The recursive listing returns the whole
        // subtree (rclone-style: relative Paths, dirs flagged IsDir).
        let recursiveListing: [SpotlightIndexManager.RemoteListItem] = [
            .init(Path: "Documents", Name: "Documents", IsDir: true),
            .init(Path: "Documents/Taxes", Name: "Taxes", IsDir: true),
            .init(Path: "Documents/Taxes/2026-return.pdf", Name: "2026-return.pdf", Size: 1024, ModTime: "2026-06-01T10:00:00Z"),
            .init(Path: "Photos", Name: "Photos", IsDir: true),
            .init(Path: "Photos/Trip/sunset.jpg", Name: "sunset.jpg", Size: 2048, ModTime: "2026-06-02T10:00:00Z"),
        ]

        SpotlightIndexManager.remoteListerOverride = { _, _, recurse in
            // The crawl MUST request a recursive listing (the whole point).
            XCTAssertTrue(recurse, "remote crawl must list recursively")
            return recursiveListing
        }
        defer { SpotlightIndexManager.remoteListerOverride = nil }

        let (manager, mock) = makeManager()
        // A plain (non-encrypted, non-private) ENABLED cloud remote.
        let source = SpotlightSource(
            name: "CloudDrive", displayName: "CloudDrive",
            type: "drive", localPath: nil, isEncrypted: false, isPrivate: false
        )
        SpotlightSettings.indexingEnabled = true
        SpotlightSettings.disabledSources = []

        try await manager.crawlRemoteSource(source)

        // DUMP what was actually indexed (the QA item asks for this).
        let indexedNames = mock.indexedItems.compactMap { $0.attributeSet.displayName }.sorted()
        print("🔍 [TEST] Remote crawl indexed NAMES: \(indexedNames)")

        // Nested folder names AND deep file names must all be present.
        XCTAssertTrue(indexedNames.contains("Documents"), "top folder name missing")
        XCTAssertTrue(indexedNames.contains("Taxes"), "nested folder name missing")
        XCTAssertTrue(indexedNames.contains("2026-return.pdf"), "deeply-nested file name missing")
        XCTAssertTrue(indexedNames.contains("Photos"), "second top folder missing")
        XCTAssertTrue(indexedNames.contains("sunset.jpg"), "nested-under-2-levels file missing")
        XCTAssertEqual(mock.indexedItems.count, 5, "every nested entry must reach the index")

        // The deep file's item must carry the right identifier + domain so
        // it's actually queryable/removable as part of this source.
        let deepID = SpotlightIndexManager.identifier(remote: "CloudDrive", path: "Documents/Taxes/2026-return.pdf")
        let deepItem = try XCTUnwrap(mock.item(withIdentifier: deepID),
                                     "nested file must be indexed under its full remote-relative path")
        XCTAssertEqual(deepItem.domainIdentifier, SpotlightIndexManager.domainIdentifier(for: "CloudDrive"))
        // Names-only: no content was transferred for any remote item.
        XCTAssertNil(deepItem.attributeSet.textContent,
                     "cloud names-only crawl must not transfer file content")
    }

    /// When a backend can't do a single recursive listing, the crawl falls
    /// back to a breadth-first walk of per-directory listings — and that
    /// fallback must ALSO surface the deep names (852 claimed this; prove it).
    func testRemoteCrawlBFSFallbackStillEmitsNestedNames() async throws {
        SpotlightSettings.namesOnly = true
        SpotlightSettings.indexingEnabled = true
        SpotlightSettings.disabledSources = []

        // Per-directory listings (rclone returns paths relative to fs root).
        let byDir: [String: [SpotlightIndexManager.RemoteListItem]] = [
            "": [
                .init(Path: "Work", Name: "Work", IsDir: true),
                .init(Path: "todo.txt", Name: "todo.txt", Size: 12, ModTime: "2026-06-01T10:00:00Z"),
            ],
            "Work": [
                .init(Path: "Work/Q2", Name: "Q2", IsDir: true),
            ],
            "Work/Q2": [
                .init(Path: "Work/Q2/plan.md", Name: "plan.md", Size: 64, ModTime: "2026-06-03T10:00:00Z"),
            ],
        ]

        SpotlightIndexManager.remoteListerOverride = { _, directory, recurse in
            // Simulate a backend whose RECURSIVE list fails, forcing BFS.
            if recurse {
                throw NSError(domain: "TestBackend", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "recursive list unsupported"])
            }
            let dir = directory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return byDir[dir] ?? []
        }
        defer { SpotlightIndexManager.remoteListerOverride = nil }

        let (manager, mock) = makeManager()
        let source = SpotlightSource(
            name: "BFSDrive", displayName: "BFSDrive",
            type: "drive", localPath: nil, isEncrypted: false, isPrivate: false
        )

        try await manager.crawlRemoteSource(source)

        let names = mock.indexedItems.compactMap { $0.attributeSet.displayName }.sorted()
        print("🔍 [TEST] BFS-fallback remote crawl indexed NAMES: \(names)")
        XCTAssertTrue(names.contains("Work"))
        XCTAssertTrue(names.contains("Q2"), "BFS must descend into nested dirs")
        XCTAssertTrue(names.contains("plan.md"), "BFS must reach 2-levels-deep file")
        XCTAssertTrue(names.contains("todo.txt"))
    }

    // MARK: - Names-first crawl + lazy content upgrades (851 policy)

    func testCrawlEmitsNamesBeforeContent() async throws {
        SpotlightSettings.namesOnly = false
        _ = try writeTemp("report.md", "names-first content token-xyzzy")

        let (manager, mock) = makeManager()
        let source = SpotlightSource(
            name: "UnitTestSource", displayName: "UnitTestSource",
            type: "alias", localPath: tempDir.path
        )
        try await manager.crawlLocalSource(source, rootPath: tempDir.path)

        let id = SpotlightIndexManager.identifier(remote: "UnitTestSource", path: "report.md")
        let emissions = mock.indexedItems.filter { $0.uniqueIdentifier == id }
        XCTAssertEqual(emissions.count, 2, "names pass + content pass")
        XCTAssertNil(emissions.first?.attributeSet.textContent,
                     "PASS 1 must be names-only so discoverability never waits on extraction")
        XCTAssertTrue(emissions.last?.attributeSet.textContent?.contains("token-xyzzy") == true,
                      "PASS 2 must upgrade the same item with content")
    }

    func testOnAccessUpgradeAddsContentToCatalogedItem() throws {
        SpotlightSettings.namesOnly = false
        let fileURL = try writeTemp("downloaded-notes.txt", "lazily indexed token-accessed")

        let (manager, mock) = makeManager()
        // Simulate a cloud crawl having cataloged the file names-only.
        let source = SpotlightSource(
            name: "CloudSource", displayName: "CloudSource",
            type: "drive", localPath: nil
        )
        manager.seedCatalogEntriesForTesting([
            SpotlightIndexManager.identifier(remote: "CloudSource", path: "downloaded-notes.txt"):
                .init(remote: "CloudSource", path: "downloaded-notes.txt",
                      name: "downloaded-notes.txt", size: 10, modTime: 1, contentIndexed: false)
        ])

        let upgraded = manager.upgradeItemWithLocalContent(
            remote: "CloudSource", path: "downloaded-notes.txt",
            localFileURL: fileURL, sources: [source]
        )
        XCTAssertTrue(upgraded)
        let id = SpotlightIndexManager.identifier(remote: "CloudSource", path: "downloaded-notes.txt")
        let item = try XCTUnwrap(mock.item(withIdentifier: id))
        XCTAssertTrue(item.attributeSet.textContent?.contains("token-accessed") == true)
        XCTAssertEqual(manager.catalogEntry(forIdentifier: id)?.contentIndexed, true)

        // Second access is a no-op (already content-indexed).
        XCTAssertFalse(manager.upgradeItemWithLocalContent(
            remote: "CloudSource", path: "downloaded-notes.txt",
            localFileURL: fileURL, sources: [source]
        ))
    }

    func testOnAccessUpgradeRespectsGates() throws {
        let fileURL = try writeTemp("gated.txt", "should never be indexed")
        let (manager, mock) = makeManager()
        manager.seedCatalogEntriesForTesting([
            SpotlightIndexManager.identifier(remote: "Vault", path: "gated.txt"):
                .init(remote: "Vault", path: "gated.txt", name: "gated.txt",
                      size: 10, modTime: 1, contentIndexed: false)
        ])
        // Encrypted source without opt-in: the upgrade must refuse.
        let encrypted = SpotlightSource(
            name: "Vault", displayName: "Vault", type: "crypt",
            localPath: nil, isEncrypted: true
        )
        XCTAssertFalse(manager.upgradeItemWithLocalContent(
            remote: "Vault", path: "gated.txt", localFileURL: fileURL, sources: [encrypted]
        ))
        // Names-only mode: never any content, even on access.
        SpotlightSettings.namesOnly = true
        let plain = SpotlightSource(name: "Vault", displayName: "Vault", type: "drive", localPath: nil)
        XCTAssertFalse(manager.upgradeItemWithLocalContent(
            remote: "Vault", path: "gated.txt", localFileURL: fileURL, sources: [plain]
        ))
        XCTAssertTrue(mock.indexedItems.isEmpty)
    }

    /// Round-8 #3: the lazy-content-on-OPEN TRIGGER. When a cloud file's
    /// bytes become local (open/download), `noteFileAccessed` must flow
    /// through the started-gate + upgrade-queue and index the CONTENT of a
    /// previously names-only item — and STILL honor the private exclusion.
    func testLazyContentIndexingTriggersOnOpen() throws {
        SpotlightSettings.namesOnly = false
        let token = "openidx" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let fileURL = try writeTemp("opened.txt", "indexed on open \(token)")

        let (manager, mock) = makeManager()
        manager.markStartedForTesting()

        let cloud = SpotlightSource(
            name: "CloudSource", displayName: "CloudSource",
            type: "drive", localPath: nil
        )
        let priv = SpotlightSource(
            name: "PrivateSource", displayName: "PrivateSource",
            type: "drive", localPath: nil, isPrivate: true
        )
        // Both files were cataloged names-only by an earlier crawl.
        manager.seedCatalogEntriesForTesting([
            SpotlightIndexManager.identifier(remote: "CloudSource", path: "opened.txt"):
                .init(remote: "CloudSource", path: "opened.txt",
                      name: "opened.txt", size: 30, modTime: 1, contentIndexed: false),
            SpotlightIndexManager.identifier(remote: "PrivateSource", path: "opened.txt"):
                .init(remote: "PrivateSource", path: "opened.txt",
                      name: "opened.txt", size: 30, modTime: 1, contentIndexed: false)
        ])

        // OPENING the allowed cloud file indexes its content.
        let upgraded = manager.noteFileAccessedForTesting(
            remote: "CloudSource", path: "opened.txt",
            localFileURL: fileURL, sources: [cloud, priv]
        )
        XCTAssertTrue(upgraded, "opening an allowed file must index its content on demand")
        let id = SpotlightIndexManager.identifier(remote: "CloudSource", path: "opened.txt")
        let item = try XCTUnwrap(mock.item(withIdentifier: id))
        XCTAssertTrue(item.attributeSet.textContent?.contains(token) == true,
                      "the opened file's CONTENT must now be searchable")
        XCTAssertEqual(manager.catalogEntry(forIdentifier: id)?.contentIndexed, true)

        // OPENING a PRIVATE-source file must NEVER index content, even
        // though its bytes are now local.
        let privUpgraded = manager.noteFileAccessedForTesting(
            remote: "PrivateSource", path: "opened.txt",
            localFileURL: fileURL, sources: [cloud, priv]
        )
        XCTAssertFalse(privUpgraded, "private source must stay out of the index on open")
        let privId = SpotlightIndexManager.identifier(remote: "PrivateSource", path: "opened.txt")
        XCTAssertNil(mock.item(withIdentifier: privId))

        // The trigger is a no-op before the manager is started (e.g. very
        // early app launch) — must not crash or index.
        let (fresh, freshMock) = makeManager()
        fresh.seedCatalogEntriesForTesting([
            SpotlightIndexManager.identifier(remote: "CloudSource", path: "opened.txt"):
                .init(remote: "CloudSource", path: "opened.txt",
                      name: "opened.txt", size: 30, modTime: 1, contentIndexed: false)
        ])
        XCTAssertFalse(fresh.noteFileAccessedForTesting(
            remote: "CloudSource", path: "opened.txt",
            localFileURL: fileURL, sources: [cloud]
        ), "trigger must be inert before start()")
        XCTAssertTrue(freshMock.indexedItems.isEmpty)
    }

    // MARK: - Visual extractor (opt-in)

    func testVisualExtractorIsOffByDefaultAndGated() throws {
        SpotlightSettings.defaults.removeObject(forKey: "spotlightIndexImageContents")
        XCTAssertFalse(SpotlightSettings.indexImageContents, "visual indexing must be OPT-IN")

        // A real PNG on disk: with the toggle off, the extractor must
        // refuse before even decoding.
        let pngURL = tempDir.appendingPathComponent("photo.png")
        try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!.write(to: pngURL)
        XCTAssertNil(SpotlightVisualExtractor.extractVisualText(from: pngURL))

        XCTAssertTrue(SpotlightVisualExtractor.canExtract(fileExtension: "HEIC"))
        XCTAssertTrue(SpotlightVisualExtractor.canExtract(fileExtension: "mp4"))
        XCTAssertFalse(SpotlightVisualExtractor.canExtract(fileExtension: "txt"))

        // Pure combiner behavior.
        XCTAssertNil(SpotlightVisualExtractor.combinedVisualText(recognizedText: [], labels: []))
        let combined = SpotlightVisualExtractor.combinedVisualText(
            recognizedText: ["WHITEBOARD NOTES"], labels: ["document", "whiteboard"]
        )
        XCTAssertTrue(combined?.contains("WHITEBOARD NOTES") == true)
        XCTAssertTrue(combined?.contains("whiteboard") == true)
    }

    // MARK: - Encrypted rclone.conf detection (the "nothing indexed" root cause)

    func testEncryptedConfDetectionMatchesRcloneFormat() {
        // rclone's SaveConfig writes a comment line BEFORE the marker — a
        // raw hasPrefix check missed this, so encrypted configs parsed as
        // "zero sources" and Spotlight indexed nothing at all.
        let encrypted = """
        # Encrypted rclone configuration File

        RCLONE_ENCRYPT_V0:
        nonsense-base64-payload
        """
        XCTAssertTrue(RcloneConfCrypto.isEncrypted(encrypted))
        XCTAssertTrue(RcloneConfCrypto.isEncrypted("RCLONE_ENCRYPT_V0:\npayload"))
        XCTAssertFalse(RcloneConfCrypto.isEncrypted("[Drive]\ntype = drive"))
        // And an encrypted body must never parse as INI sections.
        XCTAssertTrue(SpotlightIndexManager.parseConfString(encrypted).isEmpty)
    }
}
