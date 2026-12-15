//
//  RcloneRangeTransportTests.swift
//  EnterSpaceTests
//
//  The offline-download byte mover against a REAL rclone byte endpoint — the
//  hermetic harness's loopback server, which serves `/[remote:]/path` with
//  `http.ServeContent` exactly as the app's own RC server does — plus the
//  part-file bookkeeping that a resume depends on. The queue's state machine
//  is covered by OfflineDownloadQueueTests with a fake transport; this is the
//  production transport underneath it.
//

import XCTest
@testable import EnterSpace

final class RcloneRangeTransportTests: HermeticRCTestCase {

    private var folder = ""
    private var parts: URL!

    override func setUp() async throws {
        try await super.setUp()
        folder = harness.uniqueFolder(name)
        parts = harness.scratchDir.appendingPathComponent("parts-\(folder)", isDirectory: true)
    }

    private func bytes(_ count: Int) -> Data { Data((0..<count).map { UInt8($0 % 251) }) }

    func testTheEndpointFollowsTheQARoute() async throws {
        let resolved = await RcloneServeEndpoint.resolve(remote: "qa local", path: "/a b/c.txt")
        let address = try XCTUnwrap(resolved)
        XCTAssertEqual(address.url.scheme, "http")
        XCTAssertEqual(address.url.port, harness.rcURL.port)
        XCTAssertEqual(address.url.absoluteString.hasSuffix("/%5Bqa%20local:%5D/a%20b/c.txt"), true, address.url.absoluteString)
        XCTAssertNil(address.authorization, "the QA route never carries the keychain password")
    }

    func testWindowsAppendUntilTheShortLastOne() async throws {
        let payload = bytes(10_000)
        let url = harness.localDir.appendingPathComponent("\(folder)/blob.bin")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: url)
        let part = parts.appendingPathComponent("blob.part")
        let transport = RcloneRangeTransport()
        let progress = OrderRecorder()

        let first = try await transport.fetchWindow(remote: "qa_local", path: "\(folder)/blob.bin", offset: 0,
                                                    maxBytes: 4_096, appendingTo: part) { progress.append("\($0)") }
        XCTAssertEqual(first.bytesWritten, 4_096)
        XCTAssertEqual(first.totalBytes, 10_000)
        XCTAssertTrue(first.honoredRange)
        XCTAssertFalse(first.reachedEnd)
        XCTAssertNotNil(first.validator)
        XCTAssertEqual(progress.values.last, "4096")

        let second = try await transport.fetchWindow(remote: "qa_local", path: "/\(folder)/blob.bin", offset: 4_096,
                                                     maxBytes: 8_192, appendingTo: part) { _ in }
        XCTAssertEqual(second.bytesWritten, 10_000 - 4_096)
        XCTAssertTrue(second.reachedEnd, "a short window is the last")
        XCTAssertEqual(try Data(contentsOf: part), payload, "the windows reassemble the object byte for byte")

