//
//  BridgeClientTests.swift
//  EnterSpaceTests
//
//  The FSKit extension's length-prefixed JSON client for the in-app vfsbridge,
//  driven against an in-process fake bridge on a loopback socket (ephemeral
//  port, explicit address — it never reads the App Group address file, so it
//  can never reach a real mount). BridgeClient.swift is the extension's own
//  source file, linked into this bundle (it has no FSKit dependency).
//
//  Pins: frame format, op argument shapes, reply decoding, the
//  transport-vs-answer error split (an error REPLY must not tear down the
//  socket), single reconnect-and-retry without recursion, request-id pairing,
//  the generation stamp, base64 read/write guards, and pool bounds.
//

import XCTest
import Darwin
@testable import EnterSpace

// MARK: - Fake bridge

private final class FakeBridge {

    enum Reply {
        case ok(Any?, gen: UInt64? = nil)
        case err(Int, gen: UInt64? = nil)
        case wrongID(Any?)
        case raw(Data)           // bytes written verbatim (caller frames them)
        case drop                // close the connection without answering
    }

    struct Request { let op: String; let args: [String: Any]; let id: UInt64; let connection: Int }

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private(set) var port: UInt16 = 0
    private var connFDs: [Int32] = []
    private var _requests: [Request] = []
    private var _connectionCount = 0
    private var stopped = false
    var handler: (Request) -> Reply = { _ in .ok(nil) }

    static let secret = Data(repeating: 0x5A, count: 32)
    /// What this fake proves itself with; change it to play an impostor.
    var secret = FakeBridge.secret
    private var _handshakeOps: [String] = []
    /// Handshake frames seen, kept apart from `requests`.
    var handshakeOps: [String] { lock.lock(); defer { lock.unlock() }; return _handshakeOps }

    var requests: [Request] { lock.lock(); defer { lock.unlock() }; return _requests }
    var connectionCount: Int { lock.lock(); defer { lock.unlock() }; return _connectionCount }

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "fake", code: 1) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 16) == 0 else { close(fd); throw NSError(domain: "fake", code: 2) }
        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        port = UInt16(bigEndian: out.sin_port)
        listenFD = fd
        Thread.detachNewThread { self.acceptLoop() }
    }

    func stop() {
        lock.lock(); stopped = true
        let fds = connFDs; let l = listenFD; listenFD = -1
        lock.unlock()
        if l >= 0 { shutdown(l, SHUT_RDWR); close(l) }
        for fd in fds { shutdown(fd, SHUT_RDWR) }
    }

    private func acceptLoop() {
        while true {
            lock.lock(); let l = listenFD; let s = stopped; lock.unlock()
            if s || l < 0 { return }
            let c = accept(l, nil, nil)
            if c < 0 { return }
            lock.lock()
            _connectionCount += 1
            let index = _connectionCount
            connFDs.append(c)
            lock.unlock()
            Thread.detachNewThread { self.serve(c, index: index) }
        }
    }

    private func readExact(_ fd: Int32, _ n: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: n)
        var off = 0
        while off < n {
            let r = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + off, n - off) }
            if r <= 0 { return nil }
            off += r
        }
        return Data(buf)
    }

    private func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < data.count {
                let w = write(fd, raw.baseAddress! + off, data.count - off)
                if w <= 0 { return }
                off += w
            }
        }
    }

    private func frame(_ json: [String: Any]) -> Data {
        let body = try! JSONSerialization.data(withJSONObject: json)
        var len = UInt32(body.count).bigEndian
        return Data(bytes: &len, count: 4) + body
    }

    private func readFrame(_ fd: Int32) -> [String: Any]? {
        guard let lenData = readExact(fd, 4) else { return nil }
        let n = Int(lenData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian })
        guard let body = readExact(fd, n) else { return nil }
        return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    }

    /// The server half of auth.go's handshake.
    private func handshake(_ fd: Int32) -> Bool {
        func read(_ op: String) -> [String: Any]? {
            guard let obj = readFrame(fd), obj["op"] as? String == op else { return nil }
            lock.lock(); _handshakeOps.append(op); lock.unlock()
            return obj["args"] as? [String: Any]
        }
        guard let clientNonce = (read("hello")?["nonce"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return false }
        let serverNonce = Data(repeating: 0xC3, count: 32)
        func proof(_ label: String) -> Data {
            BridgeClient.handshakeProof(secret: secret, label: label, port: port,
                                        clientNonce: clientNonce, serverNonce: serverNonce)
        }
        writeAll(fd, frame(["id": 1, "ok": true, "result": [
            "nonce": serverNonce.base64EncodedString(),
            "proof": proof(BridgeClient.serverProofLabel).base64EncodedString()]]))
        guard let sent = (read("auth")?["proof"] as? String).flatMap({ Data(base64Encoded: $0) }),
              sent == proof(BridgeClient.clientProofLabel) else { return false }
        writeAll(fd, frame(["id": 2, "ok": true]))
        return true
    }

    private func serve(_ fd: Int32, index: Int) {
        defer { close(fd) }
        guard handshake(fd) else { return }
        while true {
            guard let lenData = readExact(fd, 4) else { return }
            let n = Int(lenData.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian })
            guard let body = readExact(fd, n),
                  let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let op = obj["op"] as? String else { return }
            let id = (obj["id"] as? NSNumber)?.uint64Value ?? 0
            let req = Request(op: op, args: obj["args"] as? [String: Any] ?? [:], id: id, connection: index)
            lock.lock(); _requests.append(req); lock.unlock()
            switch handler(req) {
            case .ok(let result, let gen):
                var j: [String: Any] = ["id": id, "ok": true, "result": result ?? NSNull()]
                if let gen { j["gen"] = gen }
                writeAll(fd, frame(j))
            case .err(let e, let gen):
                var j: [String: Any] = ["id": id, "ok": false, "error": e]
                if let gen { j["gen"] = gen }
                writeAll(fd, frame(j))
            case .wrongID(let result):
                writeAll(fd, frame(["id": id &+ 1000, "ok": true, "result": result ?? NSNull()]))
            case .raw(let d):
                writeAll(fd, d)
            case .drop:
                return
            }
        }
    }
}

