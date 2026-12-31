//
//  PaywallContent.swift
//  Enter Space
//
//  What Enter Space's plans screen shows. Buying stays in `EnterSpacePaywallStore`.
//  Every line must be true to `FreeTierRules` and the gates that use it.
//

import SwiftUI
import MillerSuite

extension SuiteShowcaseStyle {
    static let enterSpace = SuiteShowcaseStyle(always: .dark, SuiteTheme(background: ["#05060F", "#0A1030"], surface: "#111A40", surfaceStroke: "#323A5B", accent: ["#2B5BFF", "#7440F5"],
                                  textPrimary: "#ffffff", textSecondary: "#BAC6EE", titleDesign: .standard))
}

extension SuiteShowcaseContent {
    /// - Parameters:
    ///   - offers: what the App Store returned so far, so the first card can name the day and the price of the first charge.
    ///   - thanks: takes the place of the "free for everyone" line for someone who already has a plan.
    @MainActor static func enterSpace(offers: [SuiteShowcaseOffer] = [], thanks: String? = nil) -> SuiteShowcaseContent {
        func picture(_ name: String) -> AnyViewBox { AnyViewBox(PaywallPicture(narrow: "Paywall-\(name)", wide: "Paywall-\(name)-wide", from: 520)) }
        let own = EnterSpaceSuiteConfig.bundleID
        #if os(macOS)
        let headline = String(localized: "Your cloud files,\nright in Finder")
        #else
        let headline = String(localized: "Your cloud files,\nright in Files")
        #endif
        // How the free days work comes first, while this person can have them.
        let trial: [Section] = PaywallTrial.card(offers: offers).map { [.card($0)] } ?? []
        return SuiteShowcaseContent(
            appName: "Enter Space",
            headline: headline,
            subheadline: String(localized: "Dropbox, Google Drive, your NAS and more. One is free, a plan opens them all."),
            hero: picture("hero"),
            sections: trial + [
                .card(.init(title: String(localized: "Right inside Files and Finder"),
                            detail: String(localized: "Every cloud, not only your free one, opens like a folder that was always there."),
                            artHeight: 196, art: AnyViewBox(PaywallFilesArt()))),
                .pair(.init(title: String(localized: "Syncs that run themselves"), detail: String(localized: "Copy, sync or back up on a schedule."), artHeight: 172, art: AnyViewBox(PaywallSyncArt())),
                      .init(title: String(localized: "Go back in time"), detail: String(localized: "See folders as they were, where versions are kept."), artHeight: 172, art: AnyViewBox(PaywallVersionsArt()))),
                .card(.init(title: String(localized: "Watch it where it is"),
                            detail: String(localized: "Theater, Music and Photos libraries, streamed without downloading first."),
                            artHeight: 196, art: picture("watch-it-where-it-is"))),
                .card(.init(title: String(localized: "See what fills your space"),
                            detail: String(localized: "Find the biggest files and the duplicates, then clear them."),
                            artHeight: 190, art: AnyViewBox(PaywallSpaceArt()))),
                .card(PaywallTrial.changedYourMind),
            ],
            featured: SubscriptionProduct.allCases.map(\.rawValue),
            preselected: SubscriptionProduct.yearly.rawValue,
            bundlesTitle: String(localized: "Or unlock every app I make"),
            bundles: [
                .init(tier: .suite, title: String(localized: "Miller Suite"), detail: String(localized: "Enter Space and every utility."),
                      art: AnyViewBox(PaywallBundles.wall(.suite, own: own, colors: [Color(red: 0.247, green: 0.420, blue: 1.000), Color(red: 0.059, green: 0.639, blue: 0.780)]))),
                .init(tier: .ultimate, title: String(localized: "Ultimate"), detail: String(localized: "Every app and every game."),
                      art: AnyViewBox(PaywallBundles.wall(.ultimate, own: own, colors: [Color(red: 0.247, green: 0.420, blue: 1.000), Color(red: 0.627, green: 0.169, blue: 0.878)]))),
            ],
            freeNote: thanks ?? String(localized: "Free for everyone: one location of your choice, for as long as you like. No plan needed."),
            supportNote: SuiteSupportNote.string,
            termsURL: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!,
            privacyURL: URL(string: "https://wemiller.com/privacy/#enterspace")!)
    }
}
