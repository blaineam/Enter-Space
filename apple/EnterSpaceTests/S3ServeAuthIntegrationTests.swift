//
//  S3ServeAuthIntegrationTests.swift
//  EnterSpaceTests
//
//  LIVE verification that S3 serve credentials are actually ENFORCED — not
//  that our code builds the right dictionary, but that a real
//  `rclone serve s3` started through the real `serve/start` payload answers a
//  correctly signed request and refuses everything else.
//
//  The daemon is NOT started by the test (a unit test can't fork a long-lived
//  server reliably in CI), so the whole class skips itself unless one is already
//  running and it has been told where.
//
//  Telling it where needs a note: the macOS test host is a SANDBOXED app, and
//  xcodebuild passes it no environment at all — neither a plain variable nor a
//  TEST_RUNNER_-prefixed one survives (measured: the host sees 47 variables,
//  none of them ours). So the address is read from a one-line file inside the
//  host's own container, which the shell can write and the sandbox can read.
//  To run the live check:
//
//    rclone rcd --rc-addr 127.0.0.1:5577 --rc-no-auth &
//    echo http://127.0.0.1:5577 > \
//      ~/Library/Containers/com.blainemiller.ReSpace/Data/es-test-rclone-rc
//    xcodebuild test ... -only-testing:EnterSpaceTests/S3ServeAuthIntegrationTests
//
//  ES_TEST_RCLONE_RC still works wherever the environment does survive (an
//  unsandboxed host, a `swift test` harness), and takes precedence. Add
//  ES_TEST_RCLONE_USER / ES_TEST_RCLONE_PASS, or a "user:pass@" prefix in the
//  file's URL, if the daemon uses --rc-user.
//
//  The requests below are signed by hand with AWS Signature V4 — no rclone on
//  the client side — so a pass here proves an ordinary S3 client is held to the
//  credentials, and an anonymous one is turned away.
//

import XCTest
import CryptoKit
@testable import EnterSpace

final class S3ServeAuthIntegrationTests: XCTestCase {

    private struct RC {
        let base: URL
        let user: String?
        let pass: String?
    }

    /// One line: the base URL of a running `rclone rcd`. Lives in the host's
    /// container because a sandboxed macOS test host receives no environment.
    private static let addressFile = "es-test-rclone-rc"

    private func rc() throws -> RC {
        let env = ProcessInfo.processInfo.environment
        let raw = env["ES_TEST_RCLONE_RC"] ?? (try? String(
            contentsOf: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(Self.addressFile),
            encoding: .utf8
        ))?.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let raw, !raw.isEmpty, let url = URL(string: raw), url.host != nil else {
            throw XCTSkip("""
                No rclone rcd address. Start one and write its URL to \
                \(NSHomeDirectory())/\(Self.addressFile) (or set ES_TEST_RCLONE_RC \
                where the environment survives) to run the live S3 auth check.
                """)
        }
        return RC(base: url,
                  user: env["ES_TEST_RCLONE_USER"] ?? url.user,
                  pass: env["ES_TEST_RCLONE_PASS"] ?? url.password)
    }

    /// A stale address — a daemon that has since been stopped, a file left over
    /// from a previous run — must SKIP, not fail. A red test on a machine that
    /// simply has no rcd running teaches everyone to ignore the suite.
    private func requireReachable(_ rc: RC) async throws {
        do {
            let (status, body) = try await post(rc, "core/version", [:])
            guard status == 200 else {
                throw XCTSkip("rclone rcd at \(rc.base.absoluteString) answered core/version with HTTP \(status): \(body.prefix(120))")
            }
        } catch let skip as XCTSkip {
            throw skip
        } catch {
            throw XCTSkip("no rclone rcd reachable at \(rc.base.absoluteString) — \(error.localizedDescription)")
        }
    }

    // MARK: - The live check

    func testCredentialsAreEnforcedOnARealServe() async throws {
        let rc = try rc()
        try await requireReachable(rc)
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }

        let key = S3ServeCredentials.generateAccessKeyID()
        let secret = S3ServeCredentials.generateSecretAccessKey()
        let port = freePort()

        // The EXACT payload ServeManager builds — auth_key as an ARRAY.
        let params: [String: Any] = [
            "type": "s3",
            "fs": fixture.path,
            "addr": "127.0.0.1:\(port)",
            "auth_key": S3ServeCredentials.authKeyPairs(accessKeyID: key, secretAccessKey: secret),
            "force_path_style": true
        ]
        let (status, body) = try await post(rc, "serve/start", params)
        XCTAssertEqual(status, 200, "serve/start rejected the array form: \(body)")
        let decoded = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
        let serverId = try XCTUnwrap(decoded?["id"] as? String, "no server id in \(body)")
        addTeardownBlock { _ = try? await self.post(rc, "serve/stop", ["id": serverId]) }
        try await Task.sleep(nanoseconds: 700_000_000)

        let host = "127.0.0.1:\(port)"
        let path = "/bucket/hello.txt"

        // 1. The right pair gets the bytes.
        let good = try await signedGet(host: host, path: path, accessKey: key, secret: secret)
        XCTAssertEqual(good.status, 200, "a correctly signed request must be served: \(good.body)")
        XCTAssertTrue(good.body.contains("enter-space"), "expected the fixture's content, got \(good.body)")

