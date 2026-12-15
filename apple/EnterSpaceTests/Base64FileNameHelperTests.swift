//
//  Base64FileNameHelperTests.swift
//  EnterSpaceTests
//
//  Some backends store base64-encoded names; the browser shows them decoded
//  and must re-encode on rename only when the original was encoded. A false
//  positive renames a normal file to gibberish on the remote.
//

import XCTest
@testable import EnterSpace

final class Base64FileNameHelperTests: XCTestCase {

    func testDetectsEncodedStemAndDecodesDisplayName() {
        let enc = Base64FileNameHelper.encodeStem("Holiday Photos 2025")
        XCTAssertTrue(Base64FileNameHelper.isBase64Encoded(enc))
        XCTAssertEqual(Base64FileNameHelper.displayName(for: "\(enc).jpg", isDir: false), "Holiday Photos 2025.jpg")
        XCTAssertEqual(Base64FileNameHelper.displayName(for: enc, isDir: true), "Holiday Photos 2025")
    }

    func testOrdinaryNamesAreNotTreatedAsBase64() {
        // Real-world names that happen to be base64-alphabet and length%4 == 0
        // must still be rejected when they don't decode to clean UTF-8.
        for name in ["abc", "IMG_1234", "Readme", "test", "a=bc", "ab==cd==", "////"] {
            XCTAssertFalse(Base64FileNameHelper.isBase64Encoded(name), name)
        }
        XCTAssertEqual(Base64FileNameHelper.displayName(for: "IMG_1234.HEIC", isDir: false), "IMG_1234.HEIC")
    }

    func testControlCharactersInDecodedOutputAreRejected() {
        let enc = Data([0x41, 0x00, 0x42, 0x43]).base64EncodedString() // "A\0BC"
        XCTAssertFalse(Base64FileNameHelper.isBase64Encoded(enc))
    }

    func testDirectoriesKeepDotsInStem() {
        let (stem, ext) = Base64FileNameHelper.splitExtension("v1.2", isDir: true)
        XCTAssertEqual(stem, "v1.2")
        XCTAssertNil(ext)
    }

    func testRenameEncodesOnlyWhenOriginalWasEncoded() {
        let encodedOriginal = Base64FileNameHelper.encodedName(from: "Report.pdf", isDir: false)
        let renamed = Base64FileNameHelper.remoteNameForRename(newDisplayName: "Final Report.pdf",
                                                               originalRawName: encodedOriginal, isDir: false)
        XCTAssertEqual(renamed, "\(Base64FileNameHelper.encodeStem("Final Report")).pdf")
        XCTAssertEqual(Base64FileNameHelper.displayName(for: renamed, isDir: false), "Final Report.pdf")

        XCTAssertEqual(Base64FileNameHelper.remoteNameForRename(newDisplayName: "New.pdf",
                                                                originalRawName: "Old.pdf", isDir: false),
                       "New.pdf", "plain originals stay plain")
    }
}
