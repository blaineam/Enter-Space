//
//  SyncConcurrencyPolicy.swift
//  Enter Space
//
//  How many checkers a scheduled sync may run, decided from what a check
//  actually costs at each endpoint instead of from one global number.
//

import Foundation

// tvOS is excluded, not ported. That target builds with
// SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, which makes this file's whole
// dependency surface — RcloneWorkingConfig.confURL, RcloneConfCrypto,
// RcloneConfPasswordManager.password, Rclone.getInstance() — MainActor-isolated
// there, so nothing here can reach them synchronously off the main actor. It is
// dead code on tvOS regardless: the target's SwiftFileList compiles this file
// but not one of its callers (no ScheduledSyncManager, ScheduledSyncView,
// ScheduledSync or EnterSpaceApp). Marking the members MainActor instead would
// break the platforms that DO use it, where a sync starts off the main actor.
#if os(iOS) || os(macOS)

/// Remote name → backend type, read from the working copy of rclone.conf and
/// cached against that file's identity.
///
/// Reads `RcloneWorkingConfig.confURL` — the copy the Go layer itself loads —
/// rather than `<group>/Documents/rclone.conf`; see the long note at
/// `DirectRcloneInterface.configPath` for why those are deliberately two
/// different files. Either of them may be encrypted, so `loadSections()`
/// handles both forms.
enum RemoteTypeIndex {

    // `nonisolated` on every member — a sync starts off the main actor, and
    // under SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor (which some targets set)
    // these would silently become MainActor-isolated and stop being callable
    // from there. See AppSuspensionGate for the long version.

    /// Backends that do no I/O of their own — the cost of a check belongs to
    /// whatever they wrap, so resolution follows their `remote =` through.
    ///
    /// `union` and `combine` are deliberately NOT here. Their upstreams are a
    /// space-separated list, and rclone remote names may contain spaces
    /// (`upstreams="""PCloud Syncs=PCloud Syncs: PCloud=PCloud:"""` is a real
    /// entry), so the list cannot be split unambiguously. They also span
    /// several backends at once, any one of which may be metered. Leaving them
    /// unresolved lands them in the conservative bucket, which is the right
    /// answer for both reasons.
    private nonisolated static let passthroughTypes: Set<String> = [
        "alias", "crypt", "chunker", "compress", "hasher"
    ]

    private nonisolated static let lock = NSLock()
    /// nonisolated(unsafe): every access goes through `lock`.
    private nonisolated(unsafe) static var sections: [String: [String: String]] = [:]
    private nonisolated(unsafe) static var stamp: String?

    /// The backend type that will really do the work for `remoteName`, with
    /// pass-through remotes followed: a crypt over an sftp answers `"sftp"`.
    ///
    /// Returns nil when the config can't be read, the remote isn't in it, or a
    /// pass-through chain is circular. Callers must treat nil as "unknown",
    /// never as "cheap".
    nonisolated static func effectiveType(of remoteName: String) -> String? {
        effectiveType(of: remoteName, in: loadSections())
    }

    /// Resolution against an already-parsed config table. Split out so the
    /// pass-through / cycle / on-the-fly rules are testable without a real
    /// rclone.conf on disk.
    nonisolated static func effectiveType(of remoteName: String,
                                          in table: [String: [String: String]]) -> String? {
        var name = remoteName
        var seen = Set<String>()

        while seen.insert(name).inserted {
            guard let section = table[name],
                  let type = section["type"]?.lowercased(),
                  !type.isEmpty else { return nil }
            guard passthroughTypes.contains(type) else { return type }
            guard let target = section["remote"], !target.isEmpty else { return type }
            guard let colon = target.firstIndex(of: ":") else {
                // No colon means the pass-through points at a path on this
                // device, e.g. an alias for the iCloud Drive folder.
                return "local"
            }
            let base = String(target[target.startIndex..<colon])
            guard !base.isEmpty else {
                // A LEADING colon is rclone's on-the-fly remote syntax —
                // ":s3,provider=Wasabi:bucket" names a backend that is not in
                // the config at all. Reading that as a local path would hand
                // an S3 the local checker count, so it stays unknown.
                return nil
            }
            name = base
        }
        return nil  // the config declares a cycle
    }

