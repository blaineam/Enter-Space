//
//  BackupVerification.swift
//  Enter Space
//
//  Proves a backup is restorable by actually restoring from it.
//
//  WHY THIS EXISTS
//  ---------------
//  Nothing in Enter Space ever verified a backup. A sync's health was judged
//  purely by whether the rclone job exited without errors — which says the
//  TRANSFER worked, not that the bytes at rest are readable, not that the
//  version history is navigable, and not that a restore would produce the
//  original file. Those are different claims, and only the last one matters.
//
//  This is the single feature that separates "I have backups" from "I have
//  recovery". A monthly drill that restores real files to a scratch directory
//  and hash-compares them is cheap, and it converts an article of faith into a
//  dated, evidenced statement the UI can show:
//
//      Recovery verified 3 Aug 2026 — 25/25 files restored and matched.
//      Oldest recoverable version: 14 Feb 2026.
//
//  DESIGN CONSTRAINTS
//  ------------------
//    - Never writes anywhere the user's data lives. Restores go to a scratch
//      directory that is torn down afterwards, always, including on failure.
//    - Bounded cost: sample a handful of files with a byte ceiling, not the
//      whole backup. A drill that costs real money in egress will be turned
//      off.
//    - Stratified sampling. Picking 25 random files from the live tree only
//      ever tests the newest state. The sample must span AGES — recent files,
//      files from old snapshots, and at least one deleted-and-versioned file —
//      because the old versions are exactly the ones that quietly rot.
//    - Honest failure. A drill that can't obtain a file reports which file and
//      why. "Verification failed" with no detail is not actionable.
//

import Foundation
import Combine
import CryptoKit

/// One file's drill result.
///
/// `nonisolated`, like `CatalogVersion` and `ResolvedItem` and for the same
/// reason: `EnterSpaceShared` also compiles into `EnterSpaceTV`, which is built
/// with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`. Without the annotation
/// these values — and the pure functions over them — become main-actor
/// isolated on that target only, and the sampling layer stops being callable
/// from the background work that gathers its input. Elsewhere it is a no-op.
public nonisolated struct VerificationSample: Identifiable, Hashable, Codable {
    public var id: String { "\(path)|\(capturedAt.timeIntervalSince1970)" }

    /// Destination-tree-relative path.
    public var path: String
    /// Which point in history this sample was drawn from.
    public var capturedAt: Date
    /// The fs the bytes were pulled from.
    public var sourceFs: String
    public var expectedSize: Int64
    public var actualSize: Int64?
    /// Hash comparison result. `.notAvailable` when the backend supplied no
    /// reference hash — size + successful read is still a real signal, and is
    /// reported as such rather than as a pass we can't justify.
    public var integrity: Integrity
    public var error: String?

    public enum Integrity: String, Hashable, Codable {
        case matched
        case mismatched
        case sizeOnlyMatched
        case notAvailable
        case failed
    }

    public init(
        path: String, capturedAt: Date, sourceFs: String,
        expectedSize: Int64, actualSize: Int64? = nil,
        integrity: Integrity, error: String? = nil
    ) {
        self.path = path; self.capturedAt = capturedAt; self.sourceFs = sourceFs
        self.expectedSize = expectedSize; self.actualSize = actualSize
        self.integrity = integrity; self.error = error
    }

    /// Did this sample's bytes actually come back intact? `.notAvailable` is
    /// deliberately NOT a pass and NOT a failure: it means the drill fetched
    /// something but had nothing trustworthy to compare it against, which is a
    /// statement about our records, not about the backup.
    public var isPass: Bool { integrity == .matched || integrity == .sizeOnlyMatched }

    /// Did this sample prove something is WRONG with the backup?
    public var isFailure: Bool { integrity == .mismatched || integrity == .failed }
}

/// The result of one drill.
public nonisolated struct VerificationReport: Identifiable, Hashable, Codable {
    public var id: UUID
    public var syncID: UUID
    public var syncName: String
    public var startedAt: Date
    public var finishedAt: Date
    public var samples: [VerificationSample]

    /// Oldest instant from which at least one file was successfully restored.
    /// This is the honest answer to "how far back can I actually go?", as
    /// opposed to "how far back do directory listings appear to go".
    public var oldestVerifiedInstant: Date?

    /// Bytes actually transferred by the drill.
    public var bytesTransferred: Int64

    public var outcome: Outcome

    /// Why a `.skipped` drill was skipped, in the user's terms. Nil for every
    /// other outcome. Without this the UI can only say "not checked", which is
    /// indistinguishable from "we forgot" — and the whole point of this
    /// subsystem is that the user should never have to guess.
    public var skipReason: String?

    public enum Outcome: String, Hashable, Codable {
        case passed
        /// Some samples failed. The backup is not necessarily broken, but the
        /// claim "this is restorable" is no longer supportable as-is.
        case partial
        case failed
        /// Could not run — no catalog data, destination unreachable, offline.
        /// Explicitly NOT a failure of the backup.
        case skipped
    }

    /// How strong is the strongest evidence in this report?
    ///
    /// `sizeOnlyMatched` means the file came back and was the right LENGTH —
    /// nothing more. It would catch a truncated or replaced-by-empty file and
    /// would not catch a single flipped byte. Every passing sample in real
    /// reports from 2026-08-21 was size-only (25 of 25 on every clean sync),
    /// because none of those backends returned a checksum to compare against.
    ///
    /// A screen that says "Recovery verified" off the back of that is claiming
    /// more than it knows, so the UI asks this and says which it got.
    public var checksummedCount: Int { samples.filter { $0.integrity == .matched }.count }
    public var sizeOnlyCount: Int { samples.filter { $0.integrity == .sizeOnlyMatched }.count }

    /// True when NOTHING in this report was checked by checksum.
    public var isSizeOnlyEvidence: Bool { checksummedCount == 0 && sizeOnlyCount > 0 }

    public var passedCount: Int {
        samples.filter { $0.integrity == .matched || $0.integrity == .sizeOnlyMatched }.count
    }

    /// Samples that prove something is wrong, for the "which files?" list.
    public var failedSamples: [VerificationSample] { samples.filter { $0.isFailure } }

    public init(
        id: UUID = UUID(), syncID: UUID, syncName: String,
        startedAt: Date, finishedAt: Date, samples: [VerificationSample],
        oldestVerifiedInstant: Date?, bytesTransferred: Int64, outcome: Outcome,
        skipReason: String? = nil
    ) {
        self.id = id; self.syncID = syncID; self.syncName = syncName
        self.startedAt = startedAt; self.finishedAt = finishedAt
        self.samples = samples; self.oldestVerifiedInstant = oldestVerifiedInstant
        self.bytesTransferred = bytesTransferred; self.outcome = outcome
        self.skipReason = skipReason
    }

    // `skipReason` was added after the first reports were persisted, so decode
    // it leniently rather than throwing away a user's whole verification
    // history on upgrade — the history IS the evidence this feature exists to
    // accumulate.
    private enum CodingKeys: String, CodingKey {
        case id, syncID, syncName, startedAt, finishedAt, samples
        case oldestVerifiedInstant, bytesTransferred, outcome, skipReason
    }
}

