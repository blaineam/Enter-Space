//
//  ESMountRouteTests.swift
//  EnterSpaceTests
//
//  Pins the mount-route table: which process mounts what, on which macOS.
//
//  The behaviour these guard is user-visible — on macOS 27 the FSKit volume must
//  come up with no helper installed, and the helper must never be launched for
//  it — so every row is asserted for BOTH answers to "does this system have the
//  app-direct API", not only for the machine the tests happen to run on.
//

import XCTest
@testable import EnterSpace

final class ESMountRouteTests: XCTestCase {

    // MARK: - The FSKit volume

    func testFSKitVolumeIsAppDirectWhereTheAPIExists() {
        XCTAssertEqual(ESMountRoute.route(for: .fskit, appDirectMountAvailable: true), .appDirect)
    }

    func testFSKitVolumeUsesTheHelperBelowMacOS27() {
        XCTAssertEqual(ESMountRoute.route(for: .fskit, appDirectMountAvailable: false), .helper)
    }

    // MARK: - Serve volumes

    func testEveryServeTypeUsesTheHelperRegardlessOfOS() {
        for type in ServeType.allCases {
            XCTAssertEqual(ESMountRoute.route(for: .serve(type), appDirectMountAvailable: true), .helper,
                           "\(type.displayName) serve with the macOS 27 API present")
            XCTAssertEqual(ESMountRoute.route(for: .serve(type), appDirectMountAvailable: false), .helper,
                           "\(type.displayName) serve without it")
        }
    }

    // MARK: - The live input

    func testAppDirectAvailabilityFollowsTheRunningOS() {
        #if os(macOS)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        XCTAssertEqual(ESMountRoute.appDirectMountAvailable, os.majorVersion >= 27,
                       "running macOS \(os.majorVersion).\(os.minorVersion)")
        #else
        XCTAssertFalse(ESMountRoute.appDirectMountAvailable, "there is no app-direct mount API off macOS")
        #endif
    }

    func testDefaultArgumentIsTheLiveAvailability() {
        XCTAssertEqual(
            ESMountRoute.route(for: .fskit),
            ESMountRoute.route(for: .fskit, appDirectMountAvailable: ESMountRoute.appDirectMountAvailable))
    }

    #if os(macOS)

    @MainActor
    func testFSKitDirectMountReadsTheSameAnswer() {
        XCTAssertEqual(FSKitDirectMount.isSupportedOS, ESMountRoute.appDirectMountAvailable)
    }

    // MARK: - The failure message never sends a macOS 27 user to the helper

    func testAppDirectFailureMessageDoesNotMentionTheHelper() {
        let reason = "com.apple.developer.fskit.mount not granted to this build"
        let message = FSKitMountManager.mountFailureMessage(route: .appDirect, directNote: reason)
        XCTAssertFalse(message.localizedCaseInsensitiveContains("helper"), message)
        XCTAssertTrue(message.contains(reason), "the direct attempt's own reason must reach the user")
        XCTAssertTrue(message.contains("File System Extensions"), "consent is still the first thing to check")
    }

    func testAppDirectFailureWithoutAReasonStillNeverMentionsTheHelper() {
        let message = FSKitMountManager.mountFailureMessage(route: .appDirect, directNote: nil)
        XCTAssertFalse(message.localizedCaseInsensitiveContains("helper"), message)
    }

    func testHelperRouteFailureMessageNamesTheHelper() {
        let message = FSKitMountManager.mountFailureMessage(route: .helper, directNote: nil)
        XCTAssertTrue(message.contains("EnterSpaceMount"), message)
    }

    // MARK: - Which mount-table entries are ours

    /// Production and the isolated test variant can share a machine; each
    /// build must recognise only its own volume so neither adopts, sweeps or
    /// unmounts the other's.
    func testOurVolumeIsThisBuildsVolumeOnly() {
        let production = "/Volumes/Enter Space"
        let variant = FSKitMountManager.testVariantVolumeRoot
        XCTAssertEqual(variant, "/Volumes/Enter Space FSKit Test")

        if ESAppGroup.isFSKitTestVariant {
            XCTAssertTrue(FSKitMountManager.isOurVolume(fsType: "EnterSpaceFSKit", mountedOn: variant))
            XCTAssertTrue(FSKitMountManager.isOurVolume(fsType: "EnterSpaceFSKit", mountedOn: variant + " 1"))
            XCTAssertFalse(FSKitMountManager.isOurVolume(fsType: "EnterSpaceFSKit", mountedOn: production),
                           "the variant must never claim the production volume")
        } else {
            XCTAssertTrue(FSKitMountManager.isOurVolume(fsType: "EnterSpaceFSKit", mountedOn: production))
            XCTAssertTrue(FSKitMountManager.isOurVolume(fsType: FSKitMountManager.fsShortName, mountedOn: production + " 1"),
                          "the helper's mount -F spelling of the type")
            XCTAssertFalse(FSKitMountManager.isOurVolume(fsType: "EnterSpaceFSKit", mountedOn: variant),
                           "production must leave the test variant's volume alone")
            XCTAssertFalse(FSKitMountManager.isOurVolume(fsType: "EnterSpaceFSKit", mountedOn: variant + " 2"))
        }
        XCTAssertFalse(FSKitMountManager.isOurVolume(fsType: "apfs", mountedOn: production),
                       "a non-FSKit volume that happens to carry our name")
        XCTAssertFalse(FSKitMountManager.isOurVolume(fsType: "devicefs", mountedOn: "/Users/x/Library/Developer/CoreDevice/DeviceFS"))
    }

    /// fskitd keys its resource records by the resource URL and answers EBUSY
    /// to a second load of one whose volume is up — so the variant must hand
    /// fskitd a URL of its own, on the one scheme the module admits.
    func testResourceURLIsThisBuildsOwn() {
        let production = "enterspace:bridge"
        let resource = FSKitMountManager.resourceString
        XCTAssertEqual(URL(string: resource)?.scheme, "enterspace",
                       "FSSupportedSchemes in the module's Info.plist admits only this scheme")
        if ESAppGroup.isFSKitTestVariant {
            XCTAssertNotEqual(resource, production,
                              "same URL as the live production volume = EBUSY from fskitd, before any module runs")
        } else {
            XCTAssertEqual(resource, production)
        }
    }

    #endif
}
