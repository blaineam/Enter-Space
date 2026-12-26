//
//  MediaMirrorRouter.swift
//  EnterSpaceShared
//
//  Picks which copy of a mirrored file to read, and keeps that choice
//  current as the network changes.
//
//  * HEALTH is tracked per REMOTE (reachability is a property of the backend,
//    not the folder): a latency average from probes and from real reads, and
//    a failure backoff. Ranking: reachable remotes by latency (with
//    hysteresis, so two similar backends don't flap), then untested ones,
//    then recently-failed ones as a last resort — a failed mirror is never
//    excluded outright, because "the only copy, maybe flaky" beats "nothing".
//  * A network change (Wi-Fi → cellular, joining/leaving the LAN) forgets
//    every failure and latency and re-probes, so walking out of the house
//    re-ranks the LAN copy below the cloud one within a couple of seconds.
//  * AVAILABILITY (from the last merged listing) keeps partial mirrors
//    honest: a mirror known not to hold a file, or holding a different-size
//    copy, is skipped for that file.
//
//  `MediaMirrorRouter.shared` is installed into MediaStream's
//  `RCStreamRouting`, so every loopback stream/fetch for a mirrored path —
//  Theater playback, Photos video/RAW/EXIF, thumbnails — gets the ordered
//  candidates and fails over between them mid-read.
//

import Foundation
import CryptoKit
#if canImport(Network)
import Network
#endif

/// A concrete place to read: remote + remote-root-relative path.
nonisolated struct MediaMirrorLocation: Equatable, Hashable, Sendable {
    var remote: String
    var path: String
}

// MARK: - Health

nonisolated struct MediaMirrorHealthSnapshot: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case unknown
        case checking
        case reachable(latency: TimeInterval)
        case unreachable(since: Date)
    }
    var state: State
}

