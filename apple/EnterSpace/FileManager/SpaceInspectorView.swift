//
//  SpaceInspectorView.swift
//  Enter Space
//
//  ncdu-style remote space inspector: recursively scans a remote subtree,
//  presents directories sorted by cumulative size, supports multi-select
//  delete with progress.
//

import SwiftUI
import Combine
import QuickLook
import os.log

private let siLogger = os.Logger(subsystem: "com.blainemiller.ReSpace", category: "SpaceInspector")

// MARK: - Model

/// A single tree node (file or directory) discovered by the scanner.
/// Reference type so children mutate in place during scan; UI re-renders are
/// driven by SpaceScanner's @Published version counter rather than per-node
/// observation, to keep cost low for trees with thousands of nodes.
final class SpaceNode {
    enum ScanState {
        case pending
        case scanning
        case done
        case failed
    }

    let path: String          // remote-relative path, e.g. "Photos/2024"
    let name: String          // last component, e.g. "2024"
    let isDirectory: Bool
    var selfBytes: Int64      // file size (0 for directories)
    var cumulativeBytes: Int64
    var children: [SpaceNode]
    var scanState: ScanState
    weak var parent: SpaceNode?

    init(path: String,
         name: String,
         isDirectory: Bool,
         selfBytes: Int64 = 0,
         parent: SpaceNode? = nil) {
        self.path = path
        self.name = name
        self.isDirectory = isDirectory
        self.selfBytes = selfBytes
        self.cumulativeBytes = selfBytes
        self.children = []
        self.scanState = isDirectory ? .pending : .done
        self.parent = parent
    }
}

// MARK: - Scanner

/// Tier-parallel recursive scanner. Listings happen on a background queue;
/// tree mutations are funneled to the main actor so SwiftUI sees a consistent
/// view. Emits coarse-grained @Published version bumps (debounced) instead of
/// per-file objectWillChange to avoid thrashing.
@MainActor
final class SpaceScanner: ObservableObject {
    let remote: String
    let rootPath: String                 // remote-relative root, e.g. "" or "Documents"
    let root: SpaceNode

    @Published private(set) var version: Int = 0
    @Published private(set) var isScanning: Bool = false
    @Published private(set) var directoriesScanned: Int = 0
    @Published private(set) var filesDiscovered: Int = 0
    @Published private(set) var lastError: String?

    private var scanTask: Task<Void, Never>?
    private var pendingBumpScheduled: Bool = false

    init(remote: String, rootPath: String) {
        self.remote = remote
        self.rootPath = SpaceScanner.normalizedPath(rootPath)
        let displayName: String
        if self.rootPath.isEmpty {
            // Strip the device-id prefix so the root node shows the user-facing name.
            displayName = DeviceIdentifier.shared.removePrefix(from: remote) ?? remote
        } else {
            displayName = (self.rootPath as NSString).lastPathComponent
        }
        self.root = SpaceNode(path: self.rootPath,
                              name: displayName,
                              isDirectory: true)
    }

    // Strip leading and trailing slashes; rclone's listFiles treats "" as remote root.
    static func normalizedPath(_ raw: String) -> String {
        var p = raw
        while p.hasPrefix("/") { p.removeFirst() }
        while p.hasSuffix("/") { p.removeLast() }
        return p
    }

    func start() {
        guard scanTask == nil else { return }
        isScanning = true
        lastError = nil
        directoriesScanned = 0
        filesDiscovered = 0
        let remote = self.remote
        let root = self.root
        scanTask = Task.detached(priority: .background) { [weak self] in
            await self?.scanTree(root: root, remote: remote)
            // Inner closure needs its own [weak self] capture; otherwise
            // Swift 6 flags "reference to captured var 'self' in
            // concurrently-executing code" because MainActor.run takes a
            // sendable closure that re-captures the outer optional self.
            await MainActor.run { [weak self] in
                self?.isScanning = false
                self?.bumpNow()
            }
        }
    }