    /// Rebuilt only when rclone.conf changes size or mtime.
    ///
    /// `ScheduledSync.generateRcloneCommand()` is called from view code, so a
    /// per-call parse of a 19 KB file is not acceptable. Stamping on the file
    /// itself rather than a TTL means an edit is picked up immediately and an
    /// unchanged config is never re-read.
    private nonisolated static func loadSections() -> [String: [String: String]] {
        guard let url = RcloneWorkingConfig.confURL else { return [:] }

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? -1
        let modified = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
        let current = "\(size)@\(modified)"

        lock.lock()
        if stamp == current {
            let cached = sections
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [:] }

        // The working copy is NOT reliably plaintext, whatever its name and the
        // note at `DirectRcloneInterface.configPath` suggest — this very file
        // was 18988 bytes of INI at 20:45 and 25638 bytes of RCLONE_ENCRYPT_V0
        // at 21:11 on the machine this was written on. Reading it blind would
        // parse zero sections, every remote would resolve to "unknown", and
        // every sync would quietly fall back to the metered checker count with
        // nothing to show for it. That is exactly the failure this cache must
        // not have.
        //
        // Decrypting is cheap: `RcloneConfCrypto.decrypt` does not run scrypt,
        // it calls `RcloneDumpConfigPlaintext` and gets the config the Go layer
        // already holds decrypted in memory from startup.
        let plaintext: String
        if RcloneConfCrypto.isEncrypted(content) {
            guard let password = RcloneConfPasswordManager.password,
                  let decrypted = try? RcloneConfCrypto.decrypt(at: url, password: password) else {
                // No password yet, or the Go layer is not up. Not cached, so
                // the next call tries again.
                return [:]
            }
            plaintext = decrypted
        } else {
            plaintext = content
        }

        let parsed = parse(plaintext)
        // An empty parse is not cached: it means the file was missing or
        // unreadable, and caching that would pin the wrong answer until the
        // conf happened to change.
        guard !parsed.isEmpty else { return [:] }

        lock.lock()
        sections = parsed
        stamp = current
        lock.unlock()
        return parsed
    }

    /// Minimal INI parse. rclone writes `key=value` with no spaces and quotes
    /// values containing separators as `"""value"""`, so both forms are handled.
    nonisolated static func parse(_ content: String) -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        var current: String?

        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }

            if trimmed.hasPrefix("["), trimmed.hasSuffix("]") {
                let name = String(trimmed.dropFirst().dropLast())
                current = name
                result[name] = [:]
                continue
            }

            guard let section = current,
                  let equals = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[trimmed.startIndex..<equals]
                .trimmingCharacters(in: .whitespaces)
            var value = trimmed[trimmed.index(after: equals)...]
                .trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"\"\""), value.hasSuffix("\"\"\""), value.count >= 6 {
                value = String(value.dropFirst(3).dropLast(3))
            }
            result[section]?[key] = value
        }
        return result
    }
}

/// Concurrency for a scheduled sync, chosen per endpoint.
enum SyncConcurrencyPolicy {

    // `nonisolated` on every member — a sync starts off the main actor, and
    // under SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor (which some targets set)
    // these would silently become MainActor-isolated and stop being callable
    // from there. See AppSuspensionGate for the long version.

    /// A check here is a `stat()`: no network, no quota.
    private nonisolated static let localTypes: Set<String> = ["local", "memory"]

    /// Network-attached but not metered — typically a box the user owns on
    /// their own LAN. A check is one round trip, and concurrency is the only
    /// thing that hides the latency.
    ///
    /// `webdav` and `http` are excluded on purpose: they front self-hosted
    /// servers and throttled hosted ones (SharePoint) alike, and the config
    /// gives no reliable way to tell which.
    private nonisolated static let unmeteredNetworkTypes: Set<String> = [
        "sftp", "ftp", "smb", "nfs", "hdfs"
    ]

