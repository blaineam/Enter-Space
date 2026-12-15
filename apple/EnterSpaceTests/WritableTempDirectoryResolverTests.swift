//
//  WritableTempDirectoryResolverTests.swift
//  EnterSpaceTests
//
//  The File Provider domain's temp directory comes from a synchronous XPC call
//  that can fail or stall right after launch (crash 7.2.2 (1176), thread under
//  -[NSFileProviderManager fetchDomainServicerSynchronously:...]). The resolver
//  must fall back, and must not repeat that call on every lookup. Hermetic: the
//  domain call is stubbed.
//

import XCTest
@testable import EnterSpace

final class WritableTempDirectoryResolverTests: XCTestCase {
    private struct Boom: Error {}

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
        func bump() { lock.lock(); n += 1; lock.unlock() }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t = Date(timeIntervalSince1970: 1_000)
        var now: Date { lock.lock(); defer { lock.unlock() }; return t }
        func advance(_ s: TimeInterval) { lock.lock(); t = t.addingTimeInterval(s); lock.unlock() }
    }

    private var root: URL!
    private var fallback: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("wtdr-\(UUID().uuidString)", isDirectory: true)
        fallback = root.appendingPathComponent("fallback", isDirectory: true)
        try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testUsesDomainDirectoryAndAsksOnce() throws {
        let domainDir = root.appendingPathComponent("domain", isDirectory: true)
        try FileManager.default.createDirectory(at: domainDir, withIntermediateDirectories: true)
        let calls = Counter()
        let r = WritableTempDirectoryResolver(domainProvider: { calls.bump(); return domainDir }, fallback: fallback)
        for _ in 0..<5 { XCTAssertEqual(r.resolve(), domainDir) }
        XCTAssertEqual(calls.value, 1, "the synchronous XPC lookup must be cached")
    }

    func testThrowingDomainFallsBackAndIsNotRetriedImmediately() {
        let calls = Counter()
        let r = WritableTempDirectoryResolver(domainProvider: { calls.bump(); throw Boom() }, fallback: fallback)
        for _ in 0..<5 { XCTAssertEqual(r.resolve(), fallback) }
        XCTAssertEqual(calls.value, 1, "a failing domain must not be re-queried on every call")
    }

    func testUnregisteredDomainFallsBack() {
        let r = WritableTempDirectoryResolver(domainProvider: { nil }, fallback: fallback)
        XCTAssertEqual(r.resolve(), fallback)
    }

    func testFailedDomainIsRetriedAfterTheRetryInterval() {
        let calls = Counter()
        let clock = Clock()
        let r = WritableTempDirectoryResolver(domainProvider: { calls.bump(); throw Boom() }, fallback: fallback, retryInterval: 30, now: { clock.now })
        _ = r.resolve()
        clock.advance(31)
        _ = r.resolve()
        XCTAssertEqual(calls.value, 2)
    }

    func testCachedDirectoryThatDisappearsIsResolvedAgain() throws {
        let first = root.appendingPathComponent("first", isDirectory: true)
        let second = root.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let calls = Counter()
        let r = WritableTempDirectoryResolver(domainProvider: { calls.bump(); return calls.value == 1 ? first : second }, fallback: fallback)
        XCTAssertEqual(r.resolve(), first)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: first.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: first.path) }
        XCTAssertEqual(r.resolve(), second)
    }
}
