//
//  BridgeClient.swift
//  EnterSpaceFSKit
//
//  TCP client for the in-app `vfsbridge` server (rclone-fork/librclone/vfsbridge).
//  The bridge runs inside the MAIN APP process (single rclone instance) and maps
//  this protocol onto rclone's VFS. This extension connects as a client and
//  translates FSKit operations into bridge requests.
//
//  Wire protocol (must match server.go and auth.go exactly):
//    • Framing: 4-byte big-endian length prefix + JSON body.
//    • Request:  {"id": <u64>, "op": <string>, "args": {…}}
//    • Response: {"id": <u64>, "ok": <bool>, "error": <errno int32>, "result": <any>}
//    • Every connection starts with a mutual HMAC handshake; see `authenticate`.
//  `read` returns its bytes base64-encoded (Go marshals []byte as base64);
//  `write` sends its bytes as base64 in the "data" field.
//
//  This file has NO FSKit dependency and can be unit-tested against a running
//  `RcloneStartVFSBridge` instance.
//

import CryptoKit
import Foundation
import os

/// Deliberately logged at `.error` level, including for things that are merely
/// informative. `.info` is NOT persisted to disk by default, so an extension's
/// `.info` diagnostics are invisible in `log show` after the fact — which is
/// exactly when they are needed. A teardown or connection failure that leaves no
/// trace costs a whole measurement cycle.
private let bridgeLog = Logger(subsystem: "com.blainemiller.ReSpace.FSKit", category: "bridge")

/// Errors surfaced to FSKit as POSIX errnos.
///
/// `LocalizedError` matters here: without it the system renders these as
/// "EnterSpaceFSKit.BridgeError error 1", which tells a user nothing. The
/// overwhelmingly common cause is that the main app is not running (or is not
/// the process that published the address), so say that.
struct BridgeError: Error, LocalizedError {
    let errno: Int32
    /// Extra context for the human-readable message, when we have it.
    let detail: String?

    /// Whether this error means **the connection is broken**, as opposed to
    /// "the bridge answered, and the answer was an error".
    ///
    /// This distinction is load-bearing and its absence was a bug. An error
    /// *response* — ENOENT for a name that does not exist, EPERM for a write to
    /// the synthetic root — is a normal, frequent, entirely successful round
    /// trip. Treating it as a transport failure tore down a perfectly healthy
    /// socket on every such reply, so the client had to re-resolve its address
    /// and reconnect constantly. Measured: 3 TCP connects for 12 operations,
    /// one extra per error reply. That was survivable on its own and lethal in
    /// combination with anything that made re-resolution fail.
    let isTransport: Bool

    init(_ e: Int32, detail: String? = nil, isTransport: Bool = false) {
        self.errno = e
        self.detail = detail
        self.isTransport = isTransport
    }

    static let io = BridgeError(5, isTransport: true)        // EIO
    static let notConnected = BridgeError(57, isTransport: true) // ENOTCONN

    static func bridgeUnreachable(_ detail: String) -> BridgeError {
        BridgeError(57, detail: detail, isTransport: true)
    }

    var errorDescription: String? {
        switch errno {
        case 57:
            let base = "The Enter Space background service isn't running, so this volume has nothing behind it. Open Enter Space and it will remount."
            return detail.map { "\(base) (\($0))" } ?? base
        case 5:
            let base = "Lost the connection to the Enter Space background service."
            return detail.map { "\(base) (\($0))" } ?? base
        default:
            let base = "Enter Space filesystem error \(errno) (\(String(cString: strerror(errno))))."
            return detail.map { "\(base) (\($0))" } ?? base
        }
    }
}

/// A file/dir entry as reported by the bridge (mirrors server.go `ItemInfo`).
struct BridgeItem: Decodable {
    let id: UInt64
    let parentId: UInt64
    let name: String
    let isDir: Bool
    let size: Int64
    let mode: UInt32
    let modTime: Int64
    let uid: UInt32
    let gid: UInt32
}

struct BridgeDirEntry: Decodable {
    let item: BridgeItem
    let cookie: UInt64
}

struct BridgeStatFS: Decodable {
    let totalBytes: UInt64
    let freeBytes: UInt64
    let usedBytes: UInt64
}

/// Synchronous, thread-safe request/response client over a POOL of TCP sockets.
///
/// FSKit issues operations concurrently and the Go server already handles each
/// connection on its own goroutine, so a single shared socket was the only
/// thing forcing them into a queue — and it made one slow operation stall the
/// whole volume. Each round trip now takes a connection for its duration, so
/// concurrency is bounded by `maxConnections` rather than by one.
final class BridgeClient {
    /// App Group the main app publishes the bridge address into. The
    /// `EnterSpaceFSKit` target does not include `EnterSpaceShared/`, so this
    /// literal is gated locally rather than via `ESAppGroup`. It MUST stay in
    /// lockstep with `ESAppGroup.id` and with this target's entitlements —
    /// a mismatch means the extension silently never finds the bridge.
    #if ES_FSKIT_TEST
    static let appGroup = "group.com.blainemiller.ReSpace.fskittest"
    #else
    static let appGroup = "group.com.blainemiller.ReSpace"
    #endif
    static let bridgeAddrKey = "fskitBridgeAddr"

