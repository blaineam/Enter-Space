//
//  ClientCertificateE2ETests.swift
//  EnterSpaceTests
//
//  Client-certificate (mTLS) support, end to end through the APP's own code
//  against a server that really REQUIRES client certificates:
//
//    ClientCertificateManager.importPEM / importPKCS12  (the Import sheet's calls)
//      -> ClientCertificateApply.apply  (what Save writes into the remote)
//      -> a REAL `rclone rcd` built from the fork (the engine the app ships)
//      -> TLS handshake with `rclone serve webdav --client-ca` (Scripts/mtls-stub.sh)
//      -> operations/list returns the hosted file, or the right TLS error.
//
//  HOW IT IS HERMETIC
//  ------------------
//  `Scripts/client-cert-e2e-qa.sh` (Soren suite `client-cert-e2e`) starts, OUTSIDE
//  this process: the stub (own throwaway CA, server and client certs), and a QA
//  `rclone rcd --rc-no-auth` with a temp rclone.conf whose WORKING DIRECTORY is
//  the certificate root. It copies the stub's identities and an `info.json`
//  (rc address, stub URL, directories) into this host's container temp dir —
//  the sandboxed host gets no environment, so a file is how addresses arrive.
//  The test points `RcloneWorkingConfig.testDirectory` at that same root, so
//  `materialize` writes the files where the daemon's cwd resolves the RELATIVE
//  `client-certs/<uuid>.crt` paths stored in the remote's config — exactly the
//  contract the app relies on in production.
//
//  The test host is the isolated .syncqa identity (ES_FSKIT_TEST App Group, ad
//  hoc, no keychain groups); the Keychain here is the in-memory ESKeychain
//  store of any XCTest process. The class SKIPS under any other identity or
//  without the stub info, and the script FAILS on a skip or a short test count.
//

#if os(macOS)
import XCTest
@testable import EnterSpace

// MARK: - Config store over a real rcd

/// `RemoteConfigStore` backed by the QA daemon's rc API (config/get, config/update,
/// config/delete + config/create for key removal, core/obscure): the same
/// operations `RcloneRemoteConfigStore` performs through librclone, against a
/// throwaway rclone.conf.
@MainActor
final class RCDConfigStore: RemoteConfigStore {
    let rc: URL
    var names: [(name: String, type: String)] = []

    init(rc: URL) { self.rc = rc }

    var remoteList: [(name: String, type: String)] { names }

    func config(of name: String) async throws -> [String: String] {
        let json = try await RCDClient.call(rc, "config/get", ["name": name])
        return json.compactMapValues { $0 as? String }
    }

    func update(_ name: String, parameters: [String: Any]) async throws {
        _ = try await RCDClient.call(rc, "config/update",
                                     ["name": name, "parameters": parameters, "opt": ["nonInteractive": true]])
    }

    /// rc has no "remove key" call: rebuild the section without them (the stored
    /// values are already obscured, so `noObscure`).
    func removeKeys(_ name: String, keys: [String]) async throws {
        var section = try await config(of: name)
        let type = section.removeValue(forKey: "type") ?? ""
        for k in keys { section[k] = nil }
        _ = try await RCDClient.call(rc, "config/delete", ["name": name])
        _ = try await RCDClient.call(rc, "config/create",
                                     ["name": name, "type": type, "parameters": section,
                                      "opt": ["nonInteractive": true, "noObscure": true]])
    }

    func obscure(_ clear: String) async throws -> String {
        let json = try await RCDClient.call(rc, "core/obscure", ["clear": clear])
        guard let out = json["obscured"] as? String else {
            throw NSError(domain: "ClientCertificateE2E", code: -1, userInfo: [NSLocalizedDescriptionKey: "no obscured value"])
        }
        return out
    }
}

@MainActor
enum RCDClient {
    @discardableResult
    static func call(_ base: URL, _ endpoint: String, _ body: [String: Any], timeout: TimeInterval = 40) async throws -> [String: Any] {
        var request = URLRequest(url: base.appendingPathComponent(endpoint))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "ClientCertificateE2E", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "\(endpoint): \(json["error"] ?? String(decoding: data, as: UTF8.self))"])
        }
        return json
    }
}

// MARK: - Tests

