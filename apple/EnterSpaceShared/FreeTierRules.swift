//
//  FreeTierRules.swift
//  Enter Space
//
//  The free-tier rules, as pure decisions with no StoreKit, so they can be unit tested and are
//  identical in every target (app, Files extension, FSKit, tvOS, watch). The same rules run on
//  Windows, Linux and Android in ES Light (internal/entitle).
//
//  Free: ONE storage account ("remote"), with any number of encryption/alias layers stacked on
//  it, basic File Provider (Files app) access to it, and manual copy/sync/move tasks between it
//  and local folders. Reading, downloading and restoring your own data is always free, and
//  encryption itself is never gated. Paid: a second storage account, the macOS FSKit Finder
//  volume, versioned backups, and everything that runs by itself (schedules, background sync,
//  Photos auto-backup, watched folders, App Intents triggers, run at launch).
//  The free account can be changed once a day.
//

import Foundation

/// Reads the rclone configuration. Implemented over the app's rclone.conf and by tests.
protocol FreeTierConf {
    /// Backend type of a configured remote; nil when the remote is not configured.
    func type(of remote: String) -> String?
    /// One option of a configured remote ("" when unset).
    func option(_ key: String, of remote: String) -> String
}

/// What the user needs to buy to do something. A paid licence (monthly, yearly, lifetime,
/// grandfathered, or Miller Suite) grants all of them.
enum FreeTierFeature: String, CaseIterable {
    case moreRemotes     // a second storage account
    case moreTasks       // a third and later saved task
    case backups         // backups with version history / Time Portal records
    case automation      // anything that runs by itself
    case fskitMount      // the macOS FSKit Finder volume (basic Files integration stays free)
}

enum FreeTierRules {

    static let wrapperTypes: Set<String> = ["crypt", "alias", "chunker", "compress", "hasher", "cache"]
    static let mergeTypes: Set<String> = ["union", "combine"]

    /// "gdrive" for "gdrive:Photos"; nil for a local path or a Windows-style drive path.
    static func remoteName(of spec: String) -> String? {
        guard let colon = spec.firstIndex(of: ":"), colon != spec.startIndex else { return nil }
        let name = String(spec[spec.startIndex..<colon])
        if name.count == 1 { return nil }                       // "C:" style
        if name.contains("/") || name.contains("\\") { return nil }
        return name
    }

    /// The storage accounts a path really talks to. Crypt/alias/chunker/compress/hasher/cache
    /// layers resolve to what they wrap, union/combine to every upstream, local folders to none.
    /// A name missing from the config resolves to itself, so it still counts as a remote.
    static func roots(of spec: String, conf: FreeTierConf) -> [String] {
        var set = Set<String>()
        var seen = Set<String>()
        resolve(spec, conf, &set, &seen, 0)
        return set.sorted()
    }

    private static func resolve(_ raw: String, _ conf: FreeTierConf, _ set: inout Set<String>,
                                _ seen: inout Set<String>, _ depth: Int) {
        let spec = raw.trimmingCharacters(in: .whitespaces)
        guard depth <= 8, let name = remoteName(of: spec) else { return }
        guard let type = conf.type(of: name) else { set.insert(name); return }
        if type == "local" { return }
        if wrapperTypes.contains(type) {
            guard seen.insert(name).inserted else { return }
            resolve(conf.option("remote", of: name), conf, &set, &seen, depth + 1)
        } else if mergeTypes.contains(type) {
            guard seen.insert(name).inserted else { return }
            for var upstream in conf.option("upstreams", of: name).split(whereSeparator: \.isWhitespace).map(String.init) {
                if type == "combine", let eq = upstream.firstIndex(of: "=") {
                    upstream = String(upstream[upstream.index(after: eq)...])
                }
                for suffix in [":ro", ":nc", ":writeback"] where upstream.hasSuffix(suffix) {
                    upstream = String(upstream.dropLast(suffix.count))
                }
                resolve(upstream, conf, &set, &seen, depth + 1)
            }
        } else {
            set.insert(name)
        }
    }

    struct Verdict: Equatable {
        var allowed: Bool
        var feature: FreeTierFeature? = nil
        /// The storage account the free allowance should now be pinned to.
        var claim: String? = nil
    }

    /// `freeRemote` is the account the free allowance is already pinned to (nil if none yet).
    /// The first account ever used is pinned; after that any other account needs `.moreRemotes`.
    static func remotes(freeRemote: String?, roots: [String], paid: Bool) -> Verdict {
        if paid || roots.isEmpty { return Verdict(allowed: true) }
        guard let free = freeRemote else {
            return roots.count == 1 ? Verdict(allowed: true, claim: roots[0]) : Verdict(allowed: false, feature: .moreRemotes)
        }
        return roots.allSatisfy { $0 == free } ? Verdict(allowed: true) : Verdict(allowed: false, feature: .moreRemotes)
    }

