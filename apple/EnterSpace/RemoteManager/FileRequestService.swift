//
//  FileRequestService.swift
//  Enter Space
//
//  "Request Files" — generate links strangers can use to UPLOAD into a
//  folder the user chooses, with zero server infrastructure:
//
//  • S3-compatible remotes (AWS, R2, B2-S3, iDrive E2, Wasabi, Minio, …):
//    a SigV4 presigned POST policy computed entirely on-device from the
//    remote's existing credentials. Upload-only (no list/read/delete),
//    key locked to the chosen folder prefix, size-capped, expiring
//    (7-day SigV4 maximum). The policy is packed into a link fragment for
//    a static uploader page, or baked into a self-contained HTML file the
//    user can AirDrop/send directly.
//
//  • Dropbox: the platform's NATIVE File Requests API — Dropbox hosts the
//    upload UI, no account needed by the sender.
//
//  Credentials come from rclone via config/get (the on-disk rclone.conf
//  may be encrypted, so it is never parsed directly).
//

import Foundation
import CryptoKit

enum FileRequestError: LocalizedError {
    case unsupportedRemote(String)
    case missingCredentials(String)
    case invalidFolder(String)
    case providerAPI(String)
    case tokenRefreshFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedRemote(let type):
            return "File requests aren't supported for \(type) remotes. Supported: S3-compatible storage and Dropbox."
        case .missingCredentials(let what):
            return "The remote's configuration is missing \(what)."
        case .invalidFolder(let why):
            return why
        case .providerAPI(let message):
            return "Provider error: \(message)"
        case .tokenRefreshFailed(let message):
            return "Could not refresh Dropbox access: \(message)"
        }
    }
}

/// A provider-hosted request link plus the provider's handle for it, so the
/// app can later revoke/close it (Dropbox request id, pCloud uploadlinkid).
struct HostedUploadRequest {
    let url: URL
    let providerId: String?
}

/// Everything a browser needs to perform the upload POST.
struct S3FileRequestGrant {
    let postURL: URL
    /// Form fields in submission order; the file field must come last.
    let fields: [(name: String, value: String)]
    let keyPrefix: String
    let expiry: Date
    let maxBytes: Int64
}

/// Presigned PUT grant: a set of one-shot PUT URLs the uploader page uses to
/// upload each batch as a single store-method zip. This works on EVERY
/// S3-compatible backend (they all implement PUT Object), unlike POST Object
/// which many providers (Backblaze B2, iDrive E2) don't. The app unzips each
/// batch into the target folder on receipt. Keys/objects end in .zip and
/// start with `zipObjectPrefix` so the receiver can recognize them.
struct S3PutGrant {
    let uploadURLs: [String]  // presigned PUT URLs, one per allowed batch
    let probeURL: String      // separate presigned PUT for pre-share validation
    let probeObjectPath: String // bucket-relative "bucket/key" for probe cleanup
    let keyPrefix: String     // remote-relative-to-bucket folder prefix
    let expiry: Date
    let maxBytes: Int64
}

struct FileRequestService {

    /// Remote types eligible for "Request Files…". With the P2P relay every
    /// backend qualifies (files stream to the app, rclone writes them
    /// anywhere). Not offered on tvOS — the Apple TV app is a read-only
    /// consumption device; requesting uploads there makes no sense.
    static func supportsFileRequests(remoteType: String) -> Bool {
        #if os(tvOS)
        return false
        #else
        return P2PFileRequestHost.isSupported || hasNativeFileRequests(remoteType: remoteType)
        #endif
    }

    /// Backends with a provider-side upload path (no need for the app to be
    /// open): S3 presigned PUT, Dropbox File Requests, pCloud upload links.
    static func hasNativeFileRequests(remoteType: String) -> Bool {
        ["s3", "dropbox", "pcloud"].contains(remoteType.lowercased())
    }

    // MARK: - P2P (WebRTC direct-to-app) requests

    /// Signaling relay (Cloudflare Worker `workers/filereq-signal`). Rooms
    /// are keyed by unguessable ids; it sees SDP blobs, never file bytes.
    static let signalRelayBase = "wss://es-filereq-signal.wemiller.workers.dev"

    struct P2PGrant {
        let roomID: String
        let signalURL: String
        let expiry: Date
        let maxBytes: Int64
    }

    static func makeP2PGrant(expiry: Date, maxBytes: Int64) -> P2PGrant {
        let roomID = UUID().uuidString.lowercased()
        return P2PGrant(roomID: roomID,
                        signalURL: "\(signalRelayBase)/r/\(roomID)",
                        expiry: expiry, maxBytes: maxBytes)
    }

