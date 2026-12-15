//
//  MediaServerManagerTests.swift
//  EnterSpaceTests
//
//  MediaServerSession's URL/path helpers, and MediaServerManager's session
//  lifecycle against the hermetic harness: a real `rclone serve http` of a
//  temp directory on a loopback port, reached with a random per-session base
//  URL (the "key" that keeps other local processes out), then stopped.
//  Also the S3 presigned-URL manager's guard rails (it needs the shared RC
//  password, which the harness deliberately leaves empty).
//

import XCTest
@testable import EnterSpace

final class MediaServerSessionTests: XCTestCase {

    private func session(base: String) -> MediaServerSession {
        MediaServerSession(id: UUID(), serverAddress: "127.0.0.1:50000", serverId: "http-1",
                           sessionKey: "abc123", remote: "gdrive", basePath: base)
    }

    func testURLForFileEncodesAndStripsTheLeadingSlash() {
        let s = session(base: "")
        XCTAssertEqual(s.urlForFile("/a b/ü.mp4")?.absoluteString, "http://127.0.0.1:50000/abc123/a%20b/%C3%BC.mp4")
        XCTAssertEqual(s.urlForFile("plain.jpg")?.absoluteString, "http://127.0.0.1:50000/abc123/plain.jpg")
        XCTAssertEqual(s.urlForFile("q?x#y.txt")?.absoluteString, "http://127.0.0.1:50000/abc123/q%3Fx%23y.txt", "query/fragment characters must not leak out of the path")
    }

    func testCanServeAndRelativeFilename() {
        let rooted = session(base: "Movies")
        XCTAssertTrue(rooted.canServe(remotePath: "Movies/a.mp4"))
        XCTAssertFalse(rooted.canServe(remotePath: "Music/a.mp3"))
        XCTAssertEqual(rooted.relativeFilename(for: "Movies/sub/a.mp4"), "sub/a.mp4")
        XCTAssertEqual(rooted.relativeFilename(for: "Movies"), "")
        XCTAssertEqual(rooted.relativeFilename(for: "Other/a.mp4"), "Other/a.mp4", "outside the base path is returned untouched")
        let whole = session(base: "")
        XCTAssertTrue(whole.canServe(remotePath: "anything"))
        XCTAssertEqual(whole.relativeFilename(for: "x/y.png"), "x/y.png")
    }
}

final class MediaServerManagerTests: HermeticRCTestCase {

    @MainActor
    func testSessionServesFilesUnderItsRandomKeyAndStopsCleanly() async throws {
        let folder = harness.uniqueFolder(name)
        try harness.writeLocal("\(folder)/clip.txt", "hello media")
        let manager = MediaServerManager.shared

        let started = await manager.startSession(for: "qa_local", path: folder)
        let session = try XCTUnwrap(started, "serve/start http should succeed on the harness")
        XCTAssertEqual(session.remote, "qa_local")
        XCTAssertEqual(session.basePath, folder)
        XCTAssertEqual(session.sessionKey.count, 32)
        XCTAssertTrue(session.serverAddress.hasPrefix("127.0.0.1:"), session.serverAddress)
        XCTAssertNotNil(manager.sessions[session.id])

        let url = try XCTUnwrap(session.urlForFile("clip.txt"))
        let (data, response) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(data: data, encoding: .utf8), "hello media")

        // Without the session key the server answers nothing useful.
        let bare = try XCTUnwrap(URL(string: "http://\(session.serverAddress)/clip.txt"))
        let (_, wrongResponse) = try await URLSession.shared.data(from: bare)
        XCTAssertEqual((wrongResponse as? HTTPURLResponse)?.statusCode, 404, "files are only reachable under the random key")

        await manager.stopSession(session)
        XCTAssertNil(manager.sessions[session.id])
        do {
            _ = try await URLSession.shared.data(from: url)
            XCTFail("server should be gone")
        } catch {
            // connection refused: stopped
        }
    }

    @MainActor
    func testTwoSessionsGetDistinctKeysAndStopAllEmptiesTheTable() async throws {
        let folder = harness.uniqueFolder(name)
        try harness.writeLocal("\(folder)/a.txt", "a")
        let manager = MediaServerManager.shared
        let maybeOne = await manager.startSession(for: "qa_local", path: folder)
        let maybeTwo = await manager.startSession(for: "qa_local")
        let one = try XCTUnwrap(maybeOne)
        let two = try XCTUnwrap(maybeTwo)
        XCTAssertNotEqual(one.sessionKey, two.sessionKey)
        XCTAssertNotEqual(one.serverAddress, two.serverAddress)
        XCTAssertNotEqual(one.serverId, two.serverId)
        await manager.stopAllSessions()
        XCTAssertNil(manager.sessions[one.id])
        XCTAssertNil(manager.sessions[two.id])
    }

    @MainActor
    func testStoppingAnUnknownSessionIsHarmless() async {
        await MediaServerManager.shared.stopSession(id: UUID())
    }

    @MainActor
    func testStartFailsForAnUnknownRemote() async {
        let session = await MediaServerManager.shared.startSession(for: "no_such_remote_\(UUID().uuidString.prefix(6))")
        XCTAssertNil(session)
    }
}

@MainActor
final class S3ServerManagerGuardTests: HermeticRCTestCase {

    func testNothingRunsWithoutTheSharedPassword() async {
        let s3 = S3ServerManager.shared
        let started = await s3.startServer(for: "qa_local")
        XCTAssertFalse(started, "the harness has no shared RC password, so the S3 signer has nothing to sign with")
        XCTAssertFalse(s3.isRunning)
        XCTAssertNil(s3.serverAddress)
        XCTAssertNil(s3.presignedURL(for: "a/b.mp4"))
        XCTAssertFalse(s3.canUsePresignedURLs(for: "qa_local"))
        await s3.stopServer()
        XCTAssertFalse(s3.isRunning)
        XCTAssertNil(s3.currentRemote)
    }
}
