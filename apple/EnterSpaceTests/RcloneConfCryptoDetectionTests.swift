//
//  RcloneConfCryptoDetectionTests.swift
//  EnterSpaceTests
//
//  `RcloneConfCrypto.isEncrypted` decides whether the editor and the
//  concurrency policy treat rclone.conf as INI or as an encrypted blob.
//  rclone's own SaveConfig writes a comment + blank line BEFORE the marker,
//  so a naive prefix check misreads every real encrypted config as plaintext
//  (and then parses zero remotes).
//

import XCTest
@testable import EnterSpace

final class RcloneConfCryptoDetectionTests: XCTestCase {

    func testRecognisesRcloneSaveConfigLayout() {
        let real = "# Encrypted rclone configuration File\n\nRCLONE_ENCRYPT_V0:\nAAAABBBBCCCC\n"
        XCTAssertTrue(RcloneConfCrypto.isEncrypted(real))
        XCTAssertTrue(RcloneConfCrypto.isEncrypted(Data(real.utf8)))
    }

    func testBareMarkerAndSemicolonComments() {
        XCTAssertTrue(RcloneConfCrypto.isEncrypted("RCLONE_ENCRYPT_V0:\nxyz"))
        XCTAssertTrue(RcloneConfCrypto.isEncrypted("; note\n   \n  RCLONE_ENCRYPT_V0:  \nxyz"))
    }

    func testPlaintextConfigsAreNotEncrypted() {
        XCTAssertFalse(RcloneConfCrypto.isEncrypted("[gdrive]\ntype = drive\n"))
        XCTAssertFalse(RcloneConfCrypto.isEncrypted(""))
        XCTAssertFalse(RcloneConfCrypto.isEncrypted("# only comments\n"))
        // Marker appearing later (e.g. inside a value) is not an encrypted file.
        XCTAssertFalse(RcloneConfCrypto.isEncrypted("[x]\ndescription = RCLONE_ENCRYPT_V0:\n"))
        XCTAssertFalse(RcloneConfCrypto.isEncrypted("RCLONE_ENCRYPT_V0:extra\n"), "marker must be the whole line")
    }

    func testNonUTF8DataIsNotEncrypted() {
        XCTAssertFalse(RcloneConfCrypto.isEncrypted(Data([0xff, 0xfe, 0x00, 0x01])))
    }

    func testDecryptRefusesPlaintextFileAndEncryptRefusesEmptyPassword() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("plain-\(UUID().uuidString).conf")
        try "[x]\ntype = local\n".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertThrowsError(try RcloneConfCrypto.decrypt(at: url, password: "pw")) { err in
            guard case RcloneConfCrypto.CryptoError.malformedHeader = err else { return XCTFail("\(err)") }
        }
        XCTAssertThrowsError(try RcloneConfCrypto.encryptAndSave(plaintext: "[y]\n", to: url, password: "")) { err in
            guard case RcloneConfCrypto.CryptoError.missingPassword = err else { return XCTFail("\(err)") }
        }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "[x]\ntype = local\n",
                       "a refused save must not touch the file")
    }
}
