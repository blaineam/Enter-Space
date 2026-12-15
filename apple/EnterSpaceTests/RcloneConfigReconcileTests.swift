//
//  RcloneConfigReconcileTests.swift
//  EnterSpaceTests
//
//  Generation-aware conflict resolution for the cross-device rclone config.
//  Locks in the fix for the bug where deleting/editing a remote on one device
//  didn't stick — a stale copy that still held the removed remote always won
//  ("more remotes wins"), so it reappeared. Now the newest GENERATION wins, so
//  a deletion (higher generation, fewer remotes) correctly beats a stale copy.
//

import XCTest
@testable import EnterSpace

final class RcloneConfigReconcileTests: XCTestCase {

    private typealias Candidate = Rclone.ConfigReconcile.Candidate

    /// KVS=2, Keychain=1, disk=0 — same priority order the app uses.
    private func kvs(_ conf: String, gen: Int64) -> Candidate { .init(conf: conf, generation: gen, priority: 2) }
    private func keychain(_ conf: String, gen: Int64) -> Candidate { .init(conf: conf, generation: gen, priority: 1) }
    private func disk(_ conf: String, gen: Int64) -> Candidate { .init(conf: conf, generation: gen, priority: 0) }

    private func remote(_ name: String, _ kv: String = "type=drive") -> String { "[\(name)]\n\(kv)\n" }

    private func names(_ conf: String) -> [String] {
        Rclone.ConfigReconcile.sections(conf).map(\.name)
    }

    // The exact reported bug: device A deleted a remote (KVS bumped to a newer
    // generation with fewer remotes); the on-disk root + a lagging Keychain still
    // hold it. The deletion must win — the dropped remote must NOT come back.
    func testDeletionWinsOverStaleLargerCopies() {
        let reduced = remote("box") + remote("s3")              // gdrive removed
        let stale = remote("box") + remote("s3") + remote("gdrive")
        let result = Rclone.ConfigReconcile.resolve([
            kvs(reduced, gen: 2),       // newest: the deletion
            keychain(stale, gen: 1),    // lagging iCloud Keychain
            disk(stale, gen: 1),        // stale on-disk root (the old "zombie")
        ])
        XCTAssertEqual(result?.generation, 2)
        XCTAssertEqual(names(result!.conf).sorted(), ["box", "s3"])
        XCTAssertFalse(names(result!.conf).contains("gdrive"))
    }

    // An add on the newest generation wins, picking up the new remote.
    func testAddWins() {
        let added = remote("box") + remote("s3") + remote("gdrive")
        let result = Rclone.ConfigReconcile.resolve([
            kvs(added, gen: 3),
            keychain(remote("box") + remote("s3"), gen: 2),
        ])
        XCTAssertEqual(names(result!.conf).sorted(), ["box", "gdrive", "s3"])
    }

    // Editing a remote's body: the newest generation's version wins.
    func testEditWinsNewestBody() {
        let result = Rclone.ConfigReconcile.resolve([
            kvs(remote("gdrive", "type=drive\ntoken=NEW"), gen: 2),
            disk(remote("gdrive", "type=drive\ntoken=OLD"), gen: 1),
        ])
        XCTAssertTrue(result!.conf.contains("token=NEW"))
        XCTAssertFalse(result!.conf.contains("token=OLD"))
    }

    // A half-synced / blank source must never win, even with a huge generation —
    // an accidental empty master can't wipe real remotes.
    func testEmptySourceNeverWipesRealConfig() {
        let real = remote("box") + remote("s3")
        let result = Rclone.ConfigReconcile.resolve([
            kvs("", gen: 99),           // blank but "newest"
            keychain(real, gen: 2),
        ])
        XCTAssertEqual(names(result!.conf).sorted(), ["box", "s3"])
        XCTAssertEqual(result?.generation, 2)
    }

    // Legacy installs (nothing stamped yet → all generation 0) preserve the old
    // recover-lost-remotes behavior by UNION-ing same-generation sources.
    func testLegacyGenerationZeroUnions() {
        let result = Rclone.ConfigReconcile.resolve([
            kvs(remote("a"), gen: 0),
            keychain(remote("b"), gen: 0),
        ])
        XCTAssertEqual(names(result!.conf).sorted(), ["a", "b"])
    }

    // Same-generation conflict on a shared remote name: higher priority (KVS) wins.
    func testSameGenerationTiePrefersHigherPriority() {
        let result = Rclone.ConfigReconcile.resolve([
            kvs(remote("shared", "type=drive\nsrc=KVS") + remote("a"), gen: 5),
            keychain(remote("shared", "type=drive\nsrc=KEYCHAIN") + remote("b"), gen: 5),
        ])
        XCTAssertEqual(names(result!.conf).sorted(), ["a", "b", "shared"])
        XCTAssertTrue(result!.conf.contains("src=KVS"))
        XCTAssertFalse(result!.conf.contains("src=KEYCHAIN"))
    }

