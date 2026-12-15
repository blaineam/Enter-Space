//
//  DoppelView.swift
//  Enter Space
//
//  Doppel — duplicate file finder. v1: exact-match duplicates only.
//
//  Entry point for finding & cleaning up duplicate files in a remote subtree.
//  Shows scan progress, lists duplicate groups by descending wasted bytes,
//  and lets the user pick a "keeper" per group either via rules or manually
//  before issuing batch deletes.
//

import SwiftUI
import Combine
import os.log

private let doppelUILogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "DoppelUI")

// MARK: - View model

@MainActor
final class DoppelViewState: ObservableObject {
    @Published var progress = DoppelScanProgress()
    @Published var groups: [DoppelGroup] = []
    @Published var ruleSet: DoppelRuleSet = SharedData.doppelRuleSet
    @Published var error: String? = nil
    @Published var isScanning: Bool = false
    @Published var isDeleting: Bool = false
    @Published var deleteProgress: (done: Int, total: Int) = (0, 0)
    /// Currently-selected match family. Re-running the scan with a different
    /// mode discards the previous results.
    @Published var scanMode: DoppelScanMode = .exact
    /// Most recent batch-delete summary, surfaced for future error reporting.
    /// Currently unused in the UI but kept on the view model so the result
    /// of a delete sweep is accessible without re-running it.
    @Published var lastDeleteResult: DoppelDeleter.DeleteResult? = nil

    private var scanner: DoppelScanner?
    private var scanTask: Task<Void, Never>?

    /// Screenshot automation: fictional duplicate groups so the results UI is
    /// populated (PII-free). No real scan runs.
    func loadDemoGroupsIfScreenshot() {
        guard EnterSpaceScreenshotMode.isActive, groups.isEmpty else { return }
        func f(_ path: String, _ name: String, _ size: Int64, _ ext: String, _ mt: DoppelMediaType, _ keep: Bool) -> DoppelFile {
            DoppelFile(path: path, name: name, size: size, modTime: nil, extension: ext, mediaType: mt, keep: keep)
        }
        groups = [
            DoppelGroup(hash: "9f1c4a", hashType: "md5", size: 3_640_000_000, members: [
                f("/Movies/Tidewater (2021).mkv", "Tidewater (2021).mkv", 3_640_000_000, "mkv", .video, true),
                f("/Downloads/Tidewater.mkv", "Tidewater.mkv", 3_640_000_000, "mkv", .video, false),
            ], matchType: .exact),
            DoppelGroup(hash: "2b7e08", hashType: "md5", size: 8_410_000, members: [
                f("/Photos/Sea Stack.jpg", "Sea Stack.jpg", 8_410_000, "jpg", .image, true),
                f("/Downloads/Sea Stack.jpg", "Sea Stack.jpg", 8_410_000, "jpg", .image, false),
                f("/Photos/Sea Stack (copy).jpg", "Sea Stack (copy).jpg", 8_410_000, "jpg", .image, false),
            ], matchType: .exact),
            DoppelGroup(hash: "5d3a91", hashType: "md5", size: 1_900_000, members: [
                f("/Documents/Roadmap.pdf", "Roadmap.pdf", 1_900_000, "pdf", .document, true),
                f("/Downloads/Roadmap copy.pdf", "Roadmap copy.pdf", 1_900_000, "pdf", .document, false),
            ], matchType: .exact),
        ]
    }

    /// Total bytes that could be reclaimed across all current groups
    /// after applying the current keep-flags.
    var reclaimableBytes: Int64 {
        groups.reduce(0) { acc, g in
            acc + g.members.filter { !$0.keep }.reduce(0) { $0 + $1.size }
        }
    }

    /// Members marked for deletion that are clean (or unprobed) while the
    /// keeper of their group is likely watermarked: the rows the user almost
    /// certainly wants to keep instead.
    var suspiciousDeleteCount: Int {
        var n = 0
        for g in groups {
            guard let keeper = g.members.first(where: { $0.keep }) else { continue }
            let keeperWatermarked = keeper.watermark?.isLikelyWatermarked ?? false
            guard keeperWatermarked else { continue }
            for m in g.members where !m.keep {
                let cleanish = !(m.watermark?.isLikelyWatermarked ?? false)
                if cleanish { n += 1 }
            }
        }
        return n
    }

