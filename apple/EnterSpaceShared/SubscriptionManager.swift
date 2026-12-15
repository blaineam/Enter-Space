//
//  SubscriptionManager.swift
//  Enter Space
//
//  Manages subscription state using StoreKit 2.
//  Supports monthly, yearly, and lifetime purchases; the 7-day free trial is on the yearly plan only.
//  Grandfathers users who purchased the app before subscription pricing was introduced,
//  determined entirely from StoreKit transaction history (no local flags or iCloud KV).
//

import Foundation
import StoreKit
import Combine
import CryptoKit

// MARK: - Product Identifiers

enum SubscriptionProduct: String, CaseIterable {
    case monthly  = "com.blainemiller.ReSpace.monthly"
    case yearly   = "com.blainemiller.ReSpace.yearly"
    case lifetime = "com.blainemiller.ReSpace.lifetime"

    var displayName: String {
        switch self {
        case .monthly:  return "Monthly"
        case .yearly:   return "Yearly"
        case .lifetime: return "Lifetime"
        }
    }
}

// MARK: - Subscription Status

enum SubscriptionStatus: Equatable {
    case subscribed
    case grandfathered
    case notSubscribed
    case loading

    var isUnlocked: Bool {
        self == .subscribed || self == .grandfathered
    }
}

// MARK: - Entitlement Rules

/// The pure decisions behind `SubscriptionManager`, separated from StoreKit so
/// they can be unit tested: who is grandfathered, which entitlement unlocks
/// the app, and the signed Keychain cache of a verified original version.
enum SubscriptionRules {
    /// The version where subscriptions were introduced.
    /// Users whose originalAppVersion is earlier than this are grandfathered.
    static let subscriptionIntroVersion = "4.0.0"
    static let subscriptionIntroBuild = "525"

    /// Product IDs that are part of the subscription system.
    static let subscriptionProductIDs = Set(SubscriptionProduct.allCases.map(\.rawValue))

    /// True when `originalAppVersion` predates subscriptions. A dotted value
    /// is a marketing version (macOS); a bare number is a build (iOS).
    static func isGrandfathered(originalAppVersion version: String) -> Bool {
        if version.contains(".") {
            return version.compare(subscriptionIntroVersion, options: .numeric) == .orderedAscending
        }
        return version.compare(subscriptionIntroBuild, options: .numeric) == .orderedAscending
    }

    /// App-group key holding when the app last confirmed access, read by the Files
    /// extension's gate. FileProviderLogic.subscriptionLastActiveKey must match (a test
    /// asserts it): FileProviderLogic is not compiled for tvOS, so it can't be shared.
    static let lastActiveKey = "EnterSpace_SubscriptionLastActiveAt"

    /// Whether a verified current entitlement unlocks the app: one of our
    /// products, and either non-expiring (lifetime) or not yet expired.
    static func grantsAccess(productID: String, expirationDate: Date?, now: Date) -> Bool {
        guard subscriptionProductIDs.contains(productID) else { return false }
        guard let expirationDate else { return true }
        return expirationDate > now
    }

    /// "version:hex(HMAC-SHA256(version))" as stored in the Keychain.
    /// `key` is a random per-install key (see `SubscriptionManager.cacheKey`),
    /// so a payload copied from another device or written by hand fails.
    static func signedCachePayload(version: String, key: SymmetricKey) -> String {
        "\(version):\(hmacHex(version, key: key))"
    }

    /// The version in a cached payload, or nil when it is malformed or its
    /// HMAC doesn't match (tampered).
    static func verifiedCachedVersion(_ payload: String, key: SymmetricKey) -> String? {
        guard let separatorIndex = payload.lastIndex(of: ":") else { return nil }
        let version = String(payload[payload.startIndex..<separatorIndex])
        let storedHMAC = String(payload[payload.index(after: separatorIndex)...])
        return storedHMAC == hmacHex(version, key: key) ? version : nil
    }

    private static func hmacHex(_ version: String, key: SymmetricKey) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(version.utf8), using: key)
            .map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Subscription Manager

@MainActor
class SubscriptionManager: ObservableObject {

    static let shared = SubscriptionManager()

    // MARK: - Published State

