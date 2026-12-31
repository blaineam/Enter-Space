//
//  FreeTierRules.swift
//  Enter Space
//
//  What someone who has not paid may open, as pure decisions with no StoreKit,
//  so they can be unit tested and used from any target.
//
//  Free: ONE remote, used by hand. Power tools (`PowerTool`) are paid, in the
//  free remote too. Crypt layers on it do not count; every other
//  layer (alias, union, combine, chunker, compress, hasher, cache, archive)
//  counts as more than one remote. Local folders cost nothing. No automation is
//  free. The free remote can be changed once a day. Nothing is ever deleted or
//  rewritten because of these rules: what is not covered is only locked.
//
//  Every type here is `nonisolated`: extensions and background code use them,
//  and the Apple TV target defaults to the main actor.
//

import Foundation

/// Reads an rclone configuration.
nonisolated protocol FreeTierConf {
    /// Backend type of a configured remote; nil when it is not configured.
    func type(of remote: String) -> String?
    /// One option of a configured remote ("" when unset).
    func option(_ key: String, of remote: String) -> String
}

nonisolated enum FreeTierRules {

    // MARK: Policy (one place each)

    /// Layers that do not count as a remote of their own.
    static let freeLayerTypes: Set<String> = ["crypt"]
    /// Backends that only wrap or join other remotes: never "the free remote".
    static let wrapperTypes: Set<String> = [
        "crypt", "alias", "chunker", "compress", "hasher", "cache", "archive", "union", "combine",
    ]
    /// The free remote can be changed once a day.
    static let freeRemoteCooldown: TimeInterval = 24 * 3600
    /// Layers followed before a path is refused.
    static let maxDepth = 8

    // MARK: Power tools

    /// Tools that go beyond opening and managing your own files. All are paid,
    /// in the free location too. Opening, previewing, restoring one file's old
    /// version from the provider, renaming one item, the media gallery,
    /// encryption and Files or Finder are not on this list.
    nonisolated enum PowerTool: String, CaseIterable {
        case duplicates, spaceInspector, editorAndGit, timePortal, versionSettings
        case publicLink, secureDrop, fileRequest, serving, bulkRename, backupReview
    }

    static func allows(_ tool: PowerTool, paid: Bool) -> Bool { paid }

    /// The tool an `enterspace://<host>` link or a File Provider action opens;
    /// nil when it only views.
    static func tool(forAction host: String) -> PowerTool? {
        switch host {
        case "code-editor", "open-editor": return .editorAndGit
        case "timeportal", "TimePortal": return .timePortal
        case "public-link", "PublicLink": return .publicLink
        case "request-files", "RequestFiles": return .fileRequest
        default: return nil
        }
    }

    // MARK: Paths

    nonisolated enum Spec: Equatable {
        case local
        /// An on-the-fly backend (":s3,…:") or a remote with inline overrides
        /// ("name,key=value:"). Either can reach any account.
        case inline
        case named(String)
    }

    /// Reads a path the way rclone does on Apple platforms: there are no drive
    /// letters, so a one-letter prefix is a remote like any other.
    static func parse(_ raw: String) -> Spec {
        let spec = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard spec.contains(":") else { return .local }
        if spec.hasPrefix(":") { return .inline }
        var name = ""
        for character in spec {
            if character == ":" { break }
            if character == "/" { return .local }
            if character == "," { return .inline }
            name.append(character)
        }
        return .named(name)
    }

    /// "gdrive" for "gdrive:Photos"; nil for a local path or an inline remote.
    static func remoteName(of spec: String) -> String? {
        if case .named(let name) = parse(spec) { return name }
        return nil
    }

    /// Whether `name` can be the free remote: a configured storage account,
    /// not a missing name, a local folder or a wrapper.
    static func isAccount(_ name: String, conf: FreeTierConf) -> Bool {
        guard let type = conf.type(of: name), !type.isEmpty, type != "local",
              !wrapperTypes.contains(type) else { return false }
        return conf.option("remote", of: name).isEmpty && conf.option("upstreams", of: name).isEmpty
    }

    /// The storage accounts a path really talks to: `[]` for local folders,
    /// `[account]` for an account or crypt layers over it, and nil when the
    /// free tier cannot open it at all (missing, inline, another kind of
    /// layer, or too deeply wrapped).
    static func roots(of spec: String, conf: FreeTierConf) -> [String]? {
        resolve(spec, conf, depth: 0)
    }

    private static func resolve(_ spec: String, _ conf: FreeTierConf, depth: Int) -> [String]? {
        let name: String
        switch parse(spec) {
        case .local: return []
        case .inline: return nil
        case .named(let parsed): name = parsed
        }
        guard depth <= maxDepth, let type = conf.type(of: name) else { return nil }
        if type == "local" { return [] }
        if freeLayerTypes.contains(type) || type == "alias" {
            let target = conf.option("remote", of: name)
            guard !target.isEmpty, let below = resolve(target, conf, depth: depth + 1) else { return nil }
            // An alias is free only as a name for a local folder.
            if type == "alias" { return below.isEmpty ? below : nil }
            return below
        }
        return isAccount(name, conf: conf) ? [name] : nil
    }

    // MARK: Allowance

    nonisolated struct Verdict: Equatable {
        var allowed: Bool
        /// The account the free allowance should now be pinned to.
        var claim: String? = nil
    }

    /// `freeRemote` is the account the allowance is pinned to (nil if none yet).
    /// The first account used is pinned; any other one needs a plan.
    /// `roots` comes from `roots(of:conf:)`.
    static func remotes(freeRemote: String?, roots: [String]?, paid: Bool) -> Verdict {
        if paid { return Verdict(allowed: true) }
        guard let roots else { return Verdict(allowed: false) }
        if roots.isEmpty { return Verdict(allowed: true) }
        guard let freeRemote else {
            return roots.count == 1 ? Verdict(allowed: true, claim: roots[0]) : Verdict(allowed: false)
        }
        return Verdict(allowed: roots.allSatisfy { $0 == freeRemote })
    }

    // MARK: The pin

    nonisolated struct Pin: Equatable {
        var name: String? = nil
        var since: Date? = nil
    }

    nonisolated enum PinError: Error, Equatable {
        case notAnAccount
        case tooSoon(retryAt: Date)
    }

    /// A date far in the future (a wrong clock) does not lock the choice forever.
    private static func coolingDown(since: Date, now: Date) -> Bool {
        abs(now.timeIntervalSince(since)) < freeRemoteCooldown
    }

    /// The pinned account to enforce now. A pinned account that is gone stays
    /// enforced for a day (delete and recreate is not a free swap).
    static func effectivePin(_ pin: Pin, conf: FreeTierConf, now: Date) -> String? {
        guard let name = pin.name else { return nil }
        if isAccount(name, conf: conf) { return name }
        guard let since = pin.since, coolingDown(since: since, now: now) else { return nil }
        return name
    }

    /// Choosing the free remote: the first choice is immediate, later changes
    /// are once a day. Only an existing storage account can be chosen.
    static func repin(_ pin: Pin, to name: String, conf: FreeTierConf, now: Date) -> Result<Pin, PinError> {
        guard isAccount(name, conf: conf) else { return .failure(.notAnAccount) }
        if pin.name == name { return .success(pin) }
        if pin.name != nil, let since = pin.since, coolingDown(since: since, now: now) {
            return .failure(.tooSoon(retryAt: since.addingTimeInterval(freeRemoteCooldown)))
        }
        return .success(Pin(name: name, since: now))
    }

    // MARK: Accounts

    /// Every storage account in the configuration. Internal and device-bound
    /// entries never count, and neither do local folders or wrappers.
    static func accounts(_ conf: FreeTierConfFile) -> [String] {
        conf.remoteNames.filter { name in
            !name.hasPrefix(".")
                && !name.hasSuffix(".flash-previewer")
                && !name.hasPrefix("__device_")
                && isAccount(name, conf: conf)
        }
    }

    /// The pinned account, or the only account while nothing is pinned. nil
    /// means the person has to pick one (or there is none).
    static func freeAccount(_ conf: FreeTierConfFile, pin: Pin, now: Date) -> String? {
        if let pinned = effectivePin(pin, conf: conf, now: now) { return pinned }
        let all = accounts(conf)
        return all.count == 1 ? all[0] : nil
    }

    // MARK: Names

    /// A new remote name that cannot be read as a path, an inline option or a
    /// config-file section.
    static func isValidNewName(_ name: String) -> Bool {
        guard let first = name.first, first != "-", first != ".",
              name == name.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return !name.contains { ":,/\\[]=\"'`".contains($0) || $0.isNewline }
    }
}