    func startScan(remote: String, path: String) {
        guard !isScanning else { return }
        doppelUILogger.info("[DoppelUI] startScan mode=\(LogRedaction.text(self.scanMode.rawValue), privacy: .public) remote=\(LogRedaction.text(remote), privacy: .public) path=\(LogRedaction.name(path), privacy: .public)")
        isScanning = true
        groups = []
        error = nil
        progress = DoppelScanProgress()
        progress.phase = .listing

        let scanner = DoppelScanner(remote: remote, path: path)
        self.scanner = scanner
        let mode = self.scanMode
        scanTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result: [DoppelGroup]
                switch mode {
                case .exact:
                    result = try await scanner.scan { p in
                        // `self` is already strongly bound by the enclosing
                        // `guard let self`, so re-capturing it weakly here is a
                        // no-op the compiler now rejects.
                        Task { @MainActor in
                            self.progress = p
                        }
                    }
                case .visual, .audio:
                    result = try await scanner.scanSimilar(mode: mode) { p in
                        // `self` is already strongly bound by the enclosing
                        // `guard let self`, so re-capturing it weakly here is a
                        // no-op the compiler now rejects.
                        Task { @MainActor in
                            self.progress = p
                        }
                    }
                }
                await MainActor.run {
                    var mutable = result
                    DoppelRulesEngine.applyRules(to: &mutable, ruleSet: self.ruleSet)
                    self.groups = mutable
                    self.isScanning = false
                    // Force-flip the progress to .done in the same hop so the
                    // empty-results UI branch ("No Duplicates Found") fires
                    // immediately. Previously the scanner's last progress
                    // callback ran in a separate Task @MainActor → race
                    // window where groups=[] but phase wasn't .done yet, so
                    // the UI fell through to "Ready to scan".
                    self.progress.phase = .done
                }
            } catch {
                await MainActor.run {
                    let isCancel: Bool
                    if case DoppelScanError.cancelled = error { isCancel = true }
                    else if error is CancellationError { isCancel = true }
                    else { isCancel = false }
                    if !isCancel {
                        self.error = error.localizedDescription
                    }
                    self.isScanning = false
                    self.progress.phase = isCancel ? .cancelled : .error
                }
            }
        }
    }

    func cancelScan() {
        scanner?.cancel()
        scanTask?.cancel()
        isScanning = false
        progress.phase = .cancelled
    }

    func reapplyRules() {
        var mutable = groups
        DoppelRulesEngine.applyRules(to: &mutable, ruleSet: ruleSet)
        groups = mutable
    }

    /// Per-group bulk: mark every member of `groupId` as keep.
    func markAllKeep(in groupId: DoppelGroup.ID) {
        guard let gIdx = groups.firstIndex(where: { $0.id == groupId }) else { return }
        for mIdx in groups[gIdx].members.indices {
            groups[gIdx].members[mIdx].keep = true
        }
    }

    /// Per-group bulk: mark every member of `groupId` as not-keep.
    func markNoneKeep(in groupId: DoppelGroup.ID) {
        guard let gIdx = groups.firstIndex(where: { $0.id == groupId }) else { return }
        for mIdx in groups[gIdx].members.indices {
            groups[gIdx].members[mIdx].keep = false
        }
    }

    /// Per-group bulk: invert each member's keep flag.
    func invertKeep(in groupId: DoppelGroup.ID) {
        guard let gIdx = groups.firstIndex(where: { $0.id == groupId }) else { return }
        for mIdx in groups[gIdx].members.indices {
            groups[gIdx].members[mIdx].keep.toggle()
        }
    }

    /// Mark every member of every group as KEEP — i.e., delete nothing.
    /// Override for users who want to override the rules and keep everything.
    func markAllKeep() {
        for gIdx in groups.indices {
            for mIdx in groups[gIdx].members.indices {
                groups[gIdx].members[mIdx].keep = true
            }
        }
    }

    /// Mark every member as NOT-keep — flag every duplicate for deletion.
    /// Useful when the user wants a clean sweep that the rules wouldn't pick.
    func markNoneKeep() {
        for gIdx in groups.indices {
            for mIdx in groups[gIdx].members.indices {
                groups[gIdx].members[mIdx].keep = false
            }
        }
    }

    /// Flip every member's keep flag. Effectively swaps "keepers ↔ deletes".
    func invertKeep() {
        for gIdx in groups.indices {
            for mIdx in groups[gIdx].members.indices {
                groups[gIdx].members[mIdx].keep.toggle()
            }
        }
    }

    /// Toggle a single member as the kept one within its group (mutually exclusive).
    func setKeeper(groupId: DoppelGroup.ID, memberPath: String) {
        guard let gIdx = groups.firstIndex(where: { $0.id == groupId }) else { return }
        for i in groups[gIdx].members.indices {
            groups[gIdx].members[i].keep = (groups[gIdx].members[i].path == memberPath)
        }
    }

    func deleteNonKept(remote: String) async {
        guard !isDeleting else { return }
        isDeleting = true
        deleteProgress = (0, 0)
        let result = await DoppelDeleter.deleteNonKept(
            remote: remote,
            in: groups
        ) { done, total in
            Task { @MainActor in
                self.deleteProgress = (done, total)
            }
        }
        await MainActor.run {
            self.lastDeleteResult = result
            // Drop deleted members from local state so the UI reflects reality.
            // A member whose delete failed is still on the remote, so it stays.
            let failedPaths = Set(result.errors)
            self.groups = self.groups.compactMap { g in
                let remaining = g.members.filter { $0.keep || failedPaths.contains($0.path) }
                guard !remaining.isEmpty else { return nil }
                return DoppelGroup(hash: g.hash, hashType: g.hashType, size: g.size, members: remaining, matchType: g.matchType)
            }
            self.isDeleting = false
        }
    }
}

