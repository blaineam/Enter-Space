//
//  DoppelRulesEngine.swift
//  EnterSpaceShared
//
//  Applies a DoppelRuleSet to a DoppelGroup to pick a "keeper".
//
//  Algorithm: rules are applied sequentially. Each rule scores members and
//  retains those tied for the best score. The next rule is then applied to
//  that smaller set. If after all rules there are still ties, the first
//  member (by index) wins — deterministic and stable.
//

import Foundation

public enum DoppelRulesEngine {

    /// Returns the index (within `group.members`) of the file that should
    /// be kept according to `ruleSet`. Always returns a valid index (>=0).
    /// Empty groups return 0 by convention; callers should guard.
    public static func pickKeeper(in group: DoppelGroup, ruleSet: DoppelRuleSet) -> Int {
        guard !group.members.isEmpty else { return 0 }
        if group.members.count == 1 { return 0 }

        // Start with all candidate indices in the running.
        var candidates = Array(0..<group.members.count)

        for rule in ruleSet.rules {
            candidates = applyRule(rule, to: candidates, group: group)
            if candidates.count == 1 { return candidates[0] }
        }

        // Stable tiebreaker: first remaining candidate.
        return candidates.first ?? 0
    }

    /// Mark exactly one member as `keep == true` based on `ruleSet`.
    /// Mutates the passed-in group.
    public static func applyRules(to group: inout DoppelGroup, ruleSet: DoppelRuleSet) {
        let keeperIndex = pickKeeper(in: group, ruleSet: ruleSet)
        for i in group.members.indices {
            group.members[i].keep = (i == keeperIndex)
        }
    }

    /// Convenience: apply rules to every group in an array.
    public static func applyRules(to groups: inout [DoppelGroup], ruleSet: DoppelRuleSet) {
        for i in groups.indices {
            applyRules(to: &groups[i], ruleSet: ruleSet)
        }
    }

    // MARK: - Rule application

    private static func applyRule(
        _ rule: DoppelRule,
        to candidates: [Int],
        group: DoppelGroup
    ) -> [Int] {
        let members = group.members
        // Compute a comparable score per candidate, then retain the best ties.
        switch rule.factor {
        case .size:
            return tiebreak(candidates, by: { members[$0].size }, prefer: rule.order)
        case .modificationDate:
            return tiebreak(candidates,
                            by: { members[$0].modTime?.timeIntervalSince1970 ?? -.infinity },
                            prefer: rule.order)
        case .creationDate:
            // Prefer the probed creationDate (EXIF / asset metadata) when the
            // scanner populated it; fall back to the modTime so older v1
            // ruleset users still get a meaningful comparison on exact scans.
            return tiebreak(candidates,
                            by: { (i: Int) -> Double in
                                if let d = members[i].mediaInfo?.creationDate {
                                    return d.timeIntervalSince1970
                                }
                                return members[i].modTime?.timeIntervalSince1970 ?? -.infinity
                            },
                            prefer: rule.order)
        case .fileNameLength:
            return tiebreak(candidates, by: { members[$0].name.count }, prefer: rule.order)
        case .format:
            // Without an explicit list, rank by extension stability:
            // lowercase extension equality dominates; otherwise tie.
            // This factor is mostly useful as a placeholder before the
            // user configures `extensionPriority` with their preferences.
            return candidates  // tie — let later rules decide
        case .extensionPriority:
            return tiebreakByExtensionList(candidates, members: members,
                                           preferred: rule.preferredExtensions)
        case .codec:
            // Two paths: explicit rule list (preferByList — the user types
            // "h265, h264, av1") or default rank (modern codec wins).
            if rule.order == .preferByList && !rule.preferredExtensions.isEmpty {
                let normalized = rule.preferredExtensions.map { $0.lowercased() }
                func r(_ i: Int) -> Int {
                    let codec = members[i].mediaInfo?.codec.rawValue.lowercased() ?? ""
                    return normalized.firstIndex(of: codec) ?? Int.max
                }
                return tiebreak(candidates, by: r, prefer: .preferSmaller)
            }
            return tiebreak(candidates,
                            by: { members[$0].mediaInfo?.codec.defaultRank ?? Int.max },
                            prefer: .preferSmaller)
        case .resolution:
            // Pixel area = width * height. Files with no probe data score 0
            // and so always lose to anything we did probe.
            return tiebreak(candidates,
                            by: { members[$0].mediaInfo?.pixelArea ?? 0 },
                            prefer: rule.order)
        case .mediaSimilarityType:
            // Per-group classification: every member of a given group has the
            // same matchType, so this factor only differentiates across
            // groups (i.e. it's a no-op within a group). Retained as a no-op
            // tie so chaining with other rules works as expected.
            _ = group.matchType
            return candidates
        case .watermarkScore:
            // Lower watermark score = cleaner image = preferred keeper.
            //
            // Unprobed files (audio scans / non-image files / probe failure)
            // are a no-op: if NONE of the candidates have a score, every
            // member ties and we pass through unchanged. If SOME do, the
            // unprobed ones get a neutral sentinel that's strictly worse
            // than "clean" (0) but strictly better than "watermarked" (0.5+),
            // so a known-clean file beats both an unknown and a watermarked
            // one — but an unknown still beats a known-watermarked file
            // (the user has no signal to flip that).
            let probed = candidates.contains { members[$0].watermark != nil }
            guard probed else { return candidates }
            return tiebreak(candidates,
                            by: { (i: Int) -> Double in
                                // Sentinel 0.25 sits between clean (0) and
                                // the 0.5 isLikelyWatermarked threshold.
                                members[i].watermark?.score ?? 0.25
                            },
                            prefer: rule.order)
        case .duration:
            // Track / video duration in seconds. Files without a probed
            // duration tie at -infinity so anything we did probe wins.
            return tiebreak(candidates,
                            by: { (i: Int) -> Double in
                                members[i].mediaInfo?.durationSeconds ?? -.infinity
                            },
                            prefer: rule.order)
        case .bitrate:
            // Combined bitrate in bits per second. Same unprobed treatment
            // as duration — Files without a number lose to anything probed.
            return tiebreak(candidates,
                            by: { (i: Int) -> Int in
                                members[i].mediaInfo?.bitrateBitsPerSecond ?? Int.min
                            },
                            prefer: rule.order)
        case .audioContent:
            // 1 = has audible audio, 0 = no/silent audio, -1 = unprobed.
            // No-op when no candidate has been probed; otherwise prefer
            // the audible one. Silent and unprobed both lose to audible,
            // and unprobed loses to "definitely silent" (silent has more
            // signal than unprobed).
            let probed = candidates.contains { members[$0].mediaInfo?.hasAudibleAudio != nil }
            guard probed else { return candidates }
            return tiebreak(candidates,
                            by: { (i: Int) -> Int in
                                switch members[i].mediaInfo?.hasAudibleAudio {
                                case .some(true):  return 2
                                case .some(false): return 1
                                case .none:        return 0
                                }
                            },
                            prefer: rule.order)
        }
    }

