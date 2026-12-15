//
//  RcloneValueParsingTests.swift
//  EnterSpaceTests
//
//  The duration / size pickers round-trip rclone's compact value syntax
//  ("90s", "1.5h", "10M", "2G"). A parse that accepts the wrong unit writes a
//  value rclone reads very differently (M is months for time, mebibytes for
//  size).
//

import XCTest
@testable import EnterSpace

final class RcloneValueParsingTests: XCTestCase {

    func testParsesEveryTimeUnit() {
        let cases: [(String, Double, RcloneTimeUnit)] = [
            ("250ms", 250, .milliseconds), ("90s", 90, .seconds), ("5m", 5, .minutes),
            ("1.5h", 1.5, .hours), ("7d", 7, .days), ("2w", 2, .weeks), ("6M", 6, .months), ("1y", 1, .years),
        ]
        for (text, value, unit) in cases {
            let parsed = RcloneParsedValue.parse(text, type: .time)
            XCTAssertEqual(parsed?.numericValue, value, text)
            XCTAssertEqual(parsed?.timeUnit, unit, text)
            XCTAssertNil(parsed?.sizeUnit, text)
        }
    }

    func testParsesEverySizeUnit() {
        let cases: [(String, Double, RcloneSizeUnit)] = [
            ("512B", 512, .bytes), ("64K", 64, .kilobytes), ("10M", 10, .megabytes),
            ("2.5G", 2.5, .gigabytes), ("1T", 1, .terabytes), ("3P", 3, .petabytes),
        ]
        for (text, value, unit) in cases {
            let parsed = RcloneParsedValue.parse(text, type: .size)
            XCTAssertEqual(parsed?.numericValue, value, text)
            XCTAssertEqual(parsed?.sizeUnit, unit, text)
            XCTAssertNil(parsed?.timeUnit, text)
        }
    }

    func testRejectsMalformedOrCrossTypeValues() {
        for bad in ["", "10", "m", "10 m", "-5s", "1.s", "5x", "10K"] {
            XCTAssertNil(RcloneParsedValue.parse(bad, type: .time), "time accepted '\(bad)'")
        }
        for bad in ["", "10", "10ms", "10k", "1.5", "G", "10GB"] {
            XCTAssertNil(RcloneParsedValue.parse(bad, type: .size), "size accepted '\(bad)'")
        }
    }

    func testRcloneStringRoundTrips() {
        for text in ["90s", "1.5h", "6M", "10M", "2.5G", "512B"] {
            let type: RcloneValueType = ["s", "h"].contains(where: text.hasSuffix) || text == "6M" ? .time : .size
            XCTAssertEqual(RcloneParsedValue.parse(text, type: type)?.rcloneString, text)
        }
        XCTAssertEqual(RcloneParsedValue(numericValue: 3, timeUnit: nil, sizeUnit: nil).rcloneString, "3")
        XCTAssertEqual(RcloneParsedValue(numericValue: 0.33, timeUnit: .hours, sizeUnit: nil).rcloneString, "0.3h",
                       "fractions are written with one decimal place")
    }

    func testSafeIntStringClampsHugeValues() {
        XCTAssertEqual(RcloneParsedValue.safeIntString(42), "42")
        XCTAssertEqual(RcloneParsedValue.safeIntString(1e30), String(Int.max))
        XCTAssertEqual(RcloneParsedValue.safeIntString(-1e30), String(Int.min))
    }

    func testUnitMultipliersAndLabels() {
        XCTAssertEqual(RcloneSizeUnit.kilobytes.multiplier, 1024)
        XCTAssertEqual(RcloneSizeUnit.gigabytes.multiplier, Int64(1) << 30)
        XCTAssertEqual(RcloneSizeUnit.petabytes.multiplier, Int64(1) << 50)
        XCTAssertEqual(Set(RcloneTimeUnit.allCases.map(\.id)).count, RcloneTimeUnit.allCases.count)
        XCTAssertFalse(RcloneTimeUnit.minutes.displayName.isEmpty)
        XCTAssertNotEqual(RcloneTimeUnit.minutes.rawValue, RcloneTimeUnit.months.rawValue)
    }
}
