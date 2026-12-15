//
//  EditRemoteLogicTests.swift
//  EnterSpaceTests
//
//  The pure rules behind the Edit Remote screen: which schema options show and
//  in which section, what Save writes versus deletes (the password sentinel,
//  cleared fields, booleans), and the Google own-credentials rules.
//

import XCTest
@testable import EnterSpace

final class EditRemoteLogicTests: XCTestCase {

    /// Build schema options the way rclone's `config/providers` ships them.
    static func options(_ specs: [[String: Any]]) -> [ProviderOptions] {
        let data = try! JSONSerialization.data(withJSONObject: specs)
        return try! JSONDecoder().decode([ProviderOptions].self, from: data)
    }

    private func opt(_ name: String, required: Bool = false, advanced: Bool = false,
                     hide: Int = 0, password: Bool = false, type: String = "string") -> [String: Any] {
        ["Name": name, "Required": required, "Advanced": advanced, "Hide": hide,
         "IsPassword": password, "Type": type]
    }

    // MARK: Visible options

    func testHiddenOptionsNeverShowAndOrderFollowsFirstAppearance() {
        let all = Self.options([opt("b"), opt("hidden", hide: 1), opt("a"), opt("c")])
        XCTAssertEqual(EditRemoteLogic.uniqueOptions(all).map(\.name), ["b", "a", "c"])
    }

    func testRequiredVariantWinsWhenAnOptionIsListedTwice() {
        let all = Self.options([opt("region"), opt("endpoint"), opt("region", required: true)])
        let unique = EditRemoteLogic.uniqueOptions(all)
        XCTAssertEqual(unique.map(\.name), ["region", "endpoint"], "first-appearance position is kept")
        XCTAssertTrue(unique[0].optionRequired, "but the required definition replaces the optional one")
    }

    func testSectionsSplitRequiredOptionalAdvanced() {
        let unique = Self.options([
            opt("host", required: true), opt("port"), opt("timeout", advanced: true),
            opt("user", required: true, advanced: true),
        ])
        let sections = EditRemoteLogic.sections(for: unique, forcedRequired: [])
        XCTAssertEqual(sections[.required]?.map(\.name), ["host", "user"], "required wins over advanced")
        XCTAssertEqual(sections[.optional]?.map(\.name), ["port"])
        XCTAssertEqual(sections[.advanced]?.map(\.name), ["timeout"])
    }

    func testForcedNamesAreLiftedIntoRequired() {
        let unique = Self.options([opt("client_id"), opt("client_secret", advanced: true), opt("scope")])
        let sections = EditRemoteLogic.sections(for: unique, forcedRequired: ["client_id", "client_secret"])
        XCTAssertEqual(sections[.required]?.map(\.name), ["client_id", "client_secret"])
        XCTAssertEqual(sections[.optional]?.map(\.name), ["scope"])
        XCTAssertEqual(sections[.advanced]?.count, 0)
    }

    func testOAuthProvidersAreMatchedCaseInsensitively() {
        for type in ["drive", "OneDrive", "DROPBOX", "google cloud storage", "pcloud"] {
            XCTAssertTrue(EditRemoteLogic.requiresOAuth(type), type)
        }
        for type in ["s3", "sftp", "webdav", "crypt", ""] {
            XCTAssertFalse(EditRemoteLogic.requiresOAuth(type), type)
        }
    }

    // MARK: Save plan

    private let sentinel = StringOptionView.passwordPlaceholder

    func testUntouchedPasswordKeepsTheStoredSecret() {
        let plan = EditRemoteLogic.savePlan(
            params: ["pass": sentinel, "host": "example.com"],
            originalParams: ["pass": "obscured", "host": "example.com"],
            passwordFields: ["pass"], passwordFieldsWithValues: ["pass"], passwordSentinel: sentinel)
        XCTAssertNil(plan.updated["pass"], "the sentinel must never be written back as the password")
        XCTAssertEqual(plan.updated["host"] as? String, "example.com")
        XCTAssertTrue(plan.deleteKeys.isEmpty)
    }

    func testClearingAStoredPasswordDeletesItButClearingAnEmptyOneDoesNot() {
        let cleared = EditRemoteLogic.savePlan(
            params: ["pass": ""], originalParams: ["pass": "obscured"],
            passwordFields: ["pass"], passwordFieldsWithValues: ["pass"], passwordSentinel: sentinel)
        XCTAssertEqual(cleared.deleteKeys, ["pass"])
        XCTAssertTrue(cleared.updated.isEmpty)

        let neverSet = EditRemoteLogic.savePlan(
            params: ["pass": ""], originalParams: [:],
            passwordFields: ["pass"], passwordFieldsWithValues: [], passwordSentinel: sentinel)
        XCTAssertTrue(neverSet.deleteKeys.isEmpty, "nothing stored, nothing to delete")
        XCTAssertTrue(neverSet.updated.isEmpty)
    }

