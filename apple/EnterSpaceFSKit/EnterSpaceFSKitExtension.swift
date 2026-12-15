//
//  EnterSpaceFSKitExtension.swift
//  EnterSpaceFSKit
//
//  The FSVolume that surfaces rclone remotes as a POSIX volume backed directly by
//  rclone's VFS (via BridgeClient → in-app vfsbridge). No NetFS layer.
//
//  The @main entry lives in EnterSpaceFSKit.swift; the FSUnaryFileSystem delegate
//  in EnterSpaceFSKitFileSystem.swift. This file is the volume + item model and
//  the FSVolume operation protocols (Operations, PathConfOperations,
//  OpenCloseOperations, ReadWriteOperations).
//
//  Item identity: every node is keyed by the bridge's inode id, which is also the
//  FSItem.Identifier (FSItemID) we hand back to FSKit.
//
//  PRODUCT POLICY — usable cloud volume, not full POSIX (until Apple patches
//  FSKit rough edges):
//    MUST: browse/read/write/create/delete/mkdir/rmdir, rename, safe-save path,
//          durable close/sync (honest success only).
//    FAIL CLOSED (ENOTSUP or verified-or-refuse): chmod/chown real changes,
//          utimes/mtime that will not stick, incomplete attr replies.
//    NEVER: incomplete getattr/readdir attr packs (wedges the mount table),
//          silent success when a change did not land, no-op fsync that lies.
//    PLATFORM RISK (tracked in Apple FB, not "fix in the module"): post-success
//          rename hang, renamex flags never delivered, dead-module unmount.
//

import Foundation
import FSKit
import os

private let volLog = Logger(subsystem: "com.blainemiller.ReSpace.FSKit", category: "volume")

/// Build an NSError FSKit understands (POSIX domain + errno).
@inline(__always)
private func posixError(_ code: Int32) -> NSError {
    NSError(domain: NSPOSIXErrorDomain, code: Int(code))
}

/// Record every volume operation FSKit asks for, with its elapsed time.
///
/// Was thresholded at 1s, on the reasoning that a fast operation is not a
/// diagnostic. That reasoning is wrong for the question that actually matters
/// here, which is not "what is slow" but "what did FSKit ask for at all". A
/// write acknowledged and never stored is explained either by a `close` that
/// never arrives or by one that arrives and does nothing — and under a
/// threshold those are the same empty log.
///
/// `.error` because `.info` is not persisted to disk and therefore does not
/// exist when the log is read after the fact.
@inline(__always)
private func trace(_ op: String, _ started: Date) {
    volLog.error("volume op \(LogRedaction.text(op), privacy: .public) \(LogRedaction.text(Date().timeIntervalSince(started)), privacy: .public)s")
}

/// Logs a failed volume operation with the errno it is about to reply with.
///
/// FSKit's own log line for a failed reply (`FSVolumeConnector … reply:error:N`)
/// names neither the operation's item nor what the bridge said, so a write
/// that fails ENOENT ten seconds after a rename could not be told from a
/// write to a file that never existed. `what` names the item or path the
/// operation was about; `detail` is the bridge's own reason when it gave one.
private func failed(_ op: String, _ e: BridgeError, _ what: String) {
    volLog.error("volume op \(LogRedaction.text(op), privacy: .public) FAILED errno=\(LogRedaction.text(e.errno), privacy: .public) \(LogRedaction.text(what), privacy: .public)\(LogRedaction.text(e.detail.map { " — " + $0 } ?? ""), privacy: .public)")
}

// MARK: - Reply watchdog

/// Time budgets for a volume operation to produce its reply.
///
/// Both sit **below FSKit's own ~20s patience** and **above `BridgeClient`'s
/// 10s round-trip bound**, and that ordering is the whole point. The layer that
/// knows most about a failure should be the one that names it: a stuck bridge
/// call surfaces as the client's own `ETIMEDOUT` with the operation name; the
/// watchdog only fires when something *else* hangs — a deadlock in our own code,
/// a reply path that simply never runs — and FSKit never gets to time us out
/// silently and emit an unattributed error with nothing logged.
private enum ReplyBudget {
    /// Metadata: lookup, getattr, create, rename, readdir, open, close…
    static let metadata: TimeInterval = 15
    /// Bulk I/O. More generous because a large write to a network backend can
    /// honestly take a while — but still bounded, because an unbounded wait is
    /// exactly the failure this exists to prevent.
    static let bulk: TimeInterval = 30
}

/// DEBUG ONLY — single-shot incomplete-getattr poison for Apple hang repro.
/// Prefer the MemoryFS sample in docs/apple-feedback/FSKitRenameHangRepro.
/// Enable: `launchctl setenv ES_FSKIT_HANG_INCOMPLETE_GETATTR 1` then relaunch.
/// Disable after capture: `launchctl unsetenv ES_FSKIT_HANG_INCOMPLETE_GETATTR`
private enum HangReproOnce {
    private static let lock = NSLock()
    private static var armed: Bool?
    private static var fired = false

    /// Returns true at most once when env is set and item is not root.
    /// Root bridge inode is 2 (see ESItem.rootBridgeID) — keep mount path usable.
    static func shouldPoisonIncompleteGetattr(itemID: UInt64) -> Bool {
        guard itemID != ESItem.rootBridgeID else { return false }
        lock.lock()
        defer { lock.unlock() }
        if armed == nil {
            armed = ProcessInfo.processInfo.environment["ES_FSKIT_HANG_INCOMPLETE_GETATTR"] == "1"
        }
        guard armed == true, !fired else { return false }
        fired = true
        return true
    }
}

/// Guarantees a reply handler is invoked **exactly once**, and within a bound.
///
/// EVERY volume wedge on this branch had one shape: the reply handler was never
/// invoked. A name FSKit would not accept, an incomplete attribute mask, a lock
/// taken twice, a leaked file handle — five unrelated bugs that all reached
/// FSKit identically, as silence. FSKit then waits forever, every later
/// operation queues behind it, and `getmntinfo(3)` takes the machine's whole
/// mount table with it: Finder, `mount` and `diskutil` all hang, recoverable
/// only by `sudo umount -f` or a reboot.
///
/// So the fix belongs at the boundary rather than in each bug. A failed syscall
/// is recoverable; a wedged mount table is not. This converts the entire class
/// from "machine needs rescuing" into "one operation failed, with a name, an
/// elapsed time and a log line pointing at the culprit".
///
/// It closes the mirror-image bug too. A *double* reply is equally fatal, and
/// the latch makes first-responder-wins structural rather than something each
/// operation has to get right.
///
/// A fired watchdog is a bug report, not a shrug — and a reply that arrives
/// afterwards is itself the diagnosis: it distinguishes "slow" from
/// "deadlocked", so it is logged rather than silently dropped.
private final class ReplyLatch {
    private let lock = NSLock()
    private var fired = false
    private var timer: DispatchSourceTimer?
    private let op: String
    private let started = Date()

    private static let queue = DispatchQueue(label: "com.blainemiller.ReSpace.FSKit.watchdog")

    init(_ op: String, budget: TimeInterval, onTimeout: @escaping () -> Void) {
        self.op = op
        let t = DispatchSource.makeTimerSource(queue: Self.queue)
        t.schedule(deadline: .now() + budget)
        // Captures self STRONGLY on purpose: the latch must outlive the scope
        // that made it, or a handler FSKit never calls would deallocate the
        // timer and reinstate the unbounded wait. `claim` breaks the cycle.
        t.setEventHandler {
            guard self.claim() else { return }
            volLog.error("""
                WATCHDOG: \(LogRedaction.text(op), privacy: .public) did not reply within \
                \(LogRedaction.text(budget), privacy: .public)s — replying ETIMEDOUT so the volume keeps \
                answering. This is a BUG in the operation, not a slow backend; a wedged \
                mount table would have needed sudo to clear.
                """)
            onTimeout()
        }
        timer = t
        t.resume()
    }

    /// True if the caller won the right to reply. False means someone already did.
    func claim() -> Bool {
        lock.lock()
        if fired {
            lock.unlock()
            return false
        }
        fired = true
        lock.unlock()
        timer?.cancel()
        timer = nil            // breaks the retain cycle
        return true
    }

    func noteLate() {
        // The operation DID come back, after we gave up on it. That is the
        // difference between slow and deadlocked, and worth saying out loud.
        volLog.error("""
            WATCHDOG: \(LogRedaction.text(self.op), privacy: .public) replied after \
            \(LogRedaction.text(Date().timeIntervalSince(self.started)), privacy: .public)s, past its budget — \
            the reply was dropped to avoid a double reply. Slow, not deadlocked. \
            Any state it changed may or may not have been applied; a caller that saw \
            ETIMEDOUT must re-verify rather than assume either way.
            """)
    }
}

