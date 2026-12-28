//
//  AudioPlaybackManagerTests.swift
//  EnterSpaceTests
//
//  The now-playing context is what lets the player come back after the app is
//  backgrounded. These pin the context bookkeeping and, on iOS, the foreground
//  restoration handshake (pending flag + restore notification carrying the
//  context).
//

import XCTest
import MediaStream
#if os(iOS)
import UIKit
#endif
@testable import EnterSpace

@MainActor
final class AudioPlaybackManagerTests: XCTestCase {

    override func tearDown() async throws {
        AudioPlaybackManager.shared.clearNowPlayingContext()
        AudioPlaybackManager.shared.markRestorationComplete()
    }

    func testContextIsRemoteOnlyWhenItNamesARemote() {
        let remote = MediaPlaybackContext(remoteName: "nas", remotePath: "/a.mp3", localFileURL: nil,
                                          fileName: "a.mp3", mediaIndex: 2)
        let local = MediaPlaybackContext(remoteName: nil, remotePath: nil,
                                         localFileURL: URL(fileURLWithPath: "/tmp/a.mp3"),
                                         fileName: "a.mp3", mediaIndex: 0)
        XCTAssertTrue(remote.isRemote)
        XCTAssertFalse(local.isRemote)
        XCTAssertEqual(remote.playbackPosition, 0, "position defaults to the start")
        XCTAssertNotEqual(remote, local)
    }

    func testSettingTheContextCapturesTheTrackAndClearingResetsIt() {
        let m = AudioPlaybackManager.shared
        m.setNowPlayingContext(remoteName: "nas", remotePath: "/Music/a.mp3", localFileURL: nil,
                               fileName: "a.mp3", mediaIndex: 3)
        let ctx = m.nowPlayingContext
        XCTAssertEqual(ctx?.remoteName, "nas")
        XCTAssertEqual(ctx?.remotePath, "/Music/a.mp3")
        XCTAssertEqual(ctx?.fileName, "a.mp3")
        XCTAssertEqual(ctx?.mediaIndex, 3)
        XCTAssertEqual(ctx?.playbackPosition, MediaPlaybackService.shared.currentTime,
                       "starts from wherever the shared player currently is")
        m.clearNowPlayingContext()
        XCTAssertNil(m.nowPlayingContext)
    }

    func testUpdatingThePositionWithoutAContextDoesNothing() {
        let m = AudioPlaybackManager.shared
        m.clearNowPlayingContext()
        m.updatePlaybackPosition()
        XCTAssertNil(m.nowPlayingContext)
    }

    func testUpdatingThePositionKeepsTheTrackIdentity() {
        let m = AudioPlaybackManager.shared
        m.setNowPlayingContext(remoteName: nil, remotePath: nil,
                               localFileURL: URL(fileURLWithPath: "/tmp/b.mp3"),
                               fileName: "b.mp3", mediaIndex: 1)
        m.updatePlaybackPosition()   // a stopped player (position 0) must not rewrite the context
        XCTAssertEqual(m.nowPlayingContext?.fileName, "b.mp3")
        XCTAssertEqual(m.nowPlayingContext?.mediaIndex, 1)
        XCTAssertEqual(m.nowPlayingContext?.localFileURL, URL(fileURLWithPath: "/tmp/b.mp3"))
    }

    func testMarkingRestorationCompleteClearsThePendingFlag() {
        let m = AudioPlaybackManager.shared
        m.pendingRestoration = true
        m.markRestorationComplete()
        XCTAssertFalse(m.pendingRestoration)
    }

    #if os(iOS)
    // These two await their expectations instead of blocking in wait(for:).
    // The manager answers a foreground with a main-actor Task and a delayed
    // main-queue post. When XCTest happens to run a test from inside a
    // main-queue block, a blocking wait holds that queue and neither can run.
    // The timeout is generous because this checks delivery, not speed: on a
    // just-booted simulator the host app can keep the main thread busy for
    // more than five seconds.
    func testForegroundWithAContextArmsRestorationAndPostsTheContext() async {
        let m = AudioPlaybackManager.shared
        m.setNowPlayingContext(remoteName: "nas", remotePath: "/Music/a.mp3", localFileURL: nil,
                               fileName: "a.mp3", mediaIndex: 4)
        let posted = expectation(forNotification: .shouldRestoreMediaPlayer, object: nil) { note in
            (note.userInfo?["context"] as? MediaPlaybackContext)?.fileName == "a.mp3"
        }
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await fulfillment(of: [posted], timeout: 30)
        XCTAssertTrue(m.pendingRestoration, "armed before the restore notification goes out")
    }

    func testForegroundWithoutAContextDoesNotArmRestoration() async {
        let m = AudioPlaybackManager.shared
        m.clearNowPlayingContext()
        m.markRestorationComplete()
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        // Observer hops to the main actor; drain it.
        let drained = expectation(description: "main actor drained")
        Task { @MainActor in drained.fulfill() }
        await fulfillment(of: [drained], timeout: 30)
        XCTAssertFalse(m.pendingRestoration)
    }
    #endif
}