    func testAllEmptyReturnsNil() {
        XCTAssertNil(Rclone.ConfigReconcile.resolve([kvs("", gen: 0), keychain("   \n", gen: 0)]))
    }

    // A tier we could not decrypt (an RCLONE_ENCRYPT_V0: blob) must never be
    // adopted — and must not contribute its generation — no matter how new
    // its stamp claims to be. This is the "adoption must be atomic with
    // password availability" guard: an unreadable copy simply isn't a
    // candidate.
    func testEncryptedBlobNeverAdopted() {
        let real = remote("box") + remote("s3")
        let result = Rclone.ConfigReconcile.resolve([
            kvs("RCLONE_ENCRYPT_V0:AAAA/BBBB+CCC=", gen: 99),
            keychain(real, gen: 2),
        ])
        XCTAssertEqual(result?.generation, 2)
        XCTAssertEqual(names(result!.conf).sorted(), ["box", "s3"])
    }

    // Same for a tier that doesn't parse to any [section] — truncated or
    // corrupted text can't win the race and can't shrink the config.
    func testUnparseableTierNeverAdopted() {
        let real = remote("box")
        let result = Rclone.ConfigReconcile.resolve([
            kvs("this is not an ini file at all", gen: 99),
            disk(real, gen: 1),
        ])
        XCTAssertEqual(result?.generation, 1)
        XCTAssertEqual(names(result!.conf), ["box"])
    }

    // The resolver reports which tier(s) won, for the [ConfSync] adoption log.
    func testWinnersLabelReported() {
        let result = Rclone.ConfigReconcile.resolve([
            .init(conf: remote("box"), generation: 5, priority: 2, label: "kvs"),
            .init(conf: remote("box"), generation: 4, priority: 1, label: "keychain"),
        ])
        XCTAssertEqual(result?.winners, ["kvs"])
    }

    func testIsUsable() {
        XCTAssertTrue(Rclone.ConfigReconcile.isUsable(remote("box")))
        XCTAssertFalse(Rclone.ConfigReconcile.isUsable(""))
        XCTAssertFalse(Rclone.ConfigReconcile.isUsable("   \n"))
        XCTAssertFalse(Rclone.ConfigReconcile.isUsable("RCLONE_ENCRYPT_V0:abc"))
        XCTAssertFalse(Rclone.ConfigReconcile.isUsable("no sections here"))
    }

    // MARK: - Tombstones (deletion as a STATEMENT, not an absence)
    //
    // The union above is only safe when the deleting copy is the sole highest
    // generation. It isn't: writeGeneration = currentMax + 1 is computed from
    // locally visible tiers, so two devices editing before iCloud syncs both
    // land on N+1 and union each other's deletions straight back. These lock
    // in the explicit presence records that fix it.

    private func tomb(_ name: String, deletedAt gen: Int64) -> Rclone.ConfigReconcile.Tombstones {
        [name: .init(deleted: true, generation: gen)]
    }

    /// THE REPORTED BUG. Device A deletes `gdrive` at gen 5. Device B edits
    /// something unrelated at gen 5 (offline, so it never saw the delete) and
    /// still carries `gdrive`. Generations TIE, both are unioned — and without
    /// a tombstone `gdrive` comes back from the dead.
    func testDeletionSticksWhenGenerationsTie() {
        let deleted = remote("box") + remote("s3")               // A: gdrive gone
        let stale = remote("box") + remote("s3") + remote("gdrive")
        let result = Rclone.ConfigReconcile.resolve([
            .init(conf: deleted, generation: 5, priority: 2, label: "kvs",
                  tombstones: tomb("gdrive", deletedAt: 5)),
            .init(conf: stale, generation: 5, priority: 1, label: "keychain"),
        ])
        XCTAssertFalse(names(result!.conf).contains("gdrive"),
                       "a delete that ties on generation must still stick")
        XCTAssertEqual(names(result!.conf).sorted(), ["box", "s3"])
    }

    /// Legacy generation-0 chains: every tier at gen 0 means every reconcile
    /// is an unconditional union, so no deletion could EVER stick.
    func testDeletionSticksInLegacyGenerationZeroChain() {
        let result = Rclone.ConfigReconcile.resolve([
            .init(conf: remote("box"), generation: 0, priority: 2, label: "kvs",
                  tombstones: tomb("gdrive", deletedAt: 0)),
            .init(conf: remote("box") + remote("gdrive"), generation: 0, priority: 0, label: "disk"),
        ])
        XCTAssertEqual(names(result!.conf), ["box"])
    }