// Wrap a reply handler so it can only fire once, and always fires. One line per
// operation, and every existing `replyHandler(...)` call site keeps working
// unchanged because the guarded closure has the same signature.

private func guarded<A>(_ op: String, _ budget: TimeInterval,
                        _ handler: @escaping (A) -> Void,
                        _ timeout: @escaping @autoclosure () -> A) -> (A) -> Void {
    let latch = ReplyLatch(op, budget: budget, onTimeout: { handler(timeout()) })
    return { a in
        if latch.claim() { handler(a) } else { latch.noteLate() }
    }
}

private func guarded<A, B>(_ op: String, _ budget: TimeInterval,
                           _ handler: @escaping (A, B) -> Void,
                           _ timeout: @escaping @autoclosure () -> (A, B)) -> (A, B) -> Void {
    let latch = ReplyLatch(op, budget: budget, onTimeout: { let t = timeout(); handler(t.0, t.1) })
    return { a, b in
        if latch.claim() { handler(a, b) } else { latch.noteLate() }
    }
}

private func guarded<A, B, C>(_ op: String, _ budget: TimeInterval,
                              _ handler: @escaping (A, B, C) -> Void,
                              _ timeout: @escaping @autoclosure () -> (A, B, C)) -> (A, B, C) -> Void {
    let latch = ReplyLatch(op, budget: budget, onTimeout: { let t = timeout(); handler(t.0, t.1, t.2) })
    return { a, b, c in
        if latch.claim() { handler(a, b, c) } else { latch.noteLate() }
    }
}

private func guardedVoid(_ op: String, _ budget: TimeInterval,
                         _ handler: @escaping () -> Void) -> () -> Void {
    let latch = ReplyLatch(op, budget: budget, onTimeout: handler)
    return {
        if latch.claim() { handler() } else { latch.noteLate() }
    }
}

/// Whether a string is legal as a single filesystem component.
///
/// A name is only reportable if it names exactly one entry in exactly one
/// directory: non-empty, no path separator, no NUL, and not a self/parent link.
private func isReportableComponent(_ s: String) -> Bool {
    !s.isEmpty && s != "." && s != ".." && !s.contains("/") && !s.contains("\0")
}

/// The name to hand FSKit for an item, given what the bridge reported and the
/// name the caller actually asked about.
///
/// **A structurally valid reply carrying a semantically impossible name is not
/// completed by FSKit, and an uncompleted operation hangs the mount.** This is
/// the same failure mode documented at length on `getAttributes` for incomplete
/// attribute masks, reached by a different route, and it is how `lookupItem`
/// wedged the volume: the bridge answered "look up `fskittest_a`" with the
/// remote's own VFS root, whose name is `"/"`. FSKit takes this string as the
/// item's true on-disk name — the field exists so a volume can correct case or
/// Unicode composition — so `"/"` is not a correction, it is a name no item can
/// have. FSKit rejected it, never completed the request, and because
/// `BridgeClient` serialises every operation on one socket behind one lock, the
/// entire volume stopped answering behind that one stuck lookup.
///
/// The requested name is the right fallback: FSKit asked about that name, and
/// the bridge just confirmed an item exists under it. Reporting it back means
/// "no correction needed", which is both true and always safe.
private func reportableName(_ reported: String, requested: FSFileName) -> FSFileName {
    if isReportableComponent(reported) { return FSFileName(string: reported) }
    volLog.error("""
        bridge reported unreportable name \(LogRedaction.text(reported), privacy: .public) for \
        \(LogRedaction.text(requested.string ?? "?"), privacy: .public) — substituting the requested name; \
        reporting it verbatim would hang this operation and the volume behind it
        """)
    return requested
}

// MARK: - FSItem

/// One filesystem node.
///
/// **`stableID` and `bridgeID` are deliberately separate.** The rclone VFS bridge mints
/// a NEW inode when a node is renamed — measured directly: a single `mv` took a file from
/// inode 55 to inode 58. POSIX requires the opposite; a rename moves a directory entry and
/// must preserve the object's identity. FSKit caches the `fileID` we advertise, so if that
/// id changes underneath it every cached vnode for the old id resolves to nothing and the
/// operation fails ENOENT.
///
/// That is invisible to shell tools, which re-resolve by path on every command — which is
/// exactly why `mv`/`cat`/`cp` all pass. It is fatal to a Cocoa safe-save, which holds
/// references across the swap and reports `"<name> can't be found"`.
///
/// The bridge ships as a prebuilt gomobile framework (`import Rclone`) with no source in
/// this repo, so it cannot be fixed there. Instead:
///   * `stableID` — the identity we advertise as `fileID`. Fixed for the life of the item.
///   * `bridgeID` — the inode we currently talk to. Re-pointed by `BridgeItemTable`.
final class ESItem: FSItem, BridgeTracked {
    /// The bridge inode to address operations to. Changes when the bridge re-inodes
    /// a node on rename, and when the app's bridge restarts; only
    /// `BridgeItemTable` changes it.
    var bridgeID: UInt64
    var bridgeParent: ESItem?
    var bridgeName: String?
    var hasUnsavedWrites = false
    /// The identity advertised to FSKit as `fileID`. NEVER changes — FSKit's vnode
    /// identity depends on it holding still across renames.
    let stableID: UInt64
    var fsName: FSFileName
    var isDir: Bool
    var size: Int64
    var modTime: Int64
    var mode: UInt32
    var uid: UInt32
    var gid: UInt32
    /// A mode set through the volume (chmod, or cp copying the source's mode).
    /// rclone has nowhere to store it, so it lives here for the item's lifetime
    /// and is what getattr reports; nil means the bridge's mode is reported.
    var localMode: UInt32?
    /// BSD flags set through the volume (chflags, Finder's hidden bit); same
    /// lifetime as `localMode`. The bridge has no flags, so 0 otherwise.
    var localFlags: UInt32 = 0
    /// Extended attributes set through the volume, kept for the item's lifetime.
    var xattrs: [String: Data] = [:]
    init(_ info: BridgeItem) {
        self.bridgeID = info.id
        self.stableID = info.id   // first sighting fixes the advertised identity
        self.fsName = FSFileName(string: info.name)
        self.isDir = info.isDir
        self.size = info.size
        self.modTime = info.modTime
        self.mode = info.mode
        self.uid = info.uid
        self.gid = info.gid
        super.init()
    }

    func update(_ info: BridgeItem) {
        self.isDir = info.isDir
        self.size = info.size
        self.modTime = info.modTime
        self.mode = info.mode
        self.uid = info.uid
        self.gid = info.gid
    }

    var identifier: FSItem.Identifier { FSItem.Identifier(rawValue: stableID)! }
    /// The mode getattr reports: the one set through the volume if any.
    var effectiveMode: UInt32 { localMode ?? mode }
}

// MARK: - FSVolume

final class EnterSpaceVolume: FSVolume {
    private let client: BridgeClient
    /// The owning unary file system, so volume activation can drive the
    /// container state machine (ready <-> active) as FSFileSystemBase.h
    /// requires. Unowned: the file system outlives its single volume.
    private unowned let fileSystem: EnterSpaceFSKitFileSystem
    let rootItem: ESItem

    /// The live items, which carries them across a bridge restart. Every
    /// operation that names an item goes through its `perform`.
    private let table: BridgeItemTable<ESItem>
    /// Guards the items' extended attributes.
    private let itemsLock = NSLock()

    init(fileSystem: EnterSpaceFSKitFileSystem, client: BridgeClient, root: BridgeItem) {
        self.fileSystem = fileSystem
        self.client = client
        let rootItem = ESItem(root)
        self.rootItem = rootItem
        self.table = BridgeItemTable(root: rootItem) { try client.lookup(dirID: $0, name: $1) }
        super.init(volumeID: FSVolume.Identifier(uuid: UUID()),
                   volumeName: FSFileName(string: EnterSpaceFSKitIdentity.volumeName))
        // The volume mounts as a local file system, so Time Machine treats it
        // as a backup candidate. Serving the sticky exclusion xattr on the root
        // (what `tmutil addexclusion` writes) makes backupd skip the whole tree
        // on any Mac, without relying on the user's own exclusion list. The
        // remote is the source of truth; backing up a VFS view of it is wrong.
        rootItem.xattrs[Self.backupExcludeXattrName] = Self.backupExcludeXattrValue
    }

