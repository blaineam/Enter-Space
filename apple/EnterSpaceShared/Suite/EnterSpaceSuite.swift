//
//  EnterSpaceSuite.swift
//  Enter Space
//
//  The Miller Suite check: a Suite or Ultimate plan, bought here or in another of the owner's apps,
//  unlocks Enter Space. It is decided on this device from Apple-signed purchase records, shared
//  through the Suite keychain groups and the person's own iCloud. It only adds a way to be
//  unlocked; Enter Space's own purchases are untouched.
//

import Foundation
import CryptoKit
import os
import StoreKit
import MillerSuite

/// Refuses every chain. Used when the bundled Apple root is missing, so nothing is trusted by accident.
private nonisolated struct DenyAllSuiteTrust: SuiteTrust {
    func leafKey(chain: [Data], at date: Date) throws -> P256.Signing.PublicKey { throw SuiteError.untrustedChain }
}

#if DEBUG
private let suiteLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "MillerSuite")
#endif

@MainActor
final class EnterSpaceSuite {
    static let shared = EnterSpaceSuite()

    private struct Accesses: Sendable {
        /// Keychain and this app's own purchases: quick, works offline.
        let local: SuiteAccess
        /// The same plus iCloud, which carries a plan to the person's other devices.
        let full: SuiteAccess
    }
    /// nil where the Suite check is switched off (tests and capture runs).
    private let setup: Accesses?

    private init() {
        // Tests and capture runs never reach the real keychain, iCloud or StoreKit.
        guard !ESKeychain.isTestProcess, !ESUITestMode.isActive, !SubscriptionManager.suppressStoreKitForQA else {
            setup = nil
            return
        }
        let trust: SuiteTrust
        if let url = Bundle.main.url(forResource: "AppleRootCA-G3", withExtension: "cer"), let der = try? Data(contentsOf: url) {
            trust = AppleChainTrust(rootCertificateDER: der)
        } else {
            trust = DenyAllSuiteTrust()
        }
        let registry = Bundle.main.url(forResource: "MillerSuiteRegistry", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }
        let catalog = EnterSpaceSuiteRules.catalog(registryJSON: registry)
        let bundleID = EnterSpaceSuiteConfig.bundleID

        setup = Accesses(local: SuiteAccess.standard(bundleID: bundleID, catalog: catalog, trust: trust, cloud: false),
                         full: SuiteAccess.standard(bundleID: bundleID, catalog: catalog, trust: trust))
        #if DEBUG
        for problem in SuiteSharing.configurationProblems() {
            suiteLogger.error("\(problem, privacy: .public)")
        }
        #endif
    }

    /// Whether this device alone can already say a plan covers Enter Space.
    func coversLocally() async -> Bool {
        guard let local = setup?.local else { return false }
        await local.refresh()
        return await local.covers(bundleID: EnterSpaceSuiteConfig.bundleID)
    }

    /// The Suite or Ultimate plan running for this person, if one can be read. It may be a games plan.
    func currentPlan() async -> EnterSpaceSuitePlan? {
        guard let full = setup?.full else { return nil }
        await full.refresh()
        var plans: [EnterSpaceSuitePlan] = []
        if let entitlement = await full.current, entitlement.isActive(at: Date()) {
            plans.append(EnterSpaceSuitePlan(tier: entitlement.tier, isLifetime: entitlement.isLifetime))
        }
        // `current` is one record. Every plan bought in this app counts too.
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                  transaction.expirationDate.map({ $0 > Date() }) ?? true,
                  let id = SuiteProductID.parse(transaction.productID),
                  id.belongs(to: EnterSpaceSuiteConfig.bundleID) else { continue }
            plans.append(EnterSpaceSuitePlan(tier: id.tier, isLifetime: id.isLifetime))
        }
        return EnterSpaceSuiteRules.widest(plans)
    }

    /// Reads every source and shares the best record. nil when it could not be read.
    @discardableResult
    func covers() async -> Bool? {
        guard let full = setup?.full else { return false }
        await full.refresh()
        let covers = await full.covers(bundleID: EnterSpaceSuiteConfig.bundleID)
        return EnterSpaceSuiteRules.answer(covers: covers, errors: await full.lastErrors)
    }
}
