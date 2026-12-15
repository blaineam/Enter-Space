//
//  RemotePresetTests.swift
//  EnterSpaceTests
//
//  The "pCloud (SFTP)" preset in Add Remote: where it sits in the picker,
//  which SFTP options it hides and requires, and the exact `config/create`
//  payload it produces — then that payload given to the hermetic rclone, so
//  the remote it makes is read back as an ordinary `sftp` remote on pCloud's
//  gateway with the password obscured. The owner's rclone.conf is never
//  touched: the harness's temp conf is the only config this process sees.
//

import XCTest
import SwiftUI
@testable import EnterSpace

final class RemotePresetTests: XCTestCase {

    private var pcloud: RemotePreset { RemotePreset.pcloudSFTP }

    private func provider(_ type: String, options: [ProviderOptions]? = nil) -> Provider {
        Provider(name: type, description: type.capitalized, prefix: type, options: options)
    }

    // MARK: - Catalogue

    func testLookupIsByIdCaseInsensitivelyAndNeverMatchesARealType() {
        XCTAssertEqual(RemotePreset.preset(for: "pcloud-sftp")?.id, "pcloud-sftp")
        XCTAssertEqual(RemotePreset.preset(for: "PCloud-SFTP")?.id, "pcloud-sftp")
        for type in ["sftp", "pcloud", "", "pcloud sftp"] {
            XCTAssertNil(RemotePreset.preset(for: type), type)
            XCTAssertFalse(RemotePreset.isPreset(type), type)
        }
    }

    func testPCloudPresetIsAPlainSFTPRemoteOnTheGateway() {
        XCTAssertEqual(pcloud.baseType, "sftp")
        XCTAssertEqual(pcloud.fixedParameters, ["port": "22"])
        XCTAssertEqual(pcloud.hostChoices.map(\.host), ["sftp.pcloud.com", "esftp.pcloud.com"])
        XCTAssertEqual(pcloud.defaultHostChoiceID, "us", "US gateway unless the person picks Europe")
        XCTAssertEqual(pcloud.requiredOptions, ["user", "pass"])
        XCTAssertTrue(pcloud.hiddenOptions.isSuperset(of: ["host", "port", "key_file", "key_pem", "pubkey_file"]),
                      "the prefilled host and port and the key options the gateway cannot use stay out of the form")
        XCTAssertFalse(pcloud.hiddenOptions.contains("user"))
        XCTAssertFalse(pcloud.hiddenOptions.contains("pass"))
        XCTAssertTrue(pcloud.supportsInPlaceEdits)
        XCTAssertEqual(pcloud.footer.count, 3, "in-place edits, no Crypto folder, first-login email")
        XCTAssertEqual(pcloud.iconProvider, "pcloud")
        XCTAssertEqual(Provider.iconAsset(for: "pcloud-sftp"), Provider.iconAsset(for: "pcloud"))
        XCTAssertEqual(Provider.displayName(for: "pcloud-sftp"), "pCloud (SFTP)")
    }

    // MARK: - The picker

    func testPickerListsThePresetRightAfterPCloudWithTheSFTPSchema() {
        let sftpOptions = EditRemoteLogicTests.options([["Name": "host", "Required": true], ["Name": "user"]])
        let list = RemotePreset.pickerProviders(from: [
            provider("drive"), provider("pcloud"), provider("mega"), provider("sftp", options: sftpOptions),
        ])
        XCTAssertEqual(list.map(\.name), ["drive", "pcloud", "pcloud-sftp", "mega", "sftp"])
        let entry = list[2]
        XCTAssertEqual(entry.description, "pCloud (SFTP)")
        XCTAssertEqual(entry.typeKey, "pcloud-sftp", "the picker hands this key to the options form")
        XCTAssertEqual(entry.options?.map(\.name), ["host", "user"], "the form renders SFTP's own schema")
    }

    func testPickerFallsBackToAfterSFTPWhenThereIsNoNativePCloud() {
        let list = RemotePreset.pickerProviders(from: [provider("sftp"), provider("smb")])
        XCTAssertEqual(list.map(\.name), ["sftp", "pcloud-sftp", "smb"])
    }

    func testPickerLeavesThePresetOutWithoutTheSFTPBackendAndIsIdempotent() {
        XCTAssertEqual(RemotePreset.pickerProviders(from: [provider("pcloud"), provider("drive")]).map(\.name),
                       ["pcloud", "drive"])
        let once = RemotePreset.pickerProviders(from: [provider("pcloud"), provider("sftp")])
        let twice = RemotePreset.pickerProviders(from: once)
        XCTAssertEqual(twice.map(\.name), once.map(\.name), "rebuilding from a list that already has the preset adds nothing")
    }

    func testPickerMatchesSFTPByTypeKeyWhenRcloneLeavesItsPrefixEmpty() {
        // rclone's providers JSON ships SFTP with Prefix "" (see Provider.typeKey).
        let list = RemotePreset.pickerProviders(from: [Provider(name: "sftp", description: "SSH/SFTP", prefix: "", options: nil)])
        XCTAssertEqual(list.map(\.name), ["sftp", "pcloud-sftp"])
    }

    // MARK: - What rclone gets