    /// Generic tiebreak: keep candidates whose score equals the best score
    /// (max for "preferLarger/Newer/Longer", min for "preferSmaller/Older/Shorter").
    private static func tiebreak<T: Comparable>(
        _ candidates: [Int],
        by score: (Int) -> T,
        prefer order: DoppelRule.Order
    ) -> [Int] {
        guard !candidates.isEmpty else { return candidates }
        let scored = candidates.map { ($0, score($0)) }
        let preferMax: Bool
        switch order {
        case .preferLarger, .preferNewer, .preferLonger:
            preferMax = true
        case .preferSmaller, .preferOlder, .preferShorter:
            preferMax = false
        case .preferByList:
            // Not meaningful for generic Comparable scoring — leave untouched.
            return candidates
        }
        guard let best = (preferMax ? scored.max(by: { $0.1 < $1.1 }) : scored.min(by: { $0.1 < $1.1 })) else {
            return candidates
        }
        return scored.filter { $0.1 == best.1 }.map { $0.0 }
    }

    private static func tiebreakByExtensionList(
        _ candidates: [Int],
        members: [DoppelFile],
        preferred: [String]
    ) -> [Int] {
        guard !preferred.isEmpty else { return candidates }
        let normalized = preferred.map { $0.lowercased() }
        // Lower index in the list = higher preference. Anything not in the
        // list gets a sentinel rank (Int.max) so they lose to listed items.
        func rank(_ idx: Int) -> Int {
            let ext = members[idx].extension.lowercased()
            return normalized.firstIndex(of: ext) ?? Int.max
        }
        return tiebreak(candidates, by: rank, prefer: .preferSmaller)
    }
}

// MARK: - Persistence

extension SharedData {
    /// UserDefaults key for the persisted DoppelRuleSet.
    private static var doppelRuleSetKey: String { "doppelRuleSet" }

    /// The user's saved DoppelRuleSet, falling back to defaults when none is stored
    /// or decoding fails. Setter persists to the app group.
    static var doppelRuleSet: DoppelRuleSet {
        get {
            guard let data = defaultsGroup?.data(forKey: doppelRuleSetKey) else {
                return DoppelRuleSet()
            }
            do {
                return try JSONDecoder().decode(DoppelRuleSet.self, from: data)
            } catch {
                // Stored data is corrupt or from a future version — fall back gracefully.
                return DoppelRuleSet()
            }
        }
        set {
            do {
                let data = try JSONEncoder().encode(newValue)
                defaultsGroup?.set(data, forKey: doppelRuleSetKey)
                defaultsGroup?.synchronize()
            } catch {
                // Encoding a Codable struct of value types should never fail in practice.
            }
        }
    }
}