    @Published private(set) var status: SubscriptionStatus = .loading {
        didSet {
            // Sync subscription state to app group UserDefaults so the File Provider
            // Extension (which runs as a separate process) can check access.
            // `.loading` is "not known yet", not "not subscribed": writing false for it
            // made the extension answer notAuthenticated (a domain-level error that
            // pauses the Files location) on every app launch until StoreKit replied.
            if status != .loading {
                SharedData.defaultsGroup?.set(status.isUnlocked, forKey: "EnterSpace_SubscriptionActive")
                if status.isUnlocked {
                    SharedData.defaultsGroup?.set(Date().timeIntervalSince1970, forKey: SubscriptionRules.lastActiveKey)
                }
                SharedData.defaultsGroup?.synchronize()
            }
        }
    }
    @Published private(set) var products: [Product] = []
    @Published private(set) var purchaseError: String?

    /// The product ID of the user's current active subscription/purchase, if any.
    @Published private(set) var activeProductID: String?

    // MARK: - Grandfathering
    

    // MARK: - Private

    /// Keychain key for the cached grandfathered app version (HMAC-signed).
    private static let grandfatheredCacheKey = "enter-space-gf-appversion"
    private static let cacheSecretKey = "enter-space-gf-cache-secret"

    /// Random per-install secret for the cache signature, created on first use
    /// and kept in the Keychain. The source is public, so nothing in it is a
    /// secret; the cache is only a convenience for offline launches, and the
    /// real check stays the verified App Store transaction. An older cache
    /// signed with the previous fixed key no longer verifies, so it is simply
    /// re-read from the App Store the next time the device is online.
    static func cacheKey() -> SymmetricKey {
        if let hex = KeychainManager.shared.getString(forKey: cacheSecretKey), hex.count == 64 {
            let bytes = stride(from: 0, to: 64, by: 2).compactMap { UInt8(hex.dropFirst($0).prefix(2), radix: 16) }
            if bytes.count == 32 { return SymmetricKey(data: Data(bytes)) }
        }
        let key = SymmetricKey(size: .bits256)
        let hex = key.withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() }
        _ = KeychainManager.shared.setString(hex, forKey: cacheSecretKey)
        return key
    }

    private var transactionListener: Task<Void, Never>?

    /// The subscription group ID used in App Store Connect.
    /// All auto-renewable subscriptions (monthly, yearly) belong to this group.
    static let subscriptionGroupID = "EnterSpaceAccess"

    // MARK: - Initialization

    private init() {
        // Screenshot automation: force unlocked without touching StoreKit (which
        // prompts for an Apple Account sign-in on a signed-out device).
        //
        // QA SCA harness: the same StoreKit (AppTransaction.shared) sign-in
        // prompt covers the simulator when driving the sensitive-content gallery
        // under `-ESSensitiveDebugFlagAll`, blocking real-UI verification. Treat
        // that launch the same way — force unlocked and never touch StoreKit so
        // the gallery flow can be driven on a signed-out sim. Inert in any normal
        // launch (no debug flag).
        if Self.suppressStoreKitForQA {
            // UI tests (DEBUG only) can ask for the paywall instead; products
            // still load (scheme StoreKit config) but nothing is ever bought.
            status = ESUITestMode.showsPaywall ? .notSubscribed : .subscribed
            return
        }
        // Start listening for transaction updates (renewals, revocations, etc.)
        transactionListener = listenForTransactions()

        // Clean up legacy grandfathering flags from earlier builds.
        // These are no longer used — grandfathering is derived from transaction history.
        SharedData.defaultsGroup?.removeObject(forKey: "EnterSpace_GrandfatheredLifetime")

        Task {
            await loadProducts()
            await updateSubscriptionStatus()
        }
    }

    #if DEBUG
    /// Set this to `true` in a debug session to simulate a grandfathered user.
    /// When `false` (default), debug builds always show the paywall for testing.
    /// Launch with `-EnterSpaceDebugUnlock 1` to opt in from the command line —
    /// lets a dev-signed local build run fully functional (services + RC
    /// server) despite being unable to validate the App Store receipt.
    /// A launch argument lasts only that launch, so it is saved: a build
    /// sideloaded to a device stays unlocked when opened from its Home
    /// screen later (Apple TV has no other way to pass it).
    static var debugForceGrandfathered: Bool = {
        let defaults = UserDefaults.standard
        if ProcessInfo.processInfo.arguments.contains("-EnterSpaceDebugUnlock") {
            defaults.set(defaults.bool(forKey: "EnterSpaceDebugUnlock"), forKey: "EnterSpaceDebugUnlock")
        }
        return defaults.bool(forKey: "EnterSpaceDebugUnlock")
    }()
    #endif

    deinit {
        transactionListener?.cancel()
    }

    // MARK: - Subscription Status

    /// Determines subscription status using two StoreKit 2 APIs:
    /// - `AppTransaction.shared` to detect grandfathered users (original app purchasers)
    /// - `Transaction.currentEntitlements` to detect active subscriptions/lifetime purchases
    ///
    /// AppTransaction is the purpose-built API for detecting when a user originally
    /// purchased the app. It works in production, TestFlight, and Xcode StoreKit testing
    /// (configurable via the .storekit file's "App Transaction" settings).
    func updateSubscriptionStatus() async {
        #if DEBUG
        if Self.debugForceGrandfathered {
            activeProductID = nil
            status = .grandfathered
            return
        }
        #endif

        // Grandfathered status takes priority over all other subscription states.
        // This ensures that TestFlight trial receipts or other transient subscriptions
        // never override a verified grandfathered user's lifetime access.
        if await checkAppTransactionGrandfathered() {
            activeProductID = nil
            status = .grandfathered
            return
        }

        // Not grandfathered — check for active subscription/lifetime IAP entitlements
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result,
               SubscriptionRules.grantsAccess(productID: transaction.productID,
                                              expirationDate: transaction.expirationDate,
                                              now: Date()) {
                activeProductID = transaction.productID
                status = .subscribed
                return
            }
        }

        activeProductID = nil
        status = .notSubscribed
    }

    /// Uses AppTransaction to check if the user originally purchased the app
    /// before subscriptions were introduced (version 4.0.0).
    ///
    /// On success the verified originalAppVersion is cached in the Keychain
    /// (HMAC-signed to prevent forgery).  If AppTransaction fails transiently
    /// the cache is used as a fallback so grandfathered users aren't locked out.
    private func checkAppTransactionGrandfathered() async -> Bool {
        do {
            let shared = try await AppTransaction.shared
            switch shared {
            case .verified(let appTransaction):
                guard appTransaction.environment == .production || appTransaction.environment == .xcode else {
                    return false
                }

                #if DEBUG
                if appTransaction.environment == .xcode {
                    return true;
                }
                #endif

                let originalVersion = appTransaction.originalAppVersion
                print("📱 AppTransaction originalAppVersion: \(originalVersion)")

                // Compare versions: anything before 4.0.0 means they paid for the app
                let isGrandfathered = SubscriptionRules.isGrandfathered(originalAppVersion: originalVersion)

                if isGrandfathered {
                    print("🎫 User purchased app at version \(originalVersion) — grandfathered")
                    cacheGrandfatheredVersion(originalVersion)
                } else {
                    // Verified non-grandfathered — clear any stale cache
                    clearGrandfatheredCache()
                }
                return isGrandfathered

            case .unverified(_, let error):
                print("⚠️ AppTransaction unverified: \(error)")
                return cachedGrandfatheredFallback()
            }
        } catch {
            #if DEBUG
                return true;
            #else
                print("❌ AppTransaction error: \(error)")
                return cachedGrandfatheredFallback()
            #endif
        }
    }

    // MARK: - Grandfathered Cache (HMAC-signed Keychain)

    /// Writes the verified originalAppVersion to the Keychain as "version:hmac".
    private func cacheGrandfatheredVersion(_ version: String) {
        let payload = SubscriptionRules.signedCachePayload(version: version, key: Self.cacheKey())
        KeychainManager.shared.setString(payload, forKey: Self.grandfatheredCacheKey)
        print("🔐 Cached grandfathered version in Keychain")
    }

    /// Removes the cached grandfathered entry (user is verified non-grandfathered).
    private func clearGrandfatheredCache() {
        KeychainManager.shared.delete(forKey: Self.grandfatheredCacheKey)
    }

    /// Reads and verifies the cached version, re-runs the comparison.
    /// Returns `true` only if the HMAC is valid AND the version qualifies.
    private func cachedGrandfatheredFallback() -> Bool {
        guard let payload = KeychainManager.shared.getString(forKey: Self.grandfatheredCacheKey),
              payload.lastIndex(of: ":") != nil else {
            return false
        }

        // Verify HMAC to detect tampering
        guard let version = SubscriptionRules.verifiedCachedVersion(payload, key: Self.cacheKey()) else {
            print("⚠️ Grandfathered cache HMAC mismatch — ignoring")
            clearGrandfatheredCache()
            return false
        }

        // Re-run the version comparison on the verified cached value
        let isGrandfathered = SubscriptionRules.isGrandfathered(originalAppVersion: version)

        if isGrandfathered {
            print("🎫 Using cached grandfathered version: \(version)")
        }
        return isGrandfathered
    }

    // MARK: - Product Loading

    func loadProducts() async {
        do {
            let productIDs = SubscriptionProduct.allCases.map(\.rawValue)
            let storeProducts = try await Product.products(for: Set(productIDs))
            // Sort: monthly first, then yearly, then lifetime
            products = storeProducts.sorted { a, b in
                let order: [String: Int] = [
                    SubscriptionProduct.monthly.rawValue: 0,
                    SubscriptionProduct.yearly.rawValue: 1,
                    SubscriptionProduct.lifetime.rawValue: 2,
                ]
                return (order[a.id] ?? 99) < (order[b.id] ?? 99)
            }
            print("📦 Loaded \(products.count) products from App Store")
        } catch {
            print("❌ Failed to load products: \(error)")
        }
    }

    // MARK: - Purchase

    func purchase(_ product: Product) async throws {
        purchaseError = nil

        let result = try await product.purchase()

        switch result {
        case .success(let verification):
            let transaction = try checkVerified(verification)
            await transaction.finish()
            await updateSubscriptionStatus()
            print("✅ Purchase successful: \(product.id)")

        case .userCancelled:
            print("⏸️ User cancelled purchase")

        case .pending:
            print("⏳ Purchase pending (Ask to Buy, etc.)")

        @unknown default:
            print("❓ Unknown purchase result")
        }
    }

    // MARK: - Restore Purchases

    /// True when StoreKit account-touching calls must be suppressed: screenshot
    /// automation or the SCA QA harness (`-ESSensitiveDebugFlagAll`), both of
    /// which run on a signed-out simulator where AppStore.sync / AppTransaction
    /// pop a blocking "Sign in to Apple Account" modal. Inert in normal launches.
    static var suppressStoreKitForQA: Bool {
        EnterSpaceScreenshotMode.isActive
            || ProcessInfo.processInfo.arguments.contains("-ESSensitiveDebugFlagAll")
    }

    func restorePurchases() async {
        // QA harness / screenshots: never touch StoreKit (AppStore.sync pops the
        // signed-out "Sign in to Apple Account" modal that blocks UI verification).
        if Self.suppressStoreKitForQA { return }
        do {
            try await AppStore.sync()
            // Force-refresh AppTransaction from Apple's servers so
            // grandfathered status reflects the latest purchase data.
            _ = AppTransaction.refresh
            await updateSubscriptionStatus()
            print("🔄 Purchases restored")
        } catch {
            print("❌ Failed to restore purchases: \(error)")
            purchaseError = "Failed to restore purchases. Please try again."
        }
    }

    // MARK: - Transaction Listener

    private func listenForTransactions() -> Task<Void, Never> {
        Task.detached {
            for await result in Transaction.updates {
                if case .verified(let transaction) = result {
                    await transaction.finish()
                    await self.updateSubscriptionStatus()
                    print("🔔 Transaction update: \(transaction.productID)")
                }
            }
        }
    }

    // MARK: - Verification

    private func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .verified(let value):
            return value
        case .unverified(_, let error):
            throw error
        }
    }

    // MARK: - Helpers

    /// Returns the Product for a given subscription tier, if loaded.
    func product(for tier: SubscriptionProduct) -> Product? {
        products.first { $0.id == tier.rawValue }
    }
}