    /// A tombstone must NOT outrank a later re-add — otherwise re-adding a
    /// remote you once deleted would be impossible.
    func testReAddOutranksItsOwnTombstone() {
        let result = Rclone.ConfigReconcile.resolve([
            // Re-added at gen 7, and the write cleared the tombstone.
            .init(conf: remote("box") + remote("gdrive"), generation: 7, priority: 2, label: "kvs",
                  tombstones: ["gdrive": .init(deleted: false, generation: 7)]),
            // A tier that never heard about the re-add still holds the old
            // tombstone from gen 5.
            .init(conf: remote("box"), generation: 5, priority: 0, label: "disk",
                  tombstones: tomb("gdrive", deletedAt: 5)),
        ])
        XCTAssertTrue(names(result!.conf).contains("gdrive"),
                      "a stale tombstone must not re-kill a re-added remote")
    }

    /// Merge takes the newest statement per name; a tie prefers the delete.
    func testMergeTombstonesTakesNewestStatement() {
        let merged = Rclone.ConfigReconcile.mergeTombstones([
            ["a": .init(deleted: true, generation: 3)],
            ["a": .init(deleted: false, generation: 9)],   // newer: re-added
            ["b": .init(deleted: false, generation: 2)],
            ["b": .init(deleted: true, generation: 2)],    // tie: delete wins
        ])
        XCTAssertEqual(merged["a"], .init(deleted: false, generation: 9))
        XCTAssertEqual(merged["b"], .init(deleted: true, generation: 2))
    }

    /// Deletion is DIFFED from the write, so every removal path gets a
    /// tombstone without having to remember to declare one.
    func testTombstonesForWriteDiffsRemovedRemotes() {
        let previous = remote("box") + remote("s3") + remote("gdrive")
        let next = remote("box") + remote("s3")
        let out = Rclone.ConfigReconcile.tombstones(
            forWrite: next, previousConf: previous, existing: [:], generation: 12
        )
        XCTAssertEqual(out["gdrive"], .init(deleted: true, generation: 12))
        // Surviving remotes are stated LIVE — this is the cleared-set that
        // stops a stale tombstone re-killing them.
        XCTAssertEqual(out["box"], .init(deleted: false, generation: 12))
        XCTAssertEqual(out["s3"], .init(deleted: false, generation: 12))
    }

    /// Re-adding clears the tombstone rather than leaving it to be merged
    /// back in from a tier that hasn't been rewritten yet — but ONLY when the
    /// write actually AUTHORED the re-add (`intent: .creating`).
    func testTombstonesForWriteClearsOnAuthoredReAdd() {
        let out = Rclone.ConfigReconcile.tombstones(
            forWrite: remote("box") + remote("gdrive"),
            previousConf: remote("box"),
            existing: tomb("gdrive", deletedAt: 5),
            generation: 6,
            authored: ["gdrive"]
        )
        XCTAssertEqual(out["gdrive"], .init(deleted: false, generation: 6))
    }

    // MARK: - Incidental presence is NOT an assertion of existence
    //
    // THE REMAINING RESURRECTION. Tombstones fixed "absence can't express a
    // delete", but left the mirror image: incidental PRESENCE silently
    // asserted existence. Nearly every write is `config/dump` → `jsonToIni`,
    // a round-trip of rclone's in-memory config — which routinely still holds
    // a remote deleted on another device. Clearing the tombstone from that
    // dump stamped the corpse live at a fresh generation and pushed it to
    // every device through iCloud KVS. Revival now requires intent.

    /// A `.derived` write (a stale Go dump) that still carries a deleted
    /// remote must NOT clear its tombstone — and must not re-stamp it either.
    /// The record is left EXACTLY as found: this write is not evidence about
    /// that remote, so it makes no statement about it. Re-stamping at the
    /// write's own generation would tie — and, since ties prefer the delete,
    /// kill — a deliberate re-creation on another device at that generation.
    func testDerivedWriteNeitherClearsNorRestampsTombstone() {
        let out = Rclone.ConfigReconcile.tombstones(
            forWrite: remote("box") + remote("gdrive"),
            previousConf: remote("box"),
            existing: tomb("gdrive", deletedAt: 5),
            generation: 9,
            authored: []                       // .derived
        )
        XCTAssertEqual(out["gdrive"], .init(deleted: true, generation: 5),
                       "a stale dump must not resurrect a deleted remote, nor restamp it")
        XCTAssertEqual(out["box"], .init(deleted: false, generation: 9))
    }

