//
//  TVFreeHomeView.swift
//  EnterSpaceTV
//
//  The Apple TV home without a plan (never bought, or lapsed): one remote that
//  can be added, opened and browsed by hand, crypt layers over it, the plans
//  and Restore. There is deliberately no route from here to Theater, Photos,
//  Music, search or Settings, and only file browsing is started. Remotes beyond
//  the free one stay listed, locked and unchanged.
//

import SwiftUI
import Combine

struct TVFreeHomeView: View {
    @EnvironmentObject var rcloneManager: RcloneManager
    @EnvironmentObject var favoritesManager: FavoritesManager
    @ObservedObject private var subscriptionManager = SubscriptionManager.shared

    /// Starts what file browsing needs, once the RC server is up.
    private let onStart: () -> Void
    /// Testability seam: show this configuration and start nothing.
    private let presetConf: FreeTierConfFile?
    private let store: FreeRemoteStore

    @State private var conf: FreeTierConfFile?
    @State private var pin: FreeTierRules.Pin
    @State private var loadFailed = false
    @State private var path: [TVNavigationDestination] = []
    @State private var showingPlans = false
    @State private var addSession: TVFreeFormLimits?
    @State private var choosing: String?
    @State private var deleting: TVFreeHomeLogic.Item?
    @State private var notice: String?

    private let refreshTimer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()
    private let columns = [GridItem(.adaptive(minimum: 300, maximum: 400), spacing: 40)]

    init(onStart: @escaping () -> Void = {}, presetConf: FreeTierConfFile? = nil,
         store: FreeRemoteStore? = nil) {
        let store = store ?? .live
        self.onStart = onStart
        self.presetConf = presetConf
        self.store = store
        _conf = State(initialValue: presetConf)
        _pin = State(initialValue: store.load())
    }

