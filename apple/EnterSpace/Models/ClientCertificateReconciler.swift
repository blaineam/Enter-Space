//
//  ClientCertificateReconciler.swift
//  EnterSpace
//
//  Keeps client-certificate identities and remote configs consistent:
//   • writes every identity's files (the File Provider extension can't read
//     the Keychain, so the app puts them on disk) — at launch and whenever
//     iCloud delivers new config or Keychain data;
//   • rewrites any non-portable (absolute) certificate path in a remote's
//     config to its portable relative form. Both devices converge on the same
//     text, so the rewrite can never ping-pong through config sync.
//   • answers "which remotes use this certificate?" so deleting one can warn.
//

import Foundation

@MainActor
enum ClientCertificateReconciler {

    /// Files + path normalization. Returns how many remote configs changed.
    @discardableResult
    static func run(rcloneManager: RcloneManager) async -> Int {
        await run(store: RcloneRemoteConfigStore(rcloneManager: rcloneManager))
    }

    @discardableResult
    static func run(store: RemoteConfigStore, manager: ClientCertificateManager? = nil) async -> Int {
        (manager ?? ClientCertificateManager.shared).reloadFromKeychain()
        var changed = 0
        for remote in store.remoteList where ClientCertificateLogic.supports(remoteType: remote.type) {
            guard let config = try? await store.config(of: remote.name) else { continue }
            let updates = ClientCertificateLogic.portableUpdates(config: config, remoteType: remote.type)
            guard !updates.isEmpty else { continue }
            do {
                try await store.update(remote.name, parameters: updates)
                changed += 1
            } catch {
                continue
            }
        }
        return changed
    }

    /// Remotes whose config selects `cert`.
    static func remotesUsing(_ cert: ClientCertificate, rcloneManager: RcloneManager) async -> [String] {
        await remotesUsing(cert, store: RcloneRemoteConfigStore(rcloneManager: rcloneManager))
    }

    static func remotesUsing(_ cert: ClientCertificate, store: RemoteConfigStore) async -> [String] {
        var configs: [String: [String: String]] = [:]
        for remote in store.remoteList where ClientCertificateLogic.supports(remoteType: remote.type) {
            guard var section = try? await store.config(of: remote.name) else { continue }
            section["type"] = remote.type
            configs[remote.name] = section
        }
        return ClientCertificateLogic.remotes(using: cert.id, in: configs)
    }
}
