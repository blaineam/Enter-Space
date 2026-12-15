//
//  HermeticRclone.swift
//  EnterSpaceTests
//
//  ONE in-process rclone for the shared rclone client layer's tests, built
//  entirely out of throwaway parts:
//
//    * a temp root holding a temp rclone.conf whose remotes are `alias`es onto
//      temp directories (`qa_local`, `qa_other`), a `crypt` over a temp
//      directory (`qa_exact`: its names are ciphertext, so it compares names
//      BYTE for byte like an object store — a plain directory on APFS would
//      treat NFC and NFD spellings as one file), and an S3 client against an
//      `rclone serve s3` of a temp directory on loopback (`qa_s3`, the one
//      backend here with a native ListR; its buckets are the top-level
//      directories of `s3Dir`, and `s3Bucket` is created up front);
//    * the Go library's RC server, started in THIS process on an ephemeral
//      127.0.0.1 port, `--rc-no-auth`, with no HTTPS listener, no log file and
//      no temp-dir override (so it never rewrites HOME/TMPDIR);
//    * `Rclone.qaRcUrlOverride` pointed at it by each test class while it runs,
//      which also keeps every keychain read out of the request path.
//
//  The test host runs under the production identity, so the line that matters:
//  nothing here reads or writes the App Group rclone.conf, the keychain master
//  or iCloud KVS. The owner's config is never loaded into the Go library — the
//  harness's temp conf is the only config this process's rclone ever sees from
//  these tests. The server is stopped and the temp root deleted when the test
//  bundle finishes.
//
//  The production app's own RC listens on 9983–9985; the harness binds an
//  ephemeral port, so the two never meet even with Enter Space running.
//

import XCTest
import Darwin
import Rclone
@testable import EnterSpace

final class HermeticRclone: NSObject, XCTestObservation {

    /// Started on first use, stopped when the bundle finishes.
    static let shared: HermeticRclone = {
        let h = HermeticRclone()
        h.start()
        // XCTest requires observers be registered on the main thread; the first
        // use can be a cooperative-pool thread of an async test.
        if Thread.isMainThread {
            XCTestObservationCenter.shared.addTestObserver(h)
        } else {
            DispatchQueue.main.sync { XCTestObservationCenter.shared.addTestObserver(h) }
        }
        return h
    }()

    let root: URL
    let confURL: URL
    /// Backing directory of `qa_local:` — the ground truth tests read.
    let localDir: URL
    /// Backing directory of `qa_other:`.
    let otherDir: URL
    /// Backing directory of `qa_exact:` (ciphertext on disk).
    let exactDir: URL
    /// Backing directory of the `serve s3` behind `qa_s3:`; its top-level
    /// directories are the buckets.
    let s3Dir: URL
    /// The one bucket every `qa_s3` path starts with.
    let s3Bucket = "bkt"
    /// Scratch space for downloads and sources outside any remote.
    let scratchDir: URL
    private(set) var rcURL: URL!
    private(set) var startError: String?
    private var s3Port: UInt16 = 0
    private var exactPassword = ""

    private override init() {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("es-hermetic-rclone-\(UUID().uuidString.prefix(8))", isDirectory: true)
        // Resolve /var → /private/var once, so paths compare equal to what
        // rclone and FileManager hand back.
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = base.resolvingSymlinksInPath()
        confURL = root.appendingPathComponent("rclone.conf")
        localDir = root.appendingPathComponent("local", isDirectory: true)
        otherDir = root.appendingPathComponent("other", isDirectory: true)
        exactDir = root.appendingPathComponent("exact", isDirectory: true)
        s3Dir = root.appendingPathComponent("s3", isDirectory: true)
        scratchDir = root.appendingPathComponent("scratch", isDirectory: true)
        super.init()
    }

    /// The temp config. Kept as a constant so `DirectRcloneInterface` test
    /// instances can serve exactly the same bytes as the file on disk.
    lazy var configText: String = """
    [qa_local]
    type = alias
    remote = \(localDir.path)

    [qa_other]
    type = alias
    remote = \(otherDir.path)

    [qa_exact]
    type = crypt
    remote = \(exactDir.path)
    password = \(exactPassword)

    [qa_s3]
    type = s3
    provider = Other
    endpoint = http://127.0.0.1:\(s3Port)
    force_path_style = true

    """

