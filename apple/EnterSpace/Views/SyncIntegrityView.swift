//
//  SyncIntegrityView.swift
//  EnterSpace
//
//  One sync's integrity report: run a check, see what is missing or wrong,
//  repair it, and choose whether any of that happens on a schedule.
//

import SwiftUI

struct SyncIntegrityView: View {
    let syncID: UUID

    @ObservedObject private var service: SyncIntegrityService
    @ObservedObject private var syncManager = ScheduledSyncManager.shared
    @State private var selectedReportID: UUID?
    @State private var expandedKinds: Set<IntegrityIssue.Kind> = []
    @Environment(\.dismiss) private var dismiss

    @MainActor init(syncID: UUID, service: SyncIntegrityService? = nil) {
        self.syncID = syncID
        self._service = ObservedObject(wrappedValue: service ?? .shared)
    }

    private var sync: ScheduledSync? { syncManager.scheduledSyncs.first { $0.id == syncID } }
    private var reports: [IntegrityReport] { service.reports(for: syncID) }
    private var shown: IntegrityReport? {
        if let id = selectedReportID, let r = reports.first(where: { $0.id == id }) { return r }
        return reports.first
    }
    private var busyText: String? { service.activity[syncID] }
    private var isRunningSync: Bool { syncManager.isRunning(syncID: syncID) }

