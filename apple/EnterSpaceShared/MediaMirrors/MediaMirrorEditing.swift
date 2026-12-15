//
//  MediaMirrorEditing.swift
//  EnterSpaceShared
//
//  The mirror edits the Mirrors screens offer (iOS/macOS sheet and the
//  Apple TV folder screen), in one place so both behave the same:
//
//  * Adding a folder that is ALSO linked as its own library folder (the old
//    way of keeping two copies, which showed every item twice) folds it in
//    as a mirror, with any mirrors of its own, and tells the caller to
//    unlink it.
//  * The status line each copy shows.
//

#if !FILE_PROVIDER_EXTENSION

import Foundation

nonisolated enum MediaMirrorEditing {

    /// Make `mirror` a copy of `primary`. When `mirror` is itself one of the
    /// `linked` library folders, it is merged instead (see `merge`) and
    /// returned: the caller unlinks that folder.
    @discardableResult
    static func addMirror(_ mirror: MediaMirrorRoot, to primary: MediaMirrorRoot,
                          linked: [MediaMirrorRoot], domain: MediaMirrorDomain,
                          store: MediaMirrorConfigStore = .shared) -> MediaMirrorRoot? {
        guard mirror != primary else { return nil }
        if linked.contains(mirror) {
            merge(mirror, into: primary, domain: domain, store: store)
            return mirror
        }
        store.addMirror(mirror, toPrimaryRemote: primary.remote, path: primary.path, domain: domain)
        return nil
    }

    /// `other` (a separately linked folder) becomes a mirror of `primary`,
    /// bringing its own mirrors along. The caller unlinks `other` afterwards
    /// (which drops `other`'s now-empty mirror group).
    static func merge(_ other: MediaMirrorRoot, into primary: MediaMirrorRoot,
                      domain: MediaMirrorDomain, store: MediaMirrorConfigStore = .shared) {
        let carried = store.mirrors(primaryRemote: other.remote, path: other.path, domain: domain)
        for root in [other] + carried where root != primary {
            store.addMirror(root, toPrimaryRemote: primary.remote, path: primary.path, domain: domain)
        }
    }

    /// The copy reads go to right now, among `roots` (primary first).
    static func servingRoot(_ roots: [MediaMirrorRoot],
                            router: MediaMirrorRouter = .shared) -> MediaMirrorRoot? {
        router.health.rank(roots.map(\.remote)).first.map { roots[$0] }
    }

    enum StatusKind: Equatable {
        case reachable, unreachable, checking, unknown
    }

    /// Status line for one copy: what the user reads under its name.
    static func status(_ snapshot: MediaMirrorHealthSnapshot, isServing: Bool) -> (kind: StatusKind, text: String) {
        let serving = isServing ? " · " + localized("In use") : ""
        switch snapshot.state {
        case .reachable(let latency):
            let fmt = localized("Reachable · %@")
            return (.reachable, String(format: fmt, format(latency)) + serving)
        case .unreachable:
            return (.unreachable, localized("Not reachable from here") + serving)
        case .checking:
            return (.checking, localized("Checking…"))
        case .unknown:
            return (.unknown, localized("Not checked yet") + serving)
        }
    }

    static func format(_ latency: TimeInterval) -> String {
        latency < 1 ? "\(Int((latency * 1000).rounded())) ms" : String(format: "%.1f s", latency)
    }

    /// "remote/path" as shown in the lists.
    static func displayName(_ root: MediaMirrorRoot, remoteName: (String) -> String = { $0 }) -> String {
        remoteName(root.remote) + (root.path.isEmpty ? "" : "/\(root.path)")
    }

    private static func localized(_ key: String) -> String {
        Bundle.main.localizedString(forKey: key, value: key, table: nil)
    }
}

#endif