nonisolated final class MediaMirrorHealth: @unchecked Sendable {

    private struct Entry {
        var latency: TimeInterval?
        var consecutiveFailures = 0
        var lastFailure: Date?
        var retryAfter: Date?
        var lastSuccess: Date?
        var probing = false
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let now: @Sendable () -> Date

    /// Two reachable remotes within this latency ratio keep their configured
    /// order — avoids flip-flopping between near-equal backends.
    static let hysteresisRatio = 1.35
    /// Failure backoff: 5s, 10s, 20s… capped. After it lapses the remote is
    /// "unknown" again and worth a retry.
    static let baseBackoff: TimeInterval = 5
    static let maxBackoff: TimeInterval = 180

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    func recordSuccess(_ remote: String, latency: TimeInterval?) {
        let remote = MediaMirrorRoot.normalizedRemote(remote)
        lock.lock(); defer { lock.unlock() }
        var e = entries[remote] ?? Entry()
        if let latency, latency >= 0 {
            // EWMA; first sample seeds it.
            e.latency = e.latency.map { $0 * 0.7 + latency * 0.3 } ?? latency
        }
        e.consecutiveFailures = 0
        e.retryAfter = nil
        e.lastSuccess = now()
        e.probing = false
        entries[remote] = e
    }

    func recordFailure(_ remote: String) {
        let remote = MediaMirrorRoot.normalizedRemote(remote)
        lock.lock(); defer { lock.unlock() }
        var e = entries[remote] ?? Entry()
        e.consecutiveFailures += 1
        let t = now()
        e.lastFailure = t
        let backoff = min(Self.maxBackoff,
                          Self.baseBackoff * pow(2, Double(min(e.consecutiveFailures - 1, 10))))
        e.retryAfter = t.addingTimeInterval(backoff)
        e.probing = false
        entries[remote] = e
    }

    func markProbing(_ remote: String) -> Bool {
        let remote = MediaMirrorRoot.normalizedRemote(remote)
        lock.lock(); defer { lock.unlock() }
        var e = entries[remote] ?? Entry()
        guard !e.probing else { return false }
        e.probing = true
        entries[remote] = e
        return true
    }

    /// Forget everything — the network changed, old measurements are moot.
    func reset() {
        lock.lock(); entries = [:]; lock.unlock()
    }

    /// Currently backing off after a failure.
    func isCoolingDown(_ remote: String) -> Bool {
        let remote = MediaMirrorRoot.normalizedRemote(remote)
        lock.lock(); defer { lock.unlock() }
        guard let retry = entries[remote]?.retryAfter else { return false }
        return retry > now()
    }

    func snapshot(_ remote: String) -> MediaMirrorHealthSnapshot {
        let remote = MediaMirrorRoot.normalizedRemote(remote)
        lock.lock(); defer { lock.unlock() }
        guard let e = entries[remote] else { return .init(state: .unknown) }
        if let retry = e.retryAfter, retry > now(), let since = e.lastFailure {
            return .init(state: .unreachable(since: since))
        }
        if e.probing { return .init(state: .checking) }
        if let latency = e.latency, e.consecutiveFailures == 0 {
            return .init(state: .reachable(latency: latency))
        }
        return .init(state: .unknown)
    }

    /// Order `remotes` (given in configured preference order) best-first.
    func rank(_ remotes: [String]) -> [Int] {
        lock.lock()
        let t = now()
        struct Score { var tier: Int; var latency: Double; var failedAt: Date; var order: Int }
        let scores: [Score] = remotes.enumerated().map { index, raw in
            let e = entries[MediaMirrorRoot.normalizedRemote(raw)]
            if let e, let retry = e.retryAfter, retry > t {
                return Score(tier: 2, latency: .infinity, failedAt: e.lastFailure ?? t, order: index)
            }
            if let e, let latency = e.latency, e.consecutiveFailures == 0 {
                return Score(tier: 0, latency: latency, failedAt: .distantPast, order: index)
            }
            return Score(tier: 1, latency: .infinity, failedAt: .distantPast, order: index)
        }
        lock.unlock()
        return scores.sorted { a, b in
            if a.tier != b.tier { return a.tier < b.tier }
            switch a.tier {
            case 0:
                let lo = max(min(a.latency, b.latency), 0.001)
                let hi = max(a.latency, b.latency)
                if hi / lo < Self.hysteresisRatio { return a.order < b.order }
                return a.latency < b.latency
            case 2:
                // Longest-failed first: most likely to have recovered.
                if a.failedAt != b.failedAt { return a.failedAt < b.failedAt }
                return a.order < b.order
            default:
                return a.order < b.order
            }
        }.map(\.order)
    }
}

// MARK: - Router

nonisolated final class MediaMirrorRouter: @unchecked Sendable {

    static let shared = MediaMirrorRouter()

    let health: MediaMirrorHealth
    private let config: MediaMirrorConfigStore
    private let lock = NSLock()
    /// Availability per group id; lazily loaded from disk.
    private var availability: [String: MediaMirrorAvailability] = [:]
    private var availabilityLoaded: Set<String> = []
    private let cacheDirectory: URL?
    /// Async probe of one remote (rclone stat of a root). Injected in tests.
    var prober: (@Sendable (MediaMirrorRoot) async -> TimeInterval?)?
    #if canImport(Network)
    private var pathMonitor: NWPathMonitor?
    private var lastPathSignature: String?
    #endif

    init(config: MediaMirrorConfigStore = .shared,
         health: MediaMirrorHealth = MediaMirrorHealth(),
         cacheDirectory: URL? = MediaMirrorRouter.defaultCacheDirectory()) {
        self.config = config
        self.health = health
        self.cacheDirectory = cacheDirectory
    }

    static func defaultCacheDirectory() -> URL? {
        #if os(tvOS)
        let dir = TVStorage.url(.mirrorListings)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
        #else
        let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ESAppGroup.id)
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        guard let base else { return nil }
        let dir = base.appendingPathComponent("Library/Caches/MediaMirrors", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
        #endif
    }

    var hasMirrors: Bool { !config.current.allGroups.isEmpty }

    // MARK: Matching

    /// The group containing (remote, path) — under its primary OR any mirror
    /// root — and the path relative to the matched root. Longest root wins
    /// when roots nest.
    func match(remote: String, path: String) -> (group: MediaMirrorGroup, relativePath: String)? {
        let remote = MediaMirrorRoot.normalizedRemote(remote)
        var best: (group: MediaMirrorGroup, relativePath: String, depth: Int)?
        for group in config.current.allGroups {
            for root in group.roots where root.remote == remote {
                guard let rel = root.relativePath(of: path) else { continue }
                if best == nil || root.path.count > best!.depth {
                    best = (group, rel, root.path.count)
                }
            }
        }
        return best.map { ($0.group, $0.relativePath) }
    }

    // MARK: Candidates

    /// Every location to try for (remote, path), best first. A path outside
    /// any mirror group yields just itself.
    func candidates(remote: String, path: String) -> [MediaMirrorLocation] {
        let original = MediaMirrorLocation(remote: MediaMirrorRoot.normalizedRemote(remote), path: path)
        guard let (group, rel) = match(remote: remote, path: path) else { return [original] }
        let roots = group.roots
        let avail = availability(for: group)
        // Directories / the root itself: every root qualifies.
        var eligible: [(root: MediaMirrorRoot, actual: String)] = []
        for root in roots {
            if let avail, avail.holds(root.id, rel) == false { continue }
            eligible.append((root, avail?.actualPath(root.id, rel) ?? rel))
        }
        // An index that says nobody holds it is stale or wrong — try them all
        // rather than fail without asking.
        if eligible.isEmpty { eligible = roots.map { ($0, rel) } }
        let order = health.rank(eligible.map(\.root.remote))
        return order.map { i in
            MediaMirrorLocation(remote: eligible[i].root.remote, path: eligible[i].root.fullPath(of: eligible[i].actual))
        }
    }

    func preferred(remote: String, path: String) -> MediaMirrorLocation {
        candidates(remote: remote, path: path).first
            ?? MediaMirrorLocation(remote: remote, path: path)
    }

    // MARK: Loopback URL routing (MediaStream hook)

    /// Equivalent loopback URLs for a `https://127.0.0.1:<port>/[remote:]/path`
    /// URL, best first. Non-mirrored URLs come back as `[url]`.
    func loopbackCandidates(for url: URL) -> [URL] {
        guard hasMirrors, let (remote, path) = Self.parseLoopback(url) else { return [url] }
        let locations = candidates(remote: remote, path: path)
        guard locations.count > 1 || locations.first?.remote != remote || locations.first?.path != path
        else { return [url] }
        return locations.compactMap { Self.rebuildLoopback(url, remote: $0.remote, path: $0.path) }
    }

    /// (remote, path) out of a loopback RC URL. The listener serves
    /// `/[remote:]/path`.
    static func parseLoopback(_ url: URL) -> (remote: String, path: String)? {
        let p = url.path
        guard p.hasPrefix("/["), let close = p.range(of: ":]") else { return nil }
        let remote = String(p[p.index(p.startIndex, offsetBy: 2)..<close.lowerBound])
        var rest = String(p[close.upperBound...])
        while rest.hasPrefix("/") { rest.removeFirst() }
        guard !remote.isEmpty else { return nil }
        return (remote, rest)
    }

    static func rebuildLoopback(_ url: URL, remote: String, path: String) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
        return components.url
    }

    func reportFailure(remote: String) {
        health.recordFailure(remote)
        // Someone just hit a dead mirror; find out which others are alive so
        // the next request ranks correctly.
        probeAll(force: false)
    }

    func reportSuccess(remote: String, latency: TimeInterval?) {
        health.recordSuccess(remote, latency: latency)
    }

    // MARK: Availability

    private func cacheURL(for groupID: String) -> URL? {
        let digest = SHA256.hash(data: Data(groupID.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory?.appendingPathComponent("availability-\(digest).json")
    }

    func availability(for group: MediaMirrorGroup) -> MediaMirrorAvailability? {
        lock.lock()
        if availabilityLoaded.contains(group.id) {
            let a = availability[group.id]
            lock.unlock()
            return a
        }
        lock.unlock()
        var loaded: MediaMirrorAvailability?
        if let url = cacheURL(for: group.id), let data = try? Data(contentsOf: url) {
            loaded = try? JSONDecoder().decode(MediaMirrorAvailability.self, from: data)
        }
        lock.lock()
        if !availabilityLoaded.contains(group.id) {
            availability[group.id] = loaded
            availabilityLoaded.insert(group.id)
        }
        let a = availability[group.id]
        lock.unlock()
        return a
    }

    func updateAvailability(_ value: MediaMirrorAvailability, for group: MediaMirrorGroup) {
        lock.lock()
        availability[group.id] = value
        availabilityLoaded.insert(group.id)
        lock.unlock()
        if let url = cacheURL(for: group.id), let data = try? JSONEncoder().encode(value) {
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: Probing

    /// Measure every mirrored remote. `force` re-probes remotes that are
    /// cooling down after a failure.
    func probeAll(force: Bool) {
        let groups = config.current.allGroups
        guard !groups.isEmpty else { return }
        // One probe per remote, against the first root that uses it.
        var seen: Set<String> = []
        var targets: [MediaMirrorRoot] = []
        for group in groups {
            for root in group.roots where !seen.contains(root.remote) {
                seen.insert(root.remote)
                targets.append(root)
            }
        }
        for root in targets {
            if !force && health.isCoolingDown(root.remote) { continue }
            guard health.markProbing(root.remote) else { continue }
            Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                let latency = await self.probe(root)
                if let latency {
                    self.health.recordSuccess(root.remote, latency: latency)
                } else {
                    self.health.recordFailure(root.remote)
                }
                await MainActor.run {
                    NotificationCenter.default.post(name: .mediaMirrorHealthDidChange, object: nil)
                }
            }
        }
    }

    /// Whether `root`'s remote answers right now: true at once when it was
    /// measured reachable, false at once while it's backing off after a
    /// failure, otherwise one probe (recorded either way).
    func ensureReachable(_ root: MediaMirrorRoot) async -> Bool {
        switch health.snapshot(root.remote).state {
        case .reachable: return true
        case .unreachable: return false
        case .unknown, .checking: break
        }
        if let latency = await probe(root) {
            health.recordSuccess(root.remote, latency: latency)
            return true
        }
        health.recordFailure(root.remote)
        return false
    }

    private func probe(_ root: MediaMirrorRoot) async -> TimeInterval? {
        if let prober { return await prober(root) }
        #if FILE_PROVIDER_EXTENSION
        return nil
        #else
        return await MediaMirrorProbe.stat(root)
        #endif
    }

    /// Watch for network changes (LAN joined/left, Wi-Fi ↔ cellular) and
    /// re-rank from scratch on each. Idempotent.
    func startMonitoring() {
        #if canImport(Network)
        lock.lock()
        guard pathMonitor == nil else { lock.unlock(); return }
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        lock.unlock()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let signature = Self.signature(of: path)
            self.lock.lock()
            let changed = self.lastPathSignature != nil && self.lastPathSignature != signature
            self.lastPathSignature = signature
            self.lock.unlock()
            if changed {
                self.health.reset()
                self.probeAll(force: true)
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .mediaMirrorHealthDidChange, object: nil)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "EnterSpace.MediaMirrorRouter.path", qos: .utility))
        #endif
        probeAll(force: true)
    }

    #if canImport(Network)
    private static func signature(of path: NWPath) -> String {
        let interfaces = path.availableInterfaces.map { "\($0.type):\($0.name)" }.sorted().joined(separator: ",")
        return "\(path.status)|\(interfaces)|\(path.isExpensive)"
    }
    #endif

    // MARK: App wiring

    /// Route MediaStream's loopback streams/fetches through mirrors and start
    /// health monitoring. Call once at launch on every platform.
    static func install() {
        let router = MediaMirrorRouter.shared
        MediaMirrorStreamHook.install(router)
        router.startMonitoring()
    }
}

extension Notification.Name {
    /// A mirror's measured health changed (probe finished, network changed).
    static let mediaMirrorHealthDidChange = Notification.Name("EnterSpace.mediaMirrorHealthDidChange")
}