    /// Object stores. HTTP, one independent request per operation, built for
    /// thousands of them — the concurrency ceiling is the pipe, not a quota.
    ///
    /// These were wrongly lumped in with the metered clouds below, and the
    /// cost showed up immediately: a crypt-over-s3 destination ran at 695 KB/s
    /// on a 10Gbase-T link — 0.16% of it — with the machine 83% idle and no
    /// bandwidth limit in play, because 4 checkers against an object store is
    /// four round trips at a time and nothing else. `syncMoveConcurrency` in
    /// ICloudDestinationReshape already drew this distinction and gives object
    /// stores (32, 64); this had flattened "cloud" into one bucket and
    /// contradicted it.
    ///
    /// The thing that genuinely needs restraint is a QUOTA, not a network —
    /// pCloud, Drive, OneDrive, Dropbox and friends throttle and eventually
    /// ban. Those stay below, and stay at 4.
    private nonisolated static let objectStoreTypes: Set<String> = [
        "s3", "b2", "gcs", "google cloud storage", "azureblob", "swift", "oos"
    ]

    /// Cloud backends bill and rate-limit per API call, and a check IS an API
    /// call. This is the long-standing setting and it does not move.
    nonisolated static let meteredCheckers = 4

    /// `--checkers` is not only the per-file comparison pool: it is also the
    /// number of directory listings the march runs at once
    /// (`fs/march/march.go` sizes its listing goroutines from `ci.Checkers`).
    /// Against SFTP each of those listings is a network round trip, so on a
    /// deep tree four checkers means four round trips in flight and nothing
    /// else. Measured on the destination this was written for — a LAN NAS over
    /// SFTP — a run did 70,668 checks in 22m59s, about 51 a second. The cost
    /// is latency, not CPU, so the energy argument behind the flat 4 does not
    /// apply: these goroutines are parked on a socket, not burning cycles.
    ///
    /// Held to 16 rather than higher because each concurrent SFTP operation
    /// can cost an SSH channel and stock `sshd` is not generous with them
    /// (`MaxSessions 10`, `MaxStartups 10:30:100`). 16 is a 4× increase that
    /// still fits in a modest connection pool.
    private nonisolated static let unmeteredNetworkCheckers = 16

    /// rclone's own default. A local check is a stat, but a spinning external
    /// disk is still a disk, so this does not go higher.
    private nonisolated static let localCheckers = 8

    /// Object stores answer independent HTTP requests and do not care how many
    /// are in flight. Matches what `syncMoveConcurrency` already uses for the
    /// same backends, rather than inventing a second opinion.
    private nonisolated static let objectStoreCheckers = 64
    private nonisolated static let objectStoreTransfers = 32

    /// Transfers were left at 2 on the reasoning that they move BYTES, so
    /// bandwidth and memory bound them rather than round-trip latency. That is
    /// true of large files and wrong about small ones, which is most of a home
    /// directory.
    ///
    /// Measured on the sync this was written for, a Home -> NAS run over SFTP.
    /// The big files went first: 1,098 of 10,965 files carried 326.7 MB of the
    /// 438.7 MB. What remained was 9,867 files averaging 11.6 KB, moving at
    /// 3 KB/s for an ETA of 12h10m — about 7.7 seconds of round trip per file
    /// with two transfers in flight. Bandwidth was not the constraint: another
    /// sync to the same host hit 43.4 MB/s in the same minute. A small file
    /// costs an open, a write, a close and a set-modtime, and each is a round
    /// trip, so the tail of a backup is latency-bound exactly like the march
    /// that precedes it.
    ///
    /// So this follows `checkers`: spend concurrency where a round trip is
    /// free, and nowhere else. 8 for an unmetered network destination — half
    /// the checker count, because a transfer also holds a buffer and a
    /// connection for longer than a stat does. 4 (rclone's own default) when
    /// both ends are local. 2 everywhere else, which is where every metered
    /// cloud stays, and where iOS stays regardless of destination.
    nonisolated static let meteredTransfers = 2
    private nonisolated static let unmeteredNetworkTransfers = 8
    private nonisolated static let localTransfers = 4