    func testTypingANewPasswordWritesIt() {
        let plan = EditRemoteLogic.savePlan(
            params: ["pass": "hunter2"], originalParams: ["pass": "obscured"],
            passwordFields: ["pass"], passwordFieldsWithValues: ["pass"], passwordSentinel: sentinel)
        XCTAssertEqual(plan.updated["pass"] as? String, "hunter2")
        XCTAssertTrue(plan.deleteKeys.isEmpty)
    }

    func testClearedPlainFieldsAreDeletedOnlyWhenTheyHadAValue() {
        let plan = EditRemoteLogic.savePlan(
            params: ["region": "", "endpoint": "", "acl": "private", "versions": true, "no_check": false],
            originalParams: ["region": "us-east-1"],
            passwordFields: [], passwordFieldsWithValues: [], passwordSentinel: sentinel)
        XCTAssertEqual(plan.deleteKeys, ["region"], "an empty field that never had a value is simply omitted")
        XCTAssertEqual(plan.updated["acl"] as? String, "private")
        XCTAssertEqual(plan.updated["versions"] as? Bool, true)
        XCTAssertEqual(plan.updated["no_check"] as? Bool, false, "an explicit false is a real choice")
        XCTAssertNil(plan.updated["endpoint"])
        XCTAssertNil(plan.updated["region"])
    }

    func testNonStringNonBoolValuesAreIgnored() {
        let plan = EditRemoteLogic.savePlan(
            params: ["n": 5, "list": ["a"]], originalParams: [:],
            passwordFields: [], passwordFieldsWithValues: [], passwordSentinel: sentinel)
        XCTAssertTrue(plan.updated.isEmpty)
        XCTAssertTrue(plan.deleteKeys.isEmpty)
    }

    // MARK: Google credentials

    func testGoogleCredentialsNeedBothHalvesAfterTrimming() {
        XCTAssertTrue(EditRemoteLogic.googleCredentialsEntered(["client_id": "id", "client_secret": "secret"]))
        XCTAssertFalse(EditRemoteLogic.googleCredentialsEntered(["client_id": "id"]))
        XCTAssertFalse(EditRemoteLogic.googleCredentialsEntered(["client_id": "  ", "client_secret": "secret"]))
        XCTAssertFalse(EditRemoteLogic.googleCredentialsEntered(["client_id": "id", "client_secret": ""]))
        XCTAssertFalse(EditRemoteLogic.googleCredentialsEntered([:]))
    }

    func testMissingGoogleCredentialsComesFromTheLoadedConfigOrThePendingFlag() {
        XCTAssertTrue(EditRemoteLogic.isMissingGoogleCredentials(originalParams: [:], reauthPending: false))
        XCTAssertTrue(EditRemoteLogic.isMissingGoogleCredentials(
            originalParams: ["client_id": "id", "client_secret": " "], reauthPending: false))
        XCTAssertFalse(EditRemoteLogic.isMissingGoogleCredentials(
            originalParams: ["client_id": "id", "client_secret": "s"], reauthPending: false))
        XCTAssertTrue(EditRemoteLogic.isMissingGoogleCredentials(
            originalParams: ["client_id": "id", "client_secret": "s"], reauthPending: true),
                      "a migration still pending keeps the notice up")
    }

    func testChangingEitherGoogleCredentialTriggersTheReauthChain() {
        let original = ["client_id": "id", "client_secret": "secret"]
        XCTAssertFalse(EditRemoteLogic.googleCredentialsChanged(
            params: ["client_id": " id ", "client_secret": "secret"], originalParams: original),
                       "whitespace is not a change")
        XCTAssertTrue(EditRemoteLogic.googleCredentialsChanged(
            params: ["client_id": "other", "client_secret": "secret"], originalParams: original))
        XCTAssertTrue(EditRemoteLogic.googleCredentialsChanged(
            params: ["client_id": "id", "client_secret": "rotated"], originalParams: original))
        XCTAssertTrue(EditRemoteLogic.googleCredentialsChanged(
            params: ["client_id": "id", "client_secret": "secret"], originalParams: [:]))
    }
}
