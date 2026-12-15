//
//  TimelineScrubber.swift
//  Enter Space
//
//  Visual timeline with snapshot markers for Time Portal
//

import SwiftUI

// MARK: - Stop

/// One instant the scrubber is allowed to stop on.
///
/// WHY THE SCRUBBER STOPPED SPEAKING `BackupSnapshot`
/// -------------------------------------------------
/// The control was born inside the per-destination Time Portal, where the stops
/// are dated backup directories on ONE remote, so `[BackupSnapshot]` was the
/// obvious model. The unified, cross-destination portal asks the same question
/// of a set of destinations at once: its stops are the UNION of run boundaries
/// across every sync protecting the folder in view, and those are bare `Date`s
/// belonging to no single backup directory. Synthesising fake `BackupSnapshot`s
/// to feed them in would have meant inventing a `path` and a `BackupSource` for
/// instants that have neither — a lie in a data model, told to satisfy a view.
///
/// So the scrubber now takes stops. `BackupSnapshot` keeps its own initialiser
/// below and the existing Time Portal is untouched.
struct TimelineStop: Identifiable, Hashable {

    /// Stable across refreshes — the selection survives a re-query. Never a
    /// `UUID()` minted per render, which would reset the thumb on every reload.
    let id: String
    let timestamp: Date
    /// Primary label ("12 Mar 2026 at 14:30", or "Now").
    let title: String
    /// Secondary label, shown parenthesised. Usually the relative time.
    let subtitle: String?

    init(id: String, timestamp: Date, title: String, subtitle: String? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.title = title
        self.subtitle = subtitle
    }

    /// A recorded backup run. `timeIntervalSince1970` is the identity because
    /// two destinations finishing at the same instant ARE one stop.
    static func run(_ date: Date) -> TimelineStop {
        TimelineStop(id: "run-\(date.timeIntervalSince1970)",
                     timestamp: date,
                     title: Self.absolute.string(from: date),
                     subtitle: Self.relative.localizedString(for: date, relativeTo: Date()))
    }

    /// The live state. A real answer, not a shortcut: any instant at or after
    /// the newest run reconstructs to the destination as it stands right now, so
    /// "Now" is a point on this timeline rather than an escape from it.
    static let nowID = "now"

    static func now(_ anchor: Date) -> TimelineStop {
        TimelineStop(id: nowID, timestamp: anchor, title: "Now", subtitle: nil)
    }

    private static let absolute: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()
}

// MARK: - Scrubber

/// Timeline of BACKUP RUNS.
///
/// WHY THE THUMB ALWAYS SNAPS
/// --------------------------
/// The markers are run boundaries — the only instants at which the destination
/// changed. Everything between two runs resolves to the same tree, so a
/// scrubber that let you settle between them would be offering a resolution the
/// backup does not have: you would drag to "Tuesday afternoon", get Monday
/// night's tree, and reasonably conclude the tool is lying. `selectedDate` is
/// therefore never set to a free position; the drag continuously resolves to
/// the nearest stop and the thumb animates onto it when released.
///
/// When the catalog is open, the stops are built from
/// `PointInTimeResolver.timelinePoints(syncID:)` — every run the catalog knows,
/// including ones whose dated directory has since been pruned. Without a
/// catalog it falls back to the dated directories that still exist, which is
/// retention's leftovers rather than the real history. The unified portal
/// instead passes `UnifiedRecoveryIndex.timelinePoints(sourcePath:)`, the union
/// of those boundaries across every destination protecting the folder in view.
///
/// STOPS ARE NEWEST-FIRST. `stops.first` is the newest and `stops.last` the
/// oldest, matching `VersionIndex.snapshots` and the resolver's own ordering.
struct TimelineScrubber: View {

    let stops: [TimelineStop]
    @Binding var selectedStopID: String?
    @Binding var selectedDate: Date
    /// Overrides the trailing "N runs" caption when the stops are something
    /// else — the unified portal's are drawn from several destinations at once,
    /// so "12 runs" would understate what the timeline is made of.
    var stopsCaption: String?

    /// PRIMARY.
    init(stops: [TimelineStop],
         selectedStopID: Binding<String?>,
         selectedDate: Binding<Date>,
         stopsCaption: String? = nil) {
        self.stops = stops
        self._selectedStopID = selectedStopID
        self._selectedDate = selectedDate
        self.stopsCaption = stopsCaption
    }

