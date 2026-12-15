//
//  RemoteDisplayNamesTests.swift
//  EnterSpaceTests
//
//  The FSKit volume root shows remotes by display name, not by their internal
//  device-scoped rclone name (`__device_<uuid>__<name>`).
//

import XCTest
@testable import EnterSpace

final class RemoteDisplayNamesTests: XCTestCase {

    private let mac1 = "A97A4AF2-E262-4B74-AB54-8EE375EE1026"
    private let mac2 = "11111111-2222-3333-4444-555555555555"

    // MARK: - Prefix parsing

    /// The user's report: a crypt remote on a device-scoped remote showed up as
    /// `/Volumes/Enter Space/__device_A97A…__Securely-Encrypted`.
    func testReportedCryptRemoteShowsDisplayName() {
        let internalName = "__device_\(mac1)__Securely-Encrypted"
        let mapping = RemoteDisplayNames.mapping(for: [internalName])
        XCTAssertEqual(mapping.displayName(for: internalName), "Securely-Encrypted")
        XCTAssertEqual(mapping.internalName(for: "Securely-Encrypted"), internalName)
        XCTAssertTrue(mapping.isHiddenInternalName(internalName),
                      "the raw prefixed name must not also resolve")
    }

    /// Must parse exactly as the app's own display helper does.
    func testStripMatchesDeviceIdentifier() {
        let samples = [
            "__device_\(mac1)__Securely-Encrypted",
            "__device_x__Remote",
            "__device_abc__",
            "__device_",
            "__device_no-closing",
            "__device_a__b__c",
            "Plain",
            "",
        ]
        for s in samples {
            XCTAssertEqual(RemoteDisplayNames.stripDevicePrefix(s),
                           DeviceIdentifier.stripAnyDevicePrefix(from: s), s)
        }
    }

    // MARK: - Mapping

    func testPlainRemotesKeepTheirNames() {
        let mapping = RemoteDisplayNames.mapping(for: ["Dropbox", "pCloud"])
        XCTAssertEqual(mapping.displayName(for: "Dropbox"), "Dropbox")
        XCTAssertEqual(mapping.internalName(for: "pCloud"), "pCloud")
        XCTAssertFalse(mapping.isHiddenInternalName("Dropbox"))
    }

    /// A plain remote and a device-scoped one with the same display name: the
    /// plain one keeps the bare name, the device-scoped one gets the device tag.
    func testClashWithPlainRemoteTagsTheDeviceScopedOne() {
        let scoped = "__device_\(mac1)__Ark"
        let mapping = RemoteDisplayNames.mapping(for: [scoped, "Ark"])
        XCTAssertEqual(mapping.displayName(for: "Ark"), "Ark")
        XCTAssertEqual(mapping.displayName(for: scoped), "Ark (A97A4AF2)")
        XCTAssertEqual(mapping.internalName(for: "Ark (A97A4AF2)"), scoped)
        XCTAssertEqual(mapping.internalName(for: "Ark"), "Ark")
    }

    /// Two Macs' same-named folders: both get tagged, neither wins by order.
    func testClashBetweenDevicesTagsBoth() {
        let a = "__device_\(mac1)__Docs"
        let b = "__device_\(mac2)__Docs"
        let mapping = RemoteDisplayNames.mapping(for: [a, b])
        XCTAssertEqual(mapping.displayName(for: a), "Docs (A97A4AF2)")
        XCTAssertEqual(mapping.displayName(for: b), "Docs (11111111)")
        XCTAssertNil(mapping.internalName(for: "Docs"))
    }

    /// When even the tagged name is taken, fall back to the unique raw name.
    func testTaggedNameTakenFallsBackToInternalName() {
        let scoped = "__device_\(mac1)__Ark"
        let mapping = RemoteDisplayNames.mapping(for: [scoped, "Ark", "Ark (A97A4AF2)"])
        XCTAssertEqual(mapping.displayName(for: scoped), scoped)
        XCTAssertEqual(mapping.internalName(for: scoped), scoped)
        XCTAssertFalse(mapping.isHiddenInternalName(scoped))
    }