private func item(id: UInt64 = 2, name: String = "a.txt", isDir: Bool = false, size: Int64 = 3) -> [String: Any] {
    ["id": id, "parentId": 1, "name": name, "isDir": isDir, "size": size, "mode": 0o644,
     "modTime": 1_700_000_000, "uid": 501, "gid": 20]
}

// MARK: - Tests

final class BridgeClientTests: XCTestCase {

    private var server: FakeBridge!
    private var client: BridgeClient!

    override func setUpWithError() throws {
        server = try FakeBridge()
        client = BridgeClient(address: ("127.0.0.1", server.port), secret: FakeBridge.secret)
    }
    override func tearDown() {
        client.closeAll()
        server.stop()
    }

    // MARK: Handshake

    func testEveryConnectionAuthenticatesBeforeItsFirstOperation() throws {
        try client.sync()
        try client.sync()
        XCTAssertEqual(server.handshakeOps, ["hello", "auth"], "one handshake for the one pooled socket")
        XCTAssertEqual(server.requests.map(\.op), ["sync", "sync"])
    }

    /// Something else listening where the bridge was gets a nonce and nothing
    /// more: no proof of ours, and no operation.
    func testAnImpostorServerGetsNeitherAProofNorAnOperation() {
        server.secret = Data(repeating: 0x01, count: 32)
        XCTAssertThrowsError(try client.sync()) { error in
            XCTAssertEqual((error as? BridgeError)?.errno, 57)
        }
        XCTAssertEqual(server.handshakeOps, ["hello"])
        XCTAssertTrue(server.requests.isEmpty)
    }

