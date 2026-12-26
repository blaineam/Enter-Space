//
//  TheaterWatchStore.swift
//  Enter Space
//
//  Persistent watch-state store for the Theater player. Records playback
//  position / duration / finished-ness per playable item so the player can
//  resume where the user left off, mark episodes watched for auto-advance, and
//  drive the "Continue Watching" shelf. Also persists the user's playback
//  PREFERENCES (audio track / subtitle track / rate) per series + globally so
//  they survive resume, episode auto-advance, and app relaunches.
//
//  Storage is app-group `UserDefaults` (JSON blob) for now. Positions are
//  intentionally modelled as a flat, serialisable record set so they can later
//  sync to Apple TV.
//  // TODO: CloudKit sync (Phase F) — mirror `records` into a CKRecord zone so
//  //       positions follow the user across devices (iPhone → Apple TV).
//
//  Shared backend — a member of iOS, macOS AND the EnterSpaceTV target so
//  tvOS playback resumes at saved positions and drives its own Continue
//  Watching shelf off the same app-group record set.
//

import Foundation
import Combine
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// One playable item's watch state. `id` is a stable key (see
/// `TheaterWatchStore.movieID` / `episodeID`).
struct TheaterWatchRecord: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var positionSeconds: Double
    var durationSeconds: Double
    /// True once the item is watched past `finishedFraction` (or played to end).
    var finished: Bool
    var updatedAt: Date

    /// Fraction watched (0…1), clamped. 0 when duration is unknown.
    var progressFraction: Double {
        guard durationSeconds > 0 else { return 0 }
        return min(max(positionSeconds / durationSeconds, 0), 1)
    }
}

/// Identifies a media-selection option that carries NO usable language tag
/// (`extendedLanguageTag`/locale nil or "und" — such tracks render as bare
/// numbers in the system players' menus). Language matching can't re-find
/// these, so we remember WHERE the option sat in its selection group plus its
/// display name, and re-select by position on later items — episodes of a
/// series virtually always share track layout. `groupOptionCount` is the
/// shape guard: when a later item's group has a different option count the
/// fingerprint is NOT applied (asset default plays) and NOT clobbered.
struct TheaterTrackFingerprint: Codable, Equatable, Sendable {
    /// Position of the chosen option within its media selection group (0-based).
    /// For AUDIO fingerprints captured through the tracks channel this is the
    /// enabled track's index among the item's audio tracks (asset order) —
    /// verified to correspond to the audible group's option order.
    var groupOptionIndex: Int
    /// The option's `displayName` at capture time — refines index matching
    /// and can label the track in our own detail UI later.
    var optionDisplayName: String?
    /// Option count of the group at capture time (sanity/shape check).
    var groupOptionCount: Int
    /// The option's media characteristics at capture time (sorted raw values).
    var mediaCharacteristics: [String] = []
    /// `CMPersistentTrackID` of the underlying asset track, when the capture
    /// channel could resolve one (audio captured via `playerItem.tracks`).
    /// Strongest re-apply key for the same file — stable across sessions —
    /// and usually across sibling episodes muxed with the same layout.
    /// Optional ⇒ fingerprints persisted before this field existed decode
    /// unchanged (Codable back-compat).
    var trackID: Int?
}

