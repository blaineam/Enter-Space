# QA: sync engine, File Provider, FSKit, rclone fork coverage

How the parts of Enter Space that live outside the XCTest host are tested, what
runs unattended, and the one-time steps the owner has to take for the rest.
Soren suites live in the outer `Enter Space/soren.config.mjs`.

| Suite | What it drives | Unattended? | Gate |
|---|---|---|---|
| `sync-engine` | `ScheduledSyncManager` (real sync path) against two loopback `rclone serve webdav` backends | yes | `release.requireGreen` |
| `rclone-fork-cov` | Go tests of the fork's own changes, coverage of the fork-only code | yes | `release.requireGreen`, floor |
| `upload-durability` | the fork's vfsbridge upload behaviour: a close waits for its file's upload, failures retry with backoff and stay visible, pending files can be rescued with their folders, a backlog holds writers back, streaming writes pace the writer; plus the gomobile exports and rclone's write-back retry delay | yes | `migration`, `release.requireGreen` |
| `go-bridge` | Go tests of `EnterSpaceShared/rclone/rclone.go` (the exported C API), its coverage | yes | `release.requireGreen`, floor |
| `fpe` | the real `EnterSpaceFiles` extension through `NSFileProviderManager` + `NSFileCoordinator` | after the one-time variant install | tag `manual` |
| `fskit` | the real `EnterSpaceFSKit` module, app-level filesystem semantics, including the `uploads` group (close means the bytes are on the remote; a failing upload fails the close with EIO, keeps the data readable and retries) | after the one-time variant install **and** FSKit consent | tag `manual` |

## Running `fskit` in the QA VM (`fskit-vm`)

`fskit-vm` runs the same suite inside the macOS QA VM so nothing it mounts or restarts sits next to the
real Enter Space volume. It is `manual`, like `fskit`.

```bash
node _shared/soren/soren.mjs run "Enter Space" fskit-vm
```

What makes it work, and what still needs a human:

* **Device in the profile.** The variant's FSKit module and app carry restricted entitlements, which
  macOS only honours with a profile that lists the machine. The VM was registered once as a Mac device
  ("Soren QA VM", through the ASC API). Xcode's managed "Mac Team Provisioning Profile" is invisible to
  that API and was never refreshed, so `make-vm-variant.sh` copies the installed variant, creates
  profiles for the two restricted bundles with `vm-profiles.mjs` (named "Soren QA VM <bundle id>",
  recreated each run so a newly registered device is included), embeds them and re-signs. The host's
  variant is untouched. Without this the guest kills the app at launch (SIGKILL, exit 137).
* **Tools in the guest.** The suite needs `node` and `rclone` there: both are self-contained binaries,
  copied to `~/qa/bin` on the guest.
* **One VM, one suite at a time.** `run-in-vm.sh` takes Soren's VM lock (`with-vm-lock.mjs`) and waits
  its turn behind other suites.
* **Consent, in the guest.** System Settings > General > Login Items & Extensions > File System
  Extensions > "Enter Space FSKit Test" on. rsync only sends what changed, so an unchanged variant keeps
  it; a rebuilt variant resets it. Until then the suite reports SKIP ("FSKit CONSENT"), never PASS.
* Needs the VM unlocked (the runner skips with that reason when it is locked).

Hopps skips suites tagged `manual` (and anything named `fskit`).

## Isolation: nothing here can reach the owner's data

* **sync-engine** builds the test host as `com.blainemiller.ReSpace.syncqa`
  (ad-hoc signed, no keychain groups, `ES_FSKIT_TEST` → the throwaway
  `…fskittest` App Group). Every RC call goes to an external `rclone rcd` built
  from the fork, on `127.0.0.1:47811`, reading a temp `rclone.conf` that names
  only the two loopback backends. `Rclone.qaRcUrlOverride` (DEBUG only, loopback
  only) routes the manager there and keeps the keychain out of it. The test
  class skips itself under any other identity, and the script fails on a skip.
  `executeSync` stays suppressed in the FSKit test variant except while that
  override is set.
* **fpe / fskit** use the isolated "Enter Space FSKit Test" variant
  (`Scripts/build-fskit-test-variant.sh`): own bundle ids
  (`com.blainemiller.ReSpace.fskittest[.FSKit|.ReSpaceFiles|…]`), own App Group,
  own File Provider domain, own volume name and FSKit resource URL. The
  production app, domain, volume, container and `rclone.conf` are never opened.
* The File Provider extension used to hard-code the production App Group in
  ten places, so the variant's extension reached for the **production**
  container. It now uses `ESAppGroup.id`; `Scripts/fpe-tests/run.mjs` refuses to
  run an installed variant whose extension still carries the production literal.
