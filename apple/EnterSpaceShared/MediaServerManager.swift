//
//  MediaServerManager.swift
//  Enter Space
//
//  Manages rclone HTTP servers for media gallery access
//  Uses randomized baseurl prefixes as session keys for security
//  Supports multiple concurrent gallery sessions (e.g., on macOS)
//

import Foundation
import Combine

/// Represents a single media server session for a gallery
public struct MediaServerSession: Identifiable, Sendable {
    public let id: UUID
    public let serverAddress: String
    public let serverId: String
    public let sessionKey: String
    public let remote: String
    public let basePath: String  // The folder path used to start the server

    /// Generate a URL for a file relative to the session's base path
    public func urlForFile(_ filename: String) -> URL? {
        // Clean filename - remove leading slash if present
        let cleanFilename = filename.hasPrefix("/") ? String(filename.dropFirst()) : filename

        // URL encode the filename properly
        guard let encodedFilename = cleanFilename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            print("📺 Failed to encode filename: \(filename)")
            return nil
        }

        let urlString = "http://\(serverAddress)/\(sessionKey)/\(encodedFilename)"
        return URL(string: urlString)
    }

    /// Check if this session can serve a file at the given remote path
    public func canServe(remotePath: String) -> Bool {
        // The remotePath should start with basePath
        return remotePath.hasPrefix(basePath) || basePath.isEmpty
    }

    /// Get the relative filename from a full remote path
    public func relativeFilename(for remotePath: String) -> String {
        if basePath.isEmpty {
            return remotePath
        }

        var relative = remotePath
        if relative.hasPrefix(basePath) {
            relative = String(relative.dropFirst(basePath.count))
        }
        // Remove leading slash
        if relative.hasPrefix("/") {
            relative = String(relative.dropFirst())
        }
        return relative
    }
}

/// Manages multiple rclone HTTP server sessions for media gallery access
@MainActor
public class MediaServerManager: ObservableObject {
    public static let shared = MediaServerManager()

    /// Active sessions keyed by session ID
    @Published public private(set) var sessions: [UUID: MediaServerSession] = [:]

    private init() {}

    /// Start a new HTTP server session for a given remote and path
    /// - Parameters:
    ///   - remote: The rclone remote name (e.g., "gdrive" without the colon)
    ///   - path: The path to the folder on the remote (optional, defaults to root)
    /// - Returns: The session if started successfully, nil otherwise
    public func startSession(for remote: String, path: String = "") async -> MediaServerSession? {
        let rclone = Rclone.getInstance()

        // Generate a random session key for this gallery session
        let sessionKey = generateSessionKey()
        let sessionId = UUID()

        // Find an available port
        let port = findAvailablePort()

        // Build the RC API request
        let rcUrl = await rclone.getRcUrl()
        let url = rcUrl.appendingPathComponent("serve/start")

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

        // Build fs parameter: "remote:path" or just "remote:" for root
        let fsPath = path.isEmpty ? "\(remote):" : "\(remote):\(path)"

        let params: [String: Any] = [
            "type": "http",
            "fs": fsPath,
            "addr": "127.0.0.1:\(port)",
            "baseurl": sessionKey,
            "read_only": true
        ]

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: params)

            print("📺 Starting HTTP server for: \(fsPath) with baseurl: /\(sessionKey)/")
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

            if let httpResponse = response as? HTTPURLResponse {
                print("📺 serve/start response: \(httpResponse.statusCode)")

                guard (200...299).contains(httpResponse.statusCode) else {
                    if let errorText = String(data: data, encoding: .utf8) {
                        print("📺 Error: \(errorText)")
                    }
                    return nil
                }
            }

            // Parse response: {"addr": "127.0.0.1:8080", "id": "http-xxxxx"}
            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let addr = json["addr"] as? String,
               let serverId = json["id"] as? String {

                // Normalize address
                let normalizedAddr = addr
                    .replacingOccurrences(of: "[::]:", with: "127.0.0.1:")
                    .replacingOccurrences(of: "0.0.0.0:", with: "127.0.0.1:")

                let session = MediaServerSession(
                    id: sessionId,
                    serverAddress: normalizedAddr,
                    serverId: serverId,
                    sessionKey: sessionKey,
                    remote: remote,
                    basePath: path
                )

                sessions[sessionId] = session
                print("📺 HTTP server started: \(normalizedAddr)/\(sessionKey)/ (id: \(serverId))")
                return session
            }
        } catch {
            print("📺 Failed to start HTTP server: \(error)")
        }

        return nil
    }

    /// Stop a specific server session
    public func stopSession(_ session: MediaServerSession) async {
        await stopSession(id: session.id)
    }

    /// Stop a server session by ID
    public func stopSession(id: UUID) async {
        guard let session = sessions[id] else {
            print("📺 Session not found: \(id)")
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

        let params: [String: Any] = ["id": session.serverId]

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: params)

            print("📺 Stopping HTTP server: \(session.serverId)")
            let (_, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: request)

            if let httpResponse = response as? HTTPURLResponse {
                print("📺 serve/stop response: \(httpResponse.statusCode)")
            }
        } catch {
            print("📺 Failed to stop HTTP server: \(error)")
        }

        sessions.removeValue(forKey: id)
    }

    /// Stop all active sessions
    public func stopAllSessions() async {
        let sessionIds = Array(sessions.keys)
        for id in sessionIds {
            await stopSession(id: id)
        }
    }

    // MARK: - Private Helpers

    private func generateSessionKey() -> String {
        // Generate a random 32-character hex string
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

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
        return 58080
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
}