    /// An empty name after the prefix is not a legal path component.
    func testEmptyStrippedNameFallsBackToInternalName() {
        let scoped = "__device_\(mac1)__"
        let mapping = RemoteDisplayNames.mapping(for: [scoped])
        XCTAssertEqual(mapping.displayName(for: scoped), scoped)
    }

    func testMappingIsOrderIndependentAndBijective() {
        let names = [
            "__device_\(mac1)__Docs", "__device_\(mac2)__Docs", "Docs (A97A4AF2)",
            "__device_\(mac1)__Photos", "Photos", "Plain", "__device_\(mac2)__Solo",
        ]
        let forward = RemoteDisplayNames.mapping(for: names)
        let backward = RemoteDisplayNames.mapping(for: names.reversed())
        XCTAssertEqual(forward, backward)
        XCTAssertEqual(Set(forward.displayByInternal.values).count, names.count, "display names must be unique")
        for n in names {
            let shown = forward.displayName(for: n)
            XCTAssertTrue(RemoteDisplayNames.isLegalComponent(shown), shown)
            XCTAssertEqual(forward.internalName(for: shown), n)
        }
        XCTAssertEqual(forward.displayName(for: "__device_\(mac2)__Solo"), "Solo")
    }

    // MARK: - Characters that cannot appear in a folder name

    /// `/` can never be in a component; `:` is how Finder spells `/`. Both
    /// become `-`, and the folder still resolves back to the remote.
    func testSlashAndColonBecomeFolderSafe() {
        let slash = "__device_\(mac1)__Photos/Raw"
        let colon = "__device_\(mac1)__Work: Q4"
        let mapping = RemoteDisplayNames.mapping(for: [slash, colon])
        XCTAssertEqual(mapping.displayName(for: slash), "Photos-Raw")
        XCTAssertEqual(mapping.displayName(for: colon), "Work- Q4")
        XCTAssertEqual(mapping.internalName(for: "Photos-Raw"), slash)
        XCTAssertEqual(mapping.internalName(for: "Work- Q4"), colon)
        for shown in mapping.displayByInternal.values {
            XCTAssertFalse(shown.contains("/"), shown)
            XCTAssertFalse(shown.contains(":"), shown)
        }
    }

    func testControlCharactersAreDroppedAndWhitespaceTrimmed() {
        XCTAssertEqual(RemoteDisplayNames.folderSafeName("  A\u{0}B\nC  "), "ABC")
        XCTAssertEqual(RemoteDisplayNames.folderSafeName("a/b:c"), "a-b-c")
        XCTAssertEqual(RemoteDisplayNames.folderSafeName("Securely-Encrypted"), "Securely-Encrypted")
    }

    /// Two names that only differ by an illegal character collapse to the same
    /// folder-safe name: both are tagged, deterministically.
    func testSanitisedNamesThatClashAreDisambiguated() {
        let a = "__device_\(mac1)__A/B"
        let b = "__device_\(mac2)__A:B"
        let forward = RemoteDisplayNames.mapping(for: [a, b])
        XCTAssertEqual(forward, RemoteDisplayNames.mapping(for: [b, a]))
        XCTAssertEqual(forward.displayName(for: a), "A-B (A97A4AF2)")
        XCTAssertEqual(forward.displayName(for: b), "A-B (11111111)")
    }

    /// A sanitised device-scoped name that lands on a plain remote's name
    /// yields to the plain remote.
    func testSanitisedNameClashingWithPlainRemote() {
        let scoped = "__device_\(mac1)__A/B"
        let mapping = RemoteDisplayNames.mapping(for: [scoped, "A-B"])
        XCTAssertEqual(mapping.displayName(for: "A-B"), "A-B")
        XCTAssertEqual(mapping.displayName(for: scoped), "A-B (A97A4AF2)")
    }

