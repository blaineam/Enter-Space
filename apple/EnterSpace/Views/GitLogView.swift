//
//  GitLogView.swift
//  EnterSpace
//
//  Commit-history view for the editor's git panel. Click a commit to see its
//  full diff via `git show`. Diff visualization is intentionally a plain
//  monospaced text dump for v1 — line-level highlighting is a follow-up.
//

import SwiftUI

struct GitLogView: View {
    @ObservedObject var service: GitService
    @Environment(\.dismiss) private var dismiss
    @State private var selected: GitCommit?
    @State private var diffText: String
    @State private var isLoadingDiff: Bool
    @State private var diffError: String?
    @State private var pendingRevert: GitCommit?
    @State private var pendingUndoCommit: GitCommit?
    @State private var actionError: String?
    /// Testability seam (iOS): open straight on the selected commit's detail screen.
    private let showsDetail: Bool

    /// The `initial…` parameters let a test put the screen in a state that otherwise needs a
    /// click (a selected commit, a loading or failed diff); the app uses the defaults.
    init(service: GitService,
         initialSelected: GitCommit? = nil,
         initialDiffText: String = "",
         initialLoading: Bool = false,
         initialDiffError: String? = nil,
         showsDetail: Bool = false) {
        _service = ObservedObject(wrappedValue: service)
        _selected = State(initialValue: initialSelected)
        _diffText = State(initialValue: initialDiffText)
        _isLoadingDiff = State(initialValue: initialLoading)
        _diffError = State(initialValue: initialDiffError)
        self.showsDetail = showsDetail
    }