    /// Whatever starts without the user pressing a button.
    enum Trigger: CaseIterable {
        case manual
        case schedule            // interval / daily / weekly
        case backgroundTask      // BGProcessingTask / BGAppRefresh sync
        case photosAutoBackup    // new-photo backup
        case watchedFolder       // FileChangeWatcher, folder watching
        case appIntent           // Shortcuts / App Intents trigger
        case onVolume            // external volume plugged in (macOS)
        case onLaunch            // run at app start / login

        var isAutomation: Bool { self != .manual }
    }

    /// A manual task is free (the remote limit still applies, see `remotes`); an automatic
    /// trigger is paid automation; a versioned backup is the paid backups feature.
    /// `paid` answers whether the licence grants a feature.
    static func task(trigger: Trigger, isBackup: Bool = false, paid: (FreeTierFeature) -> Bool) -> Verdict {
        if trigger.isAutomation && !paid(.automation) { return Verdict(allowed: false, feature: .automation) }
        if isBackup && !paid(.backups) { return Verdict(allowed: false, feature: .backups) }
        return Verdict(allowed: true)
    }

    /// The free tier holds this many saved manual tasks; more are paid (`.backups` covers
    /// versioned backups, `.moreTasks` the third and later saved task).
    static let freeTaskLimit = 2

    static func moreTasks(existing: Int, paid: (FreeTierFeature) -> Bool) -> Verdict {
        existing < freeTaskLimit || paid(.moreTasks) ? Verdict(allowed: true) : Verdict(allowed: false, feature: .moreTasks)
    }

    /// A saved task runs by hand once a day in the free tier; more often is paid automation.
    static let manualRunInterval: TimeInterval = 24 * 3600

    static func manualRun(last: Date?, now: Date, paid: (FreeTierFeature) -> Bool) -> (verdict: Verdict, nextAt: Date?) {
        guard let last, now.timeIntervalSince(last) < manualRunInterval, !paid(.automation) else { return (Verdict(allowed: true), nil) }
        return (Verdict(allowed: false, feature: .automation), last.addingTimeInterval(manualRunInterval))
    }

    /// Subscription not renewed: the remotes (of any type, in config order) whose path reaches an
    /// account other than the free one are hidden, remembered but not deleted.
    static func hiddenRemotes(names: [String], conf: FreeTierConf, free: String?) -> [String] {
        names.filter { name in roots(of: name + ":", conf: conf).contains { $0 != free } }
    }

    /// For a lapsed subscriber who has not chosen: the first real storage account in config order.
    static func firstAccount(names: [String], conf: FreeTierConf) -> String? {
        names.first { n in
            guard let t = conf.type(of: n) else { return false }
            return t != "local" && !wrapperTypes.contains(t) && !mergeTypes.contains(t)
        }
    }

    /// The free account can be changed once a day.
    static let freeRemoteCooldown: TimeInterval = 24 * 3600

    struct Pin: Equatable {
        var name: String?
        var since: Date?
    }

    enum PinError: Error, Equatable { case tooSoon(retryAt: Date) }

    /// The pinned account to enforce now. If the pinned account no longer exists it stays
    /// enforced for a day (delete-and-recreate is not a free swap), then the pin is free again.
    static func effectivePin(_ pin: Pin, conf: FreeTierConf, now: Date) -> String? {
        guard let name = pin.name else { return nil }
        if conf.type(of: name) != nil { return name }
        if let since = pin.since, now.timeIntervalSince(since) >= freeRemoteCooldown { return nil }
        return name
    }

    /// Choosing another free account: the first pin is free, later changes once a day.
    static func repin(_ pin: Pin, to name: String, now: Date) -> Result<Pin, PinError> {
        if pin.name == name { return .success(pin) }
        if pin.name != nil, let since = pin.since, now.timeIntervalSince(since) < freeRemoteCooldown {
            return .failure(.tooSoon(retryAt: since.addingTimeInterval(freeRemoteCooldown)))
        }
        return .success(Pin(name: name, since: now))
    }

    /// Edits to something that existed before the free tier: it keeps working, but cannot be
    /// pointed at a new account or gain automation.
    static func keptEditAllowed(oldRoots: [String], newRoots: [String], oldAuto: Bool, newAuto: Bool) -> Bool {
        if newAuto && !oldAuto { return false }
        return Set(newRoots).isSubset(of: Set(oldRoots))
    }

    /// An account the free tier does not cover opens read-only: reading stays free.
    static func isReadOnly(roots: [String], freeRemote: String?, paid: Bool) -> Bool {
        !remotes(freeRemote: freeRemote, roots: roots, paid: paid).allowed
    }
}