    /// COMPATIBILITY. The per-destination Time Portal browses dated backup
    /// directories and binds a `BackupSnapshot?`; it must keep compiling and
    /// behaving exactly as before. Everything this does is project the
    /// snapshots onto stops and project the selection back, so the two entry
    /// points cannot drift.
    init(snapshots: [BackupSnapshot],
         selectedSnapshot: Binding<BackupSnapshot?>,
         selectedDate: Binding<Date>) {
        self.stops = snapshots.map {
            TimelineStop(id: $0.id.uuidString,
                         timestamp: $0.timestamp,
                         title: $0.formattedTimestamp,
                         subtitle: $0.relativeTimestamp)
        }
        self._selectedStopID = Binding(
            get: { selectedSnapshot.wrappedValue?.id.uuidString },
            set: { newValue in
                selectedSnapshot.wrappedValue = snapshots.first { $0.id.uuidString == newValue }
            })
        self._selectedDate = selectedDate
        self.stopsCaption = nil
    }

    @State private var scrubberPosition: CGFloat = 1.0
    @GestureState private var isDragging = false

    private let markerSize: CGFloat = 12
    private let trackHeight: CGFloat = 4
    private let controlHeight: CGFloat = 24
    private let thumbSize: CGFloat = 20
    private var thumbRadius: CGFloat { thumbSize / 2 }

    private var selectedStop: TimelineStop? {
        guard let selectedStopID else { return nil }
        return stops.first { $0.id == selectedStopID }
    }

    /// Index of current stop in the newest-first array
    private var currentIndex: Int? {
        guard let selectedStopID else { return nil }
        return stops.firstIndex { $0.id == selectedStopID }
    }

    /// Can navigate to older stop
    private var canGoOlder: Bool {
        guard let index = currentIndex else { return false }
        return index < stops.count - 1
    }

    /// Can navigate to newer stop
    private var canGoNewer: Bool {
        guard let index = currentIndex else { return false }
        return index > 0
    }

