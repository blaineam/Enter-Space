//
//  RemoteSpaceStore.swift
//  EnterSpaceShared
//
//  At-a-glance used / free space for each storage location, via rclone's
//  `operations/about` RC endpoint (same JSON as `rclone about --json`:
//  total / used / free / trashed / other / objects). Many backends support it
//  (Drive, Dropbox, pCloud, local, S3-with-quota…); some don't (plain S3/B2
//  buckets, crypt over a non-quota backend) — those are marked `unsupported`
//  so the UI can hide the bar gracefully instead of showing a broken zero.
//
//  Results are cached with a short TTL and fetched lazily when a location
//  scrolls into view, so opening the app doesn't fan out a query per remote.
//

import Foundation
import SwiftUI
import Combine
import os.log

/// Concise logging so the user can confirm the about-query fires and what it
/// returns. View in Console.app filtering on category "RemoteSpace".
private let spaceLog = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "RemoteSpace")

public struct RemoteSpaceInfo: Sendable, Equatable, Codable {
    public var total: Int64?
    public var used: Int64?
    public var free: Int64?
    public var trashed: Int64?
    public var other: Int64?
    public var objects: Int64?
    /// False when the backend doesn't report quota (about unsupported / errored).
    public var supported: Bool
    /// True when `supported == false` because the query ERRORED (server not
    /// ready, transient failure) rather than the backend genuinely lacking a
    /// quota. Errored results use a much shorter TTL so they retry soon, while a
    /// genuinely-unsupported backend isn't re-hammered.
    public var errored: Bool
    public var fetchedAt: Date

    public init(total: Int64? = nil, used: Int64? = nil, free: Int64? = nil,
                trashed: Int64? = nil, other: Int64? = nil, objects: Int64? = nil,
                supported: Bool = true, errored: Bool = false, fetchedAt: Date = Date()) {
        self.total = total; self.used = used; self.free = free
        self.trashed = trashed; self.other = other; self.objects = objects
        self.supported = supported; self.errored = errored; self.fetchedAt = fetchedAt
    }

    /// 0…1 used fraction when both used+total (or free+total) are known.
    public var usedFraction: Double? {
        if let total, total > 0 {
            if let used { return min(1, max(0, Double(used) / Double(total))) }
            if let free { return min(1, max(0, Double(total - free) / Double(total))) }
        }
        // Some backends (e.g. several Drive/Dropbox configs) report `used` + `free`
        // but omit `total`. The real capacity is used+free, so a fraction is still
        // computable — without this they'd show only the faint empty track despite
        // having usable quota numbers.
        if let used, let free, used + free > 0 {
            return min(1, max(0, Double(used) / Double(used + free)))
        }
        return nil
    }

    /// "180 GB of 2 TB used · 1.8 TB free" — nil when nothing usable is known.
    public var readout: String? {
        guard supported else { return nil }
        let f = ByteCountFormatter()
        f.countStyle = .file
        func s(_ v: Int64?) -> String? { v.map { f.string(fromByteCount: $0) } }
        if let total, let usedStr = s(used ?? (free.map { total - $0 })) {
            var out = "\(usedStr) of \(f.string(fromByteCount: total)) used"
            if let free { out += " · \(f.string(fromByteCount: free)) free" }
            return out
        }
        if let usedStr = s(used) { return "\(usedStr) used" }
        if let freeStr = s(free) { return "\(freeStr) free" }
        return nil
    }
}

@MainActor
public final class RemoteSpaceStore: ObservableObject {
    public static let shared = RemoteSpaceStore()

    @Published public private(set) var byRemote: [String: RemoteSpaceInfo] = [:]
    private var inFlight: Set<String> = []
    /// Normal TTL for a usable / genuinely-unsupported result.
    private static let ttl: TimeInterval = 300 // 5 min
    /// Short TTL for an ERRORED result so a transient / not-yet-ready RC server
    /// retries soon instead of staying blank for the full 5 minutes.
    private static let errorTTL: TimeInterval = 30

    /// Whether the user switched `remote` off. Such a remote is never
    /// contacted for its space; its last known figures are all it gets.
    /// Replaceable so tests don't read the real settings.
    var isSwitchedOff: (String) -> Bool = { !SharedData.remoteIsFilesystemExposed($0) }

