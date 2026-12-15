//
//  FileRequestServiceTests.swift
//  EnterSpaceTests
//
//  "Request Files" hands strangers a link that lets them upload into the
//  user's storage. What must hold:
//    - P2P room ids are unguessable and accepted by the signal relay's
//      /r/<id> route; the link payload rides the #fragment, sanitized,
//    - text shown to strangers can't carry markup/control characters,
//    - S3 presigned POST policies are scoped to the chosen bucket + prefix,
//      size-capped, expire within SigV4's 7-day limit, and are signed with a
//      correct SigV4 key derivation (recomputed here independently),
//    - presigned PUT URLs only target fresh batch objects under the prefix.
//  No network: verifyGrant/verifyPutGrant are not called.
//

import XCTest
import CryptoKit
@testable import EnterSpace

final class FileRequestServiceTests: XCTestCase {

    private let creds = ["access_key_id": "AKIDEXAMPLE", "secret_access_key": "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"]

    private func fragmentPayload(_ url: URL) throws -> [String: Any] {
        var b64 = try XCTUnwrap(url.fragment)
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        let data = try XCTUnwrap(Data(base64Encoded: b64))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func hmac(_ key: Data, _ msg: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: SymmetricKey(data: key)))
    }

    private func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    /// SigV4 per the AWS spec, written independently of the app's helper.
    private func sigV4(_ stringToSign: String, secret: String, date: String, region: String) -> String {
        let kDate = hmac(Data("AWS4\(secret)".utf8), date)
        let kRegion = hmac(kDate, region)
        let kService = hmac(kRegion, "s3")
        let kSigning = hmac(kService, "aws4_request")
        return hex(hmac(kSigning, stringToSign))
    }

    // MARK: - P2P

    func testP2PRoomIdsAreUnguessableAndMatchTheRelayRoute() throws {
        let relayRoute = try NSRegularExpression(pattern: "^/r/([A-Za-z0-9_-]{8,64})$")
        var seen = Set<String>()
        for _ in 0..<50 {
            let g = FileRequestService.makeP2PGrant(expiry: Date(), maxBytes: 1)
            XCTAssertTrue(seen.insert(g.roomID).inserted)
            XCTAssertNotNil(UUID(uuidString: g.roomID), "room id is a v4 UUID (122 random bits)")
            let path = try XCTUnwrap(URL(string: g.signalURL)).path
            XCTAssertEqual(relayRoute.numberOfMatches(in: path, range: NSRange(path.startIndex..., in: path)), 1,
                           "the worker must accept \(path)")
            XCTAssertTrue(g.signalURL.hasPrefix("wss://"))
        }
    }

    func testP2PLinkCarriesSanitizedPayloadInFragmentOnly() throws {
        let g = FileRequestService.makeP2PGrant(expiry: Date(timeIntervalSince1970: 2_000_000_000), maxBytes: 5_000_000)
        let url = try XCTUnwrap(FileRequestService.link(
            forP2P: g, uploaderPageURL: URL(string: "https://example.test/send/")!,
            from: "<b>Blaine</b>", message: "Please\u{0007}send <script>x</script>"))
        XCTAssertNil(url.query, "nothing in the query string — fragments never reach servers")
        let p = try fragmentPayload(url)
        XCTAssertEqual(p["mode"] as? String, "p2p")
        XCTAssertEqual(p["signal"] as? String, g.signalURL)
        XCTAssertEqual(p["expires"] as? Int, 2_000_000_000)
        XCTAssertEqual((p["maxBytes"] as? NSNumber)?.int64Value, 5_000_000)
        XCTAssertEqual(p["from"] as? String, "bBlaine/b")
        let message = try XCTUnwrap(p["message"] as? String)
        XCTAssertFalse(message.contains("<") || message.contains(">") || message.contains("\u{0007}"), message)
    }

    // MARK: - Sanitization

    func testSanitizeDisplayText() {
        XCTAssertEqual(FileRequestService.sanitizeDisplayText("  Hi <there>\n", maxLength: 50), "Hi there")
        XCTAssertEqual(FileRequestService.sanitizeDisplayText("a\u{0000}b\tc", maxLength: 50), "ab c")
        XCTAssertEqual(FileRequestService.sanitizeDisplayText(String(repeating: "x", count: 100), maxLength: 10).count, 10)
        XCTAssertEqual(FileRequestService.sanitizeDisplayText("what the sh1t", maxLength: 50), "what the ••••")
        XCTAssertEqual(FileRequestService.sanitizeDisplayText("Scunthorpe photos", maxLength: 50), "Scunthorpe photos",
                       "whole-word match only")
    }

    // MARK: - S3 POST

    func testS3GrantRejectsMissingCredentialsAndBucketRoot() {
        XCTAssertThrowsError(try FileRequestService.makeS3Grant(config: [:], folderPath: "b/x", expiry: Date(), maxBytes: 1))
        XCTAssertThrowsError(try FileRequestService.makeS3Grant(config: creds, folderPath: " / ", expiry: Date(), maxBytes: 1))
    }

    func testS3GrantPolicyIsScopedSizedBoundedAndCorrectlySigned() throws {
        let farFuture = Date().addingTimeInterval(30 * 86_400)
        let g = try FileRequestService.makeS3Grant(config: creds, folderPath: "/photos-bucket/Inbox/From Mom/",
                                                   expiry: farFuture, maxBytes: 2_000_000_000)
        XCTAssertEqual(g.postURL.absoluteString, "https://photos-bucket.s3.us-east-1.amazonaws.com/")
        XCTAssertEqual(g.keyPrefix, "Inbox/From Mom/")
        XCTAssertLessThanOrEqual(g.expiry.timeIntervalSinceNow, 7 * 86_400 + 1, "SigV4 caps validity at 7 days")

        let fields = Dictionary(uniqueKeysWithValues: g.fields.map { ($0.name, $0.value) })
        XCTAssertEqual(fields["key"], "Inbox/From Mom/${filename}")
        let policyB64 = try XCTUnwrap(fields["policy"])
        let policy = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(Data(base64Encoded: policyB64))) as? [String: Any])
        let conditions = try XCTUnwrap(policy["conditions"] as? [Any])
        let flat = conditions.map { "\($0)" }.joined(separator: "|")
        XCTAssertTrue(flat.contains("photos-bucket"))
        XCTAssertTrue(conditions.contains { ($0 as? [Any]).map { "\($0[0])" == "starts-with" && "\($0[2])" == "Inbox/From Mom/" } ?? false })
        XCTAssertTrue(conditions.contains { ($0 as? [Any]).map { "\($0[0])" == "content-length-range" && "\($0[2])" == "2000000000" } ?? false })

        // Independent SigV4 check of the policy signature.
        let credential = try XCTUnwrap(fields["x-amz-credential"])
        let parts = credential.split(separator: "/").map(String.init)
        XCTAssertEqual(parts.count, 5)
        XCTAssertEqual(parts[0], "AKIDEXAMPLE")
        XCTAssertEqual(parts[2], "us-east-1")
        XCTAssertEqual(fields["x-amz-signature"],
                       sigV4(policyB64, secret: creds["secret_access_key"]!, date: parts[1], region: parts[2]))
    }

    func testS3GrantAddressingForCompatibleEndpoints() throws {
        var cfg = creds
        cfg["endpoint"] = "https://s3.us-west-2.idrivee2.com/"
        let vhost = try FileRequestService.makeS3Grant(config: cfg, folderPath: "b1", expiry: Date(), maxBytes: 1)
        XCTAssertEqual(vhost.postURL.absoluteString, "https://b1.s3.us-west-2.idrivee2.com/")
        XCTAssertEqual(vhost.keyPrefix, "")
        XCTAssertTrue(vhost.fields.contains { $0.name == "x-amz-credential" && $0.value.contains("/us-west-2/s3/") },
                      "region derived from the endpoint host when the config omits it")

        cfg["force_path_style"] = "true"
        cfg["region"] = "auto"
        let path = try FileRequestService.makeS3Grant(config: cfg, folderPath: "b1/sub", expiry: Date(), maxBytes: 1)
        XCTAssertEqual(path.postURL.absoluteString, "https://s3.us-west-2.idrivee2.com/b1")
        XCTAssertTrue(path.fields.contains { $0.name == "x-amz-credential" && $0.value.contains("/auto/s3/") },
                      "an explicit region wins")
    }

    // MARK: - S3 PUT (zip batches)

    func testPutGrantPresignsFreshBatchObjectsUnderThePrefix() throws {
        let g = try FileRequestService.makeS3PutGrant(config: creds, folderPath: "bkt/Drop Box", expiry: Date().addingTimeInterval(3600),
                                                      maxBytes: 10, batchCount: 5)
        XCTAssertEqual(g.uploadURLs.count, 5)
        XCTAssertEqual(Set(g.uploadURLs).count, 5)
        XCTAssertEqual(g.keyPrefix, "Drop Box/")
        XCTAssertTrue(g.probeObjectPath.hasPrefix("bkt/Drop Box/enterspace-verify-"))
        for s in g.uploadURLs + [g.probeURL] {
            let comps = try XCTUnwrap(URLComponents(string: s))
            XCTAssertEqual(comps.host, "bkt.s3.us-east-1.amazonaws.com")
            XCTAssertTrue(comps.percentEncodedPath.hasPrefix("/Drop%20Box/"), comps.percentEncodedPath)
            XCTAssertTrue(comps.path.hasSuffix(".zip"))
            let q = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(q["X-Amz-Algorithm"], "AWS4-HMAC-SHA256")
            XCTAssertEqual(q["X-Amz-SignedHeaders"], "host")
            let expires = try XCTUnwrap(Int(q["X-Amz-Expires"] ?? ""))
            XCTAssertTrue((60...604_800).contains(expires))
            XCTAssertEqual(q["X-Amz-Signature"]?.count, 64)
        }
        XCTAssertTrue(g.uploadURLs.allSatisfy { $0.contains("/Drop%20Box/enterspace-batch-") })

        // Independent canonical-request recomputation for one URL.
        let comps = try XCTUnwrap(URLComponents(string: g.uploadURLs[0]))
        let items = (comps.percentEncodedQueryItems ?? []).filter { $0.name != "X-Amz-Signature" }
        let canonicalQuery = items.sorted { $0.name < $1.name }.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        let canonicalRequest = ["PUT", comps.percentEncodedPath, canonicalQuery, "host:\(comps.host!)\n", "host", "UNSIGNED-PAYLOAD"].joined(separator: "\n")
        let amzDate = items.first { $0.name == "X-Amz-Date" }!.value!
        let scope = "\(amzDate.prefix(8))/us-east-1/s3/aws4_request"
        let sts = ["AWS4-HMAC-SHA256", amzDate, scope, hex(Data(SHA256.hash(data: Data(canonicalRequest.utf8))))].joined(separator: "\n")
        let expected = sigV4(sts, secret: creds["secret_access_key"]!, date: String(amzDate.prefix(8)), region: "us-east-1")
        XCTAssertEqual(comps.queryItems?.first { $0.name == "X-Amz-Signature" }?.value, expected)
    }

    func testPutLinkPayload() throws {
        let g = try FileRequestService.makeS3PutGrant(config: creds, folderPath: "bkt", expiry: Date().addingTimeInterval(60),
                                                      maxBytes: 7, batchCount: 2)
        let url = try XCTUnwrap(FileRequestService.link(forPut: g, uploaderPageURL: URL(string: "https://e.test/send/")!,
                                                         from: "Me", message: "hi"))
        let p = try fragmentPayload(url)
        XCTAssertEqual(p["mode"] as? String, "put-zip")
        XCTAssertEqual(p["uploadURLs"] as? [String], g.uploadURLs)
    }

    func testProviderSupportMatrix() {
        XCTAssertTrue(FileRequestService.hasNativeFileRequests(remoteType: "S3"))
        XCTAssertTrue(FileRequestService.hasNativeFileRequests(remoteType: "dropbox"))
        XCTAssertFalse(FileRequestService.hasNativeFileRequests(remoteType: "drive"))
    }
}