@MainActor
final class ClientCertificateE2ETests: XCTestCase {

    private struct Info: Decodable {
        let rc: String            // http://127.0.0.1:PORT/
        let stubURL: String       // https://localhost:PORT
        let stubDir: String       // the stub's identities, readable by this sandboxed host
        let certRoot: String      // the daemon's cwd == RcloneWorkingConfig.testDirectory
    }

    private let mgr = ClientCertificateManager.shared
    private var info: Info!
    private var rcURL: URL!
    private var store: RCDConfigStore!
    private var created: [ClientCertificate] = []
    private var remotes: [String] = []
    private var savedRoot: URL?

    override func setUp() async throws {
        try await super.setUp()
        guard ESAppGroup.isFSKitTestVariant,
              Bundle.main.bundleIdentifier?.hasSuffix(".syncqa") == true else {
            throw XCTSkip("client-cert-e2e runs only in the isolated .syncqa identity — see Scripts/client-cert-e2e-qa.sh")
        }
        let infoURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-client-cert-e2e", isDirectory: true).appendingPathComponent("info.json")
        guard let data = try? Data(contentsOf: infoURL),
              let decoded = try? JSONDecoder().decode(Info.self, from: data),
              let url = URL(string: decoded.rc) else {
            throw XCTSkip("no stub info at \(infoURL.path) — run Scripts/client-cert-e2e-qa.sh")
        }
        guard (try? await RCDClient.call(url, "core/version", [:], timeout: 5)) != nil else {
            throw XCTSkip("no QA rclone rcd on \(url) — run Scripts/client-cert-e2e-qa.sh")
        }
        info = decoded
        rcURL = url
        store = RCDConfigStore(rc: url)
        Rclone.qaRcUrlOverride = url
        savedRoot = RcloneWorkingConfig.testDirectory
        RcloneWorkingConfig.testDirectory = URL(fileURLWithPath: decoded.certRoot, isDirectory: true)
    }