* macOS protects another app's group container: the harnesses cannot write the
  variant's config from outside (EPERM, or an "access data from other apps"
  prompt). They pass a spec on the command line instead and the variant writes
  its own config (`EnterSpace/QAProvision.swift`, `-ESQAProvision` /
  `-ESQARestore`); only `fskittest_*` / `fpetest_*` remotes are ever touched.
  Reports and extension coverage come back to the harness over loopback.

## One-time owner steps

1. **Install the test variant** (needed by `fpe` and `fskit`):

       Scripts/build-fskit-test-variant.sh            # or ES_VARIANT_COVERAGE=1 … for extension coverage

   Builds Debug with the ASC API key (`-allowProvisioningUpdates`), installs to
   `~/Applications/Enter Space FSKit Test.app`, registers the extensions. No
   prompt is involved. Rebuild after changing extension code — the suites test
   what is installed.
2. **File Provider only — enable the variant's extension** (once; keyed to the
   bundle id, so it is expected to survive rebuilds): System Settings → General →
   Login Items & Extensions → File Providers → "Enter Space FSKit Test" on, or

       pluginkit -e use -i com.blainemiller.ReSpace.fskittest.ReSpaceFiles

   Until then `NSFileProviderManager.add` fails with -2001/-2014
   (ApplicationExtensionNotFound) and `fpe` reports **SKIP** with this
   instruction before launching anything.
3. **FSKit only — enable the module:** System Settings → General → Login Items &
   Extensions → File System Extensions → turn **"Enter Space FSKit Test"** on.
   There is no CLI for this consent. It resets whenever the variant is
   re-registered (every run of the build script), so the toggle may be needed
   again after a rebuild (on 2026-10-09 it survived two rebuilds on this Mac).
   Without it `fskit` reports **SKIP** within ~10 s with that instruction
   (Soren shows SKIP, never PASS).

Nothing else is needed: no Full Disk Access, no App Management, no "access data
from other apps".

## What each suite checks

**sync-engine** (`Scripts/sync-engine-qa.sh`, `EnterSpaceTests/SyncEngineIntegrationTests.swift`)
initial sync (incl. NFD names); incremental edit/add/delete; `copy` never deletes
at the destination (absence at the source is not a deletion); `sync` removes
destination-only files; bisync propagates both sides and marks the pair
initialised; bisync conflict keeps both versions (newer wins, loser kept as a
conflict copy); bisync refuses to mirror an emptied side (the max-delete rail —
absence ≠ deletion); an interrupted (cancelled, throttled) sync is not recorded
as completed and the re-run converges with no partial files. Ground truth is
read through alias remotes straight onto the served directories, never through
the path the sync wrote. Reports coverage of `ScheduledSyncManager.swift` +
`ScheduledSync.swift`.

**fpe** (`Scripts/fpe-tests/run.mjs`, `EnterSpace/FPESelfTest.swift`) — the
operations run inside the variant (the providing app may coordinate on its own
domain; any other process would trigger a files-access prompt): add the domain,
resolve the user-visible root, remote appears, a deleted remote's folder leaves
the root, mkdir, create, coordinated read,
in-place modify, rename, delete file, delete folder — each verified on the
backend — then remove the domain. "A folder created on the backend shows up
locally" is reported as WARN on timeout (fileproviderd paces working-set
enumeration), never as a failure.

**fskit** (`Scripts/fskit-tests/run.mjs`) — see `Scripts/fskit-tests/README.md`
and `docs/FSKIT.md`.

## File Provider decisions in macos-unit

The extension is not in the XCTest host, so its pure decisions live in
`EnterSpaceShared/FileProviderLogic.swift` (identifier/path mapping, names
never synced, remote gating, createItem/modifyItem routing, versions and
dates, listing pages, sync anchors, error reporting, custom actions, the item
cache, rename redirects, local dates, package versions) and
`EnterSpaceShared/FolderChangeStore.swift` (FolderChangeTracker's records and
listings), next to `FolderChangeLogic.swift`. `FileProviderLogicTests`,
`FolderChangeStoreTests` and `FolderChangeLogicTests` pin them in
`macos-unit`. New decision logic in `EnterSpaceFiles/` belongs there too;
both files are on the EnterSpaceFiles include list in the project and
excluded from tvOS. What stays in the extension (FileProvider callbacks,
rclone calls, file I/O) is what the `fpe` suite exercises.

## Extension coverage

