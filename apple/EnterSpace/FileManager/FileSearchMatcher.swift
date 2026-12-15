//
//  FileSearchMatcher.swift
//  Enter Space
//
//  Name matching for the file search fields, with one optional extra: a
//  WILDCARD. Type `*` (or tap the wildcard button) and each `*` stands for "any
//  run of characters" — or, if the user narrows it, only letters, only digits,
//  letters and digits, or whatever custom pattern they supply:
//
//      report_*_final       any characters      report_Q3_final, report_2026-11_final
//      IMG_*.jpg            numbers only        IMG_0412.jpg   (not IMG_old.jpg)
//      *                    letters + numbers   matches any name made of letters/digits
//
//  A query with no `*` is exactly the plain "name contains …" search it always
//  was, so nothing changes for anyone who never touches the wildcard.
//
//  Matching is case-insensitive and unanchored (the text can appear anywhere in
//  the name), like the plain search. A custom pattern that is not a valid
//  regular expression falls back to a plain literal match rather than hiding
//  every file, and `isCustomPatternValid` lets the UI say so.
//

import Foundation

nonisolated enum WildcardLevel: String, CaseIterable, Codable, Sendable {
    case any, letters, digits, lettersAndDigits, custom

    var title: String {
        switch self {
        case .any: return String(localized: "Any characters")
        case .letters: return String(localized: "Letters (a–z)")
        case .digits: return String(localized: "Numbers (0–9)")
        case .lettersAndDigits: return String(localized: "Letters & numbers (a–z, 0–9)")
        case .custom: return String(localized: "Custom pattern…")
        }
    }

    /// Short form for the chip next to the wildcard button.
    var shortTitle: String {
        switch self {
        case .any: return String(localized: "any characters")
        case .letters: return String(localized: "a–z")
        case .digits: return String(localized: "0–9")
        case .lettersAndDigits: return String(localized: "a–z 0–9")
        case .custom: return String(localized: "custom")
        }
    }
}

/// What ONE `*` in the query stands for. Wildcards are numbered by position
/// (the first `*` is wildcard 1), and each carries its own setting.
nonisolated struct WildcardSpec: Codable, Equatable, Sendable {
    var level: WildcardLevel = .any
    var custom: String = ""

    /// A custom spec whose pattern does not compile (or is empty).
    var isInvalidCustom: Bool {
        guard level == .custom else { return false }
        let t = custom.trimmingCharacters(in: .whitespaces)
        return t.isEmpty || (try? NSRegularExpression(pattern: t)) == nil
    }

    var regexFragment: String {
        switch level {
        case .any: return ".*"
        case .letters: return "[a-z]*"
        case .digits: return "[0-9]*"
        case .lettersAndDigits: return "[a-z0-9]*"
        case .custom:
            // Non-capturing group so alternation (a|b) stays inside its slot.
            return isInvalidCustom ? ".*" : "(?:\(custom.trimmingCharacters(in: .whitespaces)))"
        }
    }
}