    /// The same vector TestHandshakeProofVector pins in auth_test.go.
    func testHandshakeProofMatchesTheServer() {
        let proof = BridgeClient.handshakeProof(
            secret: Data(repeating: 0x11, count: 32), label: BridgeClient.serverProofLabel, port: 0x1234,
            clientNonce: Data(repeating: 0x22, count: 32), serverNonce: Data(repeating: 0x33, count: 32))
        XCTAssertEqual(proof.map { String(format: "%02x", $0) }.joined(), "a94f846da7b6a26a895829a719017ea6a796c2ef3bd1aa91f4ad42aa8c314866")
    }

    func testParseSecretTakesExactlyThirtyTwoBytesOfHex() {
        XCTAssertEqual(BridgeClient.parseSecret(String(repeating: "5a", count: 32) + "\n"), FakeBridge.secret)
        for bad in ["", "5a", String(repeating: "5a", count: 33), String(repeating: "zz", count: 32)] {
            XCTAssertNil(BridgeClient.parseSecret(bad), bad)
        }
    }

    // MARK: Publication

    func testPublishingTheBridgeWritesAPrivateSecretBesideTheAddressAndRemovesBoth() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("bridge-publication-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let address = dir.appendingPathComponent(BridgeAddrPublication.fileName)
        let key = dir.appendingPathComponent(BridgeAddrPublication.keyFileName)

        try BridgeAddrPublication.publish(address: "127.0.0.1:5", secret: "aa", in: dir)
        XCTAssertEqual(try String(contentsOf: address, encoding: .utf8), "127.0.0.1:5")
        XCTAssertEqual(try String(contentsOf: key, encoding: .utf8), "aa")
        XCTAssertEqual(try fm.attributesOfItem(atPath: key.path)[.posixPermissions] as? Int, 0o600)

        BridgeAddrPublication.remove(from: dir)
        XCTAssertFalse(fm.fileExists(atPath: address.path))
        XCTAssertFalse(fm.fileExists(atPath: key.path))

        XCTAssertThrowsError(try BridgeAddrPublication.publish(address: "127.0.0.1:5", secret: "", in: dir))
        XCTAssertFalse(fm.fileExists(atPath: address.path), "no address without a secret")
    }

    // MARK: Address + error values

    func testParseAddressForms() throws {
        XCTAssertEqual(try XCTUnwrap(BridgeClient.parseAddress("127.0.0.1:53991")).port, 53991)
        XCTAssertEqual(try XCTUnwrap(BridgeClient.parseAddress("127.0.0.1:53991")).host, "127.0.0.1")
        let v6 = try XCTUnwrap(BridgeClient.parseAddress("[::1]:80"))
        XCTAssertEqual(v6.host, "::1")
        XCTAssertEqual(v6.port, 80)
        XCTAssertEqual(try XCTUnwrap(BridgeClient.parseAddress(":9000")).host, "127.0.0.1", "an empty host defaults to loopback")
        XCTAssertNil(BridgeClient.parseAddress("nonsense"))
        XCTAssertNil(BridgeClient.parseAddress("host:notaport"))
        XCTAssertNil(BridgeClient.parseAddress("host:99999"))
    }

    /// A close of a written file may wait for its upload (the bridge waits up to 12s), so it
    /// gets a longer bound than the rest; it must still sit under FSKit's ~20s so the bridge
    /// answers first, and every other operation keeps the short bound.
    func testCloseGetsALongerRoundTripBoundThanOtherOperations() {
        let close = BridgeClient.requestTimeoutSeconds(for: "close")
        XCTAssertGreaterThan(close, 12, "the bridge's own wait for an upload is 12s")
        XCTAssertLessThan(close, 20, "FSKit fails a volume operation after about 20s")
        // A listing or a lookup can wait on the backend's listing of a directory, so it gets
        // 14s (still under the module's 15s metadata reply budget); the rest keep 10s.
        for op in ["lookup", "readdir"] {
            XCTAssertEqual(BridgeClient.requestTimeoutSeconds(for: op), 14, op)
        }
        for op in ["getattr", "read", "write", "open", "sync"] {
            XCTAssertEqual(BridgeClient.requestTimeoutSeconds(for: op), 10, op)
        }
    }