    /// Transfers for a sync between these two endpoints, by the same rule as
    /// `checkers`: a metered end anywhere wins, because that is the end that
    /// bills and throttles.
    nonisolated static func transfers(sourceRemote: String?, destinationRemote: String?) -> Int {
        transfers(sourceRemote: sourceRemote, destinationRemote: destinationRemote,
                  typeOf: RemoteTypeIndex.effectiveType(of:))
    }

    /// `transfers` with the remote→backend-type lookup injected (tests).
    nonisolated static func transfers(sourceRemote: String?, destinationRemote: String?,
                                      typeOf: (String) -> String?) -> Int {
        #if os(macOS)
        let classes = [sourceRemote, destinationRemote].map { endpointClass(for: $0, typeOf: typeOf) }
        if classes.contains(.metered) { return meteredTransfers }
        if classes.contains(.unmeteredNetwork) { return unmeteredNetworkTransfers }
        if classes.contains(.objectStore) { return objectStoreTransfers }
        return localTransfers
        #else
        return meteredTransfers
        #endif
    }

    /// Checkers for a sync running between these two endpoints. `nil` means a
    /// plain filesystem path on this device.
    ///
    /// A check touches BOTH sides, so the rule is about the whole pair: if
    /// either end is metered the metered number wins, because that is the end
    /// that will rate-limit. Only when neither end is metered does the faster
    /// number apply.
    nonisolated static func checkers(sourceRemote: String?, destinationRemote: String?) -> Int {
        checkers(sourceRemote: sourceRemote, destinationRemote: destinationRemote,
                 typeOf: RemoteTypeIndex.effectiveType(of:))
    }

    /// `checkers` with the remote→backend-type lookup injected (tests).
    nonisolated static func checkers(sourceRemote: String?, destinationRemote: String?,
                                     typeOf: (String) -> String?) -> Int {
        #if os(macOS)
        // A metered end still wins: it is the one that bills, throttles and
        // eventually bans, and pairing it with a fast end does not make it
        // faster. Object stores come next — they are the highest number here
        // and would otherwise swamp a LAN box on the other side.
        let classes = [sourceRemote, destinationRemote].map { endpointClass(for: $0, typeOf: typeOf) }
        if classes.contains(.metered) { return meteredCheckers }
        if classes.contains(.unmeteredNetwork) { return unmeteredNetworkCheckers }
        if classes.contains(.objectStore) { return objectStoreCheckers }
        return localCheckers
        #else
        // iOS (the only platform left in this branch — see the file guard) is
        // bounded by rclone's per-operation buffers against a hard memory
        // ceiling, not by round-trip latency: overshooting there costs a
        // jetsam, not a slow run. See the chunk_size/upload_concurrency
        // connection string in ScheduledSyncManager for the other half of that
        // mitigation. Concurrency stays where it was.
        return meteredCheckers
        #endif
    }

    private enum EndpointClass {
        case local
        case unmeteredNetwork
        case objectStore
        case metered
    }

    private nonisolated static func endpointClass(for remoteName: String?,
                                                  typeOf: (String) -> String?) -> EndpointClass {
        // No remote at all is a plain path on this device.
        guard let remoteName, !remoteName.isEmpty else { return .local }
        // An unreadable config, an unknown remote, or a union/combine that
        // cannot be resolved has to be assumed metered — guessing "cheap" here
        // is what would storm somebody's API quota.
        guard let type = typeOf(remoteName) else { return .metered }
        if localTypes.contains(type) { return .local }
        if unmeteredNetworkTypes.contains(type) { return .unmeteredNetwork }
        if objectStoreTypes.contains(type) { return .objectStore }
        return .metered
    }
}

#endif
