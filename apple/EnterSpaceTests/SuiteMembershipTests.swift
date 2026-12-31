//
//  SuiteMembershipTests.swift
//  EnterSpaceTests
//
//  Who the Miller Suite unlocks. Stub signatures stand in for Apple's certificate chain.
//

import CryptoKit
import MillerSuite
import XCTest
@testable import EnterSpace

private struct StubSuiteTrust: SuiteTrust {
    let key: P256.Signing.PublicKey
    func leafKey(chain: [Data], at date: Date) throws -> P256.Signing.PublicKey { key }
}

private struct StubOwnPurchases: SuiteOwnSource {
    let pairs: [SuiteJWSPair]
    func currentTransactions() async -> [SuiteJWSPair] { pairs }
}

final class SuiteMembershipTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let key = P256.Signing.PrivateKey()
    private let ownID = EnterSpaceSuiteConfig.bundleID
    private let otherID = "org.example.OtherApp"

    private var registry: Data {
        Data(#"{"utilities": ["org.example.OtherApp"], "games": ["org.example.Game"]}"#.utf8)
    }

    private func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func purchase(of bundle: String, tier: String, expiresIn: TimeInterval = 86_400) throws -> SuiteJWSPair {
        let header = try JSONSerialization.data(withJSONObject: ["alg": "ES256", "x5c": ["AAAA", "BBBB"]])
        let body = try JSONSerialization.data(withJSONObject: [
            "bundleId": bundle, "productId": "\(bundle).suite.\(tier).yearly", "originalTransactionId": "1",
            "environment": "Production", "expiresDate": now.addingTimeInterval(expiresIn).timeIntervalSince1970 * 1000,
        ] as [String: Any])
        let input = encode(header) + "." + encode(body)
        let signature = try key.signature(for: Data(input.utf8))
        return SuiteJWSPair(transaction: input + "." + encode(signature.rawRepresentation), renewal: nil)
    }

    private func covers(_ pair: SuiteJWSPair, registry: Data?) async -> Bool {
        let clock = now
        let catalog = EnterSpaceSuiteRules.catalog(registryJSON: registry)
        let verifier = SuiteVerifier.forThisBuild(trust: StubSuiteTrust(key: key.publicKey),
                                                  allowedBundleIDs: catalog.sellingBundleIDs.union([ownID]))
        let access = SuiteAccess(verifier: verifier, stores: [InMemoryEntitlementStore()],
                                 own: StubOwnPurchases(pairs: [pair]), catalog: catalog, clock: { clock })
        await access.refresh()
        return await access.covers(bundleID: ownID)
    }

    func testPlanBoughtHereUnlocksEvenWithoutTheAppList() async throws {
        for tier in ["suite", "ultimate"] {
            let covered = await covers(try purchase(of: ownID, tier: tier), registry: nil)
            XCTAssertTrue(covered, tier)
        }
    }

    func testPlanBoughtInAnotherAppNeedsTheAppList() async throws {
        let pair = try purchase(of: otherID, tier: "suite")
        let with = await covers(pair, registry: registry)
        let without = await covers(pair, registry: nil)
        XCTAssertTrue(with)
        XCTAssertFalse(without)
    }

    func testGamesBundleAndLapsedPlansDoNotUnlock() async throws {
        let games = await covers(try purchase(of: ownID, tier: "playerwon"), registry: registry)
        let lapsed = await covers(try purchase(of: ownID, tier: "suite", expiresIn: -86_400), registry: registry)
        XCTAssertFalse(games)
        XCTAssertFalse(lapsed)
    }

    /// The package derives its keychain groups and iCloud container from the Info.plist identifier,
    /// and each build's signed entitlements have to list them.
    func testEveryPlatformCanShareAPlan() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let prefix = "$(AppIdentifierPrefix)"
        // Spelled out: these are what the other apps use, and what earlier builds already wrote.
        let shared = try XCTUnwrap(SuiteSharing.Identifiers(base: "com.blainemiller.suite"))
        for path in ["EnterSpace/Info.plist", "EnterSpaceTV/Info.plist"] {
            let file = repo.appendingPathComponent(path)
            // Reads the source tree, which the QA VM guest does not have (it only runs the built tests).
            try XCTSkipUnless(FileManager.default.fileExists(atPath: file.path), "no source tree")
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: Data(contentsOf: file), format: nil) as? [String: Any], path)
            XCTAssertEqual(plist[SuiteSharing.identifierInfoKey] as? String, shared.base, path)
            XCTAssertEqual(plist[SuiteSharing.cloudInfoKey] as? Bool, true, path)
        }
        for path in ["EnterSpace/EnterSpace.entitlements", "EnterSpace/EnterSpace-iOS.entitlements",
                     "EnterSpaceTV/EnterSpaceTV.entitlements"] {
            let file = repo.appendingPathComponent(path)
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: Data(contentsOf: file), format: nil) as? [String: Any], path)
            let groups = try XCTUnwrap(plist["keychain-access-groups"] as? [String], path)
            XCTAssertEqual(groups.first, prefix + ownID, path)
            for group in [shared.keychainGroup, shared.legacyKeychainGroup] {
                XCTAssertTrue(groups.contains(prefix + group), "\(path): \(group)")
            }
            let containers = plist["com.apple.developer.icloud-container-identifiers"] as? [String]
            XCTAssertEqual(containers?.contains(shared.cloudContainer), true, path)
            let services = plist["com.apple.developer.icloud-services"] as? [String]
            XCTAssertEqual(services?.contains("CloudKit"), true, path)
        }
    }

    func testAnUnreadableRecordNeverTakesAccessAway() {
        XCTAssertEqual(EnterSpaceSuiteRules.answer(covers: true, errors: ["cloudkit: offline"]), true)
        XCTAssertEqual(EnterSpaceSuiteRules.answer(covers: false, errors: ["verify: expired"]), false)
        XCTAssertNil(EnterSpaceSuiteRules.answer(covers: false, errors: ["keychain: locked"]))
        XCTAssertTrue(EnterSpaceSuiteRules.membership(answer: nil, was: true))
        XCTAssertFalse(EnterSpaceSuiteRules.membership(answer: false, was: true))
        XCTAssertFalse(EnterSpaceSuiteRules.membership(answer: nil, was: false))
    }

    func testAnEarlierConfirmationStandsForAWeek() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(EnterSpaceSuiteRules.confirmationStands(now.addingTimeInterval(-6 * 24 * 3600), now: now))
        XCTAssertFalse(EnterSpaceSuiteRules.confirmationStands(now.addingTimeInterval(-8 * 24 * 3600), now: now))
        XCTAssertFalse(EnterSpaceSuiteRules.confirmationStands(now.addingTimeInterval(60), now: now))
    }

    func testPlansOnSaleAreSuiteAndUltimate() {
        XCTAssertEqual(Set(EnterSpaceSuiteConfig.productIDs), Set([
            "suite.monthly", "suite.yearly", "ultimate.monthly", "ultimate.yearly", "ultimate.lifetime",
        ].map { "\(ownID).suite.\($0)" }))
        // The app's own plans are a separate list and stay as they were.
        XCTAssertTrue(SubscriptionRules.subscriptionProductIDs.isDisjoint(with: EnterSpaceSuiteConfig.productIDs))
    }

    @MainActor
    func testPlansScreenHasNoWarmAccentAndCarriesTheSupportNote() {
        XCTAssertEqual(SuiteShowcaseStyle.enterSpace.dark.forbiddenColors, [])
        XCTAssertEqual(SuiteShowcaseContent.enterSpace().supportNote, SuiteSupportNote.string)
    }
}