    /// Uploader-page link for a P2P grant — payload rides the #fragment.
    static func link(forP2P grant: P2PGrant, uploaderPageURL: URL,
                     from requester: String, message: String) -> URL? {
        let payload: [String: Any] = [
            "v": 1,
            "mode": "p2p",
            "from": sanitizeDisplayText(requester, maxLength: 60),
            "message": sanitizeDisplayText(message, maxLength: 500),
            "expires": Int(grant.expiry.timeIntervalSince1970),
            "maxBytes": grant.maxBytes,
            "signal": grant.signalURL,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        let fragment = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        return URL(string: uploaderPageURL.absoluteString + "#" + fragment)
    }

    /// Default hosted uploader page (the portfolio site). Users can override
    /// in the Request Files sheet.
    static let defaultUploaderPageURL = "https://wemiller.com/apps/enter-space/send/"

    /// Name of the batch-completion marker the uploader page writes after
    /// every file has landed (S3 grants only — it's just one more upload
    /// under the same prefix). The app's FileRequestMonitor watches for it.
    static let completionMarkerPrefix = "_enterspace-received-"

    // MARK: - Sanitization

    /// Requester-provided text is shown to STRANGERS on a public page:
    /// 1. Injection is prevented structurally — the page renders these via
    ///    textContent and the self-contained HTML escapes entities — but we
    ///    still strip angle brackets and control characters at the source.
    /// 2. A compact profanity mask keeps the page presentable; it is a
    ///    courtesy filter, not a guarantee.
    static func sanitizeDisplayText(_ text: String, maxLength: Int) -> String {
        var cleaned = text
            .replacingOccurrences(of: "<", with: "")
            .replacingOccurrences(of: ">", with: "")
            .replacingOccurrences(of: "\u{0000}", with: "")
            .components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count > maxLength {
            cleaned = String(cleaned.prefix(maxLength))
        }
        // Profanity mask: normalize common substitutions, compare word-wise.
        let vulgar: Set<String> = [
            "fuck", "shit", "bitch", "cunt", "asshole", "dick", "pussy",
            "bastard", "slut", "whore", "fag", "faggot", "nigger", "nigga",
            "cock", "twat", "wanker", "prick"
        ]
        let words = cleaned.split(separator: " ", omittingEmptySubsequences: false)
        let masked = words.map { word -> String in
            let normalized = word.lowercased()
                .replacingOccurrences(of: "0", with: "o")
                .replacingOccurrences(of: "1", with: "i")
                .replacingOccurrences(of: "3", with: "e")
                .replacingOccurrences(of: "4", with: "a")
                .replacingOccurrences(of: "5", with: "s")
                .replacingOccurrences(of: "$", with: "s")
                .replacingOccurrences(of: "@", with: "a")
                .filter { $0.isLetter }
            if vulgar.contains(normalized) {
                return String(repeating: "•", count: max(3, word.count))
            }
            return String(word)
        }
        return masked.joined(separator: " ")
    }

    // MARK: - S3 presigned POST

    /// Build a presigned POST grant allowing uploads into `folderPath`
    /// ("bucket/optional/sub/folder", remote-relative) until `expiry`.
    static func makeS3Grant(
        config: [String: String],
        folderPath: String,
        expiry: Date,
        maxBytes: Int64
    ) throws -> S3FileRequestGrant {
        let accessKey = (config["access_key_id"] ?? "").trimmingCharacters(in: .whitespaces)
        let secretKey = (config["secret_access_key"] ?? "").trimmingCharacters(in: .whitespaces)
        guard !accessKey.isEmpty, !secretKey.isEmpty else {
            throw FileRequestError.missingCredentials("an access key — env/anonymous S3 remotes can't presign uploads")
        }

        let cleaned = folderPath.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        guard !cleaned.isEmpty else {
            throw FileRequestError.invalidFolder("Pick a folder inside a bucket — uploads can't target the remote root.")
        }
        var components = cleaned.split(separator: "/").map(String.init)
        let bucket = components.removeFirst()
        let keyPrefix = components.isEmpty ? "" : components.joined(separator: "/") + "/"

        let endpoint = config["endpoint"]?.trimmingCharacters(in: .whitespaces).nilIfEmpty
        let endpointHost = endpoint.map { host(from: $0) }

        // SigV4 credential scope region MUST match what the endpoint expects.
        // Strict gateways (iDrive E2 etc.) reject a mismatched region — and E2
        // returns a 302 to its marketing site rather than a clean 403, which
        // the browser then blocks as a disallowed cross-origin redirect. When
        // the remote's config omits the region, derive it from the endpoint
        // host (e.g. s3.us-west-2.idrivee2.com → us-west-2).
        let region = config["region"]?.trimmingCharacters(in: .whitespaces).nilIfEmpty
            ?? endpointHost.flatMap(regionFromHost)
            ?? "us-east-1"

        // Addressing: virtual-hosted (bucket.host) is the S3 default and what
        // most providers expect for browser uploads; honor rclone's
        // force_path_style for the backends that need it (MinIO, some Ceph).
        let forcePathStyle = ["true", "1", "yes"].contains(
            (config["force_path_style"] ?? "").trimmingCharacters(in: .whitespaces).lowercased())

        let postURL: URL
        if let endpointHost {
            let target = forcePathStyle
                ? "https://\(endpointHost)/\(bucket)"
                : "https://\(bucket).\(endpointHost)/"
            guard let url = URL(string: target) else {
                throw FileRequestError.invalidFolder("The remote's endpoint isn't a valid URL.")
            }
            postURL = url
        } else {
            guard let url = URL(string: "https://\(bucket).s3.\(region).amazonaws.com/") else {
                throw FileRequestError.invalidFolder("Couldn't build the bucket URL.")
            }
            postURL = url
        }

        // SigV4 presigned POST policy
        let now = Date()
        let amzDateFormatter = DateFormatter()
        amzDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        amzDateFormatter.timeZone = TimeZone(identifier: "UTC")
        amzDateFormatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = amzDateFormatter.string(from: now)
        let shortDate = String(amzDate.prefix(8))

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        // SigV4 caps presigned validity at 7 days.
        let boundedExpiry = min(expiry, now.addingTimeInterval(7 * 24 * 3600))
        let credential = "\(accessKey)/\(shortDate)/\(region)/s3/aws4_request"

        let conditions: [Any] = [
            ["bucket": bucket],
            ["starts-with", "$key", keyPrefix],
            ["x-amz-algorithm": "AWS4-HMAC-SHA256"],
            ["x-amz-credential": credential],
            ["x-amz-date": amzDate],
            ["success_action_status": "201"],
            ["content-length-range", 1, maxBytes]
        ]
        let policyDocument: [String: Any] = [
            "expiration": isoFormatter.string(from: boundedExpiry),
            "conditions": conditions
        ]
        let policyData = try JSONSerialization.data(withJSONObject: policyDocument)
        let policyBase64 = policyData.base64EncodedString()

        let signature = sigV4Signature(
            stringToSign: policyBase64,
            secretKey: secretKey,
            shortDate: shortDate,
            region: region,
            service: "s3"
        )

        return S3FileRequestGrant(
            postURL: postURL,
            fields: [
                ("key", keyPrefix + "${filename}"),
                ("x-amz-algorithm", "AWS4-HMAC-SHA256"),
                ("x-amz-credential", credential),
                ("x-amz-date", amzDate),
                ("success_action_status", "201"),
                ("policy", policyBase64),
                ("x-amz-signature", signature)
            ],
            keyPrefix: keyPrefix,
            expiry: boundedExpiry,
            maxBytes: maxBytes
        )
    }

    /// Pack a grant into the URL fragment for a hosted uploader page.
    /// Fragments never leave the browser, so the policy touches no logs.
    static func link(
        for grant: S3FileRequestGrant,
        uploaderPageURL: URL,
        title: String,
        from requester: String = "",
        message: String = ""
    ) -> URL? {
        var payload: [String: Any] = [
            "v": 1,
            "title": sanitizeDisplayText(title, maxLength: 80),
            "from": sanitizeDisplayText(requester, maxLength: 60),
            "message": sanitizeDisplayText(message, maxLength: 500),
            "url": grant.postURL.absoluteString,
            "expires": Int(grant.expiry.timeIntervalSince1970),
            "maxBytes": grant.maxBytes,
            "marker": completionMarkerPrefix,
            "fields": grant.fields.map { ["n": $0.name, "v": $0.value] }
        ]
        payload["prefix"] = grant.keyPrefix
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        let fragment = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        var comps = URLComponents(url: uploaderPageURL, resolvingAgainstBaseURL: false)
        comps?.fragment = fragment
        return comps?.url
    }

    /// A fully self-contained uploader page — no hosting needed at all; the
    /// user can AirDrop/mail this file and the recipient opens it locally.
    /// Implemented as the hosted page with the fragment payload INLINED, so
    /// the two variants can never drift apart.
    static func selfContainedUploaderHTML(
        for grant: S3FileRequestGrant,
        title: String,
        from requester: String = "",
        message: String = ""
    ) -> String {
        var payload: [String: Any] = [
            "v": 1,
            "title": sanitizeDisplayText(title, maxLength: 80),
            "from": sanitizeDisplayText(requester, maxLength: 60),
            "message": sanitizeDisplayText(message, maxLength: 500),
            "url": grant.postURL.absoluteString,
            "expires": Int(grant.expiry.timeIntervalSince1970),
            "maxBytes": grant.maxBytes,
            "marker": completionMarkerPrefix,
            "fields": grant.fields.map { ["n": $0.name, "v": $0.value] }
        ]
        payload["prefix"] = grant.keyPrefix
        let inline = (try? JSONSerialization.data(withJSONObject: payload))
            .map { String(data: $0, encoding: .utf8) ?? "null" } ?? "null"
        return FileRequestUploaderPage.html(inlinePayloadJSON: inline)
    }

    /// Best-effort: install a permissive CORS rule on the bucket so browser
    /// uploads work. Failure is surfaced but non-fatal — some providers need
    /// this configured in their console instead.
    static func ensureBucketCORS(config: [String: String], folderPath: String) async -> String? {
        let accessKey = (config["access_key_id"] ?? "").trimmingCharacters(in: .whitespaces)
        let secretKey = (config["secret_access_key"] ?? "").trimmingCharacters(in: .whitespaces)
        guard !accessKey.isEmpty, !secretKey.isEmpty else { return "missing credentials" }
        let cleaned = folderPath.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        guard let bucket = cleaned.split(separator: "/").first.map(String.init) else { return "no bucket" }
        let region = config["region"]?.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? "us-east-1"
        let endpoint = config["endpoint"]?.trimmingCharacters(in: .whitespaces).nilIfEmpty

        let host: String
        let path: String
        if let endpoint {
            let bare = endpoint.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
            host = bare.hasSuffix("/") ? String(bare.dropLast()) : bare
            path = "/\(bucket)/"
        } else {
            host = "\(bucket).s3.\(region).amazonaws.com"
            path = "/"
        }

        let corsXML = """
        <CORSConfiguration><CORSRule>\
        <AllowedOrigin>*</AllowedOrigin>\
        <AllowedMethod>POST</AllowedMethod><AllowedMethod>PUT</AllowedMethod>\
        <AllowedHeader>*</AllowedHeader><MaxAgeSeconds>3600</MaxAgeSeconds>\
        </CORSRule></CORSConfiguration>
        """
        let body = Data(corsXML.utf8)

        guard var comps = URLComponents(string: "https://\(host)\(path)") else { return "bad endpoint" }
        comps.query = "cors"
        guard let url = comps.url else { return "bad endpoint" }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.httpBody = body

        signSigV4Request(&request, host: host, path: path, query: "cors=",
                         payload: body, accessKey: accessKey, secretKey: secretKey,
                         region: region, service: "s3")

        // Content-MD5 is required by AWS for PutBucketCors.
        let md5 = Data(Insecure.MD5.hash(data: body)).base64EncodedString()
        request.setValue(md5, forHTTPHeaderField: "Content-MD5")
        // Re-sign including Content-MD5? AWS requires Content-MD5 present but
        // it doesn't have to be a signed header — the signature above covers
        // host + x-amz-* headers only.

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                return nil
            }
            let bodyText = String(data: data, encoding: .utf8) ?? ""
            return "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0): \(bodyText.prefix(200))"
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: - pCloud native upload links
    // https://docs.pcloud.com/methods/upload_links/createuploadlink.html

    /// Create a pCloud upload link; pCloud hosts the upload page. The folder
    /// is created if missing. Region-aware: EU accounts use eapi.pcloud.com
    /// (rclone stores it in the remote's "hostname").
    static func createPCloudUploadLink(
        config: [String: String],
        folderPath: String,
        title: String,
        from requester: String,
        message: String,
        expiry: Date?
    ) async throws -> HostedUploadRequest {
        guard let tokenJSON = config["token"]?.data(using: .utf8),
              let token = try? JSONDecoder().decode(PCloudToken.self, from: tokenJSON) else {
            throw FileRequestError.missingCredentials("a pCloud OAuth token — re-authenticate the remote first")
        }
        let host = config["hostname"]?.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? "api.pcloud.com"

        let path = "/" + folderPath.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        guard path != "/" else {
            throw FileRequestError.invalidFolder("Pick a folder — uploads can't target the pCloud root.")
        }

        // Ensure the folder exists and get its id.
        let created = try await pcloudCall(host: host, token: token.access_token,
                                           method: "createfolderifnotexists",
                                           query: [("path", path)])
        guard let metadata = created["metadata"] as? [String: Any],
              let folderid = (metadata["folderid"] as? NSNumber)?.int64Value else {
            throw FileRequestError.providerAPI("pCloud: couldn't resolve folder id for \(path)")
        }

        var query: [(String, String)] = [
            ("folderid", String(folderid)),
            ("comment", buildRequestComment(title: title, from: requester, message: message))
        ]
        if let expiry {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            query.append(("expire", iso.string(from: expiry)))
        }
        let result = try await pcloudCall(host: host, token: token.access_token,
                                          method: "createuploadlink", query: query)
        guard let link = result["link"] as? String, let url = URL(string: link) else {
            throw FileRequestError.providerAPI("pCloud: response missing upload link")
        }
        let linkId = (result["uploadlinkid"] as? NSNumber)?.stringValue
        return HostedUploadRequest(url: url, providerId: linkId)
    }

    /// Delete a pCloud upload link (revokes it immediately).
    static func deletePCloudUploadLink(config: [String: String], uploadLinkId: String) async throws {
        guard let tokenJSON = config["token"]?.data(using: .utf8),
              let token = try? JSONDecoder().decode(PCloudToken.self, from: tokenJSON) else {
            throw FileRequestError.missingCredentials("a pCloud OAuth token")
        }
        let host = config["hostname"]?.trimmingCharacters(in: .whitespaces).nilIfEmpty ?? "api.pcloud.com"
        _ = try await pcloudCall(host: host, token: token.access_token,
                                 method: "deleteuploadlink", query: [("uploadlinkid", uploadLinkId)])
    }

    /// pCloud upload-link comments render on their hosted page — combine the
    /// requester identity + instructions there (sanitized like everything
    /// else strangers see).
    static func buildRequestComment(title: String, from requester: String, message: String) -> String {
        var parts: [String] = []
        let t = sanitizeDisplayText(title, maxLength: 80)
        let f = sanitizeDisplayText(requester, maxLength: 60)
        let m = sanitizeDisplayText(message, maxLength: 500)
        if !t.isEmpty { parts.append(t) }
        if !f.isEmpty { parts.append("Requested by \(f)") }
        if !m.isEmpty { parts.append(m) }
        return parts.joined(separator: " — ")
    }

    private struct PCloudToken: Codable {
        let access_token: String
    }

    private static func pcloudCall(
        host: String,
        token: String,
        method: String,
        query: [(String, String)]
    ) async throws -> [String: Any] {
        var comps = URLComponents(string: "https://\(host)/\(method)")!
        // pCloud OAuth: the access token is passed as the `access_token`
        // PARAMETER. Several pCloud methods ignore the Authorization: Bearer
        // header and return result 1000 ("Log in required") — which is what
        // happens even with a token that rclone browses with fine. Send it as
        // a query item (belt-and-suspenders: keep the Bearer header too).
        var items = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        items.append(URLQueryItem(name: "access_token", value: token))
        comps.queryItems = items
        var request = URLRequest(url: comps.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, _) = try await URLSession.shared.data(for: request)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FileRequestError.providerAPI("pCloud: unreadable response")
        }
        let resultCode = (json["result"] as? Int) ?? -1
        guard resultCode == 0 else {
            let errText = (json["error"] as? String) ?? "result \(resultCode)"
            // 1000 = "Log in required": nearly always a wrong API region
            // (an EU account's token only works against eapi.pcloud.com).
            let hint = resultCode == 1000
                ? " (if your pCloud account is in the EU, the remote's config may need hostname = eapi.pcloud.com)"
                : ""
            throw FileRequestError.providerAPI("pCloud: \(errText)\(hint)")
        }
        return json
    }

