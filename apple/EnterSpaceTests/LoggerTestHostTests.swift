//
//  LoggerTestHostTests.swift
//  EnterSpaceTests
//
//  The XCTest host is the real app binary next to the user's running instance,
//  sharing its App Group. Its log must go to a temp folder, never the live
//  group.com.blainemiller.ReSpace/Documents/EnterSpace.log.
//

import XCTest
@testable import EnterSpace

final class LoggerTestHostTests: XCTestCase {

    func testTestHostIsDetected() {
        XCTAssertTrue(LoggerTestHost.isActive, "this process hosts XCTest")
    }

    func testTestHostLogIsNotInTheAppGroupContainer() throws {
        let logURL = sharedLogger.fileURL.resolvingSymlinksInPath().standardizedFileURL
        XCTAssertEqual(logURL.lastPathComponent, "EnterSpace.log")
        XCTAssertTrue(logURL.path.hasPrefix(
            LoggerTestHost.logDirectory.resolvingSymlinksInPath().standardizedFileURL.path),
            "test-host log should live in the temp folder, got \(logURL.path)")
        #if !os(tvOS)
        if let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id) {
            let groupPath = group.resolvingSymlinksInPath().standardizedFileURL.path
            XCTAssertFalse(logURL.path.hasPrefix(groupPath + "/"),
                           "test-host log must not be in the App Group container (\(groupPath))")
        }
        #endif
    }
}
