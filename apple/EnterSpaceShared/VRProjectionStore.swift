//
//  VRProjectionStore.swift
//  EnterSpaceShared
//
//  Persists user-selected VR projections per file via iCloud KV Store.
//

import Foundation
import MediaStream

enum VRProjectionStore {
    private static var store: NSUbiquitousKeyValueStore { .gatedDefault }
    private static let prefix = "vrProjection:"

    /// Save a VR projection override for a file
    static func save(remote: String, path: String, projection: VRProjection) {
        let key = "\(prefix)\(remote):\(path)"
        store.set(projection.rawValue, forKey: key)
        store.synchronize()
    }

    /// Load a saved VR projection override for a file, returns nil if none saved
    static func load(remote: String, path: String) -> VRProjection? {
        let key = "\(prefix)\(remote):\(path)"
        guard let rawValue = store.string(forKey: key) else { return nil }
        return VRProjection(rawValue: rawValue)
    }

    /// Remove a saved VR projection override
    static func remove(remote: String, path: String) {
        let key = "\(prefix)\(remote):\(path)"
        store.removeObject(forKey: key)
        store.synchronize()
    }
}
