//
//  MediaMirrorConfig.swift
//  EnterSpaceShared
//
//  MIRRORS for Photos + Theater library folders.
//
//  A mirror is another copy of a linked library folder — the same media on a
//  different backend (a LAN NAS and a cloud bucket, an external drive and a
//  NAS…). Mirrors are NOT extra sources: the library shows ONE logical copy
//  of every file, keyed by the PRIMARY folder's coordinates, and every read
//  is routed to whichever copy is reachable and fastest from where the
//  device is right now (see `MediaMirrorRouter`). Leaving the LAN mid-movie
//  fails the stream over to the cloud copy without stopping playback.
//
//  Why the primary's coordinates stay the identity: everything already keyed
//  by remote+path — watch history, Fix-match overrides, offline downloads,
//  thumbnail caches, the Photos index — keeps working unchanged, and never
//  flips identity when a different mirror happens to be the fast one.
//
//  Config shape: per domain, a list of groups (primary + mirrors). Roams
//  through iCloud KVS as ONE whole-config payload, newest `updatedAt` wins
//  (mirror edits are rare and deliberate; no per-group merge needed). The
//  app-group copy is the offline/local tier and what extensions read.
//

import Foundation

// MARK: - Model

/// One folder on one remote. `remote` never carries a trailing ":".
nonisolated struct MediaMirrorRoot: Codable, Hashable, Sendable, Identifiable {
    var remote: String
    var path: String

    init(remote: String, path: String) {
        self.remote = Self.normalizedRemote(remote)
        self.path = Self.normalizedPath(path)
    }

    var id: String { remote + "\u{1F}" + path }

    var displayName: String {
        path.isEmpty ? remote : "\(remote)/\(path)"
    }

    static func normalizedRemote(_ remote: String) -> String {
        remote.hasSuffix(":") ? String(remote.dropLast()) : remote
    }

    static func normalizedPath(_ path: String) -> String {
        var p = path
        while p.hasPrefix("/") { p.removeFirst() }
        while p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// `path` relative to this root, or nil when `path` (remote-root-relative)
    /// is not inside it. COMPONENT-anchored: "PhotosOld" is not inside
    /// "Photos".
    func relativePath(of fullPath: String) -> String? {
        let p = Self.normalizedPath(fullPath)
        if path.isEmpty { return p }
        if p == path { return "" }
        guard p.hasPrefix(path + "/") else { return nil }
        return String(p.dropFirst(path.count + 1))
    }

    /// Remote-root-relative path of `relative` inside this root.
    func fullPath(of relative: String) -> String {
        let rel = Self.normalizedPath(relative)
        if path.isEmpty { return rel }
        if rel.isEmpty { return path }
        return path + "/" + rel
    }
}

/// A linked library folder plus its mirrors. `primary` is the folder the
/// user linked as the source; its coordinates are the library identity.
nonisolated struct MediaMirrorGroup: Codable, Equatable, Sendable, Identifiable {
    var primary: MediaMirrorRoot
    var mirrors: [MediaMirrorRoot]

    var id: String { primary.id }
    /// Primary first, then mirrors in the order they were added.
    var roots: [MediaMirrorRoot] { [primary] + mirrors }
}

/// The two libraries that can carry mirrors. Same raw values as
/// `MediaSourceRoaming.Domain` so the two configs line up.
nonisolated enum MediaMirrorDomain: String, Codable, CaseIterable, Sendable {
    case photos
    case theater
}

nonisolated struct MediaMirrorConfig: Codable, Equatable, Sendable {
    var groups: [MediaMirrorDomain: [MediaMirrorGroup]] = [:]
    var updatedAt: Date = .distantPast

    func groups(for domain: MediaMirrorDomain) -> [MediaMirrorGroup] {
        groups[domain] ?? []
    }

    /// Every group across both libraries, for routing. A folder mirrored in
    /// Photos routes the same way when Theater (or the file browser) reads it.
    var allGroups: [MediaMirrorGroup] {
        MediaMirrorDomain.allCases.flatMap { groups(for: $0) }
    }
}

extension Notification.Name {
    #if os(tvOS)
    /// Posted when a mirror edit made on Apple TV was not saved because iCloud
    /// could not be read.
    static let mediaMirrorEditRefused = Notification.Name("EnterSpace.mediaMirrorEditRefused")
    #endif
    /// Posted (main queue) whenever the mirror config changes — a local edit
    /// or a newer config adopted from iCloud.
    static let mediaMirrorsDidChange = Notification.Name("EnterSpace.mediaMirrorsDidChange")
}

// MARK: - Store

/// Thread-safe holder of the mirror config. Reads are synchronous and cheap
/// (the router consults it on every routed URL).
nonisolated final class MediaMirrorConfigStore: @unchecked Sendable {

    static let shared = MediaMirrorConfigStore()

    private static let payloadKey = "enter-space-media-mirrors.v1"

    private let lock = NSLock()
    private var config: MediaMirrorConfig
    private let defaults: UserDefaults?
    private let roams: Bool

    /// - Parameters:
    ///   - defaults: backing store. nil = in-memory only (tests).
    ///   - roams: mirror the config through iCloud KVS.
    init(defaults: UserDefaults? = UserDefaults(suiteName: ESAppGroup.id), roams: Bool = true) {
        self.defaults = defaults
        self.roams = roams
        if let data = defaults?.data(forKey: Self.payloadKey),
           let decoded = try? JSONDecoder().decode(MediaMirrorConfig.self, from: data) {
            config = decoded
        } else {
            config = MediaMirrorConfig()
        }
    }

    var current: MediaMirrorConfig {
        lock.lock(); defer { lock.unlock() }
        return config
    }

    func groups(for domain: MediaMirrorDomain) -> [MediaMirrorGroup] {
        current.groups(for: domain)
    }

    /// The group whose PRIMARY is exactly (remote, path) in `domain`.
    func group(primaryRemote remote: String, path: String, domain: MediaMirrorDomain) -> MediaMirrorGroup? {
        let root = MediaMirrorRoot(remote: remote, path: path)
        return groups(for: domain).first { $0.primary == root }
    }

    func mirrors(primaryRemote remote: String, path: String, domain: MediaMirrorDomain) -> [MediaMirrorRoot] {
        group(primaryRemote: remote, path: path, domain: domain)?.mirrors ?? []
    }

    // MARK: Edits

    /// Add a mirror to the folder (remote, path). No-op for a duplicate or
    /// for the primary itself.
    func addMirror(_ mirror: MediaMirrorRoot, toPrimaryRemote remote: String, path: String,
                   domain: MediaMirrorDomain) {
        let primary = MediaMirrorRoot(remote: remote, path: path)
        guard mirror != primary else { return }
        mutate { config in
            var list = config.groups(for: domain)
            if let index = list.firstIndex(where: { $0.primary == primary }) {
                guard !list[index].mirrors.contains(mirror) else { return false }
                list[index].mirrors.append(mirror)
            } else {
                list.append(MediaMirrorGroup(primary: primary, mirrors: [mirror]))
            }
            config.groups[domain] = list
            return true
        }
    }

    func removeMirror(_ mirror: MediaMirrorRoot, fromPrimaryRemote remote: String, path: String,
                      domain: MediaMirrorDomain) {
        let primary = MediaMirrorRoot(remote: remote, path: path)
        mutate { config in
            var list = config.groups(for: domain)
            guard let index = list.firstIndex(where: { $0.primary == primary }),
                  list[index].mirrors.contains(mirror) else { return false }
            list[index].mirrors.removeAll { $0 == mirror }
            if list[index].mirrors.isEmpty { list.remove(at: index) }
            config.groups[domain] = list
            return true
        }
    }

    /// A source folder was unlinked: its mirrors go with it.
    func removeGroup(primaryRemote remote: String, path: String, domain: MediaMirrorDomain) {
        let primary = MediaMirrorRoot(remote: remote, path: path)
        mutate { config in
            var list = config.groups(for: domain)
            let before = list.count
            list.removeAll { $0.primary == primary }
            guard list.count != before else { return false }
            config.groups[domain] = list
            return true
        }
    }

    /// Apply an edit atomically; persist, roam and notify only when `body`
    /// reports a change.
    private func mutate(_ body: (inout MediaMirrorConfig) -> Bool) {
        #if os(tvOS)
        if roams {
            tvMutate(body)
            return
        }
        #endif
        lock.lock()
        var next = config
        let changed = body(&next)
        if changed {
            next.updatedAt = Date()
            config = next
        }
        lock.unlock()
        guard changed else { return }
        persist(next)
        if roams { Self.publishToICloud(next) }
        Self.postChange()
    }

    #if os(tvOS)
    /// The config holds every folder's mirrors and an Apple TV may not have
    /// adopted all of it, so its edit goes on top of the iCloud copy, and is
    /// refused when that copy cannot be read.
    private func tvMutate(_ body: (inout MediaMirrorConfig) -> Bool) {
        guard !EnterSpaceScreenshotMode.isActive else { return }
        var mine = current
        guard !ICloudKVSGate.daemonIsSilent else {
            if body(&mine) { Self.postRefusal() }
            return
        }
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.synchronize()
        var next = mine
        if let data = kvs.data(forKey: Self.payloadKey) {
            guard let cloud = try? JSONDecoder().decode(MediaMirrorConfig.self, from: data) else {
                if body(&mine) { Self.postRefusal() }
                return
            }
            next = cloud
        }
        let changed = body(&next)
        if changed { next.updatedAt = max(Date(), next.updatedAt.addingTimeInterval(1)) }
        lock.lock()
        let differs = next != config
        config = next
        lock.unlock()
        guard changed || differs else { return }
        persist(next)
        if changed, let data = try? JSONEncoder().encode(next) {
            kvs.set(data, forKey: Self.payloadKey)
            kvs.synchronize()
        }
        Self.postChange()
    }

    private static func postRefusal() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .mediaMirrorEditRefused, object: nil)
        }
    }
    #endif

    // MARK: Persistence + roaming

    private func persist(_ config: MediaMirrorConfig) {
        guard let defaults, let data = try? JSONEncoder().encode(config) else { return }
        defaults.set(data, forKey: Self.payloadKey)
    }

    /// Adopt the iCloud copy when it's newer than ours. Call at launch and on
    /// `NSUbiquitousKeyValueStore.didChangeExternallyNotification`.
    func adoptRoamedIfNewer() {
        guard roams, !EnterSpaceScreenshotMode.isActive else { return }
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        guard let data = kvs.data(forKey: Self.payloadKey),
              let roamed = try? JSONDecoder().decode(MediaMirrorConfig.self, from: data) else { return }
        lock.lock()
        let newer = roamed.updatedAt > config.updatedAt && roamed != config
        if newer { config = roamed }
        lock.unlock()
        guard newer else { return }
        persist(roamed)
        Self.postChange()
    }

    /// Whether a KVS external-change notification touched the mirror config.
    static func isMirrorChange(_ notification: Notification) -> Bool {
        let keys = notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
        return keys.contains(payloadKey)
    }

    private static func publishToICloud(_ config: MediaMirrorConfig) {
        guard !EnterSpaceScreenshotMode.isActive,
              let data = try? JSONEncoder().encode(config) else { return }
        Task { @MainActor in
            ICloudKVSGate.whenResponsive {
                let kvs = NSUbiquitousKeyValueStore.gatedDefault
                // Never clobber a newer config another device wrote meanwhile.
                if let existing = kvs.data(forKey: payloadKey),
                   let roamed = try? JSONDecoder().decode(MediaMirrorConfig.self, from: existing),
                   roamed.updatedAt > config.updatedAt {
                    return
                }
                kvs.set(data, forKey: payloadKey)
                kvs.synchronize()
            }
        }
    }

    private static func postChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .mediaMirrorsDidChange, object: nil)
        }
    }

    // MARK: Test support

    /// Replace the whole config (tests only — no persistence side effects
    /// beyond this store's own defaults).
    func replaceForTesting(_ next: MediaMirrorConfig) {
        lock.lock(); config = next; lock.unlock()
    }
}
