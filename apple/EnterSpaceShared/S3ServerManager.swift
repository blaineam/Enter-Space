//
//  S3ServerManager.swift
//  Enter Space
//
//  Manages an rclone S3 server for generating presigned URLs
//  Presigned URLs include auth in query params, working with VLC
//

import Foundation
import CryptoKit

/// Manages an rclone S3 server instance for presigned URL generation
@MainActor
public class S3ServerManager: ObservableObject {
    public static let shared = S3ServerManager()

    /// Server state
    @Published public private(set) var isRunning = false
    @Published public private(set) var serverAddress: String?
    @Published public private(set) var serverId: String?
    @Published public private(set) var currentRemote: String?

    /// S3 credentials for signing
    private var accessKey: String = ""
    private var secretKey: String = ""

    /// Presigned URL expiration (1 hour)
    private let urlExpiration: Int = 3600

    private init() {}

    /// Start the S3 server for a given remote
    /// - Parameters:
    ///   - remote: The rclone remote name (e.g., "gdrive" without the colon)
    /// - Returns: True if server started successfully
    @discardableResult
    public func startServer(for remote: String) async -> Bool {
        // If already running for this remote, just return true
        if isRunning && currentRemote == remote {
            print("🪣 S3 server already running for \(remote)")
            return true
        }

        // If running for different remote, stop first
        if isRunning {
            await stopServer()
        }

        let rclone = Rclone.getInstance()

        // Use the same credentials as RC server for simplicity
        accessKey = defaultUser
        secretKey = rclone.sharedPassword

        guard !secretKey.isEmpty else {
            print("🪣 Error: No rclone password available")
            return false
        }

        // Find an available port
        let port = findAvailablePort()

        // Build the RC API request
        let rcUrl = await rclone.getRcUrl()
        let url = rcUrl.appendingPathComponent("serve/start")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Add RC auth header
        let loginString = "\(defaultUser):\(secretKey)"
        if let loginData = loginString.data(using: .utf8) {
            let base64 = loginData.base64EncodedString()
            request.setValue("Basic \(base64)", forHTTPHeaderField: "Authorization")
        }

        // `auth_key` is a JSON ARRAY of "ACCESSKEY,SECRETKEY" strings. This site
        // used to pass a flat comma string, which rclone's rc decodes as CSV:
        // "KEY,SECRET" arrives as the TWO elements ["KEY","SECRET"], and
        // authlistResolver then rejects each of them for "invalid auth pair:
        // expecting a single comma" — so serve/start returned 500 and this
        // server never came up at all. Keep the array form; do not "simplify"
        // it back into a String. See S3ServeCredentials for the measurements.
        let params: [String: Any] = [
            "type": "s3",
            "fs": "\(remote):",
            "addr": "127.0.0.1:\(port)",
            "auth_key": S3ServeCredentials.authKeyPairs(
                accessKeyID: accessKey,
                secretAccessKey: secretKey
            ),
            "force_path_style": true,
            "read_only": true
        ]

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: params)

            print("🪣 Starting S3 server for remote: \(remote) on port \(port)")
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

            if let httpResponse = response as? HTTPURLResponse {
                print("🪣 serve/start response: \(httpResponse.statusCode)")

                guard (200...299).contains(httpResponse.statusCode) else {
                    if let errorText = String(data: data, encoding: .utf8) {
                        print("🪣 Error: \(errorText)")
                    }
                    return false
                }
            }

            // Parse response: {"addr": "127.0.0.1:8333", "id": "s3-xxxxx"}
            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let addr = json["addr"] as? String {
                    // Normalize address
                    serverAddress = addr
                        .replacingOccurrences(of: "[::]:", with: "127.0.0.1:")
                        .replacingOccurrences(of: "0.0.0.0:", with: "127.0.0.1:")
                }
                serverId = json["id"] as? String
                currentRemote = remote
                isRunning = true

