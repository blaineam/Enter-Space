//
//  EditorAssistRegion.swift
//  EnterSpace
//
//  Inline Assist (the code editor's ⌘I rewrite, backed by Ari's local API or
//  Apple's on-device model) is an AI feature, and offering AI or synthetic-
//  content services in mainland China requires filings the developer does not
//  hold. So the feature is simply OFF there: not offered in the editor, hidden
//  in Settings, and refused if something still asks for it.
//
//  "There" is decided from two signals, either of which is enough:
//
//    • the App Store storefront (what the person actually bought the app from),
//      read with StoreKit and cached so the check is synchronous afterwards;
//    • the device's region setting.
//
//  Neither is a geolocation of the person (no IP lookup, nothing leaves the
//  device), so someone in China with a non-Chinese storefront AND a non-Chinese
//  region setting is not detected. The listing itself is also withdrawn from the
//  mainland storefront for the AI apps; this is the in-app half for Enter Space,
//  which stays available there.
//
//  Hong Kong, Macau and Taiwan are separate storefronts/regions and are NOT
//  restricted.
//

import Foundation
import StoreKit

nonisolated enum EditorAssistRegion {

    static let storefrontKey = "editorAssist.storefrontCountry"

    /// Pure rule: mainland China by storefront (ISO alpha-3 "CHN") or device region ("CN").
    static func isMainlandChina(storefront: String?, deviceRegion: String?) -> Bool {
        storefront?.uppercased() == "CHN" || deviceRegion?.uppercased() == "CN"
    }

    /// Cached answer — cheap enough for a view body or a menu build.
    static var isRestricted: Bool {
        isMainlandChina(
            storefront: UserDefaults.standard.string(forKey: storefrontKey),
            deviceRegion: Locale.current.region?.identifier)
    }

    /// Re-read the storefront and cache it. Call at launch and on foreground.
    static func refreshStorefront() async {
        if let code = await Storefront.current?.countryCode {
            UserDefaults.standard.set(code, forKey: storefrontKey)
        }
    }

    /// Authoritative answer for the moment a request is actually made: refreshes
    /// first so a stale cache can never let a request through.
    static func resolvedRestricted() async -> Bool {
        await refreshStorefront()
        return isRestricted
    }
}