    private func start() {
        let fm = FileManager.default
        for dir in [localDir, otherDir, exactDir, scratchDir, s3Dir.appendingPathComponent(s3Bucket, isDirectory: true)] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        guard Self.supportsRC else {
            // Config + directories only: the Go library's direct entry points
            // still work, the RC-backed tests skip (see `supportsRC`).
            do {
                try configText.write(to: confURL, atomically: true, encoding: .utf8)
            } catch {
                startError = "cannot write temp conf: \(error)"
                return
            }
            reloadConfig()
            return
        }
        guard let port = Self.freeLoopbackPort(), let s3 = Self.freeLoopbackPort(), port != s3 else {
            startError = "no free loopback port"
            return
        }
        s3Port = s3
        // Server first: once it runs, LoadConfig only (re)loads the file and
        // leaves the process environment alone (see LoadConfig in rclone.go).
        var err: NSError?
        RcloneStartRC("127.0.0.1:\(port)", "", "", "", "", "", "", "", "", "", "",
                      "[EnterSpaceTests]", "", "{}", &err)
        if let err {
            startError = "StartRC failed: \(err.localizedDescription)"
            return
        }
        rcURL = URL(string: "http://127.0.0.1:\(port)/")!

        do {
            // A crypt password must be obscured; ask rclone to do it.
            let obscured = try rcSync("core/obscure", ["clear": "qa-hunter2"])
            exactPassword = obscured["obscured"] as? String ?? ""
            guard !exactPassword.isEmpty else { throw NSError(domain: "HermeticRclone", code: 1) }
            // The S3 server is anonymous and loopback-only; the config can name
            // the port only once it is known.
            // `serve/start` loads the process's config file. Until the library is
            // pointed at the temp root it would open the default path, which is
            // the App Group rclone.conf (the owner's real config; an unsigned
            // test host is denied it and the Go side panics). Point it at an
            // empty temp conf first; the real conf is written right after.
            try Data().write(to: confURL)
            reloadConfig()
            _ = try rcSync("serve/start", ["type": "s3", "fs": s3Dir.path, "addr": "127.0.0.1:\(s3)"])
            try configText.write(to: confURL, atomically: true, encoding: .utf8)
        } catch {
            startError = "cannot prepare the hermetic remotes: \(error)"
            return
        }
        reloadConfig()
    }