    func testBridgeErrorClassificationAndMessages() {
        XCTAssertTrue(BridgeError.io.isTransport)
        XCTAssertTrue(BridgeError.notConnected.isTransport)
        XCTAssertFalse(BridgeError(2).isTransport, "ENOENT is an answer, not a broken connection")
        XCTAssertTrue(BridgeError.bridgeUnreachable("x").isTransport)
        XCTAssertTrue(BridgeError.notConnected.errorDescription!.contains("isn't running"))
        XCTAssertTrue(BridgeError.bridgeUnreachable("127.0.0.1:1 — refused").errorDescription!.contains("refused"))
        XCTAssertTrue(BridgeError.io.errorDescription!.contains("Lost the connection"))
        XCTAssertTrue(BridgeError(5, detail: "d").errorDescription!.contains("(d)"))
        let generic = BridgeError(13, detail: "perm").errorDescription!
        XCTAssertTrue(generic.contains("13"))
        XCTAssertTrue(generic.contains("perm"))
        XCTAssertTrue(BridgeError(2).errorDescription!.contains("No such file"))
    }

    // MARK: Operations

    func testActivateAndStatfsDecode() throws {
        server.handler = { req in
            switch req.op {
            case "activate": return .ok(item(id: 1, name: "", isDir: true, size: 0))
            case "statfs": return .ok(["totalBytes": 1000, "freeBytes": 400, "usedBytes": 600])
            default: return .err(22)
            }
        }
        let root = try client.activate()
        XCTAssertEqual(root.id, 1)
        XCTAssertTrue(root.isDir)
        let fs = try client.statfs()
        XCTAssertEqual(fs.totalBytes, 1000)
        XCTAssertEqual(fs.freeBytes, 400)
        XCTAssertEqual(fs.usedBytes, 600)
    }

    func testLookupGetattrSetattrCreateArgumentShapes() throws {
        server.handler = { _ in .ok(item()) }
        let a = try client.lookup(dirID: 1, name: "a.txt")
        XCTAssertEqual(a.name, "a.txt")
        XCTAssertEqual(a.modTime, 1_700_000_000)
        XCTAssertEqual(a.uid, 501)
        _ = try client.getattr(itemID: 2)
        _ = try client.setattr(itemID: 2, size: 10, modTime: 99)
        _ = try client.setattr(itemID: 2, size: nil, modTime: nil)
        _ = try client.create(dirID: 1, name: "new", isDir: true)

        let r = server.requests
        XCTAssertEqual(r.map(\.op), ["lookup", "getattr", "setattr", "setattr", "create"])
        XCTAssertEqual(r[0].args["dirId"] as? Int, 1)
        XCTAssertEqual(r[0].args["name"] as? String, "a.txt")
        XCTAssertEqual(r[1].args["itemId"] as? Int, 2)
        XCTAssertEqual(r[2].args["size"] as? Int, 10)
        XCTAssertEqual(r[2].args["modTime"] as? Int, 99)
        XCTAssertNil(r[3].args["size"], "nil attributes are omitted, not sent as null")
        XCTAssertNil(r[3].args["modTime"])
        XCTAssertEqual(r[4].args["isDir"] as? Bool, true)
        XCTAssertEqual(r.map(\.id), [1, 2, 3, 4, 5], "request ids count up on one connection")
        XCTAssertEqual(server.connectionCount, 1)
    }

    func testReaddirRemoveRenameOpenCloseSyncReclaimDeactivate() throws {
        server.handler = { req in
            req.op == "readdir"
                ? .ok([["item": item(id: 5, name: "x"), "cookie": 1], ["item": item(id: 6, name: "y"), "cookie": 2]])
                : .ok(nil)
        }
        let entries = try client.readdir(dirID: 1)
        XCTAssertEqual(entries.map(\.item.name), ["x", "y"])
        XCTAssertEqual(entries.map(\.cookie), [1, 2])
        try client.remove(itemID: 5)
        try client.rename(srcDirID: 1, srcName: "a", dstDirID: 2, dstName: "b")
        try client.open(itemID: 5, write: true)
        try client.close(itemID: 5)
        try client.sync()
        client.reclaim(itemID: 5)
        client.deactivate()
        let r = server.requests
        XCTAssertEqual(r.map(\.op), ["readdir", "remove", "rename", "open", "close", "sync", "reclaim", "deactivate"])
        XCTAssertEqual(r[2].args["srcName"] as? String, "a")
        XCTAssertEqual(r[2].args["dstDirId"] as? Int, 2)
        XCTAssertEqual(r[3].args["write"] as? Bool, true)
    }