    var body: some View {
        NavigationStack {
            List {
                summarySection
                if let report = shown, report.failure == nil || !report.issues.isEmpty {
                    issuesSections(report)
                }
                scheduleSection
                if reports.count > 1 { historySection }
            }
            #if os(macOS)
            .listStyle(.inset)
            #endif
            .navigationTitle("Integrity")
            #if !os(macOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 560)
        #endif
    }

    // MARK: Summary

    @ViewBuilder
    private var summarySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 14) {
                    Image(systemName: headline.symbol)
                        .font(.system(size: 34))
                        .foregroundStyle(headline.color)
                        .frame(width: 40)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(headline.title).font(.headline)
                        if let detail = headline.detail {
                            Text(detail).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }

                if let busyText {
                    progressBlock(service.progress[syncID] ?? IntegrityProgress(phase: busyText))
                } else if let sync, !SyncIntegrityService.supports(sync) {
                    Text("Move and two-way syncs can't be checked this way: a move deletes its source, and a two-way sync has no single side that must contain everything.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 10) {
                        Button {
                            guard let sync else { return }
                            Task { await service.verify(sync) }
                        } label: {
                            iconLabel(reports.isEmpty ? "Check Now" : "Check Again", "checkmark.shield")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isRunningSync || sync == nil)

                        if let report = shown, !report.openIssues.isEmpty, report.failure == nil {
                            Button {
                                Task { await service.repair(reportID: report.id) }
                            } label: {
                                iconLabel("Repair \(report.openIssues.count)", "wrench.and.screwdriver")
                            }
                            .buttonStyle(.bordered)
                            .disabled(isRunningSync)
                        }
                    }
                    if isRunningSync {
                        Text("This sync is running. Checks and repairs wait until it finishes.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 6)
        }
    }

    private var headline: Headline {
        Self.headline(busy: busyText != nil, syncName: sync?.name, report: shown)
    }

    struct Headline {
        var symbol: String
        var color: Color
        var title: String
        var detail: String?
    }

    /// The summary card's icon, colour and text for the current state. Pure, so the states are
    /// testable without hosting the screen.
    static func headline(busy: Bool, syncName: String?, report: IntegrityReport?,
                         now: Date = Date()) -> Headline {
        if busy {
            return Headline(symbol: "shield.lefthalf.filled", color: .accentColor,
                            title: syncName.map { "Checking \($0)" } ?? "Checking",
                            detail: "Nothing is changed while a check runs.")
        }
        guard let report else {
            return Headline(symbol: "shield.lefthalf.filled", color: .secondary, title: "Not checked yet",
                            detail: "A check compares what's at the destination with what should be there. It doesn't change anything.")
        }
        let when = report.finishedAt.map { Self.relative($0, now: now) } ?? "just now"
        let checked = report.checked > 0 ? "\(report.checked.formatted()) files checked · " : ""
        if let failure = report.failure, report.issues.isEmpty {
            return Headline(symbol: "exclamationmark.triangle.fill", color: .orange,
                            title: "The check couldn't finish", detail: failure)
        }
        if report.isClean {
            return Headline(symbol: "checkmark.seal.fill", color: .green,
                            title: "Everything is where it should be",
                            detail: "\(checked)\(when)\(report.repairState == .finished ? " · repaired" : "")")
        }
        let n = report.totalProblemCount
        return Headline(symbol: "exclamationmark.triangle.fill", color: .orange,
                        title: "\(n.formatted()) item\(n == 1 ? "" : "s") missing or wrong",
                        detail: "\(checked)\(when)")
    }

    /// Icon + title. `Label` inside a List row on iOS drops its icon under a
    /// button style, so the pair is spelled out.
    private func iconLabel(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
            Text(title)
        }
    }

    private func progressBlock(_ p: IntegrityProgress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(p.phase).font(.subheadline.weight(.medium))
                Spacer()
                // A percentage only once the total is final; before that the bar just moves.
                if let fraction = p.fraction {
                    Text(fraction.formatted(.percent.precision(.fractionLength(0))))
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if let fraction = p.fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            HStack(alignment: .firstTextBaseline) {
                if let line = p.countLine {
                    Text(line).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                if let left = p.remaining {
                    Text(Self.timeLeft(left)).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let detail = p.detail {
                Text(detail).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let estimate = p.estimateLine {
                Text(estimate).font(.footnote).foregroundStyle(.secondary)
            }
            HStack {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text("Elapsed \(Self.clock(context.date.timeIntervalSince(p.startedAt)))")
                        .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Button(service.isCancelling(syncID) ? "Cancelling…" : "Cancel", role: .cancel) {
                    service.cancel(syncID)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(service.isCancelling(syncID))
            }
        }
        .animation(.default, value: p.fraction)
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let s = Int(max(0, seconds))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    static func timeLeft(_ seconds: TimeInterval) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = seconds >= 3600 ? [.hour, .minute] : (seconds >= 60 ? [.minute] : [.second])
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 2
        return (f.string(from: max(1, seconds.rounded())) ?? "") + " left"
    }

    // MARK: Issues

    @ViewBuilder
    private func issuesSections(_ report: IntegrityReport) -> some View {
        let grouped = Dictionary(grouping: report.issues, by: \.kind)
        let order: [IntegrityIssue.Kind] = [.missing, .sizeMismatch, .contentMismatch, .sidecarMissing, .unreadable]
        let kinds = order.filter { grouped[$0] != nil }
        if !kinds.isEmpty {
            Section("What was found") {
                ForEach(kinds, id: \.self) { kind in
                    let rows = grouped[kind] ?? []
                    let open = rows.filter { !$0.repaired }.count
                    DisclosureGroup(isExpanded: Binding(
                        get: { expandedKinds.contains(kind) },
                        set: { if $0 { expandedKinds.insert(kind) } else { expandedKinds.remove(kind) } }
                    )) {
                        ForEach(rows.prefix(100)) { issue in
                            issueRow(issue)
                        }
                        if rows.count > 100 {
                            Text("and \(rows.count - 100) more")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    } label: {
                        HStack {
                            Text(kind.title)
                            Spacer()
                            Text(open == 0 ? "all repaired" : "\(open)")
                                .foregroundStyle(open == 0 ? .green : .secondary)
                                .monospacedDigit()
                        }
                    }
                }
                if report.droppedIssues > 0 {
                    Text("\(report.droppedIssues.formatted()) more not listed. Repair, then check again to see the rest.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func issueRow(_ issue: IntegrityIssue) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: issue.repaired ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(issue.repaired ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(issue.path)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(2)
                    .truncationMode(.middle)
                Text(issue.detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Schedule

    private var maintenance: SyncMaintenance { sync?.maintenance ?? SyncMaintenance() }

    private static let intervals: [(label: String, hours: Int?)] = [
        ("Off", nil), ("Daily", 24), ("Every 3 days", 72), ("Weekly", 168), ("Monthly", 720),
    ]

    private func intervalBinding(
        get: @escaping (SyncMaintenance) -> Int?,
        set: @escaping (inout SyncMaintenance, Int?) -> Void
    ) -> Binding<Int> {
        Binding(
            get: { get(maintenance) ?? 0 },
            set: { newValue in
                syncManager.updateMaintenance(syncID: syncID) { m in
                    set(&m, newValue == 0 ? nil : newValue)
                }
            }
        )
    }

    @ViewBuilder
    private var scheduleSection: some View {
        if let sync {
            Section {
                if sync.syncType == .photosBackup {
                    Picker("Full backup", selection: intervalBinding(
                        get: { $0.fullBackupEveryHours },
                        set: { m, h in m.fullBackupEveryHours = h; if h != nil { m.lastFullBackupAt = m.lastFullBackupAt ?? Date() } }
                    )) {
                        ForEach(Self.intervals, id: \.label) { Text($0.label).tag($0.hours ?? 0) }
                    }
                }
                if SyncIntegrityService.supports(sync) {
                    Picker("Integrity check", selection: intervalBinding(
                        get: { $0.integrityCheckEveryHours },
                        set: { m, h in m.integrityCheckEveryHours = h; if h != nil { m.lastIntegrityCheckAt = m.lastIntegrityCheckAt ?? Date() } }
                    )) {
                        ForEach(Self.intervals, id: \.label) { Text($0.label).tag($0.hours ?? 0) }
                    }
                    Toggle("Repair automatically", isOn: Binding(
                        get: { maintenance.autoRepair },
                        set: { v in syncManager.updateMaintenance(syncID: syncID) { $0.autoRepair = v } }
                    ))
                    .disabled(maintenance.integrityCheckEveryHours == nil)
                }
            } header: {
                Text("Schedule")
            } footer: {
                Text(Self.scheduleFooter(for: sync))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static func scheduleFooter(for sync: ScheduledSync) -> String {
        var lines: [String] = []
        if sync.syncType == .photosBackup {
            lines.append("A full backup checks every item in your library against the destination, ignoring what the app remembers, and re-sends anything missing. It reads the whole destination, so weekly or monthly is plenty.")
        }
        lines.append("Checks only read. When something is wrong you get a notification, and with automatic repair the missing items are re-sent right away. Schedules run while Enter Space is open.")
        return lines.joined(separator: "\n\n")
    }

    // MARK: History

    private var historySection: some View {
        Section("Earlier checks") {
            ForEach(reports) { report in
                Button {
                    selectedReportID = report.id
                } label: {
                    HStack {
                        Image(systemName: report.failure != nil && report.issues.isEmpty
                              ? "exclamationmark.triangle" : (report.isClean ? "checkmark.circle" : "exclamationmark.circle"))
                            .foregroundStyle(report.isClean ? .green : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(report.startedAt.formatted(date: .abbreviated, time: .shortened))
                            Text(report.isClean ? "Clean" : "\(report.totalProblemCount) found"
                                 + (report.wasScheduled ? " · scheduled" : ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if report.id == shown?.id { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button(role: .destructive) { service.delete(report.id) } label: {
                        Label("Delete Report", systemImage: "trash")
                    }
                }
            }
        }
    }

    static func relative(_ date: Date, now: Date = Date()) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .full
        return f.localizedString(for: date, relativeTo: now)
    }
}