    /// Filename of the plain-text bridge address inside the App Group
    /// container. See `currentAddress()` for why UserDefaults is not enough.
    static let bridgeAddrFile = "fskit-bridge-addr"

    /// Filename of the running bridge's secret, hex encoded, beside the address
    /// file. The container is what keeps it from other processes.
    static let bridgeKeyFile = "fskit-bridge-key"

    /// One socket to the bridge, plus the request-id counter for that socket.
    ///
    /// The connection — not the client — is the unit of exclusivity. A reply is
    /// paired to its request by id on a stream that answers in order, so exactly
    /// one operation may be in flight per socket. Making the CLIENT exclusive
    /// instead is what serialised the whole volume: FSKit issues operations
    /// concurrently and the Go server already handles each connection on its own
    /// goroutine, so the single socket was the only thing forcing them into a
    /// queue. Measured while Finder browsed a directory: ~16 lookups and ~8
    /// getattrs per readdir, every one of them waiting on the one before it,
    /// with cold readdirs taking 2-4s at the head of the queue.
    final class Connection {
        var fd: Int32 = -1
        var nextID: UInt64 = 1

        func close() {
            if fd >= 0 { Darwin.close(fd); fd = -1 }
        }
    }

    /// Idle connections available for reuse. Guarded by `poolLock`.
    private var idle: [Connection] = []
    /// Connections currently handed out plus those idle — bounded by `maxConnections`.
    private var liveCount = 0
    private let poolLock = NSLock()
    /// Blocks a caller when every permitted connection is busy.
    private let poolSlots: DispatchSemaphore

    /// Upper bound on concurrent bridge connections.
    ///
    /// Each one costs a socket here and a goroutine on the Go side, so this is
    /// not free — but it needs to be comfortably above the number of operations
    /// FSKit has in flight for a single directory, or the head-of-line blocking
    /// this replaces simply reappears at the pool. Eight covers the observed
    /// concurrency with room to spare; beyond that the limit is the backend's
    /// own rate, not ours.
    private static let maxConnections = 8

    /// Remote-set generation from the most recent reply.
    ///
    /// The bridge stamps this on EVERY response, so it arrives on traffic the
    /// volume was making anyway — there is nothing to poll and no extra round
    /// trip. It changes exactly when a remote is added to or removed from the
    /// volume, which is what makes it usable as the root's directory verifier.
    ///
    /// Guarded by its own lock, and deliberately not by the pool's: readers want
    /// it the moment a call returns, and it is written from whichever connection
    /// happened to carry the reply.
    private let genLock = NSLock()
    private var lastGeneration: UInt64 = 0

    /// The remote-set generation this client last heard about, or 0 if it has
    /// not completed a round trip yet (0 is also `FSDirectoryVerifierInitial`,
    /// which is the right answer for "nothing observed yet").
    var remoteSetGeneration: UInt64 {
        genLock.lock()
        defer { genLock.unlock() }
        return lastGeneration
    }

    private func noteGeneration(_ resp: [String: Any]) {
        guard let gen = resp["gen"] as? UInt64 ?? (resp["gen"] as? Int).map(UInt64.init) else { return }
        genLock.lock()
        lastGeneration = gen
        genLock.unlock()
    }

    /// Address supplied by the caller (parsed from the mount resource URL).
    /// Takes precedence over anything published to the App Group.
    private let explicitAddress: (host: String, port: UInt16)?

    /// Secret supplied by the caller. nil means "read what the app published".
    private let explicitSecret: Data?

    init(address: (host: String, port: UInt16)? = nil, secret: Data? = nil) {
        self.explicitAddress = address
        self.explicitSecret = secret
        self.poolSlots = DispatchSemaphore(value: Self.maxConnections)
    }

    // MARK: - Pool

    /// Take a connection for the duration of one round trip.
    ///
    /// Blocks while every slot is busy, which is the backpressure that keeps the
    /// socket and goroutine count bounded. A connection handed out here is used
    /// by exactly one caller until it is given back.
    private func acquire() throws -> Connection {
        poolSlots.wait()
        poolLock.lock()
        if let reused = idle.popLast() {
            poolLock.unlock()
            return reused
        }
        liveCount += 1
        poolLock.unlock()
        do {
            return try makeConnection()
        } catch {
            // The slot must come back even when the connect fails, or a spell of
            // unreachability permanently shrinks the pool to nothing.
            poolLock.lock(); liveCount -= 1; poolLock.unlock()
            poolSlots.signal()
            throw error
        }
    }