    func testBestEffortOpsSwallowButDoNotCrashOnFailure() {
        server.handler = { _ in .err(5) }
        client.reclaim(itemID: 9)
        client.deactivate()
        XCTAssertEqual(server.requests.map(\.op), ["reclaim", "deactivate"])
    }

    // MARK: Read / write guards

    func testReadDecodesBase64AndEmptyIsGenuineEOF() throws {
        server.handler = { req in
            let length = req.args["length"] as? Int ?? 0
            return length == 0 ? .ok("") : .ok(Data("hello".utf8).base64EncodedString())
        }
        XCTAssertEqual(try client.read(itemID: 2, offset: 0, length: 5), Data("hello".utf8))
        XCTAssertEqual(try client.read(itemID: 2, offset: 100, length: 0), Data(), "an empty string is EOF, not an error")
        XCTAssertEqual(server.requests[0].args["offset"] as? Int, 0)
        XCTAssertEqual(server.requests[0].args["length"] as? Int, 5)
    }

    func testMalformedReadReplyFailsInsteadOfTruncating() {
        server.handler = { req in
            (req.args["offset"] as? Int) == 1 ? .ok(42) : .ok("!!!not base64!!!")
        }
        for offset in [Int64(0), 1] {
            XCTAssertThrowsError(try client.read(itemID: 2, offset: offset, length: 4)) { error in
                XCTAssertEqual((error as? BridgeError)?.errno, EIO)
            }
        }
    }

    func testWriteSendsBase64AndReturnsCount() throws {
        server.handler = { _ in .ok(5) }
        XCTAssertEqual(try client.write(itemID: 2, offset: 10, data: Data("hello".utf8)), 5)
        let args = server.requests[0].args
        XCTAssertEqual(args["data"] as? String, Data("hello".utf8).base64EncodedString())
        XCTAssertEqual(args["offset"] as? Int, 10)
    }

    func testWriteWithoutByteCountFailsInsteadOfClaimingZero() {
        server.handler = { _ in .ok("oops") }
        XCTAssertThrowsError(try client.write(itemID: 2, offset: 0, data: Data([1]))) { error in
            XCTAssertEqual((error as? BridgeError)?.errno, EIO)
        }
    }

    // MARK: Error replies vs transport faults

    func testErrorReplyIsNotTransportAndKeepsTheSocket() {
        server.handler = { req in req.op == "lookup" ? .err(Int(ENOENT)) : .ok(item()) }
        for _ in 0..<3 {
            XCTAssertThrowsError(try client.lookup(dirID: 1, name: "missing")) { error in
                let e = error as? BridgeError
                XCTAssertEqual(e?.errno, ENOENT)
                XCTAssertEqual(e?.isTransport, false)
            }
        }
        XCTAssertNoThrow(try client.getattr(itemID: 2))
        XCTAssertEqual(server.connectionCount, 1, "an ENOENT must not force a reconnect")
    }

    func testErrorReplyWithoutErrnoDefaultsToEIO() {
        server.handler = { req in .raw(self.rawFrame(["id": req.id, "ok": false])) }
        XCTAssertThrowsError(try client.sync()) { XCTAssertEqual(($0 as? BridgeError)?.errno, EIO) }
    }

