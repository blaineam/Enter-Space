# Traps

Every entry here has already cost real days on this codebase. Most have a
cross-platform twin waiting. Read before starting any task; re-read before
declaring one done.

---

## Verification

### `grep | echo` reports success when the tool never ran

The single most common false green. A pipeline's exit code is the *last*
command's, so `grep -q foo file | echo ok` prints `ok` whether or not `foo`
exists — and even if `file` doesn't.

Assert on the real thing:

```bash
grep -q "PlaybackBackend" Sources/MediaStream/MediaPlaybackService.swift || { echo "MISSING"; exit 1; }
```

### Never pipe `xcodebuild` into `tail` or `head`

Same failure, worse consequences — a broken build reads as a passing one.
Redirect to a log, check the status, then read the log.

```bash
xcodebuild -scheme EnterSpace build > /tmp/build.log 2>&1; rc=$?
tail -40 /tmp/build.log
[ $rc -eq 0 ] || exit $rc
```

### Delegated builds must be synchronous

If a subagent runs a build, its prompt must require blocking on completion and
reporting the true exit code. Agents otherwise report "build started
successfully" as success.

### Per-function `-only-testing` can be vacuously green

A test filter that matches nothing exits 0. Confirm the test *count* moved, not
just the status.

### Local green ≠ CI green

Type-check budgets and ambiguous SDK symbol resolution differ between Xcode
versions. Run `rocket ci <app>` before believing a green local build.

---

## The Rust core

### Bindings are NOT rebuilt by Gradle or xcodebuild

Changing `core/` and rebuilding the app silently uses the **previous** core.
This has burned hours on Haven repeatedly: a fix is written, the app is
rebuilt, the bug persists, and the fix gets rewritten.

`CORE-00` must produce an explicit regen script, and every platform build must
either invoke it or fail loudly when the core is newer than the bindings.

### Homebrew `rust` shadows `rustup`

If `which rustc` resolves into `/opt/homebrew`, cross-compilation targets won't
be present and errors will be confusing.

```bash
export RUSTC="$HOME/.cargo/bin/rustc"
```

### iCloud conflict copies break Cargo

Files named `foo 2.rs` / `Cargo 2.toml` appear when a directory syncs through
iCloud and break builds in ways the error messages do not explain. Keep `core/`
and all build output **outside** iCloud-synced paths. The same class of bug has
already hit dex-merge on Android.

---

## Config sync — the highest-risk module

### Generation stamping both deletes live remotes and revives dead ones

The keychain tier with `gen=0` managed to do both at once. This is not a bug to
port; it is the reason `CORE-02` exists. Non-Apple peers make it strictly worse,
because the iCloud KVS ordering assumptions stop holding.

**Design the merge before a Windows client exists, not after.**

### Absence is not a tombstone

Treating "not present in the incoming set" as "deleted" has wiped circles on
Haven restore and resurrected deleted remotes in `rclone.conf`. Deletions need
explicit tombstones with their own lifetime. This mistake has now been made
twice in this codebase; do not make it a third time on a new platform.

### Larger-wins, never last-write-wins

For any counter-like or set-like state, take the larger/union rather than the
most recent. Clock skew across three platforms is real.

---

## rclone

### There are two transports; a bug in one is invisible in the other

Enter Space talks to rclone two independent ways:

1. **RC HTTP server** — gets `RCLONE_CONFIG_PASS` from the spawned process env.
2. **In-process Go bridge** (`DirectRcloneInterface`, 2,427 lines) — a single
   serial `goOperationsQueue`.

A feature that "works everywhere else" but fails in one place is almost always
on the other transport.

### The Go bridge ignores `setenv` for the config password

`setenv("RCLONE_CONFIG_PASS", …)` is a **no-op** for the bridge. Go reads it
from the **third argument** of `RcloneLoadConfig(path, tempDir, envVarsJSON,
&err)`. With a password-protected `rclone.conf`, config load silently yields
zero remotes and every listing "fails" — which reads as a permissions bug and
is not.

### `goOperationsQueue` is one serial queue for the whole app