        // 2. A different key is refused.
        let wrongKey = try await signedGet(host: host, path: path,
                                           accessKey: S3ServeCredentials.generateAccessKeyID(),
                                           secret: S3ServeCredentials.generateSecretAccessKey())
        XCTAssertFalse((200...299).contains(wrongKey.status),
                       "a wrong key was SERVED (status \(wrongKey.status))")

        // 3. The right key with the wrong secret is refused.
        let wrongSecret = try await signedGet(host: host, path: path, accessKey: key,
                                              secret: S3ServeCredentials.generateSecretAccessKey())
        XCTAssertFalse((200...299).contains(wrongSecret.status),
                       "a wrong secret was SERVED (status \(wrongSecret.status))")

        // 4. Anonymous is refused. This is the one that matters: before this
        //    feature an S3 serve had no credentials at all and answered anyone.
        let anonymous = try await unsignedGet(host: host, path: path)
        XCTAssertFalse((200...299).contains(anonymous.status),
                       "an ANONYMOUS request was SERVED (status \(anonymous.status)) — the serve is unauthenticated")
    }

    /// The encoding trap itself, proven live: the flat comma string that looks
    /// like the obvious way to pass a pair is rejected by rclone.
    func testFlatCommaStringIsRejectedByRclone() async throws {
        let rc = try rc()
        try await requireReachable(rc)
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }

        let params: [String: Any] = [
            "type": "s3",
            "fs": fixture.path,
            "addr": "127.0.0.1:\(freePort())",
            // Deliberately WRONG shape — a flat string instead of [String].
            "auth_key": "AKIAENTERSPACE01XYZQ,uZ9nQ2pR7sT4vW6xY8zA1bC3dE5fG7hJ9kL0mN2p"
        ]
        let (status, body) = try await post(rc, "serve/start", params)
        XCTAssertNotEqual(status, 200, "rclone accepted the flat form; the array-only rule may be stale")
        XCTAssertTrue(body.contains("expecting a single comma"),
                      "expected the CSV-split error, got: \(body)")
    }

    // MARK: - Fixture

    private func makeFixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-s3-auth-\(UUID().uuidString)", isDirectory: true)
        let bucket = root.appendingPathComponent("bucket", isDirectory: true)
        try FileManager.default.createDirectory(at: bucket, withIntermediateDirectories: true)
        try Data("enter-space\n".utf8).write(to: bucket.appendingPathComponent("hello.txt"))
        return root
    }

    private func freePort() -> Int {
        for _ in 0..<200 {
            let port = Int.random(in: 49_152...60_000)
            let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(port).bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bound == 0 { return port }
        }
        return 58_333
    }

    // MARK: - rclone RC

    private func post(_ rc: RC, _ endpoint: String, _ params: [String: Any]) async throws -> (status: Int, body: String) {
        var request = URLRequest(url: rc.base.appendingPathComponent(endpoint))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let user = rc.user, let pass = rc.pass,
           let creds = "\(user):\(pass)".data(using: .utf8) {
            request.setValue("Basic \(creds.base64EncodedString())", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: params)
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? -1,
                String(decoding: data, as: UTF8.self))
    }

    // MARK: - A real S3 client: AWS Signature V4, by hand

    private func unsignedGet(host: String, path: String) async throws -> (status: Int, body: String) {
        let request = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, String(decoding: data, as: UTF8.self))
    }

    private func signedGet(host: String, path: String, accessKey: String, secret: String) async throws -> (status: Int, body: String) {
        let region = "us-east-1", service = "s3", payloadHash = "UNSIGNED-PAYLOAD"

        let formatter = DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let now = Date()
        let amzDate = formatter.string(from: now)
        formatter.dateFormat = "yyyyMMdd"
        let dateStamp = formatter.string(from: now)

        let canonicalHeaders = "host:\(host)\nx-amz-content-sha256:\(payloadHash)\nx-amz-date:\(amzDate)\n"
        let signedHeaders = "host;x-amz-content-sha256;x-amz-date"
        let canonicalRequest = ["GET", path, "", canonicalHeaders, signedHeaders, payloadHash]
            .joined(separator: "\n")
        let scope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let stringToSign = ["AWS4-HMAC-SHA256", amzDate, scope, sha256Hex(canonicalRequest)]
            .joined(separator: "\n")

        let kDate = hmac(key: Data("AWS4\(secret)".utf8), data: dateStamp)
        let kRegion = hmac(key: kDate, data: region)
        let kService = hmac(key: kRegion, data: service)
        let kSigning = hmac(key: kService, data: "aws4_request")
        let signature = hmac(key: kSigning, data: stringToSign).map { String(format: "%02x", $0) }.joined()

        var request = URLRequest(url: URL(string: "http://\(host)\(path)")!)
        request.setValue(
            "AWS4-HMAC-SHA256 Credential=\(accessKey)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)",
            forHTTPHeaderField: "Authorization")
        request.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        request.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")

        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? -1, String(decoding: data, as: UTF8.self))
    }

    private func sha256Hex(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func hmac(key: Data, data: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(data.utf8), using: SymmetricKey(data: key)))
    }
}