    func testDroppedConnectionRetriesOnceOnAFreshSocket() throws {
        server.handler = { req in
            // The first connection's first request dies; the retry (connection #2) succeeds.
            req.connection == 1 ? .drop : .ok(item())
        }
        let it = try client.getattr(itemID: 2)
        XCTAssertEqual(it.id, 2)
        XCTAssertEqual(server.connectionCount, 2)
        XCTAssertEqual(server.requests.map(\.connection), [1, 2])
        // The replacement is pooled and reused.
        _ = try client.getattr(itemID: 2)
        XCTAssertEqual(server.connectionCount, 2)
    }

    func testPersistentTransportFailureThrowsAfterOneRetry() {
        server.handler = { _ in .drop }
        XCTAssertThrowsError(try client.getattr(itemID: 2)) { error in
            XCTAssertTrue((error as? BridgeError)?.isTransport ?? false)
        }
        XCTAssertEqual(server.requests.count, 2, "exactly one retry, no recursion")
        // The pool recovers once the server behaves again.
        server.handler = { _ in .ok(item()) }
        XCTAssertNoThrow(try client.getattr(itemID: 2))
    }

    func testMismatchedReplyIdIsTreatedAsDesyncAndRetried() throws {
        server.handler = { req in req.connection == 1 ? .wrongID(item()) : .ok(item(id: 7)) }
        XCTAssertEqual(try client.getattr(itemID: 7).id, 7)
        XCTAssertEqual(server.connectionCount, 2, "a desynchronised stream is dropped, not reused")
    }

    func testGarbageFramesAreTransportErrors() {
        // Zero-length frame, oversized length, and non-object JSON.
        for bad in [Data([0, 0, 0, 0]), Data([0x7F, 0xFF, 0xFF, 0xFF]),
                    { var l = UInt32(2).bigEndian; return Data(bytes: &l, count: 4) + Data("[]".utf8) }()] {
            server.handler = { _ in .raw(bad) }
            XCTAssertThrowsError(try client.sync()) { error in
                XCTAssertTrue((error as? BridgeError)?.isTransport ?? false)
            }
        }
    }

    func testUnreachableBridgeReportsENOTCONNWithAddress() throws {
        let dead = try FakeBridge()
        let port = dead.port
        dead.stop()
        let c = BridgeClient(address: ("127.0.0.1", port), secret: FakeBridge.secret)
        XCTAssertThrowsError(try c.statfs()) { error in
            let e = error as? BridgeError
            XCTAssertEqual(e?.errno, 57)
            XCTAssertEqual(e?.isTransport, true)
            XCTAssertTrue(e?.errorDescription?.contains("127.0.0.1") ?? false)
        }
        // A failed connect must hand its pool slot back: more attempts than slots still fail fast.
        for _ in 0..<12 { XCTAssertThrowsError(try c.statfs()) }
    }

    // MARK: Generation + pool

    func testGenerationStampRidesOnSuccessAndErrorReplies() throws {
        XCTAssertEqual(client.remoteSetGeneration, 0)
        server.handler = { req in req.op == "statfs" ? .ok(["totalBytes": 1, "freeBytes": 1, "usedBytes": 0], gen: 7) : .err(2, gen: 9) }
        _ = try client.statfs()
        XCTAssertEqual(client.remoteSetGeneration, 7)
        XCTAssertThrowsError(try client.getattr(itemID: 1))
        XCTAssertEqual(client.remoteSetGeneration, 9, "a stale-id failure still teaches the client the remote set moved")
    }

    func testCloseAllThenReuseReconnects() throws {
        server.handler = { _ in .ok(item()) }
        _ = try client.getattr(itemID: 1)
        client.closeAll()
        client.closeAll()
        _ = try client.getattr(itemID: 1)
        XCTAssertEqual(server.connectionCount, 2)
    }

    func testConcurrentCallsShareABoundedPool() {
        server.handler = { req in .ok(item(id: UInt64(req.args["itemId"] as? Int ?? 0))) }
        let results = LockedBox<[UInt64]>([])
        DispatchQueue.concurrentPerform(iterations: 40) { i in
            if let it = try? self.client.getattr(itemID: UInt64(i + 100)) {
                results.mutate { $0.append(it.id) }
            }
        }
        XCTAssertEqual(Set(results.value), Set((100..<140).map(UInt64.init)), "every reply paired with its own request")
        XCTAssertLessThanOrEqual(server.connectionCount, 8, "the pool is bounded")
    }

