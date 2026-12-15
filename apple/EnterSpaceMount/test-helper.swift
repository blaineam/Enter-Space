#!/usr/bin/env swift
//
// test-helper.swift — One-shot probe for EnterSpaceMount RPC actions.
//
// Lets you exercise the helper's mount / unmount / status / ping actions
// without going through the Enter Space UI. Handy for:
//
//   • Verifying that a freshly notarized helper accepts requests at all
//   • Debugging the NFS mount path on a serve you started by hand via
//     `rclone rc serve/start type=nfs ...`
//   • Confirming that mount-point cleanup happens correctly when the
//     helper is killed mid-mount
//
// The script speaks the same TOTP-AES-GCM length-prefixed framing as
// ServeManager.swift (Swift) — it has to, because the helper rejects
// any frame whose encryption key isn't derived from the current 30-
// second time step. Crypto constants here MUST match the helper.
//
// Usage:
//
//   chmod +x test-helper.swift
//   ./test-helper.swift ping
//   ./test-helper.swift status
//   ./test-helper.swift mount-nfs <port> <name>
//   ./test-helper.swift unmount <mountPath>
//   ./test-helper.swift mount <url> <name> [user] [pass]
//
// Examples:
//
//   # Start an NFS serve via rclone first:
//   #   rclone rc serve/start type=nfs fs=MyRemote: addr=127.0.0.1:54321 \
//   #                          vfs_cache_mode=full nfs_cache_type=disk
//
//   ./test-helper.swift mount-nfs 54321 "Test Mount"
//     → {ok: true, mountPath: "/Users/.../Library/Application Support/Enter Space/Mounts/Test Mount"}
//
//   ls "/Users/.../Library/Application Support/Enter Space/Mounts/Test Mount"
//     → (lists your remote's root)
//
//   ./test-helper.swift unmount "/Users/.../Library/Application Support/Enter Space/Mounts/Test Mount"
//
// Exit codes:
//   0  request succeeded (ok=true)
//   1  bad usage
//   2  helper unreachable
//   3  request failed (ok=false from helper)
//   4  RPC framing / decryption error

import Foundation
import CryptoKit

// MARK: - Paths (mirror EnterSpaceMount/Sources/EnterSpaceMount/main.swift)

let appGroupDir: String = {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return "\(home)/Library/Group Containers/group.com.blainemiller.ReSpace"
}()
let portFilePath = "\(appGroupDir)/helper.port"
let secretFilePath = "\(appGroupDir)/ipc.secret"

// MARK: - TOTP crypto (must mirror the helper exactly)

let totpStep: UInt64 = 30

func loadSharedSecret() -> SymmetricKey? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: secretFilePath)),
          data.count == 32 else {
        return nil
    }
    return SymmetricKey(data: data)
}

func currentStep() -> UInt64 {
    UInt64(Date().timeIntervalSince1970) / totpStep
}

func totpKey(secret: SymmetricKey, step: UInt64) -> SymmetricKey {
    var s = step.bigEndian
    let mac = HMAC<SHA256>.authenticationCode(
        for: Data(bytes: &s, count: 8),
        using: secret
    )
    return SymmetricKey(data: Data(mac))
}

func totpEncrypt(_ plain: Data, secret: SymmetricKey) throws -> Data {
    let step = currentStep()
    let sealed = try AES.GCM.seal(plain, using: totpKey(secret: secret, step: step))
    guard let combined = sealed.combined else {
        throw NSError(domain: "test-helper", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "AES.GCM seal returned no combined output"])
    }
    var stepBE = step.bigEndian
    var out = Data(bytes: &stepBE, count: 8)
    out.append(combined)
    return out
}

func totpDecrypt(_ data: Data, secret: SymmetricKey) throws -> Data {
    guard data.count > 8 else {
        throw NSError(domain: "test-helper", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "Payload too short"])
    }
    let step = data[..<data.index(data.startIndex, offsetBy: 8)]
        .withUnsafeBytes { $0.load(as: UInt64.self).byteSwapped }
    let now = currentStep()
    guard step >= now &- 1 && step <= now &+ 1 else {
        throw NSError(domain: "test-helper", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: "Time step out of window (got \(step), expected ~\(now))"])
    }
    let sealed = try AES.GCM.SealedBox(combined: data.dropFirst(8))
    return try AES.GCM.open(sealed, using: totpKey(secret: secret, step: step))
}

// MARK: - TCP transport (length-prefixed frames)