                print("🪣 S3 server started at \(serverAddress ?? "unknown"), id: \(serverId ?? "unknown")")
                return true
            }
        } catch {
            print("🪣 Failed to start S3 server: \(error)")
        }

        return false
    }

    /// Stop the S3 server
    public func stopServer() async {
        guard let serverId = serverId else {
            isRunning = false
            return
        }

        let rclone = Rclone.getInstance()
        let rcUrl = await rclone.getRcUrl()
        let url = rcUrl.appendingPathComponent("serve/stop")

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Add RC auth header
        let password = rclone.sharedPassword
        let loginString = "\(defaultUser):\(password)"
        if let loginData = loginString.data(using: .utf8) {
            let base64 = loginData.base64EncodedString()
            request.setValue("Basic \(base64)", forHTTPHeaderField: "Authorization")
        }

        let params: [String: Any] = ["id": serverId]

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: params)

            print("🪣 Stopping S3 server: \(serverId)")
            let (_, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

            if let httpResponse = response as? HTTPURLResponse {
                print("🪣 serve/stop response: \(httpResponse.statusCode)")
            }
        } catch {
            print("🪣 Failed to stop S3 server: \(error)")
        }

        isRunning = false
        serverAddress = nil
        self.serverId = nil
        currentRemote = nil
        accessKey = ""
        secretKey = ""
    }

    /// Generate a presigned URL for a file path
    /// - Parameter path: The file path relative to the remote (e.g., "folder/video.webm")
    /// - Returns: A presigned URL that includes auth in query params
    public func presignedURL(for path: String) -> URL? {
        guard isRunning, let serverAddress = serverAddress else {
            print("🪣 Cannot generate presigned URL: server not running")
            return nil
        }

        // Clean path - remove leading slash if present
        let cleanPath = path.hasPrefix("/") ? String(path.dropFirst()) : path

        // Build the S3 object key: bucket/path
        let objectKey = "\(cleanPath)"

        // Generate presigned URL with AWS Signature V4
        return generatePresignedURL(
            host: serverAddress,
            objectKey: objectKey,
            accessKey: accessKey,
            secretKey: secretKey,
            expiration: urlExpiration
        )
    }

    /// Check if presigned URLs are available for a given remote
    public func canUsePresignedURLs(for remote: String) -> Bool {
        return isRunning && currentRemote == remote
    }

    // MARK: - Private Helpers

    private func findAvailablePort() -> Int {
        // Start from a random port in the dynamic range
        let basePort = 49152 + Int.random(in: 0...1000)

        for offset in 0..<100 {
            let port = basePort + offset
            if isPortAvailable(port) {
                return port
            }
        }

        // Fallback to a fixed port
        return 58333
    }

    private func isPortAvailable(_ port: Int) -> Bool {
        let socketFD = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard socketFD >= 0 else { return false }
        defer { close(socketFD) }

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        return bindResult == 0
    }

    // MARK: - AWS Signature V4 Implementation

    private func generatePresignedURL(
        host: String,
        objectKey: String,
        accessKey: String,
        secretKey: String,
        expiration: Int
    ) -> URL? {
        let service = "s3"
        let region = "us-east-1"
        let httpMethod = "GET"

        // Current time in UTC
        let now = Date()
        let dateFormatter = DateFormatter()
        dateFormatter.timeZone = TimeZone(identifier: "UTC")
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")

        dateFormatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = dateFormatter.string(from: now)

        dateFormatter.dateFormat = "yyyyMMdd"
        let dateStamp = dateFormatter.string(from: now)

        // URL encode the object key for the path (preserve slashes)
        // S3 requires encoding of spaces, colons, and other special chars
        let encodedKey = objectKey
            .split(separator: "/")
            .map { urlEncodePathComponent(String($0)) }
            .joined(separator: "/")

        // Double-encode the path for VLC compatibility
        // VLC decodes URLs before making HTTP requests, so we need to encode twice
        // so that after VLC decodes once, the server receives the correctly encoded path
        let doubleEncodedKey = objectKey
            .split(separator: "/")
            .map { urlEncodePathComponent(urlEncodePathComponent(String($0))) }
            .joined(separator: "/")

        // Credential scope
        let credentialScope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let credential = "\(accessKey)/\(credentialScope)"

        // Query parameters (must be sorted alphabetically for canonical request)
        let queryParams: [(String, String)] = [
            ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
            ("X-Amz-Credential", credential),
            ("X-Amz-Date", amzDate),
            ("X-Amz-Expires", String(expiration)),
            ("X-Amz-SignedHeaders", "host")
        ]

        // Build canonical query string (sorted)
        let sortedParams = queryParams.sorted { $0.0 < $1.0 }
        let canonicalQueryString = sortedParams
            .map { "\(urlEncode($0.0))=\(urlEncode($0.1))" }
            .joined(separator: "&")

        // Canonical headers - just host
        let canonicalHeaders = "host:\(host)\n"
        let signedHeaders = "host"

        // Canonical request - uses single-encoded key (what server will receive after VLC decodes)
        let canonicalRequest = [
            httpMethod,
            "/\(encodedKey)",
            canonicalQueryString,
            canonicalHeaders,
            signedHeaders,
            "UNSIGNED-PAYLOAD"
        ].joined(separator: "\n")

        // String to sign
        let canonicalRequestHash = sha256Hash(canonicalRequest)
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            canonicalRequestHash
        ].joined(separator: "\n")

        // Calculate signature using signing key derivation
        let kDate = hmacSHA256(key: Data("AWS4\(secretKey)".utf8), data: dateStamp)
        let kRegion = hmacSHA256(key: kDate, data: region)
        let kService = hmacSHA256(key: kRegion, data: service)
        let kSigning = hmacSHA256(key: kService, data: "aws4_request")
        let signature = hmacSHA256(key: kSigning, data: stringToSign)
            .map { String(format: "%02x", $0) }
            .joined()

        // Build final URL with double-encoded path (VLC will decode once to single-encoded)
        let finalQueryString = canonicalQueryString + "&X-Amz-Signature=\(signature)"
        let urlString = "http://\(host)/\(doubleEncodedKey)?\(finalQueryString)"

        print("🪣 Presigned URL path (single-encoded for signature): /\(encodedKey)")
        print("🪣 Presigned URL path (double-encoded for VLC): /\(doubleEncodedKey)")

        return URL(string: urlString)
    }

    private func sha256Hash(_ string: String) -> String {
        let data = Data(string.utf8)
        let hash = SHA256.hash(data: data)
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    private func hmacSHA256(key: Data, data: String) -> Data {
        let symmetricKey = SymmetricKey(data: key)
        let signature = HMAC<SHA256>.authenticationCode(for: Data(data.utf8), using: symmetricKey)
        return Data(signature)
    }

    private func urlEncode(_ string: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
    }

    /// URL encode a path component for S3
    /// This encodes spaces, colons, and other special characters that .urlPathAllowed doesn't encode
    private func urlEncodePathComponent(_ string: String) -> String {
        // S3 path encoding: only allow alphanumerics and -_.~
        // Everything else (including spaces, colons, etc.) must be percent-encoded
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
    }
}
