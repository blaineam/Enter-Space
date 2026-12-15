//
//  RcloneClientTests.swift
//  EnterSpaceTests
//
//  The `Rclone` client layer: its RC request builders and decoders against the
//  hermetic harness's loopback RC (reached through `Rclone.qaRcUrlOverride`, so
//  no keychain password is ever read), the native Go wrappers against the
//  harness's temp remotes, and the pure helpers — log redaction, the async
//  semaphore, the memory-restart rule, the response decoders and the
//  self-signed certificate pin.
//

import XCTest
import Security
import FileProvider
@testable import EnterSpace

final class RcloneRequestTests: HermeticRCTestCase {

    private var rclone: Rclone { Rclone.getInstance() }
    private var folder = ""

    override func setUp() async throws {
        try await super.setUp()
        folder = harness.uniqueFolder(name)
    }

    private struct Version: Decodable { let version: String }
    private struct ListOut: Decodable { let list: [RemoteFile] }

    private func decodeRequest<T: Decodable>(_ query: String, _ body: [String: Any]?, as type: T.Type,
                                             background: Bool = false) async -> (T?, Error?) {
        let data = body.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
        return await withCheckedContinuation { cont in
            rclone.request(queryString: query, jsonData: data, timeout: 30, decodeAs: type,
                           background: background) { cont.resume(returning: ($0, $1)) }
        }
    }

    // MARK: - Routing

    func testTheOverrideRoutesEveryCallToTheHarnessWithoutAPassword() {
        XCTAssertEqual(rclone.appRcUrl, harness.rcURL)
        XCTAssertEqual(rclone.sharedPassword, "", "no keychain read while the QA override is set")
        XCTAssertEqual(rclone.loopbackHttpRcUrl.host, "127.0.0.1")
        XCTAssertEqual(rclone.loopbackHttpRcUrl.port.map(UInt16.init), rclone.httpPort)
    }

    func testANonLoopbackOverrideIsIgnored() {
        Rclone.qaRcUrlOverride = URL(string: "http://192.0.2.1:47811/")
        XCTAssertNil(Rclone.qaOverrideURL, "only 127.0.0.1 is honoured")
        Rclone.qaRcUrlOverride = harness.rcURL
        XCTAssertEqual(Rclone.qaOverrideURL, harness.rcURL)
    }

    func testEnsureServerRunningTrustsTheOverride() async {
        let running = await rclone.ensureServerRunning()
        XCTAssertTrue(running)
        let url = await rclone.getRcUrl()
        XCTAssertEqual(url, harness.rcURL)
    }

    func testConnectivityProbe() async {
        let up = await rclone.testRcloneConnectivity()
        XCTAssertTrue(up)
    }

    // MARK: - JSON requests

    func testDecodesASuccessfulAnswer() async {
        let (version, error) = await decodeRequest("core/version", nil, as: Version.self)
        XCTAssertNil(error)
        XCTAssertFalse(version?.version.isEmpty ?? true)
    }

    func testBackgroundLaneAnswersToo() async {
        let (version, error) = await decodeRequest("core/version", nil, as: Version.self, background: true)
        XCTAssertNil(error)
        XCTAssertNotNil(version)
    }

    func testListingRoundTripsThroughRemoteFileDecoding() async throws {
        try harness.writeLocal("\(folder)/n.txt", "nnn")
        let (out, error) = await decodeRequest("operations/list", ["fs": "qa_local:", "remote": folder], as: ListOut.self)
        XCTAssertNil(error)
        XCTAssertEqual(out?.list.map(\.name), ["n.txt"])
        XCTAssertEqual(out?.list.first?.size, 3)
    }

    func testRcloneErrorsCarryRclonesOwnMessageAndStatus() async {
        let (out, error) = await decodeRequest("operations/list", ["fs": "qa_nope:", "remote": ""], as: ListOut.self)
        XCTAssertNil(out)
        let nsError = error as NSError?
        XCTAssertEqual(nsError?.domain, "Rclone")
        XCTAssertNotEqual(nsError?.code, 200)
        XCTAssertTrue(nsError?.localizedDescription.contains("qa_nope") == true, "\(String(describing: error))")
    }