    /// The reason the generation is held at the deletion's own value: a
    /// deliberate re-creation on ANOTHER device must outrank it. If a routine
    /// derived write here had re-stamped `deleted` at generation 7, this would
    /// tie and the re-add would lose.
    func testDerivedWriteDoesNotOutrankAPeersReCreation() {
        let peerReAdd = Rclone.ConfigReconcile.tombstones(
            forWrite: remote("box") + remote("gdrive"),
            previousConf: remote("box"),
            existing: tomb("gdrive", deletedAt: 5),
            generation: 7, authored: ["gdrive"]
        )
        let localDerived = Rclone.ConfigReconcile.tombstones(
            forWrite: remote("box") + remote("gdrive"),   // stale dump
            previousConf: remote("box"),
            existing: tomb("gdrive", deletedAt: 5),
            generation: 7, authored: []
        )
        let merged = Rclone.ConfigReconcile.mergeTombstones([localDerived, peerReAdd])
        XCTAssertEqual(merged["gdrive"], .init(deleted: false, generation: 7),
                       "a deliberate re-creation must beat a carried-forward tombstone")
    }

    /// …and the corpse is STRIPPED from the bytes that get persisted. Leaving
    /// it in the working copy would just re-offer it on the next dump.
    func testStaleRevivalsAreStrippedFromTheWrite() {
        let write = remote("box") + remote("gdrive") + remote("s3")
        let stale = Rclone.ConfigReconcile.staleRevivals(
            in: write, existing: tomb("gdrive", deletedAt: 5), authored: []
        )
        XCTAssertEqual(stale, ["gdrive"])
        let cleaned = Rclone.ConfigReconcile.removingSections(stale, from: write)
        XCTAssertEqual(names(cleaned).sorted(), ["box", "s3"])
    }

    /// The converse, and the reason revival needs intent rather than a blanket
    /// ban: a genuinely re-created remote is authored, so it survives.
    func testAuthoredRevivalIsKept() {
        let write = remote("box") + remote("gdrive")
        let stale = Rclone.ConfigReconcile.staleRevivals(
            in: write, existing: tomb("gdrive", deletedAt: 5), authored: ["gdrive"]
        )
        XCTAssertTrue(stale.isEmpty)
    }

    /// SUPPRESSION GUARD: a remote that was never deleted is never stripped,
    /// whatever the intent. Only names with an ACTIVE deletion record are
    /// touched — so a brand-new remote created on another device always
    /// arrives.
    func testNewRemoteIsNeverStrippedByIntent() {
        let write = remote("box") + remote("brandnew")
        XCTAssertTrue(Rclone.ConfigReconcile.staleRevivals(
            in: write, existing: tomb("gdrive", deletedAt: 5), authored: []
        ).isEmpty)
        // …and a name whose newest record says LIVE is not a corpse either.
        XCTAssertTrue(Rclone.ConfigReconcile.staleRevivals(
            in: write, existing: ["brandnew": .init(deleted: false, generation: 2)],
            authored: []
        ).isEmpty)
    }

    /// A delete on device A must stick even when device B's config later runs
    /// AHEAD of the tombstone's generation (B adds an unrelated remote, which
    /// bumps the config generation without touching the tombstone). The old
    /// `mark.generation >= cand.generation` guard let exactly this through.
    func testDeletionSticksWhenPeerConfigOutrunsTheTombstone() {
        let deleted = remote("box") + remote("s3")                    // A, gen 6
        let peer = remote("box") + remote("s3") + remote("gdrive")    // B, gen 8
        let result = Rclone.ConfigReconcile.resolve([
            .init(conf: peer, generation: 8, priority: 1, label: "keychain"),
            .init(conf: deleted, generation: 6, priority: 2, label: "kvs",
                  tombstones: tomb("gdrive", deletedAt: 6)),
        ])
        XCTAssertEqual(result?.generation, 8)
        XCTAssertFalse(names(result!.conf).contains("gdrive"),
                       "a newer config generation must not outrank a deletion record")
    }

    // MARK: - End to end: delete on A, B still has it