// MARK: - rclone.conf

/// `FreeTierConf` over rclone.conf text or the RC `config/dump` reply. An
/// encrypted or unreadable configuration reads as empty, which opens nothing.
nonisolated struct FreeTierConfFile: FreeTierConf, Equatable {
    private var sections: [String: [String: String]] = [:]
    /// Configured names, in file order (alphabetical from a dump).
    private(set) var remoteNames: [String] = []

    init(ini: String) {
        var current: String?
        for line in ini.components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text.hasPrefix("#") || text.hasPrefix(";") { continue }
            if text.hasPrefix("["), text.hasSuffix("]") {
                let name = String(text.dropFirst().dropLast())
                if sections[name] == nil {
                    sections[name] = [:]
                    remoteNames.append(name)
                }
                current = name
            } else if let current, let equals = text.firstIndex(of: "=") {
                let key = text[..<equals].trimmingCharacters(in: .whitespaces)
                var value = text[text.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                for quote in ["\"\"\"", "`", "\""]
                where value.count >= quote.count * 2 && value.hasPrefix(quote) && value.hasSuffix(quote) {
                    value = String(value.dropFirst(quote.count).dropLast(quote.count))
                    break
                }
                sections[current]?[key] = value
            }
        }
    }

    init?(dump: String) {
        guard let root = (try? JSONSerialization.jsonObject(with: Data(dump.utf8))) as? [String: Any],
              !(root["error"] is String && root["status"] != nil) else { return nil }
        for (name, value) in root {
            guard let options = value as? [String: Any] else { continue }
            sections[name] = options.compactMapValues { $0 as? String }
        }
        remoteNames = sections.keys.sorted()
    }

    func type(of remote: String) -> String? {
        sections[remote]?["type"]
    }

    func option(_ key: String, of remote: String) -> String {
        sections[remote]?[key] ?? ""
    }
}

