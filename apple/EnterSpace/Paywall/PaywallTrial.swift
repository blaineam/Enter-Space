//
//  PaywallTrial.swift
//  Enter Space
//
//  The first card on the plans screen: what the free days cost, and when. It is
//  shown only while the App Store offers this person a trial, and every price
//  and number of days comes from the App Store.
//

import SwiftUI
import MillerSuite

@MainActor enum PaywallTrial {
    /// The free days on the app's own yearly plan, or nil when this person can't have them (used already, or owned).
    static func yearlyTrial(in offers: [SuiteShowcaseOffer]) -> (days: Int, price: String)? {
        for offer in offers where offer.bundle == nil && !offer.owned {
            if case .yearly(let days?) = offer.term { return (days, offer.displayPrice) }
        }
        return nil
    }

    /// The small line in the Yearly tile, in place of "7 days free".
    static func tileLine(days: Int, now: Date = Date()) -> String {
        let charge = TrialTerms.day(TrialTerms(starting: now, days: days).firstCharge)
        return String(localized: "Free until \(charge)", comment: "Plans screen, small line in the Yearly tile. The value is a date like Jan 7.")
    }

    static func card(offers: [SuiteShowcaseOffer], now: Date = Date()) -> SuiteShowcaseContent.Card? {
        guard let (days, price) = yearlyTrial(in: offers) else { return nil }
        let terms = TrialTerms(starting: now, days: days)
        let charge = TrialTerms.day(terms.firstCharge), reminder = TrialTerms.day(terms.reminder())
        return .init(
            title: String(localized: "Yearly starts with \(days) free days", comment: "Plans screen, first card. The value is a number, 7 today."),
            detail: String(localized: "You pay nothing today. On \(charge) it’s \(price) for a year, unless you cancel at least a day earlier. Enter Space reminds you on \(reminder).",
                           comment: "Plans screen, first card. Date, price, date."),
            artHeight: 128,
            art: AnyViewBox(TrialTimeline(steps: [
                .init(symbol: "lock.open.fill", day: String(localized: "Today"), what: String(localized: "Everything opens")),
                .init(symbol: "bell.fill", day: reminder, what: String(localized: "Reminder")),
                .init(symbol: "creditcard.fill", day: charge, what: price),
            ])))
    }

    /// Words only, last before the bundles.
    static var changedYourMind: SuiteShowcaseContent.Card {
        .init(title: String(localized: "Changed your mind?"),
              detail: String(localized: "Cancel a plan or ask Apple for a refund in Help, under Plans & Refunds."),
              artHeight: 0, art: AnyViewBox(Color.clear))
    }
}

/// Today, the reminder, the first charge. The card's sentence says the same, so VoiceOver skips the picture.
struct TrialTimeline: View {
    struct Step: Identifiable {
        let symbol: String, day: String, what: String
        var id: String { symbol }
    }
    let steps: [Step]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(steps) { step in
                VStack(spacing: 6) {
                    ZStack {
                        HStack(spacing: 0) {
                            line(visible: step.id != steps.first?.id)
                            line(visible: step.id != steps.last?.id)
                        }
                        Image(systemName: step.symbol)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Color(red: 0.169, green: 0.357, blue: 1))
                            .frame(width: 40, height: 40)
                            .background(.white, in: Circle())
                    }
                    Text(step.day).font(.subheadline.weight(.bold))
                    Text(step.what).font(.footnote).opacity(0.9)
                }
                .foregroundStyle(.white)
                .lineLimit(1).minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity)
            }
        }
        // The card's height is fixed; its sentence below grows with the text size instead.
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [Color(red: 0.169, green: 0.357, blue: 1), Color(red: 0.455, green: 0.251, blue: 0.961)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private func line(visible: Bool) -> some View {
        Rectangle().fill(.white.opacity(visible ? 0.55 : 0)).frame(height: 2)
    }
}