    /// Return a healthy connection for reuse.
    private func release(_ conn: Connection) {
        poolLock.lock()
        idle.append(conn)
        poolLock.unlock()
        poolSlots.signal()
    }

    /// Close a connection instead of reusing it, and free its slot.
    ///
    /// Used for any socket whose stream can no longer be trusted: a transport
    /// fault, or a timeout whose late reply would otherwise be read as the
    /// answer to whatever request came next on that socket.
    private func discard(_ conn: Connection) {
        conn.close()
        poolLock.lock()
        liveCount -= 1
        poolLock.unlock()
        poolSlots.signal()
    }

    /// Close every pooled connection. Safe to call repeatedly.
    func closeAll() {
        poolLock.lock()
        let closing = idle
        idle.removeAll()
        liveCount -= closing.count
        poolLock.unlock()
        for c in closing { c.close() }
    }

    /// Parse a "host:port" string. Accepts "127.0.0.1:53991" and "[::1]:53991".
    static func parseAddress(_ addr: String) -> (host: String, port: UInt16)? {
        guard let colon = addr.lastIndex(of: ":") else { return nil }
        var host = String(addr[addr.startIndex..<colon])
        guard let port = UInt16(addr[addr.index(after: colon)...]) else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return (host.isEmpty ? "127.0.0.1" : host, port)
    }