    /// `com.apple.metadata:com_apple_backup_excludeItem` = `com.apple.backupd`:
    /// the pair Time Machine checks on every item it considers.
    static let backupExcludeXattrName = "com.apple.metadata:com_apple_backup_excludeItem"
    static let backupExcludeXattrValue = Data("com.apple.backupd".utf8)

    func bridgeID(of item: FSItem) -> UInt64? { (item as? ESItem)?.bridgeID }

    /// `BridgeItemTable.perform` for an item as FSKit hands it over.
    private func perform<T>(_ item: FSItem, _ body: (UInt64) throws -> T) throws -> T {
        guard let es = item as? ESItem else { throw BridgeError(ENOENT) }
        return try table.perform(es, body)
    }

    /// The identity to advertise for a bridge node: the stable id of `held` if
    /// we have an item for it, otherwise the bridge id (first sighting fixes it).
    func stableID(for info: BridgeItem, held: ESItem? = nil) -> UInt64 {
        (held ?? table.item(id: info.id))?.stableID ?? info.id
    }

    // MARK: Root names (internal remote name <-> display name)

    /// The root's children are remotes, and the bridge names them by their
    /// INTERNAL rclone name. Device-scoped remotes are stored as
    /// `__device_<uuid>__<name>`, which surfaced verbatim as
    /// `/Volumes/Enter Space/__device_A97A…__Securely-Encrypted`. The volume
    /// shows the display name instead (`RemoteDisplayNames`, which also
    /// disambiguates clashes) and translates back at every root-level name the
    /// bridge receives. Only the root is translated: below it, names are the
    /// remote's own files and are passed through untouched.
    ///
    /// Cached against the bridge's remote-set generation, which moves exactly
    /// when a remote is added or removed. A bridge that never stamps one
    /// (generation 0) gets no cache — its synthetic root listing touches no
    /// backend, so rebuilding is cheap.
    private var rootNames: (generation: UInt64, mapping: RemoteDisplayNames.Mapping)?
    private let rootNamesLock = NSLock()

    /// Rebuild the root name table from a root listing already in hand.
    @discardableResult
    func cacheRootNames(from children: [BridgeItem]) -> RemoteDisplayNames.Mapping {
        let mapping = RemoteDisplayNames.mapping(for: children.map(\.name).filter(isReportableComponent))
        let generation = client.remoteSetGeneration
        rootNamesLock.lock(); rootNames = (generation, mapping); rootNamesLock.unlock()
        return mapping
    }

    private func rootNameMapping(refresh: Bool) throws -> (mapping: RemoteDisplayNames.Mapping, cached: Bool) {
        if !refresh {
            let generation = client.remoteSetGeneration
            rootNamesLock.lock()
            let cached = rootNames
            rootNamesLock.unlock()
            if let cached, generation != 0, cached.generation == generation {
                return (cached.mapping, true)
            }
        }
        let children = try client.readdir(dirID: ESItem.rootBridgeID)
        return (cacheRootNames(from: children.map { $0.item }), false)
    }

    /// The internal remote name to send the bridge for `name` as FSKit asked
    /// about it in the root, or nil if no remote is shown under that name.
    ///
    /// A miss against a cached table re-lists once (a remote may have been
    /// added since). A name the table does not know is passed through — the
    /// bridge answers ENOENT for it as before — EXCEPT a raw internal name
    /// that is shown under a different name, which must not resolve: one
    /// directory reachable under two names would get two vnodes.
    func internalRootName(for name: String) throws -> String? {
        let first = try rootNameMapping(refresh: false)
        var mapping = first.mapping
        if let internalName = mapping.internalName(for: name) { return internalName }
        if first.cached {
            mapping = try rootNameMapping(refresh: true).mapping
            if let internalName = mapping.internalName(for: name) { return internalName }
        }
        return mapping.isHiddenInternalName(name) ? nil : name
    }

    /// Translate a name FSKit handed us for `dirID` into the name the bridge
    /// knows. Identity everywhere but the root.
    func bridgeName(_ name: FSFileName, in dirID: UInt64) throws -> String? {
        let requested = name.string ?? ""
        guard dirID == ESItem.rootBridgeID else { return requested }
        return try internalRootName(for: requested)
    }

    /// Every attribute this volume can actually populate.
    ///
    /// Deliberately excludes `.supportsLimitedXAttrs` and `.inhibitKernelOffloadedIO`.
    /// Measured on macOS 27: those two setters never mark themselves valid (the mask
    /// is unchanged whether you assign true or false), and merely touching them sets
    /// an internal high bit that pollutes the reported mask. We advertise neither
    /// capability (`maximumXattrSize == 0`, no FSVolumeKernelOffloadedIOOperations),
    /// so FSKit should never ask for them.
    static let supportedAttributes: FSItem.Attribute = [
        .type, .mode, .linkCount, .uid, .gid, .flags, .size, .allocSize,
        .fileID, .parentID,
        .accessTime, .modifyTime, .changeTime, .birthTime, .backupTime, .addedTime,
    ]

    /// Every value `FSItemAttribute` actually defines — bits 0...17 and nothing else
    /// (FSItem.h, macOS 27.0 SDK; verified by enumerating the header).
    ///
    /// **`wantedAttributes` carries bits outside this range and they are NOT requests.**
    /// Bit 62 (0x4000000000000000) rides along on every request. No `FSItemAttribute`
    /// constant has that value, no setter can mark it valid, and a freshly allocated
    /// `FSItem.Attributes` is born with it already set — it is FSKit-internal bookkeeping
    /// sharing the same storage word, not an attribute anyone can supply.
    ///
    /// Treating it as a request is a trap worth naming: doing so makes
    /// `wanted.subtracting(supported)` non-empty on *every single call*, which reads
    /// exactly like an unsatisfiable request and is pure noise. Mask undefined bits off
    /// before deciding whether a request can be satisfied.
    static let allDefinedAttributes: FSItem.Attribute = [
        .type, .mode, .linkCount, .uid, .gid, .flags, .size, .allocSize,
        .fileID, .parentID,
        .accessTime, .modifyTime, .changeTime, .birthTime, .backupTime, .addedTime,
        .supportsLimitedXAttrs, .inhibitKernelOffloadedIO,
    ]

    /// Defined attributes this volume cannot supply, ignoring undefined/internal bits.
    ///
    /// A non-empty result means we must **fail the request** rather than reply with an
    /// incomplete attribute set. See `getAttributes` for why that distinction is the
    /// difference between a recoverable error and an unrecoverable machine-wide wedge.
    func unsatisfiable(_ wanted: FSItem.Attribute) -> FSItem.Attribute {
        wanted.intersection(Self.allDefinedAttributes).subtracting(Self.supportedAttributes)
    }

    /// Build FSItem.Attributes from a bridge item, populating *exactly* `wanted`.
    ///
    /// FSKit validates the reply's active-attribute mask against the request's
    /// `wantedAttributes` and rejects any reply missing a wanted bit
    /// ("Reported attributes are incomplete"). A rejected reply never completes,
    /// so the originating VFS operation blocks forever — which wedges the mount and,
    /// through `getmntinfo(3)`, every process that reads the mount table.
    ///
    /// Two non-obvious rules, both measured against the macOS 27 runtime:
    ///   1. A freshly allocated `FSItem.Attributes` is NOT empty — it is born with an
    ///      internal bit (1 << 62) already active. `invalidateAllProperties()` clears it.
    ///      Skipping that step reported 0x4000000000003fdf against a wanted 0x1d67.
    ///   2. Assigning any property — including a zero or default value — marks that
    ///      attribute valid. So a wanted attribute we have no real data for must still
    ///      be assigned a sensible default; leaving it unset fails the completeness check.
    ///
    /// `fileID` is reported from `stableID(for:)`, NOT from `info.id` — the bridge
    /// re-inodes nodes on rename and FSKit's vnode identity must not move with it.
    /// Overlays the mode and flags set through the volume on attributes built
    /// from the bridge's view, which has neither.
    func applyLocalAttributes(_ attrs: FSItem.Attributes, from item: ESItem?, wanted: FSItem.Attribute) {
        guard let item else { return }
        if wanted.contains(.mode), let m = item.localMode { attrs.mode = m }
        if wanted.contains(.flags), item.localFlags != 0 { attrs.flags = item.localFlags }
    }