    func cancel() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
    }

    deinit {
        scanTask?.cancel()
    }

    /// Tier-parallel walk — at each tier list every directory concurrently,
    /// then expand to the next tier. Mirrors VirtualFolderView.listBackupContentsAsync.
    private nonisolated func scanTree(root: SpaceNode, remote: String) async {
        await MainActor.run {
            root.scanState = .scanning
        }

        var currentTier: [SpaceNode] = [root]

        while !currentTier.isEmpty {
            if Task.isCancelled { return }

            let nodesInTier = currentTier
            let listings: [(SpaceNode, [DirectRemoteFile]?)] = await withTaskGroup(of: (SpaceNode, [DirectRemoteFile]?).self) { group in
                for node in nodesInTier {
                    group.addTask {
                        let files = await Self.listFilesAsync(remote: remote, path: node.path)
                        return (node, files)
                    }
                }
                var collected: [(SpaceNode, [DirectRemoteFile]?)] = []
                for await result in group { collected.append(result) }
                return collected
            }

            if Task.isCancelled { return }

            // Apply listings on main actor in one batch per tier.
            let nextTier: [SpaceNode] = await MainActor.run {
                var next: [SpaceNode] = []
                var newDirs = 0
                var newFiles = 0
                for (node, filesOpt) in listings {
                    guard let files = filesOpt else {
                        node.scanState = .failed
                        continue
                    }
                    var children: [SpaceNode] = []
                    children.reserveCapacity(files.count)
                    for f in files {
                        let childPath: String
                        if node.path.isEmpty {
                            childPath = f.name
                        } else {
                            childPath = "\(node.path)/\(f.name)"
                        }
                        let child = SpaceNode(path: childPath,
                                              name: f.name,
                                              isDirectory: f.isDirectory,
                                              selfBytes: f.isDirectory ? 0 : f.size,
                                              parent: node)
                        children.append(child)
                        if f.isDirectory {
                            next.append(child)
                            child.scanState = .scanning
                        } else {
                            // roll up file size immediately
                            self.addBytes(f.size, to: node)
                            newFiles += 1
                        }
                    }
                    node.children = children
                    if node.scanState != .failed && !node.children.contains(where: { $0.isDirectory }) {
                        node.scanState = .done
                    }
                    newDirs += 1
                }
                self.directoriesScanned += newDirs
                self.filesDiscovered += newFiles
                self.scheduleBump()
                return next
            }

            currentTier = nextTier
        }

        // Mark all remaining directories done (any with .scanning still set).
        await MainActor.run {
            self.markAllDone(node: root)
            self.bumpNow()
        }
    }

    private func markAllDone(node: SpaceNode) {
        if node.isDirectory {
            if node.scanState == .scanning || node.scanState == .pending {
                node.scanState = .done
            }
            for c in node.children where c.isDirectory {
                markAllDone(node: c)
            }
        }
    }

    /// Roll the given byte count up the parent chain.
    private func addBytes(_ bytes: Int64, to node: SpaceNode) {
        var cur: SpaceNode? = node
        while let n = cur {
            n.cumulativeBytes &+= bytes
            cur = n.parent
        }
    }

    /// Subtract bytes (after deletion) up the parent chain.
    private func subtractBytes(_ bytes: Int64, from node: SpaceNode) {
        var cur: SpaceNode? = node
        while let n = cur {
            n.cumulativeBytes = max(0, n.cumulativeBytes - bytes)
            cur = n.parent
        }
    }

    /// Remove a leaf node from its parent's children and roll back its bytes.
    func removeNode(_ node: SpaceNode) {
        guard let parent = node.parent else { return }
        if let idx = parent.children.firstIndex(where: { $0 === node }) {
            parent.children.remove(at: idx)
            subtractBytes(node.cumulativeBytes, from: parent)
            bumpNow()
        }
    }

    private func scheduleBump() {
        guard !pendingBumpScheduled else { return }
        pendingBumpScheduled = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000) // 120ms coalescing
            self.pendingBumpScheduled = false
            self.version &+= 1
        }
    }

    private func bumpNow() {
        version &+= 1
    }

    private nonisolated static func listFilesAsync(remote: String, path: String) async -> [DirectRemoteFile]? {
        await withCheckedContinuation { continuation in
            DirectRcloneInterface.shared.listFiles(remote: remote, path: path) { result in
                switch result {
                case .success(let files):
                    continuation.resume(returning: files)
                case .failure(let err):
                    siLogger.error("[SpaceInspector] list failed for \(LogRedaction.text(remote), privacy: .public):\(LogRedaction.name(path), privacy: .public) — \(LogRedaction.text(err.localizedDescription), privacy: .public)")
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

// MARK: - Selection store

/// Path-keyed selection so toggling sticks across navigation.
@MainActor
final class SpaceSelectionStore: ObservableObject {
    /// path -> bytes (so footer total survives pruning of deleted nodes)
    @Published private(set) var selected: [String: Int64] = [:]

    /// Number of "leaf" selections — items with no ancestor also in the set.
    /// Counting all entries would double-count children of selected folders
    /// (the recursive selection stamps every descendant individually so we
    /// can support partial unchecking).
    var count: Int { topLevelSelections.count }

    /// Sum of bytes from leaf selections only — child entries inside a
    /// selected folder are skipped because the folder's cumulativeBytes
    /// already covers them.
    var totalBytes: Int64 {
        topLevelSelections.values.reduce(0, +)
    }

    /// Returns the subset of `selected` whose paths have NO ancestor also in
    /// `selected`. These are the entries that actually drive batch delete and
    /// the footer total — children of an already-selected folder are
    /// suppressed because the parent purge will sweep them.
    ///
    /// Implementation: for each path, look its ancestors up in the set —
    /// O(N × depth). A sorted walk that only remembers the last top-level
    /// prefix is NOT enough: "Photos 2024" sorts between "Photos" and
    /// "Photos/a.jpg" (space < "/"), which made a selected folder's children
    /// reappear as separate top-level deletes and inflated the footer total.
    var topLevelSelections: [String: Int64] {
        guard !selected.isEmpty else { return [:] }
        var result: [String: Int64] = [:]
        for (path, bytes) in selected {
            var ancestor = path
            var covered = false
            while let slash = ancestor.lastIndex(of: "/") {
                ancestor = String(ancestor[..<slash])
                if selected[ancestor] != nil { covered = true; break }
            }
            if !covered { result[path] = bytes }
        }
        return result
    }

    func isSelected(_ node: SpaceNode) -> Bool {
        selected[node.path] != nil
    }

    /// Recursive toggle:
    ///   - Selecting a folder selects every file/folder underneath it.
    ///   - Deselecting a file/folder also deselects every ancestor folder, so
    ///     the user can carve out one keep-this-file inside an otherwise
    ///     fully-selected folder without the parent silently lying about
    ///     covering the whole subtree.
    func toggle(_ node: SpaceNode) {
        if isSelected(node) {
            // Deselect node + all descendants + walk parents.
            deselectRecursively(node)
            cascadeUncheckAncestors(from: node)
        } else {
            // Select node + all descendants.
            selectRecursively(node)
            // After selecting, if every sibling is now selected too, the
            // parent should reflect that. We don't auto-check parents though
            // because the parent's `cumulativeBytes` covers ALL descendants;
            // selecting it implicitly selects every descendant. Leaving the
            // parent unchecked when only some children are checked is the
            // honest UI state.
        }
    }

    private func selectRecursively(_ node: SpaceNode) {
        selected[node.path] = node.isDirectory ? node.cumulativeBytes : node.selfBytes
        if node.isDirectory {
            // For directories, also stamp every descendant individually so the
            // user can later uncheck a single nested item. Without per-node
            // entries the cascade-up wouldn't know what to uncheck.
            for child in node.children {
                selectRecursively(child)
            }
        }
    }

    private func deselectRecursively(_ node: SpaceNode) {
        selected.removeValue(forKey: node.path)
        if node.isDirectory {
            for child in node.children {
                deselectRecursively(child)
            }
        }
    }

    /// Walk up from `node` to the root, dropping any ancestor that's currently
    /// in the selection set. Mirrors the "uncheck a child uncheck the parent"
    /// behavior the user expects so a nested keep-this-file actually preserves
    /// the file from a bulk delete of an enclosing folder.
    private func cascadeUncheckAncestors(from node: SpaceNode) {
        var current = node.parent
        while let p = current {
            selected.removeValue(forKey: p.path)
            current = p.parent
        }
    }

    func clear() {
        selected.removeAll()
    }

    func deselect(path: String) {
        selected.removeValue(forKey: path)
    }
}

// MARK: - Formatting

private enum SpaceFormat {
    static func bytes(_ b: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }
}

// MARK: - View

struct SpaceInspectorView: View {
    let remote: String
    let initialPath: String
    @Binding var isPresented: Bool

    @StateObject private var scanner: SpaceScanner
    @StateObject private var selection = SpaceSelectionStore()

    /// User-facing remote name with the device-identifier prefix stripped.
    /// Use this anywhere we surface "remote" in titles, breadcrumbs, dialogs.
    private var remoteDisplayName: String {
        DeviceIdentifier.shared.removePrefix(from: remote) ?? remote
    }

    @State private var navigationStack: [String] = []   // stack of paths for breadcrumb (path within scan root)
    @State private var multiSelectMode = false
    @State private var showingDeleteConfirm = false
    @State private var showingDeleteProgress = false
    @State private var deleteCurrent: Int = 0
    @State private var deleteTotal: Int = 0
    @State private var deleteCurrentName: String = ""
    @State private var deleteCancelled = false
    @State private var deleteErrors: [String] = []
    @State private var previewURL: URL?
    // MediaGalleryTarget lives in MediaGalleryIntegration.swift, which
    // pulls in MediaStream + the full media-viewer surface. The
    // FileProvider extension target (FILE_PROVIDER_EXTENSION) doesn't
    // include those files, so this state and its sheet/usage need to be
    // gated on the same flag — otherwise the extension's swift module
    // emit fails with "cannot find type 'MediaGalleryTarget' in scope".
    #if !FILE_PROVIDER_EXTENSION
    @State private var ephemeralPreviewTarget: MediaGalleryTarget?
    @State private var showingSWFWebView = false
    @State private var swfPreviewURL: String? = nil
    #endif
    @State private var showingMultiSessionEditor = false
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    init(remote: String, initialPath: String, isPresented: Binding<Bool>) {
        self.remote = remote
        self.initialPath = initialPath
        self._isPresented = isPresented
        _scanner = StateObject(wrappedValue: SpaceScanner(remote: remote, rootPath: initialPath))
    }

    private var currentNode: SpaceNode {
        var node = scanner.root
        for segment in navigationStack {
            if let next = node.children.first(where: { $0.name == segment && $0.isDirectory }) {
                node = next
            } else {
                break
            }
        }
        return node
    }

    @State private var sortedChildrenCache: [SpaceNode] = []
    @State private var sortedChildrenCachePath: String = "__uninit__"
    @State private var sortedChildrenCacheVersion: Int = -1

    private var sortedChildren: [SpaceNode] {
        // Cache the sorted result keyed by (currentNode.path, scanner.version)
        // so SwiftUI re-renders during scrolling don't trigger an O(N log N)
        // sort on every frame. The previous implementation sorted 10K+ child
        // arrays per frame while a scan was in flight.
        let path = currentNode.path
        let version = scanner.version
        if sortedChildrenCachePath == path
            && sortedChildrenCacheVersion == version
            && !sortedChildrenCache.isEmpty {
            return sortedChildrenCache
        }
        let sorted = currentNode.children.sorted { $0.cumulativeBytes > $1.cumulativeBytes }
        // Cache in a Task so we don't mutate State during view body evaluation.
        Task { @MainActor in
            self.sortedChildrenCache = sorted
            self.sortedChildrenCachePath = path
            self.sortedChildrenCacheVersion = version
        }
        return sorted
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                breadcrumbBar
                Divider()
                listView
                if multiSelectMode || selection.count > 0 {
                    Divider()
                    selectionFooter
                }
            }
            .navigationTitle(currentNode.name.isEmpty ? remoteDisplayName : currentNode.name)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        scanner.cancel()
                        isPresented = false
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        multiSelectMode.toggle()
                        if !multiSelectMode { selection.clear() }
                    } label: {
                        Label(multiSelectMode ? "Cancel" : "Select",
                              systemImage: multiSelectMode ? "xmark.circle" : "checkmark.circle")
                    }
                }
            }
            .onAppear {
                scanner.start()
            }
            .onDisappear {
                scanner.cancel()
            }
            .alert("Delete \(selection.count) item\(selection.count == 1 ? "" : "s")?",
                   isPresented: $showingDeleteConfirm) {
                Button("Cancel", role: .cancel) { }
                Button("Delete", role: .destructive) { performBatchDelete() }
            } message: {
                Text("This will permanently delete \(SpaceFormat.bytes(selection.totalBytes)) from \(remoteDisplayName).")
            }
            .sheet(isPresented: $showingDeleteProgress) {
                deleteProgressSheet
                    .interactiveDismissDisabled(true)
            }
            .sensitiveGatedQuickLook($previewURL)
            #if !FILE_PROVIDER_EXTENSION
            .ephemeralMediaGallerySheet(target: $ephemeralPreviewTarget)
            #endif
            #if os(iOS) && !FILE_PROVIDER_EXTENSION
            .fullScreenCover(isPresented: $showingSWFWebView) {
                if let urlString = swfPreviewURL, let url = URL(string: urlString) {
                    WebView(
                        url: url,
                        savedURL: urlString,
                        onDismiss: {
                            showingSWFWebView = false
                            swfPreviewURL = nil
                        },
                        onURLChange: { newURL in
                            swfPreviewURL = newURL
                        }
                    )
                }
            }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 760, idealWidth: 900, minHeight: 560, idealHeight: 720)
        #endif
    }

    // MARK: - Subviews

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                Button {
                    navigationStack.removeAll()
                } label: {
                    Label(scanner.root.name.isEmpty ? remoteDisplayName : scanner.root.name,
                          systemImage: "house")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.plain)
                ForEach(Array(navigationStack.enumerated()), id: \.offset) { idx, segment in
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                    Button {
                        navigationStack = Array(navigationStack.prefix(idx + 1))
                    } label: {
                        Text(segment).lineLimit(1)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                statusChip
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private var statusChip: some View {
        HStack(spacing: 6) {
            if scanner.isScanning {
                ProgressView().controlSize(.small)
                Text("Scanning… \(scanner.directoriesScanned) dirs, \(scanner.filesDiscovered) files")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("\(SpaceFormat.bytes(scanner.root.cumulativeBytes)) total")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.trailing, 8)
    }

    private var listView: some View {
        let kids = sortedChildren
        let parentTotal = max(currentNode.cumulativeBytes, 1)
        return List {
            if kids.isEmpty {
                if currentNode.scanState == .scanning {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Scanning…").foregroundStyle(.secondary)
                    }
                } else if currentNode.scanState == .failed {
                    Label("Failed to list this directory", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                } else {
                    Text("Empty").foregroundStyle(.secondary)
                }
            } else {
                ForEach(kids, id: \.path) { child in
                    HStack(spacing: 8) {
                        // Dedicated checkbox column when in multi-select mode.
                        // Centered vertically with the row content, large hit
                        // target, obviously-a-checkbox visual. Tapping the
                        // checkbox toggles selection; tapping the rest of the
                        // row still navigates / previews — so the user can
                        // pick a folder AND drill into it.
                        if multiSelectMode {
                            Button {
                                selection.toggle(child)
                            } label: {
                                Image(systemName: selection.isSelected(child)
                                      ? "checkmark.circle.fill"
                                      : "circle")
                                    .font(.title3)
                                    .foregroundStyle(selection.isSelected(child)
                                                     ? Color.accentColor
                                                     : Color.secondary)
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }

                        SpaceRowView(node: child,
                                     remote: remote,
                                     parentTotal: parentTotal,
                                     multiSelect: multiSelectMode,
                                     isSelected: multiSelectMode && selection.isSelected(child))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                handleTap(child)
                            }
                            .onLongPressGesture(minimumDuration: 0.4) {
                                if !multiSelectMode { multiSelectMode = true }
                                selection.toggle(child)
                            }
                    }
                    #if os(iOS)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            selection.toggle(child)
                            if selection.isSelected(child) {
                                showingDeleteConfirm = true
                            }
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    #endif
                }
            }
        }
        .listStyle(.plain)
    }

    private var selectionFooter: some View {
        HStack {
            Text("\(selection.count) selected • \(SpaceFormat.bytes(selection.totalBytes))")
                .font(.callout)
            Spacer()
            Button {
                selection.clear()
            } label: {
                Text("Clear")
            }
            .disabled(selection.count == 0)
            Button {
                showingDeleteConfirm = true
            } label: {
                Label("Delete", systemImage: "trash")
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(selection.count == 0 ? Color.gray : Color.red)
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)
            .disabled(selection.count == 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var deleteProgressSheet: some View {
        VStack(spacing: 16) {
            Text(deleteCancelled ? "Cancelling…" : "Deleting items")
                .font(.headline)
            ProgressView(value: Double(deleteCurrent), total: Double(max(deleteTotal, 1)))
            Text("\(deleteCurrent) of \(deleteTotal)")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if !deleteCurrentName.isEmpty {
                Text(deleteCurrentName)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
            }
            if deleteCurrent >= deleteTotal {
                if !deleteErrors.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(deleteErrors, id: \.self) { msg in
                                Text(msg).font(.caption).foregroundStyle(.red)
                            }
                        }
                    }
                    .frame(maxHeight: 120)
                }
                Button("Done") {
                    showingDeleteProgress = false
                    deleteErrors = []
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("Cancel", role: .cancel) {
                    deleteCancelled = true
                }
            }
        }
        .padding(24)
        .frame(minWidth: 320)
    }

    // MARK: - Interaction

    /// Tap on the row body always navigates (folders) or previews (files).
    /// Selection toggle is handled by the checkbox column when in multi-select
    /// mode, so the user can pick something AND drill into a folder. Long-press
    /// on the row body also toggles selection (Finder pattern).
    private func handleTap(_ node: SpaceNode) {
        if node.isDirectory {
            navigationStack.append(node.name)
            return
        }
        let ext = (node.name as NSString).pathExtension.lowercased()

        // HTML → in-app browser via rclone HTTP (same flow as RemoteFilesView).
        if Self.htmlExts.contains(ext) {
            openHTMLInBrowser(node)
            return
        }

        // Code / text source → code editor.
        if Self.codeExts.contains(ext) {
            #if !FILE_PROVIDER_EXTENSION
            let target = CodeEditorTarget.remoteOrMirror(name: remote, path: node.path)
            CodeEditorSessionManager.shared.open(target)
            #if os(macOS)
            openWindow(id: "text-editor-window")
            #else
            showingMultiSessionEditor = true
            #endif
            #endif
            return
        }

        // Native media (image / video / audio) → ephemeral gallery.
        if Self.galleryExts.contains(ext) {
            let stub = RemoteFile(
                path: node.path,
                name: (node.path as NSString).lastPathComponent,
                size: node.selfBytes,
                mimeType: "",
                modTime: "",
                isDir: false
            )
            #if !FILE_PROVIDER_EXTENSION
            ephemeralPreviewTarget = EphemeralMediaGallery.target(
                forRemote: remote,
                file: stub,
                remoteDisplayName: remoteDisplayName,
                sortOrderRaw: nil,
                sortAscending: nil,
                decodeBase64Names: false
            )
            #endif
            return
        }

        // SWF → Ruffle in-app browser (same flow as RemoteFilesView).
        if ext == "swf" {
            openSWFPreview(node)
            return
        }

        // Anything else → QuickLook. Download the file to a temp URL first
        // so QuickLook has bytes to render. Failures fall back to the
        // previous "logged + ignored" behaviour.
        Task { await openWithQuickLook(node) }
    }

    @MainActor
    private func openWithQuickLook(_ node: SpaceNode) async {
        // RemoteFilePreviewController is host-app only — the FileProvider
        // extension target doesn't link it. Stub on that target so the
        // view still compiles; QuickLook from inside the extension isn't
        // a use case anyway.
        #if !FILE_PROVIDER_EXTENSION
        let stub = RemoteFile(
            path: node.path,
            name: (node.path as NSString).lastPathComponent,
            size: node.selfBytes,
            mimeType: "",
            modTime: "",
            isDir: false
        )
        do {
            let controller = RemoteFilePreviewController()
            controller.setup(files: [stub], remote: remote)
            let url = try await controller.downloadFile(at: 0)
            previewURL = url
        } catch {
            siLogger.info("[SpaceInspector] QuickLook download failed for \(LogRedaction.name(node.path), privacy: .public): \(LogRedaction.text(error.localizedDescription), privacy: .public)")
        }
        #else
        _ = node
        #endif
    }

    private func openHTMLInBrowser(_ node: SpaceNode) {
        // InAppBrowserWindowManager only exists on macOS host app —
        // the FileProvider extension target (FILE_PROVIDER_EXTENSION)
        // even on macOS doesn't include the WebKit-window plumbing.
        #if os(macOS) && !FILE_PROVIDER_EXTENSION
        Task {
            let rcUrl = await Rclone.getInstance().getRcUrl()
            var rel = node.path.hasPrefix("/") ? String(node.path.dropFirst()) : node.path
            if rel.isEmpty { rel = "" }
            guard var components = URLComponents(url: rcUrl, resolvingAgainstBaseURL: false) else { return }
            let encodedPath = rel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? rel
            let encodedRemote = remote.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remote
            components.percentEncodedPath = "/%5B\(encodedRemote):%5D/\(encodedPath)"
            guard let browserURL = components.url else { return }
            await MainActor.run {
                InAppBrowserWindowManager.shared.open(url: browserURL, title: node.name)
            }
        }
        #else
        _ = node
        #endif
    }

    private func openSWFPreview(_ node: SpaceNode) {
        // SWFPreviewHelper and InAppBrowserWindowManager are host-app only.
        #if !FILE_PROVIDER_EXTENSION
        Task {
            guard let playerURL = await SWFPreviewHelper.playerURL(remote: remote, filePath: node.path) else {
                siLogger.info("[SpaceInspector] SWF: Ruffle player setup failed for \(LogRedaction.name(node.path), privacy: .public)")
                return
            }
            await MainActor.run {
                #if os(macOS)
                InAppBrowserWindowManager.shared.open(url: playerURL, title: node.name)
                #elseif os(iOS)
                swfPreviewURL = playerURL.absoluteString
                showingSWFWebView = true
                #endif
            }
        }
        #else
        _ = node
        #endif
    }

    /// Image / video / audio extensions handled by the ephemeral gallery.
    private static let galleryExts: Set<String> = [
        // Standard / common images
        "jpg","jpeg","jfif","jfi","jpe","png","gif","heic","heif","heics","webp","tif","tiff","bmp","avif",
        // Extended image formats (ImageIO native)
        "jp2","j2k","jpf","jpx","j2c","jpm","jxl",
        "exr","hdr","rgbe","tga","psd",
        "pbm","pgm","ppm","pnm",
        "icns","pct","pict","sgi",
        // Video
        "mp4","mov","m4v","avi","mkv","webm","qt","dv","mpeg","mpg","wmv","flv","3gp","3g2",
        // Audio
        "mp3","wav","aac","m4a","flac","ogg","aiff","aif","alac","caf","opus","wma",
        "ac3","eac3","ec3","m4r","amr","au","snd","adts"
    ]
    /// HTML routes to the in-app browser.
    private static let htmlExts: Set<String> = ["html","htm"]
    /// Source-ish files route to the code editor.
    private static let codeExts: Set<String> = [
        "txt","md","markdown","rtf",
        "swift","js","jsx","ts","tsx","mjs","cjs",
        "py","rb","go","rs","java","kt","kts","scala","groovy",
        "c","h","cpp","hpp","cc","cxx","m","mm",
        "json","yaml","yml","toml","xml","plist","ini","conf","config","cfg",
        "html","htm","css","scss","sass","less",
        "sh","bash","zsh","fish","ps1","bat","cmd",
        "sql","graphql","gql",
        "lua","perl","pl","r","jl","ex","exs","erl",
        "dockerfile","makefile","cmakelists","gitignore","gitattributes","editorconfig"
    ]

    // MARK: - Delete

    private func performBatchDelete() {
        // Use TOP-LEVEL selections only — when a folder is selected the store
        // also stamps every descendant (so the user can later un-check one),
        // but we shouldn't issue a separate delete for each descendant since
        // the folder's recursive purge covers them. topLevelSelections
        // suppresses any entry whose ancestor is also in the set.
        let snapshot = selection.topLevelSelections.keys.sorted { $0.count > $1.count }
        guard !snapshot.isEmpty else { return }

        let nodes: [(path: String, isDir: Bool, node: SpaceNode?)] = snapshot.map { p in
            let n = findNode(byPath: p, in: scanner.root)
            return (p, n?.isDirectory ?? false, n)
        }

        deleteTotal = nodes.count
        deleteCurrent = 0
        deleteCurrentName = ""
        deleteCancelled = false
        deleteErrors = []
        showingDeleteProgress = true

        let remote = self.remote

        Task.detached(priority: .userInitiated) { [scanner, selection] in
            for entry in nodes {
                if await MainActor.run(body: { deleteCancelled }) { break }

                await MainActor.run {
                    deleteCurrentName = (entry.path as NSString).lastPathComponent
                }

                do {
                    // Directories are purged recursively (rclone operations/purge).
                    try await DirectRcloneInterface.shared.delete(
                        remote: remote, path: entry.path, isDirectory: entry.isDir
                    )
                    await MainActor.run {
                        if let node = entry.node {
                            scanner.removeNode(node)
                        }
                        selection.deselect(path: entry.path)
                        deleteCurrent += 1
                    }
                } catch {
                    await MainActor.run {
                        deleteErrors.append("\(entry.path): \(error.localizedDescription)")
                        deleteCurrent += 1
                    }
                }
            }
            await MainActor.run {
                deleteCurrentName = ""
                if deleteErrors.isEmpty && !deleteCancelled {
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 600_000_000)
                        showingDeleteProgress = false
                    }
                }
            }
        }
    }

    private func findNode(byPath path: String, in root: SpaceNode) -> SpaceNode? {
        if root.path == path { return root }
        // Direct DFS — selections are small, so this is fine.
        for c in root.children {
            if let hit = findNode(byPath: path, in: c) { return hit }
        }
        return nil
    }
}

// MARK: - Row

struct SpaceRowView: View {
    let node: SpaceNode
    /// Remote name — passed through so file rows can render real
    /// media thumbnails via the rclone HTTP server.
    let remote: String
    let parentTotal: Int64
    let multiSelect: Bool
    let isSelected: Bool

    private var pct: Double {
        guard parentTotal > 0 else { return 0 }
        return min(1.0, Double(node.cumulativeBytes) / Double(parentTotal))
    }

    var body: some View {
        HStack(spacing: 10) {
            // Directories keep the SF Symbol; files attempt a real media
            // thumbnail and fall back to a typed SF Symbol for non-media files.
            // The checkbox lives in a separate column in the parent List, NOT
            // here — keeps row visuals consistent across modes.
            if node.isDirectory {
                Image(systemName: "folder.fill")
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 32, height: 32)
            } else {
                RemoteThumbnailView(
                    remote: remote,
                    path: node.path,
                    name: node.name,
                    size: 32,
                    cornerRadius: 4,
                    fileSize: node.selfBytes
                )
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(node.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if node.isDirectory && (node.scanState == .scanning || node.scanState == .pending) {
                        ProgressView().controlSize(.mini)
                    }
                    Spacer()
                    Text(SpaceFormat.bytes(node.cumulativeBytes))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ProgressBar(fraction: pct)
                    .frame(height: 4)
                Text(String(format: "%.1f%%", pct * 100))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if node.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct ProgressBar: View {
    let fraction: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.secondary.opacity(0.2))
                RoundedRectangle(cornerRadius: 2)
                    .fill(barColor)
                    .frame(width: geo.size.width * CGFloat(fraction))
            }
        }
    }
    private var barColor: Color {
        if fraction > 0.66 { return .red }
        if fraction > 0.33 { return .orange }
        return .accentColor
    }
}
