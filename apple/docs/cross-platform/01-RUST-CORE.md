# Phase 0 — Shared Rust core

**Goal:** move domain logic out of Swift into `core/`, exposed via UniFFI, with
the Apple app as the first and only consumer until `CORE-07`.

**Rule for every task in this phase:** the Apple app ships on the Rust
implementation before the task is checked off. If iOS/macOS isn't using it in
production, it isn't done — a core validated only by its own unit tests will
fail on the first new platform.

**Migration shape, every time:**

1. Port the logic to Rust with tests derived from the Swift behavior.
2. Expose it through UniFFI.
3. Replace the Swift implementation with a thin call into the core, keeping the
   existing Swift type signatures so callers don't change.
4. Ship it on Apple.
5. Only then delete the old Swift body.

Never delete before step 4. Steps 3 and 5 are separate commits.

---

## `CORE-00` — Workspace, UniFFI scaffold, CI

**Preconditions:** none. Start here.

**Creates:** `core/`

**Steps**

1. Create a Cargo workspace at `core/` with:
   - `core/enterspace-core/` — the library crate, `crate-type = ["staticlib", "cdylib", "lib"]`
   - `core/enterspace-core/src/lib.rs` with the UniFFI scaffolding entry point
   - `core/enterspace-core.udl` (or proc-macro mode — pick one and stay with it)
2. Add targets:
   - Apple: `aarch64-apple-ios`, `aarch64-apple-ios-sim`, `aarch64-apple-darwin`, `x86_64-apple-darwin`, `arm64-apple-tvos`, `arm64-apple-tvos-sim`
   - Windows: `aarch64-pc-windows-msvc`, `x86_64-pc-windows-msvc`
   - Android: `aarch64-linux-android`, `armv7-linux-androideabi`, `x86_64-linux-android`
3. Write `core/scripts/build-apple-xcframework.sh` producing
   `EnterSpaceCore.xcframework` plus generated Swift bindings.
4. Write `core/scripts/regen-bindings.sh` — the single entry point that
   rebuilds the core and regenerates **all** bindings.
5. **Staleness guard.** Add a build phase to the Xcode project (and later to
   Gradle) that compares the mtime of `core/` against the generated bindings and
   **fails the build** if the core is newer. Do not make it a warning.
   See TRAPS → "Bindings are NOT rebuilt".
6. Add a `core` job to CI: `cargo test`, `cargo clippy -- -D warnings`, and a
   cross-compile check for every target above.
7. Add a trivial `fn core_version() -> String` and call it from an Apple debug
   screen to prove the whole pipeline works end to end.

**Done when**

```bash
cd core && cargo test && cargo clippy -- -D warnings
for t in aarch64-apple-ios aarch64-pc-windows-msvc aarch64-linux-android; do
  cargo check --target "$t" || { echo "FAILED $t"; exit 1; }
done
./scripts/regen-bindings.sh && git diff --exit-code   # regen must be idempotent
```

- The Apple app displays a version string that came from Rust.
- Touching a `core/` source file and rebuilding the Apple app **fails** with the
  staleness error until `regen-bindings.sh` is run.

**Traps:** Homebrew `rustc` shadowing rustup; `core/` inside an iCloud-synced
path producing `Cargo 2.toml` conflict copies.

---

## `CORE-01` — Crypto and encrypted stores

**Preconditions:** `CORE-00`

**Swift being replaced**

| File | Lines |
|---|---:|
| `EnterSpaceShared/EncryptedSQLiteStore.swift` | 350 |
| `EnterSpaceShared/EncryptedDiskList.swift` | 315 |
| `EnterSpaceShared/EncryptedCacheManager.swift` | 256 |

**Steps**

1. Port the AEAD envelope format **byte-for-byte**. Write a round-trip test in
   Rust that reads a fixture produced by the current Swift code. Existing
   encrypted caches on user devices must remain readable — this is the one place
   where "close enough" corrupts real data.
2. Implement the encrypted SQLite store on `rusqlite` with the same schema and
   pragmas.
3. Keep key material handling on the platform side. The core takes keys as
   arguments; it never touches Keychain, DPAPI, or Android Keystore. Those stay
   in platform code behind a small trait.
