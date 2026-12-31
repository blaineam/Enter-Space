//
//  CodeEditorMultiSessionView.swift
//  EnterSpace
//
//  Cross-platform tabbed multi-session editor shell. Wraps CodeEditorView and
//  drives a tab strip from CodeEditorSessionManager. Each tab keeps its own
//  editor state because we use a stable identity (.id(session.id)).
//
//  iOS: presented via fullScreenCover.
//  macOS: bound to a single WindowGroup id "text-editor-window" so opening
//  additional files adds tabs to the existing window instead of spawning new
//  NSWindows. (User explicitly asked for tabs on macOS too.)
//

import SwiftUI
import UniformTypeIdentifiers
import os.log

/// Drop handler for the editor tab strip — extracts the source-index
/// from the dragged NSItemProvider's text payload and asks the session
/// manager to swap. Lives at file scope (not nested) because SwiftUI's
/// DropDelegate can't capture an enclosing struct's `@StateObject`
/// without inducing identity churn on every render.
private struct TabDropDelegate: DropDelegate {
    let destinationIndex: Int
    let manager: CodeEditorSessionManager

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        provider.loadObject(ofClass: NSString.self) { obj, _ in
            guard let s = (obj as? NSString) as String?,
                  s.hasPrefix("es-tab-"),
                  let from = Int(s.dropFirst("es-tab-".count)) else { return }
            DispatchQueue.main.async {
                manager.move(fromIndex: from, toIndex: destinationIndex)
            }
        }
        return true
    }
}

struct CodeEditorMultiSessionView: View {
    @StateObject private var manager = CodeEditorSessionManager.shared
    @Environment(\.dismiss) private var dismiss

    /// Optional initial target to open as the first session when the view mounts.
    let initialTarget: CodeEditorTarget?

    /// Whether the right-side git panel is visible. Persisted as a session
    /// preference so the user's last choice sticks across editor opens.
    @AppStorage("code-editor.git-panel-visible") private var gitPanelVisible: Bool = false

    init(initialTarget: CodeEditorTarget? = nil) {
        self.initialTarget = initialTarget
    }

    /// The editor and git are paid. Every way in shows this view, so it is
    /// gated here; unsaved buffers are kept for when there is a plan.
    var body: some View {
        editor.requiresPlan(.tools)
    }

    @ViewBuilder
    private var editor: some View {
        #if os(iOS)
        NavigationStack { content }
            .onAppear { openInitialIfNeeded() }
        #else
        content
            .frame(minWidth: 720, minHeight: 480)
            .onAppear { openInitialIfNeeded() }
        #endif
    }

