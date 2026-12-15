//
//  BridgeItemTable.swift
//  EnterSpaceFSKit
//
//  The items the volume holds, and how they survive a restart of the bridge.
//
//  An item id belongs to the bridge that issued it. When the main app restarts,
//  the module and the kernel keep their items, but the new bridge refuses every
//  old id with ESTALE before doing anything (rclone-fork `Server.dispatch`).
//  This table then finds the item again the only way that can mean the same
//  thing: by its own name in its own parent folder.
//
//  No FSKit dependency, so EnterSpaceTests links this file and drives it
//  against a real client.
//

import Foundation

/// What the table needs to know about an item.
protocol BridgeTracked: AnyObject {
    /// The id the item is addressed by on the bridge that issued it.
    var bridgeID: UInt64 { get set }
    var isDir: Bool { get }
    /// The folder the item was last seen in, and its name there as the bridge
    /// knows it. Both nil for the root, and for an item that has been removed
    /// or renamed over.
    var bridgeParent: Self? { get set }
    var bridgeName: String? { get set }
    /// Opened for writing, or written to, and not yet closed. Such an item is
    /// never moved to another bridge's id: what was written may have gone with
    /// the old bridge, and carrying on would store the rest as if it had not.
    var hasUnsavedWrites: Bool { get set }
    /// Take the metadata the bridge reported.
    func update(_ info: BridgeItem)
}

final class BridgeItemTable<Item: BridgeTracked> {
    private struct Place: Hashable {
        let parent: ObjectIdentifier
        let name: String
    }

    let root: Item
    private var byID: [UInt64: Item] = [:]
    private var byPlace: [Place: Item] = [:]
    private let lock = NSLock()
    private let lookup: (_ dirID: UInt64, _ name: String) throws -> BridgeItem

    init(root: Item, lookup: @escaping (UInt64, String) throws -> BridgeItem) {
        self.root = root
        self.lookup = lookup
        byID[root.bridgeID] = root
    }

    /// Whether two ids were issued by different bridges. The high half of an id
    /// is the issuing bridge's.
    static func fromDifferentBridges(_ a: UInt64, _ b: UInt64) -> Bool {
        a >> 32 != b >> 32
    }

    // MARK: - Finding items

    func item(id: UInt64) -> Item? {
        lock.lock(); defer { lock.unlock() }
        return byID[id]
    }

    /// The item already held for `info`, listed in `parent`, if any.
    func existing(for info: BridgeItem, in parent: Item) -> Item? {
        lock.lock(); defer { lock.unlock() }
        return byID[info.id] ?? earlierItem(for: info, named: info.name, in: parent)
    }

    /// The item for what the bridge answered about `name` in `parent`, made
    /// with `make` if none is held. An item held from an earlier bridge under
    /// that name is the same item, so the kernel gets the object it has.
    func item(for info: BridgeItem, named name: String, in parent: Item,
              make: (BridgeItem) -> Item) -> Item {
        lock.lock(); defer { lock.unlock() }
        if let held = byID[info.id] ?? earlierItem(for: info, named: name, in: parent) {
            repoint(held, to: info)
            place(held, named: name, in: parent)
            return held
        }
        let created = make(info)
        byID[info.id] = created
        place(created, named: name, in: parent)
        return created
    }

    /// The item for something just created. It is new, whatever was held under
    /// its name before.
    func newItem(for info: BridgeItem, named name: String, in parent: Item,
                 make: (BridgeItem) -> Item) -> Item {
        lock.lock()
        if let previous = byPlace[Place(parent: ObjectIdentifier(parent), name: name)] {
            unplace(previous)
        }
        lock.unlock()
        return item(for: info, named: name, in: parent, make: make)
    }

    // MARK: - Changes

    /// `item` was renamed and the bridge now reports it as `info`.
    func move(_ item: Item, to info: BridgeItem, named name: String, in parent: Item) {
        lock.lock(); defer { lock.unlock() }
        unplace(item)
        if !(item.hasUnsavedWrites && Self.fromDifferentBridges(item.bridgeID, info.id)) {
            repoint(item, to: info)
        }
        place(item, named: name, in: parent)
    }

    /// `item` was removed or renamed over: its name no longer leads to it.
    func forgetPlace(of item: Item) {
        lock.lock(); defer { lock.unlock() }
        unplace(item)
    }

    /// The kernel is done with `item`.
    func drop(_ item: Item) {
        lock.lock(); defer { lock.unlock() }
        unplace(item)
        if byID[item.bridgeID] === item { byID[item.bridgeID] = nil }
    }

    // MARK: - Running operations

    /// Run `body` with `item`'s id. If the bridge says the id is from an
    /// earlier bridge, find the item again and run `body` once more. The
    /// refusal comes before the operation, so the second run cannot repeat it.
    func perform<T>(_ item: Item, _ body: (UInt64) throws -> T) throws -> T {
        do {
            return try body(item.bridgeID)
        } catch let error as BridgeError where error.errno == ESTALE {
            try recover(item)
            return try body(item.bridgeID)
        }
    }

    /// `perform` for an operation that names two folders.
    func perform<T>(_ first: Item, _ second: Item, _ body: (UInt64, UInt64) throws -> T) throws -> T {
        do {
            return try body(first.bridgeID, second.bridgeID)
        } catch let error as BridgeError where error.errno == ESTALE {
            // Either may be the old one; finding a current one again is harmless.
            try recover(first)
            try recover(second)
            return try body(first.bridgeID, second.bridgeID)
        }
    }

    /// Ask the current bridge for `item` by name, after its parent. ESTALE if
    /// that cannot be known to be the same item.
    private func recover(_ item: Item) throws {
        if item === root { return }
        lock.lock()
        let parent = item.bridgeParent
        let name = item.bridgeName
        let unsaved = item.hasUnsavedWrites
        lock.unlock()
        guard !unsaved, let parent, let name else { throw BridgeError(ESTALE) }
        let info = try perform(parent) { try lookup($0, name) }
        guard info.isDir == item.isDir else { throw BridgeError(ESTALE) }
        lock.lock(); defer { lock.unlock() }
        repoint(item, to: info)
    }

    // MARK: - Bookkeeping (call with `lock` held)

    /// An item held under `name` in `parent` whose id an earlier bridge issued
    /// and which may be carried over to `info`.
    private func earlierItem(for info: BridgeItem, named name: String, in parent: Item) -> Item? {
        guard let held = byPlace[Place(parent: ObjectIdentifier(parent), name: name)],
              held.isDir == info.isDir, !held.hasUnsavedWrites,
              Self.fromDifferentBridges(held.bridgeID, info.id) else { return nil }
        return held
    }

    private func repoint(_ item: Item, to info: BridgeItem) {
        if byID[item.bridgeID] === item { byID[item.bridgeID] = nil }
        item.bridgeID = info.id
        item.update(info)
        byID[info.id] = item
    }

    private func place(_ item: Item, named name: String, in parent: Item) {
        guard item !== root else { return }
        unplace(item)
        item.bridgeParent = parent
        item.bridgeName = name
        byPlace[Place(parent: ObjectIdentifier(parent), name: name)] = item
    }

    private func unplace(_ item: Item) {
        guard let parent = item.bridgeParent, let name = item.bridgeName else { return }
        let key = Place(parent: ObjectIdentifier(parent), name: name)
        if byPlace[key] === item { byPlace[key] = nil }
        item.bridgeParent = nil
        item.bridgeName = nil
    }
}
