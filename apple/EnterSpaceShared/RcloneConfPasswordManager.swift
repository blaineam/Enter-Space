//
//  RcloneConfPasswordManager.swift
//  EnterSpaceShared
//
//  Owns the user-supplied password for an encrypted `rclone.conf` (the file
//  starts with `RCLONE_ENCRYPT_V0:`). Two storage tiers:
//
//   1. iCloud-synced keychain (preferred) so a user with multiple devices
//      doesn't have to re-enter on each one.
//   2. Device-local keychain fallback when iCloud Keychain is disabled or
//      sync hasn't propagated yet.
//
//  The password itself is what `rclone` needs as `RCLONE_CONFIG_PASS`.
//  No derived-key cache: rclone's conf encryption is `SHA256("[" + pw +
//  "][rclone-config]")` (see fs/config/crypt.go SetConfigPassword), not
//  scrypt — so the FPE's 5 MB jetsam ceiling isn't a constraint here.
//  The scrypt cache that exists in the rclone fork is for crypt://
//  remote backends, which is a separate concern.
//

import Foundation
import Rclone

public enum RcloneConfPasswordManager {

    // MARK: - Password storage

    /// What `clearPassword` leaves in the iCloud-synced item instead of
    /// the password. Deleting the item alone didn't reach other devices:
    /// each keeps a device-local copy (the fallback for when iCloud
    /// Keychain lags), which then answered, and those devices went on
    /// encrypting with the password the user had cleared. The marker syncs
    /// like the password did and outranks every other copy until a new
    /// password is set. Not something a person can type as a password.
    static let clearedMarker = "\u{0}enter-space-conf-password-cleared"

    /// Returns the user-saved rclone.conf password, or `nil` if none is set
    /// (or it was cleared on any device). Reads iCloud Keychain first, then
    /// falls back to the device-local keychain so a freshly synced device
    /// doesn't appear "logged out" before iCloud Keychain has had a chance
    /// to propagate.
    public static var password: String? {
        if KeychainManager.shared.getStringSynced(forKey: KeychainManager.rcloneConfPasswordKey) == clearedMarker {
            return nil
        }
        if let icloud = KeychainManager.shared.getString(forKey: KeychainManager.rcloneConfPasswordKey),
           !icloud.isEmpty, icloud != clearedMarker {
            remember(icloud)
            return icloud
        }
        if let local = KeychainManager.shared.getStringDeviceLocal(forKey: KeychainManager.rcloneConfPasswordKey),
           !local.isEmpty, local != clearedMarker {
            remember(local)
            return local
        }
        // NEITHER TIER ANSWERED — but a refusal is not the same as "no
        // password set", and this one decrypts the config.
        //
        // Observed: the keychain started declining reads (-25308) mid-session,
        // both tiers returned nil, the conf password went nil, and the Go
        // library could no longer decrypt `rclone.conf` — which is stored in
        // its `RCLONE_ENCRYPT_V0:` form on disk. The repair then failed with
        //
        //     didn't find section in config file ("Stronghold")
        //
        // which reads as "your remote is gone" and is nothing of the sort: the
        // config was intact and simply unreadable.
        //
        // The password does not change during a session, so once read it is
        // kept. A locked keychain now costs nothing to a process that already
        // asked once.
        if KeychainManager.shared.lastReadWasBlocked, let cached = cachedPassword {
            fputs("⚠️ [RcloneConfPassword] Keychain refused the read; using the password already loaded this session.\n", stderr)
            return cached
        }
        return nil
    }

    /// The last conf password successfully read, for the life of the process.
    /// Guarded because config loading happens on several queues at once.
    private static let cacheLock = NSLock()
    private static var lastKnownPassword: String?

    private static func remember(_ password: String) {
        cacheLock.lock(); lastKnownPassword = password; cacheLock.unlock()
    }

