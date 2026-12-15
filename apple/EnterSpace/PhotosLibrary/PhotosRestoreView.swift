//
//  PhotosRestoreView.swift
//  Enter Space
//
//  The "Restore to Photos" sheet and how it gets presented.
//
//  Restore is offered from three places — the multi-select toolbar, a
//  thumbnail's context menu, and the item viewer — each reaching the
//  nearest `photosRestoreHost()` through the environment.
//

#if !os(tvOS)

import SwiftUI

// MARK: - Presentation

/// Presents "Restore to Photos" for ONE host (a library window, or a viewer).
///
/// Per host, through the environment, rather than a shared singleton: with
/// several windows (or iPad scenes) a singleton request was presented by every
/// window's host, and two restorers then created duplicates of the same photos.
@MainActor
final class PhotosRestorePresenter: ObservableObject {
    struct Request: Identifiable {
        let id = UUID()
        let items: [MediaIndexItem]
    }

    @Published var request: Request?

    func present(_ items: [MediaIndexItem]) {
        guard !items.isEmpty else { return }
        request = Request(items: items)
    }
}

extension EnvironmentValues {
    /// The nearest restore host's presenter; nil outside a host (previews).
    @Entry var photosRestorePresenter: PhotosRestorePresenter? = nil
}

private struct PhotosRestoreHost: ViewModifier {
    @StateObject private var presenter = PhotosRestorePresenter()

    func body(content: Content) -> some View {
        content
            .environment(\.photosRestorePresenter, presenter)
            .sheet(item: $presenter.request) { request in
                PhotosRestoreSheet(items: request.items)
            }
    }
}

extension View {
    /// Host "Restore to Photos" for everything inside this view. The library
    /// hosts one; the item viewer hosts its own (on iOS it's a full-screen
    /// cover, which a sheet from the library underneath can't appear over).
    func photosRestoreHost() -> some View {
        modifier(PhotosRestoreHost())
    }
}

// MARK: - Sheet

struct PhotosRestoreSheet: View {
    let items: [MediaIndexItem]