4. Carry the small-file exemption on any size-ratio integrity check
   (TRAPS → "Size-ratio integrity checks misfire on small files").

**Done when**

```bash
cd core && cargo test -p enterspace-core crypto
```

- A fixture written by the Swift implementation decrypts in Rust, and a fixture
  written by Rust decrypts in Swift. Both directions, asserted.
- The Apple app reads its pre-existing encrypted cache with no re-download.

---

## `CORE-02` — Config sync

**Preconditions:** `CORE-01`

### Design decision: per-platform isolation, with opt-in sync over any remote

**`rclone.conf` and cross-device sync are isolated to each platform by
default.** Apple keeps its existing iCloud KVS + Keychain path. Windows and
Android each keep their own local store. Nothing crosses platforms unless the
user asks.

**Cross-platform sync is opt-in:** the user designates an rclone remote and path
as the sync location. Because it's just a remote, it works over any backend
rclone supports — S3, WebDAV, SFTP, Drive, a self-hosted box, anything. No new
infrastructure, no worker, no recurring cost, and it dogfoods the product.

This is a significant de-risking versus the original plan. The default path
cannot corrupt anything, because there is no merge on it. Only users who
explicitly opt in reach the merge code — and they chose the storage, so they
understand it's shared.

It does not eliminate the merge problem, it relocates it. Two devices writing
the same location still need correct convergence, and now with **no ordering
guarantees at all** — a plain object store offers no locking and no
compare-and-swap.

### Storage layout: per-device files, merge on read

Do **not** use one shared mutable blob. Read-modify-write on an object store
loses updates whenever two devices sync near each other, and most backends can't
express a conditional put.

```
<remote>:<path>/
  manifest.json               # format version, participating device IDs
  devices/<device-id>.json    # each device writes ONLY its own file
```

Every device writes exclusively to its own file and merges everyone's on read.
Concurrent writers can't clobber each other, so the whole class of lost-update
bugs disappears without needing locks the backends don't provide.

### Bootstrap

The sync remote's own definition **cannot live inside the synced payload** —
that's circular. It is stored locally on each device and entered once during
setup, along with the sync passphrase. Make this explicit in the UI: the user is
configuring one remote by hand, and everything else arrives.

### Encryption

`rclone.conf` contains credentials for every remote the user owns. The payload
is encrypted with a key derived from a **user passphrase**, independent of any
encryption the remote itself provides — assume the storage operator can read the
bytes.

The passphrase is entered per device, out of band. It is never synced and never
derivable from the payload. If it's lost, the sync location is unrecoverable and
the user re-pairs from a device that still has it; say so in the UI at setup
time.

### Swift involved

`EnterSpaceShared/Rclone.swift` (4,418), `RcloneManager.swift` (1,274),
`SharedData.swift` (2,355), `KeychainManager.swift` (735), `ICloudKVSGate.swift`
(75), `EnterSpace/Models/SyncConfigBackup.swift` (360). Only merge logic moves;
transports and credential storage stay platform-side.

### Steps

1. Write the merge as a pure function first: `merge(local, [peer_files]) ->
   merged + actions`. No I/O, no platform types. Property-test it.
2. Per-entity state: stable ID, logical clock, explicit tombstone with its own
   TTL. No generation stamping — the `gen=0` tier managed to both delete live
   remotes and revive deleted ones.
3. **Absence is never deletion.** A remote missing from a peer's file means
   "that peer hasn't seen it", not "delete it". Deletion requires a tombstone.
   Write a test named for this — it has been violated twice in this codebase.
4. **Larger-wins for counters and sets.** Never last-write-wins; clock skew
   across three platforms is real.
5. Implement the per-device-file layout above. The core owns serialization,
   encryption, and merge; the platform owns the rclone calls that read and write
   the files.
6. Handle a partially written or corrupt peer file by **skipping that peer**,
   never by failing the whole sync or treating it as empty. An empty read must
   never be interpreted as "that device deleted everything."
7. Tombstone GC: a tombstone can be dropped only once every participating device
   in `manifest.json` has acknowledged a clock past it. Dropping early
   resurrects deletions.
8. Leave the Apple iCloud KVS path untouched. It is a separate, existing
   mechanism; do not unify them in this task.

### Done when

```bash
cd core && cargo test -p enterspace-core config_sync
```