/// Bounds on a drill's cost.
public nonisolated struct VerificationBudget: Hashable {
    public var maxFiles: Int
    public var maxBytes: Int64
    public var maxDuration: TimeInterval
    /// Skip entirely when the network is metered / low-data mode is on.
    public var requiresUnmeteredNetwork: Bool

    public static let `default` = VerificationBudget(
        maxFiles: 25,
        maxBytes: 256 * 1024 * 1024,
        maxDuration: 10 * 60,
        requiresUnmeteredNetwork: true
    )

    public init(maxFiles: Int, maxBytes: Int64, maxDuration: TimeInterval, requiresUnmeteredNetwork: Bool) {
        self.maxFiles = maxFiles; self.maxBytes = maxBytes
        self.maxDuration = maxDuration; self.requiresUnmeteredNetwork = requiresUnmeteredNetwork
    }
}

public nonisolated enum BackupVerification {

    /// How often a sync should be drilled.
    public static let drillInterval: TimeInterval = 30 * 24 * 60 * 60

    /// Spread of the extra wait added to `drillInterval`, up to ten days.
    public static let drillJitterSpread: TimeInterval = 10 * 24 * 60 * 60

    /// Deterministic per-sync jitter in `0..<drillJitterSpread`.
    ///
    /// Stable for a given sync on purpose. Drawing randomly per sweep would
    /// move the finish line every time we looked at it, so an unlucky sync
    /// could be perpetually one roll away from due and never actually drill.
    public static func drillJitter(for syncID: UUID) -> TimeInterval {
        var hash: UInt64 = 1469598103934665603
        for byte in withUnsafeBytes(of: syncID.uuid, Array.init) {
            hash = (hash ^ UInt64(byte)) &* 1099511628211
        }
        return drillJitterSpread * (Double(hash % 10_000) / 10_000)
    }

    // MARK: - Sampling

    /// Choose the sample set for a drill, stratified across history.
    ///
    /// Pure and deterministic given `seed`, so it is unit-testable and so a
    /// re-run of a failed drill tests the SAME files. Must include, when
    /// available: files from the newest run, files from the oldest run still
    /// in the catalog, at least one `.versioned` entry, and at least one path
    /// that no longer exists live.
    ///
    /// HOW THE GUARANTEES ARE MADE
    /// ---------------------------
    /// A uniform random draw over `candidates` does NOT give you these. The
    /// live tree of the newest run outnumbers every dated snapshot by orders of
    /// magnitude — a home directory has hundreds of thousands of live files and
    /// a few hundred displaced ones per run — so uniform sampling tests the
    /// newest state 99.9% of the time. That is precisely the state that is
    /// least likely to be rotten, because it was written most recently and is
    /// the copy every other screen in the app already looks at. So the four
    /// guaranteed picks happen FIRST, out of their own strata, before any
    /// general fill.
    ///
    /// After the guaranteed picks, the remaining budget is filled round-robin
    /// over the runs OLDEST FIRST, so a small budget still spreads across the
    /// history instead of being eaten by whichever run happens to be biggest.
    ///
    /// DEDUPLICATION IS BY `contentFs`, NOT BY ROW
    /// -------------------------------------------
    /// Two catalog rows from different runs describing an unchanged file point
    /// at the SAME object at the destination. Fetching it twice proves nothing
    /// extra and spends the byte budget twice, so the same `contentFs` is only
    /// ever sampled once. A consequence worth knowing: a sync whose oldest run
    /// contains nothing but unchanged files that are still live will get no
    /// distinct "oldest run" pick — correctly, because there are no distinct
    /// old bytes to test.
    public static func selectSamples(
        candidates: [CatalogVersion],
        budget: VerificationBudget,
        seed: UInt64
    ) -> [CatalogVersion] {
        guard budget.maxFiles > 0, budget.maxBytes > 0, !candidates.isEmpty else { return [] }

        // Only rows whose bytes we could actually go and get. A row flipped to
        // `.prunedByRetention` is KNOWN to be gone — drilling it would report a
        // failure we already understand and would teach the user to ignore
        // failures. And a file bigger than the whole byte ceiling can never fit
        // however the budget is spent.
        let usable = candidates.filter {
            $0.presence == .present && !$0.contentFs.isEmpty && $0.size <= budget.maxBytes
                && !isNotWorthVerifying($0.path)
        }
        guard !usable.isEmpty else { return [] }

        // Run ordering comes from the FULL candidate list, not the usable
        // subset: which run is newest is a fact about the history, and a run
        // whose every row happens to be unfetchable must not silently promote
        // an older run to "newest" and make the sample look age-spanning when
        // it isn't.
        var runCapturedAt: [UUID: Date] = [:]
        for candidate in candidates {
            runCapturedAt[candidate.runID] = max(runCapturedAt[candidate.runID] ?? .distantPast,
                                                 candidate.capturedAt)
        }
        // uuidString tie-break so two runs finishing in the same instant order
        // identically on every machine and every re-run.
        let runsOldestFirst = runCapturedAt
            .sorted { ($0.value, $0.key.uuidString) < ($1.value, $1.key.uuidString) }
            .map(\.key)
        let newestRunID = runsOldestFirst.last
        let oldestRunID = runsOldestFirst.first

        // "No longer exists live" means: absent from the newest run's live
        // tree. Not "absent from every live tree" — a file deleted last Tuesday
        // is present in plenty of older live trees, and it is exactly the file
        // we most want to prove is still recoverable.
        let liveNowPaths = Set(candidates.filter { $0.kind == .live && $0.runID == newestRunID }.map(\.path))

        var rng = SeededGenerator(seed: seed)
        // Sort before shuffling so the result depends only on the SET of
        // candidates and the seed, never on the order SQLite handed rows back.
        let pool = shuffle(usable.sorted { $0.id < $1.id }, using: &rng)

        var chosen: [CatalogVersion] = []
        var chosenContent = Set<String>()
        var bytes: Int64 = 0

        /// Take the first still-affordable, not-yet-chosen entry from `list`,
        /// advancing `cursor` past everything it rejected. Rejections are
        /// permanent: `bytes` only ever grows, so an entry that doesn't fit now
        /// will never fit later.
        func take(from list: [CatalogVersion], cursor: inout Int) -> Bool {
            while cursor < list.count {
                guard chosen.count < budget.maxFiles else { return false }
                let candidate = list[cursor]
                cursor += 1
                guard !chosenContent.contains(candidate.contentFs) else { continue }
                let size = max(0, candidate.size)
                guard bytes + size <= budget.maxBytes else { continue }
                chosen.append(candidate)
                chosenContent.insert(candidate.contentFs)
                bytes += size
                return true
            }
            return false
        }

        // ── Guaranteed strata, in the order the doc comment promises ───────
        // Order matters when `maxFiles` is small: newest-run first because it
        // is what a restore most often needs, then oldest-run because that is
        // what makes the sample span ages at all (and is why a two-file budget
        // over a multi-run catalog can never be drawn only from the newest
        // run), then the two content-shape strata.
        var strata: [[CatalogVersion]] = []
        if let newestRunID {
            strata.append(pool.filter { $0.runID == newestRunID })
        }
        if let oldestRunID, oldestRunID != newestRunID {
            strata.append(pool.filter { $0.runID == oldestRunID })
        }
        strata.append(pool.filter { $0.kind == .versioned })
        strata.append(pool.filter { !liveNowPaths.contains($0.path) })

        for stratum in strata {
            var cursor = 0
            _ = take(from: stratum, cursor: &cursor)
        }

        // ── Fill the remainder, round-robin oldest run first ───────────────
        var byRun: [UUID: [CatalogVersion]] = [:]
        for candidate in pool { byRun[candidate.runID, default: []].append(candidate) }
        var cursors: [UUID: Int] = [:]
        while chosen.count < budget.maxFiles {
            var progressed = false
            for runID in runsOldestFirst {
                guard chosen.count < budget.maxFiles else { break }
                var cursor = cursors[runID] ?? 0
                let took = take(from: byRun[runID] ?? [], cursor: &cursor)
                cursors[runID] = cursor
                progressed = progressed || took
            }
            if !progressed { break }
        }

        // Oldest first, so a drill works forward through history and a partial
        // run (time budget, cancellation) has still tested the OLD end — the
        // end that rots.
        return chosen.sorted {
            ($0.capturedAt, $0.path, $0.contentFs) < ($1.capturedAt, $1.path, $1.contentFs)
        }
    }

    /// Fisher-Yates, driven by our own generator.
    ///
    /// Deliberately not `Array.shuffled(using:)`: the standard library makes no
    /// promise about which algorithm it uses, so a stdlib change could silently
    /// alter which files a given seed selects. The promise "a re-run of a failed
    /// drill tests the SAME files" has to be ours to keep.
    static func shuffle(_ items: [CatalogVersion], using rng: inout SeededGenerator) -> [CatalogVersion] {
        var out = items
        guard out.count > 1 else { return out }
        for index in stride(from: out.count - 1, to: 0, by: -1) {
            let swapWith = Int(rng.next(upperBound: UInt64(index + 1)))
            out.swapAt(index, swapWith)
        }
        return out
    }

    /// SplitMix64. Small, fast, and — the only property that matters here —
    /// reproducible from a seed on every platform and every OS version.
    public struct SeededGenerator: RandomNumberGenerator {
        private var state: UInt64

        public init(seed: UInt64) { self.state = seed }

        public mutating func next() -> UInt64 {
            state = state &+ 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        /// Unbiased [0, upperBound) via rejection — modulo would skew the low
        /// indices, which for a stratified sampler means quietly favouring
        /// whichever files sort first.
        public mutating func next(upperBound: UInt64) -> UInt64 {
            guard upperBound > 1 else { return 0 }
            let limit = UInt64.max - (UInt64.max % upperBound)
            var value = next()
            while value >= limit { value = next() }
            return value % upperBound
        }
    }

    /// A stable seed for one sync at one point in its history.
    ///
    /// Keyed on the NEWEST run rather than the clock, deliberately: the sample
    /// set stays identical while the backup is unchanged (so re-running a
    /// failed drill re-tests the files that failed, and the user can watch a
    /// fix take effect), and rolls to a fresh set the moment a new backup run
    /// changes what there is to test.
    public static func seed(syncID: UUID, runID: UUID) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325 // FNV-1a offset basis
        for byte in Array(syncID.uuidString.utf8) + Array(runID.uuidString.utf8) {
            hash ^= UInt64(byte)
            hash = hash &* 0x1000_0000_01B3
        }
        return hash
    }

    // MARK: - Verifying one sample

    /// Verify one sample by restoring it to `scratchDirectory` and comparing.
    /// The caller owns creating and destroying `scratchDirectory`.
    ///
    /// The restored copy is deleted as soon as it has been compared, so the
    /// peak scratch footprint of a drill is ONE file rather than the whole
    /// sample set. The caller's teardown of `scratchDirectory` is the backstop,
    /// Absolute path of the ORIGINAL this version was copied from, when the
    /// source is somewhere we can stat.
    ///
    /// Only local sources: a remote-to-remote sync's "source" is another
    /// backend, and reaching across the network to ask about it is not worth it
    /// when the answer only downgrades an alarm. `nil` keeps the failure.
    static func sourcePath(for sample: CatalogVersion, sourceFs: String?) -> String? {
        guard let sourceFs, !sourceFs.isEmpty else { return nil }
        let (remote, root) = BackupFs.split(sourceFs)
        guard remote == nil || remote?.isEmpty == true, !root.isEmpty else { return nil }
        return (root as NSString).appendingPathComponent(sample.path)
    }

    /// OS scratch that must never be spent a sample on.
    ///
    /// A drill gets a handful of files and every one of them should be able to
    /// tell the user something about whether their DATA is recoverable.
    /// `.DS_Store` cannot: Finder rewrites and deletes it constantly, so it is
    /// the file most likely to have moved on since the backup and least likely
    /// to matter if it has. In real reports it was 4 of 20 "not found" failures
    /// on one sync — samples spent proving nothing, and then reported as a
    /// backup that could not be restored.
    ///
    /// Excluded from SELECTION rather than forgiven at judgement: a sample that
    /// passes on `.DS_Store` is just as useless as one that fails on it, and
    /// the budget is small enough that a wasted slot has a real cost.
    ///
    /// `DefaultSyncExcludes` already keeps most of these OUT of new backups —
    /// this is about the catalog rows that predate those rules, and about
    /// syncs that opted out of the built-in excludes.
    /// ENTER SPACE'S OWN CONTROL FILES ARE A SEPARATE, STRONGER CASE
    /// -------------------------------------------------------------
    /// OS litter is merely worthless to drill. Our own files are worse than
    /// that: sampling one produces a PERMANENT false failure that no amount of
    /// re-running can clear.
    ///
    /// We write them AT THE DESTINATION, and we keep writing them after the
    /// run that catalogued them has finished — so the size recorded in the
    /// catalog is stale the moment it is taken. Running the backup again
    /// cannot converge, because the run itself touches them again on its way
    /// out. That is precisely the "it fails every time and a successful backup
    /// doesn't fix it" report.
    ///
    /// Observed on a Photos -> FORTRESS backup that failed every single check:
    ///   .pbsdb                              13,815,808 -> 13,852,672 bytes
    ///                                       (36,864 = nine 4 KiB SQLite pages)
    ///   .enterspace/media-index/manifest.json  3,893,640 -> 3,893,645
    ///   .enterspace/media-index/manifest.meta         34 -> 39
    ///
    /// The control-file test itself lives in `BackupControlFiles` because the
    /// RECORDER needs the same answer — a file we exclude from sampling but
    /// still catalogue is a row that exists only to be skipped. One predicate,
    /// two callers, no drift.
    static func isNotWorthVerifying(_ path: String) -> Bool {
        if BackupControlFiles.isOurs(path) { return true }

        let name = (path as NSString).lastPathComponent
        switch name {
        case ".DS_Store", ".localized", "Thumbs.db", "desktop.ini", "Icon\r", "Icon":
            return true
        default:
            return false
        }
    }

    /// Does this error mean "the object simply is not there"?
    ///
    /// Matched on the message because the backends surface it as a plain
    /// string through the bridge — rclone says "object not found", local
    /// copies raise NSFileReadNoSuchFile. Deliberately narrow: a timeout or a
    /// permissions refusal must NOT be waved through as a deletion.
    static func isNotFound(_ error: Error) -> Bool {
        let text = describe(error).lowercased()
        if text.contains("object not found") || text.contains("not found")
            || text.contains("no such file") || text.contains("directory not found") {
            return true
        }
        return (error as NSError).code == NSFileReadNoSuchFileError
    }

    /// not the primary mechanism.
    public static func verify(
        sample: CatalogVersion,
        scratchDirectory: URL,
        /// Where this sync reads FROM, so a missing object can be checked
        /// against the original. Optional because older callers and the tests
        /// do not supply it; without it a not-found stays a failure, which is
        /// the safe direction to be wrong in.
        sourceFs: String? = nil
    ) async -> VerificationSample {

        func result(
            _ integrity: VerificationSample.Integrity,
            actual: Int64? = nil,
            error: String? = nil
        ) -> VerificationSample {
            VerificationSample(
                path: sample.path, capturedAt: sample.capturedAt, sourceFs: sample.contentFs,
                expectedSize: sample.size, actualSize: actual, integrity: integrity, error: error
            )
        }

        guard sample.presence == .present else {
            return result(.failed, error:
                "Enter Space's records say this version was already removed by version-history "
                + "retention, so there is nothing left at the destination to restore.")
        }
        guard !sample.contentFs.isEmpty else {
            return result(.failed, error: "No content location was recorded for this version.")
        }

        // The scratch filename is derived from a DIGEST, never from the path.
        // `sample.path` is remote data: it can contain "..", a leading "/", or
        // anything else a backend will happily store, and joining that onto a
        // scratch URL is a directory-traversal write outside the sandbox we
        // promised to stay inside. Nothing downstream needs the tree shape.
        let localPath = scratchDirectory
            .appendingPathComponent(scratchFileName(for: sample.contentFs)).path
        defer { try? FileManager.default.removeItem(atPath: localPath) }

        let (remote, remotePath) = BackupFs.split(sample.contentFs)
        do {
            if let remote, !remote.isEmpty {
                try await DirectRcloneInterface.shared.downloadFile(
                    remote: remote, remotePath: remotePath, localPath: localPath)
            } else {
                // Local destination — an external drive, another volume, a
                // network mount. Copied rather than read in place so the drill
                // exercises a real read of every byte instead of trusting a
                // stat, and so we hash a stable snapshot.
                //
                // String paths, not URLs: `URL(fileURLWithPath:)` normalises to
                // NFD and the destination path came out of the catalog exactly
                // as the backend spelled it. Round-tripping it through URL is
                // how "file not found" on a perfectly present file happens.
                try FileManager.default.copyItem(atPath: remotePath, toPath: localPath)
            }
        } catch {
            // A FETCH FAILURE IS ONLY A FAILURE IF THE FILE SHOULD STILL BE THERE.
            //
            // Measured on real reports: 40 samples across three syncs failed
            // with "object not found", and for every single one of them the
            // SOURCE file was gone from the Mac too — `.DS_Store`,
            // `.gradle/kotlin-profile/*`, `.claude/sessions/*`, Ari's
            // `DispatchQueue/*.json`. All churn. These syncs are mirrors, so
            // when the source file disappeared the next run correctly deleted
            // the destination copy; the catalog simply still held a row saying
            // it had been backed up. Nothing was lost and nothing was broken,
            // and the screen said "Recovery unverified".
            //
            // That is the failure mode this whole feature is supposed to avoid:
            // an alarm that is wrong often enough to be ignored. So when the
            // object is missing at the destination AND missing at the source,
            // this is `.notAvailable` — not a pass, not a failure, a statement
            // about our records. `.failed` is reserved for a file the source
            // still has, which is the case that really does mean the backup
            // cannot give it back.
            // Never let OS scratch fail a report, even if it was somehow
            // selected — `isNotWorthVerifying` should have excluded it, and a
            // `.DS_Store` says nothing about recoverability either way.
            if Self.isNotWorthVerifying(sample.path) {
                return result(.notAvailable, error:
                    "This is a Finder housekeeping file that macOS rewrites and removes on its own. "
                    + "Whether it is still at the destination says nothing about your data.")
            }
            if Self.isNotFound(error), let source = Self.sourcePath(for: sample, sourceFs: sourceFs),
               !FileManager.default.fileExists(atPath: source) {
                return result(.notAvailable, error:
                    "This version is no longer at the destination, and the original is no longer on "
                    + "this Mac either — so the backup removed it because you deleted it. Nothing is "
                    + "missing from your backup.")
            }
            return result(.failed, error: describe(error))
        }

        guard let attributes = try? FileManager.default.attributesOfItem(atPath: localPath),
              let actualSize = (attributes[.size] as? NSNumber)?.int64Value else {
            return result(.failed, error:
                "The file was fetched but could not be read back afterwards, which usually means "
                + "the transfer reported success without writing anything.")
        }

        // Hash when the backend gave us one to compare against. This is the
        // only comparison that actually proves the bytes are the bytes.
        if let expected = sample.hash, !expected.isEmpty,
           let kind = sample.hashKind, !kind.isEmpty {
            if let actual = fileHash(atPath: localPath, kind: kind) {
                if actual.caseInsensitiveCompare(expected) == .orderedSame {
                    return result(.matched, actual: actualSize)
                }
                return result(.mismatched, actual: actualSize, error:
                    "The restored copy's \(kind.uppercased()) checksum doesn't match the one recorded "
                    + "when this file was backed up. The copy at the destination has changed since it "
                    + "was written.")
            }
            // Unknown hash algorithm (a backend we don't implement locally).
            // Fall through to the size comparison rather than calling this a
            // failure — the bytes may be perfect and we simply can't tell.
        }

        // rclone reports a size of -1 for objects whose length the backend
        // won't state. Successfully reading such a file is a real signal, but
        // it is not a comparison, and saying "passed" here would be a claim we
        // cannot support.
        guard sample.size >= 0 else {
            return result(.notAvailable, actual: actualSize, error:
                "This backend records neither a checksum nor a size for this file, so Enter Space "
                + "could confirm only that it downloads.")
        }

        if actualSize == sample.size {
            return result(.sizeOnlyMatched, actual: actualSize)
        }
        return result(.mismatched, actual: actualSize, error:
            "The restored copy is \(actualSize) bytes but the backup recorded \(sample.size). "
            + "The file at the destination is not the file that was backed up.")
    }

    /// A collision-free, traversal-free scratch name for one object.
    static func scratchFileName(for contentFs: String) -> String {
        SHA256.hash(data: Data(contentFs.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Hex digest of a local file, streamed a megabyte at a time.
    ///
    /// Streamed, not `Data(contentsOf:)`: a drill's byte ceiling is 256 MB and
    /// a single sampled file may be most of it. Reading that into one `Data`
    /// costs the whole file in resident memory, and `FileHandle.readData`
    /// retains every chunk it has ever returned until the enclosing autorelease
    /// pool drains — hence the per-iteration pool.
    static func fileHash(atPath path: String, kind: String) -> String? {
        switch kind.lowercased() {
        case "md5":            return digest(path: path, using: Insecure.MD5())
        case "sha1":           return digest(path: path, using: Insecure.SHA1())
        case "sha256", "sha-256": return digest(path: path, using: SHA256())
        default:               return nil
        }
    }

    private static func digest<H: HashFunction>(path: String, using initial: H) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hasher = initial
        while true {
            let chunk: Data? = autoreleasepool { try? handle.read(upToCount: 1 << 20) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// rclone surfaces most failures as `NSError` with a Go string inside.
    /// Passed through verbatim: a drill that says "verification failed" without
    /// naming the reason is exactly the unactionable report this file exists to
    /// replace.
    static func describe(_ error: Error) -> String {
        let message = (error as NSError).localizedDescription
        return message.isEmpty ? String(describing: error) : message
    }
}

/// Runs drills and remembers their results.
///
/// SINGLE-FLIGHT ON PURPOSE
/// ------------------------
/// One drill at a time, process-wide. Drills download real bytes over the
/// user's connection; two of them racing turns a bounded, predictable cost into
/// an unbounded one, and the whole reason this feature is acceptable to leave
/// switched on is that its cost is bounded.
@MainActor
public final class BackupVerificationRunner: ObservableObject {

    public static let shared = BackupVerificationRunner()

    /// Most recent report per sync.
    @Published public private(set) var reports: [UUID: VerificationReport] = [:]

    @Published public private(set) var isRunning = false

    /// Which sync is being drilled right now, for the "Verifying…" state on
    /// the row that is actually being tested rather than on all of them.
    @Published public private(set) var runningSyncID: UUID?

    /// How many runs of history a drill looks at. The same limit the watchdog
    /// uses, for the same reason: enough to span a drill interval at a daily
    /// cadence, small enough that the query stays trivial.
    nonisolated static let runHistoryLimit = 60

    /// How many distinct runs a drill draws candidates from. Every additional
    /// run is another set of rows to decrypt, and the sampler only needs enough
    /// runs to span the history — the newest, the oldest, and a few in between.
    nonisolated static let candidateRunLimit = 6

    /// Above this many rows in one run of one kind, the drill stops asking for
    /// the whole run and walks the tree instead. A full home-directory live
    /// tree is hundreds of thousands of rows, and every one of them is an
    /// AES-GCM open — a "cheap monthly check" that decrypts a million rows is
    /// not cheap and will be turned off.
    nonisolated static let wholeRunEntryLimit = 5_000

    /// Directory levels one bounded walk will visit before it stops. Breadth
    /// first from the tree root, so what it collects is spread across the tree
    /// rather than being one deep spine of it.
    nonisolated static let directoryWalkBudget = 96

    /// At most one sync is drilled per sweep. On the first launch after this
    /// ships EVERY sync is overdue at once, and drilling twenty-one backups
    /// back to back on app open would be indistinguishable from malware. One a
    /// sweep converges within a few days and is invisible.
    nonisolated static let maxDrillsPerSweep = 1

    private static let reportsKey = "BackupVerificationReports"

    private init() {
        // Loaded in `init`, not by a caller, because `BackupWatchdog.start()`
        // reads `reports` during service startup. Making correctness depend on
        // two singletons being woken in the right order is how a watchdog ends
        // up announcing that a freshly-verified backup has never been tested.
        load()
    }

    // MARK: - Running

    /// Run a drill now. Creates and tears down its own scratch directory —
    /// including on cancellation and on failure.
    @discardableResult
    public func runDrill(syncID: UUID, budget: VerificationBudget = .default) async -> VerificationReport? {
        guard !isRunning else { return nil }
        isRunning = true
        runningSyncID = syncID
        defer { isRunning = false; runningSyncID = nil }

        let startedAt = Date()

        func finish(
            _ outcome: VerificationReport.Outcome,
            name: String,
            samples: [VerificationSample] = [],
            oldest: Date? = nil,
            bytes: Int64 = 0,
            skipReason: String? = nil
        ) -> VerificationReport {
            let report = VerificationReport(
                syncID: syncID, syncName: name,
                startedAt: startedAt, finishedAt: Date(),
                samples: samples, oldestVerifiedInstant: oldest,
                bytesTransferred: bytes, outcome: outcome, skipReason: skipReason)
            record(report)
            return report
        }

        let fallbackName = reports[syncID]?.syncName ?? "This backup"

        // No catalog is "we couldn't look", never "your backup is broken".
        // Conflating those is how a subsystem earns itself a mute.
        guard let catalog = BackupCatalog.shared else {
            return finish(.skipped, name: fallbackName, skipReason:
                "Enter Space couldn't open its backup catalog, so it has no record of what to test.")
        }

        let runs = catalog.runs(syncID: syncID, limit: Self.runHistoryLimit)
        guard let newestRun = runs.first else {
            return finish(.skipped, name: fallbackName, skipReason:
                "There are no catalogued backup runs for this sync yet, so there is nothing to "
                + "restore from. Run the backup once and the test will have something to check.")
        }
        let syncName = newestRun.syncName

        // Metered-network gate. Only when the bytes actually have to cross the
        // network: a backup to an external drive costs nothing to drill and
        // refusing it on a tethered connection would be superstition.
        if budget.requiresUnmeteredNetwork,
           !BackupFs.isLocal(newestRun.destinationFs),
           NetworkStatus.isCurrentNetworkExpensive {
            return finish(.skipped, name: syncName, skipReason:
                "Skipped because this Mac is on a metered or low-data connection. A restore test "
                + "downloads real files, so it waits for an unmetered network.")
        }

        // Candidate gathering is synchronous SQLite work with an AES-GCM open
        // per row. Off the main actor — this runs from app foreground, and a
        // stutter on the dashboard is exactly how a background integrity check
        // gets a reputation.
        let candidates = await Task.detached(priority: .utility) {
            Self.gatherCandidates(catalog: catalog, runs: runs)
        }.value

        let selected = BackupVerification.selectSamples(
            candidates: candidates,
            budget: budget,
            seed: BackupVerification.seed(syncID: syncID, runID: newestRun.runID))

        guard !selected.isEmpty else {
            return finish(.skipped, name: syncName, skipReason:
                "This sync's catalogued runs record no restorable files — either nothing has been "
                + "copied yet, or every recorded version has been pruned by retention.")
        }

        // The scratch directory. Under the system temporary directory, one
        // fresh subdirectory per drill, removed unconditionally on the way out
        // — including on failure and on cancellation, which is the whole reason
        // this is a `defer` and not a line at the bottom of the function.
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("EnterSpaceRestoreDrill", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        } catch {
            return finish(.skipped, name: syncName, skipReason:
                "Enter Space couldn't create a temporary folder to restore into: "
                + BackupVerification.describe(error))
        }
        defer { try? FileManager.default.removeItem(at: scratch) }

        let deadline = startedAt.addingTimeInterval(budget.maxDuration)
        var samples: [VerificationSample] = []
        var bytes: Int64 = 0

        for candidate in selected {
            if Task.isCancelled { break }
            if Date() >= deadline { break }
            let sample = await BackupVerification.verify(
                sample: candidate, scratchDirectory: scratch, sourceFs: runs.first?.sourceFs)
            samples.append(sample)
            bytes += max(0, sample.actualSize ?? 0)
        }

        // Cancelled before anything was learned: record nothing at all rather
        // than a report the UI would have to explain.
        if samples.isEmpty {
            guard !Task.isCancelled else { return nil }
            return finish(.skipped, name: syncName, skipReason:
                "The test ran out of its time budget before it could check a single file.")
        }

        let passes = samples.filter(\.isPass)
        let failures = samples.filter(\.isFailure)
        let outcome: VerificationReport.Outcome
        if !failures.isEmpty {
            outcome = passes.isEmpty ? .failed : .partial
        } else if passes.isEmpty {
            // Everything came back `.notAvailable`. We fetched files and
            // learned nothing conclusive; that is a gap in our records, not a
            // verdict on the backup.
            outcome = .skipped
        } else {
            outcome = .passed
        }

        return finish(
            outcome, name: syncName, samples: samples,
            oldest: passes.map(\.capturedAt).min(),
            bytes: bytes,
            skipReason: outcome == .skipped
                ? "The destination reports neither checksums nor sizes for the files that were "
                  + "tested, so Enter Space could confirm only that they download."
                : nil)
    }

    /// Drill any sync whose last successful drill is older than `drillInterval`.
    /// Called from the same periodic path as the watchdog.
    ///
    /// `limitedTo` lets the app restrict the sweep to the syncs the user has
    /// actually got switched on. The catalog remembers runs for syncs that are
    /// disabled (deliberately — their history is still worth keeping), and
    /// spending egress drilling a backup the user turned off would be a bug the
    /// user pays for.
    public func runDueDrills(limitedTo syncIDs: [UUID]? = nil, budget: VerificationBudget = .default) async {
        #if !os(tvOS)
        guard FreeAccess.automationAllowed else { return }
        #endif
        guard !isRunning else { return }
        guard let catalog = BackupCatalog.shared else { return }

        let allowed = syncIDs.map(Set.init)
        // The catalog reads (SQLite + decrypt + decode of EVERY run, unlimited,
        // per sync) take the catalog lock that finishing syncs also take. This
        // type is @MainActor and the sweep runs at launch, so do them on a
        // background executor and keep only the cheap math here.
        let firstRuns: [UUID: Date] = await Task.detached(priority: .utility) {
            var out: [UUID: Date] = [:]
            for syncID in catalog.knownSyncIDs() where allowed?.contains(syncID) ?? true {
                if let first = catalog.runs(syncID: syncID).last { out[syncID] = first.finishedAt }
            }
            return out
        }.value
        let known = Array(firstRuns.keys)
        let now = Date()

        // Overdue-ness is measured exactly the way the watchdog measures it, so
        // the two can never disagree about whether a sync needs testing: from
        // the last drill that actually ran, or from the START of the sync's
        // catalogued history if it has never been drilled at all.
        var due: [(syncID: UUID, overdueBy: TimeInterval)] = []
        for syncID in known {
            guard let firstEverRunAt = firstRuns[syncID] else { continue }
            let lastDrill = reports[syncID].flatMap { $0.outcome == .skipped ? nil : $0.finishedAt }
            let since = lastDrill ?? firstEverRunAt
            let elapsed = now.timeIntervalSince(since)
            // JITTER, so drills land at "random intervals" rather than all
            // becoming due on the same day a month after setup. Derived from
            // the sync's own UUID, so it is stable for a given sync — a random
            // draw per sweep would re-roll the deadline on every launch and a
            // sync could stay just-not-due indefinitely.
            let jitter = BackupVerification.drillJitter(for: syncID)
            guard elapsed > BackupVerification.drillInterval + jitter else { continue }
            due.append((syncID, elapsed - BackupVerification.drillInterval - jitter))
        }

        // Most overdue first, so the sync that has gone longest without proof
        // is the one that gets tested — and a stable tie-break so a fleet of
        // equally-overdue syncs works through the list instead of re-testing
        // whichever one hashing happened to put first.
        due.sort { ($0.overdueBy, $0.syncID.uuidString) > ($1.overdueBy, $1.syncID.uuidString) }

        for entry in due.prefix(Self.maxDrillsPerSweep) {
            if Task.isCancelled { return }
            await runDrill(syncID: entry.syncID, budget: budget)
        }
    }

    // MARK: - Candidate gathering

    /// Pull a bounded, age-spanning set of catalog rows for the sampler to
    /// choose from.
    ///
    /// `nonisolated` and never called on the main actor: every line of it is
    /// synchronous SQLite plus AES-GCM.
    nonisolated static func gatherCandidates(catalog: BackupCatalog, runs: [BackupRunSummary]) -> [CatalogVersion] {
        guard let newest = runs.first, let oldest = runs.last else { return [] }

        // Newest and oldest always; a few evenly spaced runs from the middle so
        // the sampler can find versions from the middle of the history too.
        var picked: [BackupRunSummary] = [newest]
        if oldest.runID != newest.runID { picked.append(oldest) }
        if runs.count > 2 {
            let step = max(1, runs.count / candidateRunLimit)
            for index in stride(from: step, to: runs.count - 1, by: step) where picked.count < candidateRunLimit {
                let run = runs[index]
                if !picked.contains(where: { $0.runID == run.runID }) { picked.append(run) }
            }
        }

        var out: [CatalogVersion] = []
        for run in picked {
            // Versioned first: it is the small, interesting half (the churn),
            // and it is the half whose bytes sit in dated directories nothing
            // else in the app ever reads.
            out += entries(catalog: catalog, run: run, kind: .versioned)
            out += entries(catalog: catalog, run: run, kind: .live)
        }
        return out
    }

    private nonisolated static func entries(
        catalog: BackupCatalog, run: BackupRunSummary, kind: CatalogVersion.Kind
    ) -> [CatalogVersion] {
        let count = kind == .live ? run.liveEntryCount : run.versionedEntryCount
        guard count > 0 else { return [] }
        if count <= wholeRunEntryLimit {
            return catalog.allEntries(runID: run.runID, kind: kind)
        }
        return walk(catalog: catalog, run: run, kind: kind)
    }

    /// Breadth-first walk of one run's tree, bounded in both directories
    /// visited and rows collected.
    ///
    /// Breadth-first rather than depth-first so that a budget exhausted early
    /// leaves us with a shallow slice of the WHOLE tree rather than an
    /// exhaustive listing of `Documents/Archive/2019/January`.
    private nonisolated static func walk(
        catalog: BackupCatalog, run: BackupRunSummary, kind: CatalogVersion.Kind
    ) -> [CatalogVersion] {
        var out: [CatalogVersion] = []
        var queue: [String] = [""]
        var head = 0
        var visited = Set<String>()
        var directoriesExamined = 0

        while head < queue.count, out.count < wholeRunEntryLimit, directoriesExamined < directoryWalkBudget {
            let directory = queue[head]
            head += 1
            guard visited.insert(directory).inserted else { continue }
            directoriesExamined += 1
            out += catalog.children(runID: run.runID, kind: kind, directoryPath: directory)
            for child in catalog.knownChildren(syncID: run.syncID, directoryPath: directory) where child.isDirectory {
                queue.append(child.path)
            }
        }
        return out
    }

    // MARK: - Persistence
    //
    // Same house pattern as `BackupWatchdog`'s escalation ledger: a small
    // Codable value, JSON-encoded into `UserDefaults`. Reports are the EVIDENCE
    // this whole feature produces — losing them on quit would reset every
    // "verified on <date>" to "never tested" and re-fire the watchdog's overdue
    // alert on every launch.

    private func record(_ report: VerificationReport) {
        reports[report.syncID] = report
        persist()
    }

    private func persist() {
        var encodable: [String: VerificationReport] = [:]
        for (syncID, report) in reports { encodable[syncID.uuidString] = report }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(encodable) else { return }
        UserDefaults.standard.set(data, forKey: Self.reportsKey)
    }

    /// Persisted reports, loaded at launch. Idempotent.
    public func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.reportsKey) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([String: VerificationReport].self, from: data) else { return }
        var loaded: [UUID: VerificationReport] = [:]
        for (key, report) in decoded {
            guard let syncID = UUID(uuidString: key) else { continue }
            loaded[syncID] = report
        }
        reports = loaded
    }

    /// Drop a sync's report (the user deleted the sync). Keeps the badge from
    /// citing evidence about a backup that no longer exists.
    public func forget(syncID: UUID) {
        guard reports.removeValue(forKey: syncID) != nil else { return }
        persist()
    }
}