    var body: some View {
        VStack(spacing: 8) {
            // Selected date display
            HStack {
                if let stop = selectedStop {
                    Text(stop.title)
                        .font(.headline)
                    if let subtitle = stop.subtitle {
                        Text("(\(subtitle))")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                } else {
                    Text("Select a backup point")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                Spacer()
                // Name what the stops actually are, so the scrubber doesn't
                // read as a continuous timeline.
                Text(stopsCaption ?? String(localized: "\(stops.count) runs"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            // Timeline track with markers and navigation arrows
            HStack(spacing: 8) {
                // Left arrow (older)
                Button {
                    navigateToOlder()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(canGoOlder ? .accentColor : .secondary.opacity(0.3))
                        .frame(width: 24, height: controlHeight)
                }
                .buttonStyle(.plain)
                .disabled(!canGoOlder)
                HStack {
                    // Timeline track
                    GeometryReader { geo in
                        let w = geo.size.width
                        let h = geo.size.height
                        
                        // Thumb center position: moves from thumbRadius to (w - thumbRadius)
                        // so thumb edges stay within 0 to w
                        let thumbX = thumbRadius + scrubberPosition * (w - thumbSize)
                        
                        ZStack {
                            // Track background
                            Capsule()
                                .fill(Color.secondary.opacity(0.2))
                                .frame(width: w, height: trackHeight)
                                .position(x: w / 2, y: h / 2)
                            
                            // Fill - from left edge to thumb center
                            Capsule()
                                .fill(Color.accentColor.opacity(0.5))
                                .frame(width: max(thumbX, 1), height: trackHeight)
                                .position(x: thumbX / 2, y: h / 2)
                            
                            // Stop markers
                            ForEach(stops) { stop in
                                let normalized = normalizedPosition(of: stop)
                                let markerX = thumbRadius + normalized * (w - thumbSize)

                                Circle()
                                    .fill(selectedStopID == stop.id ? Color.accentColor : Color.secondary)
                                    .frame(width: markerSize, height: markerSize)
                                    .overlay {
                                        if selectedStopID == stop.id {
                                            Circle()
                                                .stroke(Color.accentColor, lineWidth: 2)
                                                .frame(width: markerSize + 4, height: markerSize + 4)
                                        }
                                    }
                                    .position(x: markerX, y: h / 2)
                                    .help(stop.title)
                                    .onTapGesture {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            selectedStopID = stop.id
                                            selectedDate = stop.timestamp
                                            scrubberPosition = normalized
                                        }
                                    }
                            }
                            
                            // Draggable thumb
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: thumbSize, height: thumbSize)
                                .shadow(color: .black.opacity(0.2), radius: 2, x: 0, y: 1)
                                .position(x: thumbX, y: h / 2)
                                .gesture(
                                    DragGesture(coordinateSpace: .named("timeline"))
                                        .updating($isDragging) { _, state, _ in
                                            state = true
                                        }
                                        .onChanged { value in
                                            // x is now in timeline coordinate space (0 to w)
                                            let x = min(max(value.location.x, 0), w)
                                            scrubberPosition = (x - thumbRadius) / (w - thumbSize)
                                            if let closest = findClosestStop(at: scrubberPosition),
                                               closest.id != selectedStopID {
                                                // Guarded on CHANGE: the unified
                                                // portal re-queries the catalog
                                                // from this binding, and firing
                                                // it per drag tick would spawn a
                                                // cancelled query per pixel.
                                                selectedStopID = closest.id
                                                selectedDate = closest.timestamp
                                            }
                                        }
                                        .onEnded { _ in
                                            if let stop = selectedStop {
                                                withAnimation(.easeOut(duration: 0.15)) {
                                                    scrubberPosition = normalizedPosition(of: stop)
                                                }
                                            }
                                        }
                                )
                                .scaleEffect(1.0)
                                .animation(.easeInOut(duration: 0.1), value: isDragging)
                        }
                        .coordinateSpace(name: "timeline")
                    }
                    .frame(height: controlHeight)
                }

                // Right arrow (newer)
                Button {
                    navigateToNewer()
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(canGoNewer ? .accentColor : .secondary.opacity(0.3))
                        .frame(width: 24, height: controlHeight)
                }
                .buttonStyle(.plain)
                .disabled(!canGoNewer)
            }

            // Date range labels
            HStack {
                if let oldest = stops.last {
                    Text(formatShortDate(oldest.timestamp))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if let newest = stops.first {
                    Text(formatShortDate(newest.timestamp))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 32)
        }
        .padding(.vertical, 8)
        .onAppear {
            if let selectedStop {
                scrubberPosition = normalizedPosition(of: selectedStop)
            } else if let newest = stops.first {
                selectedStopID = newest.id
                selectedDate = newest.timestamp
                scrubberPosition = 1.0
            }
        }
        .onChange(of: selectedStopID) { _, _ in
            if let selectedStop {
                scrubberPosition = normalizedPosition(of: selectedStop)
            }
        }
        // The stop set changes under the control when the unified portal walks
        // into a folder protected by a different set of destinations. Without
        // this the thumb keeps the position it had on the OLD scale.
        .onChange(of: stops) { _, _ in
            if let selectedStop {
                scrubberPosition = normalizedPosition(of: selectedStop)
            }
        }
    }

    /// Navigate to the next older stop
    private func navigateToOlder() {
        guard let index = currentIndex, index < stops.count - 1 else { return }
        select(stops[index + 1])
    }

    /// Navigate to the next newer stop
    private func navigateToNewer() {
        guard let index = currentIndex, index > 0 else { return }
        select(stops[index - 1])
    }

    private func select(_ stop: TimelineStop) {
        withAnimation(.easeInOut(duration: 0.2)) {
            selectedStopID = stop.id
            selectedDate = stop.timestamp
            scrubberPosition = normalizedPosition(of: stop)
        }
    }

    /// Get normalized position (0-1) for a stop
    private func normalizedPosition(of stop: TimelineStop) -> CGFloat {
        guard let oldest = stops.last, let newest = stops.first else {
            return 0.5
        }

        // Handle single stop
        if oldest.id == newest.id {
            return 0.5
        }

        let totalRange = newest.timestamp.timeIntervalSince(oldest.timestamp)
        guard totalRange > 0 else { return 0.5 }
        let offset = stop.timestamp.timeIntervalSince(oldest.timestamp)

        return min(max(offset / totalRange, 0), 1)
    }

    /// Find closest stop to a normalized scrubber position (0-1)
    private func findClosestStop(at normalizedPosition: CGFloat) -> TimelineStop? {
        var closest: TimelineStop?
        var minDistance: CGFloat = .infinity

        for stop in stops {
            let distance = abs(self.normalizedPosition(of: stop) - normalizedPosition)
            if distance < minDistance {
                minDistance = distance
                closest = stop
            }
        }

        return closest
    }

    /// Format date for range labels
    private func formatShortDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter.string(from: date)
    }
}

// MARK: - Compact Timeline for Inline Use

struct CompactTimelineScrubber: View {
    let snapshots: [BackupSnapshot]
    @Binding var selectedSnapshot: BackupSnapshot?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(snapshots) { snapshot in
                    Button {
                        selectedSnapshot = snapshot
                    } label: {
                        VStack(spacing: 2) {
                            Text(formatCompactDate(snapshot.timestamp))
                                .font(.caption2)
                            Text(formatCompactTime(snapshot.timestamp))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            selectedSnapshot?.id == snapshot.id
                                ? Color.accentColor.opacity(0.2)
                                : Color.secondary.opacity(0.1)
                        )
                        .cornerRadius(6)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(
                                    selectedSnapshot?.id == snapshot.id
                                        ? Color.accentColor
                                        : Color.clear,
                                    lineWidth: 1
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
        }
    }

    private func formatCompactDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter.string(from: date)
    }

    private func formatCompactTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

// Note: Previews removed due to Xcode JIT preview infrastructure crashes with this app's dependencies