- Property test: merge is commutative, associative, and idempotent across random
  operation orderings and random peer subsets.
- Explicit test: a peer that has never seen remote `X` does not delete `X`.
- Explicit test: a deleted remote stays deleted after a stale peer syncs.
- Explicit test: a truncated/corrupt peer file is skipped, and no entity is
  deleted as a result.
- Explicit test: two devices writing simultaneously both survive — neither's
  changes are lost.
- Round-trip on a real remote: an Apple device and a second device converge on
  add, rename, and delete, verified by hand.
- Wrong passphrase produces a clear error, not a partial or empty merge.

**Traps:** TRAPS → "Config sync" section, all three entries.

---

## `CORE-03` — Media index

**Preconditions:** `CORE-01`

**Swift being replaced** — `EnterSpaceShared/MediaIndex/`, 6,225 lines:

| File | Lines |
|---|---:|
| `MediaIndexStore.swift` | 2,178 |
| `MediaIndexScanner.swift` | 1,549 |
| `RemoteIndexCache.swift` | 1,221 |
| `AppleSidecarIngestion.swift` | 343 |
| `MediaIndexTypes.swift` | 249 |
| `MediaIndexTimelapse.swift` | 221 |
| `MediaIndexPathDate.swift` | 177 |
| `MediaIndexAnalysis.swift` | 147 |
| `AppleSidecarWriter.swift` | 140 |

**Steps**

1. Port the schema and FTS5 configuration exactly. The index is per-device
   rebuildable and never synced, so a schema break is recoverable — but a silent
   query-semantics change is not.
2. Port `MediaIndexPathDate` date inference and `MediaIndexTimelapse` with
   table-driven tests over real path samples.
3. Keep `AppleSidecarWriter` **write-only** and patch JSON rather than
   round-tripping through a Codable type — full re-encode drops fields the app
   doesn't model.
4. `RemoteIndexCache` stays plaintext v2 format; don't change it during the
   port.
5. Thumbnail generation and any Vision/CoreML calls stay platform-side. The core
   indexes and queries; it does not decode images.

**Done when**

```bash
cd core && cargo test -p enterspace-core media_index
```

- A Swift-built index database opens and queries correctly from Rust.
- Search results for a fixed corpus match the Swift implementation exactly,
  asserted by diffing result IDs — not by eyeballing.
- Apple app runs a full scan on a real remote with no regression in count or
  timing.

---

## `CORE-04` — Doppel

**Preconditions:** `CORE-01`

**Swift being replaced** — 4,111 lines. Port in this order:

| File | Lines | Note |
|---|---:|---|
| `DoppelPerceptual.swift` | 654 | Pure DSP. **Highest value per line in the whole plan** — it makes dedupe work on every platform with zero ML. Port first. |
| `DoppelModels.swift` | 476 | Types |
| `DoppelRulesEngine.swift` | 246 | Keep-priority rules |
| `DoppelExactGroupStore.swift` | 362 | |
| `DoppelScanner.swift` | 1,178 | Orchestration; may partly stay platform-side |
| `DoppelMediaProbe.swift` | 379 | Probing may stay platform-side |
| `DoppelWatermark.swift` | 251 | |
| `DoppelDownloadCache.swift` | 565 | Likely stays platform-side |

**Steps**

1. Port perceptual hashing with a golden-file test: a fixed image set must
   produce **bit-identical** hashes to the Swift version. If they differ, every
   user's stored hashes are invalidated.
2. Port the rules engine including same-remote default and cross-remote opt-in
   keep-priorities.
3. Leave decode at the platform boundary — the core receives pixel buffers or
   pre-computed hashes.

**Done when**

```bash
cd core && cargo test -p enterspace-core doppel
```

- Golden test: hashes bit-identical to Swift across the fixture set.
- A real duplicate scan on Apple produces the same groups as before, diffed
  programmatically.

---

## `CORE-05` — Theater

**Preconditions:** `CORE-01`

**Swift being replaced** — `EnterSpaceShared/Theater/`, 2,494 lines:

| File | Lines |
|---|---:|
| `MediaNameParser.swift` | 591 |
| `TMDBClient.swift` | 424 |
| `TheaterScanner.swift` | 416 |
| `NFOReader.swift` | 342 |
| `TheaterTMDBDiskCache.swift` | 259 |
| `TheaterLibraryModel.swift` | 249 |
| `ArtworkCache.swift` | 213 |