    /// FULL SCENARIO. Device A deletes `gdrive`; device B is offline and still
    /// holds it. B comes back, reconciles, and then makes its own ordinary
    /// (`.derived`) write from a Go dump that STILL contains `gdrive`.
    /// `gdrive` must stay deleted through every step.
    func testDeleteOnADoesNotResurrectFromBAcrossReconcileAndWriteBack() {
        // 1. A deletes gdrive at gen 6.
        let aConf = remote("box") + remote("s3")
        let aTombs = Rclone.ConfigReconcile.tombstones(
            forWrite: aConf,
            previousConf: remote("box") + remote("s3") + remote("gdrive"),
            existing: [:], generation: 6
        )
        XCTAssertEqual(aTombs["gdrive"], .init(deleted: true, generation: 6))

        // 2. B (offline, gen 5) still has gdrive. Reconcile: A wins via KVS.
        let bConf = remote("box") + remote("s3") + remote("gdrive")
        let reconciled = Rclone.ConfigReconcile.resolve([
            .init(conf: aConf, generation: 6, priority: 2, label: "kvs", tombstones: aTombs),
            .init(conf: bConf, generation: 5, priority: 1, label: "keychain"),
            .init(conf: bConf, generation: 5, priority: 0, label: "disk"),
        ])
        XCTAssertEqual(names(reconciled!.conf).sorted(), ["box", "s3"])

        // 3. B now edits something unrelated. Its Go library never reloaded,
        //    so the dump it writes back STILL carries gdrive.
        let bDump = remote("box", "type=drive\ntoken=NEW") + remote("s3") + remote("gdrive")
        let merged = Rclone.ConfigReconcile.mergeTombstones([aTombs])
        let stale = Rclone.ConfigReconcile.staleRevivals(in: bDump, existing: merged, authored: [])
        let bWrite = Rclone.ConfigReconcile.removingSections(stale, from: bDump)
        let bTombs = Rclone.ConfigReconcile.tombstones(
            forWrite: bWrite, previousConf: reconciled!.conf,
            existing: merged, generation: 7, authored: []
        )
        XCTAssertFalse(names(bWrite).contains("gdrive"))
        // The tombstone is carried forward UNCHANGED — still stamped with the
        // generation A actually deleted at, NOT bumped to B's write
        // generation. B's write is not evidence about `gdrive`; bumping it
        // would let this routine write tie (and, ties preferring the delete,
        // beat) a deliberate re-creation on a third device at generation 7.
        XCTAssertEqual(bTombs["gdrive"], .init(deleted: true, generation: 6))

        // 4. Final reconcile across both devices: still gone, at the newer gen.
        let final = Rclone.ConfigReconcile.resolve([
            .init(conf: bWrite, generation: 7, priority: 2, label: "kvs", tombstones: bTombs),
            .init(conf: aConf, generation: 6, priority: 1, label: "keychain", tombstones: aTombs),
        ])
        XCTAssertEqual(names(final!.conf).sorted(), ["box", "s3"])
        XCTAssertTrue(final!.conf.contains("token=NEW"))
    }

    /// THE CONVERSE — suppression is a data-integrity failure too. A remote
    /// genuinely CREATED on device B, while A is deleting something else,
    /// must still arrive on A.
    func testGenuinelyNewRemoteFromPeerStillArrives() {
        // A deletes gdrive at gen 6.
        let aConf = remote("box")
        let aTombs = Rclone.ConfigReconcile.tombstones(
            forWrite: aConf, previousConf: remote("box") + remote("gdrive"),
            existing: [:], generation: 6
        )
        // B creates `photos` at gen 6 too (concurrent, generations TIE).
        let bConf = remote("box") + remote("gdrive") + remote("photos")
        let bTombs = Rclone.ConfigReconcile.tombstones(
            forWrite: bConf, previousConf: remote("box") + remote("gdrive"),
            existing: [:], generation: 6, authored: ["photos"]
        )
        let result = Rclone.ConfigReconcile.resolve([
            .init(conf: aConf, generation: 6, priority: 2, label: "kvs", tombstones: aTombs),
            .init(conf: bConf, generation: 6, priority: 1, label: "keychain", tombstones: bTombs),
        ])
        XCTAssertTrue(names(result!.conf).contains("photos"),
                      "a remote created on another device must not be suppressed")
        XCTAssertFalse(names(result!.conf).contains("gdrive"),
                       "…and the concurrent deletion must still stick")
        XCTAssertEqual(names(result!.conf).sorted(), ["box", "photos"])
    }

    /// Re-creating a remote the user previously deleted works end to end: the
    /// authored write clears the tombstone and it survives reconciliation
    /// against a tier that still carries the old deletion record.
    func testUserReCreatingADeletedRemoteWorksEndToEnd() {
        let buried = tomb("gdrive", deletedAt: 6)
        let recreated = remote("box") + remote("gdrive", "type=drive\ntoken=FRESH")
        let stale = Rclone.ConfigReconcile.staleRevivals(
            in: recreated, existing: buried, authored: ["gdrive"]
        )
        XCTAssertTrue(stale.isEmpty)
        let tombs = Rclone.ConfigReconcile.tombstones(
            forWrite: recreated, previousConf: remote("box"),
            existing: buried, generation: 7, authored: ["gdrive"]
        )
        let result = Rclone.ConfigReconcile.resolve([
            .init(conf: recreated, generation: 7, priority: 2, label: "kvs", tombstones: tombs),
            .init(conf: remote("box"), generation: 6, priority: 0, label: "disk", tombstones: buried),
        ])
        XCTAssertTrue(names(result!.conf).contains("gdrive"))
        XCTAssertTrue(result!.conf.contains("token=FRESH"))
    }