    var body: some View {
        NavigationStack {
            // iOS gets a navigation-driven master/detail: tapping a row
            // pushes the diff into its own screen so the commit list is
            // always full width and readable on a phone. macOS keeps the
            // side-by-side HSplitView.
            #if os(iOS)
            Group {
                if showsDetail, let selected {
                    commitDetailViewiOS(for: selected)
                } else {
                    commitListiOS
                }
            }
                .navigationTitle("Commit History")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                            .keyboardShortcut(.defaultAction)
                    }
                }
            #else
            VStack(spacing: 0) {
                HStack {
                    Text("Commit History")
                        .font(.headline)
                    Spacer()
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
                .padding(12)
                Divider()
                HStack(spacing: 0) {
                    commitList
                    Divider()
                    diffPane
                }
            }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 460)
        #endif
        .alert(
            "Revert commit \(pendingRevert?.shortHash ?? "")?",
            isPresented: Binding(
                get: { pendingRevert != nil },
                set: { if !$0 { pendingRevert = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { pendingRevert = nil }
            Button("Revert", role: .destructive) {
                guard let c = pendingRevert else { return }
                pendingRevert = nil
                Task {
                    do {
                        try await service.revertCommit(c.hash)
                        await service.refresh()
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            }
        } message: {
            Text("Creates a new commit on top of HEAD that undoes the changes in \"\(pendingRevert?.subject ?? "")\". Original history is preserved.")
        }
        .alert(
            "Undo commit \(pendingUndoCommit?.shortHash ?? "")?",
            isPresented: Binding(
                get: { pendingUndoCommit != nil },
                set: { if !$0 { pendingUndoCommit = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { pendingUndoCommit = nil }
            Button("Undo", role: .destructive) {
                guard let c = pendingUndoCommit else { return }
                pendingUndoCommit = nil
                Task {
                    do {
                        try await service.undoCommit(c.hash)
                        await service.refresh()
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            }
        } message: {
            Text("Rewinds HEAD to this commit's parent. The selected commit's changes will appear staged in your working tree, ready to amend / split / re-commit. No files are deleted.")
        }
        .alert("Git Error", isPresented: Binding(
            get: { actionError != nil },
            set: { if !$0 { actionError = nil } }
        ), actions: {
            Button("OK", role: .cancel) { actionError = nil }
        }, message: {
            Text(actionError ?? "")
        })
    }

    private var commitList: some View {
        List(service.commits, selection: Binding<GitCommit?>(
            get: { selected },
            set: { newValue in
                selected = newValue
                if let newValue {
                    Task { await loadDiff(for: newValue) }
                }
            }
        )) { commit in
            commitRow(commit)
                .tag(commit)
                .contentShape(Rectangle())
        }
        #if os(macOS)
        .listStyle(.inset(alternatesRowBackgrounds: true))
        #endif
        .frame(minWidth: 280)
    }

    /// iOS-only navigation-driven list. Each row pushes a detail screen
    /// with the commit's diff + actions so the master list isn't fighting
    /// for vertical space with the diff text on a phone.
    #if os(iOS)
    private var commitListiOS: some View {
        List {
            ForEach(service.commits) { commit in
                NavigationLink {
                    commitDetailViewiOS(for: commit)
                } label: {
                    commitRow(commit)
                }
            }
        }
        .listStyle(.plain)
    }

    private func commitDetailViewiOS(for commit: GitCommit) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(commit.subject)
                    .font(.title3.weight(.semibold))
                Text("\(commit.shortHash) · \(commit.author) <\(commit.email)>")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text(commit.date.formatted())
                    .font(.caption)
                    .foregroundColor(.secondary)
                if !commit.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(commit.body)
                        .font(.body)
                        .padding(.vertical, 6)
                }
                HStack(spacing: 8) {
                    Button {
                        pendingRevert = commit
                    } label: {
                        Label("Revert", systemImage: "arrow.uturn.backward")
                    }
                    .buttonStyle(.bordered)
                    Button {
                        pendingUndoCommit = commit
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.up")
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                }
                .controlSize(.small)
                .padding(.vertical, 4)
                Divider()
                if isLoadingDiff && selected == commit {
                    ProgressView("Loading diff…")
                        .padding()
                } else if let diffError, selected == commit {
                    Text(diffError).foregroundColor(.red)
                } else if selected == commit {
                    DiffTextView(diffText: diffText)
                }
            }
            .padding(12)
        }
        .navigationTitle(commit.shortHash)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            selected = commit
            await loadDiff(for: commit)
        }
    }
    #endif

    /// Shared row used by both the iOS NavigationLink list and the macOS
    /// selection list — keeps the row layout in one place.
    @ViewBuilder
    private func commitRow(_ commit: GitCommit) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(commit.subject)
                .font(.body)
                .lineLimit(2)
            HStack(spacing: 6) {
                Text(commit.shortHash)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                Text(commit.author)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer()
                Text(commit.date, style: .date)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    private var diffPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let commit = selected {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(commit.subject)
                            .font(.headline)
                        Text("\(commit.shortHash) · \(commit.author) <\(commit.email)> · \(commit.date.formatted())")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if !commit.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(commit.body)
                                .font(.system(.body))
                                .padding(.vertical, 6)
                        }
                        // Per-commit actions:
                        //  - Revert: new commit on top inverting this one.
                        //  - Undo: rewind HEAD to this commit's PARENT,
                        //    leaving its changes staged for re-edit / amend.
                        //    The previous "Reset HEAD here" was confusing
                        //    because resetting to the SELECTED commit is
                        //    a no-op when the selection IS HEAD.
                        HStack(spacing: 8) {
                            Button {
                                pendingRevert = commit
                            } label: {
                                Label("Revert this commit", systemImage: "arrow.uturn.backward")
                            }
                            Button {
                                pendingUndoCommit = commit
                            } label: {
                                Label("Undo this commit (re-stage its changes)", systemImage: "arrow.uturn.up")
                            }
                            Spacer()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Divider()
                        if isLoadingDiff {
                            ProgressView("Loading diff...")
                                .padding()
                        } else if let diffError {
                            Text(diffError)
                                .foregroundColor(.red)
                        } else {
                            DiffTextView(diffText: diffText)
                        }
                    }
                    .padding(12)
                }
            } else {
                Text("Select a commit to view its diff.")
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func loadDiff(for commit: GitCommit) async {
        isLoadingDiff = true
        diffError = nil
        defer { isLoadingDiff = false }
        do {
            diffText = try await service.showCommit(commit.hash)
        } catch {
            diffText = ""
            diffError = error.localizedDescription
        }
    }
}

/// Render a unified diff with `+`/`-`/`@@`/`diff --git` lines tinted so the
/// user can spot additions/deletions/hunk boundaries at a glance. Plain
/// `Text` of the raw diff is correct but unreadable for any non-trivial
/// commit. This is a stop-gap before we move to a side-by-side view.
struct DiffTextView: View {
    let diffText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(diffText.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                let str = String(line)
                Text(str.isEmpty ? " " : str)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(color(for: str))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(background(for: str))
            }
        }
        .textSelection(.enabled)
    }

    private func color(for line: String) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") { return .secondary }
        if line.hasPrefix("@@")  { return .blue }
        if line.hasPrefix("diff --git") { return .purple }
        if line.hasPrefix("+")  { return .green }
        if line.hasPrefix("-")  { return .red }
        return .primary
    }

    private func background(for line: String) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") { return .clear }
        if line.hasPrefix("+")  { return Color.green.opacity(0.08) }
        if line.hasPrefix("-")  { return Color.red.opacity(0.08) }
        if line.hasPrefix("@@") { return Color.blue.opacity(0.06) }
        return .clear
    }
}

/// Tiny helper to fall back to a vertical stack on iOS where HSplitView is unavailable.
private struct HSplitOrStack<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if os(macOS)
        HStack(spacing: 0) { content() }
        #else
        VStack(spacing: 0) { content() }
        #endif
    }
}
