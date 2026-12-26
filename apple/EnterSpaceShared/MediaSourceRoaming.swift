//
//  MediaSourceRoaming.swift
//  EnterSpaceShared
//
//  Cross-device roaming for the Theater + Photos LIBRARY SOURCE LISTS.
//
//  WHY THIS EXISTS
//  ---------------
//  rclone remotes already roam (rclone.conf syncs through iCloud KVS +
//  Keychain with a generation stamp — see Rclone.swift's ConfigReconcile).
//  But the SOURCE LISTS did not: `TheaterSource` rows lived only in
//  app-group defaults and Photos `MediaIndexSource` rows only in the local
//  encrypted DB. A fresh Apple TV therefore had all the remotes but no idea
//  WHICH folders were libraries, so Theater/Photos showed nothing until a
//  peer's `.enterspace/` cache was probed by luck. This module roams the two
//  lists the same way the rclone config roams:
//
//    * JSON-encoded [(remote, path)] payload in iCloud KVS,
//    * mirrored to app-group defaults as the local/offline fallback tier,
//    * stamped with a MONOTONIC generation; on conflict the higher
//      generation wins (whole-list last-write-wins, exactly like the
//      rclone.conf sync — deletions must propagate, so lists are never
//      unioned).
//
//  Consumers keep a per-device "adopted generation" marker (app-group, so it
//  never roams) and REPLACE their local list only when the roamed list's
//  generation is strictly newer. Publishing marks its own generation adopted
//  so a device never re-applies its own write, and adoption never
//  republishes — that would ping-pong generations between devices.
//
//  All entry points are @MainActor (consumers are the @MainActor
//  view-models) and hard no-ops in screenshot mode so demo data can never
//  leak into the user's real iCloud KVS (same guard as Rclone.updateConfig).
//

import Foundation

@MainActor
enum MediaSourceRoaming {

    /// One roamed library folder: a remote + a path on it.
    struct Source: Codable, Equatable, Sendable {
        var remote: String
        var path: String

        init(remote: String, path: String) {
            self.remote = remote
            self.path = path
        }

        /// Slash-insensitive identity for diffing local vs roamed lists
        /// ("Photos", "/Photos" and "Photos/" are the same folder).
        var normalizedID: String { remote + "\u{1F}" + Self.normalized(path) }

        static func normalized(_ path: String) -> String {
            var p = path
            while p.hasPrefix("/") { p.removeFirst() }
            while p.hasSuffix("/") { p.removeLast() }
            return p
        }
    }

    /// The two roamed lists. Raw value scopes every storage key.
    enum Domain: String, CaseIterable, Sendable {
        case photos
        case theater
        /// The Music library's folders (`MusicLibrary.sources`).
        case music
    }

    // MARK: - Keys (mirrors the "enter-space-user-rclone.conf" idiom)

    private static let keyPrefix = "enter-space-media-sources."

    static func payloadKey(_ domain: Domain) -> String { keyPrefix + domain.rawValue }
    static func generationKey(_ domain: Domain) -> String { payloadKey(domain) + ".gen" }
    /// Per-device marker of the last generation this device applied
    /// (or published). App-group only — deliberately never synced.
    private static func adoptedKey(_ domain: Domain) -> String { payloadKey(domain) + ".adopted" }

    /// App-group defaults — the local fallback tier + the adopted marker.
    private static var groupDefaults: UserDefaults? {
        #if os(tvOS) && DEBUG
        if let testGroup = TheaterDefaults.testGroup { return testGroup }
        #endif
        return UserDefaults(suiteName: ESAppGroup.id)
    }

    // MARK: - Generations