func sendRPC(port: UInt16, secret: SymmetricKey, request: [String: Any]) throws -> [String: Any] {
    let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard fd >= 0 else {
        throw NSError(domain: "test-helper", code: 10,
                      userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
    }
    defer { close(fd) }

    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")

    let connectResult = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connectResult == 0 else {
        throw NSError(domain: "test-helper", code: 11,
                      userInfo: [NSLocalizedDescriptionKey: "connect() failed (errno \(errno)). Is the helper running?"])
    }

    // Encrypt request
    let plain = try JSONSerialization.data(withJSONObject: request)
    let encrypted = try totpEncrypt(plain, secret: secret)

    // Send 4-byte big-endian length + encrypted payload
    var lenBE = UInt32(encrypted.count).bigEndian
    let lenBytes = Data(bytes: &lenBE, count: 4)
    try fdWrite(fd, lenBytes)
    try fdWrite(fd, encrypted)

    // Read 4-byte length prefix
    let respLenData = try fdReadExact(fd, count: 4)
    let respLen = respLenData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
    guard respLen > 0, respLen < 1_000_000 else {
        throw NSError(domain: "test-helper", code: 12,
                      userInfo: [NSLocalizedDescriptionKey: "Invalid response length: \(respLen)"])
    }

    // Read + decrypt response
    let respEnc = try fdReadExact(fd, count: Int(respLen))
    let respPlain = try totpDecrypt(respEnc, secret: secret)
    guard let json = try JSONSerialization.jsonObject(with: respPlain) as? [String: Any] else {
        throw NSError(domain: "test-helper", code: 13,
                      userInfo: [NSLocalizedDescriptionKey: "Response was not a JSON object"])
    }
    return json
}

func fdReadExact(_ fd: Int32, count: Int) throws -> Data {
    var buf = [UInt8](repeating: 0, count: count)
    var offset = 0
    while offset < count {
        let n = read(fd, &buf[offset], count - offset)
        guard n > 0 else {
            throw NSError(domain: "test-helper", code: 14,
                          userInfo: [NSLocalizedDescriptionKey: "read() failed at offset \(offset) (n=\(n), errno=\(errno))"])
        }
        offset += n
    }
    return Data(buf)
}

func fdWrite(_ fd: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { buf in
        guard let base = buf.baseAddress else { return }
        var written = 0
        while written < data.count {
            let n = write(fd, base + written, data.count - written)
            guard n > 0 else {
                throw NSError(domain: "test-helper", code: 15,
                              userInfo: [NSLocalizedDescriptionKey: "write() failed at \(written) (n=\(n), errno=\(errno))"])
            }
            written += n
        }
    }
}

// MARK: - Helper discovery

func loadHelperPort() -> UInt16? {
    guard let str = try? String(contentsOfFile: portFilePath, encoding: .utf8) else {
        return nil
    }
    return UInt16(str.trimmingCharacters(in: .whitespacesAndNewlines))
}

// MARK: - Entry

func usage() -> Never {
    let prog = (CommandLine.arguments.first as NSString?)?.lastPathComponent ?? "test-helper.swift"
    print("""
    Usage:
      \(prog) ping
      \(prog) status
      \(prog) mount-nfs <port> <name> [host]
      \(prog) unmount <mountPath>
      \(prog) mount <url> <name> [user] [pass]

    Prereqs:
      • Enter Space must have launched at least once (creates ipc.secret)
      • EnterSpaceMount helper must be running (writes helper.port)

    Examples:
      \(prog) ping
      \(prog) mount-nfs 54321 "Test Mount"                 # default 127.0.0.1
      \(prog) mount-nfs 54321 "Test Mount" my-server       # custom hostname
      \(prog) unmount "$HOME/Library/Application Support/Enter Space/Mounts/Test Mount"

    The optional [host] arg for mount-nfs lets you verify custom-hostname
    handling end-to-end. The hostname must resolve to loopback (127.0.0.1)
    because rclone serve nfs binds loopback-only — install an /etc/hosts
    entry first or the mount_nfs call will fail with "no route to host".
    """)
    exit(1)
}

let args = CommandLine.arguments.dropFirst()
guard let action = args.first else { usage() }
let actionArgs = Array(args.dropFirst())

// Load shared secret and helper port up front
guard let secret = loadSharedSecret() else {
    print("ERROR: Could not read shared secret from \(secretFilePath)")
    print("       Launch Enter Space (main app) at least once to create it.")
    exit(2)
}
guard let port = loadHelperPort() else {
    print("ERROR: Could not read helper port from \(portFilePath)")
    print("       The EnterSpaceMount helper isn't running. Launch it via Enter Space,")
    print("       or run the helper binary directly:")
    print("         .build/release/EnterSpaceMount &")
    exit(2)
}

print("Helper port: \(port)")
print("Action: \(action)")

// Build request
var req: [String: Any]
switch action {
case "ping":
    req = ["action": "ping"]
case "status":
    req = ["action": "status"]
case "mount-nfs":
    guard actionArgs.count >= 2, let nfsPort = Int(actionArgs[0]) else { usage() }
    req = ["action": "mount-nfs", "port": nfsPort, "name": actionArgs[1]]
    // Optional [host] arg — verifies that the helper threads a custom
    // hostname into the `mount_nfs -o ... <host>:/` invocation so the
    // mount-from string in df / Finder reads as "my-server:/" instead
    // of "127.0.0.1:/". Omitted = helper defaults to 127.0.0.1.
    if actionArgs.count >= 3, !actionArgs[2].isEmpty {
        req["host"] = actionArgs[2]
    }
case "unmount":
    guard let mp = actionArgs.first else { usage() }
    req = ["action": "unmount", "mountPath": mp]
case "mount":
    // NetFS path — for parity testing against the existing WebDAV/FTP flow.
    guard actionArgs.count >= 2 else { usage() }
    req = ["action": "mount", "url": actionArgs[0], "name": actionArgs[1]]
    if actionArgs.count >= 3, !actionArgs[2].isEmpty { req["user"] = actionArgs[2] }
    if actionArgs.count >= 4, !actionArgs[3].isEmpty { req["pass"] = actionArgs[3] }
default:
    usage()
}

// Send + print response
do {
    let resp = try sendRPC(port: port, secret: secret, request: req)
    if let pretty = try? JSONSerialization.data(withJSONObject: resp,
                                                 options: [.prettyPrinted, .sortedKeys]),
       let str = String(data: pretty, encoding: .utf8) {
        print("Response:")
        print(str)
    } else {
        print("Response: \(resp)")
    }
    let ok = (resp["ok"] as? Bool) ?? false
    exit(ok ? 0 : 3)
} catch {
    print("ERROR: \(error.localizedDescription)")
    exit(4)
}