    override func tearDown() async throws {
        if rcURL != nil {
            for name in remotes { _ = try? await RCDClient.call(rcURL, "config/delete", ["name": name]) }
            _ = try? await RCDClient.call(rcURL, "fscache/clear", [:])
        }
        remotes = []
        for c in created { try? mgr.delete(c) }
        created = []
        if info != nil { RcloneWorkingConfig.testDirectory = savedRoot }
        Rclone.qaRcUrlOverride = nil
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private func stubText(_ file: String) throws -> String {
        try String(contentsOfFile: "\(info.stubDir)/\(file)", encoding: .utf8)
    }

    private func uniqueName() -> String { "e2e-\(UUID().uuidString.prefix(8))" }

    private func importPEM(cert: String = "client.crt", key: String = "client.key",
                           passphrase: String? = nil, withCA: Bool = false) throws -> ClientCertificate {
        let c = try mgr.importPEM(name: uniqueName(), certPEM: try stubText(cert), keyPEM: try stubText(key),
                                  keyPassphrase: passphrase, caPEM: withCA ? try stubText("ca.crt") : nil)
        created.append(c)
        return c
    }

    /// A real webdav remote pointing at the stub, with no certificate.
    private func makeRemote() async throws -> String {
        let name = "qa\(UUID().uuidString.prefix(8).lowercased())"
        _ = try await RCDClient.call(rcURL, "config/create",
                                     ["name": name, "type": "webdav",
                                      "parameters": ["url": info.stubURL, "vendor": "rclone"],
                                      "opt": ["nonInteractive": true]])
        remotes.append(name)
        store.names.append((name, "webdav"))
        return name
    }

    private func apply(_ choice: ClientCertificateChoice, to remote: String) async throws {
        try await ClientCertificateApply.apply(choice, remoteName: remote, remoteType: "webdav", store: store)
    }

    /// `operations/list` on the remote: the names returned, or the engine's error.
    private func list(_ remote: String) async -> (names: [String], error: String?) {
        // Listings are cached per remote name; a changed config must be re-read.
        _ = try? await RCDClient.call(rcURL, "fscache/clear", [:])
        do {
            let json = try await RCDClient.call(rcURL, "operations/list", ["fs": "\(remote):", "remote": ""], timeout: 40)
            let items = json["list"] as? [[String: Any]] ?? []
            return (items.compactMap { $0["Name"] as? String }, nil)
        } catch {
            return ([], (error as NSError).localizedDescription)
        }
    }

    private func assertListsHello(_ remote: String, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) async {
        let r = await list(remote)
        XCTAssertNil(r.error, "\(message) listing failed: \(r.error ?? "")", file: file, line: line)
        XCTAssertTrue(r.names.contains("hello.txt"), "\(message) hello.txt not listed: \(r.names)", file: file, line: line)
    }

    private func assertRejected(_ remote: String, pattern: String, _ message: String = "",
                                file: StaticString = #filePath, line: UInt = #line) async {
        let r = await list(remote)
        guard let err = r.error else {
            XCTFail("\(message) expected failure but listed \(r.names)", file: file, line: line)
            return
        }
        XCTAssertNotNil(err.range(of: pattern, options: [.regularExpression, .caseInsensitive]),
                        "\(message) failed, but not with /\(pattern)/: \(err)", file: file, line: line)
    }

    /// The stored config holds RELATIVE paths for exactly this identity — never absolute.
    private func assertRelativePaths(_ remote: String, cert: ClientCertificate, ca: Bool,
                                     file: StaticString = #filePath, line: UInt = #line) async throws {
        let section = try await store.config(of: remote)
        let id = cert.id.uuidString
        XCTAssertEqual(section["override.client_cert"], "client-certs/\(id).crt", file: file, line: line)
        XCTAssertEqual(section["override.client_key"], "client-certs/\(id).key", file: file, line: line)
        if ca {
            XCTAssertEqual(section["override.ca_cert"], "client-certs/\(id).ca.crt", file: file, line: line)
        } else {
            XCTAssertNil(section["override.ca_cert"], file: file, line: line)
        }
        for key in ["override.client_cert", "override.client_key", "override.ca_cert"] {
            if let v = section[key] {
                XCTAssertFalse(v.hasPrefix("/"), "\(key) must be relative, got \(v)", file: file, line: line)
                XCTAssertFalse(v.contains(info.certRoot), "\(key) leaks the container path: \(v)", file: file, line: line)
            }
        }
        // …and the files really are where the daemon's cwd resolves them.
        for ext in ["crt", "key"] + (ca ? ["ca.crt"] : []) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: "\(info.certRoot)/client-certs/\(id).\(ext)"),
                          "\(id).\(ext) was not written under the certificate root", file: file, line: line)
        }
    }

    // MARK: - Cases

    /// (a) PEM pair + CA bundle -> Apply -> the daemon completes mutual TLS.
    func testPEMIdentityConnectsToAMutualTLSServer() async throws {
        let remote = try await makeRemote()
        let cert = try importPEM(withCA: true)
        XCTAssertTrue(cert.hasCABundle)
        try await apply(.managed(cert.id), to: remote)
        try await assertRelativePaths(remote, cert: cert, ca: true)
        await assertListsHello(remote, "PEM pair")
    }

    /// (b) Switching to None removes the options; the server then demands a certificate.
    func testNoneRemovesTheCertificateAndTheServerRejects() async throws {
        let remote = try await makeRemote()
        // Never had a certificate: rejected for lack of one (trust comes from the daemon's global CA).
        await assertRejected(remote, pattern: "certificate required", "no certificate yet")

        let cert = try importPEM()
        try await apply(.managed(cert.id), to: remote)
        await assertListsHello(remote, "with certificate")

        try await apply(.none, to: remote)
        let section = try await store.config(of: remote)
        for key in ClientCertificateApply.ownedKeys(remoteType: "webdav") {
            XCTAssertNil(section[key], "\(key) should be gone after None")
        }
        XCTAssertEqual(section["type"], "webdav")
        XCTAssertEqual(section["url"], info.stubURL, "removing the keys must keep the rest of the remote")
        await assertRejected(remote, pattern: "certificate required", "after None")
    }

    /// (c) A certificate the server's CA did not sign is rejected.
    func testUntrustedCertificateIsRejected() async throws {
        let remote = try await makeRemote()
        let rogue = try importPEM(cert: "untrusted.crt", key: "untrusted.key")
        try await apply(.managed(rogue.id), to: remote)
        try await assertRelativePaths(remote, cert: rogue, ca: false)
        await assertRejected(remote, pattern: "bad certificate|unknown certificate|certificate required|unknown ca|certificate",
                             "untrusted certificate")
    }

    /// (d) PKCS#12 bundle -> importPKCS12 -> Apply -> lists.
    func testPKCS12BundleConnects() async throws {
        let remote = try await makeRemote()
        let data = try Data(contentsOf: URL(fileURLWithPath: "\(info.stubDir)/client.p12"))
        let cert = try mgr.importPKCS12(name: uniqueName(), data: data, passphrase: "testpw", caPEM: nil)
        created.append(cert)
        XCTAssertFalse(cert.keyEncrypted, "the p12's key is converted to an unencrypted PEM key")
        try await apply(.managed(cert.id), to: remote)
        try await assertRelativePaths(remote, cert: cert, ca: false)
        await assertListsHello(remote, "PKCS#12")

        XCTAssertThrowsError(try mgr.importPKCS12(name: uniqueName(), data: data, passphrase: "wrong", caPEM: nil)) {
            XCTAssertEqual($0 as? ClientCertificateError, .wrongPassphrase)
        }
    }

    /// (e) An encrypted key: Apply obscures the passphrase through the daemon and mTLS completes.
    func testEncryptedKeyConnectsWithItsPassphrase() async throws {
        let remote = try await makeRemote()
        let cert = try importPEM(key: "client-encrypted.key", passphrase: "pw")
        XCTAssertTrue(cert.keyEncrypted)
        try await apply(.managed(cert.id), to: remote)
        try await assertRelativePaths(remote, cert: cert, ca: false)
        let section = try await store.config(of: remote)
        let stored = try XCTUnwrap(section["override.client_pass"], "client_pass must be set for an encrypted key")
        XCTAssertNotEqual(stored, "pw", "client_pass must be stored obscured, not in clear")
        await assertListsHello(remote, "encrypted key")
    }

    /// (e2) The wrong passphrase fails (and nothing in the config reveals it).
    func testWrongKeyPassphraseFails() async throws {
        let remote = try await makeRemote()
        let cert = try importPEM(key: "client-encrypted.key", passphrase: "not-the-passphrase")
        try await apply(.managed(cert.id), to: remote)
        await assertRejected(remote, pattern: "decrypt|password|incorrect|x509|pkcs|private key|pem",
                             "wrong passphrase")
        let section = try await store.config(of: remote)
        XCTAssertFalse(section.values.contains("not-the-passphrase"))
    }

    /// Re-applying a plain identity over an encrypted one removes the stale
    /// `client_pass` (the removeKeys path) and still connects.
    func testSwitchingFromEncryptedToPlainRemovesClientPass() async throws {
        let remote = try await makeRemote()
        let encrypted = try importPEM(key: "client-encrypted.key", passphrase: "pw")
        try await apply(.managed(encrypted.id), to: remote)
        var section = try await store.config(of: remote)
        XCTAssertNotNil(section["override.client_pass"])

        let plain = try importPEM(withCA: true)
        try await apply(.managed(plain.id), to: remote)
        section = try await store.config(of: remote)
        XCTAssertNil(section["override.client_pass"], "a plain key must not keep the old passphrase")
        try await assertRelativePaths(remote, cert: plain, ca: true)
        await assertListsHello(remote, "after switching to a plain identity")
    }

    /// (f) Per-remote scoping: same URL, one remote with a certificate, one without.
    func testCertificateAppliesOnlyToItsOwnRemote() async throws {
        let withCert = try await makeRemote()
        let without = try await makeRemote()
        let cert = try importPEM()
        try await apply(.managed(cert.id), to: withCert)
        await assertListsHello(withCert, "remote with certificate")
        await assertRejected(without, pattern: "certificate required", "remote without certificate")
        let other = try await store.config(of: without)
        XCTAssertNil(other["override.client_cert"])
        // …and in the other order, so nothing is order-dependent or cached across remotes.
        await assertRejected(without, pattern: "certificate required", "remote without certificate, again")
        await assertListsHello(withCert, "remote with certificate, again")
    }
}
#endif