    @StateObject private var restorer = PhotosLibraryRestorer()
    @State private var options = PhotosRestoreOptions()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            Divider()
            footer
                .padding(16)
        }
        #if os(macOS)
        .frame(width: 480)
        .frame(minHeight: 340, idealHeight: 420)
        #endif
        .task { restorer.prepare(items) }
        .interactiveDismissDisabled(isRestoring)
    }

    private var isRestoring: Bool {
        if case .restoring = restorer.phase { return true }
        return false
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "photo.badge.arrow.down")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("Restore to Photos")
                    .font(.headline)
                Text(items.count == 1
                     ? String(localized: "1 item selected")
                     : String(localized: "\(items.count) items selected"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(16)
    }

    @ViewBuilder
    private var content: some View {
        switch restorer.phase {
        case .idle, .preparing:
            preparing
        case .planned:
            planned
        case .restoring(let done, let total):
            progress(done: done, total: total)
        case .finished:
            finished
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
        }
    }

    private var preparing: some View {
        VStack(alignment: .leading, spacing: 10) {
            if case .preparing(let done, let total) = restorer.phase, total > 0 {
                ProgressView(value: Double(done), total: Double(total))
            } else {
                ProgressView()
            }
            Text("Checking what's already in your Photos library…")
                .font(.callout)
            if !restorer.currentName.isEmpty {
                Text(restorer.currentName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    @ViewBuilder
    private var planned: some View {
        let plan = restorer.plan
        VStack(alignment: .leading, spacing: 16) {
            if plan.ready.isEmpty {
                Label(plan.alreadyInLibrary > 0
                      ? String(localized: "Everything selected is already in your Photos library.")
                      : String(localized: "Nothing selected can be restored."),
                      systemImage: plan.alreadyInLibrary > 0 ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.callout)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(plan.ready.count == 1
                         ? String(localized: "1 item will be added to Photos")
                         : String(localized: "\(plan.ready.count) items will be added to Photos"))
                        .font(.title3.weight(.semibold))
                    if plan.totalBytes > 0 {
                        Text("About \(ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file)) to download")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                kindBreakdown(plan)
            }

            if plan.alreadyInLibrary > 0 {
                Label(plan.alreadyInLibrary == 1
                      ? String(localized: "1 item is already in your library and will be skipped.")
                      : String(localized: "\(plan.alreadyInLibrary) items are already in your library and will be skipped."),
                      systemImage: "square.on.square")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if !plan.unavailable.isEmpty {
                DisclosureGroup {
                    issueList(plan.unavailable.map { ($0.bundle.primary.name, unavailableReason($0)) })
                } label: {
                    Label(plan.unavailable.count == 1
                          ? String(localized: "1 item can't be restored")
                          : String(localized: "\(plan.unavailable.count) items can't be restored"),
                          systemImage: "exclamationmark.triangle")
                        .font(.callout)
                }
            }

            if restorer.limitedAccess {
                Label("Enter Space can only see the photos you've shared with it, so it can't check the rest of your library for duplicates.",
                      systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !plan.ready.isEmpty, plan.editedCount > 0 || plan.hasAlbums {
                VStack(alignment: .leading, spacing: 8) {
                    if plan.editedCount > 0 {
                        Toggle("Restore edits", isOn: $options.includeEdits)
                        Text("Edited items come back edited, and can still be reverted to the original in Photos.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if plan.hasAlbums {
                        Toggle("Add to their albums", isOn: $options.restoreAlbums)
                        Text("Albums and album folders that don't exist yet are created.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func kindBreakdown(_ plan: PhotosRestorePlan) -> some View {
        HStack(spacing: 8) {
            if plan.liveCount > 0 {
                chip(String(localized: "\(plan.liveCount) Live"), systemImage: "livephoto")
            }
            if plan.rawCount > 0 {
                chip(String(localized: "\(plan.rawCount) RAW"), systemImage: "camera.aperture")
            }
            if plan.editedCount > 0 {
                chip(String(localized: "\(plan.editedCount) Edited"), systemImage: "slider.horizontal.3")
            }
        }
    }

    private func chip(_ text: String, systemImage: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.quaternary, in: Capsule())
    }

    private func unavailableReason(_ candidate: PhotosRestoreCandidate) -> String {
        if case .unavailable(let reason) = candidate.status { return reason }
        return ""
    }

    private func progress(done: Int, total: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ProgressView(value: Double(done), total: Double(max(total, 1)))
            Text("Restoring \(done + 1) of \(total)…")
                .font(.callout)
                .monospacedDigit()
            if !restorer.currentName.isEmpty {
                Text(restorer.currentName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var finished: some View {
        let summary = restorer.summary
        return VStack(alignment: .leading, spacing: 14) {
            Label(summary.restored == 1
                  ? String(localized: "Restored 1 item to Photos")
                  : String(localized: "Restored \(summary.restored) items to Photos"),
                  systemImage: summary.failed.isEmpty ? "checkmark.circle.fill" : "checkmark.circle")
                .font(.title3.weight(.semibold))
                .foregroundStyle(summary.failed.isEmpty ? AnyShapeStyle(.green) : AnyShapeStyle(.primary))
            if summary.skippedDuplicates > 0 {
                Text(summary.skippedDuplicates == 1
                     ? String(localized: "1 was already in your library.")
                     : String(localized: "\(summary.skippedDuplicates) were already in your library."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if !summary.failed.isEmpty {
                DisclosureGroup {
                    issueList(summary.failed)
                } label: {
                    Label(summary.failed.count == 1
                          ? String(localized: "1 couldn't be restored")
                          : String(localized: "\(summary.failed.count) couldn't be restored"),
                          systemImage: "xmark.octagon")
                }
            }
            if !summary.warnings.isEmpty {
                DisclosureGroup {
                    issueList(summary.warnings)
                } label: {
                    Label(summary.warnings.count == 1
                          ? String(localized: "1 note")
                          : String(localized: "\(summary.warnings.count) notes"),
                          systemImage: "info.circle")
                }
            }
        }
    }

    private func issueList(_ issues: [(name: String, reason: String)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                VStack(alignment: .leading, spacing: 1) {
                    Text(issue.name)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(issue.reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private var footer: some View {
        HStack {
            Spacer()
            switch restorer.phase {
            case .planned where !restorer.plan.ready.isEmpty:
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    restorer.restore(options: options)
                } label: {
                    Text(restorer.plan.ready.count == 1
                         ? String(localized: "Restore")
                         : String(localized: "Restore \(restorer.plan.ready.count)"))
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            case .restoring:
                Button("Stop") { restorer.cancel() }
            case .idle, .preparing:
                Button("Cancel", role: .cancel) {
                    restorer.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            default:
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

#endif