        let past = try await transport.fetchWindow(remote: "qa_local", path: "\(folder)/blob.bin", offset: 10_000,
                                                   maxBytes: 4_096, appendingTo: part) { _ in }
        XCTAssertEqual(past.bytesWritten, 0, "asking past the end adds nothing")
        XCTAssertTrue(past.reachedEnd, "…and means the object is already complete")
        XCTAssertTrue(past.honoredRange)
        XCTAssertEqual(try Data(contentsOf: part), payload, "…without touching the part file")
    }

    func testAMissingObjectIsAnHTTPError() async {
        do {
            _ = try await RcloneRangeTransport().fetchWindow(remote: "qa_local", path: "\(folder)/absent.bin", offset: 0,
                                                             maxBytes: 10, appendingTo: parts.appendingPathComponent("x.part")) { _ in }
            XCTFail("expected an error")
        } catch let error as OfflineTransportError {
            guard case .httpStatus(let code, _) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(code, 404)
            XCTAssertNotNil(error.errorDescription)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testAnUnreachableServerThrows() async throws {
        let dead = try XCTUnwrap(HermeticRclone.freeLoopbackPort())
        Rclone.qaRcUrlOverride = URL(string: "http://127.0.0.1:\(dead)/")
        do {
            _ = try await RcloneRangeTransport().fetchWindow(remote: "qa_local", path: "x", offset: 0, maxBytes: 10,
                                                             appendingTo: parts.appendingPathComponent("y.part")) { _ in }
            XCTFail("expected an error")
        } catch {}
    }

    func testCancellationSurfacesAsCancellation() async throws {
        try harness.writeLocal("\(folder)/c.bin", "abc")
        let task = Task {
            try await RcloneRangeTransport().fetchWindow(remote: "qa_local", path: "\(folder)/c.bin", offset: 0, maxBytes: 3,
                                                         appendingTo: self.parts.appendingPathComponent("c.part")) { _ in }
        }
        task.cancel()
        do {
            _ = try await task.value
            // A window may legitimately finish before the cancel lands.
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        }
    }

    // MARK: - Header parsing

    private func response(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "http://127.0.0.1/x")!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    func testTotalLengthAndValidator() {
        XCTAssertEqual(RcloneRangeTransport.totalLength(from: response(206, ["Content-Range": "bytes 0-9/100"])), 100)
        XCTAssertNil(RcloneRangeTransport.totalLength(from: response(206, ["Content-Range": "bytes 0-9/*"])))
        XCTAssertEqual(RcloneRangeTransport.totalLength(from: response(200, ["Content-Length": "42"])), 42)
        XCTAssertNil(RcloneRangeTransport.totalLength(from: response(206, [:])))
        XCTAssertEqual(RcloneRangeTransport.validator(from: response(200, ["ETag": "\"abc\"", "Last-Modified": "x"])), "\"abc\"")
        XCTAssertEqual(RcloneRangeTransport.validator(from: response(200, ["Last-Modified": "Wed"])), "Wed")
        XCTAssertNil(RcloneRangeTransport.validator(from: response(200, ["ETag": ""])))
    }

    func testErrorDescriptions() {
        for error in [OfflineTransportError.badURL("p"), .httpStatus(500, "p"), .noResponse("p"), .objectChanged("p")] {
            XCTAssertTrue(error.errorDescription?.contains("p") == true)
        }
    }

    // MARK: - Part files

    func testPartStoreTracksBytesSidecarsAndSweeps() throws {
        let store = OfflinePartStore(namespace: "theater", directory: parts)
        XCTAssertEqual(store.bytesOnDisk("a"), 0)
        XCTAssertNil(store.sidecar("a"))

        let src = try harness.writeLocal("src-\(folder)", "12345", in: harness.scratchDir)
        XCTAssertEqual(try RcloneRangeTransport.append(contentsOf: src, to: store.partURL("a")), 5)
        XCTAssertEqual(try RcloneRangeTransport.append(contentsOf: src, to: store.partURL("a")), 5)
        XCTAssertEqual(store.bytesOnDisk("a"), 10, "the file on disk is the truth")

        let meta = OfflinePartStore.Sidecar(remote: "r", path: "p", totalBytes: 10, validator: "v", resumable: true)
        store.writeSidecar(meta, for: "a")
        XCTAssertEqual(store.sidecar("a"), meta)

        try RcloneRangeTransport.append(contentsOf: src, to: store.partURL("b"))
        store.sweep(keeping: ["a"])
        XCTAssertEqual(store.bytesOnDisk("a"), 10)
        XCTAssertEqual(store.bytesOnDisk("b"), 0, "unclaimed debris is swept")

        store.discard("a")
        XCTAssertEqual(store.bytesOnDisk("a"), 0)
        XCTAssertNil(store.sidecar("a"))
        XCTAssertEqual(OfflinePartStore.defaultDirectory(namespace: "photos").lastPathComponent, "photos")
        XCTAssertEqual(OfflinePartStore.defaultDirectory(namespace: "photos").deletingLastPathComponent().lastPathComponent, ".parts")
    }

    func testAppendingFromAMissingSourceFails() {
        XCTAssertThrowsError(try RcloneRangeTransport.append(contentsOf: harness.scratchDir.appendingPathComponent("none-\(folder)"),
                                                             to: parts.appendingPathComponent("z.part")))
    }
}