    /// Where the last known figures are kept between launches, so the bars
    /// and readouts open showing what was last known instead of starting
    /// empty and filling in. Nil keeps the store in memory only (tests).
    private let defaults: UserDefaults?
    private static let savedKey = "remoteSpaceCache.v1"

    /// The shared store saves to the App Group, except in a test host or a
    /// screenshot run, which must not read or write the user's real figures.
    public convenience init() {
        let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || EnterSpaceScreenshotMode.isActive
        self.init(defaults: testing ? nil : UserDefaults(suiteName: ESAppGroup.id))
    }

    public init(defaults: UserDefaults?) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: Self.savedKey),
           let saved = try? JSONDecoder().decode([String: RemoteSpaceInfo].self, from: data) {
            // Shown at once; each is older than the TTL or soon will be, so it
            // is still refreshed, and only redrawn if the figures differ.
            byRemote = saved
        }
    }

    /// Takes in a fetched result. A failed query never wipes figures already
    /// known: they stay on screen (marked errored so the retry comes soon).
    /// Nothing is published when the figures are unchanged, so an unchanged
    /// refresh redraws nothing.
    func store(_ fetched: RemoteSpaceInfo, for key: String) {
        var next = fetched
        if fetched.errored, let known = byRemote[key], known.usedFraction != nil || known.readout != nil {
            next = known
            next.errored = true
            next.fetchedAt = fetched.fetchedAt
        }
        if let known = byRemote[key], Self.sameFigures(known, next) {
            // Only the bookkeeping moved on: update it without redrawing.
            guard known.fetchedAt != next.fetchedAt || known.errored != next.errored else { return }
            quietly[key] = next
            return
        }
        quietly[key] = nil
        byRemote[key] = next
        save()
    }

    /// Fetch times and error marks for entries whose figures did not change.
    /// Kept out of `byRemote` so they do not publish.
    private var quietly: [String: RemoteSpaceInfo] = [:]

    private func bookkeeping(for key: String) -> RemoteSpaceInfo? { quietly[key] ?? byRemote[key] }

    nonisolated static func sameFigures(_ a: RemoteSpaceInfo, _ b: RemoteSpaceInfo) -> Bool {
        a.total == b.total && a.used == b.used && a.free == b.free && a.trashed == b.trashed
            && a.other == b.other && a.objects == b.objects && a.supported == b.supported
    }

    private func save() {
        guard let defaults, let data = try? JSONEncoder().encode(byRemote) else { return }
        defaults.set(data, forKey: Self.savedKey)
    }

    public func info(for remote: String) -> RemoteSpaceInfo? { byRemote[remote] }

    // MARK: - Local volume support

    /// Stable cache key for a LOCAL path's volume capacity. Keyed by the
    /// resolved path so the same volume (e.g. App Documents + a bookmark on the
    /// same disk) is cached once per distinct path.
    public nonisolated static func localKey(for path: URL) -> String { "local:\(path.path)" }

    /// Cached info for a local path's backing volume, if already fetched.
    public func localInfo(for path: URL) -> RemoteSpaceInfo? { byRemote[Self.localKey(for: path)] }

    /// Read the backing VOLUME's capacity for a local `path` and cache it under
    /// `local:<path>`. Uses `.volumeTotalCapacityKey` (total) and
    /// `.volumeAvailableCapacityForImportantUsageKey` (available → used = total −
    /// available). Marked `supported = false` when the volume can't report
    /// capacity (so the bar renders only the faint track, like an unsupported
    /// remote).
    @discardableResult
    public func fetchLocalInfo(for path: URL, force: Bool = false) async -> RemoteSpaceInfo {
        let key = Self.localKey(for: path)
        if !force, let i = bookkeeping(for: key), isFresh(i) { return byRemote[key] ?? i }
        guard !inFlight.contains(key) else {
            return byRemote[key] ?? RemoteSpaceInfo(supported: false)
        }
        inFlight.insert(key)
        let info = Self.readVolumeInfo(for: path)
        inFlight.remove(key)
        store(info, for: key)
        return byRemote[key] ?? info
    }

    /// Cheap fire-and-forget local fetch (mirrors `ensureFresh` for remotes):
    /// no-ops while a result is fresh or a request is already in flight.
    public func ensureFreshLocal(path: URL, force: Bool = false) {
        let key = Self.localKey(for: path)
        if !force, let i = bookkeeping(for: key), isFresh(i) { return }
        guard !inFlight.contains(key) else { return }
        Task { [weak self] in _ = await self?.fetchLocalInfo(for: path, force: force) }
    }

    /// Synchronous volume-capacity read. The resource-value query is a fast
    /// local stat, so it's safe to run inline off the cache path.
    private static func readVolumeInfo(for path: URL) -> RemoteSpaceInfo {
        do {
            #if os(tvOS)
            // volumeAvailableCapacityForImportantUsageKey is unavailable on
            // tvOS — fall back to the plain available-capacity key (Int).
            let vals = try path.resourceValues(forKeys: [
                .volumeTotalCapacityKey,
                .volumeAvailableCapacityKey
            ])
            let total = vals.volumeTotalCapacity.map { Int64($0) }
            let available = vals.volumeAvailableCapacity.map { Int64($0) }
            #else
            let vals = try path.resourceValues(forKeys: [
                .volumeTotalCapacityKey,
                .volumeAvailableCapacityForImportantUsageKey
            ])
            // total is Int; importantUsage available is Int64.
            let total = vals.volumeTotalCapacity.map { Int64($0) }
            let available = vals.volumeAvailableCapacityForImportantUsage
            #endif
            guard let total, total > 0 else {
                spaceLog.log("local about \(LogRedaction.name(path.path), privacy: .public): no volume total capacity → unsupported")
                return RemoteSpaceInfo(supported: false)
            }
            let used = available.map { max(0, total - $0) }
            let info = RemoteSpaceInfo(total: total, used: used, free: available, supported: true)
            spaceLog.log("local about \(LogRedaction.name(path.path), privacy: .public): total=\(total) used=\(used ?? -1) free=\(available ?? -1) frac=\(info.usedFraction ?? -1)")
            return info
        } catch {
            spaceLog.log("local about \(LogRedaction.name(path.path), privacy: .public): resourceValues error \(LogRedaction.text(error.localizedDescription), privacy: .public) → unsupported")
            return RemoteSpaceInfo(supported: false)
        }
    }

    /// True when a cached entry is still fresh enough to skip a refetch. Errored
    /// entries expire after `errorTTL`; everything else after `ttl`.
    private func isFresh(_ i: RemoteSpaceInfo) -> Bool {
        let age = Date().timeIntervalSince(i.fetchedAt)
        return age < (i.errored ? Self.errorTTL : Self.ttl)
    }

    /// Fetch (cached) the space for `remote`. Cheap to call repeatedly — it
    /// no-ops while a result is fresh or a request is already in flight.
    public func ensureFresh(remote: String, force: Bool = false) {
        guard !remote.isEmpty else { return }
        if !force, let i = bookkeeping(for: remote), isFresh(i) { return }
        guard !inFlight.contains(remote) else { return }
        Task { [weak self] in _ = await self?.fetchInfo(for: remote, force: force) }
    }

    /// Awaitable fetch: performs the about query (respecting the cache + TTL),
    /// updates `byRemote`, and RETURNS the resulting info so callers (e.g. the
    /// widget bridge) can await fresh data without the UI having to be opened.
    @discardableResult
    public func fetchInfo(for remote: String, force: Bool = false) async -> RemoteSpaceInfo {
        guard !remote.isEmpty else { return RemoteSpaceInfo(supported: false) }
        // Even a forced refresh must not log in to a switched-off remote.
        guard !isSwitchedOff(remote) else {
            return byRemote[remote] ?? RemoteSpaceInfo(supported: false)
        }
        // Serve a still-fresh cache entry without a network round-trip.
        if !force, let i = bookkeeping(for: remote), isFresh(i) { return byRemote[remote] ?? i }
        // Coalesce concurrent callers for the same remote: if one is already
        // running, just return the current (possibly stale) cache value.
        guard !inFlight.contains(remote) else {
            return byRemote[remote] ?? RemoteSpaceInfo(supported: false)
        }
        inFlight.insert(remote)
        spaceLog.log("fetchInfo → querying about for \(LogRedaction.text(remote), privacy: .public)")
        let info = await RemoteSpaceStore.fetch(remote: remote)
        inFlight.remove(remote)
        store(info, for: remote)
        return byRemote[remote] ?? info
    }

    private struct AboutResponse: Decodable {
        let total: Int64?; let used: Int64?; let free: Int64?
        let trashed: Int64?; let other: Int64?; let objects: Int64?
    }

    private static func fetch(remote: String) async -> RemoteSpaceInfo {
        // Ensure the RC server is up before querying. The in-app `.task(id:)` can
        // fire at cold launch before the server is ready — without this guard the
        // first about call just fails and caches a blank.
        let serverReady = await Rclone.getInstance().ensureServerRunning()
        guard serverReady else {
            spaceLog.log("about \(LogRedaction.text(remote), privacy: .public): RC server not ready → errored (short retry)")
            return RemoteSpaceInfo(supported: false, errored: true)
        }

        // Use the exact same `fs` form as the working operations/list calls in
        // RemoteFiles.swift: the remote name as stored in rclone.conf (which may
        // carry a __device_…__ prefix) followed by a colon. That prefixed name
        // IS the valid rclone fs name, so do NOT strip it here.
        let fs = "\(remote):"

        // operations/about RC endpoint. This is the ONLY path: there must never
        // be a core/command fallback here. With librclone embedded in-process,
        // rclone implements core/command by re-executing os.Args[0] — this GUI
        // app binary — as if it were the rclone CLI. The child boots a full
        // second app instance that never prints the JSON and never exits,
        // leaking memory unboundedly and squatting the fixed RC/serve ports.
        if let info = await fetchViaAbout(remote: remote, fs: fs) {
            return info
        }

        // Treat failure as ERRORED (short retry) so a transient RC hiccup is
        // retried; a backend that truly lacks quota will keep failing but only
        // re-tries every errorTTL, which is acceptable.
        spaceLog.log("about \(LogRedaction.text(remote), privacy: .public): operations/about failed → errored (short retry)")
        return RemoteSpaceInfo(supported: false, errored: true)
    }

    /// operations/about. Returns nil on any error or empty result (the caller
    /// marks the remote errored); returns a `supported` info on success.
    private static func fetchViaAbout(remote: String, fs: String) async -> RemoteSpaceInfo? {
        let opts: [String: Any] = ["fs": fs]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: opts) else {
            spaceLog.error("about \(LogRedaction.text(remote), privacy: .public): failed to encode request")
            return nil
        }
        spaceLog.log("about → POST operations/about fs=\(LogRedaction.text(fs), privacy: .public)")
        do {
            let r: AboutResponse? = try await Rclone.getInstance().requestAsync(
                queryString: "operations/about", jsonData: jsonData, timeout: 10, decodeAs: AboutResponse.self, background: true)
            guard let r, (r.total != nil || r.used != nil || r.free != nil) else {
                spaceLog.log("about \(LogRedaction.text(remote), privacy: .public): operations/about returned no quota fields")
                return nil
            }
            let info = RemoteSpaceInfo(total: r.total, used: r.used, free: r.free,
                                       trashed: r.trashed, other: r.other, objects: r.objects, supported: true)
            spaceLog.log("about \(LogRedaction.text(remote), privacy: .public): [operations/about] total=\(r.total ?? -1) used=\(r.used ?? -1) free=\(r.free ?? -1) frac=\(info.usedFraction ?? -1)")
            return info
        } catch {
            spaceLog.log("about \(LogRedaction.text(remote), privacy: .public): operations/about error \(LogRedaction.text(error.localizedDescription), privacy: .public)")
            return nil
        }
    }
}

