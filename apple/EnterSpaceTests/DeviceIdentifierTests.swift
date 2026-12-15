//
//  DeviceIdentifierTests.swift
//  EnterSpaceTests
//
//  Unit tests for DeviceIdentifier
//

import XCTest
@testable import EnterSpace

final class DeviceIdentifierTests: XCTestCase {

    var deviceIdentifier: DeviceIdentifier!

    override func setUpWithError() throws {
        try super.setUpWithError()
        deviceIdentifier = DeviceIdentifier.shared
    }

    override func tearDownWithError() throws {
        try super.tearDownWithError()
    }

    // MARK: - Initialization Tests

    func testSharedInstanceExists() {
        XCTAssertNotNil(DeviceIdentifier.shared)
    }

    func testDeviceIdIsNotEmpty() {
        XCTAssertFalse(deviceIdentifier.id.isEmpty)
    }

    func testDeviceIdIsValidUUID() {
        // UUID format is 8-4-4-4-12 hex digits
        let uuidPattern = "^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$"
        let regex = try? NSRegularExpression(pattern: uuidPattern, options: .caseInsensitive)
        let range = NSRange(deviceIdentifier.id.startIndex..., in: deviceIdentifier.id)
        let match = regex?.firstMatch(in: deviceIdentifier.id, options: [], range: range)

        XCTAssertNotNil(match, "Device ID should be a valid UUID format")
    }

    func testDeviceIdIsPersistent() {
        // Get the ID multiple times to ensure it's the same
        let id1 = DeviceIdentifier.shared.id
        let id2 = DeviceIdentifier.shared.id

        XCTAssertEqual(id1, id2, "Device ID should be consistent across calls")
    }

    // MARK: - Prefix Tests

    func testPrefixFormat() {
        let prefix = deviceIdentifier.prefix

        XCTAssertTrue(prefix.hasPrefix("__device_"))
        XCTAssertTrue(prefix.hasSuffix("__"))
        XCTAssertTrue(prefix.contains(deviceIdentifier.id))
    }

    func testPrefixContainsDeviceId() {
        let expectedPrefix = "__device_\(deviceIdentifier.id)__"
        XCTAssertEqual(deviceIdentifier.prefix, expectedPrefix)
    }

    // MARK: - Add Prefix Tests

    func testAddPrefixToName() {
        let name = "My Documents"
        let prefixedName = deviceIdentifier.addPrefix(to: name)

        XCTAssertEqual(prefixedName, "\(deviceIdentifier.prefix)My Documents")
        XCTAssertTrue(prefixedName.hasPrefix("__device_"))
        XCTAssertTrue(prefixedName.contains(name))
    }

    func testAddPrefixToEmptyString() {
        let prefixedName = deviceIdentifier.addPrefix(to: "")
        XCTAssertEqual(prefixedName, deviceIdentifier.prefix)
    }

    func testAddPrefixToSpecialCharacters() {
        let name = "My Folder (2025)"
        let prefixedName = deviceIdentifier.addPrefix(to: name)

        XCTAssertTrue(prefixedName.hasSuffix(name))
    }

    // MARK: - Remove Prefix Tests

    func testRemovePrefixFromPrefixedName() {
        let originalName = "My Documents"
        let prefixedName = deviceIdentifier.addPrefix(to: originalName)

        let removedPrefix = deviceIdentifier.removePrefix(from: prefixedName)

        XCTAssertEqual(removedPrefix, originalName)
    }

    func testRemovePrefixFromNonPrefixedName() {
        let name = "Regular Remote"

        let result = deviceIdentifier.removePrefix(from: name)

        XCTAssertNil(result, "Should return nil for names without device prefix")
    }

    func testRemovePrefixFromDifferentDevicePrefix() {
        let otherDevicePrefix = "__device_other-uuid-here__My Folder"

        let result = deviceIdentifier.removePrefix(from: otherDevicePrefix)

        // Should return nil because the prefix doesn't match this device
        XCTAssertNil(result)
    }

    // MARK: - Belongs To This Device Tests

    func testBelongsToThisDeviceWithMatchingPrefix() {
        let prefixedName = deviceIdentifier.addPrefix(to: "My Folder")

        XCTAssertTrue(deviceIdentifier.belongsToThisDevice(prefixedName))
    }

    func testBelongsToThisDeviceWithNonMatchingPrefix() {
        let otherDeviceName = "__device_other-uuid__My Folder"

        XCTAssertFalse(deviceIdentifier.belongsToThisDevice(otherDeviceName))
    }

    func testBelongsToThisDeviceWithNoPrefix() {
        XCTAssertFalse(deviceIdentifier.belongsToThisDevice("Regular Remote"))
    }

    // MARK: - Static isDeviceSpecificRemote Tests

    func testIsDeviceSpecificRemoteWithValidPrefix() {
        let validNames = [
            "__device_abc123__My Folder",
            "__device_12345678-1234-1234-1234-123456789012__Documents",
            "__device_x__Remote"
        ]

        for name in validNames {
            XCTAssertTrue(DeviceIdentifier.isDeviceSpecificRemote(name), "Should recognize '\(name)' as device-specific")
        }
    }

    func testIsDeviceSpecificRemoteWithInvalidPrefix() {
        let invalidNames = [
            "Regular Remote",
            "__device_", // Missing second __
            "device_abc__Folder", // Missing first __
            "__devce_abc__Folder" // Typo in device
        ]

        for name in invalidNames {
            XCTAssertFalse(DeviceIdentifier.isDeviceSpecificRemote(name), "Should not recognize '\(name)' as device-specific")
        }
    }

    // MARK: - Round Trip Tests

    func testAddAndRemovePrefixRoundTrip() {
        let testNames = [
            "Simple",
            "With Spaces",
            "Special-Chars_123",
            "Unicode 日本語",
            ""
        ]

        for name in testNames {
            let prefixed = deviceIdentifier.addPrefix(to: name)
            let unprefixed = deviceIdentifier.removePrefix(from: prefixed)

            XCTAssertEqual(unprefixed, name, "Round trip should preserve name: '\(name)'")
        }
    }
}