    private var hidden: Set<String> {
        favoritesManager.cachedTVHiddenRemotes.union(SharedData.hiddenRemoteNames)
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 40) {
                    header
                    if let conf {
                        storage(conf)
                    } else if loadFailed {
                        VStack(spacing: 16) {
                            Text("Couldn't load your storage.")
                            Button("Retry") {
                                rcloneManager.forceReloadConfig()
                                Task { await reload() }
                            }
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 48)
                .padding(.vertical, 40)
            }
            .navigationBarHidden(true)
            .navigationDestination(for: TVNavigationDestination.self) { destination in
                switch destination {
                case .remoteFiles(let remote, let path):
                    TVRemoteFilesView(remote: remote, initialPath: path)
                case .remoteFile(let remote, let path, let filename):
                    TVRemoteFilesView(remote: remote, initialPath: path, autoOpenFile: filename)
                }
            }
        }
        .task { await start() }
        .onReceive(rcloneManager.$remotes.dropFirst()) { _ in
            Task { await reload() }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSUbiquitousKeyValueStore.didChangeExternallyNotification)) { _ in
            refresh(trigger: "tv-kvs-external-change")
        }
        .onReceive(refreshTimer) { _ in
            refresh(trigger: "tv-30s-refresh-timer")
        }
        .fullScreenCover(isPresented: $showingPlans) {
            TVPaywallView(onBack: { showingPlans = false })
        }
        .fullScreenCover(item: $addSession, onDismiss: { Task { await reload() } }) { limits in
            TVRemoteFormView(mode: .add, freeLimits: limits)
                .environmentObject(rcloneManager)
        }
        .alert(String(localized: "Use \(choosing ?? "") as your free storage?"),
               isPresented: Binding(get: { choosing != nil }, set: { if !$0 { choosing = nil } })) {
            Button("Use This Storage") { if let choosing { choose(choosing) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You can change your free storage once a day. Your other storage stays locked and unchanged.")
        }
        .alert(String(localized: "Delete \(deleting?.name ?? "")?"),
               isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) { if let deleting { delete(deleting) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the remote from rclone on every device synced via iCloud.")
        }
        .alert(notice ?? "",
               isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }

    // MARK: - Content

    private var header: some View {
        HStack(alignment: .top, spacing: 30) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Enter Space")
                    .font(.title2)
                    .fontWeight(.bold)
                Text("One storage is free to browse and play on this Apple TV. Encryption layers on it are free too.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 900, alignment: .leading)
            }
            Spacer()
            AppPlansButton { showingPlans = true }
            Button("Restore Purchases") { restore() }
        }
        .focusSection()
    }

    @ViewBuilder
    private func storage(_ conf: FreeTierConfFile) -> some View {
        let now = Date()
        let items = TVFreeHomeLogic.items(conf, pin: pin, hidden: hidden, now: now)
        let accountAdd = TVFreeHomeLogic.accountAdd(conf, pin: pin, now: now)
        let layerTargets = TVFreeHomeLogic.layerTargets(conf, pin: pin, hidden: hidden, now: now)

        switch TVFreeHomeLogic.message(conf, pin: pin, hidden: hidden, now: now) {
        case .removed(let pinned, let retryAt)?:
            Text("Your free storage was removed. Add it again with the name \(pinned), or choose another after \(Self.dateText(retryAt)).")
                .foregroundStyle(.secondary)
        case .hidden?:
            Text("Your storage is hidden on this Apple TV.")
                .foregroundStyle(.secondary)
        case .chooseOne?:
            Text("Choose one storage to use for free.")
                .foregroundStyle(.secondary)
        case .none:
            EmptyView()
        }
        if items.contains(where: { !$0.isOpen }) {
            Text("Locked storage stays saved and unchanged.")
                .foregroundStyle(.secondary)
        }

        LazyVGrid(columns: columns, spacing: 40) {
            ForEach(items) { item in
                Button {
                    press(item.name)
                } label: {
                    TVThumbnailCard(
                        title: item.name,
                        subtitle: item.isOpen ? item.type : String(localized: "Locked"),
                        systemImage: "lock.fill",
                        providerType: item.isOpen ? item.type : nil)
                    .opacity(item.isOpen ? 1.0 : 0.55)
                }
                .buttonStyle(.tvRoundedCard)
                .contextMenu {
                    if item.canDelete {
                        Button(role: .destructive) {
                            deleting = item
                        } label: {
                            Label("Delete Remote", systemImage: "trash")
                        }
                    }
                }
            }
            if let accountAdd {
                addTile(title: String(localized: "Add Remote"), systemImage: "plus.circle.fill") {
                    var limits = TVFreeFormLimits(step: .account, reservedNames: Set(conf.remoteNames))
                    if case .named(let name) = accountAdd { limits.requiredName = name }
                    addSession = limits
                }
            }
            if let layerTargets {
                addTile(title: String(localized: "Add Encryption Layer"), systemImage: "lock.shield") {
                    addSession = TVFreeFormLimits(step: .layer, pickableNames: layerTargets,
                                                  reservedNames: Set(conf.remoteNames))
                }
            }
        }
        .focusSection()
    }

    private func addTile(title: String, systemImage: String,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            TVThumbnailCard(title: title, systemImage: systemImage)
        }
        .buttonStyle(.tvRoundedCard)
    }

    // MARK: - Actions

    private func press(_ name: String) {
        guard let conf else { return }
        switch TVFreeHomeLogic.press(name, conf: conf, pin: pin, hidden: hidden, now: Date()) {
        case .open(let claim):
            if let claim, !pinAccount(claim) { return }
            path = [.remoteFiles(remote: name, path: "/")]
        case .choose(let account):
            choosing = account
        case .locked:
            showingPlans = true
        }
    }

    private func choose(_ name: String) {
        guard pinAccount(name) else { return }
        path = [.remoteFiles(remote: name, path: "/")]
    }

    private func pinAccount(_ name: String) -> Bool {
        guard let conf else { return false }
        switch FreeTierRules.repin(store.load(), to: name, conf: conf, now: Date()) {
        case .success(let new):
            store.save(new)
            pin = new
            return true
        case .failure(.tooSoon(let retryAt)):
            notice = String(localized: "You can change your free storage again after \(Self.dateText(retryAt)).")
            return false
        case .failure(.notAnAccount):
            return false
        }
    }

    private func delete(_ item: TVFreeHomeLogic.Item) {
        rcloneManager.deleteRemote(Remote(name: item.name, type: item.type)) { error in
            Task { @MainActor in
                if let error { notice = error.localizedDescription }
                await reload()
            }
        }
    }

    private func restore() {
        Task {
            await subscriptionManager.restorePurchases()
            // A restored plan swaps this screen out; only a failure stays here.
            notice = subscriptionManager.purchaseError.map { tvLocalized($0) }
        }
    }

    private static func dateText(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    // MARK: - Loading

    private func start() async {
        guard presetConf == nil else { return }
        // Give a new install a moment to receive its configuration from iCloud.
        for _ in 0..<5 where Rclone.getInstance().tvStoredRemoteNames.isEmpty {
            NSUbiquitousKeyValueStore.gatedDefault.synchronize()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { return }
        }
        await rcloneManager.setupServer()
        onStart()
        await reload()
    }

    private func refresh(trigger: String) {
        guard presetConf == nil else { return }
        NSUbiquitousKeyValueStore.gatedDefault.synchronize()
        Rclone.getInstance().noteConfigReloadTrigger(trigger)
        rcloneManager.reloadConfig()
        pin = store.load()
    }

    private func reload() async {
        guard presetConf == nil else { return }
        let dump: String? = await withCheckedContinuation { continuation in
            Rclone.getInstance().request(queryString: "config/dump", timeout: 30) { @Sendable dump, _ in
                continuation.resume(returning: dump)
            }
        }
        // An empty reply over stored remotes is a reload in progress, not the
        // configuration.
        guard let dump, let parsed = FreeTierConfFile(dump: dump),
              !parsed.remoteNames.isEmpty || Rclone.getInstance().tvStoredRemoteNames.isEmpty else {
            loadFailed = conf == nil
            return
        }
        conf = parsed
        pin = store.load()
        loadFailed = false
        // Leave a browser whose remote is no longer covered.
        if case .remoteFiles(let remote, _)? = path.first {
            if case .open = TVFreeHomeLogic.press(remote, conf: parsed, pin: pin, hidden: hidden, now: Date()) {
                return
            }
            path = []
        }
    }
}
