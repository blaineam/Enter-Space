//
//  UploadQueueRow.swift
//  Enter Space
//
//  The menu bar popover's view of the volume's upload queue: how many files are still going,
//  how much is left and how fast, each file's state, and, if a file keeps failing, a way to
//  save copies of it so nothing is stranded. Takes no room when everything is uploaded.
//

#if os(macOS)
import AppKit
import SwiftUI

struct UploadQueueRow: View {
    @ObservedObject private var monitor = UploadQueueMonitor.shared
    @State private var expanded = false
    @State private var saved: UploadRescueResult?
    @State private var saving = false

    private let maxRows = 8

    var body: some View {
        // The modifiers sit on a Group so the popover reports being watched even while the
        // row itself is hidden: that is what moves polling to once a second.
        Group {
            if !monitor.status.isEmpty { row }
        }
        .onAppear {
            monitor.isBeingWatched = true
            monitor.start() // idempotent; the popover can be the first thing to ask
        }
        .onDisappear { monitor.isBeingWatched = false }
    }

    private var failing: Bool { monitor.phase == .failing }

    private var row: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: failing ? "exclamationmark.triangle.fill" : "arrow.up.circle.fill")
                        .foregroundStyle(failing ? .orange : .accentColor)
                    Text(monitor.summary)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(monitor.summary)
            .accessibilityIdentifier("uploads.summary")

            if monitor.phase == .uploading {
                ProgressView().progressViewStyle(.linear)
            }

            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(monitor.status.items.prefix(maxRows))) { item in
                        itemRow(item)
                    }
                    let hidden = monitor.status.queuedFiles - min(monitor.status.items.count, maxRows)
                    if hidden > 0 {
                        Text("and \(hidden) more")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            if failing { failureActions }

            if let saved { savedNote(saved) }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }

    private func itemRow(_ item: UploadQueueItem) -> some View {
        HStack(spacing: 6) {
            Text(item.fileName)
                .font(.caption2)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Text(state(of: item))
                .font(.caption2)
                .foregroundStyle(item.failing ? Color.orange : Color.secondary)
        }
        .help("\(item.remote)/\(item.path)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.fileName), \(state(of: item))")
        .accessibilityIdentifier("uploads.item.\(item.fileName)")
    }

    private func state(of item: UploadQueueItem) -> String {
        let size = ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)
        if item.uploading { return "Uploading · \(size)" }
        if item.failing { return "Couldn't upload · \(size)" }
        if item.tries > 0 {
            let wait = max(0, Int(item.retryIn.rounded()))
            return wait > 0 ? "Retrying in \(wait)s · \(size)" : "Retrying · \(size)"
        }
        return "Waiting · \(size)"
    }

    private var failureActions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("These files are safe on this Mac and Enter Space keeps retrying. Save copies to keep them somewhere you choose.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button {
                    chooseFolderAndSave()
                } label: {
                    Text(saving ? "Saving…" : "Save Copies…").font(.caption)
                }
                .disabled(saving)
                .accessibilityIdentifier("uploads.saveCopies")
                Spacer()
            }
        }
    }

    private func savedNote(_ result: UploadRescueResult) -> some View {
        HStack(spacing: 6) {
            Image(systemName: result.skipped.isEmpty ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(result.skipped.isEmpty ? Color.green : Color.orange)
            Text(savedText(result))
                .font(.caption2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Show") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: result.dest, isDirectory: true)])
            }
            .font(.caption2)
            .buttonStyle(.link)
        }
    }

    private func savedText(_ result: UploadRescueResult) -> String {
        let n = result.rescued.count
        var text = "Saved \(n) \(n == 1 ? "file" : "files"), folders kept."
        if !result.skipped.isEmpty {
            text += " \(result.skipped.count) couldn't be saved."
        }
        return text
    }

    private func chooseFolderAndSave() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Save Copies Here"
        panel.message = "Choose where to save copies of the files that couldn't upload. Their folders are kept."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        saving = true
        Task {
            let started = folder.startAccessingSecurityScopedResource()
            defer { if started { folder.stopAccessingSecurityScopedResource() } }
            // A dated subfolder, so a second save never mixes with the first.
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let destination = folder.appendingPathComponent("Recovered Uploads \(stamp)", isDirectory: true)
            saved = await monitor.saveCopies(to: destination, onlyFailing: true)
            saving = false
        }
    }
}
#endif
