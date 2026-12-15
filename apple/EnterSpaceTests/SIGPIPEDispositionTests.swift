//
//  SIGPIPEDispositionTests.swift
//  EnterSpaceTests
//
//  The app embeds the Go rclone runtime and talks to it (and to the FSKit
//  vfsbridge) over loopback sockets and pipes. A write to a peer that has gone
//  away raises SIGPIPE, whose default action terminates the process — with NO
//  crash report, so the user just sees the app vanish. `EnterSpaceApp.init`
//  sets SIGPIPE to SIG_IGN so such writes fail with EPIPE instead.
//
//  The test host IS the app, so by the time a test runs the app's init has
//  run; these tests pin that the disposition stuck and that a write to a
//  closed pipe really does come back as EPIPE rather than killing the host.
//

import XCTest
import Darwin
@testable import EnterSpace

final class SIGPIPEDispositionTests: XCTestCase {

    func testAppInitIgnoresSIGPIPE() {
        var current = sigaction()
        XCTAssertEqual(sigaction(SIGPIPE, nil, &current), 0)
        // `__sigaction_u.__sa_handler` is SIG_IGN (1) when ignored.
        let handler = unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self)
        let ignore = unsafeBitCast(SIG_IGN, to: Int.self)
        XCTAssertEqual(handler, ignore, "SIGPIPE must be SIG_IGN after app init — an unhandled SIGPIPE kills the process silently")
    }

    func testWriteToClosedPipeFailsWithEPIPEInsteadOfKillingTheHost() {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        close(fds[0]) // reader gone
        let byte: [UInt8] = [0x2A]
        let n = write(fds[1], byte, 1)
        let err = errno
        close(fds[1])
        XCTAssertEqual(n, -1)
        XCTAssertEqual(err, EPIPE)
    }
}