    /// One blocking RC call, for `start()` only (the lazy initializer cannot
    /// be async). The server answers on its own threads, so waiting here is safe.
    private func rcSync(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        var request = URLRequest(url: rcURL.appendingPathComponent(method))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: params)
        request.timeoutInterval = 30
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome: (Data?, URLResponse?, Error?) = (nil, nil, nil)
        URLSession.shared.dataTask(with: request) { data, response, error in
            outcome = (data, response, error)
            done.signal()
        }.resume()
        done.wait()
        if let error = outcome.2 { throw error }
        let object = (outcome.0.flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] ?? [:]
        guard (outcome.1 as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "HermeticRclone", code: (outcome.1 as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "\(method): \(object["error"] ?? "?")"])
        }
        return object
    }

    /// (Re)load the temp conf into the Go library. Call after anything that
    /// may have loaded another config into this process.
    func reloadConfig() {
        var err: NSError?
        RcloneSetConfigPath(confURL.path, &err)
        RcloneLoadConfig(confURL.path, "", "{}", &err)
        if let err { startError = "LoadConfig failed: \(err.localizedDescription)" }
    }

    /// Put the temp conf back the way it started (a test that created or
    /// renamed remotes through rclone rewrote it) and reload it.
    func resetConfigFile() {
        try? configText.write(to: confURL, atomically: true, encoding: .utf8)
        reloadConfig()
    }

    /// Whether this platform's test host leaves an in-process RC server alone.
    /// The macOS host is kept off the production services (`isXCTestHost`); the
    /// iOS host starts its own RC server on 9983 and RESTARTS it during the run,
    /// and every `StartRC` stops whichever server came before — so the harness's
    /// server would vanish mid-suite. RC-backed tests therefore run on macOS and
    /// skip elsewhere; the direct Go entry points are tested on both.
    static let supportsRC: Bool = {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }()

    /// `requireRunning`, and the RC server must be this process's own.
    func requireRC() throws {
        try requireRunning()
        if !Self.supportsRC { throw XCTSkip("the hermetic RC server is macOS-only (the iOS test host restarts its own)") }
    }

    /// Skip (not fail) when the harness could not come up — e.g. a sandbox
    /// without the network-server entitlement.
    func requireRunning() throws {
        if let startError { throw XCTSkip("hermetic rclone unavailable: \(startError)") }
    }

    // MARK: - Per-test fixtures

    /// A fresh directory name under every remote, unique to one test.
    func uniqueFolder(_ hint: String = "t") -> String {
        "\(hint.filter { $0.isLetter || $0.isNumber })-\(UUID().uuidString.prefix(8))"
    }

    @discardableResult
    func writeLocal(_ relative: String, _ contents: String, in base: URL? = nil) throws -> URL {
        let url = (base ?? localDir).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    func readLocal(_ relative: String, in base: URL? = nil) -> String? {
        let url = (base ?? localDir).appendingPathComponent(relative)
        return (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
    }

    func localExists(_ relative: String, in base: URL? = nil) -> Bool {
        FileManager.default.fileExists(atPath: (base ?? localDir).appendingPathComponent(relative).path)
    }

    /// One RC call straight to the harness server, bypassing the app's request
    /// layer — for arranging state and for reading ground truth.
    func rc(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        var request = URLRequest(url: rcURL.appendingPathComponent(method))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: params)
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "HermeticRclone", code: (response as? HTTPURLResponse)?.statusCode ?? -1,
                          userInfo: [NSLocalizedDescriptionKey: "\(method): \(object["error"] ?? "?")"])
        }
        return object
    }

    /// Put a small object on a remote through rclone itself (needed for
    /// `qa_exact`, whose directory holds ciphertext).
    func put(_ fs: String, _ remote: String, _ contents: String) async throws {
        let src = scratchDir.appendingPathComponent("put-\(UUID().uuidString)")
        try Data(contents.utf8).write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        _ = try await rc("operations/copyfile", ["srcFs": scratchDir.path, "srcRemote": src.lastPathComponent,
                                                  "dstFs": fs, "dstRemote": remote])
    }

    /// `operations/list` names under `fs:remote` (non-recursive).
    func names(_ fs: String, _ remote: String) async throws -> [String] {
        let out = try await rc("operations/list", ["fs": fs, "remote": remote])
        return ((out["list"] as? [[String: Any]]) ?? []).compactMap { $0["Name"] as? String }.sorted()
    }

    // MARK: - Teardown

    func testBundleDidFinish(_ testBundle: Bundle) {
        var err: NSError?
        RcloneStopRC(&err)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Port

    /// Bind 127.0.0.1:0, read the port the kernel chose, release it.
    static func freeLoopbackPort() -> UInt16? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard named == 0 else { return nil }
        return UInt16(bigEndian: addr.sin_port)
    }
}

/// Base class for tests that talk to the harness through the app's own RC
/// request layer.
class HermeticRCTestCase: XCTestCase {
    var harness: HermeticRclone { HermeticRclone.shared }

    /// Tests whose name contains this need only the Go library's direct entry
    /// points (the File Provider extension's native lane), not the RC server,
    /// so they also run where the RC server cannot be pointed at the harness
    /// (the iOS test host). On iOS the host is the simulator, so the scratch
    /// files the native lane writes land in a disposable container.
    var nativeLaneTestNameMarker: String? { nil }

    override func setUp() async throws {
        try await super.setUp()
        if !HermeticRclone.supportsRC, let marker = nativeLaneTestNameMarker, name.contains(marker) {
            try harness.requireRunning()
            harness.reloadConfig()
            return
        }
        try harness.requireRC()
        harness.reloadConfig()
        Rclone.qaRcUrlOverride = harness.rcURL
    }

    override func tearDown() async throws {
        Rclone.qaRcUrlOverride = nil
        try await super.tearDown()
    }
}

/// Base class for tests that call the Go library's direct entry points against
/// the harness's temp remotes and need no RC server (so they run on every
/// platform).
class HermeticGoTestCase: XCTestCase {
    var harness: HermeticRclone { HermeticRclone.shared }

    override func setUp() async throws {
        try await super.setUp()
        try harness.requireRunning()
        harness.reloadConfig()
    }
}