// MARK: - Reusable UI

/// Where a `RemoteSpaceBar` gets its capacity numbers: a named rclone remote
/// (via operations/about) or a LOCAL path (via its backing volume's capacity).
public enum SpaceBarSource: Equatable {
    case remote(String)
    case local(URL)

    /// Stable cache key into `RemoteSpaceStore.byRemote`.
    var cacheKey: String {
        switch self {
        case .remote(let name): return name
        case .local(let url):   return RemoteSpaceStore.localKey(for: url)
        }
    }
}

/// Whether the storage usage bars should render at all. Exposed so callers
/// (rows) can switch the list separator: shown → `.hidden` (bar IS the rule);
/// hidden → `.automatic` (rows still delineated). Reads the live SharedData
/// flag so it stays in sync with the setting.
public var storageUsageBarsVisible: Bool { !SharedData.storageUsageBarHidden }

/// A thin used/free capacity bar for a storage location. Renders nothing when
/// the backend doesn't report quota, so it's safe to drop under every row.
/// Works for both rclone remotes and local-volume paths.
public struct RemoteSpaceBar: View {
    public let source: SpaceBarSource
    /// Track height. The bar always renders full-width so it can double as the
    /// bottom rule / row separator; only the (thin) height is tunable.
    public let height: CGFloat

