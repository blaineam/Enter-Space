//
//  MediaIndexPathDate.swift
//  Enter Space
//
//  Capture dates recovered from the FOLDER STRUCTURE a photo lives in.
//
//  WHY THIS TIER EXISTS
//  --------------------
//  The capture ladder is: EXIF/moov → filename timestamp → mtime. For a
//  scanned or iPhoto-era photo all three can fail badly:
//
//      Fortified:Backup/Photos/2015/03/22/03221508.JPG
//
//  There's no EXIF DateTimeOriginal (iPhoto exports of scans often carry
//  none), "03221508" isn't a parseable YYYYMMDD, and so the ladder fell
//  through to the remote mtime — which is the UPLOAD time. Every such photo
//  landed on the day it was synced, which is the "hundreds of photos taken
//  today" symptom, and it buries genuinely recent media in the timeline.
//
//  But the path says 2015/03/22, and the filename says 03/22 at 15:08 in
//  iPhoto's MMDDHHMM form. That's the real capture moment, sitting in plain
//  sight. This reads it.
//
//  RANKING: strictly BELOW embedded metadata and a filename timestamp (both
//  are more specific), strictly ABOVE mtime (which for synced libraries is
//  not a capture signal at all — it's when the bytes arrived).
//
//  Foundation only — compiles into every target incl. tvOS.
//

import Foundation

nonisolated enum MediaIndexPathDate {

    /// Earliest plausible year for a photograph. Below this a 4-digit
    /// component is far likelier to be an album name than a year.
    private static let minYear = 1826  // the first photograph.

    /// Capture date implied by a path's DIRECTORY components, or nil.
    ///
    /// Recognizes the two shapes real exports actually use:
    ///   - split components: `…/2015/03/22/…`, `…/2015/03/…`, `…/2015/2015-03-22/…`
    ///   - one dated component: `…/2015-03-22/…`, `…/2015_03_22/…`
    ///
    /// When the day is unknown the month's 1st is used — a wrong DAY still
    /// files the photo in the right month and year, which is what the timeline
    /// is for. A year with no month is deliberately NOT accepted: "2015" alone
    /// is as often an album title as a date, and Jan 1st of a guessed year is a
    /// bigger lie than it is a help.
    ///
    /// `timeZone` / `now` are injectable for deterministic tests, matching
    /// `MediaIndexFilenameDate`'s convention. Dates are read as capture-LOCAL
    /// wall time — the same zone-less reading EXIF gets — so a photo filed
    /// under 2015/03/22 lands on the 22nd in the viewer's calendar.
    static func date(
        from path: String,
        timeZone: TimeZone = .current,
        now: Date = Date()
    ) -> Date? {
        let ns = path as NSString
        let filename = ns.lastPathComponent
        let dirs = ns.deletingLastPathComponent
            .split(separator: "/")
            .map(String.init)
        guard !dirs.isEmpty else { return nil }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let maxYear = cal.component(.year, from: now.addingTimeInterval(86_400))

        guard var comps = dateComponents(in: dirs, minYear: minYear, maxYear: maxYear) else {
            return nil
        }

        // The filename may carry the time (and confirm the day). iPhoto names
        // exports MMDDHHMM — only trusted when its MM/DD AGREES with the path,
        // so a coincidental 8-digit name can't move the date.
        if let t = iPhotoStamp(filename), t.month == comps.month {
            if let day = comps.day {
                if t.day == day { comps.hour = t.hour; comps.minute = t.minute }
            } else {
                // Path gave year+month only; the filename supplies the day.
                comps.day = t.day
                comps.hour = t.hour
                comps.minute = t.minute
            }
        }

        var dc = DateComponents()
        dc.year = comps.year
        dc.month = comps.month
        dc.day = comps.day ?? 1
        dc.hour = comps.hour ?? 0
        dc.minute = comps.minute ?? 0
        dc.timeZone = timeZone
        guard let date = cal.date(from: dc), date <= now.addingTimeInterval(86_400) else {
            return nil
        }
        return date
    }

    // MARK: - Directory scanning

    private struct Parts {
        var year: Int
        var month: Int
        var day: Int?
        var hour: Int?
        var minute: Int?
    }

    /// Walk the directories OUTERMOST-first and take the first year+month we
    /// can form. Outermost-first because exports nest date under a library
    /// root (`Backup/Photos/2015/03/22`), so the first year seen going down is
    /// the real one; scanning inward-out could pick a numeric filename-ish
    /// folder before the true year.
    private static func dateComponents(in dirs: [String], minYear: Int, maxYear: Int) -> Parts? {
        for (i, dir) in dirs.enumerated() {
            // One fully-dated component: 2015-03-22 / 2015_03_22 / 2015.03.22
            if let p = dashed(dir, minYear: minYear, maxYear: maxYear) { return p }

            // Split components: 2015 / 03 / 22
            guard let year = plainInt(dir), year >= minYear, year <= maxYear else { continue }
            guard i + 1 < dirs.count else { continue }
            // The next component may itself be dated (2015/2015-03-22).
            if let p = dashed(dirs[i + 1], minYear: minYear, maxYear: maxYear), p.year == year {
                return p
            }
            guard let month = plainInt(dirs[i + 1]), (1...12).contains(month) else { continue }
            var parts = Parts(year: year, month: month, day: nil, hour: nil, minute: nil)
            if i + 2 < dirs.count, let day = plainInt(dirs[i + 2]), (1...31).contains(day) {
                parts.day = day
            }
            return parts
        }
        return nil
    }

    /// A component that is EXACTLY an integer — "03" yes, "03 Trip" no, so an
    /// album called "2015 Vacation" can't masquerade as a year.
    private static func plainInt(_ s: String) -> Int? {
        guard !s.isEmpty, s.allSatisfy(\.isNumber) else { return nil }
        return Int(s)
    }

    /// `2015-03-22`, `2015_03_22`, `2015.03.22` (day optional).
    private static func dashed(_ s: String, minYear: Int, maxYear: Int) -> Parts? {
        let bits = s.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." }).map(String.init)
        guard bits.count >= 2, bits.count <= 3,
              let year = plainInt(bits[0]), bits[0].count == 4,
              year >= minYear, year <= maxYear,
              let month = plainInt(bits[1]), bits[1].count == 2, (1...12).contains(month)
        else { return nil }
        var parts = Parts(year: year, month: month, day: nil, hour: nil, minute: nil)
        if bits.count == 3, let day = plainInt(bits[2]), bits[2].count == 2, (1...31).contains(day) {
            parts.day = day
        }
        return parts
    }

    // MARK: - iPhoto MMDDHHMM filenames

    /// iPhoto/Aperture export stems like `03221508` = March 22, 15:08. Carries
    /// no year, which is exactly why it's useless alone and useful here.
    private static func iPhotoStamp(_ filename: String) -> (month: Int, day: Int, hour: Int, minute: Int)? {
        let stem = (filename as NSString).deletingPathExtension
        guard stem.count == 8, stem.allSatisfy(\.isNumber) else { return nil }
        let d = stem.map { Int(String($0))! }
        let month = d[0] * 10 + d[1]
        let day = d[2] * 10 + d[3]
        let hour = d[4] * 10 + d[5]
        let minute = d[6] * 10 + d[7]
        guard (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return (month, day, hour, minute)
    }
}
