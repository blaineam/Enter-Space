//
//  DragSelect.swift
//  Enter Space
//
//  "Hold, then sweep" bulk selection for scrolling lists and grids — the Photos
//  app gesture. In selection mode, press and hold on an item for about a
//  second, then drag: every item the finger passes is marked (or, if the item
//  you started on was already selected, un-marked). Dragging back un-does the
//  sweep, and holding the finger near the top or bottom edge scrolls that way
//  while the sweep keeps selecting.
//
//  Three pieces:
//
//    • `DragSelectLogic`  — pure: which items a sweep covers, how fast the edge
//                           scrolls. Unit tested.
//    • `dragSelectItem(id:store:)` / `dragSelectContainer(...)` — SwiftUI side:
//                           rows report their frames, the container wires up the
//                           gesture.
//    • `DragSelectBridge` — a UIKit long-press recogniser attached to the
//                           ScrollView's underlying UIScrollView. UIKit, not a
//                           SwiftUI gesture, because the sweep must freeze the
//                           scroll view's own pan and drive its offset itself
//                           for the edge auto-scroll, and a SwiftUI gesture
//                           cannot do either reliably.
//
//  iOS only — macOS selects with the pointer (shift/⌘-click, marquee), and the
//  helpers there are no-ops.
//

import SwiftUI

// MARK: - Pure logic

nonisolated enum DragSelectLogic {

    /// The selection while a sweep is in progress.
    ///
    /// `anchor` and `current` are indices into `ordered` (the order the items are
    /// shown in). Everything between them, inclusive and in either direction, is
    /// added to `base` (`select == true`) or removed from it (`select == false`).
    /// Because it is recomputed from `base` every time, dragging back toward the
    /// anchor gives the items back — no per-item bookkeeping.
    static func sweep<ID: Hashable>(
        base: Set<ID>, ordered: [ID], anchor: Int, current: Int, select: Bool
    ) -> Set<ID> {
        guard ordered.indices.contains(anchor), ordered.indices.contains(current) else { return base }
        let covered = ordered[min(anchor, current)...max(anchor, current)]
        return select ? base.union(covered) : base.subtracting(covered)
    }

    /// Points per second to scroll while the finger is in an edge zone: negative
    /// (up) near the top, positive (down) near the bottom, zero in the middle,
    /// faster the closer to — or past — the edge.
    static func edgeScrollVelocity(
        fingerY: CGFloat, viewportHeight: CGFloat,
        edgeZone: CGFloat = 80, maxSpeed: CGFloat = 1100
    ) -> CGFloat {
        guard viewportHeight > 0 else { return 0 }
        let zone = min(edgeZone, viewportHeight / 2)
        if fingerY < zone {
            let depth = min(1, (zone - fingerY) / zone)   // >1 clamps for "past the edge"
            return -maxSpeed * depth * depth
        }
        if fingerY > viewportHeight - zone {
            let depth = min(1, (fingerY - (viewportHeight - zone)) / zone)
            return maxSpeed * depth * depth
        }
        return 0
    }

    /// The item under `point`, or — when the finger is in a gap, past the end, or
    /// on an item that hasn't been laid out yet — the nearest laid-out item, so a
    /// fast sweep never skips a row.
    static func nearestID<ID: Hashable>(to point: CGPoint, in frames: [ID: CGRect]) -> ID? {
        var best: (id: ID, distance: CGFloat)?
        for (id, rect) in frames {
            let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
            // Vertical distance dominates: a sweep moves through rows first.
            let d = dy * 1000 + dx
            if best == nil || d < best!.distance { best = (id, d) }
            if d == 0 { break }
        }
        return best?.id
    }
}

#if os(iOS)

// MARK: - Frame reporting (SwiftUI side)

/// Reference-type store for item frames. A plain class, not @State: frames are
/// read only when a gesture runs, so writing them must never re-render a list.
final class DragSelectFrameStore {
    var frames: [AnyHashable: CGRect] = [:]
}