// MARK: - The chosen free remote

/// Keeps the pin in the app group and in iCloud key-value storage, like other
/// settings. The newer choice wins, so the daily limit follows the user.
nonisolated struct FreeRemoteStore {
    static let key = "freeTierRemote"

    let defaults: UserDefaults?
    let kvs: NSUbiquitousKeyValueStore

    static var live: FreeRemoteStore {
        FreeRemoteStore(defaults: SharedData.defaultsGroup, kvs: .gatedDefault)
    }

    func load() -> FreeTierRules.Pin {
        let local = Self.pin(from: defaults?.object(forKey: Self.key))
        let roamed = Self.pin(from: kvs.object(forKey: Self.key))
        guard let local else { return roamed ?? FreeTierRules.Pin() }
        guard let roamed else { return local }
        return (roamed.since ?? .distantPast) > (local.since ?? .distantPast) ? roamed : local
    }

    func save(_ pin: FreeTierRules.Pin) {
        guard let name = pin.name, let since = pin.since else { return }
        let value: [String: Any] = ["name": name, "since": since.timeIntervalSince1970]
        defaults?.set(value, forKey: Self.key)
        kvs.set(value, forKey: Self.key)
        kvs.synchronize()
    }

    private static func pin(from value: Any?) -> FreeTierRules.Pin? {
        guard let dictionary = value as? [String: Any],
              let name = dictionary["name"] as? String,
              let since = dictionary["since"] as? Double else { return nil }
        return FreeTierRules.Pin(name: name, since: Date(timeIntervalSince1970: since))
    }
}