    func testResolveMakesAnSFTPRemoteOnTheChosenGatewayAndDropsTheHiddenOptions() {
        let typed: [String: Any] = [
            "user": "pat@example.com", "pass": "hunter2",
            "host": "typed-by-nobody.example", "port": "2222",       // hidden: the schema's own fields
            "key_file": "/Users/pat/.ssh/id_ed25519",                // hidden: no keys on the gateway
            "disable_hashcheck": true,                                // an Advanced option kept as typed
            "chunk_size": "",                                         // empty strings are not written
        ]
        let us = pcloud.resolve(params: typed, hostChoiceID: "us")
        XCTAssertEqual(us.type, "sftp")
        XCTAssertEqual(us.parameters, [
            "host": "sftp.pcloud.com", "port": "22",
            "user": "pat@example.com", "pass": "hunter2",
            "disable_hashcheck": "true",
        ])
        let eu = pcloud.resolve(params: typed, hostChoiceID: "eu")
        XCTAssertEqual(eu.parameters["host"], "esftp.pcloud.com")
        XCTAssertEqual(eu.parameters["port"], "22")
    }

    func testResolveFallsBackToTheDefaultGatewayForAnUnknownChoice() {
        let resolved = pcloud.resolve(params: ["user": "u", "pass": "p"], hostChoiceID: "")
        XCTAssertEqual(resolved.parameters["host"], "sftp.pcloud.com")
    }

    func testMissingRequiredNamesTheEmptyFieldsInFormOrder() {
        XCTAssertEqual(pcloud.missingRequired(in: [:]), ["user", "pass"])
        XCTAssertEqual(pcloud.missingRequired(in: ["user": "  ", "pass": "x"]), ["user"])
        XCTAssertEqual(pcloud.missingRequired(in: ["user": "pat@example.com", "pass": "x"]), [])
    }

    // MARK: - Through rclone

    /// The resolved payload, sent exactly the way `RcloneManager.createRemote`
    /// sends it (`config/create` with `obscure: true`), lands in the hermetic
    /// conf as a working `sftp` section: pCloud's host, port 22, the email as
    /// user, and the password obscured so that rclone's own reveal gives it
    /// back. Nothing connects to pCloud: creating an sftp remote is a config
    /// write, the first connection happens on first use.
    func testCreatedRemoteReadsBackAsSFTPOnPCloudWithAnObscuredPassword() async throws {
        let harness = HermeticRclone.shared
        try harness.requireRC()
        harness.reloadConfig()
        let name = "preset-\(UUID().uuidString.prefix(8))"
        defer {
            Task { _ = try? await harness.rc("config/delete", ["name": name]) }
        }

        let resolved = pcloud.resolve(params: ["user": "pat@example.com", "pass": "correct horse"], hostChoiceID: "eu")
        _ = try await harness.rc("config/create", [
            "name": name, "type": resolved.type, "parameters": resolved.parameters,
            "obscure": true, "opt": ["nonInteractive": true],
        ])

        let section = try await harness.rc("config/get", ["name": name])
        XCTAssertEqual(section["type"] as? String, "sftp")
        XCTAssertEqual(section["host"] as? String, "esftp.pcloud.com")
        XCTAssertEqual(section["port"] as? String, "22")
        XCTAssertEqual(section["user"] as? String, "pat@example.com")
        let stored = try XCTUnwrap(section["pass"] as? String)
        XCTAssertNotEqual(stored, "correct horse", "the password is obscured in the conf")
        XCTAssertEqual(RcloneObscure.reveal(stored), "correct horse")
        XCTAssertNil(section["key_file"])

        // The conf on disk says the same: the section is an ordinary sftp one.
        let conf = try String(contentsOf: harness.confURL, encoding: .utf8)
        XCTAssertTrue(conf.contains("[\(name)]\n"), "section written")
        XCTAssertTrue(conf.contains("type = sftp"))
        XCTAssertTrue(conf.contains("host = esftp.pcloud.com"))
        XCTAssertFalse(conf.contains("correct horse"), "never the clear password")

        _ = try await harness.rc("config/delete", ["name": name])
        harness.resetConfigFile()
    }
}

// MARK: - The form

private struct PresetOptionsHarness: View {
    @Environment(\.dismiss) private var dismiss
    let options: [ProviderOptions]

    var body: some View {
        RemoteOptionsView(chosenName: "My pCloud", providerName: "pcloud-sftp", allOptions: options,
                          dismiss: dismiss, expandAllSections: true)
    }
}

@MainActor
final class RemotePresetFormTests: XCTestCase {

    private var stores: TestSharedStores!
    private var rclone: RcloneManager!

    override func setUp() async throws {
        try await super.setUp()
        stores = TestSharedStores()
        rclone = RcloneManager()
    }

    override func tearDown() async throws {
        stores?.uninstall()
        rclone = nil
        try await super.tearDown()
    }

    /// SFTP's schema as rclone ships it, trimmed to the options that matter.
    private var sftpOptions: [ProviderOptions] {
        [
            makeProviderOption("host", required: true),
            makeProviderOption("user"),
            makeProviderOption("port", type: "int", def: "22"),
            makeProviderOption("pass", password: true),
            makeProviderOption("key_file"),
            makeProviderOption("disable_hashcheck", advanced: true, type: "bool"),
        ]
    }

    func testPresetScreenRendersWithTheRegionPickerAndFooter() async {
        let screen = PresetOptionsHarness(options: sftpOptions).environmentObject(rclone)
        await ViewHost.session(screen, size: CGSize(width: 700, height: 1600)) { host in
            await host.settleUntil(maxSpins: 20) { false }
            XCTAssertGreaterThan(host.renderedViewCount, 10)
        }
    }
}
