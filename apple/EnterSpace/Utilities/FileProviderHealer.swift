//
//  FileProviderHealer.swift
//  EnterSpace
//
//  Keeps the Files location from sitting on "Paused" when nothing is wrong.
//
//  Three ways the system holds a File Provider location paused, each cleared here:
//    1. A domain-level error the extension reported (notAuthenticated,
//       serverUnreachable, cannotSynchronize, insufficientQuota). The system
//       holds it until `signalErrorResolved` is called WITH THAT CODE.
//    2. (macOS only) A disconnected domain (`isDisconnected`), cleared with `reconnect`.
//    3. A listing that went stale while paused: re-signal the root and working set.
//
//  The extension clears (1) itself after every success, but it is only running
//  while Files is using it. The app is what is running while syncs run, so it
//  heals too: when it comes to the foreground, and each time a batch of syncs
//  finishes. All of it is harmless when nothing is pending.
//

import FileProvider
import Combine
import Network
import os.log

enum FileProviderHealer {
    private static let lock = NSLock()
    private static var lastRun = Date.distantPast
    private static let logger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "fpe-heal")
    private static var cancellables = Set<AnyCancellable>()

    static let domainIdentifier = NSFileProviderDomainIdentifier(rawValue: "ReSpaceFiles")

    static func heal(reason: String, minInterval: TimeInterval = 30) {
        lock.lock()
        let due = FileProviderLogic.healthySignalDue(last: lastRun, now: Date(), minInterval: minInterval)
        if due { lastRun = Date() }
        lock.unlock()
        guard due else { return }
        Task.detached(priority: .utility) { await resetConnection(reason: reason) }
    }

    /// Resolve every error kind and re-signal the enumerators. Never removes the
    /// domain and never touches user data. Also what "Reset Files connection" runs.
    @discardableResult
    static func resetConnection(reason: String) async -> Bool {
        let domains = (try? await NSFileProviderManager.domains()) ?? []
        guard let domain = domains.first(where: { $0.identifier == domainIdentifier }),
              let manager = NSFileProviderManager(for: domain) else {
            logger.notice("heal(\(LogRedaction.text(reason), privacy: .public)): no Enter Space domain registered")
            return false
        }
        #if os(macOS)
        // Disconnection exists only on macOS (the API is unavailable on iOS, so it
        // cannot be what holds an iOS location paused).
        if domain.isDisconnected {
            logger.notice("heal(\(LogRedaction.text(reason), privacy: .public)): domain was DISCONNECTED, reconnecting")
            do { try await manager.reconnect() }
            catch { logger.error("reconnect failed: \(LogRedaction.text(error.localizedDescription), privacy: .public)") }
        }
        #endif
        for code: NSFileProviderError.Code in [.notAuthenticated, .serverUnreachable, .cannotSynchronize, .insufficientQuota] {
            try? await manager.signalErrorResolved(NSFileProviderError(code))
        }
        try? await manager.signalEnumerator(for: .rootContainer)
        try? await manager.signalEnumerator(for: .workingSet)
        logger.notice("heal(\(LogRedaction.text(reason), privacy: .public)): done")
        return true
    }

    /// Re-heal whenever the network comes back: a "server unreachable" raised while
    /// offline is otherwise only cleared by the next successful operation.
    static func startWatchingNetwork() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        var wasSatisfied = true
        monitor.pathUpdateHandler = { path in
            let satisfied = path.status == .satisfied
            defer { wasSatisfied = satisfied }
            if satisfied && !wasSatisfied { heal(reason: "network restored", minInterval: 10) }
        }
        monitor.start(queue: DispatchQueue(label: "fpe-heal-network", qos: .utility))
        pathMonitor = monitor
    }
    private static var pathMonitor: NWPathMonitor?

    /// "Resolved", "N errors pending" etc. for the diagnostics report. Only states
    /// the system exposes: registration, and on macOS whether it is disconnected.
    static func domainStateDescription() async -> String {
        let domains = (try? await NSFileProviderManager.domains()) ?? []
        guard let domain = domains.first(where: { $0.identifier == domainIdentifier }) else { return "domain not registered" }
        var parts = ["registered"]
        #if os(macOS)
        parts.append(domain.isDisconnected ? "disconnected" : "connected")
        #endif
        parts.append(domain.userEnabled ? "enabled" : "disabled by user")
        return parts.joined(separator: ", ")
    }

    /// Remotes whose last Files listing failed to authenticate (name -> time). Names stay
    /// in the app; the exported report only counts them.
    static func remotesNeedingSignIn() -> [String] {
        let d = SharedData.defaultsGroup?.dictionary(forKey: "fpeRemoteAuthFailures") as? [String: String] ?? [:]
        return d.keys.sorted()
    }

    /// Plain-text report, no secrets / remote names / file names / paths.
    static func diagnosticsReport() async -> String {
        let defaults = SharedData.defaultsGroup
        let info = Bundle.main.infoDictionary
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        return FileProviderLogic.diagnosticsReport(
            domainErrors: defaults?.stringArray(forKey: "fpeDomainErrorLog") ?? [],
            lastSuccess: defaults?.dictionary(forKey: "fpeLastSuccess") as? [String: String] ?? [:],
            domainState: await domainStateDescription(),
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "?",
            build: info?["CFBundleVersion"] as? String ?? "?",
            osVersion: os, generated: Date(),
            remotesNeedingSignIn: remotesNeedingSignIn().count)
    }

    /// Heal each time the app's own syncs go from running to idle. The user's report
    /// was precisely that: syncs run and finish fine while Files says "Paused".
    @MainActor
    static func startWatchingSyncs() {
        guard cancellables.isEmpty else { return }
        ScheduledSyncManager.shared.$activeExecutions
            .map(\.isEmpty)
            .removeDuplicates()
            .dropFirst()
            .filter { $0 }
            .sink { _ in heal(reason: "syncs finished", minInterval: 60) }
            .store(in: &cancellables)
    }
}