    /// A name made only of illegal characters still gets a legal, unique folder.
    func testNameOfOnlyIllegalCharactersStaysLegal() {
        let scoped = "__device_\(mac1)__/"
        let mapping = RemoteDisplayNames.mapping(for: [scoped])
        let shown = mapping.displayName(for: scoped)
        XCTAssertTrue(RemoteDisplayNames.isLegalComponent(shown), shown)
        XCTAssertEqual(mapping.internalName(for: shown), scoped)
    }

    /// The owner's volume: ten plain cloud remotes plus the device-scoped
    /// crypt. Every folder is the name the app's storage list shows.
    func testOwnersVolumeShowsAppDisplayNames() {
        let crypt = "__device_\(mac1)__Securely-Encrypted"
        let names = ["Google", "PCloud", "PCloud Syncs", "FORTRESS", "E2", "DC B2",
                     "DC Fileserver", "OneDrive", "S3", crypt]
        let mapping = RemoteDisplayNames.mapping(for: names)
        for n in names {
            XCTAssertEqual(mapping.displayName(for: n), RemoteDisplayNames.stripDevicePrefix(n))
            XCTAssertFalse(mapping.displayName(for: n).hasPrefix("__device_"))
        }
    }

    // MARK: - Renaming a remote carries its filesystem settings

    func testRenamingRemoteMovesItsIntegrationConfig() {
        let oldName = "__device_\(mac1)__Securely-Encrypted"
        let newName = "__device_\(mac1)__Vault"
        let configs = [
            RemoteFilesystemIntegrationConfig(remoteName: oldName, mode: .fskit),
            RemoteFilesystemIntegrationConfig(remoteName: "Google", mode: .both),
            RemoteFilesystemIntegrationConfig(remoteName: newName, mode: .fpe), // stale
        ]
        let moved = SharedData.renamingRemote(in: configs, from: oldName, to: newName)
        XCTAssertEqual(moved.count, 2)
        XCTAssertEqual(moved.first { $0.remoteName == newName }?.mode, .fskit)
        XCTAssertNil(moved.first { $0.remoteName == oldName })
        XCTAssertEqual(moved.first { $0.remoteName == "Google" }?.mode, .both)
        // Unknown old name: untouched.
        XCTAssertEqual(SharedData.renamingRemote(in: configs, from: "Nope", to: "X"), configs)
    }

    #if os(macOS)
    // MARK: - Which registration of the module is ours

    func testForeignModuleCopiesAreSeparatedFromOurs() {
        let own = URL(fileURLWithPath: "/Applications/Enter Space.app/Contents/Extensions/EnterSpaceFSKit.appex")
        let parked = URL(fileURLWithPath:
            "/Users/x/Scratch/EnterSpace-7.0.7-prev.app/Contents/Extensions/EnterSpaceFSKit.appex")
        let copies = [
            FSKitDirectMount.ModuleCopy(url: parked, isEnabled: true),
            FSKitDirectMount.ModuleCopy(url: URL(fileURLWithPath: own.path + "/"), isEnabled: false),
        ]
        let split = FSKitDirectMount.partitionModuleCopies(copies, ownAppex: own)
        XCTAssertEqual(split.own?.isEnabled, false, "our own copy's consent decides, not the parked one's")
        XCTAssertEqual(split.foreign.map(\.url.path), [parked.path])

        let onlyParked = FSKitDirectMount.partitionModuleCopies([copies[0]], ownAppex: own)
        XCTAssertNil(onlyParked.own)
        XCTAssertEqual(onlyParked.foreign.count, 1)

        let noOwn = FSKitDirectMount.partitionModuleCopies(copies, ownAppex: nil)
        XCTAssertEqual(noOwn.foreign.count, 2)
    }
    #endif
}
