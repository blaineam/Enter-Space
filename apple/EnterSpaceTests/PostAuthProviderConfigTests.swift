//
//  PostAuthProviderConfigTests.swift
//  EnterSpaceTests
//
//  After OAuth, some providers need extra rclone config keys before the
//  remote works (OneDrive drive_id/drive_type, Drive team_drive, Jottacloud
//  device/mountpoint, Zoho root_folder_id). The keys written here are rclone
//  option names; a typo produces a remote that silently points at the wrong
//  drive. Network-backed option loading is out of scope here.
//

import XCTest
@testable import EnterSpace

final class PostAuthProviderConfigTests: XCTestCase {

    func testFlowsExistOnlyForProvidersThatNeedThem() {
        for p in ["onedrive", "OneDrive", "drive", "jottacloud", "zoho"] {
            XCTAssertTrue(PostAuthFlowRegistry.needsPostAuthConfig(p), p)
        }
        for p in ["dropbox", "s3", "sftp", "pcloud", "crypt", ""] {
            XCTAssertFalse(PostAuthFlowRegistry.needsPostAuthConfig(p), p)
        }
    }

    func testStepOrderAndKeysPerProvider() throws {
        func steps(_ p: String) throws -> [String] {
            try XCTUnwrap(PostAuthFlowRegistry.flow(for: p)).steps.map(\.stepId)
        }
        XCTAssertEqual(try steps("onedrive"), ["onedrive_drive_type", "onedrive_drive_id"])
        XCTAssertEqual(try steps("drive"), ["google_drive_team_drive"])
        XCTAssertEqual(try steps("jottacloud"), ["jottacloud_token", "jottacloud_device", "jottacloud_mountpoint"])
        XCTAssertEqual(try steps("zoho"), ["zoho_team", "zoho_workspace"])

        // Jottacloud has no interactive rclone Config() to run.
        XCTAssertEqual(PostAuthFlowRegistry.flow(for: "jottacloud")?.skipInteractiveCreate, true)
        XCTAssertEqual(PostAuthFlowRegistry.flow(for: "onedrive")?.skipInteractiveCreate, false)
        XCTAssertEqual(PostAuthFlowRegistry.flow(for: "onedrive")?.useDirectConfigUpdate, true)
    }

    func testConfigValuesUseRcloneOptionNames() {
        XCTAssertEqual(OneDriveDriveTypeStep().configValues(forSelection: "business"), ["drive_type": "business"])
        XCTAssertEqual(OneDriveDriveSelectionStep().configValues(forSelection: "b!abc123"), ["drive_id": "b!abc123"])
        XCTAssertEqual(GoogleDriveSharedDriveStep().configValues(forSelection: "0AAbcDEF"), ["team_drive": "0AAbcDEF"])
        XCTAssertEqual(ZohoTeamStep().configValues(forSelection: "t1"), ["team_drive_id": "t1"])
        XCTAssertEqual(ZohoWorkspaceStep().configValues(forSelection: "w1"), ["root_folder_id": "w1"])
        XCTAssertEqual(JottacloudDeviceStep().configValues(forSelection: "MacBook"), ["device": "MacBook"])
        XCTAssertEqual(JottacloudMountpointStep().configValues(forSelection: "Sync"), ["mountpoint": "Sync"])
        // The raw login token is parked for the async exchange, never saved as `token`.
        XCTAssertEqual(JottacloudTokenStep().configValues(forSelection: "abc"), ["_pending_login_token": "abc"])
    }

    func testDefaultsPointAtThePersonalDrive() {
        XCTAssertEqual(OneDriveDriveTypeStep().defaults, ["drive_type": "personal"])
        XCTAssertEqual(GoogleDriveSharedDriveStep().defaults, ["team_drive": ""], "empty = My Drive")
        XCTAssertEqual(JottacloudDeviceStep().defaults, ["device": "Jotta"])
        XCTAssertEqual(JottacloudMountpointStep().defaults, ["mountpoint": "Archive"])
        XCTAssertTrue(GoogleDriveSharedDriveStep().isOptional)
        XCTAssertFalse(OneDriveDriveTypeStep().isOptional)
    }

    func testExcludedProviderTypesAndDisplayNames() {
        XCTAssertTrue(Provider.isExcludedProviderType("ProtonDrive"))
        XCTAssertTrue(Provider.isExcludedProviderType("memory"))
        XCTAssertFalse(Provider.isExcludedProviderType("drive"))
        XCTAssertFalse(Provider.isExcludedProviderType("crypt"), "crypt is a first-class feature")

        XCTAssertEqual(Provider.displayName(for: "DRIVE"), "Google Drive")
        XCTAssertEqual(Provider.displayName(for: "oos"), "Oracle Cloud")
        XCTAssertEqual(Provider.displayName(for: "some-new-backend"), "some-new-backend",
                       "unknown types pass through unchanged")
    }
}