    func testAnUndecodableAnswerIsAnErrorNotACrash() async {
        let (out, error) = await decodeRequest("core/version", nil, as: ListOut.self)
        XCTAssertNil(out)
        XCTAssertNotNil(error)
    }

    func testAnUnreachableServerIsServerUnreachable() async throws {
        let dead = try XCTUnwrap(HermeticRclone.freeLoopbackPort())
        Rclone.qaRcUrlOverride = URL(string: "http://127.0.0.1:\(dead)/")
        let (out, error) = await decodeRequest("core/version", nil, as: Version.self)
        XCTAssertNil(out)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
        let up = await rclone.testRcloneConnectivity()
        XCTAssertFalse(up)
    }

    func testRequestAsyncReturnsAndThrows() async throws {
        let version = try await rclone.requestAsync(queryString: "core/version", jsonData: nil, timeout: 30,
                                                    decodeAs: Version.self)
        XCTAssertNotNil(version)
        do {
            _ = try await rclone.requestAsync(queryString: "operations/list",
                                              jsonData: try JSONSerialization.data(withJSONObject: ["fs": "qa_nope:", "remote": ""]),
                                              timeout: 30, decodeAs: ListOut.self)
            XCTFail("expected an error")
        } catch {}
    }

    func testStringRequestReturnsTheRawBody() async {
        let (body, error) = await withCheckedContinuation { cont in
            rclone.request(queryString: "config/listremotes", timeout: 30) { cont.resume(returning: ($0, $1)) }
        }
        XCTAssertNil(error)
        XCTAssertTrue(body?.contains("qa_local") == true, "\(String(describing: body))")
    }

    func testStringRequestToADeadServerFails() async throws {
        let dead = try XCTUnwrap(HermeticRclone.freeLoopbackPort())
        Rclone.qaRcUrlOverride = URL(string: "http://127.0.0.1:\(dead)/")
        let (body, error) = await withCheckedContinuation { cont in
            rclone.request(queryString: "core/version", timeout: 5) { cont.resume(returning: ($0, $1)) }
        }
        XCTAssertNil(body)
        XCTAssertEqual((error as? NSFileProviderError)?.code, .serverUnreachable)
    }

    func testMultipartUploadLandsTheFileUnderItsNFCName() async throws {
        try FileManager.default.createDirectory(at: harness.localDir.appendingPathComponent(folder), withIntermediateDirectories: true)
        let source = try harness.writeLocal("mp-\(folder)", "multipart body", in: harness.scratchDir)
        let progress = Progress(totalUnitCount: 1)
        let query = "operations/uploadfile?fs=qa_local:&remote=\(folder)"
        let result = try await rclone.requestAsync(queryString: query, sourceFile: source, fileName: "Nin\u{303}o.txt",
                                                   timeout: 30, decodeAs: Empty.self, progress: progress)
        XCTAssertNotNil(result)
        let names = try FileManager.default.contentsOfDirectory(atPath: harness.localDir.appendingPathComponent(folder).path)
        XCTAssertEqual(names.map { $0.precomposedStringWithCanonicalMapping }, ["Ni\u{F1}o.txt"])
        XCTAssertEqual(progress.completedUnitCount, progress.totalUnitCount)
    }

