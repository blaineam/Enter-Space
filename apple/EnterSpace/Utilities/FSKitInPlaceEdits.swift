//
//  FSKitInPlaceEdits.swift
//  Enter Space
//
//  A per-remote choice for whether files on the FSKit volume may be edited in place.
//
//  On a remote with streaming writes on, an existing file used to be replaceable only
//  whole: a tag editor patching a few MB of metadata into a film had to re-upload the
//  film. Where the remote's storage can write at an offset (SFTP, SMB, local folders,
//  Azure Files) the bridge now sends each write as a ranged write of just those bytes
//  (FSKIT.md §30–31). That is the default; this is the way to turn it off for one
//  remote, which puts the remote back to replacing files whole and refusing the edit.
//
//  Stored as the set of remotes that opted OUT, so a remote never configured is on.
//

#if os(macOS)
import Foundation
import Rclone

enum FSKitInPlaceEdits {
    private static let key = "fskitInPlaceEditsOffRemotes"

    private static var defaults: UserDefaults { .appGroup }

    static var optedOut: Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }

    static func isOn(_ remote: String) -> Bool { !optedOut.contains(remote) }

    /// Tell the bridge this remote's choice. Call before `RcloneStartVFSBridge` or
    /// `RcloneRefreshVFSBridgeRemote` for it: the bridge reads the choice when it builds
    /// the remote's filesystem.
    static func pushToBridge(for remote: String) {
        RcloneSetVFSBridgeInPlaceEdits(remote, isOn(remote))
    }

    /// Save the choice without applying it (provisioning before the bridge starts).
    static func store(_ on: Bool, for remote: String) {
        var current = optedOut
        if on { current.remove(remote) } else { current.insert(remote) }
        defaults.set(current.sorted(), forKey: key)
    }

    /// Save the choice and apply it now by rebuilding the remote in place on the volume
    /// (nothing under it is ever absent; see FSKIT.md §28). Edits in progress on it end.
    static func set(_ on: Bool, for remote: String) {
        store(on, for: remote)
        RcloneSetVFSBridgeInPlaceEdits(remote, on)
        Task.detached(priority: .userInitiated) {
            FSKitStreamingWrites.pushToBridge(for: remote)
            _ = RcloneRefreshVFSBridgeRemote(remote)
        }
    }
}
#endif