    func attributes(for info: BridgeItem, wanted: FSItem.Attribute,
                    held: ESItem? = nil) -> FSItem.Attributes {
        let attrs = FSItem.Attributes()
        attrs.invalidateAllProperties() // see rule 1 — a fresh object is not blank

        let want = wanted.intersection(Self.supportedAttributes)
        let ts = timespec(tv_sec: Int(info.modTime), tv_nsec: 0)
        let size = UInt64(max(0, info.size))

        if want.contains(.type)       { attrs.type = info.isDir ? .directory : .file }
        if want.contains(.mode)       { attrs.mode = info.mode }
        if want.contains(.linkCount)  { attrs.linkCount = 1 } // no hard links
        if want.contains(.uid)        { attrs.uid = info.uid }
        if want.contains(.gid)        { attrs.gid = info.gid }
        if want.contains(.flags)      { attrs.flags = 0 }     // rclone has no BSD st_flags
        if want.contains(.size)       { attrs.size = size }
        if want.contains(.allocSize)  { attrs.allocSize = size }
        if want.contains(.fileID)     { attrs.fileID = FSItem.Identifier(rawValue: stableID(for: info, held: held)) ?? .invalid }
        if want.contains(.parentID) {
            let parent = table.item(id: info.parentId)?.stableID ?? info.parentId
            attrs.parentID = FSItem.Identifier(rawValue: parent) ?? .parentOfRoot
        }
        // The bridge tracks a single mtime; the other stamps mirror it.
        if want.contains(.accessTime) { attrs.accessTime = ts }
        if want.contains(.modifyTime) { attrs.modifyTime = ts }
        if want.contains(.changeTime) { attrs.changeTime = ts }
        if want.contains(.birthTime)  { attrs.birthTime = ts }
        if want.contains(.backupTime) { attrs.backupTime = ts }
        if want.contains(.addedTime)  { attrs.addedTime = ts }

        // NOTE: satisfiability is decided by the CALLER via `unsatisfiable(_:)`, which
        // masks off undefined bits first. Do not log "unsupported" from in here — the
        // naive `wanted.subtracting(supported)` fires on every call because of bit 62.
        return attrs
    }

    private var bridge: BridgeClient { client }
}

// MARK: - FSVolume.PathConfOperations

extension EnterSpaceVolume: FSVolume.PathConfOperations {
    var maximumLinkCount: Int { 1 }
    var maximumNameLength: Int { 255 }
    var restrictsOwnershipChanges: Bool { true }
    var truncatesLongNames: Bool { false }
    /// Extended attributes are kept in memory per item (see `FSVolume.XattrHandler`
    /// below); this is the ceiling on one value.
    var maximumXattrSize: Int { EnterSpaceVolume.xattrValueLimit }
    var maximumFileSize: UInt64 { UInt64.max }
}

// MARK: - FSVolume.Operations

extension EnterSpaceVolume: FSVolume.Operations {

