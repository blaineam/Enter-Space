//
//  ClientCertificateTests.swift
//  EnterSpaceTests
//
//  Client-certificate (mTLS) identities: PEM parsing/validation, PKCS#12
//  conversion (EC key re-encoded as SEC1), per-remote option mapping, and the
//  manager's import / materialize / delete life cycle. Keychain traffic is
//  served from memory under XCTest.
//

import XCTest
@testable import EnterSpace

@MainActor
final class ClientCertificateTests: XCTestCase {

    private var certPEM: String { ClientCertFixtures.certPEM }
    private var keyPEM: String { ClientCertFixtures.keyPEM }
    private var encryptedKeyPEM: String { ClientCertFixtures.encryptedKeyPEM }
    private var p12Base64: String { ClientCertFixtures.p12Base64 }

    private let mgr = ClientCertificateManager.shared
    private var created: [ClientCertificate] = []

    private var savedRoot: URL?
    private var testRoot: URL!

    override func setUp() {
        super.setUp()
        // The unsigned macOS test host (and the QA VM) cannot write into the real
        // app-group folder; certificate files go to a throwaway root instead.
        savedRoot = RcloneWorkingConfig.testDirectory
        testRoot = FileManager.default.temporaryDirectory.appendingPathComponent("certtest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: true)
        RcloneWorkingConfig.testDirectory = testRoot
    }

    override func tearDown() {
        for c in created { try? mgr.delete(c) }
        created.removeAll()
        RcloneWorkingConfig.testDirectory = savedRoot
        try? FileManager.default.removeItem(at: testRoot)
        super.tearDown()
    }

    private func name() -> String { "cert-\(UUID().uuidString.prefix(8))" }

    // MARK: PEM

    func testPEMBlocksParsesCertAndKey() {
        let blocks = ClientCertificateLogic.pemBlocks(in: certPEM + "\n" + keyPEM)
        XCTAssertEqual(blocks.map(\.label), ["CERTIFICATE", "EC PRIVATE KEY"])
    }

    func testValidateAcceptsPEMAndReportsSubject() throws {
        let v = try ClientCertificateLogic.validate(certPEM: certPEM, keyPEM: keyPEM)
        XCTAssertEqual(v.subject, "ES Test Client")
        XCTAssertFalse(v.encrypted)
    }

    func testValidateAcceptsCombinedFile() throws {
        let v = try ClientCertificateLogic.validate(certPEM: certPEM + "\n" + keyPEM, keyPEM: certPEM + "\n" + keyPEM)
        XCTAssertTrue(v.key.contains("EC PRIVATE KEY"))
    }

    func testValidateDetectsEncryptedKey() throws {
        let v = try ClientCertificateLogic.validate(certPEM: certPEM, keyPEM: encryptedKeyPEM)
        XCTAssertTrue(v.encrypted)
    }

    func testValidateRejectsMissingParts() {
        XCTAssertThrowsError(try ClientCertificateLogic.validate(certPEM: keyPEM, keyPEM: keyPEM)) {
            XCTAssertEqual($0 as? ClientCertificateError, .noCertificate)
        }
        XCTAssertThrowsError(try ClientCertificateLogic.validate(certPEM: certPEM, keyPEM: "nope")) {
            XCTAssertEqual($0 as? ClientCertificateError, .noPrivateKey)
        }
    }

    // MARK: PKCS#12

    func testPKCS12ConvertsToPEMWithSEC1ECKey() throws {
        let data = try XCTUnwrap(Data(base64Encoded: p12Base64))
        let (cert, key) = try ClientCertificateManager.convertPKCS12(data: data, passphrase: "testpw")
        XCTAssertTrue(cert.hasPrefix("-----BEGIN CERTIFICATE-----"))
        XCTAssertTrue(key.hasPrefix("-----BEGIN EC PRIVATE KEY-----"))
        // The converted key must be the same one the original PEM holds.
        let original = try XCTUnwrap(ClientCertificateLogic.pemBlocks(in: keyPEM).first)
        let converted = try XCTUnwrap(ClientCertificateLogic.pemBlocks(in: key).first)
        // SEC1: 30 len 02 01 01 04 20 <32-byte scalar> ...
        XCTAssertEqual(converted.body.subdata(in: 7..<39), original.body.subdata(in: 7..<39), "private scalar matches")
    }

    func testPKCS12WrongPassphraseThrows() throws {
        let data = try XCTUnwrap(Data(base64Encoded: p12Base64))
        XCTAssertThrowsError(try ClientCertificateManager.convertPKCS12(data: data, passphrase: "bad")) {
            XCTAssertEqual($0 as? ClientCertificateError, .wrongPassphrase)
        }
    }

    func testSEC1RejectsUnknownLength() {
        XCTAssertThrowsError(try ClientCertificateLogic.sec1ECPrivateKey(fromX963: Data(repeating: 4, count: 10)))
    }

    // MARK: option mapping

    func testOptionKeysUseOverridePrefixExceptFTP() {
        XCTAssertEqual(ClientCertificateLogic.optionKeys(remoteType: "webdav").cert, "override.client_cert")
        XCTAssertEqual(ClientCertificateLogic.optionKeys(remoteType: "s3").ca, "override.ca_cert")
        XCTAssertEqual(ClientCertificateLogic.optionKeys(remoteType: "ftp").key, "client_key")
    }

    func testSupportedTypes() {
        XCTAssertTrue(ClientCertificateLogic.supports(remoteType: "webdav"))
        XCTAssertTrue(ClientCertificateLogic.supports(remoteType: "S3"))
        XCTAssertFalse(ClientCertificateLogic.supports(remoteType: "sftp"))
        XCTAssertFalse(ClientCertificateLogic.supports(remoteType: "crypt"))
        XCTAssertFalse(ClientCertificateLogic.supports(remoteType: ""))
    }

    func testManagedIDFromPathIsDeviceIndependent() {
        let id = UUID()
        XCTAssertEqual(ClientCertificateLogic.managedID(fromPath: "/other/device/group/client-certs/\(id.uuidString).crt"), id)
        XCTAssertNil(ClientCertificateLogic.managedID(fromPath: "/etc/ssl/\(id.uuidString).crt"))
        XCTAssertNil(ClientCertificateLogic.managedID(fromPath: "/x/client-certs/not-a-uuid.crt"))
    }

    // MARK: manager

    func testImportMaterializeDelete() throws {
        let cert = try mgr.importPEM(name: name(), certPEM: certPEM, keyPEM: keyPEM, keyPassphrase: nil, caPEM: certPEM)
        created.append(cert)
        XCTAssertTrue(mgr.certificates.contains(cert))
        XCTAssertTrue(cert.hasCABundle)

        let paths = try mgr.materialize(cert)
        let root = ClientCertificateManager.rootDirectory()
        let certURL = root.appendingPathComponent(paths.cert)
        let keyURL = root.appendingPathComponent(paths.key)
        XCTAssertTrue(FileManager.default.fileExists(atPath: certURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keyURL.path))
        XCTAssertNotNil(paths.ca)
        XCTAssertEqual(mgr.certificate(forPath: paths.cert), cert)
        let attrs = try FileManager.default.attributesOfItem(atPath: keyURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        try mgr.delete(cert)
        created.removeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: keyURL.path))
        XCTAssertFalse(mgr.certificates.contains(cert))
    }

    func testEncryptedKeyKeepsPassphraseForClientPass() throws {
        let cert = try mgr.importPEM(name: name(), certPEM: certPEM, keyPEM: encryptedKeyPEM, keyPassphrase: "pw", caPEM: nil)
        created.append(cert)
        XCTAssertTrue(cert.keyEncrypted)
        XCTAssertEqual(mgr.keyPassphrase(for: cert), "pw")
    }

    func testDuplicateNameRejected() throws {
        let n = name()
        created.append(try mgr.importPEM(name: n, certPEM: certPEM, keyPEM: keyPEM, keyPassphrase: nil, caPEM: nil))
        XCTAssertThrowsError(try mgr.importPEM(name: n.uppercased(), certPEM: certPEM, keyPEM: keyPEM, keyPassphrase: nil, caPEM: nil)) {
            XCTAssertEqual($0 as? ClientCertificateError, .duplicateName)
        }
    }
}