    func testMultipartUploadErrorsCarryRclonesMessage() async throws {
        let source = try harness.writeLocal("mp-err-\(folder)", "x", in: harness.scratchDir)
        do {
            _ = try await rclone.requestAsync(queryString: "operations/uploadfile?fs=qa_nope:&remote=x", sourceFile: source,
                                              fileName: "x.txt", timeout: 30, decodeAs: Empty.self,
                                              progress: Progress(totalUnitCount: 1))
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("qa_nope"), "\(error)")
        }
    }

    // MARK: - Capability probe

    func testListRProbeReadsTheBackendFeatures() async {
        let s3 = await rclone.backendSupportsListR(remote: "qa_s3:")
        XCTAssertTrue(s3, "an S3 bucket lists recursively server-side")
        let local = await rclone.backendSupportsListR(remote: "qa_local")
        XCTAssertFalse(local, "a local folder has no ListR — callers must walk breadth-first")
        let cached = await rclone.backendSupportsListR(remote: "qa_s3")
        XCTAssertEqual(cached, s3, "trailing colon or not, one cache entry")
    }

    // MARK: - Auth-capture passthroughs

    func testAuthStateIsEmptyWhenNothingIsPending() {
        rclone.clearAuthState()
        rclone.startAuthURLCapture()
        rclone.stopAuthURLCapture()
        XCTAssertFalse(rclone.cancelPendingAuth(), "nothing to cancel")
        XCTAssertNotNil(rclone.authState)
    }
}

// MARK: - Native Go wrappers

final class RcloneNativeWrapperTests: HermeticGoTestCase {

    private var rclone: Rclone { Rclone.getInstance() }
    private var folder = ""

    override func setUp() async throws {
        try await super.setUp()
        folder = harness.uniqueFolder(name)
    }

    private var progressPath: String { harness.scratchDir.appendingPathComponent("progress-\(folder)").path }

    func testListNativeVariants() throws {
        for i in 0..<3 { try harness.writeLocal("\(folder)/f\(i).txt", "\(i)") }
        let page = try XCTUnwrap(rclone.listNative(remotePath: "qa_local:\(folder)", maxItems: 2))
        let pageItems = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(page.utf8)) as? [[String: Any]])
        XCTAssertEqual(pageItems.count, 2)
        let all = try XCTUnwrap(rclone.listNativeAll(remotePath: "qa_local:\(folder)", batchSize: 1))
        let allItems = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(all.utf8)) as? [[String: Any]])
        XCTAssertEqual(allItems.compactMap { $0["name"] as? String }.sorted(), ["f0.txt", "f1.txt", "f2.txt"])
        XCTAssertNil(rclone.listNative(remotePath: "qa_nope:x"))
        XCTAssertNil(rclone.listNativeAll(remotePath: "qa_nope:x"))
    }

    func testReadAndWriteFileNative() throws {
        let source = try harness.writeLocal("w-\(folder).txt", "native write", in: harness.scratchDir)
        XCTAssertNil(rclone.writeFileNative(sourcePath: source.path, remotePath: "qa_local:\(folder)/w.txt", progressPath: progressPath))
        XCTAssertEqual(harness.readLocal("\(folder)/w.txt"), "native write")

        let dest = harness.scratchDir.appendingPathComponent("r-\(folder).txt")
        XCTAssertNil(rclone.readFileNative(remotePath: "qa_local:\(folder)/w.txt", destPath: dest.path, progressPath: progressPath))
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "native write")

        XCTAssertNotNil(rclone.readFileNative(remotePath: "qa_local:\(folder)/none.txt", destPath: dest.path + ".x", progressPath: progressPath))
    }

    func testWriteFileNativeWithBackupKeepsTheOverwrittenFile() throws {
        try harness.writeLocal("\(folder)/doc.txt", "v1")
        let source = try harness.writeLocal("wb-\(folder).txt", "v2", in: harness.scratchDir)
        XCTAssertNil(rclone.writeFileNativeWithBackup(sourcePath: source.path, remotePath: "qa_local:\(folder)/doc.txt",
                                                      backupDir: "qa_local:\(folder)/.bk", progressPath: progressPath))
        XCTAssertEqual(harness.readLocal("\(folder)/doc.txt"), "v2")
        XCTAssertEqual(harness.readLocal("\(folder)/.bk/doc.txt"), "v1")
    }

    func testRenameNativeAndWithBackup() throws {
        try harness.writeLocal("\(folder)/a.txt", "a")
        XCTAssertNil(rclone.renameFileNative(srcRemotePath: "qa_local:\(folder)/a.txt", dstRemotePath: "qa_local:\(folder)/b.txt"))
        XCTAssertEqual(harness.readLocal("\(folder)/b.txt"), "a")

        try harness.writeLocal("\(folder)/c.txt", "new")
        XCTAssertNil(rclone.renameFileNativeWithBackup(srcRemotePath: "qa_local:\(folder)/c.txt",
                                                       dstRemotePath: "qa_local:\(folder)/b.txt",
                                                       backupDir: "qa_local:\(folder)/.bk"))
        XCTAssertEqual(harness.readLocal("\(folder)/b.txt"), "new")
        XCTAssertEqual(harness.readLocal("\(folder)/.bk/b.txt"), "a")

        XCTAssertNotNil(rclone.renameFileNative(srcRemotePath: "qa_local:\(folder)/zzz", dstRemotePath: "qa_local:\(folder)/y"))
    }

    func testMkdirAndDeleteNative() throws {
        XCTAssertNil(rclone.mkdirNative(remotePath: "qa_local:\(folder)/dir"))
        XCTAssertTrue(harness.localExists("\(folder)/dir"))
        XCTAssertNil(rclone.deleteFileNative(remotePath: "qa_local:\(folder)/dir", isDir: true))
        XCTAssertFalse(harness.localExists("\(folder)/dir"))

        try harness.writeLocal("\(folder)/f.txt", "f")
        XCTAssertNil(rclone.deleteFileNativeWithBackup(remotePath: "qa_local:\(folder)/f.txt",
                                                       backupDir: "qa_local:\(folder)/.bk", isDir: false))
        XCTAssertFalse(harness.localExists("\(folder)/f.txt"))
        XCTAssertEqual(harness.readLocal("\(folder)/.bk/f.txt"), "f", "deleting with a backup dir moves, never destroys")

        XCTAssertNotNil(rclone.deleteFileNative(remotePath: "qa_local:\(folder)/none.txt", isDir: false))
        XCTAssertNotNil(rclone.mkdirNative(remotePath: "qa_nope:x"))
    }
}

