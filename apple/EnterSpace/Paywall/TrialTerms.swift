//
//  TrialTerms.swift
//  Enter Space
//
//  The dates of a free trial, worked out in one place so the plans screen, the
//  reminder and Help never disagree. Pure, so the rules are unit tested.
//

import Foundation

struct TrialTerms: Equatable {
    /// When the App Store charges for the first time.
    let firstCharge: Date

    /// A trial that would start now, for the plans screen.
    init(starting start: Date, days: Int, calendar: Calendar = .current) {
        firstCharge = calendar.date(byAdding: .day, value: days, to: start) ?? start.addingTimeInterval(Double(days) * 86_400)
    }

    /// A trial that is running, from the App Store's own expiration date.
    init(firstCharge: Date) {
        self.firstCharge = firstCharge
    }

    /// The App Store may charge up to 24 hours before the trial ends, so a cancellation has to be in before that.
    var lastMomentToCancel: Date { firstCharge.addingTimeInterval(-86_400) }

    /// Two days before the charge, moved out of the night. Always leaves at least 15 hours to cancel.
    func reminder(calendar: Calendar = .current) -> Date {
        let base = calendar.date(byAdding: .day, value: -2, to: firstCharge) ?? firstCharge.addingTimeInterval(-2 * 86_400)
        let hour = calendar.component(.hour, from: base)
        let daytime: Date?
        switch hour {
        case ..<9: daytime = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: base)
        case 20...: daytime = calendar.date(bySettingHour: 19, minute: 0, second: 0, of: base)
        default: daytime = base
        }
        return min(daytime ?? base, lastMomentToCancel)
    }

    /// The reminder still to be scheduled: none once it is past, or once the person has cancelled.
    func pendingReminder(renews: Bool, now: Date, calendar: Calendar = .current) -> Date? {
        let date = reminder(calendar: calendar)
        return renews && date > now ? date : nil
    }

    /// The line in the app: from the reminder until the charge, and only while a charge is coming.
    func showsBanner(renews: Bool, now: Date, calendar: Calendar = .current) -> Bool {
        renews && now >= reminder(calendar: calendar) && now < firstCharge
    }

    static func day(_ date: Date, locale: Locale = .current) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().locale(locale))
    }

    static func dayAndTime(_ date: Date, locale: Locale = .current) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().hour().minute().locale(locale))
    }
}