    /// The intent → authored-names mapping the write path uses.
    func testWriteIntentAuthoredNames() {
        let conf = remote("box") + remote("s3")
        XCTAssertTrue(Rclone.ConfigWriteIntent.derived.authoredNames(in: conf).isEmpty)
        XCTAssertEqual(Rclone.ConfigWriteIntent.creating(["s3"]).authoredNames(in: conf), ["s3"])
        XCTAssertEqual(Rclone.ConfigWriteIntent.authored.authoredNames(in: conf), ["box", "s3"])
    }

    // MARK: - Mass-deletion guard
    //
    // Most writes are `config/dump` → whatever Go holds in memory. A partial
    // dump used to be HARMLESS — the union quietly restored the missing
    // remotes. Inferring deletions from a diff removes that accidental
    // protection, so a partial dump would tombstone the lot and propagate the
    // wipe to every device via iCloud KVS. These pin the rail that buys the
    // old safety back for the catastrophic case only.

    /// A partial config (Go lost most of the remotes) must record NO deletions.
    func testPartialConfigDoesNotTombstoneEverything() {
        let previous = (1...10).map { remote("r\($0)") }.joined()
        let partial = remote("r1") + remote("r2")   // a broken dump, not intent
        let out = Rclone.ConfigReconcile.tombstones(
            forWrite: partial, previousConf: previous, existing: [:], generation: 5
        )
        for i in 3...10 {
            XCTAssertNil(out["r\(i)"]?.deleted == true ? out["r\(i)"] : nil,
                         "a partial dump must not tombstone r\(i)")
        }
        XCTAssertFalse(out.values.contains { $0.deleted },
                       "no deletions may be recorded from an implausible drop")
        // Survivors are still stated live — true, and harmless.
        XCTAssertEqual(out["r1"], .init(deleted: false, generation: 5))
    }

    /// …and the remotes a refused write "dropped" survive reconciliation,
    /// exactly as they did before tombstones existed.
    func testPartialConfigRemotesSurviveReconcile() {
        let full = (1...10).map { remote("r\($0)") }.joined()
        let partial = remote("r1") + remote("r2")
        let tombs = Rclone.ConfigReconcile.tombstones(
            forWrite: partial, previousConf: full, existing: [:], generation: 5
        )
        let result = Rclone.ConfigReconcile.resolve([
            .init(conf: partial, generation: 5, priority: 2, label: "kvs", tombstones: tombs),
            .init(conf: full, generation: 5, priority: 1, label: "keychain"),
        ])
        XCTAssertEqual(names(result!.conf).count, 10, "the union must restore a partial dump")
    }

    /// A REAL deletion — one remote of many — must still stick.
    func testOrdinaryDeletionIsNotMistakenForMassDeletion() {
        let previous = (1...10).map { remote("r\($0)") }.joined()
        let next = (1...9).map { remote("r\($0)") }.joined()
        let out = Rclone.ConfigReconcile.tombstones(
            forWrite: next, previousConf: previous, existing: [:], generation: 5
        )
        XCTAssertEqual(out["r10"], .init(deleted: true, generation: 5))
    }

    /// Deleting 1 of 2 is 50% but only ONE remote — the floor keeps small
    /// configs usable, where a share test alone would block every delete.
    func testSmallConfigDeletionStillSticks() {
        let out = Rclone.ConfigReconcile.tombstones(
            forWrite: remote("a"), previousConf: remote("a") + remote("b"),
            existing: [:], generation: 5
        )
        XCTAssertEqual(out["b"], .init(deleted: true, generation: 5))
    }

    func testMassDeletionThresholdBoundaries() {
        // Under the floor: never suspicious, whatever the share.
        XCTAssertFalse(Rclone.ConfigReconcile.isMassDeletion(dropped: 2, known: 2))
        // At/below half: ordinary.
        XCTAssertFalse(Rclone.ConfigReconcile.isMassDeletion(dropped: 5, known: 10))
        // Over half AND at/above the floor: suspicious.
        XCTAssertTrue(Rclone.ConfigReconcile.isMassDeletion(dropped: 6, known: 10))
        XCTAssertTrue(Rclone.ConfigReconcile.isMassDeletion(dropped: 8, known: 10))
        // Empty baseline can't be a mass deletion (nothing was known).
        XCTAssertFalse(Rclone.ConfigReconcile.isMassDeletion(dropped: 0, known: 0))
    }

    /// An install predating tombstones has no records — reconciliation must
    /// behave exactly as before (pure union), never inventing a deletion.
    func testAbsentTombstonesBehaveAsPureUnion() {
        let result = Rclone.ConfigReconcile.resolve([
            kvs(remote("box"), gen: 4),
            keychain(remote("gdrive"), gen: 4),
        ])
        XCTAssertEqual(names(result!.conf).sorted(), ["box", "gdrive"])
    }