    private static func parseGen(_ s: String?) -> Int64 {
        Int64((s ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    private static func kvsGeneration(_ domain: Domain, kvs: NSUbiquitousKeyValueStore) -> Int64 {
        parseGen(kvs.string(forKey: generationKey(domain)))
    }

    private static func groupGeneration(_ domain: Domain) -> Int64 {
        parseGen(groupDefaults?.string(forKey: generationKey(domain)))
    }

    static func adoptedGeneration(_ domain: Domain) -> Int64 {
        parseGen(groupDefaults?.string(forKey: adoptedKey(domain)))
    }

    static func markAdopted(_ generation: Int64, domain: Domain) {
        groupDefaults?.set(String(generation), forKey: adoptedKey(domain))
    }

    // MARK: - Read (newest across tiers)

    /// The newest roamed list across the KVS + app-group tiers, or nil when
    /// no device has ever published this domain. Higher generation wins; KVS
    /// wins a same-generation tie (same priority order as ConfigReconcile).
    static func roamed(_ domain: Domain) -> (sources: [Source], generation: Int64)? {
        if EnterSpaceScreenshotMode.isActive { return nil }
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        let kvsGen = kvsGeneration(domain, kvs: kvs)
        let groupGen = groupGeneration(domain)

        var candidates: [(gen: Int64, data: Data?)] = [
            (kvsGen, kvs.data(forKey: payloadKey(domain))),
            (groupGen, groupDefaults?.data(forKey: payloadKey(domain))),
        ]
        if groupGen > kvsGen { candidates.reverse() }

        for candidate in candidates {
            guard candidate.gen > 0,
                  let data = candidate.data,
                  let list = try? JSONDecoder().decode([Source].self, from: data) else { continue }
            return (list, candidate.gen)
        }
        return nil
    }

    /// The roamed list ONLY when it's strictly newer than what this device
    /// last adopted/published — i.e. "there is something new to apply".
    /// Callers apply it (whole-list replace) and then `markAdopted`.
    static func pendingAdoption(_ domain: Domain) -> (sources: [Source], generation: Int64)? {
        guard let roamed = roamed(domain),
              roamed.generation > adoptedGeneration(domain) else { return nil }
        return roamed
    }

    // MARK: - Write (intentional local edit)

    /// Publish the device's current list after an INTENTIONAL add/remove:
    /// stamp a fresh generation above everything synced and write payload +
    /// generation to both tiers, so a deletion (newer generation, shorter
    /// list) beats any stale copy everywhere. Marks the new generation
    /// adopted locally so this device never re-applies its own write.
    static func publish(_ sources: [Source], domain: Domain) {
        if EnterSpaceScreenshotMode.isActive { return }
        // Waits for an answering daemon: the new generation has to beat the one
        // iCloud holds, which an empty read cannot tell us.
        ICloudKVSGate.whenResponsive { publishNow(sources, domain: domain) }
    }

    private static func publishNow(_ sources: [Source], domain: Domain) {
        guard let payload = try? JSONEncoder().encode(sources) else { return }
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        let generation = max(
            kvsGeneration(domain, kvs: kvs),
            groupGeneration(domain),
            adoptedGeneration(domain)
        ) + 1

        kvs.set(payload, forKey: payloadKey(domain))
        kvs.set(String(generation), forKey: generationKey(domain))
        groupDefaults?.set(payload, forKey: payloadKey(domain))
        groupDefaults?.set(String(generation), forKey: generationKey(domain))
        markAdopted(generation, domain: domain)
        kvs.synchronize()
    }

    /// One-time bootstrap for devices whose list PRE-DATES roaming: if the
    /// local list is non-empty and no device has ever published this domain,
    /// publish it so peers (the Apple TV especially) learn the folders
    /// without the user having to re-edit sources.
    static func bootstrapPublishIfUnpublished(_ sources: [Source], domain: Domain) {
        if EnterSpaceScreenshotMode.isActive { return }
        guard !sources.isEmpty else { return }
        // "No device ever published" needs a real answer from iCloud.
        ICloudKVSGate.whenResponsive {
            guard roamed(domain) == nil else { return }
            publishNow(sources, domain: domain)
        }
    }

    /// The roamed list this device should apply now, or nil. On Apple TV an
    /// empty local list takes the roamed one whatever the adopted marker says:
    /// the store can be purged, or move, while the marker survives.
    static func listToApply(_ domain: Domain, localIsEmpty: Bool) -> (sources: [Source], generation: Int64)? {
        #if os(tvOS)
        if localIsEmpty { return roamed(domain) }
        #endif
        return pendingAdoption(domain)
    }

    #if os(tvOS)
    /// An add/remove made on an Apple TV, which may not hold the whole list:
    /// read-modify-write of the roamed list, so only the folders named here
    /// change. Waits for iCloud to answer. `apply` gets the list published.
    static func edit(_ domain: Domain, adding: [Source] = [], removing: [Source] = [],
                     local: [Source], apply: @escaping @MainActor ([Source]) -> Void) {
        if EnterSpaceScreenshotMode.isActive { return }
        ICloudKVSGate.whenResponsive {
            let kvs = NSUbiquitousKeyValueStore.gatedDefault
            kvs.synchronize()
            var base: [Source]
            if let data = kvs.data(forKey: payloadKey(domain)) {
                // A list this build cannot read is not one to replace.
                guard let list = try? JSONDecoder().decode([Source].self, from: data) else {
                    apply(local)
                    return
                }
                base = list
            } else {
                // iCloud holds none: everything this TV knows of.
                base = groupDefaults?.data(forKey: payloadKey(domain))
                    .flatMap { try? JSONDecoder().decode([Source].self, from: $0) } ?? []
                for source in local where !base.contains(where: { $0.normalizedID == source.normalizedID }) {
                    base.append(source)
                }
            }
            let removed = Set(removing.map(\.normalizedID))
            base.removeAll { removed.contains($0.normalizedID) }
            for source in adding where !base.contains(where: { $0.normalizedID == source.normalizedID }) {
                base.append(source)
            }
            publishNow(base, domain: domain)
            apply(base)
        }
    }
    #endif

    // MARK: - Change hook

    /// The domains whose payload/generation changed in an iCloud KVS
    /// `didChangeExternallyNotification` — consumers filter on this so
    /// unrelated KVS traffic (rclone.conf sync, favorites…) is ignored.
    static func changedDomains(in notification: Notification) -> Set<Domain> {
        guard let keys = notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] else {
            return []
        }
        var changed: Set<Domain> = []
        for domain in Domain.allCases
        where keys.contains(payloadKey(domain)) || keys.contains(generationKey(domain)) {
            changed.insert(domain)
        }
        return changed
    }
}

// MARK: - TMDB key roaming

extension MediaSourceRoaming {

    /// LEGACY iCloud KVS key that used to mirror the TMDB key in plaintext. The
    /// key now lives only in the synchronizable iCloud Keychain; this key is read
    /// once to migrate, then removed from KVS.
    private static var tmdbKeyKVSKey: String { "enter-space-theater-tmdb-key" }

    /// Migrates any plaintext TMDB key out of app-group defaults and iCloud KVS
    /// into the Keychain. Called at launch, on library init and on KVS changes.
    static func syncTMDBKey() {
        if EnterSpaceScreenshotMode.isActive { return }
        ICloudKVSGate.whenResponsive { syncTMDBKeyNow() }
    }

    private static func syncTMDBKeyNow() {
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        let roamedRaw = kvs.string(forKey: tmdbKeyKVSKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Also moves a legacy defaults value into the Keychain.
        let localKey = TheaterConfiguration.tmdbAPIKey
        if localKey == nil, let roamedRaw, !roamedRaw.isEmpty {
            TheaterConfiguration.tmdbAPIKey = roamedRaw
        }
        // Only drop the KVS copy once the Keychain holds a key.
        if TheaterConfiguration.tmdbAPIKey != nil, kvs.object(forKey: tmdbKeyKVSKey) != nil {
            kvs.removeObject(forKey: tmdbKeyKVSKey)
            kvs.synchronize()
        }
    }

    /// Kept for call sites: the key is no longer published to KVS; this only
    /// scrubs any leftover plaintext copy.
    static func publishTMDBKey() {
        if EnterSpaceScreenshotMode.isActive { return }
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        if kvs.object(forKey: tmdbKeyKVSKey) != nil {
            kvs.removeObject(forKey: tmdbKeyKVSKey)
            kvs.synchronize()
        }
    }
}

// MARK: - Source display

extension MediaIndexSource {
    /// Human-friendly label for the "scanning …" line + the sources UI.
    /// Mirrors TheaterSource.displayName. Lives here (shared) so the tvOS
    /// target gets it too — it used to sit in PhotosLibraryCoordinator.swift,
    /// which is `#if !os(tvOS)`.
    var displayName: String {
        let cleanRemote = remote.hasSuffix(":") ? String(remote.dropLast()) : remote
        let trimmedPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmedPath.isEmpty ? cleanRemote : "\(cleanRemote)/\(trimmedPath)"
    }
}