    // helper available to handlers
    fileprivate func rawFrame(_ json: [String: Any]) -> Data {
        let body = try! JSONSerialization.data(withJSONObject: json)
        var len = UInt32(body.count).bigEndian
        return Data(bytes: &len, count: 4) + body
    }
}

// MARK: - Items across a bridge restart

private final class TestItem: BridgeTracked {
    var bridgeID: UInt64
    var isDir: Bool
    var bridgeParent: TestItem?
    var bridgeName: String?
    var hasUnsavedWrites = false
    init(_ info: BridgeItem) { bridgeID = info.id; isDir = info.isDir }
    func update(_ info: BridgeItem) { isDir = info.isDir }
}

/// The table that carries the volume's items from one bridge to the next,
/// against a fake that refuses ids the way a real new bridge does.
final class BridgeItemTableTests: XCTestCase {

    private static func id(_ bridge: UInt64, _ n: UInt64) -> UInt64 { bridge << 32 | n }

    private var server: FakeBridge!
    private var client: BridgeClient!
    private var table: BridgeItemTable<TestItem>!
    private var root: TestItem!
    /// The bridge now running, and what it holds: "parent id/name" -> (n, isDir).
    private var bridge: UInt64 = 1
    private var tree: [String: (n: UInt64, isDir: Bool)] = [:]

    override func setUpWithError() throws {
        server = try FakeBridge()
        client = BridgeClient(address: ("127.0.0.1", server.port), secret: FakeBridge.secret)
        bridge = 1
        tree = ["2/docs": (3, true), "3/a.txt": (4, false), "3/b.txt": (5, false)]
        server.handler = { [unowned self] request in self.answer(request) }
        root = TestItem(try Self.decode(Self.json(id: 2, name: "/", isDir: true)))
        table = BridgeItemTable(root: root) { [unowned self] in try self.client.lookup(dirID: $0, name: $1) }
    }

    override func tearDown() {
        client.closeAll()
        server.stop()
    }

    private static func json(id: UInt64, name: String, isDir: Bool) -> [String: Any] {
        ["id": id, "parentId": 2, "name": name, "isDir": isDir, "size": 0, "mode": 0o644,
         "modTime": 0, "uid": 501, "gid": 20]
    }

