//
//  TVProviderIcon.swift
//  EnterSpaceTV
//
//  Provider icon helper for tvOS — uses branded SVG assets when available.
//

import SwiftUI

/// Helper to get provider icons for tvOS
enum ProviderIcon {
    /// Get an SF Symbol name for a provider type (used by non-icon contexts)
    static func systemImageName(for providerType: String) -> String {
        return Provider.fallbackIcon(for: providerType)
    }
}

/// Resolved, cached description of which icon a provider type uses.
///
/// `Provider.hasBrandedIcon(for:)` does a real `UIImage(named:)` asset-catalog
/// lookup, and `Provider.iconAsset(for:)` re-derives the asset name, every time
/// they're called. SwiftUI evaluates a view's `body` many times — and under the
/// tvOS context-menu PREVIEW it re-renders the card rapidly — so calling those
/// per body eval (plus reloading the `Image`) churns and makes the preview
/// flicker. Memoize the lookup once per provider type and reuse it.
enum ResolvedProviderIcon {
    case branded(assetName: String)
    case symbol(name: String)

    private static var cache: [String: ResolvedProviderIcon] = [:]

    static func resolve(for providerType: String) -> ResolvedProviderIcon {
        if let cached = cache[providerType] { return cached }
        let resolved: ResolvedProviderIcon
        if Provider.hasBrandedIcon(for: providerType) {
            resolved = .branded(assetName: Provider.iconAsset(for: providerType))
        } else {
            resolved = .symbol(name: Provider.fallbackIcon(for: providerType))
        }
        cache[providerType] = resolved
        return resolved
    }
}

/// Provider icon view for tvOS — branded SVG when available, SF Symbol fallback
struct TVProviderIconView: View {
    let providerType: String
    var size: CGFloat = 44
    var useOriginalColors: Bool = false

    /// Resolved once at init from the memoized cache so body evaluations (which
    /// happen repeatedly under the context-menu preview) never re-run the
    /// asset-catalog lookup or re-derive the asset name. Stored, not computed.
    private let resolved: ResolvedProviderIcon

    init(providerType: String, size: CGFloat = 44, useOriginalColors: Bool = false) {
        self.providerType = providerType
        self.size = size
        self.useOriginalColors = useOriginalColors
        self.resolved = ResolvedProviderIcon.resolve(for: providerType)
    }

    private var tintColor: Color { .accentColor }

    var body: some View {
        switch resolved {
        case .branded(let assetName):
            if useOriginalColors {
                Image(assetName)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
            } else {
                Image(assetName)
                    .renderingMode(.template)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .foregroundColor(tintColor)
            }
        case .symbol(let name):
            Image(systemName: name)
                .font(.system(size: size * 0.8))
                .foregroundColor(tintColor)
        }
    }
}