    /// Resolve the bridge "host:port" the main app published to the App Group.
    ///
    /// Order matters, and the reason is a real constraint discovered by running
    /// a mount rather than by reading headers:
    ///
    ///  1. **A plain file in the App Group container.** This is the ONLY
    ///     reliable channel. An FSKit module extension can look its App Group
    ///     container up (`container_create_or_lookup_app_group_path…` succeeds)
    ///     and read files from it normally.
    ///
    ///  2. **UserDefaults** — kept as a fallback for the main app and for unit
    ///     tests, but it DOES NOT WORK inside the extension. cfprefsd refuses
    ///     the suite outright:
    ///
    ///       Couldn't read values in CFPrefsPlistSource (Domain:
    ///       group.com.blainemiller.ReSpace…, User: kCFPreferencesAnyUser,
    ///       ByHost: Yes, Container: (null)): Using kCFPreferencesAnyUser with
    ///       a container is only allowed for System Containers, detaching from
    ///       cfprefsd
    ///
    ///     `UserDefaults(suiteName:)` therefore returns nothing in the module
    ///     and `loadResource` fails before it ever opens a socket. This is why
    ///     the main app now writes BOTH the defaults key and the file.
    static func currentAddress() -> (host: String, port: UInt16)? {
        if let dir = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroup) {
            let url = dir.appendingPathComponent(bridgeAddrFile)
            if let raw = try? String(contentsOf: url, encoding: .utf8) {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed = parseAddress(trimmed) { return parsed }
            }
        }
        if let defaults = UserDefaults(suiteName: appGroup),
           let addr = defaults.string(forKey: bridgeAddrKey),
           let parsed = parseAddress(addr) {
            return parsed
        }
        return nil
    }

    // MARK: - Connection

    /// The last address and secret that authenticated.
    ///
    /// A reconnect must not be at the mercy of the App Group files still being
    /// there. The app deletes them when it thinks the address is stale, and
    /// on 2026-07-19 it deleted a LIVE one while a volume was mounted — after
    /// which `currentAddress()` returned nil and every operation failed ENOTCONN
    /// with no way back. Remembering what actually worked makes that
    /// survivable: freshly published values are still preferred (the bridge
    /// may have restarted, with a new port and secret), and these are used only
    /// when there is nothing to read.
    private var lastGood: (host: String, port: UInt16, secret: Data)?
    private let lastGoodLock = NSLock()

    private func rememberedConnection() -> (host: String, port: UInt16, secret: Data)? {
        lastGoodLock.lock()
        defer { lastGoodLock.unlock() }
        return lastGood
    }

    private func remember(host: String, port: UInt16, secret: Data) {
        lastGoodLock.lock()
        lastGood = (host, port, secret)
        lastGoodLock.unlock()
    }

    private func makeConnection() throws -> Connection {
        let remembered = rememberedConnection()
        guard let (host, port) = explicitAddress ?? Self.currentAddress()
                ?? remembered.map({ ($0.host, $0.port) }) else {
            bridgeLog.error("no bridge address: nothing published and no prior good address")
            throw BridgeError.bridgeUnreachable("no bridge address published")
        }
        guard let secret = explicitSecret ?? Self.currentSecret() ?? remembered?.secret else {
            bridgeLog.error("no bridge secret: nothing published and no prior good one")
            throw BridgeError.bridgeUnreachable("no bridge secret published")
        }

        let sock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard sock >= 0 else { throw BridgeError.io }

        var tv = timeval(tv_sec: Self.requestTimeoutSeconds, tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        // Request/response over loopback: every request is one small frame
        // that must leave now. Nagle would hold a small write while an earlier
        // one is unacknowledged; nothing here benefits from coalescing.
        var one: Int32 = 1
        setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))

        // SO_SNDTIMEO does NOT bound connect(2) on a blocking socket. A dead
        // loopback port refuses immediately, but a published address that is no
        // longer loopback — or one being blackholed — would otherwise hang the
        // FSKit operation, and a hung FSKit operation wedges getmntinfo(3) for
        // every process on the machine. Bound it explicitly.
        var flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(host == "localhost" ? "127.0.0.1" : host)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if rc != 0 {
            guard Darwin.errno == EINPROGRESS else {
                let why = String(cString: strerror(Darwin.errno))
                Darwin.close(sock)
                bridgeLog.error("connect to \(host, privacy: .public):\(port, privacy: .public) failed: \(why, privacy: .public)")
                throw BridgeError.bridgeUnreachable("\(host):\(port) — \(why)")
            }
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, Self.connectTimeoutMilliseconds)
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len)
            guard ready > 0, soError == 0 else {
                Darwin.close(sock)
                let why = ready == 0
                    ? "timed out after \(Self.connectTimeoutMilliseconds)ms"
                    : String(cString: strerror(soError == 0 ? Darwin.errno : soError))
                bridgeLog.error("connect to \(host, privacy: .public):\(port, privacy: .public) failed: \(why, privacy: .public)")
                throw BridgeError.bridgeUnreachable("\(host):\(port) — \(why)")
            }
        }

        flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags & ~O_NONBLOCK)
        let conn = Connection()
        conn.fd = sock
        do {
            try authenticate(conn, port: port, secret: secret)
        } catch {
            conn.close()
            let why = (error as? BridgeError)?.detail ?? "connection closed"
            bridgeLog.error("handshake with \(host, privacy: .public):\(port, privacy: .public) failed: \(why, privacy: .public)")
            throw BridgeError.bridgeUnreachable("\(host):\(port) — authentication failed")
        }
        remember(host: host, port: port, secret: secret)
        return conn
    }

    // MARK: - Handshake

    static let handshakeNonceSize = 32
    static let serverProofLabel = "es-vfsbridge/1 server"
    static let clientProofLabel = "es-vfsbridge/1 client"
    private static let handshakeTimeoutSeconds = 5
    private static let maxHandshakeFrame = 1024

    /// Decode a published secret: exactly 32 bytes of hex.
    static func parseSecret(_ hex: String) -> Data? {
        let digits = Array(hex.trimmingCharacters(in: .whitespacesAndNewlines))
        guard digits.count == 64 else { return nil }
        var out = Data(capacity: 32)
        for i in stride(from: 0, to: digits.count, by: 2) {
            guard let high = digits[i].hexDigitValue, let low = digits[i + 1].hexDigitValue else { return nil }
            out.append(UInt8(high << 4 | low))
        }
        return out
    }

    /// The secret the main app published beside the bridge address.
    static func currentSecret() -> Data? {
        guard let dir = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: appGroup),
              let raw = try? String(contentsOf: dir.appendingPathComponent(bridgeKeyFile), encoding: .utf8)
        else { return nil }
        return parseSecret(raw)
    }

    /// What `label`'s end sends to prove it holds `secret`. The bytes covered
    /// must match `handshakeProof` in auth.go.
    static func handshakeProof(secret: Data, label: String, port: UInt16,
                               clientNonce: Data, serverNonce: Data) -> Data {
        var message = Data(label.utf8)
        message.append(0)
        message.append(UInt8(port >> 8))
        message.append(UInt8(port & 0xff))
        message.append(clientNonce)
        message.append(serverNonce)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: secret)))
    }

    /// Constant-time comparison of two proofs.
    private static func proofsMatch(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    /// Prove to each other that both ends hold the bridge secret.
    ///
    /// The server goes first and this side sends nothing derived from the
    /// secret until that proof checks out: the port a dead bridge used can be
    /// taken by anyone, and whatever answers there must not be trusted with an
    /// operation, or believed about the contents of a volume. Both proofs cover
    /// the port, so a process listening elsewhere cannot relay them.
    private func authenticate(_ conn: Connection, port: UInt16, secret: Data) throws {
        setReceiveTimeout(Self.handshakeTimeoutSeconds, on: conn)

        var generator = SystemRandomNumberGenerator()
        let clientNonce = Data((0..<Self.handshakeNonceSize).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        let hello = try handshakeRoundTrip(
            ["id": 1, "op": "hello", "args": ["nonce": clientNonce.base64EncodedString()]], on: conn)
        guard let result = hello["result"] as? [String: Any],
              let serverNonce = (result["nonce"] as? String).flatMap({ Data(base64Encoded: $0) }),
              serverNonce.count == Self.handshakeNonceSize,
              let serverProof = (result["proof"] as? String).flatMap({ Data(base64Encoded: $0) }),
              Self.proofsMatch(serverProof, Self.handshakeProof(
                secret: secret, label: Self.serverProofLabel, port: port,
                clientNonce: clientNonce, serverNonce: serverNonce))
        else {
            throw BridgeError.bridgeUnreachable("the server did not prove it is the bridge")
        }

        let proof = Self.handshakeProof(secret: secret, label: Self.clientProofLabel, port: port,
                                        clientNonce: clientNonce, serverNonce: serverNonce)
        _ = try handshakeRoundTrip(
            ["id": 2, "op": "auth", "args": ["proof": proof.base64EncodedString()]], on: conn)
    }

    private func handshakeRoundTrip(_ body: [String: Any], on conn: Connection) throws -> [String: Any] {
        try writeFrame(JSONSerialization.data(withJSONObject: body), on: conn)
        let lenData = try readExact(4, on: conn, timeout: Self.handshakeTimeoutSeconds)
        let length = lenData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
        guard length > 0, length <= Self.maxHandshakeFrame else { throw BridgeError.io }
        let data = try readExact(Int(length), on: conn, timeout: Self.handshakeTimeoutSeconds)
        guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              (reply["ok"] as? Bool) == true else { throw BridgeError.io }
        return reply
    }

    /// Bound on the initial TCP connect. Deliberately short: the bridge is on
    /// loopback in a process that is either running or not.
    private static let connectTimeoutMilliseconds: Int32 = 3_000

    /// Bound on ONE request/response round trip.
    ///
    /// Deliberately shorter than the ~20s after which FSKit gives up on a volume
    /// operation and fails the syscall EIO. When this bound is the longer of the
    /// two, FSKit's timeout always wins the race and every stall in the bridge
    /// surfaces as a bare, unattributed EIO with nothing logged anywhere — which
    /// is exactly how a hang in rclone's VFS spent several measurement cycles
    /// looking like a filesystem bug. Losing that race deliberately means the
    /// module reports the timeout itself, with the operation name and a distinct
    /// errno, before FSKit can paper over it.
    private static let requestTimeoutSeconds = 10

    /// A close of a written file may wait for that file's upload: the bridge waits up to 12s
    /// (rclone-fork `confirmTimeout`) and then returns with the upload still going. This sits
    /// just above that and still under FSKit's own ~20s, so the bridge always answers first.
    /// Any other operation keeps the short bound.
    static let closeRequestTimeoutSeconds = 15

    /// A directory listing or a name lookup can wait on the backend's listing
    /// of that directory, which on a loaded SFTP server takes seconds for a
    /// few hundred entries (measured 2026-10-23: 1.4–1.6 s per READDIR of a
    /// 228-entry folder, 9 s under load). Failing those at 10 s turned a slow
    /// listing into an error, and the names under it into failed saves. This
    /// sits under the module's 15 s reply budget for metadata operations and
    /// FSKit's own ~20 s.
    static let listingRequestTimeoutSeconds = 14

    /// The round-trip bound for `op`.
    static func requestTimeoutSeconds(for op: String) -> Int {
        switch op {
        case "close": return closeRequestTimeoutSeconds
        case "readdir", "lookup": return listingRequestTimeoutSeconds
        default: return requestTimeoutSeconds
        }
    }

    /// Pooled sockets are reused across operations, so the receive bound is set per request.
    private func setReceiveTimeout(_ seconds: Int, on conn: Connection) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(conn.fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    // MARK: - Framed read/write

    private func writeAll(_ data: Data, on conn: Connection) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < data.count {
                let n = Darwin.write(conn.fd, base + off, data.count - off)
                if n <= 0 { throw BridgeError.io }
                off += n
            }
        }
    }

    /// One frame, one write(2): the length prefix and the body go out
    /// together rather than as two segments the receiver has to join.
    private func writeFrame(_ json: Data, on conn: Connection) throws {
        var len = UInt32(json.count).bigEndian
        var frame = Data(capacity: 4 + json.count)
        frame.append(Data(bytes: &len, count: 4))
        frame.append(json)
        try writeAll(frame, on: conn)
    }

    private func readExact(_ count: Int, on conn: Connection, timeout: Int = BridgeClient.requestTimeoutSeconds) throws -> Data {
        var buf = [UInt8](repeating: 0, count: count)
        var off = 0
        while off < count {
            let n = buf.withUnsafeMutableBytes { Darwin.read(conn.fd, $0.baseAddress! + off, count - off) }
            if n < 0 && (Darwin.errno == EAGAIN || Darwin.errno == EWOULDBLOCK) {
                // The socket timeout expired: the bridge accepted the request and
                // never answered. That is NOT the same as the connection breaking,
                // and reporting it as EIO hid the difference — an operation that
                // hangs in the bridge looked exactly like a transport fault.
                //
                // It also must not be retried. Re-sending an operation the bridge
                // is still working on doubles the stall and, for a mutating op,
                // risks doing it twice. Report it as what it is.
                throw BridgeError(ETIMEDOUT, detail: "bridge did not answer within \(timeout)s")
            }
            if n <= 0 { throw BridgeError.io }
            off += n
        }
        return Data(buf)
    }

    /// Send one request and return the decoded response. Reconnects once on a
    /// transport error (the main app may have restarted the bridge).
    ///
    /// **The retry must not recurse into `call`.** Historically that was because
    /// a single non-recursive `NSLock` was held across the whole round trip, so
    /// re-entering `call` deadlocked the thread against itself on the FIRST
    /// transport error — and a never-completing FSKit operation wedges
    /// `getmntinfo(3)` for every process on the machine.
    ///
    /// The lock is gone, but the rule stands for a second reason: re-entering
    /// `call` would take a SECOND pool slot while still holding this one, so a
    /// burst of transport errors could consume every slot and deadlock the pool.
    /// The retry therefore goes through `send` on a replacement connection that
    /// inherits this call's existing slot.
    @discardableResult
    private func call(_ op: String, args: [String: Any]? = nil) throws -> Any? {
        // Time the wait for a pool slot separately. It is outside the round
        // trip, so it was invisible: every slot held by a read that is taking
        // seconds made every other operation wait here with nothing logged.
        let queued = Date()
        let conn = try acquire()
        let slotWait = Date().timeIntervalSince(queued)
        // The connection to hand back when this returns. Normally `conn`; on a
        // transport retry it becomes the replacement socket, which inherits the
        // same pool slot. nil means the slot is being given up entirely.
        var keep: Connection? = conn
        defer {
            if let keep { release(keep) } else { discard(conn) }
        }
        // Log EVERY round trip, not just the slow ones.
        //
        // A >1s threshold answers "which operation is stalling" but cannot answer
        // "did this operation happen at all" — and that is the question that
        // matters for a write acknowledged and never stored. A `close` that never
        // arrives from FSKit and a `close` that arrives and returns in 2ms look
        // identical when only slow operations are recorded, and they have
        // completely different causes: no close means rclone never queues the
        // upload, so the cache holds the new bytes (reads through the mount look
        // correct) while the backing store keeps the old content.
        //
        // Deliberately verbose, and at `.error` so it survives to be read —
        // `.info` is not persisted and its absence already cost a full cycle.
        // Every reply carries the bridge handler's own time (`us`), so one line
        // gives the split: elapsed is this round trip, socket to socket; `bridge`
        // is the part spent inside the Go handler. The difference is transport,
        // JSON, and scheduling on both sides.
        let started = Date()
        var handlerMicros: Int64 = -1
        defer {
            let elapsed = Date().timeIntervalSince(started)
            bridgeLog.error("bridge op \(op, privacy: .public) \(elapsed, privacy: .public)s bridge \(handlerMicros, privacy: .public)us slot \(slotWait, privacy: .public)s")
        }
        do {
            return try send(op, args: args, on: conn, handlerMicros: &handlerMicros)
        } catch let e as BridgeError where e.errno == ETIMEDOUT {
            // Drop the socket, and do not retry.
            //
            // A timed-out request is still in flight on a server that handles a
            // connection's requests in order, so its reply is coming — late —
            // and every later request queues behind it. Measured: one stalled
            // `remove` produced 29 consecutive 10s timeouts on a connection that
            // never recovered.
            //
            // It is also unsafe to keep: that late reply would be read as the
            // answer to whatever request came next, silently pairing one
            // operation's result with another's. Dropping the socket discards
            // the orphaned reply with it. Not retrying stays right — the server
            // is still working on it, and a second copy of a mutating operation
            // is its own bug.
            bridgeLog.error("bridge op \(op, privacy: .public) TIMED OUT after \(Self.requestTimeoutSeconds(for: op), privacy: .public)s — dropping the connection; its reply is orphaned and would mis-pair with a later request")
            keep = nil
            throw e
        } catch let e as BridgeError where e.isTransport {
            // Transport failure — the main app may have restarted the bridge (an
            // "rclone server restart" does exactly this). Drop the dead socket and
            // make one fresh attempt. Still holding the lock; still no recursion.
            // Replace the dead socket rather than reusing it. Still no recursion
            // into `call`: this takes a fresh connection directly, and the one
            // that failed is discarded by the defer above.
            conn.close()
            let fresh: Connection
            do {
                fresh = try makeConnection()
            } catch {
                keep = nil
                throw error
            }
            do {
                let out = try send(op, args: args, on: fresh, handlerMicros: &handlerMicros)
                // The replacement takes over this slot, so the pool accounting
                // is unchanged — one connection went out, one comes back.
                keep = fresh
                return out
            } catch {
                fresh.close()
                keep = nil
                throw error
            }
        } catch {
            // The bridge answered and the answer was an error. The socket is
            // FINE — keep it. Tearing it down here is what forced a reconnect
            // (and a fresh App Group address lookup) on every ENOENT.
            throw error
        }
    }

    /// One request/response round trip. Assumes `lock` is already held and never
    /// takes it — see `call`.
    private func send(_ op: String, args: [String: Any]? = nil, on conn: Connection,
                      handlerMicros: inout Int64) throws -> Any? {
        do {
            let id = conn.nextID; conn.nextID &+= 1
            let timeout = Self.requestTimeoutSeconds(for: op)
            setReceiveTimeout(timeout, on: conn)
            var body: [String: Any] = ["id": id, "op": op]
            if let args { body["args"] = args }
            let json = try JSONSerialization.data(withJSONObject: body)

            try writeFrame(json, on: conn)

            let lenData = try readExact(4, on: conn, timeout: timeout)
            let respLen = lenData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
            guard respLen > 0, respLen < 64 * 1024 * 1024 else { throw BridgeError.io }
            let respData = try readExact(Int(respLen), on: conn, timeout: timeout)

            guard let resp = try JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
                throw BridgeError.io
            }
            // The reply must belong to the request we just sent.
            //
            // The protocol has carried a request id since the beginning and this
            // side never checked it, which made a desynchronised stream silently
            // undetectable: one operation's result returned as another's, which
            // is wrong bytes for a read and wrong metadata for a getattr. Nothing
            // would surface it — no error, no log, just quietly incorrect data.
            //
            // A timed-out request is how a stream desynchronises in practice, and
            // that case is now handled by dropping the socket. This is the
            // backstop for every case that is not.
            if let respID = resp["id"] as? UInt64, respID != id {
                bridgeLog.error("bridge reply id \(respID, privacy: .public) does not match request \(id, privacy: .public) for \(op, privacy: .public) — stream desynchronised, dropping the connection")
                throw BridgeError(5, detail: "reply id mismatch", isTransport: true)
            }
            // Before the ok/error split: the generation rides on failures too,
            // and a stale item id is exactly when we most need to learn that the
            // remote set moved underneath us.
            noteGeneration(resp)
            if let us = resp["us"] as? Int64 ?? (resp["us"] as? Int).map(Int64.init) {
                handlerMicros = us
            }
            if (resp["ok"] as? Bool) == true {
                return resp["result"]
            } else {
                throw BridgeError(Int32((resp["error"] as? Int) ?? 5))
            }
        } catch {
            // Surface to `call`, which owns reconnect-and-retry policy. Do NOT
            // disconnect or retry here — `send` is called twice per `call` and must
            // stay free of both locking and recovery logic.
            throw error
        }
    }

    private func decode<T: Decodable>(_ result: Any?, as type: T.Type) throws -> T {
        let data = try JSONSerialization.data(withJSONObject: result as Any)
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Operations (one method per bridge op)

    func activate() throws -> BridgeItem { try decode(call("activate"), as: BridgeItem.self) }
    /// Best-effort, but never silent: this is the durability point before the
    /// volume goes away, so a failure here is exactly what we would want to see
    /// in the log when bytes turn out to be missing afterwards.
    func deactivate() {
        do { _ = try call("deactivate") }
        catch { bridgeLog.error("deactivate failed: \(error.localizedDescription, privacy: .public)") }
    }

    func statfs() throws -> BridgeStatFS { try decode(call("statfs"), as: BridgeStatFS.self) }

    func lookup(dirID: UInt64, name: String) throws -> BridgeItem {
        try decode(call("lookup", args: ["dirId": dirID, "name": name]), as: BridgeItem.self)
    }

    func getattr(itemID: UInt64) throws -> BridgeItem {
        try decode(call("getattr", args: ["itemId": itemID]), as: BridgeItem.self)
    }

    func setattr(itemID: UInt64, size: Int64?, modTime: Int64?) throws -> BridgeItem {
        var args: [String: Any] = ["itemId": itemID]
        if let size { args["size"] = size }
        if let modTime { args["modTime"] = modTime }
        return try decode(call("setattr", args: args), as: BridgeItem.self)
    }

    func readdir(dirID: UInt64) throws -> [BridgeDirEntry] {
        try decode(call("readdir", args: ["dirId": dirID]), as: [BridgeDirEntry].self)
    }

    func create(dirID: UInt64, name: String, isDir: Bool) throws -> BridgeItem {
        try decode(call("create", args: ["dirId": dirID, "name": name, "isDir": isDir]), as: BridgeItem.self)
    }

    func remove(itemID: UInt64) throws { _ = try call("remove", args: ["itemId": itemID]) }

    func rename(srcDirID: UInt64, srcName: String, dstDirID: UInt64, dstName: String) throws {
        _ = try call("rename", args: [
            "srcDirId": srcDirID, "srcName": srcName,
            "dstDirId": dstDirID, "dstName": dstName,
        ])
    }

    func open(itemID: UInt64, write: Bool) throws { _ = try call("open", args: ["itemId": itemID, "write": write]) }
    func close(itemID: UInt64) throws { _ = try call("close", args: ["itemId": itemID]) }
    /// Best-effort, but never silent. Reclaim is what closes handles the bridge
    /// still holds for an item, and `HandleTable` documents where a missed close
    /// leads: a leaked WRITE handle is never flushed, so the write is
    /// acknowledged, reads from cache look right, and the backing store keeps
    /// the old content. A swallowed failure here is a data-loss path.
    func reclaim(itemID: UInt64) {
        do { _ = try call("reclaim", args: ["itemId": itemID]) }
        // An id from an earlier bridge holds nothing on this one.
        catch let error as BridgeError where error.errno == ESTALE {}
        catch { bridgeLog.error("reclaim \(itemID, privacy: .public) failed: \(error.localizedDescription, privacy: .public) — handles may be left open on the bridge") }
    }

    /// Durability point: wait for CacheModeFull writeback to finish.
    ///
    /// The bridge's `"sync"` handler runs `WaitForWriters`. Without this call,
    /// `FSVolume.synchronize` was a pure no-op — fsync/F_FULLFSYNC returned
    /// success while bytes sat only in the local VFS cache.
    func sync() throws { _ = try call("sync") }

    /// Read up to `length` bytes at `offset`. Result is base64 in JSON.
    ///
    /// A reply that cannot be decoded is an ERROR, never an empty result. It
    /// used to return `Data()`, which the caller reports to the kernel as
    /// `n = 0` — and a zero-length read is EOF, not a failure. So any malformed
    /// reply silently truncated the file at that offset: the bytes already read
    /// were kept, everything after them was never requested again, and nothing
    /// was logged. That is indistinguishable from a short file, which is why it
    /// showed up as images rendering their first rows and then garbage.
    ///
    /// Go marshals `[]byte` as a base64 string and an empty slice as `""`, so a
    /// genuine end-of-file still decodes cleanly to zero bytes and is still
    /// reported as EOF. Only a reply that is not a string, or not valid base64,
    /// takes this path.
    func read(itemID: UInt64, offset: Int64, length: Int64) throws -> Data {
        let result = try call("read", args: ["itemId": itemID, "offset": offset, "length": length])
        guard let b64 = result as? String else {
            bridgeLog.error("read \(itemID, privacy: .public)@\(offset, privacy: .public): reply was not a base64 string — failing rather than reporting EOF")
            throw BridgeError(EIO, detail: "malformed read reply", isTransport: true)
        }
        guard let data = Data(base64Encoded: b64) else {
            bridgeLog.error("read \(itemID, privacy: .public)@\(offset, privacy: .public): reply was not valid base64 (\(b64.count, privacy: .public) chars) — failing rather than reporting EOF")
            throw BridgeError(EIO, detail: "undecodable read reply", isTransport: true)
        }
        return data
    }

    /// Write `data` at `offset`. Returns bytes written.
    ///
    /// A reply that is not a count is an ERROR. It used to fall back to `0`,
    /// which the caller passed to FSKit as `(0, nil)` — "the write succeeded and
    /// stored nothing". The kernel has no reason to retry that, so the bytes
    /// were simply gone, with no error anywhere. Losing a write silently is the
    /// worst outcome this layer can produce; a failed write must fail.
    @discardableResult
    func write(itemID: UInt64, offset: Int64, data: Data) throws -> Int {
        let result = try call("write", args: [
            "itemId": itemID, "offset": offset, "data": data.base64EncodedString(),
        ])
        guard let n = result as? Int else {
            bridgeLog.error("write \(itemID, privacy: .public)@\(offset, privacy: .public): reply was not a byte count — failing rather than reporting 0 bytes written")
            throw BridgeError(EIO, detail: "malformed write reply", isTransport: true)
        }
        return n
    }
}
