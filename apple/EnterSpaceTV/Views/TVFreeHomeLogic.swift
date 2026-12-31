//
//  TVFreeHomeLogic.swift
//  EnterSpaceTV
//
//  Which storage the free Apple TV home shows, what a press on it does, and
//  what the restricted add form may offer. Pure, on top of FreeTierRules.
//

import Foundation

enum TVFreeHomeLogic {

    struct Item: Identifiable, Equatable {
        var name: String
        var type: String
        /// Openable now, or on a first press.
        var isOpen: Bool
        /// Open, or a layer that no longer leads anywhere.
        var canDelete: Bool
        var id: String { name }
    }

    enum Press: Equatable {
        /// Open it, first pinning `claim` when set.
        case open(claim: String?)
        /// Ask before making this account the free one.
        case choose(String)
        case locked
    }

    /// What the line above the storage says.
    enum Message: Equatable {
        case removed(String, retryAt: Date)
        case hidden
        case chooseOne
    }

    /// Which account the add tile may create.
    enum AccountAdd: Equatable {
        case anyName
        /// Only the pinned account, which is gone, under its old name.
        case named(String)
    }

    /// Configured remotes, hidden ones included. Internal and device-bound
    /// entries never count, and neither do local folders.
    private static func configured(_ conf: FreeTierConfFile) -> [String] {
        conf.remoteNames.filter { name in
            !name.hasPrefix(".")
                && !name.hasSuffix(".flash-previewer")
                && !DeviceIdentifier.isDeviceSpecificRemote(name)
                && FreeTierRules.roots(of: name + ":", conf: conf) != []
        }
    }

    /// Configured remotes this screen may list. Hidden ones never appear.
    static func listed(_ conf: FreeTierConfFile, hidden: Set<String>) -> [String] {
        configured(conf).filter { !hidden.contains($0) }
    }

    /// Every storage account. Hiding one does not remove it, so this decides
    /// what exists; `hidden` only limits what is shown.
    static func accounts(_ conf: FreeTierConfFile) -> [String] {
        FreeTierRules.accounts(conf)
    }

    /// The pinned account, or the only account while nothing is pinned.
    static func freeAccount(_ conf: FreeTierConfFile, pin: FreeTierRules.Pin,
                            now: Date) -> String? {
        FreeTierRules.freeAccount(conf, pin: pin, now: now)
    }

    static func accountAdd(_ conf: FreeTierConfFile, pin: FreeTierRules.Pin,
                           now: Date) -> AccountAdd? {
        let all = accounts(conf)
        if let pinned = FreeTierRules.effectivePin(pin, conf: conf, now: now) {
            return all.contains(pinned) ? nil : .named(pinned)
        }
        return all.isEmpty ? .anyName : nil
    }

    /// The remotes a new layer may wrap; nil when no layer can be added.
    static func layerTargets(_ conf: FreeTierConfFile, pin: FreeTierRules.Pin,
                             hidden: Set<String>, now: Date) -> Set<String>? {
        guard let free = freeAccount(conf, pin: pin, now: now),
              !hidden.contains(free), accounts(conf).contains(free) else { return nil }
        return Set(listed(conf, hidden: hidden).filter {
            FreeTierRules.roots(of: $0 + ":", conf: conf) == [free]
        })
    }

    static func message(_ conf: FreeTierConfFile, pin: FreeTierRules.Pin,
                        hidden: Set<String>, now: Date) -> Message? {
        let all = accounts(conf)
        if let pinned = FreeTierRules.effectivePin(pin, conf: conf, now: now) {
            if !all.contains(pinned) {
                guard let since = pin.since else { return nil }
                return .removed(pinned, retryAt: since.addingTimeInterval(FreeTierRules.freeRemoteCooldown))
            }
            return hidden.contains(pinned) ? .hidden : nil
        }
        if !all.isEmpty, all.allSatisfy({ hidden.contains($0) }) { return .hidden }
        return all.count > 1 ? .chooseOne : nil
    }

    /// A crypt layer whose storage was never chosen or has been deleted. A
    /// layer over storage that merely needs a plan is not one.
    static func isBrokenLayer(_ name: String, conf: FreeTierConfFile) -> Bool {
        var current = name
        for _ in 0...FreeTierRules.maxDepth {
            guard let type = conf.type(of: current) else { return true }
            guard FreeTierRules.freeLayerTypes.contains(type) else { return false }
            let target = conf.option("remote", of: current)
            if target.isEmpty { return true }
            guard let next = FreeTierRules.remoteName(of: target) else { return false }
            current = next
        }
        return false
    }

    static func press(_ name: String, conf: FreeTierConfFile, pin: FreeTierRules.Pin,
                      hidden: Set<String>, now: Date) -> Press {
        guard listed(conf, hidden: hidden).contains(name),
              let roots = FreeTierRules.roots(of: name + ":", conf: conf),
              roots.count == 1 else { return .locked }
        let pinned = FreeTierRules.effectivePin(pin, conf: conf, now: now)
        if pinned == nil, accounts(conf).count > 1 {
            return name == roots[0] ? .choose(name) : .locked
        }
        let verdict = FreeTierRules.remotes(freeRemote: pinned, roots: roots, paid: false)
        if verdict.allowed { return .open(claim: verdict.claim) }
        return name == roots[0] ? .choose(name) : .locked
    }

    static func items(_ conf: FreeTierConfFile, pin: FreeTierRules.Pin,
                      hidden: Set<String>, now: Date) -> [Item] {
        listed(conf, hidden: hidden).map { name in
            var isOpen = false
            if case .open = press(name, conf: conf, pin: pin, hidden: hidden, now: now) { isOpen = true }
            return Item(name: name, type: conf.type(of: name) ?? "", isOpen: isOpen,
                        canDelete: isOpen || isBrokenLayer(name, conf: conf))
        }
    }
}

/// The limits of the add form on the free home.
struct TVFreeFormLimits: Identifiable {
    enum Step: Equatable {
        /// The one storage account.
        case account
        /// A crypt layer over it.
        case layer
    }

    let id = UUID()
    var step: Step
    /// Remotes a layer may wrap.
    var pickableNames: Set<String> = []
    /// Every configured name: adding over one would rewrite it.
    var reservedNames: Set<String> = []
    /// Set when only the removed free storage may be added back.
    var requiredName: String? = nil

    func offers(_ providerType: String) -> Bool {
        switch step {
        case .layer:
            return FreeTierRules.freeLayerTypes.contains(providerType)
        case .account:
            return providerType != "local"
                && !FreeTierRules.wrapperTypes.contains(providerType)
                && !TVRemoteFormView.oauthProviders.contains(providerType)
        }
    }

    /// Why `name` cannot be used, or nil when it can.
    func nameProblem(_ name: String) -> String? {
        if let requiredName, name != requiredName {
            return String(localized: "Use the name \(requiredName).")
        }
        // A required name already existed once, whatever it is made of.
        if requiredName == nil, !FreeTierRules.isValidNewName(name) {
            return String(localized: "Choose a name without punctuation such as : , / [ ] or =.")
        }
        if reservedNames.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            return String(localized: "This name is already in use.")
        }
        return nil
    }

    /// Why a layer over `target` cannot be saved, or nil when it can.
    func targetProblem(_ target: String?) -> String? {
        guard step == .layer else { return nil }
        if let target, let name = FreeTierRules.remoteName(of: target), pickableNames.contains(name) {
            return nil
        }
        return String(localized: "Choose the storage for this layer.")
    }
}
