//
//  TrialTermsTests.swift
//  EnterSpaceTests
//
//  The dates people are promised before they start a free trial.
//

import XCTest
import UserNotifications
import MillerSuite
@testable import EnterSpace

@MainActor
final class TrialTermsTests: XCTestCase {
    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return c
    }()

    private func date(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2027, month: month, day: day, hour: hour, minute: minute))!
    }

    func testSevenDaysFromTodayAndTheReminderTwoDaysBefore() {
        let terms = TrialTerms(starting: date(3, 1, 15, 5), days: 7, calendar: calendar)
        XCTAssertEqual(terms.firstCharge, date(3, 8, 15, 5))
        XCTAssertEqual(terms.lastMomentToCancel, date(3, 7, 15, 5))
        XCTAssertEqual(terms.reminder(calendar: calendar), date(3, 6, 15, 5))
    }

    func testTheReminderStaysOutOfTheNightAndLeavesTimeToCancel() {
        for hour in 0..<24 {
            let terms = TrialTerms(starting: date(3, 1, hour, 30), days: 7, calendar: calendar)
            let reminder = terms.reminder(calendar: calendar)
            XCTAssertTrue((9..<20).contains(calendar.component(.hour, from: reminder)), "started at \(hour)")
            XCTAssertGreaterThanOrEqual(terms.lastMomentToCancel.timeIntervalSince(reminder), 15 * 3600, "started at \(hour)")
        }
    }

    func testTheReminderIsRightWhenTheClocksChange() {
        // March 14, 2027 is 23 hours long in Los Angeles.
        let terms = TrialTerms(starting: date(3, 9, 12), days: 7, calendar: calendar)
        XCTAssertEqual(terms.firstCharge, date(3, 16, 12))
        XCTAssertEqual(terms.reminder(calendar: calendar), date(3, 14, 12))
    }

    func testNothingIsScheduledOrShownAfterCancelling() {
        let terms = TrialTerms(firstCharge: date(3, 8, 15))
        XCTAssertEqual(terms.pendingReminder(renews: true, now: date(3, 2, 9), calendar: calendar), date(3, 6, 15))
        XCTAssertNil(terms.pendingReminder(renews: false, now: date(3, 2, 9), calendar: calendar))
        XCTAssertNil(terms.pendingReminder(renews: true, now: date(3, 7, 9), calendar: calendar), "already past")
        XCTAssertFalse(terms.showsBanner(renews: true, now: date(3, 2, 9), calendar: calendar), "too early")
        XCTAssertTrue(terms.showsBanner(renews: true, now: date(3, 6, 16), calendar: calendar))
        XCTAssertFalse(terms.showsBanner(renews: false, now: date(3, 6, 16), calendar: calendar))
        XCTAssertFalse(terms.showsBanner(renews: true, now: date(3, 8, 15), calendar: calendar), "charged")
    }

    private func offer(_ id: String, term: SuiteShowcaseOffer.Term, owned: Bool = false, bundle: SuiteTier? = nil) -> SuiteShowcaseOffer {
        SuiteShowcaseOffer(id: id, name: "Plan", displayPrice: "$1.23", price: 1.23, term: term, owned: owned, bundle: bundle)
    }

    func testTheCardOnlyShowsForATrialThisPersonCanHave() {
        XCTAssertNil(PaywallTrial.card(offers: []))
        XCTAssertNil(PaywallTrial.card(offers: [offer("y", term: .yearly(trialDays: nil))]), "trial already used")
        XCTAssertNil(PaywallTrial.card(offers: [offer("y", term: .yearly(trialDays: 7), owned: true)]))
        XCTAssertNil(PaywallTrial.card(offers: [offer("s", term: .yearly(trialDays: 7), bundle: .suite)]), "a bundle's trial is not Yearly's")
        let card = PaywallTrial.card(offers: [offer("m", term: .monthly(trialDays: nil)), offer("y", term: .yearly(trialDays: 7))])
        XCTAssertEqual(card?.detail.contains("$1.23"), true, "the App Store's price, with the terms")
        XCTAssertEqual(card?.title.contains("7"), true)
    }

    func testTheNotificationNamesThePlanAndThePrice() {
        let content = TrialReminder.content(for: .init(productID: "y", planName: "Yearly", cost: "$1.23 a year", terms: TrialTerms(firstCharge: date(3, 8, 15))))
        XCTAssertFalse(content.title.isEmpty)
        XCTAssertTrue(content.body.contains("Yearly") && content.body.contains("$1.23 a year"))
    }
}