    private static func decode(_ json: [String: Any]) throws -> BridgeItem {
        try JSONDecoder().decode(BridgeItem.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func answer(_ request: FakeBridge.Request) -> FakeBridge.Reply {
        var ids: [String: UInt64] = [:]
        for key in ["itemId", "dirId", "srcDirId", "dstDirId"] {
            guard let value = (request.args[key] as? NSNumber)?.uint64Value else { continue }
            if value != 2, value >> 32 != bridge { return .err(Int(ESTALE)) }
            ids[key] = value
        }
        guard request.op == "lookup", let dir = ids["dirId"], let name = request.args["name"] as? String else {
            return .ok(nil)
        }
        let parent = dir == 2 ? 2 : dir & 0xffff_ffff
        guard let found = tree["\(parent)/\(name)"] else { return .err(Int(ENOENT)) }
        return .ok(Self.json(id: Self.id(bridge, found.n), name: name, isDir: found.isDir))
    }

    private func look(_ name: String, in parent: TestItem) throws -> TestItem {
        let info = try table.perform(parent) { try client.lookup(dirID: $0, name: name) }
        return table.item(for: info, named: name, in: parent, make: TestItem.init)
    }

    /// Restart, with the new bridge numbering everything differently: the old
    /// number of a.txt now belongs to b.txt.
    private func restartSwappingNumbers() {
        bridge = 2
        tree = ["2/docs": (3, true), "3/a.txt": (5, false), "3/b.txt": (4, false)]
    }

    private func removedIDs() -> [UInt64] {
        server.requests.filter { $0.op == "remove" }.compactMap { ($0.args["itemId"] as? NSNumber)?.uint64Value }
    }

    func testAnOldItemIsFoundAgainByItsNameThroughItsParents() throws {
        let docs = try look("docs", in: root)
        let a = try look("a.txt", in: docs)
        restartSwappingNumbers()

        try table.perform(a) { try client.remove(itemID: $0) }

        XCTAssertEqual(a.bridgeID, Self.id(2, 5), "a.txt under the new bridge's number for a.txt")
        XCTAssertEqual(docs.bridgeID, Self.id(2, 3), "its folder was found again first")
        XCTAssertEqual(removedIDs(), [Self.id(1, 4), Self.id(2, 5)], "refused once, then run on the right item")
        XCTAssertTrue(table.item(id: Self.id(2, 5)) === a)
        XCTAssertNil(table.item(id: Self.id(1, 4)))
    }

    func testAnItemBeingWrittenIsNeverCarriedOver() throws {
        let docs = try look("docs", in: root)
        let a = try look("a.txt", in: docs)
        a.hasUnsavedWrites = true
        restartSwappingNumbers()

        XCTAssertThrowsError(try table.perform(a) { try client.write(itemID: $0, offset: 3, data: Data("x".utf8)) }) {
            XCTAssertEqual(($0 as? BridgeError)?.errno, ESTALE)
        }
        XCTAssertEqual(a.bridgeID, Self.id(1, 4))
        let again = try look("a.txt", in: docs)
        XCTAssertFalse(again === a, "a new lookup does not carry the unsaved item over either")
        XCTAssertEqual(a.bridgeID, Self.id(1, 4))
    }

    func testARemovedOrReplacedItemIsNotFoundAgain() throws {
        let docs = try look("docs", in: root)
        let removed = try look("a.txt", in: docs)
        table.forgetPlace(of: removed)
        let replaced = try look("b.txt", in: docs)
        restartSwappingNumbers()
        tree["3/b.txt"] = (4, true)   // now a folder of that name

        for item in [removed, replaced] {
            XCTAssertThrowsError(try table.perform(item) { try client.remove(itemID: $0) })
        }
        XCTAssertEqual(removedIDs(), [Self.id(1, 4), Self.id(1, 5)], "each was refused and never retried")
        XCTAssertFalse(try look("a.txt", in: docs) === removed)
    }

    func testAnItemGoneWhileTheAppWasDownReportsNotFound() throws {
        let docs = try look("docs", in: root)
        let a = try look("a.txt", in: docs)
        bridge = 2
        tree["3/a.txt"] = nil
        XCTAssertThrowsError(try table.perform(a) { try client.remove(itemID: $0) }) {
            XCTAssertEqual(($0 as? BridgeError)?.errno, ENOENT)
        }
    }

    func testALookupAfterARestartAnswersWithTheItemTheKernelHolds() throws {
        let docs = try look("docs", in: root)
        let a = try look("a.txt", in: docs)
        restartSwappingNumbers()
        XCTAssertTrue(try look("a.txt", in: docs) === a)
        XCTAssertEqual(a.bridgeID, Self.id(2, 5))
        XCTAssertFalse(try look("b.txt", in: docs) === a, "a's old number is b's new one")
    }

    func testSomethingJustCreatedIsNeverAnEarlierItem() throws {
        let docs = try look("docs", in: root)
        let old = try look("a.txt", in: docs)
        restartSwappingNumbers()
        let info = try Self.decode(Self.json(id: Self.id(2, 9), name: "a.txt", isDir: false))
        let created = table.newItem(for: info, named: "a.txt", in: docs, make: TestItem.init)
        XCTAssertFalse(created === old)
        XCTAssertNil(old.bridgeName)
    }

    func testAnOperationOnTwoFoldersFindsBothAgain() throws {
        let docs = try look("docs", in: root)
        restartSwappingNumbers()
        try table.perform(docs, root) {
            try client.rename(srcDirID: $0, srcName: "a.txt", dstDirID: $1, dstName: "z.txt")
        }
        XCTAssertEqual(docs.bridgeID, Self.id(2, 3))
    }
}
