//
//  FreeAccess.swift
//  Enter Space
//
//  The one place that says what someone without a plan may do on iPhone, iPad
//  and Mac, in the app and in the File Provider extensions. `FreeTierRules`
//  holds the decisions; this gives them the plan, the configuration and the
//  chosen location. Every way to storage asks here: the rclone requests
//  (`Rclone.request`), the in-process calls (`DirectRcloneInterface`), copy
//  and automation entry points, and the screens.
//
//  Free: one location (encryption layers on it included), used by hand. No
//  copying, syncing, saved tasks, automation or power tools. Nothing is deleted or rewritten
//  because of this: what is not covered is only locked.
//
//  Apple TV has its own free home (`TVFreeHomeView`) and does not use this.
//

import Foundation

/// What a paid-plan refusal or screen is about.
nonisolated public enum PlanFeature: String, Sendable {
    case location, copying, automation, serving, webInterface, watch, theater, music, photos, tools
}

#if !os(tvOS)
import Rclone

nonisolated public enum FreeAccess {

    public typealias Feature = PlanFeature

    public struct Refusal: LocalizedError, Equatable, Sendable {
        public let feature: Feature
        public var errorDescription: String? {
            switch feature {
            case .location:
                return String(localized: "This location is locked on the free plan. Choose it as your free location, or see the paid plans. Nothing was deleted.")
            default:
                return String(localized: "This is part of a paid plan. Paid plans are optional.")
            }
        }
    }

    /// Where the facts come from. Replaced by tests.
    struct Environment {
        var defaults: UserDefaults?
        var kvs: NSUbiquitousKeyValueStore
        /// The rclone configuration, decrypted.
        var config: () -> String
        var now: () -> Date

        static var live: Environment {
            Environment(defaults: UserDefaults(suiteName: ESAppGroup.id),
                        kvs: .gatedDefault,
                        config: {
                            var text = DirectRcloneInterface.shared.loadConfigFromAllSources()
                            if RcloneConfCrypto.isEncrypted(text) {
                                var error: NSError?
                                text = RcloneDumpConfigPlaintext(&error)
                            }
                            return text
                        },
                        now: { Date() })
        }
    }

    /// Posted when the plan or the chosen location changes in this process.
    public static let didChange = Notification.Name("ESFreeAccessDidChange")
    /// Posted when someone reaches for a paid feature; `userInfo["feature"]`.
    public static let paidFeatureRequested = Notification.Name("ESPaidFeatureRequested")
    /// Written by the app for the extensions.
    static let planFlagKey = "EnterSpace_SubscriptionActive"
    static let lastActiveKey = "EnterSpace_SubscriptionLastActiveAt"
    static let confirmationGrace: TimeInterval = 24 * 3600

    /// Whether the app's record says a plan is running. The flag is briefly
    /// false or absent while StoreKit or the Keychain is slow, so a recent
    /// confirmation wins over it; a timestamp from the future never counts.
    static func planConfirmed(flag: Bool?, lastActive: Date?, now: Date) -> Bool {
        if flag == true { return true }
        guard let lastActive else { return false }
        let age = now.timeIntervalSince(lastActive)
        return age >= 0 && age < confirmationGrace
    }
    /// Set when a plan ends, so the app asks which location stays open.
    static let pickerPendingKey = "freeTierPickerPending"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var appPlanIsFree: Bool?
    nonisolated(unsafe) private static var cachedConf: (conf: FreeTierConfFile, read: Date)?
    nonisolated(unsafe) private static var testEnvironment: Environment?

    private static var environment: Environment {
        lock.lock()
        let tested = testEnvironment
        lock.unlock()
        return tested ?? .live
    }

    #if DEBUG
    /// Unit tests only. nil restores the live sources and forgets the plan.
    static func override(_ environment: Environment?, isFree: Bool? = nil) {
        lock.lock(); defer { lock.unlock() }
        testEnvironment = environment
        appPlanIsFree = isFree
        cachedConf = nil
    }
    #endif

    // MARK: - Plan

    /// The app tells this what StoreKit answered. Never called for `.loading`.
    static func setPlan(isFree: Bool) {
        lock.lock()
        #if DEBUG
        // The test host's own StoreKit answer must not put other tests on the
        // free plan; tests of the free plan set their own sources first.
        if ESKeychain.isTestProcess && testEnvironment == nil {
            lock.unlock()
            return
        }
        #endif
        let previous = appPlanIsFree
        appPlanIsFree = isFree
        lock.unlock()
        let environment = environment
        // A plan (or trial) just ended: ask which location stays open.
        if isFree, environment.defaults?.bool(forKey: "freeTierHadPlan") == true {
            environment.defaults?.set(true, forKey: pickerPendingKey)
        }
        environment.defaults?.set(!isFree, forKey: "freeTierHadPlan")
        if isFree {
            environment.defaults?.set(String(localized: "%@ (Paid)"), forKey: paidLabelKey)
        } else {
            environment.defaults?.removeObject(forKey: paidLabelKey)
        }
        // A plan is running: nothing to choose.
        if !isFree { environment.defaults?.set(false, forKey: pickerPendingKey) }
        if previous != isFree { post(didChange) }
    }

    /// Same keys and grace as the app writes for the extensions.
    public static var isFree: Bool {
        lock.lock()
        let known = appPlanIsFree
        let tested = testEnvironment != nil
        lock.unlock()
        if let known { return known }
        #if DEBUG
        // A test that did not set a plan is not about the free plan.
        if ESKeychain.isTestProcess && !tested { return false }
        #endif
        let defaults = environment.defaults
        let flag = defaults?.object(forKey: planFlagKey) as? Bool
        let stamp = defaults?.object(forKey: lastActiveKey) as? Double
        if planConfirmed(flag: flag, lastActive: stamp.map { Date(timeIntervalSince1970: $0) },
                         now: environment.now()) { return false }
        #if FILE_PROVIDER_EXTENSION
        return true
        #else
        // Not answered yet is not free.
        return flag == false
        #endif
    }

    /// Scheduled syncs, saved tasks, backups, watched folders, offline pins,
    /// Shortcuts and everything else that runs without a hand on it.
    public static var automationAllowed: Bool { !isFree }
    /// Copy, move and upload jobs. Reading and saving your own files is not one.
    public static var copyingAllowed: Bool { !isFree }

    /// Whether `tool` may be used.
    static func allows(tool: FreeTierRules.PowerTool) -> Bool {
        FreeTierRules.allows(tool, paid: !isFree)
    }

    /// The app's localized "%@ (Paid)" while there is no plan, nil with one.
    /// The share extensions read it to label their paid actions.
    static let paidLabelKey = "freeTierPaidLabel"

    /// False, after saying why on screen, when `feature` needs a plan.
    @discardableResult
    public static func require(_ feature: Feature) -> Bool {
        guard isFree else { return true }
        requestPaid(feature)
        return false
    }

    public static func requestPaid(_ feature: Feature) {
        post(paidFeatureRequested, ["feature": feature.rawValue])
    }

    private static func post(_ name: Notification.Name, _ info: [String: String]? = nil) {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: name, object: nil, userInfo: info)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: name, object: nil, userInfo: info)
            }
        }
    }

    // MARK: - Configuration and pin

    private static func conf(fresh: Bool = false) -> FreeTierConfFile {
        let environment = environment
        lock.lock()
        let cached = cachedConf
        lock.unlock()
        if !fresh, let cached, environment.now().timeIntervalSince(cached.read) < 3 { return cached.conf }
        let conf = FreeTierConfFile(ini: environment.config())
        lock.lock()
        cachedConf = (conf, environment.now())
        lock.unlock()
        return conf
    }

    private static var store: FreeRemoteStore {
        let environment = environment
        return FreeRemoteStore(defaults: environment.defaults, kvs: environment.kvs)
    }

    /// Every storage account that could be the free location.
    public static func accounts() -> [String] { FreeTierRules.accounts(conf()) }

    /// The location that is open on the free plan; nil until one is picked.
    public static func freeLocation() -> String? {
        FreeTierRules.freeAccount(conf(), pin: store.load(), now: environment.now())
    }

    /// Whether the app should ask which location stays open.
    public static var needsChoice: Bool {
        guard isFree, accounts().count > 1 else { return false }
        return freeLocation() == nil || environment.defaults?.bool(forKey: pickerPendingKey) == true
    }

    public static func dismissChoice() {
        environment.defaults?.set(false, forKey: pickerPendingKey)
    }

    /// Make `name` the free location (once a day).
    static func choose(_ name: String) -> Result<Void, FreeTierRules.PinError> {
        let environment = environment
        switch FreeTierRules.repin(store.load(), to: name, conf: conf(fresh: true), now: environment.now()) {
        case .success(let pin):
            store.save(pin)
            dismissChoice()
            post(didChange)
            return .success(())
        case .failure(let error):
            return .failure(error)
        }
    }

    /// The chosen location keeps its place when it is renamed.
    static func didRename(_ old: String, to new: String) {
        let pin = store.load()
        lock.lock()
        cachedConf = nil
        lock.unlock()
        guard pin.name == old else { return }
        store.save(FreeTierRules.Pin(name: new, since: pin.since))
        post(didChange)
    }

    /// Renaming another location to the name of the removed free one would be
    /// a second switch in a day.
    static func refusesRename(to new: String) -> Bool {
        guard isFree else { return false }
        let pin = store.load()
        guard pin.name == new else { return false }
        return FreeTierRules.effectivePin(pin, conf: conf(fresh: true), now: environment.now()) == new
    }

    // MARK: - Locations

    /// "gdrive" of "gdrive:Photos"; a bare remote name gains the colon.
    private static func spec(forRemote name: String) -> String {
        name.contains(":") ? name : name + ":"
    }

    /// Whether the path `spec` may be reached. With `claim`, using the only
    /// account makes it the chosen one, so deleting it is not a free swap.
    public static func allows(_ spec: String, claim: Bool = true) -> Bool {
        guard isFree else { return true }
        // rclone's on-the-fly local backend is a local path.
        if spec.hasPrefix(":local:") || spec.hasPrefix(":local,") { return true }
        // "name,versions:" lists the old versions of `name`: the same location.
        // Any other inline option stays refused.
        var spec = spec
        if let colon = spec.firstIndex(of: ":"), spec[..<colon].hasSuffix(",versions") {
            spec.removeSubrange(spec.index(colon, offsetBy: -",versions".count)..<colon)
        }
        let name: String
        switch FreeTierRules.parse(spec) {
        case .local: return true
        case .inline: return false
        case .named(let parsed): name = parsed
        }
        var config = conf()
        if config.type(of: name) == nil { config = conf(fresh: true) }
        if config.type(of: name) == nil {
            // "local" is how the app names the device's own files; a device
            // folder is also referred to without its device prefix.
            if name == "local" { return true }
            if let full = config.remoteNames.first(where: {
                $0 != name && RemoteLockdownState.canonical($0) == name
            }) {
                return allows(full + ":", claim: claim)
            }
        }
        guard let roots = FreeTierRules.roots(of: name + ":", conf: config) else { return false }
        if roots.isEmpty { return true }
        guard roots.count == 1 else { return false }
        let now = environment.now()
        let pin = store.load()
        guard FreeTierRules.freeAccount(config, pin: pin, now: now) == roots[0] else { return false }
        if claim, pin.name != roots[0],
           case .success(let new) = FreeTierRules.repin(pin, to: roots[0], conf: config, now: now) {
            store.save(new)
        }
        return true
    }

    /// Whether the remote named `name` is locked by the free plan.
    public static func isLocked(_ name: String) -> Bool {
        !name.isEmpty && !allows(spec(forRemote: name), claim: false)
    }

    /// Throws when `spec` is a locked location.
    public static func requireLocation(_ spec: String) throws {
        guard allows(spec) else { throw Refusal(feature: .location) }
    }

    /// A copy or move between two paths. Saving to the device (reading your own
    /// data) and moving inside one location are not copying jobs.
    public static func requireTransfer(from source: String, to destination: String) throws {
        guard isFree else { return }
        try requireLocation(source)
        try requireLocation(destination)
        if isLocalPath(destination) { return }
        if FreeTierRules.remoteName(of: source) == FreeTierRules.remoteName(of: destination) { return }
        throw Refusal(feature: .copying)
    }

    static func isLocalPath(_ spec: String) -> Bool {
        spec.hasPrefix(":local:") || spec.hasPrefix(":local,") || FreeTierRules.parse(spec) == .local
    }

    // MARK: - rclone requests

    private static let pathKeys = ["fs", "srcFs", "dstFs", "path1", "path2"]

    /// Why the rc request may not be sent, or nil. `endpoint` may carry the
    /// parameters as a query, as the app's requests often do.
    public static func refusal(endpoint: String, json: Data? = nil) -> Refusal? {
        guard isFree else { return nil }
        let parts = endpoint.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let method = parts[0].drop(while: { $0 == "/" })
        // Runs any rclone command, so it cannot be checked.
        if method == "core/command" { return Refusal(feature: .automation) }
        if method == "sync/bisync" { return Refusal(feature: .copying) }
        // Making a public link is a tool; removing one is not.
        if method == "operations/publiclink" {
            let object = json.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            let unlink = object?["unlink"] as? Bool == true || endpoint.contains("unlink=true")
            if !unlink { return Refusal(feature: .tools) }
        }

        var values: [String: String] = [:]
        if parts.count > 1 {
            for pair in parts[1].split(separator: "&") {
                let keyValue = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard keyValue.count == 2 else { continue }
                let value = String(keyValue[1])
                values[String(keyValue[0])] = value.removingPercentEncoding ?? value
            }
        }
        if let json, let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] {
            for key in pathKeys {
                if let value = object[key] as? String { values[key] = value }
            }
        }
        for key in pathKeys {
            if let value = values[key], !allows(value) { return Refusal(feature: .location) }
        }
        if method.hasPrefix("sync/"), let source = values["srcFs"], let destination = values["dstFs"] {
            do {
                try requireTransfer(from: source, to: destination)
            } catch {
                return error as? Refusal
            }
        }
        return nil
    }
}
#endif