    // MARK: - Dropbox native file requests

    /// Create a Dropbox File Request; Dropbox hosts the upload page.
    /// - Parameters:
    ///   - folderPath: path within the Dropbox remote ("Requests/Tax docs").
    ///   - description: sender-facing instructions (Dropbox renders these on
    ///     its hosted page). NOTE: the API exposes no password/passphrase
    ///     parameter — revisit if Dropbox adds one.
    static func createDropboxFileRequest(
        config: [String: String],
        folderPath: String,
        title: String,
        description: String = "",
        deadline: Date?
    ) async throws -> HostedUploadRequest {
        guard let tokenJSON = config["token"]?.data(using: .utf8),
              var token = try? JSONDecoder().decode(DropboxToken.self, from: tokenJSON) else {
            throw FileRequestError.missingCredentials("a Dropbox OAuth token — re-authenticate the remote first")
        }

        // Refresh when expired (rclone stores a refresh token; its Dropbox
        // app key is public in the rclone source).
        if let expiry = token.expiryDate, expiry < Date().addingTimeInterval(60),
           let refresh = token.refresh_token {
            token = try await refreshDropboxToken(refreshToken: refresh)
        }

        let destination = "/" + folderPath.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        var payload: [String: Any] = [
            "title": title.isEmpty ? "File request" : sanitizeDisplayText(title, maxLength: 80),
            "destination": destination,
            "open": true
        ]
        let cleanDescription = sanitizeDisplayText(description, maxLength: 500)
        if !cleanDescription.isEmpty {
            payload["description"] = cleanDescription
        }
        if let deadline {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            payload["deadline"] = ["deadline": iso.string(from: deadline)]
        }

        var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/file_requests/create")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token.access_token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw FileRequestError.providerAPI("no response")
        }
        guard (200...299).contains(http.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            // Tokens minted before the fork started requesting
            // file_requests.write lack the scope permanently (scopes are
            // baked in at grant time — refresh doesn't add them).
            if message.contains("missing_scope") {
                throw FileRequestError.providerAPI("Your Dropbox connection predates the file-requests permission. Edit the Dropbox remote and re-authenticate once, then try again.")
            }
            throw FileRequestError.providerAPI(String(message.prefix(300)))
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let urlString = json["url"] as? String,
              let url = URL(string: urlString) else {
            throw FileRequestError.providerAPI("response missing request URL")
        }
        return HostedUploadRequest(url: url, providerId: json["id"] as? String)
    }