A backup run's tree enumeration holds it for **minutes**. Any caller that starts
its deadline at *enqueue* time is measuring queue wait, not the remote — that is
how three healthy destinations once got reported as unreadable.

Time from when the call *starts*, and report waiting as its own outcome.
`DirectRcloneInterface.goQueueOccupant` names the current holder.

### `operations/copyfile` does not honor filters

Filter rules are checked by the sync paths, not by `copyfile`. Anything relying
on filters for safety must check them itself.

---

## Paths and encoding

### Never build remote paths with `URL(fileURLWithPath:)`

It normalizes to NFD. Remote paths are NFC. Round-tripping a path with
non-ASCII characters through a file URL silently changes it, and the remote
returns not-found. Use string paths for anything remote.

The Windows and Android ports must adopt the same rule from line one — Windows
adds its own hazards (`\` vs `/`, drive letters, the 260-character `MAX_PATH`
limit unless long paths are enabled, and reserved names like `CON` and `PRN`
that are legal on every remote backend).

---

## Filesystem integrations

### A pre-scan can walk its own provider domain

The Enter Space pre-scan enumerated its own FileProvider domain unfiltered,
which meant scanning triggered hydration, which triggered more scanning.

**Both** cfapi (`WIN-07`) and `DocumentsProvider` (`DROID-05`) can reproduce
this exactly. Any local-filesystem walk must exclude the app's own sync root by
path prefix before it starts.

### Alias remotes bypass security scoping

Alias-type remotes resolve to a path the app has no scoped access to, producing
`EPERM` at a layer that looks unrelated. Resolve aliases before permission
checks.

### FSKit reads arrive with no open handle

`mmap` reads have no preceding open. Returning `ENOENT` on the assumption that a
handle must exist truncates images. cfapi hydration callbacks have the same
property: the request is not guaranteed to be preceded by anything.

### `revoke()` is not unmount

There is no client-side unmount in FSKit; orphaned mounts must be adopted rather
than assumed gone. Design the WinFsp lifecycle (`WIN-06`) to adopt an existing
mount rather than failing or double-mounting.

---

## Build and packaging

### New shared files silently miss extension targets

A file added to `EnterSpaceShared/` is not automatically a member of the
FileProvider or other extension targets. It builds fine in the app and fails at
extension link time — or worse, at runtime.

### Never ad-hoc-install Enter Space locally

It strips App Group and Keychain entitlements, so anything touching shared
storage or credentials fails in ways that look like logic bugs. Install signed.

### "Still crashing"? Check the binary path and version first

Stale DerivedData produces ghost builds where a fixed bug appears to persist.
Confirm which binary actually ran before debugging the symptom.

### `devicectl install` does not relaunch

The user tests stale code and reports the fix didn't work. Relaunch explicitly.

### `log` is a zsh builtin

Always `/usr/bin/log show`, never `log show`.

---

## Media

### `AVPlayer` closure observers retain until the token is removed

Closure-based observers keep their target alive. This leaked in Enter Space
before; the `PlaybackBackend` refactor (`PLAY-01`) must define observer
teardown as part of the protocol contract, or every backend will reinvent the
leak.

### `AVPlayerLooper` aborts if the queue player is pre-seeded

Construct `AVQueuePlayer` empty.

### Size-ratio integrity checks misfire on small files

An AEAD size-ratio threshold that works for large media rejects legitimate small
files. Any such check ported to a new platform needs the small-file exemption
carried with it.

### `media.first` is the poster, not the first item

Use the display-refs list. Copying the naive version to a new platform
reproduces the bug on day one.

---

## Concurrency

### Blocking I/O on the cooperative pool starves async work

`Task.detached` plus blocking iCloud I/O starves the cooperative thread pool
while the **main thread measures clean** — so the usual hang diagnostics show
nothing. Rust's async runtime has the identical hazard: use
`spawn_blocking` for anything that touches the filesystem or network
synchronously.

### App Group SQLite locks survive suspension (`0xdead10cc`)

The kill is for holding a lock across suspension, not for writing to disk.
Android's equivalent is a `ContentProvider` holding a transaction while the
process is backgrounded; Windows has no direct analogue but the shared-database
contention between the cfapi service and the UI process is the same shape.