    var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let caps = FSVolume.SupportedCapabilities()
        caps.supportsHardLinks = false
        caps.supportsSymbolicLinks = false
        caps.supportsPersistentObjectIDs = true
        caps.supports64BitObjectIDs = true
        caps.caseFormat = .sensitive
        return caps
    }

    var volumeStatistics: FSStatFSResult {
        // Read the short name from our own Info.plist rather than hardcoding it.
        // The disposable test variant rewrites FSShortName at install time
        // (Scripts/build-fskit-test-variant.sh), so a literal here makes `df`
        // and statfs(2) report the PRODUCTION type name from a test mount —
        // exactly the kind of mislabelling that made two identically-named
        // modules indistinguishable in the first place.
        let shortName = (Bundle.main.object(forInfoDictionaryKey: "EXAppExtensionAttributes")
            as? [String: Any])?["FSShortName"] as? String ?? "EnterSpaceFSKitshortname"
        let stats = FSStatFSResult(fileSystemTypeName: shortName)
        stats.blockSize = 4096
        stats.ioSize = 1 << 20
        if let sf = try? client.statfs() {
            stats.totalBytes = sf.totalBytes
            stats.availableBytes = sf.freeBytes
            stats.freeBytes = sf.freeBytes
            stats.usedBytes = sf.usedBytes
            stats.totalBlocks = sf.totalBytes / 4096
            stats.availableBlocks = sf.freeBytes / 4096
            stats.freeBlocks = sf.freeBytes / 4096
            stats.usedBlocks = sf.usedBytes / 4096
        }
        return stats
    }

    func activate(options: FSTaskOptions,
                  replyHandler: @escaping (FSItem?, (any Error)?) -> Void) {
        let replyHandler = guarded("activate", ReplyBudget.metadata, replyHandler, (nil, posixError(ETIMEDOUT)))
        // For a unary file system the ready -> active transition happens when
        // the container's single volume activates (FSFileSystemBase.h).
        fileSystem.containerStatus = .active
        replyHandler(rootItem, nil)
    }

    // The three teardown entry points log on both sides of the bridge call.
    // When `FSResource.revoke()` fails to remove a volume, the first question is
    // whether FSKit ever drove teardown at all — "unmount: entered" appearing or
    // not appearing distinguishes "FSKit never asked" from "we never finished",
    // and the elapsed time distinguishes a slow flush from a wedge.
    //
    // Logged at `.error` even though they are informational: `.info` is not
    // persisted to disk by default, so these were written once at `.info`, the
    // teardown failed, and `log show` had nothing to say about it afterwards.
    // A diagnostic that only exists while you are not looking is not one.

    func deactivate(options: FSDeactivateOptions = [],
                    replyHandler: @escaping ((any Error)?) -> Void) {
        let replyHandler = guarded("deactivate", ReplyBudget.metadata, replyHandler, posixError(ETIMEDOUT))
        volLog.error("deactivate: entered")
        let t0 = Date()
        client.deactivate()
        fileSystem.containerStatus = .ready
        volLog.error("deactivate: replying after \(LogRedaction.text(Date().timeIntervalSince(t0)), privacy: .public)s")
        replyHandler(nil)
    }

    func mount(options: FSTaskOptions, replyHandler: @escaping ((any Error)?) -> Void) {
        let replyHandler = guarded("mount", ReplyBudget.metadata, replyHandler, posixError(ETIMEDOUT))
        volLog.error("mount: entered")
        replyHandler(nil)
    }

    func unmount(replyHandler: @escaping () -> Void) {
        let replyHandler = guardedVoid("unmount", ReplyBudget.metadata, replyHandler)
        volLog.error("unmount: entered")
        let t0 = Date()
        client.deactivate()
        volLog.error("unmount: replying after \(LogRedaction.text(Date().timeIntervalSince(t0)), privacy: .public)s")
        replyHandler()
    }

    func synchronize(flags: FSSyncFlags, replyHandler: @escaping ((any Error)?) -> Void) {
        // Bulk budget: WaitForWriters can take several seconds under CacheModeFull.
        let replyHandler = guarded("synchronize", ReplyBudget.bulk, replyHandler, posixError(ETIMEDOUT))
        // fsync / F_FULLFSYNC land here. Never no-op success — that was the
        // "acknowledged but never stored" lie. Drive the bridge sync, or fail.
        let t0 = Date(); defer { trace("synchronize", t0) }
        do {
            try client.sync()
            replyHandler(nil)
        } catch let e as BridgeError {
            failed("synchronize", e, "")
            replyHandler(posixError(e.errno))
        } catch {
            replyHandler(error)
        }
    }

    func getAttributes(_ desiredAttributes: FSItem.GetAttributesRequest, of item: FSItem,
                       replyHandler: @escaping (FSItem.Attributes?, (any Error)?) -> Void) {
        let replyHandler = guarded("getAttributes", ReplyBudget.metadata, replyHandler, (nil, posixError(ETIMEDOUT)))
        let t0 = Date(); defer { trace("getAttributes", t0) }
        guard let id = bridgeID(of: item) else {
            return replyHandler(nil, posixError(ENOENT))
        }
        // FAIL SAFE — never reply with an incomplete attribute set.
        //
        // FSKit rejects an incomplete reply and then simply never completes the request.
        // The originating VFS operation blocks forever, which wedges getmntinfo(3) and
        // takes Finder, diskutil and `mount` down machine-wide — recoverable only by
        // killing the extension or rebooting. An error, by contrast, propagates as a
        // failed syscall and the volume stays usable.
        //
        // So: if we cannot supply every DEFINED attribute asked for, fail loudly and
        // immediately. A file operation returning ENOTSUP is recoverable; a wedged
        // mount table is not. This must stay true for any attribute added in future.
        let wanted = desiredAttributes.wantedAttributes

        // DEBUG ONLY — Apple hang repro. Prefer MemoryFS sample (HANG-MODE.md).
        // launchctl setenv ES_FSKIT_HANG_INCOMPLETE_GETATTR 1  then relaunch app.
        // First non-root getattr replies with only .type; clears after one fire.
        if HangReproOnce.shouldPoisonIncompleteGetattr(itemID: id) {
            let partial = FSItem.Attributes()
            partial.invalidateAllProperties()
            if wanted.contains(.type), let esItem = item as? ESItem {
                partial.type = esItem.isDir ? .directory : .file
            } else if wanted.contains(.type) {
                partial.type = .file
            }
            volLog.error("""
                HANG-REPRO incomplete-getattr item=\(LogRedaction.text(id), privacy: .public) \
                wanted=0x\(LogRedaction.text(String(UInt(bitPattern: wanted.rawValue), radix: 16)), privacy: .public) \
                — ES_FSKIT_HANG_INCOMPLETE_GETATTR=1; replying incomplete; expect mount-table wedge
                """)
            return replyHandler(partial, nil)
        }

        let missing = unsatisfiable(wanted)
        guard missing.isEmpty else {
            volLog.error("""
                getattr: cannot supply defined attributes \
                0x\(LogRedaction.text(String(UInt(bitPattern: missing.rawValue), radix: 16)), privacy: .public) \
                (wanted 0x\(LogRedaction.text(String(UInt(bitPattern: wanted.rawValue), radix: 16)), privacy: .public)) \
                — failing with ENOTSUP rather than replying incompletely, which would hang the mount
                """)
            return replyHandler(nil, posixError(ENOTSUP))
        }
        do {
            let info = try perform(item) { try client.getattr(itemID: $0) }
            let attrs = attributes(for: info, wanted: wanted)
            applyLocalAttributes(attrs, from: item as? ESItem, wanted: wanted)
            replyHandler(attrs, nil)
        } catch let e as BridgeError {
            failed("getAttributes", e, "item \(bridgeID(of: item) ?? 0)")
            replyHandler(nil, posixError(e.errno))
        } catch {
            replyHandler(nil, error)
        }
    }

    func setAttributes(_ newAttributes: FSItem.SetAttributesRequest, on item: FSItem,
                       replyHandler: @escaping (FSItem.Attributes?, (any Error)?) -> Void) {
        let replyHandler = guarded("setAttributes", ReplyBudget.metadata, replyHandler, (nil, posixError(ETIMEDOUT)))
        guard item is ESItem else {
            return replyHandler(nil, posixError(ENOENT))
        }
        // REFUSE A REAL CHANGE WE CANNOT MAKE; ALLOW A REQUEST THAT ASKS FOR
        // WHAT IS ALREADY TRUE.
        //
        // rclone has nowhere to store POSIX mode, owner or BSD flags, so
        // accepting `chmod 600` and leaving the file 644 is a lie a caller
        // cannot detect. ENOTSUP is the honest answer to that.
        //
        // But blanket ENOTSUP breaks the single most common write path on a Mac.
        // `replaceItemAt` — every Cocoa safe-save — creates a `.sb-` temp and
        // sets NSURLFileSecurityKey and NSURLCreationDateKey on it, copied from
        // the original. It treats a failure as fatal and abandons the entire
        // save, so refusing those made TextEdit unable to save at all. Measured:
        // safe-save went from succeeding to failing outright with POSIX 45.
        //
        // The distinction that matters is not WHICH attribute is being set, it
        // is whether the caller is asking us to CHANGE anything. Cocoa is
        // copying attributes back that we ourselves just reported, so every one
        // of its requests is a no-op. A genuine `chmod 600` is not. Satisfying a
        // request for the value we already advertise is honest — that state is
        // real and the caller's expectation after it is correct — while a
        // request to actually change the mode still fails loudly.
        let current = (item as? ESItem)
        var wouldChange: [String] = []
        // Mode and flags are kept on the item for its lifetime and reported
        // back by getattr, so a chmod or chflags through the volume is real
        // to every caller while the item lives, even though no backend stores
        // it. That is what `cp` (fchmod of the destination), `install` and
        // Finder's hidden bit need; refusing them with ENOTSUP broke every
        // copy that preserves modes. Owner changes still have nothing honest
        // to report: a chown is refused.
        if newAttributes.isValid(.mode), let current {
            let wanted = newAttributes.mode & 0o7777
            if wanted != current.effectiveMode & 0o7777 {
                current.localMode = (current.mode & ~UInt32(0o7777)) | wanted
            }
        }
        if newAttributes.isValid(.flags), let current, newAttributes.flags != current.localFlags {
            current.localFlags = newAttributes.flags
        }
        if newAttributes.isValid(.uid), newAttributes.uid != current?.uid {
            wouldChange.append("uid")
        }
        if newAttributes.isValid(.gid), newAttributes.gid != current?.gid {
            wouldChange.append("gid")
        }
        guard wouldChange.isEmpty else {
            volLog.error("""
                setattr: refusing to change \(LogRedaction.text(wouldChange.joined(separator: ",")), privacy: .public) — \
                this volume cannot store it, and reporting success would tell the caller a \
                change happened that did not
                """)
            return replyHandler(nil, posixError(ENOTSUP))
        }
        // No-ops are satisfied, and reported as satisfied so FSKit does not
        // treat them as still-outstanding.
        if newAttributes.isValid(.mode)  { newAttributes.consumedAttributes.insert(.mode) }
        if newAttributes.isValid(.uid)   { newAttributes.consumedAttributes.insert(.uid) }
        if newAttributes.isValid(.gid)   { newAttributes.consumedAttributes.insert(.gid) }
        if newAttributes.isValid(.flags) { newAttributes.consumedAttributes.insert(.flags) }

        // Time stamps: the bridge only has a single mtime (mirrored for
        // atime/ctime/birth/etc on getattr). Fail closed until backends stick:
        //   • No-op (request ≈ advertised) → success for Cocoa safe-save.
        //   • Real mtime change → setattr then VERIFY; else ENOTSUP.
        //   • Distinct atime/birth/etc change → ENOTSUP (cannot store them).
        // Never claim success when the stamp did not land (suite: utimes).
        let advertisedMtime = current?.modTime
        func timeIsNoOp(_ sec: Int64) -> Bool {
            guard let have = advertisedMtime else { return false }
            return abs(sec - have) <= 2
        }
        func refuseTime(_ label: String) {
            volLog.error("setattr: refusing \(LogRedaction.text(label), privacy: .public) — single-mtime volume, fail closed")
        }

        if newAttributes.isValid(.accessTime) {
            let want = Int64(newAttributes.accessTime.tv_sec)
            if timeIsNoOp(want) {
                newAttributes.consumedAttributes.insert(.accessTime)
            } else if newAttributes.isValid(.modifyTime),
                      abs(want - Int64(newAttributes.modifyTime.tv_sec)) <= 2 {
                // utimes(atime=mtime=T): allow if mtime sticks (consumed after verify).
            } else {
                refuseTime("accessTime")
                return replyHandler(nil, posixError(ENOTSUP))
            }
        }
        if newAttributes.isValid(.changeTime) {
            let want = Int64(newAttributes.changeTime.tv_sec)
            if timeIsNoOp(want) { newAttributes.consumedAttributes.insert(.changeTime) }
            else if !(newAttributes.isValid(.modifyTime)
                      && abs(want - Int64(newAttributes.modifyTime.tv_sec)) <= 2) {
                refuseTime("changeTime")
                return replyHandler(nil, posixError(ENOTSUP))
            }
        }
        if newAttributes.isValid(.birthTime) {
            let want = Int64(newAttributes.birthTime.tv_sec)
            if timeIsNoOp(want) { newAttributes.consumedAttributes.insert(.birthTime) }
            else if !(newAttributes.isValid(.modifyTime)
                      && abs(want - Int64(newAttributes.modifyTime.tv_sec)) <= 2) {
                refuseTime("birthTime")
                return replyHandler(nil, posixError(ENOTSUP))
            }
        }
        if newAttributes.isValid(.backupTime) {
            let want = Int64(newAttributes.backupTime.tv_sec)
            if timeIsNoOp(want) { newAttributes.consumedAttributes.insert(.backupTime) }
            else if !(newAttributes.isValid(.modifyTime)
                      && abs(want - Int64(newAttributes.modifyTime.tv_sec)) <= 2) {
                refuseTime("backupTime")
                return replyHandler(nil, posixError(ENOTSUP))
            }
        }
        if newAttributes.isValid(.addedTime) {
            let want = Int64(newAttributes.addedTime.tv_sec)
            if timeIsNoOp(want) { newAttributes.consumedAttributes.insert(.addedTime) }
            else if !(newAttributes.isValid(.modifyTime)
                      && abs(want - Int64(newAttributes.modifyTime.tv_sec)) <= 2) {
                refuseTime("addedTime")
                return replyHandler(nil, posixError(ENOTSUP))
            }
        }

        let size = newAttributes.isValid(.size) ? Int64(newAttributes.size) : nil
        let wantModTime: Int64? = {
            guard newAttributes.isValid(.modifyTime) else { return nil }
            let want = Int64(newAttributes.modifyTime.tv_sec)
            if timeIsNoOp(want) {
                newAttributes.consumedAttributes.insert(.modifyTime)
                return nil
            }
            return want
        }()

        // Pure no-op setattr (typical Cocoa safe-save attribute copy).
        if size == nil && wantModTime == nil {
            do {
                let info = try perform(item) { try client.getattr(itemID: $0) }
                replyHandler(attributes(for: info, wanted: Self.supportedAttributes), nil)
            } catch let e as BridgeError {
                failed("refuseTime", e, "")
                replyHandler(nil, posixError(e.errno))
            } catch {
                replyHandler(nil, error)
            }
            return
        }

        do {
            let info = try perform(item) { try client.setattr(itemID: $0, size: size, modTime: wantModTime) }
            if size != nil { newAttributes.consumedAttributes.insert(.size) }

            if let want = wantModTime {
                let landed: Int64 = {
                    if abs(info.modTime - want) <= 2 { return info.modTime }
                    if let fresh = try? perform(item, { try client.getattr(itemID: $0) }),
                       abs(fresh.modTime - want) <= 2 {
                        return fresh.modTime
                    }
                    return info.modTime
                }()
                if abs(landed - want) > 2 {
                    volLog.error("""
                        setattr: mtime \(LogRedaction.text(want), privacy: .public) did not stick \
                        (got \(LogRedaction.text(landed), privacy: .public)) — ENOTSUP rather than silent success
                        """)
                    return replyHandler(nil, posixError(ENOTSUP))
                }
                newAttributes.consumedAttributes.insert(.modifyTime)
                if newAttributes.isValid(.accessTime) { newAttributes.consumedAttributes.insert(.accessTime) }
                if newAttributes.isValid(.changeTime) { newAttributes.consumedAttributes.insert(.changeTime) }
                if newAttributes.isValid(.birthTime)  { newAttributes.consumedAttributes.insert(.birthTime) }
                if newAttributes.isValid(.backupTime) { newAttributes.consumedAttributes.insert(.backupTime) }
                if newAttributes.isValid(.addedTime)  { newAttributes.consumedAttributes.insert(.addedTime) }
                if let es = item as? ESItem { es.modTime = landed }
            }

            replyHandler(attributes(for: info, wanted: Self.supportedAttributes), nil)
        } catch let e as BridgeError {
            failed("refuseTime", e, "")
            replyHandler(nil, posixError(e.errno))
        } catch {
            replyHandler(nil, error)
        }
    }

    func lookupItem(named name: FSFileName, inDirectory directory: FSItem,
                    replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        let replyHandler = guarded("lookupItem", ReplyBudget.metadata, replyHandler, (nil, nil, posixError(ETIMEDOUT)))
        let t0 = Date(); defer { trace("lookupItem", t0) }
        guard let parent = directory as? ESItem else {
            return replyHandler(nil, nil, posixError(ENOENT))
        }
        let dirID = parent.bridgeID
        do {
            // Only the root's names are translated, and its id never changes.
            guard let lookupName = try bridgeName(name, in: dirID) else {
                return replyHandler(nil, nil, posixError(ENOENT))
            }
            let info = try table.perform(parent) { try client.lookup(dirID: $0, name: lookupName) }
            let it = table.item(for: info, named: lookupName, in: parent, make: ESItem.init)
            // Never hand FSKit a name it cannot accept — see `reportableName`.
            // A remote's root reports itself as "/", which hangs the mount.
            // In the root, the name FSKit asked about IS the display name we
            // translated from; the bridge's own name is the internal one.
            let reported = dirID == ESItem.rootBridgeID
                ? name
                : reportableName(info.name, requested: name)
            it.fsName = reported
            replyHandler(it, reported, nil)
        } catch let e as BridgeError {
            failed("lookupItem", e, "name=\(name.string ?? "?") in dir \(bridgeID(of: directory) ?? 0)")
            replyHandler(nil, nil, posixError(e.errno))
        } catch {
            replyHandler(nil, nil, error)
        }
    }

    func reclaimItem(_ item: FSItem, replyHandler: @escaping ((any Error)?) -> Void) {
        let t0 = Date(); defer { trace("reclaimItem", t0) }
        let replyHandler = guarded("reclaimItem", ReplyBudget.metadata, replyHandler, posixError(ETIMEDOUT))
        if let es = item as? ESItem {
            client.reclaim(itemID: es.bridgeID)
            table.drop(es)
        }
        replyHandler(nil)
    }

    func readSymbolicLink(_ item: FSItem,
                          replyHandler: @escaping (FSFileName?, (any Error)?) -> Void) {
        replyHandler(nil, posixError(EINVAL)) // symlinks unsupported
    }

    func createItem(named name: FSFileName, type: FSItem.ItemType,
                    inDirectory directory: FSItem, attributes newAttributes: FSItem.SetAttributesRequest,
                    replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        let replyHandler = guarded("createItem", ReplyBudget.metadata, replyHandler, (nil, nil, posixError(ETIMEDOUT)))
        let t0 = Date(); defer { trace("createItem", t0) }
        guard let parent = directory as? ESItem else {
            return replyHandler(nil, nil, posixError(ENOENT))
        }
        let dirID = parent.bridgeID
        do {
            guard let createName = try bridgeName(name, in: dirID) else {
                return replyHandler(nil, nil, posixError(EEXIST))
            }
            let info = try table.perform(parent) {
                try client.create(dirID: $0, name: createName, isDir: type == .directory)
            }
            let it = table.newItem(for: info, named: createName, in: parent, make: ESItem.init)
            let reported = dirID == ESItem.rootBridgeID
                ? name
                : reportableName(info.name, requested: name)
            it.fsName = reported
            replyHandler(it, reported, nil)
        } catch let e as BridgeError {
            failed("createItem", e, "name=\(name.string ?? "?") in dir \(bridgeID(of: directory) ?? 0)")
            replyHandler(nil, nil, posixError(e.errno))
        } catch {
            replyHandler(nil, nil, error)
        }
    }

    func createSymbolicLink(named name: FSFileName, inDirectory directory: FSItem,
                            attributes newAttributes: FSItem.SetAttributesRequest,
                            linkContents contents: FSFileName,
                            replyHandler: @escaping (FSItem?, FSFileName?, (any Error)?) -> Void) {
        replyHandler(nil, nil, posixError(ENOTSUP))
    }

    func createLink(to item: FSItem, named name: FSFileName, inDirectory directory: FSItem,
                    replyHandler: @escaping (FSFileName?, (any Error)?) -> Void) {
        replyHandler(nil, posixError(ENOTSUP))
    }

    func removeItem(_ item: FSItem, named name: FSFileName, fromDirectory directory: FSItem,
                    replyHandler: @escaping ((any Error)?) -> Void) {
        let replyHandler = guarded("removeItem", ReplyBudget.metadata, replyHandler, posixError(ETIMEDOUT))
        let t0 = Date(); defer { trace("removeItem", t0) }
        guard let es = item as? ESItem else {
            return replyHandler(posixError(ENOENT))
        }
        do {
            try table.perform(es) { try client.remove(itemID: $0) }
            table.forgetPlace(of: es)
            replyHandler(nil)
        } catch let e as BridgeError {
            failed("removeItem", e, "name=\(name.string ?? "?") item \(bridgeID(of: item) ?? 0) in dir \(bridgeID(of: directory) ?? 0)")
            replyHandler(posixError(e.errno))
        } catch {
            replyHandler(error)
        }
    }

    func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem,
                    named sourceName: FSFileName, to destinationName: FSFileName,
                    inDirectory destinationDirectory: FSItem, overItem: FSItem?,
                    replyHandler: @escaping (FSFileName?, (any Error)?) -> Void) {
        let replyHandler = guarded("renameItem", ReplyBudget.metadata, replyHandler, (nil, posixError(ETIMEDOUT)))
        let t0 = Date(); defer { trace("renameItem", t0) }
        // PLATFORM NOTE (macOS 27 FSKit): after a successful renameItem reply for
        // some overwrite renames, FSKit has been observed to stop dispatching
        // (Apple FB: reply-rejection / rename hang). We still implement rename —
        // including over existing — because usability (mv, many tools) needs it
        // and Cocoa safe-save uses replaceItemAt which already works. We cannot
        // see renamex_np flags at this boundary (separate FB). Guarded reply
        // ensures *we* never leave the reply hanging; the post-success wedge is
        // not mitigable inside the module once we have replied success.
        guard let source = sourceDirectory as? ESItem,
              let destination = destinationDirectory as? ESItem else {
            return replyHandler(nil, posixError(ENOENT))
        }
        let srcID = source.bridgeID
        let dstID = destination.bridgeID
        do {
            // Root-level names are display names; the bridge wants internal ones.
            guard let srcName = try bridgeName(sourceName, in: srcID) else {
                return replyHandler(nil, posixError(ENOENT))
            }
            guard let dstName = try bridgeName(destinationName, in: dstID) else {
                return replyHandler(nil, posixError(EEXIST))
            }
            try table.perform(source, destination) {
                try client.rename(srcDirID: $0, srcName: srcName,
                                  dstDirID: $1, dstName: dstName)
            }

            // The destination item (if we were renaming over one) no longer exists on
            // the bridge. Drop it so we never serve a dangling inode.
            //
            // REVERTED, and worth recording why. An attempt to mark this item
            // "superseded" and skip its later `reclaimItem` — reasoning that
            // rclone re-inodes on rename, so the id may already belong to the
            // file renamed into place — reintroduced a wedge. Skipping the
            // reclaim also skips the BRIDGE's reclaim, and the bridge's reclaim
            // is what closes handles left open on that inode. The rename path is
            // exactly where a safe-save leaves one open, so the leak came
            // straight back.
            //
            // The hazard that change was aimed at is real and still unaddressed:
            // reclaiming by id can reach an inode a surviving file now uses. The
            // fix has to free the handles either way, so any retry must keep the
            // bridge reclaim and disambiguate the identity instead of skipping it.
            if let over = overItem as? ESItem, over !== item { table.drop(over) }

            // Re-point the renamed item at whatever inode the bridge gave it, keeping
            // the fileID we already advertised. Without this the item is stale the
            // instant the rename returns and every later getattr/read/write on it
            // fails ENOENT — which is what breaks GUI safe-save. See `ESItem`.
            if let esItem = item as? ESItem {
                if let info = try? table.perform(destination, { try client.lookup(dirID: $0, name: dstName) }) {
                    table.move(esItem, to: info, named: dstName, in: destination)
                    esItem.fsName = destinationName
                } else {
                    // Could not re-resolve. Serving the old inode would hand FSKit an
                    // identity that resolves to nothing, so fail loudly instead.
                    volLog.error("rename: could not re-resolve \(LogRedaction.name(dstName), privacy: .public) after rename — item identity is stale")
                    return replyHandler(nil, posixError(EIO))
                }
            }
            replyHandler(destinationName, nil)
        } catch let e as BridgeError {
            failed("renameItem", e, "item \(bridgeID(of: item) ?? 0) \(sourceName.string ?? "?") → \(destinationName.string ?? "?")")
            replyHandler(nil, posixError(e.errno))
        } catch {
            replyHandler(nil, error)
        }
    }

    func enumerateDirectory(_ directory: FSItem, startingAt cookie: FSDirectoryCookie,
                            verifier: FSDirectoryVerifier,
                            attributes: FSItem.GetAttributesRequest?,
                            packer: FSDirectoryEntryPacker,
                            replyHandler: @escaping (FSDirectoryVerifier, (any Error)?) -> Void) {
        let replyHandler = guarded("enumerateDirectory", ReplyBudget.metadata, replyHandler, (verifier, posixError(ETIMEDOUT)))
        let t0 = Date(); defer { trace("enumerateDirectory", t0) }
        guard let folder = directory as? ESItem else {
            return replyHandler(verifier, posixError(ENOENT))
        }

        // The packed entries must honor the same wanted-mask contract as getAttributes;
        // a mismatched reply here hangs readdir (i.e. a bare `ls`) exactly the same way,
        // so it gets the same fail-safe: error out rather than pack an incomplete entry.
        let wantedAttrs = attributes?.wantedAttributes
        let wantAttrs = wantedAttrs != nil
        if let wanted = wantedAttrs {
            let missing = unsatisfiable(wanted)
            guard missing.isEmpty else {
                volLog.error("""
                    readdir: cannot supply defined attributes \
                    0x\(LogRedaction.text(String(UInt(bitPattern: missing.rawValue), radix: 16)), privacy: .public) \
                    — failing with ENOTSUP rather than packing incomplete entries
                    """)
                return replyHandler(verifier, posixError(ENOTSUP))
            }
        }
        do {
            let children = try table.perform(folder) { try client.readdir(dirID: $0) }
            let dirID = folder.bridgeID
            // The root lists remotes by internal name; show display names.
            let rootNames: RemoteDisplayNames.Mapping? = dirID == ESItem.rootBridgeID
                ? cacheRootNames(from: children.map { $0.item })
                : nil

            // Build a flat, stably-ordered entry list. Per the FSKit contract,
            // pack "." and ".." only when the caller does NOT request attributes.
            struct Entry { let name: String; let isDir: Bool; let id: UInt64; let info: BridgeItem? }
            var entries: [Entry] = []
            if !wantAttrs {
                entries.append(Entry(name: ".", isDir: true, id: folder.stableID, info: nil))
                // We don't track parent ids; root's parent is parentOfRoot, others reuse self.
                let parentID = dirID == ESItem.rootBridgeID ? FSItem.Identifier.parentOfRoot.rawValue : folder.stableID
                entries.append(Entry(name: "..", isDir: true, id: parentID, info: nil))
            }
            for c in children.map({ $0.item }) {
                // A child whose name is not a legal single component cannot be
                // packed: FSKit rejects the entry and readdir never completes,
                // hanging `ls` exactly the way a bad lookup name hangs `stat`.
                // Dropping the entry keeps the rest of the listing usable.
                guard isReportableComponent(c.name) else {
                    volLog.error("readdir: skipping child with unreportable name \(LogRedaction.name(c.name), privacy: .public) — packing it would hang the listing")
                    continue
                }
                // Pack the STABLE identity, not the live bridge inode — otherwise a
                // renamed node changes identity the next time the directory is listed.
                let shownName = rootNames?.displayName(for: c.name) ?? c.name
                let id = stableID(for: c, held: table.existing(for: c, in: folder))
                entries.append(Entry(name: shownName, isDir: c.isDir, id: id, info: c))
            }

            // Resume from the cookie (count already consumed). FSKit re-calls with
            // the last nextCookie if our packer buffer fills mid-directory.
            var idx = Int(cookie.rawValue)
            let startIdx = idx
            while idx < entries.count {
                let e = entries[idx]
                let attrs: FSItem.Attributes? = {
                    guard let wanted = wantedAttrs, let info = e.info else { return nil }
                    let held = self.table.existing(for: info, in: folder)
                    let attrs = self.attributes(for: info, wanted: wanted, held: held)
                    self.applyLocalAttributes(attrs, from: held, wanted: wanted)
                    return attrs
                }()
                let ok = packer.packEntry(
                    name: FSFileName(string: e.name),
                    itemType: e.isDir ? .directory : .file,
                    itemID: FSItem.Identifier(rawValue: e.id) ?? .invalid,
                    nextCookie: FSDirectoryCookie(rawValue: UInt64(idx + 1)),
                    attributes: attrs
                )
                if !ok { break } // buffer full — FSKit will call again from here
                idx += 1
            }
            // Zero progress with entries still pending means the packer rejected
            // the very first entry we offered. Replying success here tells FSKit
            // "call me again from the same cookie", and it does — forever, with
            // the same result. That spins readdir without ever completing it.
            // Fail the call instead: a failed `ls` is recoverable, a livelocked
            // one is not.
            if idx == startIdx && startIdx < entries.count {
                volLog.error("""
                    readdir: packer refused the first entry at cookie \
                    \(LogRedaction.text(startIdx), privacy: .public) of \(LogRedaction.text(entries.count), privacy: .public) — \
                    failing rather than looping on a cookie that cannot advance
                    """)
                return replyHandler(verifier, posixError(EINVAL))
            }
            // The root's contents are the set of remotes the volume exposes, and
            // that set changes underneath us whenever the user toggles a remote:
            // the bridge can now add and remove one on a live volume rather than
            // being torn down and rebuilt. Report the bridge's remote-set
            // generation so a listing taken before a toggle is distinguishable
            // from one taken after.
            //
            // Every other directory keeps a constant verifier — we don't track
            // per-directory versions, and claiming a change we can't detect
            // would make every resumed enumeration restart for nothing.
            let verifier = dirID == ESItem.rootBridgeID
                ? max(client.remoteSetGeneration, 1)
                : 1
            replyHandler(FSDirectoryVerifier(rawValue: verifier), nil)
        } catch let e as BridgeError {
            failed("enumerateDirectory", e, "dir \(bridgeID(of: directory) ?? 0)")
            replyHandler(verifier, posixError(e.errno))
        } catch {
            replyHandler(verifier, error)
        }
    }
}