// MARK: - DoppelView

struct DoppelView: View {
    let remote: String
    let path: String

    @StateObject private var state: DoppelViewState
    @Environment(\.dismiss) private var dismiss

    @State private var showingRuleSheet: Bool
    @State private var showingDeleteConfirm: Bool

    /// `state` and the two presentation flags are injectable so a host can
    /// render any scan state (results, error, empty) and the rule sheet /
    /// delete confirmation without running a scan or tapping a toolbar menu.
    init(remote: String, path: String, state: DoppelViewState? = nil,
         showingRuleSheet: Bool = false, showingDeleteConfirm: Bool = false) {
        self.remote = remote
        self.path = path
        _state = StateObject(wrappedValue: state ?? DoppelViewState())
        _showingRuleSheet = State(initialValue: showingRuleSheet)
        _showingDeleteConfirm = State(initialValue: showingDeleteConfirm)
    }

    var body: some View {
        // Both platforms need a NavigationStack — without it the
        // group-list NavigationLink silently does nothing, which is why
        // visual / exact group rows wouldn't open on macOS. The original
        // attempt to fix sheet-layout by dropping the stack on macOS
        // killed navigation; we keep the stack here and instead prevent
        // the macOS empty-nav-bar from eating space by hiding it.
        NavigationStack {
            doppelBody
                #if os(iOS)
                .navigationTitle("Doppel")
                .navigationBarTitleDisplayMode(.inline)
                #else
                // macOS: leave the navigation toolbar visible so SwiftUI
                // renders the back chevron when the user drills into a
                // group. The earlier "hide the windowToolbar" attempt
                // killed the back button — making it impossible to jump
                // between Doppel groups without dismissing + re-opening.
                // Empty title keeps the toolbar slim.
                .navigationTitle("")
                #endif
                .toolbar { toolbarItems }
        }
        .onAppear { state.loadDemoGroupsIfScreenshot() }
        #if os(macOS)
        .frame(minWidth: 760, idealWidth: 900, minHeight: 560, idealHeight: 720)
        #endif
        .sheet(isPresented: $showingRuleSheet) {
            DoppelRulesSheet(ruleSet: $state.ruleSet) { newSet in
                SharedData.doppelRuleSet = newSet
                state.reapplyRules()
            }
        }
        .alert("Delete \(state.groups.flatMap { $0.members }.filter { !$0.keep }.count) duplicate file(s)?",
               isPresented: $showingDeleteConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                Task { await state.deleteNonKept(remote: remote) }
            }
        } message: {
            deleteConfirmMessage
        }
    }

    /// Shared body — same on iOS + macOS, just hosted inside / outside
    /// a NavigationStack depending on the platform.
    @ViewBuilder
    private var doppelBody: some View {
        VStack(spacing: 0) {
            // Top header — fixed-height bar with title + picker.
            // Always pinned to the top of the VStack so the picker
            // never shifts as `content` swaps between idle / scanning
            // / results states (each has different intrinsic height).
            HStack(spacing: 12) {
                Text("Doppel")
                    .font(.headline)
                    // The mode picker is fixed-size; in wider languages it
                    // squeezed the title into a "Dopp / el" wrap.
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 8)
                modePicker
                    .fixedSize()
                Spacer(minLength: 8)
                // Symmetric counterweight so the picker stays centered
                // even as the title text grows / shrinks across locales.
                Color.clear.frame(width: 60, height: 1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var content: some View {
        if state.isScanning {
            scanProgressView
        } else if let err = state.error {
            ContentUnavailableView(
                "Scan Failed",
                systemImage: "exclamationmark.triangle",
                description: Text(err)
            )
        } else if state.groups.isEmpty && state.progress.phase == .done {
            ContentUnavailableView(
                "No Duplicates Found",
                systemImage: "checkmark.seal",
                description: Text(emptyMessage)
            )
        } else if state.groups.isEmpty {
            // Pre-scan idle state. User picks a mode in the picker above
            // and presses Scan. Auto-scan-on-open was removed because the
            // user wanted to choose the mode FIRST, not after an Exact
            // pass already ran.
            ContentUnavailableView {
                Label("Pick a match mode and scan", systemImage: "magnifyingglass")
            } description: {
                Text("Use the picker above to choose Exact, Visual, or Audio matching, then click Scan.")
            } actions: {
                Button {
                    state.startScan(remote: remote, path: path)
                } label: {
                    Label("Scan \(state.scanMode.displayName)", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            groupList
        }
    }

    /// Bulk-delete confirmation copy. Escalates to a stern warning when the
    /// to-be-deleted set contains files that look CLEAN while a likely-
    /// watermarked sibling is set as the keeper — indicates the rule chain
    /// or a manual override picked the wrong one. The warning is purely
    /// advisory; the user can still confirm.
    @ViewBuilder
    private var deleteConfirmMessage: some View {
        let suspiciousDeletes = countSuspiciousDeletes()
        if suspiciousDeletes > 0 {
            Text("WARNING: about to delete \(suspiciousDeletes) file(s) that don't appear to be watermarked. The likely-watermarked version will be kept instead. Continue?\n\n" +
                 "Reclaimable: \(ByteCountFormatter.string(fromByteCount: state.reclaimableBytes, countStyle: .file)).")
                .foregroundColor(.red)
                .bold()
        } else {
            Text("This will permanently delete every non-kept member across all groups. " +
                 "Reclaimable: \(ByteCountFormatter.string(fromByteCount: state.reclaimableBytes, countStyle: .file)).")
        }
    }

    /// Count members marked for deletion that are clean (or unprobed) while
    /// the keeper of their group is likely watermarked. These are the rows
    /// the user almost certainly wants to keep instead.
    private func countSuspiciousDeletes() -> Int { state.suspiciousDeleteCount }

    /// Per-mode "no results" copy. Helps the user understand whether the
    /// scan ran at all (e.g. audio mode over a folder of photos).
    private var emptyMessage: String {
        switch state.scanMode {
        case .exact:
            return "Doppel scanned the tree and didn't find any exact-match duplicates."
        case .visual:
            return "Doppel didn't find any visually-similar images or videos in this tree."
        case .audio:
            return "Doppel didn't find any similar audio files in this tree."
        }
    }

    /// Top-of-view segmented picker that drives `state.scanMode` and kicks
    /// off a fresh scan when the user changes the mode.
    private var modePicker: some View {
        Picker("Match", selection: Binding(
            get: { state.scanMode },
            set: { newMode in
                guard newMode != state.scanMode, !state.isScanning else { return }
                state.scanMode = newMode
                state.startScan(remote: remote, path: path)
            }
        )) {
            ForEach(DoppelScanMode.allCases, id: \.self) { m in
                Text(m.displayName).tag(m)
            }
        }
        .pickerStyle(.segmented)
        .disabled(state.isScanning || state.isDeleting)
    }

    // MARK: Scan progress

    private var scanProgressView: some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.large)
            Text(state.progress.phase.rawValue)
                .font(.headline)
            VStack(spacing: 4) {
                Text("\(state.progress.filesDiscovered) files · \(ByteCountFormatter.string(fromByteCount: state.progress.bytesDiscovered, countStyle: .file))")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if state.progress.hashTotal > 0 {
                    Text("Hashing \(state.progress.hashedFiles)/\(state.progress.hashTotal)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if !state.progress.currentPath.isEmpty {
                    Text(state.progress.currentPath)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal)
                }
            }
            Button("Cancel", role: .cancel) {
                state.cancelScan()
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Group list

    private var groupList: some View {
        List {
            Section {
                summaryBanner
            }
            Section("Duplicate Groups (\(state.groups.count))") {
                ForEach(state.groups) { group in
                    NavigationLink {
                        DoppelGroupDetailView(
                            groupId: group.id,
                            remote: remote,
                            state: state
                        )
                    } label: {
                        DoppelGroupRow(group: group, remote: remote)
                    }
                }
            }
        }
    }

    private var summaryBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.on.doc")
                .font(.title2)
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(state.groups.count) groups · \(state.groups.reduce(0) { $0 + $1.members.count }) files")
                    .font(.subheadline.weight(.medium))
                Text("\(ByteCountFormatter.string(fromByteCount: state.reclaimableBytes, countStyle: .file)) recoverable")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            if state.isDeleting {
                ProgressView(value: Double(state.deleteProgress.done), total: max(1, Double(state.deleteProgress.total)))
                    .frame(width: 80)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Done") { dismiss() }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button {
                    showingRuleSheet = true
                } label: {
                    Label("Rule Settings", systemImage: "slider.horizontal.3")
                }
                Button {
                    state.reapplyRules()
                } label: {
                    Label("Apply Rules", systemImage: "wand.and.stars")
                }
                .disabled(state.groups.isEmpty)
                Divider()
                // Bulk overrides for the user to take control over the rules.
                Section("Bulk Override") {
                    Button {
                        state.markAllKeep()
                    } label: {
                        Label("Keep All (delete nothing)", systemImage: "checkmark.circle")
                    }
                    Button {
                        state.markNoneKeep()
                    } label: {
                        Label("Keep None (delete everything)", systemImage: "circle")
                    }
                    Button {
                        state.invertKeep()
                    } label: {
                        Label("Invert Selection", systemImage: "arrow.left.arrow.right")
                    }
                }
                .disabled(state.groups.isEmpty)
                Divider()
                Button(role: .destructive) {
                    showingDeleteConfirm = true
                } label: {
                    Label("Delete Non-Kept", systemImage: "trash")
                }
                .disabled(state.groups.isEmpty || state.isDeleting)
                Divider()
                Button {
                    state.startScan(remote: remote, path: path)
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .disabled(state.isScanning)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
    }
}

// MARK: - Group row

struct DoppelGroupRow: View {
    let group: DoppelGroup
    let remote: String

    /// Number of members the watermark heuristic flagged as likely-watermarked.
    /// Drives the orange ⚠ next to the badge.
    private var watermarkedCount: Int {
        group.members.filter { $0.watermark?.isLikelyWatermarked == true }.count
    }

    var body: some View {
        HStack(spacing: 12) {
            // Use the first member as a representative thumbnail for
            // the whole group. All members are exact duplicates so the
            // thumbnail is identical regardless of which we pick.
            if let rep = group.members.first {
                RemoteThumbnailView(
                    remote: remote,
                    path: rep.path,
                    name: rep.name,
                    size: 36,
                    cornerRadius: 4,
                    fileSize: rep.size
                )
            } else {
                Image(systemName: (group.members.first?.mediaType ?? .other).iconName)
                    .font(.title2)
                    .frame(width: 36, height: 36)
                    .foregroundColor(.accentColor)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    matchBadge
                    if watermarkedCount > 0 {
                        // Triggers a confirm-before-delete dialog escalation
                        // and visually flags the row as needing user review.
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                            .font(.caption)
                            .help("Watermark detected on \(watermarkedCount) member(s). Confirm before deleting.")
                    }
                    Text(displayPattern)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                HStack(spacing: 4) {
                    Text("\(group.members.count) copies")
                    Text("·")
                    Text(ByteCountFormatter.string(fromByteCount: group.size, countStyle: .file))
                    Text("·")
                    Text("\(ByteCountFormatter.string(fromByteCount: group.wastedBytes, countStyle: .file)) recoverable")
                        .foregroundColor(.orange)
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    /// Compact pill rendering of the group's match family + a confidence-ish
    /// score derived from the worst-case distance among members. Distance is
    /// converted to a 0..1 "similarity" by linearly mapping against the
    /// match-type's nominal threshold; gives users a rough quality cue
    /// without exposing the raw bit-count.
    private var matchBadge: some View {
        let tag = group.matchType.shortTag
        let color: Color = {
            switch group.matchType {
            case .exact:            return .green
            case .imagePHash:       return .blue
            case .videoFrame:       return .purple
            case .audioFingerprint: return .orange
            }
        }()
        let score: String? = {
            guard group.matchType != .exact else { return nil }
            let worst = group.members.compactMap { $0.distance }.max() ?? 0
            // Soft normaliser: image=10, video=8, audio=80.
            let denom: Double
            switch group.matchType {
            case .imagePHash:       denom = 10
            case .videoFrame:       denom = 8
            case .audioFingerprint: denom = 80
            case .exact:            denom = 1
            }
            let sim = max(0, 1 - Double(worst) / max(1, denom))
            return String(format: "~%.2f", sim)
        }()
        return HStack(spacing: 4) {
            Text(tag)
                .font(.caption2.weight(.bold))
            if let s = score {
                Text(s)
                    .font(.caption2)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.15))
        .foregroundColor(color)
        .clipShape(Capsule())
    }

    /// A short, hopefully informative label representing all members.
    /// If they all share a name, use it; otherwise show the first name + "+N".
    private var displayPattern: String {
        let names = Set(group.members.map { $0.name })
        if names.count == 1 {
            return group.members[0].name
        }
        let first = group.members[0].name
        return "\(first) +" + String(localized: "\(names.count - 1) variants")
    }
}

// MARK: - Group detail

struct DoppelGroupDetailView: View {
    let groupId: DoppelGroup.ID
    let remote: String
    @ObservedObject var state: DoppelViewState

    #if !FILE_PROVIDER_EXTENSION
    @State private var ephemeralPreviewTarget: MediaGalleryTarget? = nil
    #endif

    private var group: DoppelGroup? {
        state.groups.first(where: { $0.id == groupId })
    }

    private func openPreview(_ member: DoppelFile) {
        #if !FILE_PROVIDER_EXTENSION
        let stub = RemoteFile(
            path: member.path,
            name: member.name,
            size: member.size,
            mimeType: "",
            modTime: "",
            isDir: false
        )
        ephemeralPreviewTarget = EphemeralMediaGallery.target(
            forRemote: remote,
            file: stub,
            remoteDisplayName: DeviceIdentifier.shared.removePrefix(from: remote) ?? remote
        )
        #endif
    }

    var body: some View {
        Group {
            if let group {
                VStack(spacing: 0) {
                    // Compact header: hash + size + bulk override actions on
                    // ONE line. The previous List/Section layout left a giant
                    // empty band under "Hash" because the section row had no
                    // content while the hash itself was tiny caption text.
                    headerCard(for: group)
                    Divider()
                    List {
                        ForEach(group.members) { member in
                            DoppelMemberRow(
                                member: member,
                                remote: remote,
                                isKept: member.keep,
                                matchType: group.matchType,
                                onTap: { state.setKeeper(groupId: groupId, memberPath: member.path) },
                                onPreview: { openPreview(member) }
                            )
                        }
                    }
                    #if os(macOS)
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                    #endif
                }
                .navigationTitle("Duplicate Group")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
            } else {
                ContentUnavailableView("Group not found", systemImage: "questionmark.circle")
            }
        }
        #if !FILE_PROVIDER_EXTENSION
        .ephemeralMediaGallerySheet(target: $ephemeralPreviewTarget)
        #endif
    }

    @ViewBuilder
    private func headerCard(for group: DoppelGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(group.hashType)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                    .foregroundColor(.accentColor)
                Text(group.hash)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text("\(group.members.count) copies · \(ByteCountFormatter.string(fromByteCount: group.size, countStyle: .file)) each")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            // Per-group bulk override row.
            HStack(spacing: 6) {
                Text("Override")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Button {
                    state.markAllKeep(in: groupId)
                } label: {
                    Label("Keep All", systemImage: "checkmark.circle")
                }
                Button {
                    state.markNoneKeep(in: groupId)
                } label: {
                    Label("Keep None", systemImage: "circle")
                }
                Button {
                    state.invertKeep(in: groupId)
                } label: {
                    Label("Invert", systemImage: "arrow.left.arrow.right")
                }
                Spacer()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(12)
    }
}

struct DoppelMemberRow: View {
    let member: DoppelFile
    let remote: String
    let isKept: Bool
    let matchType: DoppelMatchType
    let onTap: () -> Void
    let onPreview: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            // Keeper toggle (tap = make this the keeper)
            Button(action: onTap) {
                Image(systemName: isKept ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isKept ? .green : .secondary)
                    .font(.title3)
            }
            .buttonStyle(.plain)
            // Thumbnail — tap to preview in media gallery (matches Space Inspector).
            Button(action: onPreview) {
                RemoteThumbnailView(
                    remote: remote,
                    path: member.path,
                    name: member.name,
                    size: 36,
                    cornerRadius: 4,
                    fileSize: member.size
                )
            }
            .buttonStyle(.plain)
            .help("Open in Media Gallery")
            // Rest of row toggles the keeper too — large hit target.
            Button(action: onTap) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(member.name)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let wm = member.watermark, wm.isLikelyWatermarked {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                                .font(.caption2)
                                .help(wm.reason ?? "Likely watermarked")
                        }
                        Spacer()
                        Text(isKept ? "KEEP" : "Delete")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(isKept ? Color.green.opacity(0.15) : Color.red.opacity(0.12))
                            .foregroundColor(isKept ? .green : .red)
                            .clipShape(Capsule())
                    }
                    Text(member.path)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    // Inline metadata strip: every field that a rule can
                    // sort on. When a value is missing (no probe run, or
                    // probe failed) we omit that segment so the row stays
                    // tight rather than littered with em-dashes.
                    inlineMetadata
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    /// Render the row's metadata strip with bullet separators only between
    /// segments that actually have a value, so missing fields don't leave
    /// double-bullets behind.
    @ViewBuilder
    private var inlineMetadata: some View {
        let segments = metadataSegments
        HStack(spacing: 6) {
            ForEach(Array(segments.enumerated()), id: \.offset) { idx, seg in
                if idx > 0 { Text("·") }
                Text(seg)
            }
            if let d = member.distance, matchType != .exact {
                if !segments.isEmpty { Text("·") }
                Text("Δ \(d)")
                    .foregroundColor(isKept ? .secondary : (d == 0 ? .green : .blue))
            }
        }
    }

    /// Build the ordered list of inline labels: size, mod date, resolution,
    /// duration, codec, bitrate, audio-presence. Each is omitted when the
    /// underlying value isn't available.
    var metadataSegments: [String] {
        var out: [String] = []
        out.append(ByteCountFormatter.string(fromByteCount: member.size, countStyle: .file))
        if let mt = member.modTime {
            out.append(Self.shortDateFormatter.string(from: mt))
        }
        if let info = member.mediaInfo {
            if info.pixelArea > 0 {
                out.append("\(info.width)×\(info.height)")
            }
            if let secs = info.durationSeconds, secs.isFinite, secs > 0 {
                out.append(Self.formatDuration(secs))
            }
            if info.codec != .unknown {
                out.append(info.codec.rawValue.uppercased())
            }
            if let bps = info.bitrateBitsPerSecond, bps > 0 {
                out.append(Self.formatBitrate(bps))
            }
            if let audible = info.hasAudibleAudio {
                out.append(audible ? "🔊 Sound" : "🔇 Silent")
            }
        }
        return out
    }

    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .none
        return f
    }()

    static func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    static func formatBitrate(_ bps: Int) -> String {
        let kbps = Double(bps) / 1_000
        if kbps >= 1_000 {
            return String(format: "%.1f Mbps", kbps / 1_000)
        }
        return "\(Int(kbps.rounded())) kbps"
    }
}

// MARK: - Rules sheet

struct DoppelRulesSheet: View {
    @Binding var ruleSet: DoppelRuleSet
    let onSave: (DoppelRuleSet) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: DoppelRuleSet

    init(ruleSet: Binding<DoppelRuleSet>, onSave: @escaping (DoppelRuleSet) -> Void) {
        _ruleSet = ruleSet
        _draft = State(initialValue: ruleSet.wrappedValue)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Rules are applied in order. Each rule narrows the candidate \"keeper\" within a duplicate group; ties move on to the next rule.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Section("Rules") {
                    ForEach($draft.rules) { $rule in
                        DoppelRuleRow(rule: $rule)
                    }
                    .onMove { draft.rules.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { draft.rules.remove(atOffsets: $0) }
                    Button {
                        draft.rules.append(DoppelRule(factor: .size, order: .preferLarger))
                    } label: {
                        Label("Add Rule", systemImage: "plus.circle")
                    }
                }
                Section {
                    Button {
                        draft = DoppelRuleSet()
                    } label: {
                        Label("Reset to Defaults", systemImage: "arrow.counterclockwise")
                    }
                }
            }
            .navigationTitle("Doppel Rules")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        ruleSet = draft
                        onSave(draft)
                        dismiss()
                    }
                }
                #if os(iOS)
                ToolbarItem(placement: .navigationBarLeading) {
                    EditButton()
                }
                #endif
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 600, minHeight: 480, idealHeight: 600)
        #endif
    }
}

struct DoppelRuleRow: View {
    @Binding var rule: DoppelRule

    /// User-selectable factors. The deprecated `.format` is intentionally
    /// hidden — `.extensionPriority` does the same job with a meaningful
    /// preference list. Existing saved rules with `.format` still decode
    /// fine; they just behave as a no-op tie.
    private static let visibleFactors: [DoppelRule.Factor] =
        DoppelRule.Factor.allCases.filter { $0 != .format }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Factor", selection: $rule.factor) {
                ForEach(Self.visibleFactors, id: \.self) { f in
                    HStack {
                        Text(f.displayName)
                        if f.requiresMediaProbe {
                            Text("(media)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    .tag(f)
                }
            }
            .onChange(of: rule.factor) { _, newFactor in
                let valid = DoppelRule.Order.valid(for: newFactor)
                if !valid.contains(rule.order), let first = valid.first {
                    rule.order = first
                }
            }

            Picker("Order", selection: $rule.order) {
                ForEach(DoppelRule.Order.valid(for: rule.factor), id: \.self) { o in
                    Text(o.displayName(for: rule.factor)).tag(o)
                }
            }

            // Factor-specific help text — single line, secondary, so the user
            // doesn't have to guess what each rule actually does.
            Text(rule.factor.helpText)
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if rule.factor == .extensionPriority {
                Text("Lowest-index extension wins (e.g. heic > jpg > png).")
                    .font(.caption2).foregroundColor(.secondary)
                TextField(
                    "heic, jpg, png",
                    text: Binding(
                        get: { rule.preferredExtensions.joined(separator: ", ") },
                        set: { newValue in
                            rule.preferredExtensions = newValue
                                .split(separator: ",")
                                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                                .filter { !$0.isEmpty }
                        }
                    )
                )
                .font(.caption)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .autocapitalization(.none)
                .disableAutocorrection(true)
                #endif
            }

            // Codec rule with preferByList: multi-select dropdown of known
            // codecs instead of an opaque text field. Anything not in the
            // selected list gets a sentinel rank and loses the tie.
            if rule.factor == .codec && rule.order == .preferByList {
                Text("Codecs in priority order — earlier wins. Anything not listed loses.")
                    .font(.caption2).foregroundColor(.secondary)
                CodecPriorityPicker(selected: Binding(
                    get: { rule.preferredExtensions },
                    set: { rule.preferredExtensions = $0 }
                ))
            }

            if rule.factor.requiresMediaProbe {
                Text("Only applies to files the scanner probed (visual or audio scan modes). Other files tie on this factor.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Compact multi-select for codec preference order. Tap a codec to add it to
/// the priority list; tap again to remove. The order chip strip shows the
/// current preference ranking, lowest-index = highest priority.
struct CodecPriorityPicker: View {
    @Binding var selected: [String]

    private let allCodecs: [String] = [
        "av1", "h265", "h264", "vp9", "vp8", "mpeg4", "mpeg2",
        "flac", "alac", "wav", "opus", "aac", "mp3", "wma"
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !selected.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(selected.enumerated()), id: \.offset) { idx, codec in
                            HStack(spacing: 4) {
                                Text("\(idx + 1).")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.secondary)
                                Text(codec)
                                    .font(.caption.weight(.medium))
                                Button {
                                    selected.removeAll { $0 == codec }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.15))
                            .cornerRadius(8)
                        }
                    }
                }
            }
            FlowLayout(spacing: 4) {
                ForEach(allCodecs, id: \.self) { codec in
                    let isSelected = selected.contains(codec)
                    Button {
                        if isSelected {
                            selected.removeAll { $0 == codec }
                        } else {
                            selected.append(codec)
                        }
                    } label: {
                        Text(codec)
                            .font(.caption2)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(isSelected ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.1))
                            .foregroundColor(isSelected ? .accentColor : .primary)
                            .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

/// Minimal flow-layout shim — wraps children to next row when full.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for sub in subviews {
            let s = sub.sizeThatFits(.unspecified)
            if x + s.width > maxWidth {
                x = 0; y += rowHeight + spacing; rowHeight = 0
            }
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : x, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x: CGFloat = bounds.minX, y: CGFloat = bounds.minY, rowHeight: CGFloat = 0
        for sub in subviews {
            let s = sub.sizeThatFits(.unspecified)
            if x + s.width > bounds.maxX {
                x = bounds.minX; y += rowHeight + spacing; rowHeight = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowHeight = max(rowHeight, s.height)
        }
    }
}
