//
//  RemoteLockdown.swift
//  EnterSpaceShared
//
//  Lockdown: remotes that can be reached only for a while after the person has
//  authenticated. This file says which remotes are locked right now; the app,
//  the File Provider extension and every other way in ask it.
//
//  It is an access lock, not encryption: the config still holds the remote's
//  credentials, and scheduled syncs keep using them.
//
//  Compiled into the app and the File Provider extensions.
//

import Foundation

/// What is locked down on this device, and what is unlocked until when.
nonisolated public struct RemoteLockdownState: Codable, Equatable, Sendable {
    /// Remotes the person put in lockdown.
    public var locked: Set<String> = []
    /// What each layered remote (crypt, alias, union and the like) is built
    /// on, as of the last config the app read. Kept here so that a process that
    /// cannot read the config still knows what a locked remote covers.
    public var layers: [String: [String]] = [:]
    /// When each lockdown remote's current unlock ends.
    public var unlockedUntil: [String: Date] = [:]
    public var timeoutSeconds: Int?

    public init() {}

    public var timeout: LockTimeout { LockTimeout.stored(timeoutSeconds) }

    /// Names are compared without the device prefix, because the same storage
    /// location is referred to both ways.
    static func canonical(_ name: String) -> String {
        guard name.hasPrefix("__device_"),
              let end = name.range(of: "__", range: name.index(name.startIndex, offsetBy: 9)..<name.endIndex)
        else { return name }
        return String(name[end.upperBound...])
    }

    // MARK: Layers

    /// The remotes each section of an rclone config is built on.
    public static func layers(inConfig config: String) -> [String: [String]] {
        var result: [String: [String]] = [:]
        var section: String?
        for rawLine in config.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast())
                continue
            }
            guard let section, let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            let targets: [String]
            switch key {
            case "remote":
                targets = [value]
            case "upstreams":
                targets = splitUpstreams(value)
            default:
                continue
            }
            for target in targets {
                if let name = remoteName(in: target) {
                    result[section, default: []].append(name)
                }
            }
        }
        return result
    }

    /// `upstreams` is a space separated list; an entry with spaces is quoted.
    private static func splitUpstreams(_ value: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quoted = false
        for character in value {
            if character == "\"" {
                quoted.toggle()
            } else if character == " " && !quoted {
                if !current.isEmpty { parts.append(current) }
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// The remote a target such as `name:path`, `dir=name:path` or
    /// `name,option=1:path` refers to; nil for a local path.
    private static func remoteName(in target: String) -> String? {
        guard let colon = target.firstIndex(of: ":") else { return nil }
        var name = target[..<colon]
        // combine's `dir=remote:`; a connection string's options come after a comma.
        if let comma = name.firstIndex(of: ",") { name = name[..<comma] }
        if let equals = name.firstIndex(of: "=") { name = name[name.index(after: equals)...] }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed.contains("/") ? nil : trimmed
    }

    // MARK: Questions

    /// The lockdown remotes that guard `name`: itself and everything under it.
    /// `live` adds the layers of a config read just now.
    public func guards(of name: String, live: [String: [String]] = [:]) -> Set<String> {
        guard !locked.isEmpty else { return [] }
        var below: [String: [String]] = [:]
        for source in [layers, live] {
            for (remote, targets) in source {
                below[Self.canonical(remote), default: []] += targets.map(Self.canonical)
            }
        }
        var seen: Set<String> = []
        var queue = [Self.canonical(name)]
        while let next = queue.popLast() {
            guard seen.insert(next).inserted else { continue }
            queue += below[next] ?? []
        }
        return Set(locked.filter { seen.contains(Self.canonical($0)) })
    }

    /// Whether the unlock of the lockdown remote `name` is still running. One
    /// that would end later than a full timeout from now was made with the
    /// clock ahead of where it is, and does not count.
    public func hasRunningUnlock(_ name: String, now: Date) -> Bool {
        guard let until = unlockedUntil[name] else { return false }
        let remaining = until.timeIntervalSince(now)
        return remaining > 0 && remaining <= timeout.seconds + 1
    }

    /// Whether `name` may not be reached at `now`.
    public func isLocked(_ name: String, live: [String: [String]] = [:], now: Date) -> Bool {
        guards(of: name, live: live).contains { !hasRunningUnlock($0, now: now) }
    }

    // MARK: Changes

    public mutating func setLockdown(_ on: Bool, for name: String) {
        if on { locked.insert(name) } else { locked.remove(name) }
        unlockedUntil[name] = nil
    }

    /// A remote was renamed: its lockdown, unlock and place in the layers go
    /// with it.
    public mutating func rename(_ old: String, to new: String) {
        if locked.remove(old) != nil { locked.insert(new) }
        if let until = unlockedUntil.removeValue(forKey: old) { unlockedUntil[new] = until }
        if let targets = layers.removeValue(forKey: old) { layers[new] = targets }
        layers = layers.mapValues { $0.map { $0 == old ? new : $0 } }
    }

    /// A remote was deleted.
    public mutating func forget(_ name: String) {
        locked.remove(name)
        unlockedUntil[name] = nil
        layers[name] = nil
    }

    /// Unlock every lockdown remote guarding `name` for one timeout.
    public mutating func unlock(_ name: String, live: [String: [String]] = [:], now: Date) {
        for guardName in guards(of: name, live: live) {
            unlockedUntil[guardName] = now.addingTimeInterval(timeout.seconds)
        }
    }

    public mutating func lockAgain(_ name: String, live: [String: [String]] = [:]) {
        for guardName in guards(of: name, live: live) {
            unlockedUntil[guardName] = nil
        }
    }

    public mutating func lockAll() {
        unlockedUntil = [:]
    }

    /// Whether any lockdown remote is locked at `now`.
    public func anyLocked(now: Date) -> Bool {
        locked.contains { !hasRunningUnlock($0, now: now) }
    }

    /// An htpasswd file's `contents` with every account but `user` removed.
    public static func htpasswd(_ contents: String, keepingOnly user: String) -> String {
        contents.split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix(user + ":") }
            .map { $0 + "\n" }
            .joined()
    }

    /// The next moment at which an unlock ends, if any is running.
    public func nextExpiry(now: Date) -> Date? {
        unlockedUntil.keys.filter { hasRunningUnlock($0, now: now) }
            .compactMap { unlockedUntil[$0] }.min()
    }
}

/// The lockdown state this device keeps.
nonisolated public final class RemoteLockdown: @unchecked Sendable {
    /// Where the state is kept. Replaced by tests.
    ///
    /// `secure` is the Keychain, which other programs cannot edit. `mirror` is
    /// a second record of what is locked, without any unlocks, for a moment at
    /// which the Keychain cannot be read: what either one says is locked, is.
    public struct Storage: Sendable {
        public var readSecure: @Sendable () -> Data?
        public var writeSecure: @Sendable (Data) -> Bool
        public var readMirror: @Sendable () -> Data?
        public var writeMirror: @Sendable (Data) -> Void

        public init(readSecure: @escaping @Sendable () -> Data?,
                    writeSecure: @escaping @Sendable (Data) -> Bool,
                    readMirror: @escaping @Sendable () -> Data?,
                    writeMirror: @escaping @Sendable (Data) -> Void) {
            self.readSecure = readSecure
            self.writeSecure = writeSecure
            self.readMirror = readMirror
            self.writeMirror = writeMirror
        }
    }

    /// Posted in the process that changed the state.
    public static let didChange = Notification.Name("ESRemoteLockdownDidChange")

    private let storage: Storage
    private let now: @Sendable () -> Date
    private let guardLock = NSLock()
    private var cached: (state: RemoteLockdownState, read: Date)?
    /// How long a read is trusted. Short, because another process changes it.
    private let cacheLifetime: TimeInterval

    public init(storage: Storage, cacheLifetime: TimeInterval = 1,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.storage = storage
        self.cacheLifetime = cacheLifetime
        self.now = now
    }

    public var state: RemoteLockdownState {
        guardLock.lock(); defer { guardLock.unlock() }
        return load()
    }

    private func load() -> RemoteLockdownState {
        let time = Date()
        if let cached, time.timeIntervalSince(cached.read) < cacheLifetime { return cached.state }
        let decoder = JSONDecoder()
        let secure = storage.readSecure().flatMap { try? decoder.decode(RemoteLockdownState.self, from: $0) }
        let mirror = storage.readMirror().flatMap { try? decoder.decode(RemoteLockdownState.self, from: $0) }
        var state = secure ?? RemoteLockdownState()
        if let mirror {
            state.locked.formUnion(mirror.locked)
            if secure == nil {
                state.layers = mirror.layers
                state.timeoutSeconds = mirror.timeoutSeconds
            }
        }
        cached = (state, time)
        return state
    }

    /// Apply `change` and keep the result. False if it could not be kept, in
    /// which case nothing changed.
    @discardableResult
    public func update(_ change: (inout RemoteLockdownState) -> Void) -> Bool {
        guardLock.lock()
        cached = nil
        let before = load()
        var after = before
        change(&after)
        var kept = true
        if after != before {
            var mirrored = after
            mirrored.unlockedUntil = [:]
            let encoder = JSONEncoder()
            if let secure = try? encoder.encode(after), let mirror = try? encoder.encode(mirrored),
               storage.writeSecure(secure) {
                storage.writeMirror(mirror)
            } else {
                kept = false
            }
            cached = nil
        }
        guardLock.unlock()
        if kept && after != before {
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        }
        return kept
    }

    /// Whether `name` may not be reached right now.
    public func isLocked(_ name: String, live: [String: [String]] = [:]) -> Bool {
        state.isLocked(name, live: live, now: now())
    }

    /// Whether `name` is a lockdown remote or built on one, locked or not.
    public func isGuarded(_ name: String, live: [String: [String]] = [:]) -> Bool {
        !state.guards(of: name, live: live).isEmpty
    }

    public var hasLockdownRemotes: Bool { !state.locked.isEmpty }

    public func currentDate() -> Date { now() }
}

#if !os(tvOS)
extension RemoteLockdown.Storage {
    private static let key = "remote-lockdown"
    private static let mirrorKey = "RemoteLockdownMirror"

    /// The device-local Keychain, which the app and the File Provider share.
    /// Readable after the first unlock of the device, so an extension working
    /// in the background can still tell what is locked.
    public static var live: RemoteLockdown.Storage {
        RemoteLockdown.Storage(
            readSecure: { KeychainManager.shared.getDataDeviceLocal(forKey: key) },
            writeSecure: {
                KeychainManager.shared.setDataDeviceLocal(
                    $0, forKey: key, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
            },
            readMirror: { UserDefaults(suiteName: ESAppGroup.id)?.data(forKey: mirrorKey) },
            writeMirror: { UserDefaults(suiteName: ESAppGroup.id)?.set($0, forKey: mirrorKey) })
    }
}

/// The question every way in to a remote asks.
nonisolated public enum ESLockdown {
    public static let shared = RemoteLockdown(storage: .live)

    private static let layersLock = NSLock()
    nonisolated(unsafe) private static var cachedLayers: (layers: [String: [String]], read: Date)?

    /// The layers of the config as it is now, so that a wrapper added a moment
    /// ago is covered.
    public static func liveLayers() -> [String: [String]] {
        layersLock.lock(); defer { layersLock.unlock() }
        if let cachedLayers, Date().timeIntervalSince(cachedLayers.read) < 5 { return cachedLayers.layers }
        let layers = RemoteLockdownState.layers(inConfig: DirectRcloneInterface.shared.loadConfigFromAllSources())
        cachedLayers = (layers, Date())
        return layers
    }

    /// Whether `remoteName` may not be reached right now.
    public static func isLocked(_ remoteName: String) -> Bool {
        // Nearly everyone has no lockdown remote: do not read a config for them.
        guard shared.hasLockdownRemotes else { return false }
        return shared.isLocked(remoteName, live: liveLayers())
    }

    /// Whether something is locked right now. What can reach every remote at
    /// once, such as the web interface, is closed while this is true.
    public static var anyLocked: Bool {
        shared.hasLockdownRemotes && shared.state.anyLocked(now: shared.currentDate())
    }

    /// `remotes` without the ones that are locked.
    public static func open(_ remotes: [String]) -> [String] {
        guard shared.hasLockdownRemotes else { return remotes }
        let layers = liveLayers()
        return remotes.filter { !shared.isLocked($0, live: layers) }
    }
}
#endif