    /// Close a Dropbox file request (stops accepting uploads — effectively
    /// expires it immediately). Dropbox keeps closed requests until deleted.
    static func closeDropboxFileRequest(config: [String: String], requestId: String) async throws {
        guard let tokenJSON = config["token"]?.data(using: .utf8),
              var token = try? JSONDecoder().decode(DropboxToken.self, from: tokenJSON) else {
            throw FileRequestError.missingCredentials("a Dropbox OAuth token")
        }
        if let expiry = token.expiryDate, expiry < Date().addingTimeInterval(60),
           let refresh = token.refresh_token {
            token = try await refreshDropboxToken(refreshToken: refresh)
        }
        var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/2/file_requests/update")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token.access_token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["id": requestId, "open": false])
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw FileRequestError.providerAPI(String((String(data: data, encoding: .utf8) ?? "").prefix(200)))
        }
    }

    private struct DropboxToken: Codable {
        let access_token: String
        let refresh_token: String?
        let expiry: String?

        var expiryDate: Date? {
            guard let expiry else { return nil }
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = iso.date(from: expiry) { return d }
            iso.formatOptions = [.withInternetDateTime]
            return iso.date(from: expiry)
        }
    }

    /// rclone's public Dropbox app key (backend/dropbox/dropbox.go).
    private static let rcloneDropboxClientID = "5jcck7diasz0rqy"

    private static func refreshDropboxToken(refreshToken: String) async throws -> DropboxToken {
        var request = URLRequest(url: URL(string: "https://api.dropbox.com/oauth2/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let form = "grant_type=refresh_token&refresh_token=\(refreshToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? refreshToken)&client_id=\(rcloneDropboxClientID)"
        request.httpBody = Data(form.utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String else {
            let message = String(data: data, encoding: .utf8) ?? "unknown"
            throw FileRequestError.tokenRefreshFailed(String(message.prefix(200)))
        }
        return DropboxToken(access_token: accessToken, refresh_token: refreshToken, expiry: nil)
    }

    // MARK: - S3 addressing

    struct S3Addressing {
        let bucket: String
        let keyPrefix: String   // relative to the bucket, "" or "sub/dir/"
        let host: String        // request host (virtual-hosted or path-style)
        let region: String
        let pathStyle: Bool
        let accessKey: String
        let secretKey: String
    }

    static func s3Addressing(config: [String: String], folderPath: String) throws -> S3Addressing {
        let accessKey = (config["access_key_id"] ?? "").trimmingCharacters(in: .whitespaces)
        let secretKey = (config["secret_access_key"] ?? "").trimmingCharacters(in: .whitespaces)
        guard !accessKey.isEmpty, !secretKey.isEmpty else {
            throw FileRequestError.missingCredentials("an access key — env/anonymous S3 remotes can't presign uploads")
        }
        let cleaned = folderPath.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        guard !cleaned.isEmpty else {
            throw FileRequestError.invalidFolder("Pick a folder inside a bucket — uploads can't target the remote root.")
        }
        var comps = cleaned.split(separator: "/").map(String.init)
        let bucket = comps.removeFirst()
        let keyPrefix = comps.isEmpty ? "" : comps.joined(separator: "/") + "/"

        let endpointHost = config["endpoint"]?.trimmingCharacters(in: .whitespaces).nilIfEmpty.map { Self.host(from: $0) }
        let region = config["region"]?.trimmingCharacters(in: .whitespaces).nilIfEmpty
            ?? endpointHost.flatMap(regionFromHost) ?? "us-east-1"
        let pathStyle = ["true", "1", "yes"].contains(
            (config["force_path_style"] ?? "").trimmingCharacters(in: .whitespaces).lowercased())

        let requestHost: String
        if let endpointHost {
            requestHost = pathStyle ? endpointHost : "\(bucket).\(endpointHost)"
        } else {
            requestHost = "\(bucket).s3.\(region).amazonaws.com"
        }
        return S3Addressing(bucket: bucket, keyPrefix: keyPrefix, host: requestHost,
                            region: region, pathStyle: pathStyle,
                            accessKey: accessKey, secretKey: secretKey)
    }

    /// Object-name prefix marking a request batch zip the receiver should
    /// unpack (kept distinct from the completion marker).
    static let zipObjectPrefix = "enterspace-batch-"

    // MARK: - S3 presigned PUT (zip batches)

    /// Presign `batchCount` one-shot PUT URLs, each targeting a distinct
    /// `<prefix>enterspace-batch-<uuid>.zip` object. The uploader page PUTs
    /// one store-zip per drop; the app unzips each on receipt. Works on all
    /// S3 backends (PUT Object is universal), unlike POST Object.
    static func makeS3PutGrant(
        config: [String: String],
        folderPath: String,
        expiry: Date,
        maxBytes: Int64,
        batchCount: Int = 24
    ) throws -> S3PutGrant {
        let a = try s3Addressing(config: config, folderPath: folderPath)
        let now = Date()
        let boundedExpiry = min(expiry, now.addingTimeInterval(7 * 24 * 3600))
        let expiresSeconds = max(60, Int(boundedExpiry.timeIntervalSince(now)))

        var urls: [String] = []
        urls.reserveCapacity(batchCount)
        for _ in 0..<batchCount {
            let key = a.keyPrefix + zipObjectPrefix + UUID().uuidString + ".zip"
            urls.append(presignPutURL(addressing: a, key: key, now: now, expiresSeconds: expiresSeconds))
        }
        let probeKey = a.keyPrefix + "enterspace-verify-" + UUID().uuidString + ".zip"
        let probeURL = presignPutURL(addressing: a, key: probeKey, now: now, expiresSeconds: expiresSeconds)
        return S3PutGrant(uploadURLs: urls, probeURL: probeURL,
                          probeObjectPath: "\(a.bucket)/\(probeKey)",
                          keyPrefix: a.keyPrefix, expiry: boundedExpiry, maxBytes: maxBytes)
    }

    /// Validate a PUT grant with a real tiny PUT from the app (URLSession
    /// sees the true HTTP result, unaffected by CORS). Returns nil on success.
    static func verifyPutGrant(_ grant: S3PutGrant) async -> String? {
        guard let url = URL(string: grant.probeURL) else { return "invalid probe URL" }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.httpBody = Data("enter-space verify".utf8)
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return "no HTTP response" }
            if (200...299).contains(http.statusCode) { return nil }
            let xml = String(data: data, encoding: .utf8) ?? ""
            if xml.contains("SignatureDoesNotMatch") { return "the upload signature was rejected — the remote's region may be misconfigured." }
            if xml.contains("AccessDenied") { return "access denied — check the remote's credentials and bucket permissions." }
            if http.statusCode == 301 || http.statusCode == 302 { return "the storage endpoint redirected the upload — the remote's region or endpoint may be wrong." }
            return "the upload check failed (HTTP \(http.statusCode)). \(String(xml.prefix(160)))"
        } catch {
            return error.localizedDescription
        }
    }

    /// Pack a PUT-zip grant into a hosted-uploader link fragment.
    static func link(forPut grant: S3PutGrant, uploaderPageURL: URL, from requester: String, message: String) -> URL? {
        let payload: [String: Any] = [
            "v": 1,
            "mode": "put-zip",
            "from": sanitizeDisplayText(requester, maxLength: 60),
            "message": sanitizeDisplayText(message, maxLength: 500),
            "expires": Int(grant.expiry.timeIntervalSince1970),
            "maxBytes": grant.maxBytes,
            "uploadURLs": grant.uploadURLs
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        let fragment = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        var comps = URLComponents(url: uploaderPageURL, resolvingAgainstBaseURL: false)
        comps?.fragment = fragment
        return comps?.url
    }

    /// Build a SigV4 query-string presigned PUT URL for one object key.
    private static func presignPutURL(addressing a: S3Addressing, key: String, now: Date, expiresSeconds: Int) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "UTC")
        fmt.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = fmt.string(from: now)
        let shortDate = String(amzDate.prefix(8))
        let scope = "\(shortDate)/\(a.region)/s3/aws4_request"

        // Canonical URI: path-style includes the bucket, virtual-hosted doesn't.
        // Each path segment is RFC3986-encoded but "/" is preserved.
        let objectPath = key.split(separator: "/", omittingEmptySubsequences: false).map { awsURIEncode(String($0), encodeSlash: true) }.joined(separator: "/")
        let canonicalURI = a.pathStyle ? "/\(a.bucket)/\(objectPath)" : "/\(objectPath)"

        // Canonical query (sorted by key, values encoded).
        let credential = "\(a.accessKey)/\(scope)"
        let queryPairs: [(String, String)] = [
            ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
            ("X-Amz-Credential", credential),
            ("X-Amz-Date", amzDate),
            ("X-Amz-Expires", String(expiresSeconds)),
            ("X-Amz-SignedHeaders", "host")
        ]
        let canonicalQuery = queryPairs
            .map { (awsURIEncode($0.0, encodeSlash: true), awsURIEncode($0.1, encodeSlash: true)) }
            .sorted { $0.0 < $1.0 }
            .map { "\($0.0)=\($0.1)" }
            .joined(separator: "&")

        let canonicalHeaders = "host:\(a.host)\n"
        let canonicalRequest = [
            "PUT", canonicalURI, canonicalQuery, canonicalHeaders, "host", "UNSIGNED-PAYLOAD"
        ].joined(separator: "\n")

        let stringToSign = [
            "AWS4-HMAC-SHA256", amzDate, scope,
            SHA256.hash(data: Data(canonicalRequest.utf8)).hexString
        ].joined(separator: "\n")

        let signature = sigV4Signature(stringToSign: stringToSign, secretKey: a.secretKey,
                                       shortDate: shortDate, region: a.region, service: "s3")
        return "https://\(a.host)\(canonicalURI)?\(canonicalQuery)&X-Amz-Signature=\(signature)"
    }

    /// AWS-style RFC3986 percent-encoding (unreserved chars unescaped; "/"
    /// optionally preserved for path segments joined externally).
    private static func awsURIEncode(_ s: String, encodeSlash: Bool) -> String {
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        var out = ""
        for byte in s.utf8 {
            let ch = Character(UnicodeScalar(byte))
            if unreserved.contains(ch) {
                out.append(ch)
            } else if ch == "/" && !encodeSlash {
                out.append(ch)
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    // MARK: - SigV4 primitives

    private static func sigV4Signature(
        stringToSign: String,
        secretKey: String,
        shortDate: String,
        region: String,
        service: String
    ) -> String {
        let kDate = hmac(key: Data("AWS4\(secretKey)".utf8), data: Data(shortDate.utf8))
        let kRegion = hmac(key: kDate, data: Data(region.utf8))
        let kService = hmac(key: kRegion, data: Data(service.utf8))
        let kSigning = hmac(key: kService, data: Data("aws4_request".utf8))
        return hmac(key: kSigning, data: Data(stringToSign.utf8)).hexString
    }

    /// Minimal SigV4 header signing for the CORS call (UNSIGNED payload hash
    /// is not allowed for PutBucketCors, so the body hash is computed).
    private static func signSigV4Request(
        _ request: inout URLRequest,
        host: String,
        path: String,
        query: String,
        payload: Data,
        accessKey: String,
        secretKey: String,
        region: String,
        service: String
    ) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = formatter.string(from: Date())
        let shortDate = String(amzDate.prefix(8))
        let payloadHash = SHA256.hash(data: payload).hexString

        request.setValue(host, forHTTPHeaderField: "Host")
        request.setValue(amzDate, forHTTPHeaderField: "x-amz-date")
        request.setValue(payloadHash, forHTTPHeaderField: "x-amz-content-sha256")

        let canonicalHeaders = "host:\(host)\nx-amz-content-sha256:\(payloadHash)\nx-amz-date:\(amzDate)\n"
        let signedHeaders = "host;x-amz-content-sha256;x-amz-date"
        let canonicalRequest = [
            request.httpMethod ?? "PUT",
            path,
            query,
            canonicalHeaders,
            signedHeaders,
            payloadHash
        ].joined(separator: "\n")

        let scope = "\(shortDate)/\(region)/\(service)/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            scope,
            SHA256.hash(data: Data(canonicalRequest.utf8)).hexString
        ].joined(separator: "\n")

        let signature = sigV4Signature(
            stringToSign: stringToSign,
            secretKey: secretKey,
            shortDate: shortDate,
            region: region,
            service: service
        )
        request.setValue(
            "AWS4-HMAC-SHA256 Credential=\(accessKey)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)",
            forHTTPHeaderField: "Authorization"
        )
    }

    private static func hmac(key: Data, data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    /// Bare host from an endpoint string (strips scheme, path, trailing slash).
    private static func host(from endpoint: String) -> String {
        var h = endpoint
        if let range = h.range(of: "://") { h = String(h[range.upperBound...]) }
        if let slash = h.firstIndex(of: "/") { h = String(h[..<slash]) }
        return h.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// Extract an AWS-style region token (e.g. "us-west-2", "eu-central-1")
    /// from a host, if one is present.
    private static func regionFromHost(_ host: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "\\b([a-z]{2}-[a-z]+-\\d)\\b") else { return nil }
        let range = NSRange(host.startIndex..<host.endIndex, in: host)
        guard let m = re.firstMatch(in: host, range: range), let r = Range(m.range(at: 1), in: host) else { return nil }
        return String(host[r])
    }

    /// Validate a grant by performing a REAL upload of a tiny probe object
    /// from the app (URLSession isn't subject to CORS or cross-origin-redirect
    /// blocking, so it sees the true HTTP result). Returns nil on success, or
    /// a human-readable failure. The probe object is deleted on success via a
    /// follow-up rclone delete by the caller (its key is returned).
    /// This catches provider quirks (region mismatch, no POST-Object support)
    /// BEFORE the user hands out a link that would silently fail in a browser.
    static func verifyGrant(_ grant: S3FileRequestGrant) async -> String? {
        let probeName = "_enterspace-verify-\(Int(grant.expiry.timeIntervalSince1970.truncatingRemainder(dividingBy: 100000))).txt"
        var request = URLRequest(url: grant.postURL)
        request.httpMethod = "POST"

        let boundary = "----EnterSpaceProbe\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        for f in grant.fields {
            field(f.name, f.name == "key" ? f.value.replacingOccurrences(of: "${filename}", with: probeName) : f.value)
        }
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(probeName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: text/plain\r\n\r\n".data(using: .utf8)!)
        body.append("enter-space file-request verification\r\n".data(using: .utf8)!)
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body

        // Do NOT auto-follow redirects — a 302 to a marketing page is exactly
        // the failure we want to REPORT, not chase.
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return "no HTTP response" }
            let xml = String(data: data, encoding: .utf8) ?? ""
            // Providers that don't implement the S3 POST Object (browser
            // form-upload) API: Backblaze B2 returns 501 NotImplemented,
            // iDrive E2 redirects to its marketing site.
            if xml.contains("NotImplemented") || http.statusCode == 501 {
                return Self.unsupportedProviderMessage
            }
            switch http.statusCode {
            case 200...299:
                return nil // success — probe uploaded
            case 301, 302, 307, 308:
                return Self.unsupportedProviderMessage
            case 403:
                if xml.contains("SignatureDoesNotMatch") { return "the upload signature was rejected — the remote's region may be misconfigured." }
                if xml.contains("AccessDenied") { return "access denied — check the remote's credentials and bucket permissions." }
                return "the upload was rejected (HTTP 403)."
            default:
                return "the upload check failed (HTTP \(http.statusCode)). \(String(xml.prefix(160)))"
            }
        } catch {
            return error.localizedDescription
        }
    }

    /// Shown when a provider's S3 API can't accept browser uploads.
    static let unsupportedProviderMessage =
        "this storage provider's S3 API doesn't support browser uploads (the POST Object operation)."

    /// The verify probe's object key under the given grant, for cleanup.
    static func verifyProbeKey(_ grant: S3FileRequestGrant) -> String {
        let probeName = "_enterspace-verify-\(Int(grant.expiry.timeIntervalSince1970.truncatingRemainder(dividingBy: 100000))).txt"
        return grant.keyPrefix + probeName
    }

}

/// URLSession delegate that surfaces redirects instead of following them, so
/// verifyGrant can report a gateway's 302 rather than chase it.
private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil) // stop — return the 3xx to the caller
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private extension Sequence where Element == UInt8 {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

private extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