private struct DragSelectFramesKey: PreferenceKey {
    static let defaultValue: [AnyHashable: CGRect] = [:]
    static func reduce(value: inout [AnyHashable: CGRect], nextValue: () -> [AnyHashable: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

private let dragSelectSpace = "dragSelectContent"

extension View {
    /// Mark this view as one selectable item. Reports its frame, in the
    /// container's space, so the sweep can find it. Cheap when `active` is false.
    func dragSelectItem<ID: Hashable>(id: ID, active: Bool = true) -> some View {
        background {
            if active {
                GeometryReader { geo in
                    Color.clear.preference(
                        key: DragSelectFramesKey.self,
                        value: [AnyHashable(id): geo.frame(in: .named(dragSelectSpace))])
                }
            }
        }
    }

    /// Attach to the CONTENT inside a ScrollView (the LazyVStack / grid whose
    /// children use `dragSelectItem`).
    ///
    /// - `canStart`: gate on where the hold lands (e.g. only on a row's selection
    ///   circle). Receives the point in the container's space and the item under it.
    /// - `selection` / `setSelection`: read and write the host's selected ids.
    func dragSelectContainer<ID: Hashable>(
        enabled: Bool,
        store: DragSelectFrameStore,
        orderedIDs: @escaping () -> [ID],
        selection: @escaping () -> Set<ID>,
        setSelection: @escaping (Set<ID>) -> Void,
        canStart: @escaping (CGPoint, ID) -> Bool = { _, _ in true }
    ) -> some View {
        coordinateSpace(name: dragSelectSpace)
            .onPreferenceChange(DragSelectFramesKey.self) { store.frames = $0 }
            .background(
                DragSelectBridge(
                    enabled: enabled, store: store, orderedIDs: orderedIDs,
                    selection: selection, setSelection: setSelection, canStart: canStart))
    }
}

// MARK: - UIKit bridge

private struct DragSelectBridge<ID: Hashable>: UIViewRepresentable {
    let enabled: Bool
    let store: DragSelectFrameStore
    let orderedIDs: () -> [ID]
    let selection: () -> Set<ID>
    let setSelection: (Set<ID>) -> Void
    let canStart: (CGPoint, ID) -> Bool

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.onAttach = { [weak coordinator = context.coordinator] scrollView in
            coordinator?.attach(to: scrollView)
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    /// Sits behind the content. Its frame IS the content's frame, which is what
    /// ties the SwiftUI named space to UIScrollView content coordinates.
    final class AnchorView: UIView {
        var onAttach: ((UIScrollView) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var node: UIView? = superview
            while let current = node {
                if let scroll = current as? UIScrollView { onAttach?(scroll); return }
                node = current.superview
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: DragSelectBridge
        private weak var scrollView: UIScrollView?
        private var recognizer: UILongPressGestureRecognizer?

        // Sweep state
        private var anchorIndex = 0
        private var baseSelection: Set<ID> = []
        private var selecting = true
        private var ordered: [ID] = []
        private var viewportFingerY: CGFloat = 0
        private var fingerX: CGFloat = 0
        private var link: CADisplayLink?
        private var lastTick: CFTimeInterval = 0

        init(parent: DragSelectBridge) { self.parent = parent }

        func attach(to scroll: UIScrollView) {
            guard scrollView !== scroll else { return }
            if let recognizer, let old = scrollView { old.removeGestureRecognizer(recognizer) }
            let press = UILongPressGestureRecognizer(target: self, action: #selector(handle(_:)))
            press.minimumPressDuration = 0.7
            press.allowableMovement = 14
            press.delegate = self
            scroll.addGestureRecognizer(press)
            scrollView = scroll
            recognizer = press
        }

        // The anchor view's origin in scroll-view content coordinates: row frames
        // are measured in the content's own space, so add this to compare.
        private func contentOrigin() -> CGPoint {
            guard let scrollView, let anchor = scrollView.subviews.isEmpty ? nil : findAnchor(in: scrollView) else { return .zero }
            return anchor.convert(CGPoint.zero, to: scrollView)
        }

        private func findAnchor(in root: UIView) -> UIView? {
            if root is AnchorView { return root }
            for sub in root.subviews { if let hit = findAnchor(in: sub) { return hit } }
            return nil
        }

        /// Item frames translated into scroll-view content coordinates.
        private func frames() -> [ID: CGRect] {
            let origin = contentOrigin()
            var out: [ID: CGRect] = [:]
            out.reserveCapacity(parent.store.frames.count)
            for (key, rect) in parent.store.frames {
                if let id = key.base as? ID { out[id] = rect.offsetBy(dx: origin.x, dy: origin.y) }
            }
            return out
        }

        // MARK: Delegate

        func gestureRecognizerShouldBegin(_ gr: UIGestureRecognizer) -> Bool {
            guard parent.enabled, let scrollView else { return false }
            let point = gr.location(in: scrollView)
            let table = frames()
            guard let id = hit(point, in: table) else { return false }
            let origin = contentOrigin()
            return parent.canStart(CGPoint(x: point.x - origin.x, y: point.y - origin.y), id)
        }

        /// Taps and the like may coexist with the hold. PANS may not: once the hold
        /// has begun, a pan (the scroll view's own, or an enclosing split view's
        /// "drag content to reveal the sidebar") must not start and fight the
        /// sweep. Before the hold completes this changes nothing — movement past
        /// `allowableMovement` fails our recogniser and the pan wins, so ordinary
        /// scrolling is untouched.
        func gestureRecognizer(_ gr: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            !(other is UIPanGestureRecognizer)
        }

        /// The item the point is actually ON (the sweep's start must be a real hit,
        /// not "nearest").
        private func hit(_ point: CGPoint, in table: [ID: CGRect]) -> ID? {
            table.first(where: { $0.value.contains(point) })?.key
        }

        // MARK: Gesture

        @objc private func handle(_ gr: UILongPressGestureRecognizer) {
            guard let scrollView else { return }
            let point = gr.location(in: scrollView)
            switch gr.state {
            case .began:
                ordered = parent.orderedIDs()
                orderedIndex = Dictionary(
                    ordered.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
                lastOrderRefresh = CACurrentMediaTime()
                let table = frames()
                guard let id = hit(point, in: table), let index = orderedIndex[id] else {
                    gr.isEnabled = false; gr.isEnabled = true
                    return
                }
                baseSelection = parent.selection()
                anchorIndex = index
                selecting = !baseSelection.contains(id)
                // Freeze the scroll view's own pan; the sweep drives the offset.
                scrollView.isScrollEnabled = false
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                updateFinger(point, in: scrollView)
                applySweep(at: point, table: table)
                startLink()
            case .changed:
                updateFinger(point, in: scrollView)
                applySweep(at: point, table: frames())
            case .ended, .cancelled, .failed:
                stopLink()
                scrollView.isScrollEnabled = true
            default: break
            }
        }

        private func updateFinger(_ point: CGPoint, in scrollView: UIScrollView) {
            viewportFingerY = point.y - scrollView.contentOffset.y
            fingerX = point.x
        }

        private var orderedIndex: [ID: Int] = [:]
        private var lastOrderRefresh: CFTimeInterval = 0

        /// The host's ordered ids can GROW during a sweep (a lazily-paged grid only
        /// knows the sections it has loaded so far). Re-read them when the finger
        /// lands on an id we haven't seen — at most a few times a second, since
        /// building the list can be large.
        private func index(of id: ID) -> Int? {
            if let hit = orderedIndex[id] { return hit }
            let now = CACurrentMediaTime()
            guard now - lastOrderRefresh > 0.25 else { return nil }
            lastOrderRefresh = now
            ordered = parent.orderedIDs()
            orderedIndex = Dictionary(
                ordered.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
            return orderedIndex[id]
        }

        private func applySweep(at point: CGPoint, table: [ID: CGRect]) {
            guard let id = DragSelectLogic.nearestID(to: point, in: table),
                  let current = index(of: id) else { return }
            parent.setSelection(DragSelectLogic.sweep(
                base: baseSelection, ordered: ordered,
                anchor: anchorIndex, current: current, select: selecting))
        }

        // MARK: Edge auto-scroll

        private func startLink() {
            stopLink()
            lastTick = CACurrentMediaTime()
            let l = CADisplayLink(target: self, selector: #selector(tick))
            l.add(to: .main, forMode: .common)
            link = l
        }

        private func stopLink() { link?.invalidate(); link = nil }

        @objc private func tick() {
            guard let scrollView else { stopLink(); return }
            let now = CACurrentMediaTime()
            let dt = min(now - lastTick, 0.05)
            lastTick = now

            let velocity = DragSelectLogic.edgeScrollVelocity(
                fingerY: viewportFingerY, viewportHeight: scrollView.bounds.height)
            guard velocity != 0 else { return }

            let minY = -scrollView.adjustedContentInset.top
            let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            let next = min(max(scrollView.contentOffset.y + velocity * dt, minY), maxY)
            guard next != scrollView.contentOffset.y else { return }
            scrollView.contentOffset.y = next
            // The finger hasn't moved on screen, but the content under it has.
            let point = CGPoint(x: fingerX, y: viewportFingerY + next)
            applySweep(at: point, table: frames())
        }

        deinit { MainActor.assumeIsolated { link?.invalidate() } }
    }
}

#else

// macOS selects with the pointer; these exist so shared view code compiles.
final class DragSelectFrameStore {}

extension View {
    func dragSelectItem<ID: Hashable>(id: ID, active: Bool = true) -> some View { self }
    func dragSelectContainer<ID: Hashable>(
        enabled: Bool,
        store: DragSelectFrameStore,
        orderedIDs: @escaping () -> [ID],
        selection: @escaping () -> Set<ID>,
        setSelection: @escaping (Set<ID>) -> Void,
        canStart: @escaping (CGPoint, ID) -> Bool = { _, _ in true }
    ) -> some View { self }
}

#endif
