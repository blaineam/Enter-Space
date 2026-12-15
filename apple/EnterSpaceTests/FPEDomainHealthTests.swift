//
//  FPEDomainHealthTests.swift
//  EnterSpaceTests
//
//  The Files location "Paused" state is a domain-level error that the system holds
//  until it is told, per error code, that it is resolved. These pin the two pure
//  pieces: the shared throttle on that "all is well" signal, and the record of which
//  call site raised each domain-level error.
//

import XCTest
@testable import EnterSpace

final class FPEDomainHealthTests: XCTestCase {

    func testHealthySignalIsThrottledButNeverStuck() {
        let now = Date()
        XCTAssertTrue(FileProviderLogic.healthySignalDue(last: .distantPast, now: now, minInterval: 20), "first signal always goes")
        XCTAssertFalse(FileProviderLogic.healthySignalDue(last: now.addingTimeInterval(-5), now: now, minInterval: 20))
        XCTAssertTrue(FileProviderLogic.healthySignalDue(last: now.addingTimeInterval(-20), now: now, minInterval: 20), "due exactly at the interval")
        XCTAssertTrue(FileProviderLogic.healthySignalDue(last: now.addingTimeInterval(-3600), now: now, minInterval: 20))
    }

    func testDomainErrorLogRecordsCodeAndSiteNewestLast() {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        var lines = FileProviderLogic.appendDomainErrorLog([], code: -1002, site: "createItem", now: t)
        lines = FileProviderLogic.appendDomainErrorLog(lines, code: -2000, site: "modifyItem", now: t.addingTimeInterval(60))
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].contains("code=-1002") && lines[0].contains("site=createItem"))
        XCTAssertTrue(lines[1].contains("code=-2000") && lines[1].contains("site=modifyItem"))
    }

    func testDomainErrorLogIsCappedKeepingTheNewest() {
        var lines: [String] = []
        for i in 0..<100 {
            lines = FileProviderLogic.appendDomainErrorLog(lines, code: -1002, site: "site\(i)", now: Date(), cap: 40)
        }
        XCTAssertEqual(lines.count, 40)
        XCTAssertTrue(lines.first!.contains("site60"), "oldest entries drop first")
        XCTAssertTrue(lines.last!.contains("site99"))
    }
}