// MARK: - FSVolume.OpenCloseOperations

extension EnterSpaceVolume: FSVolume.OpenCloseOperations {
    func openItem(_ item: FSItem, modes: FSVolume.OpenModes,
                  replyHandler: @escaping ((any Error)?) -> Void) {
        let replyHandler = guarded("openItem", ReplyBudget.metadata, replyHandler, posixError(ETIMEDOUT))
        let t0 = Date(); defer { trace("openItem(write=\(modes.contains(.write)))", t0) }
        guard let es = item as? ESItem else { return replyHandler(posixError(ENOENT)) }
        do {
            try table.perform(es) { try client.open(itemID: $0, write: modes.contains(.write)) }
            if modes.contains(.write) { es.hasUnsavedWrites = true }
            replyHandler(nil)
        } catch let e as BridgeError {
            failed("openItem", e, "item \(bridgeID(of: item) ?? 0)")
            replyHandler(posixError(e.errno))
        } catch {
            replyHandler(error)
        }
    }

    func closeItem(_ item: FSItem, modes: FSVolume.OpenModes,
                   replyHandler: @escaping ((any Error)?) -> Void) {
        // Bulk budget: bridge doClose may drain CacheModeFull writeback for
        // write handles and must not be cut into a silent "close ok".
        let replyHandler = guarded("closeItem", ReplyBudget.bulk, replyHandler, posixError(ETIMEDOUT))
        // THE operation the durability question turns on: no close means rclone
        // never queues the upload. Do not swallow errors with try? — a failed
        // close is the last chance to tell the caller the data did not land.
        //
        // FSKit's `modes` on close is untrustworthy on macOS 27 (measured:
        // openItem(write=true) followed by closeItem(write=false)); durability
        // wait lives in the bridge based on how the handle was opened.
        let t0 = Date(); defer { trace("closeItem(write=\(modes.contains(.write)))", t0) }
        guard let es = item as? ESItem else { return replyHandler(nil) }
        do {
            try client.close(itemID: es.bridgeID)
            es.hasUnsavedWrites = false
            replyHandler(nil)
        } catch let e as BridgeError where e.errno == ESTALE {
            // The bridge restarted, so nothing is open on the new one. If this
            // item was being written, what happened to those bytes is unknown:
            // say so rather than report a save.
            let unsaved = es.hasUnsavedWrites
            es.hasUnsavedWrites = false
            if unsaved { failed("closeItem", e, "item \(es.bridgeID) was being written when the bridge restarted") }
            replyHandler(unsaved ? posixError(ESTALE) : nil)
        } catch let e as BridgeError {
            failed("closeItem", e, "item \(bridgeID(of: item) ?? 0)")
            replyHandler(posixError(e.errno))
        } catch {
            replyHandler(error)
        }
    }
}