    private var content: some View {
        VStack(spacing: 0) {
            if !manager.sessions.isEmpty {
                tabStrip
                Divider()
            }
            editorWithOptionalGitPanel
        }
        #if os(iOS)
        .navigationTitle(activeSession?.displayName ?? "Editor")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }
            ToolbarItem(placement: .primaryAction) {
                gitPanelToggleButton
            }
        }
        // iOS git panel is a sheet, not a side bar — there's no room
        // for both editor + sidebar on a phone, and the user explicitly
        // asked for sheet behavior.
        .sheet(isPresented: $gitPanelVisible) {
            NavigationStack {
                rightSidebar
                    .navigationTitle("Git")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { gitPanelVisible = false }
                        }
                    }
            }
        }
        #else
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                gitPanelToggleButton
            }
        }
        #endif
    }

    /// Width threshold below which we hide the git panel automatically
    /// rather than letting the editor + sidebar fight for space (macOS
    /// only — iOS never shows the inline sidebar; see body branching).
    private static let sidebarAutoCollapseWidth: CGFloat = 700

    @ViewBuilder
    private var editorWithOptionalGitPanel: some View {
        #if os(iOS)
        // iOS: never show the sidebar inline — it crushes the editor on
        // phone-sized screens. The toolbar button instead opens the git
        // panel as a sheet (.sheet binding lives on this view).
        mainEditorArea
        #else
        // macOS: GeometryReader so we can auto-hide the side panel on
        // narrow windows. Without this the sidebar stays pinned at
        // minWidth and the editor area collapses, then SwiftUI's flex
        // resolver throws unsatisfiable-constraint warnings as the user
        // keeps shrinking.
        GeometryReader { geo in
            let canFitSidebar = geo.size.width >= Self.sidebarAutoCollapseWidth
            let sidebarShown = gitPanelVisible && canFitSidebar
            let editor = mainEditorArea
            if sidebarShown {
                HStack(spacing: 0) {
                    editor
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    // Width budget: at most ~38% of the window, capped at
                    // 460pt, never below 220pt. Dynamic ideal keeps the
                    // panel from hogging space on a wide window or
                    // crowding the editor on a medium one.
                    rightSidebar
                        .frame(
                            minWidth: 220,
                            idealWidth: max(260, min(360, geo.size.width * 0.32)),
                            maxWidth: min(460, geo.size.width * 0.45)
                        )
                }
            } else {
                editor
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        #endif
    }

    @ViewBuilder
    private var rightSidebar: some View {
        VStack(spacing: 0) {
            #if !FILE_PROVIDER_EXTENSION
            // Mirror panel renders to zero-height when there's nothing to
            // show (alias-to-local + .git found, or pure local file outside
            // any mirror). The conditional padding+divider mirrors that so
            // we don't leave an empty header strip above GitPanelView.
            if shouldShowMirrorPanel {
                GitMirrorPanelView(editorTarget: activeSession?.target) { localURL in
                    manager.open(.local(localURL))
                }
                .padding(.horizontal, 10)
                .padding(.top, 10)
                Divider().padding(.top, 8)
            }
            #endif
            GitPanelView(fileURL: gitTargetURL)
        }
    }

    /// Mirror panel reaches into manager state for its own decisions; we
    /// duplicate the high-level "would the panel render anything?" check
    /// here just to gate the surrounding chrome. Falls open if we can't
    /// decide cheaply — a slightly larger sidebar is better than a missing
    /// "Set Up Mirror" affordance.
    private var shouldShowMirrorPanel: Bool {
        guard let target = activeSession?.target else { return false }
        if !target.isRemote {
            // Local file inside a known mirror? Show the panel for sync ops.
            if let url = target.fileURL,
               GitMirrorManager.shared.mirror(for: url) != nil {
                return true
            }
            return false
        }
        // Remote target: hide for alias-to-local that already has .git
        // (GitPanelView handles it), otherwise show.
        if let name = target.remoteName,
           let aliasRoot = DirectRcloneInterface.shared.localPathForAliasRemote(name) {
            return !aliasHasGit(localRoot: aliasRoot)
        }
        return true
    }

    private func aliasHasGit(localRoot: String) -> Bool {
        var current = (localRoot as NSString).standardizingPath
        let fm = FileManager.default
        while !current.isEmpty && current != "/" {
            let dotGit = (current as NSString).appendingPathComponent(".git")
            if fm.fileExists(atPath: dotGit) { return true }
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current { break }
            current = parent
        }
        return false
    }

    @ViewBuilder
    private var mainEditorArea: some View {
        if let active = activeSession {
            CodeEditorView(
                fileURL: active.target.fileURL,
                isRemote: active.target.isRemote,
                remoteName: active.target.remoteName,
                remotePath: active.target.remotePath,
                sessionID: active.id
            )
            .id(active.id)
        } else {
            ContentUnavailableView(
                "No Open Files",
                systemImage: "doc.text",
                description: Text("Open a text file from a remote or local browser to begin editing.")
            )
        }
    }

    /// Resolve the on-disk URL we should hand to the git panel for repo
    /// discovery. Three cases:
    ///   1. Local target — straight pass-through.
    ///   2. Remote target whose backend is an rclone alias to a local path
    ///      — resolve via DirectRcloneInterface.localPathForAliasRemote and
    ///      treat the file as local.
    ///   3. Real remote — return nil so the panel shows "no repository".
    ///
    /// For (2) we hand the panel the constructed file URL when the file
    /// exists on disk; otherwise we fall back to the alias root directory.
    /// `GitRepository.discover` walks up looking for `.git`, so any path
    /// inside the repo works — falling back to the root just means discover
    /// starts higher up. Without this fallback a path-construction edge
    /// (extra slash, unexpected name prefix, file not yet on disk) would
    /// silently hide the git panel.
    private var gitTargetURL: URL? {
        guard let active = activeSession else { return nil }
        if !active.target.isRemote {
            os_log("[git] local target → %{public}@", log: .default, type: .debug,
                   active.target.fileURL?.path ?? "nil")
            return active.target.fileURL
        }
        guard let name = active.target.remoteName,
              var path = active.target.remotePath
        else {
            os_log("[git] remote target missing name/path", log: .default, type: .debug)
            return nil
        }
        guard let aliasLocalRoot = DirectRcloneInterface.shared.localPathForAliasRemote(name) else {
            os_log("[git] remote %{public}@ is not an alias-to-local — no git target",
                   log: .default, type: .debug, name)
            return nil
        }
        while path.hasPrefix("/") { path.removeFirst() }
        let base = aliasLocalRoot.hasSuffix("/") ? String(aliasLocalRoot.dropLast()) : aliasLocalRoot
        let aliasLeading = "\(name)/"
        if path.hasPrefix(aliasLeading) { path = String(path.dropFirst(aliasLeading.count)) }
        let fullPath = path.isEmpty ? base : "\(base)/\(path)"
        let fileURL = URL(fileURLWithPath: fullPath)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            os_log("[git] alias %{public}@ → %{public}@ (file)", log: .default, type: .debug,
                   name, fileURL.path)
            return fileURL
        }
        // Fallback: discover from the alias root. Better than hiding the
        // panel just because we couldn't pin the exact file URL.
        let rootURL = URL(fileURLWithPath: base, isDirectory: true)
        if FileManager.default.fileExists(atPath: rootURL.path) {
            os_log("[git] alias %{public}@ → %{public}@ (root fallback; constructed file %{public}@ missing)",
                   log: .default, type: .debug, name, rootURL.path, fullPath)
            return rootURL
        }
        os_log("[git] alias %{public}@: neither %{public}@ nor root %{public}@ exists",
               log: .default, type: .debug, name, fullPath, rootURL.path)
        return nil
    }

    private var gitPanelToggleButton: some View {
        Button {
            gitPanelVisible.toggle()
        } label: {
            // iOS shows a sheet — the macOS sidebar.right icon doesn't
            // make sense there. Use the branch glyph in both states on
            // iOS, since "hide" doesn't apply (the sheet just dismisses
            // itself). macOS still flips between branch/sidebar.
            #if os(iOS)
            Label("Git Panel", systemImage: "arrow.triangle.branch")
            #else
            Label(
                gitPanelVisible ? "Hide Git Panel" : "Show Git Panel",
                systemImage: gitPanelVisible ? "sidebar.right" : "arrow.triangle.branch"
            )
            #endif
        }
        #if os(macOS)
        .help(gitPanelVisible ? "Hide Git Panel" : "Show Git Panel")
        #else
        .help("Git Panel")
        #endif
    }

    private func openInitialIfNeeded() {
        if let initialTarget,
           manager.sessions.first(where: { $0.target == initialTarget }) == nil {
            manager.open(initialTarget)
        }
        // Screenshot automation (macOS): the `codeeditor` scene opens the
        // Text Editor WINDOW directly (the demo-content seeding in ContentView
        // only runs in the menu-bar popover, which is gated off for this scene).
        // Open the demo remote file here so the standalone window shows the
        // syntax-highlighted Swift sample. CodeEditorView injects the real demo
        // text for a remote target in screenshot mode (see CodeEditorView.loadFile
        // / SharedData.codeEditorDemoContent).
        if EnterSpaceScreenshotMode.isActive,
           EnterSpaceScreenshotMode.scene == "codeeditor",
           manager.sessions.isEmpty {
            let target = CodeEditorTarget.remote(
                name: "Home NAS", path: EnterSpaceScreenshotMode.codeEditorDemoPath)
            manager.open(target)
        }
    }

    private var activeSession: CodeEditorSession? {
        guard let id = manager.activeSessionID else { return manager.sessions.last }
        return manager.sessions.first(where: { $0.id == id }) ?? manager.sessions.last
    }

    private var tabStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(manager.sessions.enumerated()), id: \.element.id) { idx, session in
                    tabChip(for: session)
                        // Drag-to-reorder. SwiftUI's onDrag/onDrop work
                        // on both iOS (long-press to start drag) and
                        // macOS (mouse drag) — same code path. Payload
                        // is the source index encoded as a string so we
                        // don't need a custom UTType.
                        .onDrag {
                            NSItemProvider(object: NSString(string: "es-tab-\(idx)"))
                        }
                        .onDrop(
                            of: [.text],
                            delegate: TabDropDelegate(
                                destinationIndex: idx,
                                manager: manager
                            )
                        )
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        #if os(iOS)
        .background(Color(.secondarySystemBackground))
        #else
        .background(Color(NSColor.windowBackgroundColor))
        #endif
    }

    private func tabChip(for session: CodeEditorSession) -> some View {
        let isActive = manager.activeSessionID == session.id
        let showDraftHint = session.lastDraftSavedAt != nil
        return HStack(spacing: 6) {
            Button {
                manager.activeSessionID = session.id
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if session.isDirty {
                            Circle().fill(Color.orange).frame(width: 6, height: 6)
                        }
                        Text(session.displayName)
                            .lineLimit(1)
                            .font(.subheadline)
                    }
                    if showDraftHint {
                        Text("Draft saved")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .transition(.opacity)
                    }
                }
            }
            .buttonStyle(.plain)
            .animation(.easeInOut(duration: 0.2), value: showDraftHint)

            Button {
                manager.close(session.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundColor(.secondary)
                    .padding(2)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isActive ? Color.accentColor.opacity(0.18) : Color.gray.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(isActive ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: 1)
        )
    }
}
