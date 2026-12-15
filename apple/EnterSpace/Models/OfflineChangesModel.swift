//
//  OfflineChangesModel.swift
//  Enter Space
//
//  Changes made in the Files app / Finder that have not reached the service
//  yet, for the app to show (Settings › Offline Files), and the nudge that
//  gets them uploaded.
//
//  The File Provider extension writes the journal (OfflineChangeJournal); the
//  system holds the changes themselves and runs them again on its own schedule.
//  That schedule backs off, so when the app comes to the front, the network
//  comes back, or a background refresh runs, the app tells the system the
//  "not connected" errors are over: it then runs the waiting changes now. This
//  also starts the extension if the system had stopped it.
//

import Combine
import Foundation
import Network
#if canImport(FileProvider)
import FileProvider
#endif
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@MainActor
final class OfflineChangesModel: ObservableObject {

    static let shared = OfflineChangesModel()

    /// Set by the extension while it knows of a change waiting to upload.
    static let waitingFlagKey = "fpeOfflineChangesWaiting"

    @Published private(set) var changes: [OfflineChange] = []

    var pending: [OfflineChange] { changes.filter { $0.state == .pending } }
    var resolved: [OfflineChange] { changes.filter { $0.state != .pending } }

    private let reader: OfflineChangeJournal
    private let editor: OfflineChangeJournal
    private let isProduction: Bool
    private var observer: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private var lastRetry = Date.distantPast

    private convenience init() {
        let directory = OfflineChangeJournal.defaultDirectory()
        let kek: () -> EncryptedSQLiteKEKSource? = { StableLocalDBKEK.durableKEKSource(for: .offlineFiles) }
        self.init(reader: OfflineChangeJournal(directory: directory, kekSource: kek, readOnly: true),
                  editor: OfflineChangeJournal(directory: directory, kekSource: kek),
                  installHooks: true)
    }

    /// Internal so tests can build one over a temp directory with no hooks.
    init(reader: OfflineChangeJournal, editor: OfflineChangeJournal, installHooks: Bool) {
        self.reader = reader
        self.editor = editor
        // A test host runs under the production identity: it must never
        // signal the user's real File Provider domain.
        self.isProduction = installHooks && NSClassFromString("XCTestCase") == nil
        guard isProduction else { return }

        #if os(iOS)
        let name = UIApplication.willEnterForegroundNotification
        #elseif os(macOS)
        let name = NSApplication.didBecomeActiveNotification
        #endif
        #if os(iOS) || os(macOS)
        observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refreshAndRetry() }
        }
        #endif

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in await self?.refreshAndRetry() }
        }
        monitor.start(queue: DispatchQueue(label: "es.offline-changes.path", qos: .utility))
        pathMonitor = monitor

        Task { @MainActor in await self.refreshAndRetry() }
    }

    /// Re-read the journal (off the main thread: it opens an encrypted store).
    func refresh() async {
        let reader = self.reader
        let loaded = await Task.detached(priority: .utility) {
            reader.all().filter { OfflineChange.Kind.userChanges.contains($0.kind) }
        }.value
        if loaded != changes { changes = loaded }
    }

    /// Refresh, and if anything is waiting ask the system to run it now.
    func refreshAndRetry() async {
        await refresh()
        let flagged = SharedData.defaultsGroup?.bool(forKey: Self.waitingFlagKey) ?? false
        guard flagged || !pending.isEmpty else { return }
        await retryNow()
    }

    /// Tell the system the errors the waiting changes failed with are over.
    /// At most once every 10 seconds (the triggers arrive in bursts).
    func retryNow(force: Bool = false) async {
        guard isProduction else { return }
        guard force || Date().timeIntervalSince(lastRetry) > 10 else { return }
        lastRetry = Date()
        #if canImport(FileProvider) && (os(iOS) || os(macOS))
        guard let domains = try? await NSFileProviderManager.domains() else { return }
        for domain in domains {
            guard let manager = NSFileProviderManager(for: domain) else { continue }
            for code in [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut] {
                try? await manager.signalErrorResolved(NSError(domain: NSURLErrorDomain, code: code))
            }
            for code: NSFileProviderError.Code in [.serverUnreachable, .cannotSynchronize] {
                try? await manager.signalErrorResolved(NSFileProviderError(code))
            }
            // Starts the extension if the system had stopped it.
            try? await manager.signalEnumerator(for: .workingSet)
        }
        #endif
    }

    /// Remove a resolved entry (kept both / refused) from the list. A pending
    /// change cannot be dismissed: the system still holds it.
    func dismiss(_ change: OfflineChange) async {
        guard change.state != .pending else { return }
        let editor = self.editor
        await Task.detached(priority: .utility) { editor.dismissResolved(id: change.id) }.value
        await refresh()
    }
}