    private static var cachedPassword: String? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return lastKnownPassword
    }

    /// True iff a password is stored. Useful for SwiftUI gating without
    /// holding the password value in view state.
    public static var isSet: Bool { password != nil }

    /// Errors surfaced to the settings UI when the on-disk re-encryption
    /// step fails (storage write succeeds but rclone couldn't actually
    /// rewrite the file with the new key — this is what the user feels
    /// when "I set a password but my conf is still plaintext").
    public enum SetPasswordError: Error, LocalizedError {
        case rcloneEncryptFailed(String)
        public var errorDescription: String? {
            switch self {
            case .rcloneEncryptFailed(let msg):
                return "Saved the password, but rclone failed to re-encrypt rclone.conf: \(msg)"
            }
        }
    }

    /// Persist a new conf password AND immediately re-encrypt rclone.conf
    /// on disk so the file actually changes from plaintext to
    /// `RCLONE_ENCRYPT_V0:` form (or rotates to the new key, if it was
    /// already encrypted). Writes to both keychain tiers — iCloud-synced
    /// first, device-local as fallback — so the FPE can read the password
    /// even when iCloud Keychain is locked. Posts
    /// `rcloneConfPasswordChanged` so the running RC server gets restarted
    /// with the new `RCLONE_CONFIG_PASS` env var.
    ///
    /// Throws if the rclone-side encrypt fails. The keychain write still
    /// happens before the throw, so callers can decide whether to roll
    /// back; in practice the settings UI just shows the error and leaves
    /// the password stored (next launch / restart will retry the encrypt
    /// because the on-disk file is still plaintext while the password is
    /// set — the visible mismatch surfaces it to the user).
    public static func setPassword(_ password: String) throws {
        let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try clearPassword()
            return
        }
        _ = KeychainManager.shared.setString(trimmed, forKey: KeychainManager.rcloneConfPasswordKey)
        _ = KeychainManager.shared.setStringDeviceLocal(trimmed, forKey: KeychainManager.rcloneConfPasswordKey)
        // Re-encrypt the on-disk rclone.conf via the rclone Go layer.
        // The currently-loaded in-memory config is preserved; SaveConfig
        // just rewrites the file with the new key. Without this call the
        // password would only affect future _decryption_ via
        // `RCLONE_CONFIG_PASS` — the file would stay plaintext, which is
        // exactly the bug the user hit on TestFlight.
        var err: NSError?
        let ok = RcloneEncryptConfig(trimmed, &err)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        if !ok {
            throw SetPasswordError.rcloneEncryptFailed(err?.localizedDescription ?? "unknown error")
        }
    }

    /// Wipe both keychain tiers AND rewrite rclone.conf back to plaintext
    /// on disk. Used when the user clears the field in settings.
    public static func clearPassword() throws {
        // Decrypt-and-save first so the on-disk file is actually plaintext
        // by the time we drop the keychain entry. If we cleared the
        // keychain first, an interrupted run would leave an encrypted
        // conf with no way to reach the password — bricking the install.
        var err: NSError?
        let ok = RcloneDecryptConfig(&err)
        // Every copy the reads can reach, older locations included: a copy
        // left in one of them was found again by the next read and the
        // config was encrypted again, as if the password had never been
        // cleared.
        _ = KeychainManager.shared.deleteEverywhere(forKey: KeychainManager.rcloneConfPasswordKey)
        // Tell the other devices: their own copies would otherwise keep
        // encrypting. They save their config unencrypted on their next sync.
        _ = KeychainManager.shared.setString(clearedMarker, forKey: KeychainManager.rcloneConfPasswordKey)
        cacheLock.lock(); lastKnownPassword = nil; cacheLock.unlock()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        if !ok {
            throw SetPasswordError.rcloneEncryptFailed(err?.localizedDescription ?? "unknown error")
        }
    }

    /// Fired when the stored password changes. The Rclone wrapper and
    /// the settings field both observe this so the running RC server can
    /// be restarted with the new credential and the UI can re-render the
    /// "set" / "not set" indicator.
    public static let didChangeNotification = Notification.Name("rcloneConfPasswordChanged")
}