    // MARK: - Unexplained losses (the 2026-08-05 flapping-tier incident)
    //
    // A Keychain tier stuck at generation 0 held a 63-remote copy while the
    // live config had 72. Whenever it won, nineteen remotes the user still
    // used — Stronghold, Fortified, FORTRESS, OneDrive among them —
    // disappeared, and ten the user had deleted came back. Both halves of
    // "deleted remotes came back and added remotes vanished", from one tier.
    //
    // The write path had refused implausible bulk drops for a long time.
    // ADOPTION never did, and adoption is where the working copy is replaced.

    func testUnexplainedLossesIgnoresDeliberateDeletes() {
        let old = remote("A") + remote("B") + remote("C")
        let new = remote("A") + remote("C")
        // B carries a tombstone: its absence is the user's decision, not loss.
        let lost = Rclone.ConfigReconcile.unexplainedLosses(
            old: old, new: new, tombstones: tomb("B", deletedAt: 5))
        XCTAssertTrue(lost.isEmpty)
    }

    func testUnexplainedLossesReportsUntombstonedDrops() {
        let old = remote("A") + remote("B") + remote("C")
        let new = remote("A")
        let lost = Rclone.ConfigReconcile.unexplainedLosses(
            old: old, new: new, tombstones: [:])
        XCTAssertEqual(lost, ["B", "C"])
    }

    func testUnexplainedLossesIgnoresAdditions() {
        let old = remote("A")
        let new = remote("A") + remote("B")
        XCTAssertTrue(Rclone.ConfigReconcile.unexplainedLosses(
            old: old, new: new, tombstones: [:]).isEmpty)
    }

    /// The incident's real shape: 72 live, a stale copy carrying 53 of them,
    /// 19 dropped with nothing to explain them. Must trip the guard.
    func testStaleTierDroppingAQuarterOfRemotesIsMassDeletion() {
        let live = (1...72).map { remote("R\($0)") }.joined()
        let stale = (1...53).map { remote("R\($0)") }.joined()
        let lost = Rclone.ConfigReconcile.unexplainedLosses(
            old: live, new: stale, tombstones: [:])
        XCTAssertEqual(lost.count, 19)
        XCTAssertTrue(Rclone.ConfigReconcile.isUnexplainedMassLoss(
            dropped: lost.count, known: 72),
            "26% of the config vanishing unexplained must be refused")
        // And note it slips UNDER the write-side bar, which is why adoption
        // needed its own: this is exactly how the incident got through.
        XCTAssertFalse(Rclone.ConfigReconcile.isMassDeletion(
            dropped: lost.count, known: 72))
    }

    // MARK: - Implausible derived drops are kept (the 2026-10-31 incident)
    //
    // A write dropped 20 of ~71 remotes — 28%, under the 0.5 write-side bar —
    // and it was recorded as twenty deliberate deletions (FORTRESS, E2,
    // Stronghold, OneDrive, Fortified…) that then synced to every device.

    func testIncidentShapedDropIsRestoredNotPersisted() {
        let live = (1...71).map { remote("R\($0)") }.joined()
        let partial = (1...51).map { remote("R\($0)") }.joined()
        XCTAssertFalse(Rclone.ConfigReconcile.isMassDeletion(dropped: 20, known: 71),
                       "precondition: this is under the old write-side bar")
        let out = Rclone.ConfigReconcile.restoringImplausibleDrops(into: partial, from: live)
        XCTAssertEqual(out.restored.count, 20)
        XCTAssertEqual(names(out.conf).sorted(), names(live).sorted())
    }

    func testOrdinaryDropsAreLeftAlone() {
        let live = (1...72).map { remote("R\($0)") }.joined()
        // One or two removed remotes — a real delete, or a rename — pass through.
        for kept in [71, 70] {
            let next = (1...kept).map { remote("R\($0)") }.joined()
            let out = Rclone.ConfigReconcile.restoringImplausibleDrops(into: next, from: live)
            XCTAssertTrue(out.restored.isEmpty)
            XCTAssertEqual(out.conf, next)
        }
        // Nothing known, nothing to restore.
        XCTAssertTrue(Rclone.ConfigReconcile.restoringImplausibleDrops(
            into: remote("a"), from: "").restored.isEmpty)
    }

    func testRestoreKeepsTheWritesOwnEditsAndAdditions() {
        let live = (1...10).map { remote("r\($0)") }.joined()
        let edited = remote("r1", "edited") + remote("new")
        let out = Rclone.ConfigReconcile.restoringImplausibleDrops(into: edited, from: live)
        XCTAssertEqual(names(out.conf).sorted(), (["new"] + (1...10).map { "r\($0)" }).sorted())
        XCTAssertTrue(out.conf.contains("edited"), "the write's version of r1 wins")
        XCTAssertEqual(out.restored, Set((2...10).map { "r\($0)" }))
    }