/// The user's chosen playback settings — preferred audio track, subtitle /
/// caption track (or explicit "off"), and playback rate. Stored per SCOPE
/// (`TheaterPlayItem.preferenceScope`): one record per series so every episode
/// of a show — auto-advance included — keeps the same tracks, and one per
/// movie. Every explicit change ALSO updates a global record so a preference
/// made in one show seeds brand-new shows. Resolution: scope → global →
/// system default.
struct TheaterPlaybackPreferences: Codable, Equatable, Sendable {
    /// Preferred audio language (BCP-47 tag, e.g. "en" / "en-US"). nil ⇒ the
    /// user never made an explicit audio choice — leave the asset default.
    var audioLanguage: String?
    /// Accessibility characteristics of the chosen audio option (audio
    /// description) so "English (AD)" and plain "English" stay distinct.
    var audioCharacteristics: [String] = []
    /// Fingerprint of an explicitly chosen UNTAGGED audio option (no language
    /// metadata to match by). Mutually exclusive with `audioLanguage`: a
    /// later tagged choice clears the fingerprint and vice versa — the user's
    /// LAST choice wins. Optional ⇒ records persisted before this field
    /// existed decode unchanged (Codable back-compat).
    var audioFingerprint: TheaterTrackFingerprint?
    /// Preferred subtitle/caption language. nil with `legibleOff == false` ⇒
    /// the user never made a subtitle choice — leave the system default.
    var legibleLanguage: String?
    /// Accessibility characteristics of the chosen legible option (SDH).
    var legibleCharacteristics: [String] = []
    /// Fingerprint of an explicitly chosen UNTAGGED legible option — same
    /// mutual-exclusion and back-compat rules as `audioFingerprint`.
    var legibleFingerprint: TheaterTrackFingerprint?
    /// True when the user explicitly turned subtitles OFF (distinct from
    /// "never chose": OFF is re-applied on every item, never-chose is not).
    var legibleOff: Bool = false
    /// Preferred playback rate (the player's `defaultRate`); 1.0 = normal.
    var rate: Float = 1.0
    var updatedAt: Date = Date()
}

@MainActor
final class TheaterWatchStore: ObservableObject {

    /// Shared instance — the player and the library both read/write it, so a
    /// single source of truth keeps the Continue Watching shelf live.
    static let shared = TheaterWatchStore()

    /// An item is considered "finished" (and drops off Continue Watching) once
    /// watched past this fraction. Credits usually start around here.
    static let finishedFraction: Double = 0.92
    /// Below this many seconds we treat a saved position as "start over" and do
    /// not offer a resume (avoids resuming 2s in).
    static let minimumResumeSeconds: Double = 5
    /// A saved position past this many seconds is "meaningful" progress — the
    /// UI asks Resume-or-Start-Over before playing instead of auto-resuming
    /// (so restarting for a group never flashes a spoiler timestamp/frame).
    static let promptResumeSeconds: Double = 60

    @Published private(set) var records: [String: TheaterWatchRecord] = [:]
    /// Remembered playback settings, keyed by preference scope (series /
    /// movie). The global fallback lives under `globalPreferenceScope`.
    @Published private(set) var playbackPreferences: [String: TheaterPlaybackPreferences] = [:]

    private let defaults: UserDefaults?
    private var kvsObserver: NSObjectProtocol?
    private static let storageKey = "theaterWatchRecords"
    /// iCloud KVS mirror keys (roams watch history + playback preferences
    /// across the user's devices; KVS is the zero-cost channel the app
    /// already uses for gallery positions/config pokes).
    private static let kvsRecordsKey = "theaterWatchRecords.v1"
    private static let kvsPreferencesKey = "theaterPlaybackPreferences.v1"
    private static let preferencesStorageKey = "theaterPlaybackPreferences"
    #if os(tvOS)
    /// The newest records, also in defaults: the full file sits in Caches,
    /// which the system may purge.
    static let recentStorageKey = "theaterWatchRecords.recent"
    /// Set in the app-group suite once its old copy has been taken, so a second
    /// Apple TV user is not handed the same records.
    private static let recentCopiedKey = "theaterWatchRecords.recent.copied"

    /// `UserDefaults.standard` is per Apple TV user; the app-group suite may
    /// not be, or may not persist. A test's own suite holds its own copy.
    private var recentDefaults: UserDefaults? {
        #if DEBUG
        if TheaterDefaults.testGroup != nil { return defaults }
        #endif
        return defaults === TheaterDefaults.group ? .standard : defaults
    }

    /// Copy (never move) the copy an earlier build kept in the app group.
    static func copyRecent(from old: UserDefaults?, to new: UserDefaults?) {
        guard let old, let new, old !== new,
              new.data(forKey: recentStorageKey) == nil,
              !old.bool(forKey: recentCopiedKey),
              let data = old.data(forKey: recentStorageKey) else { return }
        new.set(data, forKey: recentStorageKey)
        old.set(true, forKey: recentCopiedKey)
    }