Plus `EnterSpaceShared/MediaSidecarResolver.swift`.

**Steps**

1. `MediaNameParser` first — it is the most-tested pure function here. Build a
   table-driven test from real filenames before writing any Rust.
2. `NFOReader` and the sidecar resolver next.
3. `TMDBClient` uses the user-supplied-key pattern; keep HTTP behind a trait so
   the platform owns the actual client and its trust evaluation.
4. **Re-resolve must seed prior TMDB IDs.** Without it, a rescan re-searches
   every title and re-introduces mismatches the user already corrected by hand.
   Test this explicitly.
5. Artwork bytes stay platform-side; the core stores references.

**Done when**

```bash
cd core && cargo test -p enterspace-core theater
```

- Parser table test covers every naming convention currently handled.
- Rescanning an existing library produces **zero** metadata changes.

---

## `CORE-06` — Backup engine

**Preconditions:** `CORE-02`, `CORE-03`

**Scoping note.** The backup area measures 16,871 lines, but much of it is
Apple-only and **stays in Swift**:

| Stays on Apple | Lines |
|---|---:|
| `ICloudDestinationReshape.swift` | 5,621 |
| `ICloudMaterializer.swift` | 572 |
| `ICloudBackupMigration.swift` | 462 |
| `ICloudDriveBackupTemplate.swift` | 458 |
| `ICloudIncrementalEvictor.swift` | 129 |

| Moves to core | Lines |
|---|---:|
| `BackupCatalog.swift` | 2,640 |
| `BackupVerification.swift` | 900 |
| `BackupHealth.swift` | 837 |
| `BackupRunRecorder.swift` | 810 |
| `PointInTimeResolver.swift` | 615 |
| `OfflineMirrorEngine.swift` | 580 |
| `OfflineMirrorStore.swift` | 445 |
| `BackupManifest.swift` | 378 |
| `BackupDeleteGuard.swift` | 284 |

≈7.5k lines move; ≈7.2k stay. Scope the task to the first column.

**Steps**

1. `BackupManifest` and `BackupCatalog` first — they define the format.
2. `PointInTimeResolver` next. **`backup-dir` is a reverse delta**; the resolver
   reconstructs a point in time by walking backwards. Port the existing
   semantics exactly and test against a real captured backup tree.
3. `BackupDeleteGuard` must keep its current conservatism. A porting bug here
   deletes user data; when the Rust and Swift implementations disagree, refuse
   the operation rather than picking one.
4. `OfflineMirrorEngine`/`Store` after the above.
5. Scheduling, filesystem watching, and background-task plumbing stay
   platform-side.

**Done when**

```bash
cd core && cargo test -p enterspace-core backup
```

- Point-in-time restore of a real captured backup produces a byte-identical tree
  to the Swift implementation.
- Delete-guard test suite passes with no relaxed assertions.
- A full backup run on Apple completes with identical manifest output, diffed.

---

## `CORE-07` — Freeze the boundary

**Preconditions:** `CORE-01` … `CORE-06` all shipped on Apple

**This is the gate for Phases 2 and 3.** Do not start Windows or Android before
it is checked off.

**Steps**

1. Delete the superseded Swift bodies (the ones kept as thin shims since each
   module shipped).
2. Review the whole UniFFI surface as one API. This is the last cheap moment to
   rename anything — after Windows and Android bind against it, every change
   costs three edits.
3. Document the platform-side traits the core expects (keystore, HTTP, blob
   storage, clock) in `core/README.md`. These are exactly what `WIN-02` and
   `DROID-01` must implement.
4. Verify no platform types leaked into the core: no `Foundation`, no Apple
   path assumptions, no NFD normalization.
5. Tag the core version and record it in this ledger.

**Done when**

```bash
cd core && cargo test && cargo clippy -- -D warnings
grep -rn "NSString\|CFString\|NSURL" core/ && { echo "PLATFORM LEAK"; exit 1; }
```

- Full Apple test suite green on iOS, macOS, and tvOS.
- `core/README.md` lists every trait a new platform must implement.
- A written note in this file naming the core version Phases 2 and 3 build
  against.
