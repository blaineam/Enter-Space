//
//  MacAppLockTests.swift
//  EnterSpaceTests
//
//  When App Lock locks, what it takes to change it, and which windows it takes
//  off screen. The setting is kept in memory and authentication is a stub: no
//  keychain, no Touch ID prompt.
//

import XCTest
@testable import EnterSpace

final class LockTimeoutPolicyTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testExpiresAtTheTimeoutAndNotBefore() {
        for timeout in LockTimeout.allCases {
            XCTAssertFalse(timeout.hasExpired(lastUsed: start, now: start.addingTimeInterval(timeout.seconds - 1)))
            XCTAssertTrue(timeout.hasExpired(lastUsed: start, now: start.addingTimeInterval(timeout.seconds)))
        }
    }

    func testAClockSetBackDoesNotExtendAnUnlock() {
        XCTAssertTrue(LockTimeout.oneHour.hasExpired(lastUsed: start, now: start.addingTimeInterval(-60)))
        XCTAssertFalse(LockTimeout.oneHour.hasExpired(lastUsed: start, now: start.addingTimeInterval(-0.5)))
    }

    func testAnUnofferedStoredValueIsTheDefault() {
        XCTAssertEqual(LockTimeout.stored(nil), .default)
        XCTAssertEqual(LockTimeout.stored(0), .default)
        XCTAssertEqual(LockTimeout.stored(86_400), .default)
        XCTAssertEqual(LockTimeout.stored(900), .fifteenMinutes)
    }
}

#if os(macOS)
import AppKit

@MainActor
final class MacAppLockTests: XCTestCase {
    private final class Box {
        var enabled = false
        var timeout: Int?
        var allow = true
        var prompts: [String] = []
        var date = Date(timeIntervalSince1970: 1_000_000)
    }

    private func makeLock(_ box: Box) -> MacAppLock {
        MacAppLock(
            store: .init(enabled: { box.enabled }, setEnabled: { box.enabled = $0 },
                         storedTimeout: { box.timeout }, storeTimeout: { box.timeout = $0 }),
            authenticate: { box.prompts.append($0); return box.allow },
            now: { box.date })
    }

    func testAnEnabledLockStartsLockedAndADisabledOneDoesNot() {
        let box = Box()
        XCTAssertFalse(makeLock(box).isLocked)
        box.enabled = true
        XCTAssertTrue(makeLock(box).isLocked)
    }

    func testOnlyAuthenticationUnlocks() async {
        let box = Box()
        box.enabled = true
        box.allow = false
        let lock = makeLock(box)
        let refused = await lock.unlock()
        XCTAssertFalse(refused)
        XCTAssertTrue(lock.isLocked)
        XCTAssertNotNil(lock.failureMessage)
        box.allow = true
        let allowed = await lock.unlock()
        XCTAssertTrue(allowed)
        XCTAssertFalse(lock.isLocked)
        XCTAssertNil(lock.failureMessage)
    }

    func testTurningItOnOrOffNeedsAuthentication() async {
        let box = Box()
        box.allow = false
        let lock = makeLock(box)
        var changed = await lock.setEnabled(true)
        XCTAssertFalse(changed)
        XCTAssertFalse(box.enabled)
        box.allow = true
        changed = await lock.setEnabled(true)
        XCTAssertTrue(changed)
        XCTAssertTrue(box.enabled)
        XCTAssertFalse(lock.isLocked, "turning it on does not lock the person out")
        box.allow = false
        changed = await lock.setEnabled(false)
        XCTAssertFalse(changed)
        XCTAssertTrue(box.enabled, "a refused prompt leaves it on")
        XCTAssertEqual(box.prompts.count, 3)
    }

    func testLockingNeedsItToBeEnabled() {
        let lock = makeLock(Box())
        lock.lock()
        XCTAssertFalse(lock.isLocked)
    }

    func testLeavingTheAppLocksOnlyAfterTheTimeout() async {
        let box = Box()
        box.enabled = true
        box.timeout = LockTimeout.fiveMinutes.rawValue
        let lock = makeLock(box)
        await lock.unlock()
        lock.appWentAway()
        box.date += 299
        lock.appCameBack()
        XCTAssertFalse(lock.isLocked)
        lock.appWentAway()
        box.date += 300
        lock.appCameBack()
        XCTAssertTrue(lock.isLocked)
    }

    func testTimeInTheAppDoesNotCount() async {
        let box = Box()
        box.enabled = true
        let lock = makeLock(box)
        await lock.unlock()
        box.date += 100_000
        lock.lockIfIdleTooLong()
        XCTAssertFalse(lock.isLocked)
    }

    func testRequestsFromOutsideWaitForTheUnlock() async {
        let box = Box()
        box.enabled = true
        box.allow = false
        let lock = makeLock(box)
        var ran: [Int] = []
        lock.whenUnlocked { ran.append(1) }
        lock.whenUnlocked { ran.append(2) }
        await lock.unlock()
        XCTAssertEqual(ran, [], "a refused unlock runs nothing")
        box.allow = true
        await lock.unlock()
        XCTAssertEqual(ran, [1, 2])
        lock.whenUnlocked { ran.append(3) }
        XCTAssertEqual(ran, [1, 2, 3])
    }

    func testEveryWindowButTheLocksOwnIsHiddenWhileLocked() async {
        let box = Box()
        box.enabled = true
        let lock = makeLock(box)
        let ordinary = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let own = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        lock.allowWhileLocked(own)
        XCTAssertTrue(lock.mustHide(ordinary))
        XCTAssertFalse(lock.mustHide(own))
        await lock.unlock()
        XCTAssertFalse(lock.mustHide(ordinary))
    }
}
#endif