    private func saveRecentCopy() {
        if let recent = Self.tvNewestData(records, count: 200, limit: TheaterBlobStore.smallChoiceLimit) {
            recentDefaults?.set(recent, forKey: Self.recentStorageKey)
        }
    }
    #endif
    /// Reserved scope key for the global record. Real scopes are prefixed
    /// ("series:" / "movie:" / "ep:") so this can never collide.
    private static let globalPreferenceScope = "global"

    init(defaults: UserDefaults? = TheaterDefaults.group) {
        self.defaults = defaults
        load()
        loadPreferences()
        // iCloud roaming: pull whatever other devices pushed, then merge on
        // every external KVS change ("Apple TV history doesn't show on the
        // phone"). Records/preferences carry updatedAt — newest wins per key.
        NSUbiquitousKeyValueStore.gatedDefault.synchronize()
        mergeFromCloud()
        kvsObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.mergeFromCloud() }
        }
        // An Apple TV or Mac can sit in the background for days; external-change
        // deliveries are not guaranteed to reach a suspended app. Re-read iCloud
        // whenever the app comes forward so a position saved on another device
        // is there before the user presses Play.
        if let activeName = Self.didBecomeActiveName {
            activeObserver = NotificationCenter.default.addObserver(
                forName: activeName, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshFromCloud() }
            }
        }
    }

    private var activeObserver: NSObjectProtocol?

    private static var didBecomeActiveName: Notification.Name? {
        #if canImport(UIKit)
        return UIApplication.didBecomeActiveNotification
        #elseif canImport(AppKit)
        return NSApplication.didBecomeActiveNotification
        #else
        return nil
        #endif
    }

    /// Pull the latest positions other devices pushed. Call before deciding
    /// whether to offer Resume, so the prompt reflects the newest position.
    func refreshFromCloud() {
        guard !ICloudKVSGate.shouldAvoidOnThisThread else { return }
        NSUbiquitousKeyValueStore.gatedDefault.synchronize()
        mergeFromCloud()
    }

    // MARK: - Stable ids

    /// Stable id for a movie: prefer the TMDB id, else fall back to the concrete
    /// file location so unmatched movies still resume.
    nonisolated static func movieID(tmdbID: Int?, remote: String?, path: String?) -> String {
        if let tmdbID { return "movie:tmdb:\(tmdbID)" }
        let remote = remote ?? ""
        let path = path ?? ""
        return "movie:file:\(remote)\u{1F}\(path)"
    }

    /// Stable id for an episode: TMDB show id + SxxEyy when available, else the
    /// concrete file location. Keeps a rewatch of the same episode on one key.
    nonisolated static func episodeID(tmdbID: Int?, season: Int?, episode: Int?,
                                      remote: String, fullPath: String) -> String {
        if let tmdbID, let season, let episode {
            return String(format: "ep:tmdb:%d:S%02dE%02d", tmdbID, season, episode)
        }
        return "ep:file:\(remote)\u{1F}\(fullPath)"
    }

    // MARK: - Reads

    func record(for id: String) -> TheaterWatchRecord? { records[id] }

    /// The newest record kept under any of an item's watch ids
    /// (`TheaterPlayItem.watchIDs`). An item's metadata id (TMDB) can change
    /// between scans — an .nfo read from one copy of a mirrored folder and not
    /// another, a new TMDB match, Fix Match — while its file id does not, so
    /// progress is written under both and read from whichever is newest.
    func record(for ids: [String]) -> TheaterWatchRecord? {
        var best: TheaterWatchRecord?
        for id in ids {
            guard let rec = records[id] else { continue }
            if best == nil || rec.updatedAt > best!.updatedAt { best = rec }
        }
        return best
    }

    /// Resume position for an item, or nil when there's nothing sensible to
    /// resume to (finished, unknown, or only a few seconds in).
    func resumePosition(for id: String) -> Double? {
        resumePosition(for: [id])
    }

    /// `resumePosition(for:)` across every watch id of one item.
    func resumePosition(for ids: [String]) -> Double? {
        guard let record = record(for: ids), !record.finished else { return nil }
        guard record.positionSeconds > Self.minimumResumeSeconds else { return nil }
        // Never resume into the credits tail.
        if record.durationSeconds > 0,
           record.progressFraction >= Self.finishedFraction { return nil }
        return record.positionSeconds
    }

    /// Resume position worth PROMPTING about (Resume vs Start Over): the item
    /// is meaningfully in progress (> `promptResumeSeconds` in, not finished,
    /// not into the credits tail). nil ⇒ play without asking.
    func promptResumePosition(for id: String) -> Double? {
        promptResumePosition(for: [id])
    }

    /// `promptResumePosition(for:)` across every watch id of one item.
    func promptResumePosition(for ids: [String]) -> Double? {
        guard let position = resumePosition(for: ids),
              position > Self.promptResumeSeconds else { return nil }
        return position
    }

    /// "H:MM:SS" / "M:SS" label for the Resume button, e.g. "1:07:32".
    nonisolated static func timeLabel(for seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    /// In-progress items (0 < progress < finishedFraction, not finished),
    /// newest `updatedAt` first — drives Continue Watching.
    func inProgress() -> [TheaterWatchRecord] {
        records.values
            .filter { rec in
                guard !rec.finished else { return false }
                guard rec.positionSeconds > Self.minimumResumeSeconds else { return false }
                // Unknown duration: keep it (we still have a position to resume).
                guard rec.durationSeconds > 0 else { return true }
                let f = rec.progressFraction
                return f > 0 && f < Self.finishedFraction
            }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: - Writes

    /// Record the current position + duration for an item. Auto-marks finished
    /// once past `finishedFraction`.
    func record(id: String, position: Double, duration: Double) {
        record(ids: [id], position: position, duration: duration)
    }

    /// Record one item's position under every one of its watch ids, so a later
    /// lookup finds it whichever id the item resolves to then.
    func record(ids: [String], position: Double, duration: Double) {
        guard position.isFinite, position >= 0, !ids.isEmpty else { return }
        let existing = record(for: ids)
        let dur = (duration.isFinite && duration > 0) ? duration : (existing?.durationSeconds ?? 0)
        let finished = dur > 0 && (position / dur) >= Self.finishedFraction
        let now = Date()
        // Well into an earlier part of something already watched is a rewatch:
        // it is in progress again. A brief look or scrub leaves it watched.
        let rewatching = dur > 0 && !finished && position > Self.promptResumeSeconds
        for id in Self.unique(ids) {
            records[id] = TheaterWatchRecord(
                id: id,
                positionSeconds: position,
                durationSeconds: dur,
                finished: finished || (!rewatching && (records[id]?.finished ?? false)),
                updatedAt: now
            )
        }
        persist()
    }

    /// Force an item finished (played to end / advanced past). Keeps its
    /// duration so progress math stays sane.
    func markFinished(id: String) {
        markFinished(ids: [id])
    }

    /// `markFinished(id:)` under every watch id of one item.
    func markFinished(ids: [String]) {
        guard !ids.isEmpty else { return }
        let existing = record(for: ids)
        let dur = existing?.durationSeconds ?? 0
        let now = Date()
        for id in Self.unique(ids) {
            records[id] = TheaterWatchRecord(
                id: id,
                positionSeconds: dur > 0 ? dur : (existing?.positionSeconds ?? 0),
                durationSeconds: dur,
                finished: true,
                updatedAt: now
            )
        }
        persist()
    }

    private nonisolated static func unique(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// Clear a single item's state (e.g. user chose "start over").
    ///
    /// Writes a newer "position 0" record rather than deleting the key: every
    /// push merges the iCloud copy first, so a deleted key would come straight
    /// back from there (and from every other device). A newer reset wins the
    /// newest-first merge everywhere and offers no resume.
    func clear(id: String) {
        records[id] = TheaterWatchRecord(id: id, positionSeconds: 0,
                                         durationSeconds: records[id]?.durationSeconds ?? 0,
                                         finished: false, updatedAt: Date())
        persist()
    }

    // MARK: - Playback preferences (audio / subtitles / rate)

    /// The preference record to APPLY for a scope: the scoped record when the
    /// user has made a choice in this series/movie, else the global record
    /// (a choice made anywhere seeds new shows), else nil ⇒ system default.
    func resolvedPlaybackPreferences(scope: String) -> TheaterPlaybackPreferences? {
        playbackPreferences[scope] ?? playbackPreferences[Self.globalPreferenceScope]
    }

    /// Persist an explicit user change. Writes BOTH the item's scope and the
    /// global record so the preference follows the user into other titles.
    func recordPlaybackPreferences(_ preferences: TheaterPlaybackPreferences, scope: String) {
        var stamped = preferences
        stamped.updatedAt = Date()
        playbackPreferences[scope] = stamped
        playbackPreferences[Self.globalPreferenceScope] = stamped
        persistPreferences()
    }

    // MARK: - Persistence

    private func loadPreferences() {
        guard let defaults else {
            playbackPreferences = [:]
            print("[TheaterPrefs] store load FAILED no-app-group-suite")
            return
        }
        guard let data = TheaterBlobStore.data(
            forKey: Self.preferencesStorageKey, in: defaults,
            keepInDefaultsUpTo: TheaterBlobStore.smallChoiceLimit) else {
            playbackPreferences = [:]
            print("[TheaterPrefs] store load empty")
            return
        }
        guard let decoded = try? JSONDecoder().decode([String: TheaterPlaybackPreferences].self, from: data) else {
            playbackPreferences = [:]
            print("[TheaterPrefs] store load FAILED undecodable bytes=\(data.count)")
            return
        }
        playbackPreferences = decoded
        print("[TheaterPrefs] store load scopes=\(decoded.count)")
    }

    private func persistPreferences() {
        guard let data = try? JSONEncoder().encode(playbackPreferences) else {
            print("[TheaterPrefs] store write FAILED encode")
            return
        }
        guard let defaults else {
            print("[TheaterPrefs] store write FAILED no-app-group-suite")
            return
        }
        TheaterBlobStore.set(data, forKey: Self.preferencesStorageKey, in: defaults,
                             keepInDefaultsUpTo: TheaterBlobStore.smallChoiceLimit)
        // Read-back so the device log proves the app-group suite actually
        // accepted the write on this platform (cfprefsd denials are silent).
        let persisted = TheaterBlobStore.data(
            forKey: Self.preferencesStorageKey, in: defaults,
            keepInDefaultsUpTo: TheaterBlobStore.smallChoiceLimit) == data
        print("[TheaterPrefs] store write \(persisted ? "ok" : "FAILED read-back") "
              + "scopes=\(playbackPreferences.count) bytes=\(data.count)")
        pushPreferencesToCloud()
    }

    private func load() {
        #if os(tvOS)
        Self.copyRecent(from: defaults, to: recentDefaults)
        #endif
        guard let data = TheaterBlobStore.data(forKey: Self.storageKey, in: defaults),
              let decoded = try? JSONDecoder().decode([String: TheaterWatchRecord].self, from: data) else {
            records = [:]
            #if os(tvOS)
            if let recent = recentDefaults?.data(forKey: Self.recentStorageKey),
               let kept = try? JSONDecoder().decode([String: TheaterWatchRecord].self, from: recent) {
                records = kept
            }
            #endif
            return
        }
        records = decoded
        #if os(tvOS)
        // At once, not at the next change: the file may be purged before then.
        if !records.isEmpty { saveRecentCopy() }
        #endif
    }

    private func saveRecords(_ data: Data) {
        TheaterBlobStore.set(data, forKey: Self.storageKey, in: defaults)
        #if os(tvOS)
        saveRecentCopy()
        #endif
    }

    #if os(tvOS)
    /// The newest `count` records encoded, halving until they fit in `limit`.
    static func tvNewestData(_ records: [String: TheaterWatchRecord],
                             count: Int, limit: Int) -> Data? {
        let sorted = records.values.sorted { $0.updatedAt > $1.updatedAt }
        var keep = count
        while keep > 0 {
            let newest = Dictionary(sorted.prefix(keep).map { ($0.id, $0) },
                                    uniquingKeysWith: { first, _ in first })
            if let data = try? JSONEncoder().encode(newest), data.count <= limit { return data }
            keep /= 2
        }
        return nil
    }
    #endif

    private func persist() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        saveRecords(data)
        pushRecordsToCloud()
    }

    // MARK: - iCloud roaming (KVS)

    /// Push local records to KVS. The whole map rides one key; KVS caps a
    /// value at 1 MB, so if the library's history ever outgrows ~400 KB the
    /// push keeps only the newest entries (local storage keeps everything).
    private func pushRecordsToCloud() {
        // The whole map rides one key, and mergeFromCloud has not been able to see
        // the other devices' entries. The next change after recovery pushes.
        if ICloudKVSGate.shouldAvoidOnThisThread { return }
        // The whole map rides one key, so writing this device's map as-is would
        // erase any newer record another device pushed since this one last
        // merged (watch on Apple TV, then play anything on the phone: the TV's
        // position was gone from iCloud). Merge the cloud copy in first.
        mergeFromCloud()
        var toPush = records
        if var data = try? JSONEncoder().encode(toPush) {
            if data.count > 400_000 {
                let newest = records.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(400)
                toPush = Dictionary(uniqueKeysWithValues: newest.map { ($0.id, $0) })
                guard let trimmed = try? JSONEncoder().encode(toPush) else { return }
                data = trimmed
            }
            let kvs = NSUbiquitousKeyValueStore.gatedDefault
            kvs.set(data, forKey: Self.kvsRecordsKey)
            kvs.synchronize()
        }
    }

    private func pushPreferencesToCloud() {
        if ICloudKVSGate.shouldAvoidOnThisThread { return }
        guard let data = try? JSONEncoder().encode(playbackPreferences) else { return }
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        kvs.set(data, forKey: Self.kvsPreferencesKey)
        kvs.synchronize()
    }

    /// Merge cloud state into local: per-record / per-scope, newer
    /// `updatedAt` wins; local-only entries always survive. Persists (and
    /// re-publishes) only when something actually changed.
    private func mergeFromCloud() {
        let kvs = NSUbiquitousKeyValueStore.gatedDefault
        var recordsChanged = false
        if let data = kvs.data(forKey: Self.kvsRecordsKey),
           let remote = try? JSONDecoder().decode([String: TheaterWatchRecord].self, from: data) {
            for (id, rec) in remote {
                if let local = records[id] {
                    if rec.updatedAt > local.updatedAt { records[id] = rec; recordsChanged = true }
                } else {
                    records[id] = rec
                    recordsChanged = true
                }
            }
        }
        var prefsChanged = false
        if let data = kvs.data(forKey: Self.kvsPreferencesKey),
           let remote = try? JSONDecoder().decode([String: TheaterPlaybackPreferences].self, from: data) {
            for (scope, pref) in remote {
                if let local = playbackPreferences[scope] {
                    if pref.updatedAt > local.updatedAt {
                        playbackPreferences[scope] = pref
                        prefsChanged = true
                    }
                } else {
                    playbackPreferences[scope] = pref
                    prefsChanged = true
                }
            }
        }
        if recordsChanged, let data = try? JSONEncoder().encode(records) {
            saveRecords(data)
        }
        if prefsChanged, let data = try? JSONEncoder().encode(playbackPreferences) {
            TheaterBlobStore.set(data, forKey: Self.preferencesStorageKey, in: defaults,
                                 keepInDefaultsUpTo: TheaterBlobStore.smallChoiceLimit)
        }
        if recordsChanged || prefsChanged {
            print("[TheaterPrefs] cloud-merge records=\(recordsChanged) prefs=\(prefsChanged)")
        }
    }
}
