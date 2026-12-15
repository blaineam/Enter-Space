# enterspace-core

Domain logic shared by iOS, macOS, tvOS, Windows, and Android. Exposed to Swift
and Kotlin via UniFFI; linked directly by the Windows Tauri host.

Plan and task ledger: [`docs/cross-platform/`](../docs/cross-platform/README.md).
Current task: `CORE-00` (scaffold). Nothing domain-specific has moved yet.

---

## Quick start

```bash
cd core
./scripts/check-targets.sh all       # compiles for every shipping target
cargo test                           # unit tests
./scripts/regen-bindings.sh          # Swift + Kotlin bindings
./scripts/smoke-apple.sh             # Swift actually calling Rust, end to end
./scripts/build-apple-xcframework.sh # EnterSpaceCore.xcframework
```

`smoke-apple.sh` is the fastest real proof the pipeline works: it compiles a
throwaway Swift executable against the generated bindings and runs it, checking
that records, typed errors, and non-ASCII strings survive the FFI boundary. Use
it before blaming the Xcode project for a binding problem.

Every script sources `scripts/env.sh`, which handles two machine-specific
hazards so you don't have to remember them:

- **Homebrew `rustc` shadows rustup.** The Homebrew toolchain has no
  cross-compilation targets, and the resulting error says `can't find crate for
  std` rather than naming the cause. `env.sh` puts `~/.cargo/bin` first and
  hard-fails if `rustc` still resolves elsewhere.
- **The repo lives inside iCloud.** `~/Documents` is CloudDocs-synced (confirm
  with `brctl status`). Cargo artifacts there produce `Cargo 2.toml` conflict
  copies that break builds without mentioning iCloud. `env.sh` redirects
  `CARGO_TARGET_DIR` to `~/Library/Caches/EnterSpaceCore/target` and refuses any
  target dir inside a synced path.

---

## Bindings are committed, and guarded

`generated/` is checked in. Xcode Cloud has no Rust toolchain, so Swift bindings
cannot be produced at Apple build time.

That trades one problem for another: committed bindings can drift from the
source. `scripts/check-staleness.sh` closes it by comparing a content hash of
`enterspace-core/src` + both `Cargo.toml`s against
`generated/.source-hash`.

**Wire the guard into every platform build, as a failure and not a warning:**

| Platform | Where |
|---|---|
| Xcode | Run Script phase on the app target, **before** Compile Sources |
| Gradle | a task that `assembleDebug`/`assembleRelease` `dependsOn` |
| Tauri | `build.rs` or a predev hook |

Neither Gradle nor xcodebuild rebuilds the core when `core/` changes. Without the
guard the app links the **previous** library and your change appears to do
nothing — the most expensive recurring mistake on the Haven core. A warning
scrolls past; only a failure works.

---

## Rules for code in this crate

1. **No platform types.** No Foundation, no Apple path assumptions, no NFD
   normalization. `CORE-07` enforces this with a grep. Remote paths are NFC and
   Apple file URLs normalize to NFD — the core must not touch either.
2. **No panics.** `unwrap`, `expect`, and `panic!` are `deny` by lint outside
   tests. A panic crossing the FFI boundary takes the host app with it. Return a
   `CoreError`.
3. **Errors must be actionable.** Every variant carries what was wrong, not just
   that something was. Otherwise three platforms each invent their own guess at
   what to tell the user.
4. **`unsafe_code` is not forbidden** — UniFFI's `setup_scaffolding!()` expands
   to unsafe code in this crate, and `forbid` cannot be locally overridden. Do
   not add hand-written `unsafe`.
5. **Blocking I/O goes on a blocking pool.** Filesystem and network work must not
   run on an async executor thread. The Swift equivalent of this mistake starved
   the cooperative pool while the main thread measured clean, so the usual hang
   diagnostics showed nothing.

---

## Platform traits a host must implement

Populated as modules land; `CORE-07` finalizes it. This table is the contract
`WIN-02` and `DROID-01` implement against.

| Trait | Purpose | Apple | Windows | Android |
|---|---|---|---|---|
| _(none yet)_ | `CORE-00` is scaffold only | — | — | — |

Planned, per `01-RUST-CORE.md`:

| Trait | Purpose | Apple | Windows | Android |
|---|---|---|---|---|
| `KeyStore` | key material; the core never touches secure storage itself | Keychain | Credential Manager / DPAPI | Android Keystore |
| `HttpClient` | outbound HTTP incl. trust evaluation | `TrustEvaluatingSession` | Tauri host client | OkHttp |
| `BlobStore` | large binary read/write (artwork, thumbnails) | filesystem | filesystem | filesystem |
| `Clock` | logical + wall clock; injectable for tests | — | — | — |

Keys, credentials, and tokens stay on the platform side by design. The core
receives them as arguments and never persists them.

---

## Layout

```
core/
  Cargo.toml              workspace; release profile tuned for embedded size
  clippy.toml             test exemptions for the panic lints
  rust-toolchain.toml     pins stable for rustup users and CI
  enterspace-core/
    Cargo.toml
    uniffi-bindgen.rs     version-matched generator binary
    src/lib.rs
  scripts/
    env.sh                    sourced by all others; PATH + target-dir guards
    source-hash.sh            content hash of the FFI-affecting source
    check-targets.sh          cargo check across all 11 shipping targets
    check-staleness.sh        THE build guard — wire into every platform
    regen-bindings.sh         Swift + Kotlin bindings
    smoke-apple.sh            Swift→Rust end to end; prints real linked size
    build-apple-xcframework.sh
  generated/
    swift/  kotlin/         committed
    apple/                  git-ignored (large); build locally or fetch from CI
```

## Size: do not quote the artifact sizes

Measured at `CORE-00`, with three exported functions in the crate:

| Artifact | Size |
|---|---:|
| `libenterspace_core.a` (one slice, release) | 64 MB |
| `EnterSpaceCore.xcframework` (5 slices) | 381 MB |
| **Actual linked binary** | **~100 KB** |

Rust statically links all of `std` into the archive — 448 object members — and
the linker dead-strips everything unused at final link. The `.a` and
`.xcframework` numbers are build artifacts and say nothing about app size.

`scripts/smoke-apple.sh` prints the real linked size. Use that number.

Because of that size, `generated/apple/` is **git-ignored**; build it locally or
pull it from CI. The Swift and Kotlin bindings are small text files and are
committed.

## Notes on targets

- **All 11 targets build on stable. Nothing is skipped.** That includes
  `aarch64-apple-tvos` and `-tvos-sim`, which do have prebuilt std — no nightly,
  no `-Zbuild-std`. An earlier version of these scripts assumed tvOS was tier 3
  and skipped it; that was wrong, and it made CI fail while looking like a
  toolchain limitation. If `check-targets.sh` ever reports fewer than 11, a
  target has gone missing rather than being legitimately unavailable.
- **`cargo check` works for MSVC and Android from macOS** because checking does
  not link. Producing real Windows binaries needs a Windows host (CI covers
  both arches, including a `windows-11-arm` runner) or `cargo-xwin` locally.
- **CI reads its target list from `scripts/env.sh`** rather than duplicating it.
  A hardcoded copy in the workflow is exactly what broke the first CI run.
- **Both Windows arches build on every commit.** arm64 is not a
  check-occasionally target; that is how it silently breaks.
