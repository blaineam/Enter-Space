//
//  OfflineChangesSection.swift
//  Enter Space
//
//  Settings › Offline Files: changes made in the Files app / Finder that are
//  still waiting to reach the service, and the ones that did not end as asked
//  (both versions kept, or refused). Shows nothing when there is nothing.
//

import SwiftUI

struct OfflineChangesSection: View {
    @ObservedObject private var model = OfflineChangesModel.shared

    /// Only rows whose file names may be shown. The changes themselves are
    /// kept and retried whatever is locked.
    private func shown(_ changes: [OfflineChange]) -> [OfflineChange] {
        #if os(tvOS)
        return changes
        #else
        return changes.filter { !ESLockdown.isLocked(FileProviderLogic.remoteComponent(of: $0.identifier)) }
        #endif
    }

    var body: some View {
        Group {
            if !shown(model.changes).isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    if !shown(model.pending).isEmpty {
                        HStack {
                            Label("Waiting to Upload", systemImage: "arrow.triangle.2.circlepath")
                                .font(.headline)
                            Spacer()
                            Button("Try Now") { Task { await model.retryNow(force: true) } }
                                .buttonStyle(.borderless)
                                .accessibilityIdentifier("offline-changes-try-now")
                        }
                        Text("Changes you made in Files while the storage could not be reached. They are kept on this device and sent automatically when it can be reached again.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(shown(model.pending)) { change in
                            OfflineChangeRow(change: change, onDismiss: nil)
                        }
                    }
                    if !shown(model.resolved).isEmpty {
                        Label("Needs a Look", systemImage: "exclamationmark.triangle")
                            .font(.headline)
                        Text("These changes could not be applied as you made them because the storage had changed in the meantime. Nothing was overwritten or deleted.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(shown(model.resolved)) { change in
                            OfflineChangeRow(change: change) { Task { await model.dismiss(change) } }
                        }
                    }
                    Divider()
                }
                .accessibilityIdentifier("offline-changes-section")
            }
        }
        .task {
            // The extension writes the journal from another process: poll
            // while this screen is showing.
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }
}

private struct OfflineChangeRow: View {
    let change: OfflineChange
    let onDismiss: (() -> Void)?

    private var title: String {
        switch change.kind {
        case .create: return String(localized: "New: \(change.name)")
        case .modify: return String(localized: "Edited: \(change.name)")
        case .rename: return String(localized: "Renamed: \(change.name)")
        case .move: return String(localized: "Moved: \(change.name)")
        case .delete: return String(localized: "Deleted: \(change.name)")
        case .unconfirmedUpload: return change.name   // never listed
        }
    }

    private var icon: String {
        switch change.state {
        case .pending: return "clock"
        case .keptBoth: return "doc.on.doc"
        case .refused: return "arrow.uturn.backward"
        }
    }

    private var detail: String {
        switch change.state {
        case .pending:
            let since = change.firstAttempt.formatted(date: .abbreviated, time: .shortened)
            let tries = change.attempts == 1 ? String(localized: "1 try") : String(localized: "\(change.attempts) tries")
            return String(localized: "Since \(since) · \(tries)")
        case .keptBoth, .refused:
            return change.note ?? ""
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundColor(change.state == .pending ? .secondary : .orange)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(change.remote + (change.path.isEmpty ? "" : ":" + (change.path as NSString).deletingLastPathComponent))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if change.state == .pending, let error = change.lastError, !error.isEmpty {
                    Text(error)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Dismiss"))
            }
        }
    }
}