// MARK: - FSVolume.ReadWriteOperations

extension EnterSpaceVolume: FSVolume.ReadWriteOperations {

    func read(from item: FSItem, at offset: off_t, length: Int,
              into buffer: FSMutableFileDataBuffer,
              replyHandler: @escaping (Int, (any Error)?) -> Void) {
        let replyHandler = guarded("read", ReplyBudget.bulk, replyHandler, (0, posixError(ETIMEDOUT)))
        guard let es = item as? ESItem else { return replyHandler(0, posixError(ENOENT)) }
        do {
            let data = try table.perform(es) {
                try client.read(itemID: $0, offset: Int64(offset), length: Int64(length))
            }
            let n = buffer.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) -> Int in
                let count = min(data.count, dst.count)
                if count > 0, let base = dst.baseAddress {
                    data.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                        base.copyMemory(from: src.baseAddress!, byteCount: count)
                    }
                }
                return count
            }
            replyHandler(n, nil)
        } catch let e as BridgeError {
            failed("read", e, "item \(bridgeID(of: item) ?? 0) \(length)@\(offset)")
            replyHandler(0, posixError(e.errno))
        } catch {
            replyHandler(0, error)
        }
    }

    func write(contents: Data, to item: FSItem, at offset: off_t,
               replyHandler: @escaping (Int, (any Error)?) -> Void) {
        let replyHandler = guarded("write", ReplyBudget.bulk, replyHandler, (0, posixError(ETIMEDOUT)))
        let t0 = Date(); defer { trace("write(\(contents.count)@\(offset))", t0) }
        guard let es = item as? ESItem else { return replyHandler(0, posixError(ENOENT)) }
        do {
            let n = try table.perform(es) {
                try client.write(itemID: $0, offset: Int64(offset), data: contents)
            }
            es.hasUnsavedWrites = true
            replyHandler(n, nil)
        } catch let e as BridgeError {
            failed("write", e, "item \(bridgeID(of: item) ?? 0) \(contents.count)@\(offset)")
            replyHandler(0, posixError(e.errno))
        } catch {
            replyHandler(0, error)
        }
    }
}

