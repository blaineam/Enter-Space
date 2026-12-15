//
//  PhotosSelectionModel.swift
//  Enter Space
//
//  Multi-select state + bulk actions (Delete / Share) for the Photos
//  Library timeline grid, modelled on macOS Photos / Finder:
//
//    • plain click  → open (handled by the grid; selection stays cleared)
//    • Cmd-click    → toggle one item
//    • Shift-click  → extend a contiguous range from the anchor
//    • Cmd+A        → select every currently-laid-out item (macOS)
//    • Escape       → clear the selection (macOS)
//    • iOS          → an explicit "Select" edit mode toggles selection on tap
//
//  The model is @MainActor and observable so the toolbar count, the per-cell
//  checkmarks, and the enclosing view all react instantly.
//
//  iOS/macOS only — excluded from the EnterSpaceTV target (membership
//  exception + the `#if !os(tvOS)` guard below), like the rest of
//  PhotosLibrary/.
//

#if !os(tvOS)

import SwiftUI

@MainActor
final class PhotosSelectionModel: ObservableObject {

    /// Selected item ids.
    @Published private(set) var selected: Set<MediaIndexItem.ID> = []

    /// iOS edit mode. On macOS selection is always available (modifier-driven);
    /// on iOS the grid needs an explicit toggle so a plain tap still opens.
    @Published var isEditing = false

    /// Lazily-built ordered snapshot of every item the grid currently has
    /// laid out, in visual order. Range (shift-click), select-all and
    /// `selectedItems` operate over this.
    ///
    /// PULL, not push. The timeline used to PUSH a freshly flattened copy of
    /// every resident item into this model from its `body` — rebuilt (and
    /// compared element-by-element by SwiftUI) on every body evaluation,
    /// which includes every scroll frame. Field logs caught a 20 s main-thread
    /// stall inside that `Array<MediaIndexItem> ==` while scrolling during a
    /// thumbnail load + remote scan. Now the timeline hands over a provider
    /// closure once and the snapshot is only built when a selection operation
    /// actually needs it.
    var orderProvider: (() -> [MediaIndexItem])?
    var orderedItems: [MediaIndexItem] { orderProvider?() ?? [] }

    /// Fixed snapshot (tests, and hosts whose item list is already in hand).
    func updateOrder(_ items: [MediaIndexItem]) {
        orderProvider = { items }
    }

    /// Anchor for shift-click range selection (last single/toggle target).
    private var anchorID: MediaIndexItem.ID?

    var count: Int { selected.count }
    var hasSelection: Bool { !selected.isEmpty }

    func isSelected(_ id: MediaIndexItem.ID) -> Bool { selected.contains(id) }

    /// Resolved item models for the current selection, in visual order.
    var selectedItems: [MediaIndexItem] {
        orderedItems.filter { selected.contains($0.id) }
    }

    // MARK: - Selection ops

    /// Toggle a single item (Cmd-click / iOS edit-mode tap).
    func toggle(_ item: MediaIndexItem) {
        if selected.contains(item.id) {
            selected.remove(item.id)
        } else {
            selected.insert(item.id)
        }
        anchorID = item.id
    }

    /// Select exactly this one item and make it the anchor.
    func selectOnly(_ item: MediaIndexItem) {
        selected = [item.id]
        anchorID = item.id
    }

    /// Extend a contiguous range from the anchor to `item` (Shift-click).
    func extend(to item: MediaIndexItem) {
        let ordered = orderedItems
        let indexByID = Dictionary(
            ordered.enumerated().map { ($0.element.id, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        guard let anchor = anchorID,
              let a = indexByID[anchor],
              let b = indexByID[item.id] else {
            // No usable anchor — behave like a single toggle-on.
            selected.insert(item.id)
            anchorID = item.id
            return
        }
        let range = min(a, b)...max(a, b)
        for i in range where ordered.indices.contains(i) {
            selected.insert(ordered[i].id)
        }
    }

    /// Replace the selection wholesale — the hold-and-sweep gesture recomputes
    /// the whole set on every finger move (see DragSelect.swift).
    func setSelected(_ ids: Set<MediaIndexItem.ID>) {
        guard ids != selected else { return }
        selected = ids
    }

    /// Select every currently-laid-out item (Cmd+A).
    func selectAll() {
        let ordered = orderedItems
        selected = Set(ordered.map(\.id))
        anchorID = ordered.last?.id
    }

    func clear() {
        selected.removeAll()
        anchorID = nil
    }

    /// Remove ids from the selection (after a successful delete).
    func remove(ids: [MediaIndexItem.ID]) {
        for id in ids { selected.remove(id) }
    }
}

#endif