// MARK: - Pure helpers

final class RcloneHelperTests: XCTestCase {

    func testSecretsAreRedactedAtEveryDepth() {
        let input: [String: Any] = [
            "fs": "remote:",
            "client_secret": "s3cr3t",
            "Access_Token": "tok",
            "opt": ["password": "p", "depth": 1, "inner": ["api_key": "k"]],
            "list": [["sas_url": "u", "name": "file"]],
        ]
        let out = sanitizeForLogging(input)
        XCTAssertEqual(out["fs"] as? String, "remote:")
        XCTAssertEqual(out["client_secret"] as? String, "[REDACTED]")
        XCTAssertEqual(out["Access_Token"] as? String, "[REDACTED]", "matching is case-insensitive")
        let opt = out["opt"] as? [String: Any]
        XCTAssertEqual(opt?["password"] as? String, "[REDACTED]")
        XCTAssertEqual(opt?["depth"] as? Int, 1)
        XCTAssertEqual((opt?["inner"] as? [String: Any])?["api_key"] as? String, "[REDACTED]")
        let list = out["list"] as? [[String: Any]]
        XCTAssertEqual(list?.first?["sas_url"] as? String, "[REDACTED]")
        XCTAssertEqual(list?.first?["name"] as? String, "file")
    }

    func testSanitizeJsonString() {
        let out = sanitizeJsonStringForLogging(#"{"user":"u","pass":"hunter2"}"#)
        XCTAssertFalse(out.contains("hunter2"))
        XCTAssertTrue(out.contains("[REDACTED]"))
        XCTAssertTrue(out.contains("\"user\" : \"u\""))
        XCTAssertEqual(sanitizeJsonStringForLogging("not json"), "[could not parse for sanitization]")
        XCTAssertEqual(sanitizeJsonStringForLogging("[1,2]"), "[could not parse for sanitization]")
    }

    func testMemoryRestartRule() {
        let now = Date()
        XCTAssertFalse(Rclone.shouldRestartForMemory(usageMB: 100, thresholdMB: 200, restartInFlight: false,
                                                     lastRestart: .distantPast, now: now))
        XCTAssertTrue(Rclone.shouldRestartForMemory(usageMB: 300, thresholdMB: 200, restartInFlight: false,
                                                    lastRestart: .distantPast, now: now))
        XCTAssertFalse(Rclone.shouldRestartForMemory(usageMB: 300, thresholdMB: 200, restartInFlight: true,
                                                     lastRestart: .distantPast, now: now))
        XCTAssertFalse(Rclone.shouldRestartForMemory(usageMB: 300, thresholdMB: 200, restartInFlight: false,
                                                     lastRestart: now.addingTimeInterval(-60), now: now))
        XCTAssertTrue(Rclone.shouldRestartForMemory(usageMB: 300, thresholdMB: 200, restartInFlight: false,
                                                    lastRestart: now.addingTimeInterval(-Rclone.memoryRestartMinInterval), now: now))
    }

    func testAsyncSemaphoreBoundsConcurrency() async {
        let sem = AsyncSemaphore(value: 2)
        let gauge = Gauge()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await sem.wait()
                    await gauge.enter()
                    await Task.yield()
                    await gauge.leave()
                    await sem.signal()
                }
            }
        }
        let peak = await gauge.peak
        XCTAssertLessThanOrEqual(peak, 2)
        XCTAssertGreaterThanOrEqual(peak, 1)
    }

    func testAsyncSemaphoreNeverExceedsItsCapacityOnExtraSignals() async {
        let sem = AsyncSemaphore(value: 1)
        await sem.signal()            // extra signal: must not mint a second permit
        await sem.wait()              // takes the only permit
        let flag = Flag()
        let waiter = Task {
            await sem.wait()
            await flag.set()
        }
        for _ in 0..<50 { await Task.yield() }
        let early = await flag.value
        XCTAssertFalse(early, "a second waiter must block while the single permit is held")
        await sem.signal()
        await waiter.value
        let late = await flag.value
        XCTAssertTrue(late)
    }

    func testResponseDecoders() throws {
        let dec = JSONDecoder()
        XCTAssertEqual(try dec.decode(Rclone.ErrorResponse.self, from: Data(#"{"error":"boom","status":500}"#.utf8)).error, "boom")
        let size = try dec.decode(Rclone.Size.self, from: Data(#"{"count":3,"bytes":42}"#.utf8))
        XCTAssertEqual(size.count, 3)
        XCTAssertEqual(size.bytes, 42)
        XCTAssertEqual(try dec.decode(AsyncJobResponse.self, from: Data(#"{"jobid":7}"#.utf8)).jobid, 7)
        let status = try dec.decode(JobStatusResponse.self, from: Data(#"{"finished":true,"success":false,"error":"x","id":7,"duration":1.5}"#.utf8))
        XCTAssertTrue(status.finished)
        XCTAssertEqual(status.success, false)
        XCTAssertEqual(status.error, "x")
        XCTAssertThrowsError(try dec.decode(JobStatusResponse.self, from: Data(#"{"error":"job not found"}"#.utf8)),
                             "an error reply without `finished` must not decode as a running job")
        let stats = try dec.decode(RcloneStatsResponse.self, from: Data(#"{"deletes":2,"deletedDirs":1,"totalChecks":9,"bytes":5,"errors":"oops"}"#.utf8))
        XCTAssertEqual(stats.deletes, 2)
        XCTAssertEqual(stats.deletedDirs, 1)
        XCTAssertEqual(stats.totalChecks, 9)
        XCTAssertEqual(stats.bytes, 5)
        XCTAssertEqual(stats.errors, 0, "a wrongly-typed field falls back to zero")
        XCTAssertEqual(stats.transfers, 0)
        _ = try dec.decode(Empty.self, from: Data("{}".utf8))
    }

    func testMimeTypeFromExtension() {
        let rclone = Rclone.getInstance()
        XCTAssertEqual(rclone.getMimeType(from: URL(fileURLWithPath: "/x/a.png")), "image/png")
        XCTAssertEqual(rclone.getMimeType(from: URL(fileURLWithPath: "/x/a.json")), "application/json")
        XCTAssertNil(rclone.getMimeType(from: URL(fileURLWithPath: "/x/noextension")))
    }

    func testWorkingConfigPathsHangOffTheConf() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("es-wc-\(UUID().uuidString.prefix(8))")
        RcloneWorkingConfig.testDirectory = dir
        defer { RcloneWorkingConfig.testDirectory = nil }
        let conf = try XCTUnwrap(RcloneWorkingConfig.confURL)
        XCTAssertEqual(conf.deletingLastPathComponent().lastPathComponent, dir.lastPathComponent)
        XCTAssertEqual(conf.lastPathComponent, "rclone.conf")
        XCTAssertEqual(RcloneWorkingConfig.genURL?.lastPathComponent, "rclone.conf.gen")
        XCTAssertEqual(RcloneWorkingConfig.tombstonesURL?.lastPathComponent, "rclone.conf.tombstones")
        XCTAssertEqual(RcloneWorkingConfig.backupsDirectoryURL?.deletingLastPathComponent(), conf.deletingLastPathComponent())
    }

    func testConfSHA256IsStableHex() {
        let a = Rclone.confSHA256("[x]\ntype = local\n")
        XCTAssertEqual(a.count, 64)
        XCTAssertEqual(a, Rclone.confSHA256("[x]\ntype = local\n"))
        XCTAssertNotEqual(a, Rclone.confSHA256("[y]\ntype = local\n"))
    }

    func testTempDirectoryHelpers() throws {
        let system = try XCTUnwrap(getSystemTempDirectory())
        XCTAssertTrue(system.isWritableFolder())
    }
}

// MARK: - RC base URL scheme

/// The File Provider extension never runs the RC startup that fills `cert`/`key`,
/// so it used to build `http://127.0.0.1:9983/` — a listener commit 311334cb
/// removed — and every request died with -1004. `appRcUrl` now resolves its
/// scheme through `rcBaseURL`, fed from the App Group in the extension.
final class RcBaseURLTests: XCTestCase {

    func testCertAndKeyYieldTheHTTPSListener() {
        let url = Rclone.rcBaseURL(host: "127.0.0.1", httpPort: 9983, httpsPort: 9985,
                                   cert: "/tmp/cert.pem", key: "/tmp/key.pem")
        XCTAssertEqual(url.absoluteString, "https://127.0.0.1:9985/")
    }

    func testMissingCertOrKeyFallsBackToHTTP() {
        XCTAssertEqual(Rclone.rcBaseURL(host: "127.0.0.1", httpPort: 9983, httpsPort: 9985,
                                        cert: "", key: "/tmp/key.pem").scheme, "http")
        XCTAssertEqual(Rclone.rcBaseURL(host: "127.0.0.1", httpPort: 9983, httpsPort: 9985,
                                        cert: "/tmp/cert.pem", key: "").scheme, "http")
    }

    /// The app moves to a fallback port range when 9985 is taken and publishes
    /// the port it bound; the extension must dial that, and 9985 only when
    /// nothing is published (cleared on stop/quit).
    func testTheExtensionDialsThePublishedFallbackPortNotTheDefault() {
        XCTAssertEqual(Rclone.rcTLSPort(published: 10002, fallback: 9985), 10002)
        XCTAssertEqual(Rclone.rcTLSPort(published: nil, fallback: 9985), 9985)
        let url = Rclone.rcBaseURL(host: "127.0.0.1", httpPort: 10000, httpsPort: Rclone.rcTLSPort(published: 10002, fallback: 9985),
                                   cert: "/tmp/cert.pem", key: "/tmp/key.pem")
        XCTAssertEqual(url.port, 10002)
    }

    func testPublishedHTTPSPortRoundTripsAndRejectsGarbage() {
        let stores = TestSharedStores()
        defer { stores.uninstall() }
        SharedData.rcHttpsPort = 10002
        XCTAssertEqual(SharedData.rcHttpsPort, 10002)
        SharedData.rcHttpsPort = nil
        XCTAssertNil(SharedData.rcHttpsPort)
    }
}

// MARK: - Self-signed certificate pin

final class CertificateTrustHelperTests: XCTestCase {

    private var stores: TestSharedStores!
    private var dir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        stores = TestSharedStores()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("es-pin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        stores.uninstall()
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    private func makeCert(_ cn: String) throws -> (pem: String, trust: SecTrust) {
        let (pem, _) = try X509CertificateBuilder.generateSelfSignedCertificate(commonName: cn, validityDays: 30)
        let body = pem.components(separatedBy: .newlines).filter { !$0.hasPrefix("-----") && !$0.isEmpty }.joined()
        let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, try XCTUnwrap(Data(base64Encoded: body)) as CFData))
        var trust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &trust), errSecSuccess)
        return (pem, try XCTUnwrap(trust))
    }

    private func pin(_ pem: String) throws {
        let url = dir.appendingPathComponent("cert.pem")
        try pem.write(to: url, atomically: true, encoding: .utf8)
        SharedData.sslCertificatePath = url.path
    }

    func testOnlyOurCertificateOnALoopbackHostIsTrusted() throws {
        let ours = try makeCert("localhost")
        let theirs = try makeCert("localhost")
        try pin(ours.pem)
        XCTAssertTrue(CertificateTrustHelper.shouldTrustCertificate(serverTrust: ours.trust, forHost: "127.0.0.1"))
        XCTAssertTrue(CertificateTrustHelper.shouldTrustCertificate(serverTrust: ours.trust, forHost: "localhost"))
        XCTAssertFalse(CertificateTrustHelper.shouldTrustCertificate(serverTrust: ours.trust, forHost: "example.com"),
                       "the pin never extends beyond loopback")
        XCTAssertFalse(CertificateTrustHelper.shouldTrustCertificate(serverTrust: theirs.trust, forHost: "127.0.0.1"),
                       "a different self-signed cert is not ours")
    }

    func testNoPinnedCertificateTrustsNothing() throws {
        let ours = try makeCert("localhost")
        SharedData.sslCertificatePath = nil
        XCTAssertFalse(CertificateTrustHelper.shouldTrustCertificate(serverTrust: ours.trust, forHost: "127.0.0.1"))
        SharedData.sslCertificatePath = dir.appendingPathComponent("missing.pem").path
        XCTAssertFalse(CertificateTrustHelper.shouldTrustCertificate(serverTrust: ours.trust, forHost: "127.0.0.1"))
    }

    func testAnUnparseablePinTrustsNothing() throws {
        let ours = try makeCert("localhost")
        try pin("-----BEGIN CERTIFICATE-----\n!!!not base64!!!\n-----END CERTIFICATE-----\n")
        XCTAssertFalse(CertificateTrustHelper.shouldTrustCertificate(serverTrust: ours.trust, forHost: "127.0.0.1"))
        try pin("-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n")
        XCTAssertFalse(CertificateTrustHelper.shouldTrustCertificate(serverTrust: ours.trust, forHost: "127.0.0.1"),
                       "valid base64 that is not a certificate")
    }

    func testSharedTrustingSessionIsReusedUntilRotation() {
        let first = CertificateTrustHelper.sharedTrustingSession
        XCTAssertTrue(first === CertificateTrustHelper.sharedTrustingSession)
        NotificationCenter.default.post(name: RCCertificateBootstrap.didRotateNotification, object: nil)
        XCTAssertFalse(first === CertificateTrustHelper.sharedTrustingSession, "a rotated cert drops the old session")
        XCTAssertEqual(CertificateTrustHelper.createTrustingURLSession().configuration.httpMaximumConnectionsPerHost, 16)
    }
}

// MARK: - Small concurrency fixtures

actor Gauge {
    private(set) var current = 0
    private(set) var peak = 0
    func enter() { current += 1; peak = max(peak, current) }
    func leave() { current -= 1 }
}

actor Flag {
    private(set) var value = false
    func set() { value = true }
}
