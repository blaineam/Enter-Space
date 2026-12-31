//
//  EnterSpaceSuiteRules.swift
//  Enter Space
//
//  Enter Space's side of the Miller Suite as pure rules (no UI, Keychain or network), so unit
//  tests can run them. EnterSpaceSuite.swift wires them to the App Store and the package's standard stores.
//

import Foundation
import MillerSuite

nonisolated enum EnterSpaceSuiteConfig {
    /// Enter Space's bundle id on iPhone, iPad, Mac and Apple TV.
    static let bundleID = "com.blainemiller.ReSpace"
    /// The plans sold here: Suite and Ultimate. Prices come from StoreKit only.
    static var productIDs: [String] { StoreKitSuiteSource.productIDs(bundleID: bundleID, family: .utility) }
}

/// The bundle plan a person holds.
nonisolated struct EnterSpaceSuitePlan: Equatable, Sendable {
    var tier: SuiteTier
    var isLifetime: Bool
}

nonisolated enum EnterSpaceSuiteRules {
    /// The private app list, plus Enter Space itself: a plan bought here works even in a build without the list.
    static func catalog(registryJSON: Data?) -> SuiteCatalog {
        var catalog = registryJSON.flatMap { try? SuiteCatalog(registryJSON: $0) } ?? SuiteCatalog()
        catalog.families[EnterSpaceSuiteConfig.bundleID] = .utility
        return catalog
    }

    /// The plan that covers the most: the highest tier, and for equal tiers the one paid once.
    /// Someone can hold two, and the record that ends last is not always the widest.
    static func widest(_ plans: [EnterSpaceSuitePlan]) -> EnterSpaceSuitePlan? {
        plans.max { ($0.tier, $0.isLifetime ? 1 : 0) < ($1.tier, $1.isLifetime ? 1 : 0) }
    }

    /// What a refresh says. A record that could not be read is not a "no" (nil); one that was read
    /// and does not count (expired, refunded, wrong app: `verify:` errors) is.
    static func answer(covers: Bool, errors: [String]) -> Bool? {
        if covers { return true }
        return errors.contains { !$0.hasPrefix("verify:") } ? nil : false
    }

    /// Membership after a refresh: an unreadable answer keeps what was known.
    static func membership(answer: Bool?, was: Bool) -> Bool { answer ?? was }

    /// Whether a confirmation from an earlier launch still counts while this one has no answer.
    /// Bounded, and a time in the future never counts.
    static func confirmationStands(_ confirmed: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(confirmed)
        return age >= 0 && age < 7 * 24 * 3600
    }
}
