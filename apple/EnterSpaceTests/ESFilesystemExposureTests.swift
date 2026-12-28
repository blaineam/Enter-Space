//
//  ESFilesystemExposureTests.swift
//  EnterSpaceTests
//
//  Pins what switching a remote ON does, and the local-folder chain walk the
//  FSKit volume uses to open folder scopes.
//
//  The bug these guard (2026-10-07): a crypt whose base is a folder on the Mac
//  could not be mounted at all. The provider icon refused it with "Finder Not
//  Available" in EVERY integration mode, because the File Provider's
//  restriction (its sandbox cannot open the app's folder bookmarks) was
//  applied to the FSKit volume too — which the app serves from its own
//  in-process rclone and which reaches the folder fine.
//

import XCTest
@testable import EnterSpace

final class ESFilesystemExposureTests: XCTestCase {

    // MARK: - Switching a remote on

    func testUnblockedRemoteKeepsItsMode() {
        for mode in FilesystemIntegrationMode.allCases {
            for fskit in [true, false] {
                XCTAssertEqual(
                    ESFilesystemExposure.decideEnable(currentMode: mode, blocker: nil, fskitAvailable: fskit),
                    .expose(mode: mode), "\(mode) fskit=\(fskit)")
            }
        }
    }

    /// THE regression: a local-folder crypt in the default File Provider mode
    /// on macOS 27 must mount via FSKit, not be refused.
    func testLocalFolderMovesToFSKitWhereAppDirectMountExists() {
        XCTAssertEqual(
            ESFilesystemExposure.decideEnable(currentMode: .fpe, blocker: .localFolder, fskitAvailable: true),
            .expose(mode: .fskit))
        XCTAssertEqual(
            ESFilesystemExposure.decideEnable(currentMode: .both, blocker: .localFolder, fskitAvailable: true),
            .expose(mode: .fskit), "the File Provider half of Both can never work for it")
    }

    func testLocalFolderAlreadyOnFSKitIsNeverRefused() {
        for fskit in [true, false] {
            XCTAssertEqual(
                ESFilesystemExposure.decideEnable(currentMode: .fskit, blocker: .localFolder, fskitAvailable: fskit),
                .expose(mode: .fskit), "fskit=\(fskit)")
        }
    }

    func testLocalFolderIsRefusedWithoutAppDirectMount() {
        XCTAssertEqual(
            ESFilesystemExposure.decideEnable(currentMode: .fpe, blocker: .localFolder, fskitAvailable: false),
            .refuse(.localFolder))
    }

    func testUnsupportedProviderIsStillRefusedInFileProviderModes() {
        for mode in [FilesystemIntegrationMode.fpe, .both] {
            XCTAssertEqual(
                ESFilesystemExposure.decideEnable(currentMode: mode, blocker: .unsupportedProvider, fskitAvailable: true),
                .refuse(.unsupportedProvider), "\(mode)")
        }
    }

    // MARK: - The icon's state

    func testFSKitOnlyRemoteShowsOnWhileExposed() {
        // Absent from the File Provider list by design, and mounted.
        XCTAssertTrue(ESFilesystemExposure.isSurfaced(mode: .fskit, exposed: true, inFileProviderList: false))
        XCTAssertFalse(ESFilesystemExposure.isSurfaced(mode: .fskit, exposed: false, inFileProviderList: false))
    }

    func testFileProviderModesFollowTheFileProviderList() {
        for mode in [FilesystemIntegrationMode.fpe, .both] {
            XCTAssertTrue(ESFilesystemExposure.isSurfaced(mode: mode, exposed: true, inFileProviderList: true))
            XCTAssertFalse(ESFilesystemExposure.isSurfaced(mode: mode, exposed: true, inFileProviderList: false),
                           "a never-enabled remote is exposed by default but not on")
        }
    }

    // MARK: - Messages

    func testRefusalMessagesNameWhatFailed() {
        let local = ESFilesystemExposure.refusalMessage(.localFolder)
        let provider = ESFilesystemExposure.refusalMessage(.unsupportedProvider)
        XCTAssertNotEqual(local, provider)
        for message in [local, provider] {
            XCTAssertFalse(message.localizedCaseInsensitiveContains("not available"),
                           "the old blanket wording said nothing about the cause: \(message)")
        }
    }

    // MARK: - Local-folder chain

    private let remotes: [String: [String: String]] = [
        // A Local Folder and a crypt over it — the shape the app creates.
        "__device_X__Vault": ["type": "alias", "remote": "/Users/me/Vault"],
        "__device_X__Vault-crypt": ["type": "crypt", "remote": "__device_X__Vault:enc", "password": "x"],
        // A crypt straight over a path, and over an external drive.
        "Bare": ["type": "crypt", "remote": "/Users/me/Bare", "password": "x"],
        "Quoted": ["type": "crypt", "remote": "\"/Volumes/Ark/Backups\"", "password": "x"],
        // A crypt over a cloud remote.
        "Cloud": ["type": "s3", "provider": "AWS"],
        "CloudCrypt": ["type": "crypt", "remote": "Cloud:bucket", "password": "x"],
        // A loop.
        "LoopA": ["type": "alias", "remote": "LoopB:"],
        "LoopB": ["type": "alias", "remote": "LoopA:"],
    ]

    func testCryptOverLocalFolderReachesTheAliasAndItsPath() {
        let chain = SharedData.localChain(of: "__device_X__Vault-crypt", in: remotes)
        XCTAssertEqual(chain.remotes, ["__device_X__Vault-crypt", "__device_X__Vault"])
        XCTAssertEqual(chain.localPath, "/Users/me/Vault")
    }

    func testCryptOverBarePathReachesThePath() {
        XCTAssertEqual(SharedData.localChain(of: "Bare", in: remotes).localPath, "/Users/me/Bare")
        XCTAssertEqual(SharedData.localChain(of: "Quoted", in: remotes).localPath, "/Volumes/Ark/Backups")
    }

    func testCloudCryptHasNoLocalPath() {
        let chain = SharedData.localChain(of: "CloudCrypt", in: remotes)
        XCTAssertEqual(chain.remotes, ["CloudCrypt", "Cloud"])
        XCTAssertNil(chain.localPath)
    }

    func testChainTerminatesOnALoop() {
        let chain = SharedData.localChain(of: "LoopA", in: remotes)
        XCTAssertEqual(chain.remotes, ["LoopA", "LoopB"])
        XCTAssertNil(chain.localPath)
    }

    func testConfigDumpParsing() {
        let parsed = SharedData.parseConfigDump(#"{"Bare":{"type":"crypt","remote":"/x","filename_encryption":"standard"}}"#)
        XCTAssertEqual(parsed?["Bare"]?["remote"], "/x")
        XCTAssertNil(SharedData.parseConfigDump("not json"))
        XCTAssertNil(SharedData.parseConfigDump(nil))
    }
}

#if os(iOS)
final class ESFilesystemExposureLocalFolderTests: XCTestCase {
    func testIOSFileProviderServesLocalFolders() {
        XCTAssertTrue(SharedData.fileProviderServesLocalFolders)
    }
}
#endif