Build the variant with `ES_VARIANT_COVERAGE=1` (adds `ES_QA_COVERAGE`).
`FPECoverageFlush` / `FSKitCoverageFlush` (compiled only under `ES_FSKIT_TEST`,
no-ops without `ES_QA_COVERAGE`; the profile runtime's symbols are hidden, so
they are referenced directly rather than via dlsym) point it at the test App Group and
flush every 2 s — the system SIGKILLs idle extensions, so an at-exit write never
happens. The variant posts the `.profraw` files back over loopback (the `fpe`
self-test at its end, `-ESQARestore` for `fskit`); the harness merges them
(`llvm-profdata merge`) and reports `llvm-cov` line coverage of the appex as
`soren-coverage:`.

## rclone fork: count only what Enter Space wrote

Upstream rclone tests every release itself, so coverage counts only:

* the fork's changes: `bin/es-forkcov-include.txt` in the fork, generated by
  `bin/es-forkcov.go gen` from `git diff <last merged upstream tag>..HEAD` —
  fork-added files whole, and in upstream files only the functions a hunk
  touches. **Regenerate after every upstream merge**:
  `bin/es-fork-coverage.sh --regen` (the run warns when the list is stale);
* Enter Space's own Go wrapper: `EnterSpaceShared/rclone/rclone.go`
  (`go-bridge`).

The xcodebuild suites leave vendored third-party frameworks out of their figure
(`coverageExclude`). The rclone xcframework carries no Swift/clang coverage
mapping, so it never appeared in those figures; the Go side is measured above.

## Harness traps (fskit)

* **A backend whose log goes to a pipe wedges the volume.** Every group runs
  under `spawnSync`, which blocks the harness's event loop for minutes, so a
  piped child's output is never drained. `rclone serve webdav --log-level INFO`
  logs every request; after ~64 KiB its next log write blocked in `write(2)`
  with rclone's log lock held and the backend stopped answering. Seen
  2026-10-09 as dirs ETIMEDOUT at create #75, then file-io / attrs / every
  later group timing out on its first write or getattr, while the FSKit module
  and bridge were healthy (bridge `statfs` stuck in webdav `About`, curl to
  backend A hung, backend B fine). Backends now log to
  `<serve dir>/../rclone-<remote>.log` in every mode. When a run wedges, curl
  each backend before suspecting the module: an unanswered PROPFIND means the
  backend, not FSKit.
* **Ask the bridge what it is stuck on.** `Scripts/fskit-tests/bridge-call.py
  --variant` sends `debugGoroutines` to the variant's bridge (without
  `--variant`, to the installed app's). A bare request is refused: every
  connection authenticates first (docs/FSKIT.md §33).
* The between-group `sudo -n killall fskitd` restarts EVERY FSKit module on the
  machine, the production one serving `/Volumes/Enter Space` included (it
  reconnects; seen 2026-10-09 as a new production module pid after the run).

## fpe status (2026-10-24, macOS 27.0.1) — PASSES

`fpe` passes: 22 steps pass, 5 warn (fileproviderd pacing), none fail (~18 min on a
loaded machine).

The long-standing first-step failure ("enumerate: the remote appears in the domain
root", `root now lists []`) was NOT the extension: the variant app is App
Sandboxed, and the self-test dropped the sandbox extension carried by the URL from
`getUserVisibleURL(for: .rootContainer)` (it kept `root.path` and rebuilt a
path-only URL). Path-only access to `~/Library/CloudStorage/...` is then refused
with EPERM — even `open()` of `~/Library/CloudStorage` — and the old `try?`
printed that as `[]`. The self-test now calls
`startAccessingSecurityScopedResource()` on the original URL and holds it for the
run, and a failed root listing reports the real error plus raw errno probes.

* Folder deletion: a small tree (files + subfolder) is a HARD step. Deleting the
  whole run folder after the 5,050-item step is a WARN: fileproviderd queues every
  child behind `recursiveDeletionBackOff` and sent nothing to the extension for
  10+ minutes; the app then purges the run folder on the loopback backend itself.
* After `Scripts/build-fskit-test-variant.sh` the variant's pluginkit registration
  can disappear (fpe then SKIPs "not enabled"). Fix: `lsregister -f
  ~/Applications/"Enter Space FSKit Test.app"` then `pluginkit -a
  ~/Applications/"Enter Space FSKit Test.app"/Contents/PlugIns/EnterSpaceFiles.appex`.
* Remote-change / trash / 5,050-item steps take 1-4 minutes each; a saturated
  machine (other sessions' simulators/builds) makes them WARN, not fail.

Instrumented extensions also wrote runaway `.profraw` files (apparent sizes up to
44 GB, "number of counters is zero" on merge). The self-test now refuses to ship
files over 256 MB.