nonisolated struct FileSearchMatcher: Sendable {

    /// The character a user types (or the button inserts) for "wildcard".
    static let wildcard: Character = "*"

    /// Longest a single name may spend in the regex engine (seconds).
    static let matchBudget: TimeInterval = 0.02

    private enum Mode: Sendable {
        case literal(String)
        case regex(NSRegularExpression)
    }

    private let mode: Mode
    /// 0-based indexes of wildcards whose custom pattern would not compile.
    let invalidWildcardIndexes: [Int]
    /// False when any wildcard's custom pattern would not compile.
    var isCustomPatternValid: Bool { invalidWildcardIndexes.isEmpty }
    /// True when the query contained at least one `*`.
    let usesWildcard: Bool

    /// Every `*` gets the same setting (the original single-level form).
    init(query: String, level: WildcardLevel, customPattern: String = "") {
        let count = query.filter { $0 == Self.wildcard }.count
        self.init(query: query, specs: Array(repeating: WildcardSpec(level: level, custom: customPattern), count: count))
    }

    /// `specs[i]` configures the i-th `*` (0-based); wildcards past the end are "any characters".
    init(query: String, specs: [WildcardSpec]) {
        guard query.contains(Self.wildcard) else {
            mode = .literal(query)
            invalidWildcardIndexes = []
            usesWildcard = false
            return
        }
        usesWildcard = true

        let parts = query.split(separator: Self.wildcard, omittingEmptySubsequences: false)
        let resolved = (0..<max(parts.count - 1, 0)).map { $0 < specs.count ? specs[$0] : WildcardSpec() }
        invalidWildcardIndexes = resolved.enumerated().filter { $0.element.isInvalidCustom }.map(\.offset)

        var pattern = ""
        for (i, part) in parts.enumerated() {
            pattern += NSRegularExpression.escapedPattern(for: String(part))
            if i < resolved.count { pattern += resolved[i].regexFragment }
        }
        if invalidWildcardIndexes.isEmpty,
           let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            mode = .regex(regex)
        } else {
            // Invalid custom pattern: behave like a plain search with the `*`s
            // removed rather than matching nothing.
            mode = .literal(query.replacingOccurrences(of: String(Self.wildcard), with: ""))
        }
    }

    func matches(_ name: String) -> Bool {
        switch mode {
        case .literal(let text):
            return text.isEmpty || name.localizedCaseInsensitiveContains(text)
        case .regex(let regex):
            // A custom pattern is user-supplied regex, and a backtracking engine can take
            // effectively forever on a pattern like (a+)+$ — that froze the search on the main
            // thread until the watchdog killed the app. `.reportProgress` makes ICU call back
            // periodically, which is the only way to abort a match; one that overruns the
            // budget counts as "does not match" rather than hanging.
            let range = NSRange(name.startIndex..., in: name)
            let deadline = Date().addingTimeInterval(Self.matchBudget)
            var found = false
            regex.enumerateMatches(in: name, options: [.reportProgress], range: range) { result, flags, stop in
                if flags.contains(.progress) {
                    if Date() > deadline { stop.pointee = true }
                    return
                }
                if result != nil { found = true; stop.pointee = true }
            }
            return found
        }
    }
}

/// The user's per-wildcard settings, remembered across searches and launches.
///
/// `levelKey` now holds ALL the specs (JSON, one per `*` by position) rather than
/// a single level; the name is kept so views that observe it with @AppStorage to
/// re-run a search keep working unchanged. A value that is not the new JSON (the
/// old single level string) decodes to "no specs" = every wildcard is "any".
nonisolated enum FileSearchWildcardSettings {
    static let levelKey = "fileSearchWildcardSpecs"
    /// Legacy; unused, kept so existing @AppStorage mirrors still compile.
    static let customKey = "fileSearchWildcardCustomPattern"

    static func decode(_ raw: String) -> [WildcardSpec] {
        guard let data = raw.data(using: .utf8),
              let specs = try? JSONDecoder().decode([WildcardSpec].self, from: data) else { return [] }
        return specs
    }

    static func encode(_ specs: [WildcardSpec]) -> String {
        var trimmed = specs
        while trimmed.last == WildcardSpec() { trimmed.removeLast() }
        guard let data = try? JSONEncoder().encode(trimmed), let s = String(data: data, encoding: .utf8) else { return "" }
        return s
    }

    /// The store the wildcard bar writes to. The app applies `.defaultAppStorage(.appGroup)` at its root,
    /// so the bar's `@AppStorage` lands in the APP GROUP defaults — reading `UserDefaults.standard` here
    /// meant the search never saw a chosen level or custom pattern and always matched "any characters".
    /// Injectable so tests can use a throwaway suite.
    nonisolated(unsafe) static var store: UserDefaults = .appGroup

    static var specs: [WildcardSpec] {
        get { decode(store.string(forKey: levelKey) ?? "") }
        set { store.set(encode(newValue), forKey: levelKey) }
    }

    /// A matcher for `query` under the saved per-wildcard settings.
    static func matcher(for query: String) -> FileSearchMatcher {
        FileSearchMatcher(query: query, specs: specs)
    }
}