    @ObservedObject private var store = RemoteSpaceStore.shared
    /// Mirror the appearance flags into @State so a settings change (which posts
    /// `.storageUsageBarSettingsChanged`) re-renders the bar live.
    @State private var hidden = SharedData.storageUsageBarHidden
    @State private var monochrome = SharedData.storageUsageBarMonochrome

    public init(remote: String, height: CGFloat = 4) {
        self.source = .remote(remote)
        self.height = height
    }

    public init(localPath: URL, height: CGFloat = 4) {
        self.source = .local(localPath)
        self.height = height
    }

    public init(source: SpaceBarSource, height: CGFloat = 4) {
        self.source = source
        self.height = height
    }

    private var info: RemoteSpaceInfo? { store.byRemote[source.cacheKey] }

    public var body: some View {
        Group {
            if hidden {
                // Setting hides the bar entirely — render nothing. The row's
                // separator handling falls back to the normal list rule.
                EmptyView()
            } else {
                // Always render a full-width track so EVERY row ends in a bar
                // (keeps row heights consistent and gives a true edge-to-edge
                // separator). When usage is known, overlay a fill sized to the
                // fraction using a GeometryReader — width is driven by the
                // parent (List row), so it spans the full section width.
                GeometryReader { geo in
                    let frac = info?.usedFraction
                    Rectangle()
                        .fill(.secondary.opacity(0.15))
                        .frame(width: geo.size.width, height: height)
                        .overlay(alignment: .leading) {
                            if let frac {
                                Rectangle()
                                    .fill(barColor(frac))
                                    .frame(width: max(2, geo.size.width * frac), height: height)
                                    // The fill moves only when the figure does.
                                    .animation(.easeInOut(duration: 0.3), value: frac)
                            }
                        }
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .frame(maxWidth: .infinity)
                .frame(height: height)
                // Never grow in from empty with the tab or list around it:
                // drawing a known figure is not a change.
                .transaction { $0.animation = nil }
                .accessibilityLabel(info?.readout ?? "")
            }
        }
        // `.task(id:)` fires reliably even when the inner content is initially
        // empty (no data yet) — a `.onAppear` on an empty Group can be skipped.
        .task(id: source) { fetch() }
        // Live-update appearance when the settings toggles change.
        .onReceive(NotificationCenter.default.publisher(for: .storageUsageBarSettingsChanged)) { _ in
            hidden = SharedData.storageUsageBarHidden
            monochrome = SharedData.storageUsageBarMonochrome
        }
    }

    private func fetch() {
        switch source {
        case .remote(let name): store.ensureFresh(remote: name)
        case .local(let url):   store.ensureFreshLocal(path: url)
        }
    }

    private func barColor(_ frac: Double) -> Color {
        // Monochrome setting: a single neutral fill regardless of severity.
        if monochrome { return .secondary }
        return frac >= 0.9 ? .red : (frac >= 0.75 ? .orange : .accentColor)
    }
}

/// Human-readable one-line readout ("180 GB of 2 TB used · 1.8 TB free").
public struct RemoteSpaceReadout: View {
    public let remote: String
    public let font: Font
    @ObservedObject private var store = RemoteSpaceStore.shared

    public init(remote: String, font: Font = .caption2) { self.remote = remote; self.font = font }

    public var body: some View {
        Group {
            if let text = store.info(for: remote)?.readout {
                Text(text)
                    .font(font)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // See RemoteSpaceBar: `.task(id:)` fires even when the inner content is
        // initially empty, so the about-query actually kicks off.
        .task(id: remote) { store.ensureFresh(remote: remote) }
    }
}