    /// …but deleting a handful on purpose must still go through, or the guard
    /// would make deletion impossible — the bug this file already covers.
    func testDeliberateDeleteOfAFewRemotesIsNotMassDeletion() {
        let live = (1...72).map { remote("R\($0)") }.joined()
        let after = (1...69).map { remote("R\($0)") }.joined()
        var graves = Rclone.ConfigReconcile.Tombstones()
        for n in 70...72 { graves["R\(n)"] = .init(deleted: true, generation: 9) }
        let lost = Rclone.ConfigReconcile.unexplainedLosses(
            old: live, new: after, tombstones: graves)
        XCTAssertTrue(lost.isEmpty, "tombstoned deletes are not losses")
        XCTAssertFalse(Rclone.ConfigReconcile.isUnexplainedMassLoss(dropped: 0, known: 72))
        // Two untombstoned drops stay under the floor, so a tier that is one
        // edit stale is still adoptable.
        XCTAssertFalse(Rclone.ConfigReconcile.isUnexplainedMassLoss(dropped: 2, known: 72))
    }


    // MARK: - A locked keychain must not rotate credentials
    //
    // Observed live, mid-repair: 67 store failures with -25308
    // (errSecInteractionNotAllowed), then an `Unauthorized request from
    // enter-space` storm, then the repair stopped. The chain was
    // nil-means-absent: a refused read looked like "no password", so the app
    // minted a new one, rewrote htpasswd and restarted the RC server while the
    // server and every in-flight request were still using the old one.

    func testRefusedReadsAreDistinguishedFromAbsence() {
        // These four mean "ask again later". None of them means "there is no
        // password", and only that second reading may lead to a rotation.
        for status in [errSecInteractionNotAllowed, errSecAuthFailed,
                       errSecUserCanceled, errSecNotAvailable] {
            XCTAssertTrue(KeychainManager.blockedStatuses.contains(status),
                          "\(status) means the read was refused, not answered")
        }
    }

    func testAbsenceAndSuccessAreNotBlocked() {
        // `errSecItemNotFound` is a real answer: there genuinely is no item,
        // and generating one is then correct. If this ever joins the blocked
        // set, first-run setup silently stops working.
        XCTAssertFalse(KeychainManager.blockedStatuses.contains(errSecItemNotFound))
        XCTAssertFalse(KeychainManager.blockedStatuses.contains(errSecSuccess))
    }

}

// MARK: - Which file IS the config

/// The other way a deleted remote comes back.
///
/// `RcloneConfigReconcileTests` above locks in that a stale copy cannot win on
/// generation. This locks in that a stale copy cannot become the config in the
/// first place. The in-app code editor used to decide by `lastPathComponent`,
/// so saving ANY file called `rclone.conf` wrote its contents into the
/// canonical store at `.authored` intent — which clears the deletion record of
/// every section in the file. A normal install has at least three such files,
/// and the one the in-app browser puts in front of the user is not the real one.
final class RcloneCanonicalConfigIdentityTests: XCTestCase {

    private var rclone: Rclone { Rclone.getInstance() }

    func testTheConfigPathIsItself() {
        XCTAssertTrue(rclone.isCanonicalConfigFile(rclone.configPath))
    }

    /// The trap that made this bug possible: same name, different file.
    func testSameNameElsewhereIsNotTheConfig() {
        // The rclone CLI's own config — a real file on most of these machines.
        // NSHomeDirectory(): homeDirectoryForCurrentUser is macOS-only and
        // this bundle also runs on the iOS simulator.
        let cli = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".config/rclone/rclone.conf")
        XCTAssertFalse(rclone.isCanonicalConfigFile(cli))

        // A sibling copy in a different directory, which is the shape of the
        // stale app-group Documents copy the file browser surfaces.
        let sibling = rclone.configPath
            .deletingLastPathComponent()
            .appendingPathComponent("Documents/rclone.conf")
        XCTAssertFalse(rclone.isCanonicalConfigFile(sibling))
    }

    /// Spelling must not decide identity: `..` segments and a symlinked
    /// container both name the same file, and a plain `==` says otherwise.
    func testEquivalentSpellingsOfTheSamePathMatch() {
        let round = rclone.configPath
            .deletingLastPathComponent()
            .appendingPathComponent("Documents/..")
            .appendingPathComponent("rclone.conf")
        XCTAssertTrue(rclone.isCanonicalConfigFile(round))
    }

    func testIsSameFileIsSymmetricAndDiscriminating() {
        let a = URL(fileURLWithPath: "/tmp/a/rclone.conf")
        let b = URL(fileURLWithPath: "/tmp/b/rclone.conf")
        XCTAssertTrue(Rclone.isSameFile(a, a))
        XCTAssertFalse(Rclone.isSameFile(a, b))
        XCTAssertFalse(Rclone.isSameFile(b, a))
    }
}
