//
//  NFSServerManager.swift
//  EnterSpaceShared
//
//  macOS-only: manages rclone serve webdav + the external EnterSpaceMount helper.
//
//  Transport: TOTP-encrypted HTTP POST to http://127.0.0.1:57391/rpc
//    • Request and response BODY is AES-256-GCM ciphertext — no plaintext payload.
//    • Key = HMAC-SHA256(shared_secret, 30-second time step).
//    • Uses URLSession (sandbox-safe) — no mach-lookup entitlements needed.
//    • If the helper is not installed the UI surfaces a download link.
//
//  Crypto constants MUST match the helper's frame crypto in
//  EnterSpaceMount/Sources/MountHelperCore/MountHelperCore.swift.
//

#if os(macOS)
import Foundation
import AppKit
import CryptoKit

// ---------------------------------------------------------------------------
// MARK: - Shared TOTP Crypto  (must mirror the helper's MountHelperCore exactly)
// ---------------------------------------------------------------------------

private enum SharedSecret {
    private static let keychainKey = "enter-space-ipc-secret"

    private static var _cached: SymmetricKey?

    private static var secretFileURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dir = home.appendingPathComponent("Library/Group Containers/group.com.blainemiller.ReSpace")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("ipc.secret")
    }

    private static func writeToFile(_ data: Data) {
        let url = secretFileURL
        try? data.write(to: url)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static var symmetricKey: SymmetricKey {
        if let cached = _cached { return cached }
        if let existing = KeychainManager.shared.getDataDeviceLocal(forKey: keychainKey),
           existing.count == 32 {
            writeToFile(existing)
            let key = SymmetricKey(data: existing)
            _cached = key
            return key
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let secret = Data(bytes)
        KeychainManager.shared.setDataDeviceLocal(secret, forKey: keychainKey)
        writeToFile(secret)
        let key = SymmetricKey(data: secret)
        _cached = key
        return key
    }
}

private let totpStep: UInt64 = 30

private func totpKey(for step: UInt64) -> SymmetricKey {
    var s = step.bigEndian
    let mac = HMAC<SHA256>.authenticationCode(
        for: Data(bytes: &s, count: 8),
        using: SharedSecret.symmetricKey
    )
    return SymmetricKey(data: Data(mac))
}

private func currentStep() -> UInt64 {
    UInt64(Date().timeIntervalSince1970) / totpStep
}

private func totpEncrypt(_ plain: Data) throws -> Data {
    let step = currentStep()
    let sealed = try AES.GCM.seal(plain, using: totpKey(for: step))
    guard let combined = sealed.combined else { throw CocoaError(.coderValueNotFound) }
    var stepBE = step.bigEndian
    var out = Data(bytes: &stepBE, count: 8)
    out.append(combined)
    return out
}

private func totpDecrypt(_ data: Data) throws -> Data {
    guard data.count > 8 else { throw CocoaError(.coderReadCorrupt) }
    let step = data[..<data.index(data.startIndex, offsetBy: 8)]
        .withUnsafeBytes { $0.load(as: UInt64.self).byteSwapped }
    let now = currentStep()
    guard step >= now &- 1 && step <= now &+ 1 else { throw CocoaError(.coderReadCorrupt) }
    let sealed = try AES.GCM.SealedBox(combined: data.dropFirst(8))
    return try AES.GCM.open(sealed, using: totpKey(for: step))
}

// ---------------------------------------------------------------------------
// MARK: - Logging
// ---------------------------------------------------------------------------

private let appGroupID = ESAppGroup.id

private func nfsLog(_ msg: String) {
    fputs("[Mount] \(msg)\n", stderr)
    if let logURL = FileManager.default
        .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
        .appendingPathComponent("nfs-debug.log"),
       let data = ("[\(Date())] \(msg)\n").data(using: .utf8) {
        if let fh = try? FileHandle(forWritingTo: logURL) {
            fh.seekToEndOfFile(); fh.write(data); try? fh.close()
        } else {
            try? data.write(to: logURL)
        }
    }
}

// ---------------------------------------------------------------------------
// MARK: - NFSServerManager
// ---------------------------------------------------------------------------

@MainActor
public class NFSServerManager: ObservableObject {
    public static let shared = NFSServerManager()

    // MARK: Published
    @Published public private(set) var isServerRunning = false
    @Published public private(set) var isMounted       = false
    @Published public private(set) var mountPath: String?  = nil
    @Published public private(set) var serverId: String?   = nil
    @Published public private(set) var serverPort: Int?    = nil
    @Published public private(set) var statusMessage: String = ""

    private let combineRemoteName = ".enter-space-nfs"
    private let helperRPCURL = URL(string: "http://127.0.0.1:57391/rpc")!

    /// Set of remote names currently being served by the running WebDAV instance.
    /// Used to detect when remotes change and the server needs to restart.
    private var currentServedRemotes: Set<String> = []

    /// Guards against concurrent sync operations (rapid toggle → reentrancy).
    /// If a sync is already in flight, we store the latest remotes and re-run
    /// after the current sync finishes.
    private var isSyncing = false
    private var pendingSync: [String]? = nil

    private init() {
        NotificationCenter.default.addObserver(
            forName: .rcloneServerReady, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let mode    = SharedData.platformIntegrationMode
            let remotes = SharedData.enabledRemotes
            guard mode == .nfs || mode == .both, !remotes.isEmpty else { return }
            Task { @MainActor [weak self] in
                await self?.syncToEnabledRemotes(remotes)
            }
        }
    }

    // MARK: - Public API

    public func syncToEnabledRemotes(_ remotes: [String]) async {
        // Serialise: if a sync is already running, queue the latest remotes
        // and return.  The running sync will pick them up when it finishes.
        guard !isSyncing else {
            nfsLog("sync already in flight — queuing \(remotes.count) remotes")
            pendingSync = remotes
            return
        }
        isSyncing = true
        defer {
            isSyncing = false
            // Run any sync that arrived while we were busy
            if let pending = pendingSync {
                pendingSync = nil
                Task { await self.syncToEnabledRemotes(pending) }
            }
        }

        nfsLog("syncToEnabledRemotes: \(remotes)")
        guard !remotes.isEmpty else { await _stopServerAndUnmount(); return }

        let remoteSet = Set(remotes)
        await syncCombineRemote(enabledRemoteNames: remotes)

        // If the served set changed, the running WebDAV instance is stale —
        // it was started against the old combine config.  Restart it.
        if isServerRunning && remoteSet != currentServedRemotes {
            nfsLog("Remotes changed — restarting WebDAV server")
            await unmountViaHelper()
            await stopServer()
        }

        if !isServerRunning {
            guard await startServer() else {
                statusMessage = "WebDAV server failed to start"; return
            }
        }

        if !isMounted {
            let ok = await mountViaHelper()
            statusMessage = ok
                ? "Mounted at \(mountPath ?? "?")"
                : "Volume Mount helper not found — download at wemiller.com/apps/enter-space/helper.dmg"
        } else {
            statusMessage = "Mounted at \(mountPath ?? "?")"
        }

        currentServedRemotes = remoteSet
    }

    public func stopServerAndUnmount() async {
        guard !isSyncing else {
            pendingSync = []   // empty = stop signal; picked up in defer block above
            return
        }
        await _stopServerAndUnmount()
    }

    private func _stopServerAndUnmount() async {
        await unmountViaHelper()
        await stopServer()
        currentServedRemotes = []
        statusMessage = ""
    }

    // MARK: - Combine Remote

    private func syncCombineRemote(enabledRemoteNames: [String]) async {
        struct Empty: Decodable {}
        let rclone = Rclone.getInstance()
        let upstreams = enabledRemoteNames.map { name -> String in
            let display = DeviceIdentifier.shared.removePrefix(from: name) ?? name
            return "\"\(display)=\(name):\""
        }.joined(separator: " ")

        let exists = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let configParams: [String: Any] = ["name": combineRemoteName]
            let configData = try? JSONSerialization.data(withJSONObject: configParams)
            rclone.request(queryString: "config/get",
                           jsonData: configData, timeout: 10, decodeAs: [String: String].self
            ) { result, _ in cont.resume(returning: result != nil) }
        }
        if exists, let d = try? JSONSerialization.data(withJSONObject: ["name": combineRemoteName]) {
            _ = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                rclone.request(queryString: "config/delete", jsonData: d, timeout: 10,
                               decodeAs: Empty.self) { _, _ in cont.resume(returning: true) }
            }
        }

        let payload: [String: Any] = [
            "name": combineRemoteName, "type": "combine",
            "parameters": ["upstreams": upstreams]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        _ = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            rclone.request(queryString: "config/create", jsonData: data, timeout: 10,
                           decodeAs: Empty.self) { _, err in
                nfsLog("config/create: \(err?.localizedDescription ?? "ok")")
                cont.resume(returning: err == nil)
            }
        }
    }

    // MARK: - WebDAV Server

    @discardableResult
    private func startServer() async -> Bool {
        guard !isServerRunning else { return true }
        let rclone = Rclone.getInstance()
        let url    = await rclone.getRcUrl().appendingPathComponent("serve/start")
        let port   = findAvailablePort()

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let loginData = "\(defaultUser):\(rclone.sharedPassword)".data(using: .utf8)!
        req.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")

        let params: [String: Any] = [
            "type": "webdav", "fs": "\(combineRemoteName):",
            "addr": "127.0.0.1:\(port)",
            "vfs-cache-mode": "full", "baseurl": "Enter Space",
            "timeout": "15s", "contimeout": "5s",
            "low-level-retries": 1, "retries": 1
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: params) else { return false }
        req.httpBody = body

        do {
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                nfsLog("❌ serve/start: \(String(data: data, encoding: .utf8) ?? "")"); return false
            }
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                serverId = json["id"] as? String
                serverPort = port; isServerRunning = true
                nfsLog("✅ WebDAV server port=\(port)")
                return true
            }
        } catch { nfsLog("❌ serve/start: \(error)") }
        return false
    }

    private func stopServer() async {
        guard let sid = serverId else { isServerRunning = false; return }
        let rclone = Rclone.getInstance()
        let url    = await rclone.getRcUrl().appendingPathComponent("serve/stop")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let loginData = "\(defaultUser):\(rclone.sharedPassword)".data(using: .utf8)!
        req.setValue("Basic \(loginData.base64EncodedString())", forHTTPHeaderField: "Authorization")
        if let body = try? JSONSerialization.data(withJSONObject: ["id": sid]) {
            req.httpBody = body
            do { _ = try await CertificateTrustHelper.sharedTrustingSession.data(for: req) } catch {}
        }
        isServerRunning = false; serverId = nil; serverPort = nil
        nfsLog("Server stopped")
    }

    // MARK: - Helper IPC (TOTP-encrypted HTTP)

    private func mountViaHelper() async -> Bool {
        guard let port = serverPort else { return false }
        let mountURL = "http://127.0.0.1:\(port)/Enter%20Space"
        nfsLog("Sending mount request to helper (port \(port))")

        let req: [String: Any] = ["action": "mount", "url": mountURL, "name": "Enter Space"]
        guard let resp = await helperRPC(req) else {
            nfsLog("❌ Helper not available"); return false
        }
        let ok = resp["ok"] as? Bool == true
        if ok {
            let path = resp["mountPath"] as? String ?? "/private/tmp/enter-space-enter-space"
            mountPath = path; isMounted = true
            nfsLog("✅ Mounted at \(path)")
        } else {
            nfsLog("❌ Mount error: \(resp["error"] as? String ?? "?")")
        }
        return ok
    }

    private func unmountViaHelper() async {
        guard isMounted, let mp = mountPath else { isMounted = false; mountPath = nil; return }
        let req: [String: Any] = ["action": "unmount", "mountPath": mp]
        _ = await helperRPC(req)
        isMounted = false; mountPath = nil
    }

    // MARK: - Low-level helper RPC

    /// POST one TOTP-encrypted JSON request to the helper's HTTP server and
    /// return the decrypted JSON response.  Returns nil if helper unreachable.
    private func helperRPC(_ request: [String: Any]) async -> [String: Any]? {
        guard let reqJSON    = try? JSONSerialization.data(withJSONObject: request),
              let encrypted  = try? totpEncrypt(reqJSON) else { return nil }

        var urlReq = URLRequest(url: helperRPCURL, timeoutInterval: 8)
        urlReq.httpMethod = "POST"
        urlReq.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        urlReq.httpBody = encrypted

        do {
            let (data, response) = try await CertificateTrustHelper.sharedTrustingSession.data(for: urlReq)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                nfsLog("❌ Helper HTTP error"); return nil
            }
            let plain = try totpDecrypt(data)
            return try JSONSerialization.jsonObject(with: plain) as? [String: Any]
        } catch {
            nfsLog("❌ Helper RPC error: \(error)"); return nil
        }
    }

    // MARK: - Utilities

    private func findAvailablePort() -> Int {
        let base = 49200 + Int.random(in: 0...800)
        for offset in 0..<50 {
            let port = base + offset
            if isPortAvailable(port) { return port }
        }
        return 58049
    }

    private func isPortAvailable(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family  = sa_family_t(AF_INET)
        addr.sin_port    = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        } == 0
    }
}

#endif
