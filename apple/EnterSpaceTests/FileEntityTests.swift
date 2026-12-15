//
//  FileEntityTests.swift
//  EnterSpaceTests
//
//  The App Intents / Spotlight file entity: identity, display strings,
//  symbols, donated attributes, and the catalog-entry mapping (source display
//  name, base64 file names, unknown modification dates).
//

import XCTest
import AppIntents
import CoreSpotlight
@testable import EnterSpace

/// The 26 SDK ships its own `AppIntents.FileEntity`; pin ours.
private typealias FileEntity = EnterSpace.FileEntity

final class FileEntityTests: XCTestCase {

    private func entity(name: String = "report.pdf", path: String = "Docs/2024/report.pdf",
                        size: Int64 = 2_048, date: Date? = Date(timeIntervalSince1970: 1_700_000_000)) -> FileEntity {
        FileEntity(id: SpotlightIndexManager.identifier(remote: "R", path: path), name: name, remote: "R",
                   remoteDisplayName: "My Drive", path: path, size: size, modificationDate: date, isLocallyIndexed: true)
    }

    func testInitDerivesFolderAndSize() {
        let e = entity()
        XCTAssertEqual(e.folder, "Docs/2024")
        XCTAssertEqual(e.size, 2_048)
        XCTAssertEqual(e.id, "esfile|R|Docs/2024/report.pdf")
        XCTAssertEqual(entity(path: "top.txt").folder, "", "a file at the root has no folder")
    }

    func testIdentifierRoundTripsThroughParse() throws {
        let id = SpotlightIndexManager.identifier(remote: "My Drive", path: "a|b/c.txt")
        let parsed = try XCTUnwrap(SpotlightIndexManager.parseIdentifier(id))
        XCTAssertEqual(parsed.remote, "My Drive")
        XCTAssertEqual(parsed.path, "a|b/c.txt", "a pipe inside the path survives")
        XCTAssertNil(SpotlightIndexManager.parseIdentifier("other|R|p"))
        XCTAssertNil(SpotlightIndexManager.parseIdentifier("esfile||p"))
        XCTAssertNil(SpotlightIndexManager.parseIdentifier("esfile|R"))
    }

    func testSymbolNames() {
        XCTAssertEqual(FileEntity.symbolName(forFileName: "a.PDF"), "doc.richtext")
        XCTAssertEqual(FileEntity.symbolName(forFileName: "a.jpg"), "photo")
        XCTAssertEqual(FileEntity.symbolName(forFileName: "a.mkv"), "film")
        XCTAssertEqual(FileEntity.symbolName(forFileName: "a.flac"), "music.note")
        XCTAssertEqual(FileEntity.symbolName(forFileName: "a.7z"), "doc.zipper")
        XCTAssertEqual(FileEntity.symbolName(forFileName: "a.md"), "doc.text")
        XCTAssertEqual(FileEntity.symbolName(forFileName: "a.swift"), "chevron.left.forwardslash.chevron.right")
        XCTAssertEqual(FileEntity.symbolName(forFileName: "noextension"), "doc")
        XCTAssertEqual(FileEntity.symbolName(forFileName: "a.unknownext"), "doc")
    }

    func testAttributeSetDonatesNameLocationSizeAndKeywords() {
        let e = entity()
        let a = e.attributeSet
        XCTAssertEqual(a.displayName, "report.pdf")
        XCTAssertEqual(a.title, "report.pdf")
        XCTAssertEqual(a.contentDescription, "My Drive/Docs/2024")
        XCTAssertEqual(a.fileSize, NSNumber(value: 2_048))
        XCTAssertEqual(a.contentModificationDate, e.modificationDate)
        XCTAssertEqual(a.keywords ?? [], ["My Drive", "Enter Space"])
        XCTAssertEqual(entity(path: "top.pdf").attributeSet.contentDescription, "My Drive", "no folder: just the storage name")
        _ = e.displayRepresentation
        _ = entity(path: "top.pdf").displayRepresentation
    }

    func testFromCatalogEntryUsesSourceDisplayNameAndDecodesBase64Names() {
        let entry = SpotlightIndexManager.CatalogEntry(
            remote: "src", path: "Docs/aGVsbG8ud29ybGQ=.txt", name: "aGVsbG8ud29ybGQ=.txt",
            size: 77, modTime: 1_700_000_000, contentIndexed: true)
        let sources = [SpotlightSource(name: "src", displayName: "Photos NAS", type: "sftp", localPath: nil)]
        let e = FileEntity.from(entry, sources: sources)
        XCTAssertEqual(e.remoteDisplayName, "Photos NAS")
        XCTAssertEqual(e.id, "esfile|src|Docs/aGVsbG8ud29ybGQ=.txt")
        XCTAssertEqual(e.size, 77)
        XCTAssertTrue(e.isLocallyIndexed)
        XCTAssertEqual(e.modificationDate, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(e.folder, "Docs")
        XCTAssertEqual(e.name, Base64FileNameHelper.displayName(for: "aGVsbG8ud29ybGQ=.txt", isDir: false))
    }

    func testFromCatalogEntryFallsBackToRemoteNameAndHidesUnknownDate() {
        let entry = SpotlightIndexManager.CatalogEntry(remote: "plain", path: "x.txt", name: "x.txt", size: 1, modTime: 0, contentIndexed: false)
        let e = FileEntity.from(entry, sources: [])
        XCTAssertEqual(e.remoteDisplayName, "plain")
        XCTAssertNil(e.modificationDate, "a zero timestamp means unknown, not 1970")
        XCTAssertFalse(e.isLocallyIndexed)
        let prefixed = DeviceIdentifier.shared.addPrefix(to: "My Folder")
        let p = SpotlightIndexManager.CatalogEntry(remote: prefixed, path: "y.txt", name: "y.txt", size: 1, modTime: 5, contentIndexed: false)
        XCTAssertEqual(FileEntity.from(p, sources: []).remoteDisplayName, "My Folder", "this device's prefix is stripped for display")
    }
}