private extension ESItem {
    /// Bridge inode id of the root directory (mirrors vfsbridge inode.go RootInodeID).
    static let rootBridgeID: UInt64 = 2
}

// MARK: - FSVolume.XattrOperations

/// Extended attributes, kept in memory per item.
///
/// rclone has nowhere to store an xattr, and a volume that advertises none
/// (`maximumXattrSize == 0`) makes the kernel write every copied file's
/// xattrs into an AppleDouble `._<name>` sidecar beside it on the remote,
/// which the module then refused piecemeal and a rename carried along as a
/// 4 KB orphan. Keeping them here means a copy's xattrs land, read back and
/// list for as long as the item lives, and nothing is written to the remote
/// for them. They go when the item is reclaimed or the volume remounts,
/// which is the same lifetime as a chmod on this volume.
///
/// `FSVolume.XattrOperations` rather than its macOS 27 replacement
/// (`XattrHandler`): the module's deployment target predates 27, and FSKit
/// still drives this protocol there.
extension EnterSpaceVolume: FSVolume.XattrOperations {
    static let xattrValueLimit = 64 * 1024
    static let xattrsPerItemLimit = 64

    func getXattr(named name: FSFileName, of item: FSItem,
                  replyHandler: @escaping (Data?, (any Error)?) -> Void) {
        guard let es = item as? ESItem, let key = name.string else { return replyHandler(nil, posixError(ENOATTR)) }
        let value: Data? = itemsLock.withLock { es.xattrs[key] }
        guard let value else { return replyHandler(nil, posixError(ENOATTR)) }
        replyHandler(value, nil)
    }

    func setXattr(named name: FSFileName, to value: Data?, on item: FSItem, policy: FSVolume.SetXattrPolicy,
                  replyHandler: @escaping ((any Error)?) -> Void) {
        guard let es = item as? ESItem, let key = name.string else { return replyHandler(posixError(ENOENT)) }
        if let value, value.count > Self.xattrValueLimit { return replyHandler(posixError(E2BIG)) }
        let error: Int32? = itemsLock.withLock {
            let exists = es.xattrs[key] != nil
            switch policy {
            case .mustCreate where exists: return EEXIST
            case .mustReplace where !exists: return ENOATTR
            default: break
            }
            guard let value else {
                guard exists else { return ENOATTR }
                es.xattrs.removeValue(forKey: key)
                return nil
            }
            if !exists, es.xattrs.count >= Self.xattrsPerItemLimit { return ENOSPC }
            es.xattrs[key] = value
            return nil
        }
        replyHandler(error.map { posixError($0) })
    }

    func listXattrs(of item: FSItem, replyHandler: @escaping ([FSFileName]?, (any Error)?) -> Void) {
        guard let es = item as? ESItem else { return replyHandler(nil, posixError(ENOENT)) }
        let names: [String] = itemsLock.withLock { Array(es.xattrs.keys).sorted() }
        replyHandler(names.map { FSFileName(string: $0) }, nil)
    }
}
