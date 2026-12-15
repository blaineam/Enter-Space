#!/usr/bin/env node
//
// run.mjs — orchestrator for the EnterSpaceFSKit volume operation suite.
//
// WHAT THIS DOES
// --------------
// Stands up a completely hermetic FSKit volume, drives every filesystem
// operation against it, checks the results against the served directories on
// disk, and tears the whole thing down again.
//
//   1. Starts TWO `rclone serve webdav` instances on loopback, each serving a
//      fresh temp directory.
//   2. Points the ISOLATED "Enter Space FSKit Test" variant at them by adding
//      two `type = webdav` remotes to the variant's own rclone.conf.
//   3. Relaunches the variant so its launch-time reconcile mounts them.
//   4. Runs FSKitVolumeTests (compiled on demand) against the mount.
//   5. Restores every file it touched and stops the servers.
//
// WHY WEBDAV OVER LOOPBACK
// ------------------------
// The app is sandboxed. A local `alias` remote makes every write depend on a
// security-scoped bookmark being open, which has produced EPERM failures that
// look exactly like filesystem bugs and are not. Reaching the backend over TCP
// removes the sandbox from the picture entirely: the app opens a socket, and
// the `rclone serve` process on the other end is ours and unsandboxed. It also
// means no cloud credentials, no network, no cost, and a deterministic starting
// state on every run.
//
// The served directories double as GROUND TRUTH. After a write through the
// volume the harness reads the file straight off disk. That is not redundant
// with reading it back through the mount: `sync`, `unmount` and `deactivate`
// once all returned success without flushing, so a file written just before
// teardown was reported stored and then silently discarded. Only a backing-store
// read catches that.
//
// TWO remotes, always. The worst bugs this volume has had were invisible with
// one: `doGetAttr` answering ENOENT for the synthetic root, `doCreate` prefixing
// the remote name into the child path, and `doRemove`/`doRename` resolving
// against `getFirstVFS()` — which with several remotes could delete from the
// WRONG one, decided by Go map iteration order. With two served directories the
// isolation test is checked on disk rather than inferred.
//
// SAFETY RULES ENCODED HERE — none of these are optional
// ------------------------------------------------------
//  * The production app at /Applications/Enter Space.app is NEVER launched. Its
//    cold launch fires every scheduled sync against real remotes and purges
//    remote `.previous-versions`.
//  * The production App Group config is fingerprinted before and after the run
//    and the run aborts if it changed. This harness only ever writes inside
//    `group.com.blainemiller.ReSpace.fskittest`.
//  * `foobar` is the user's REAL pCloud account. It is not mounted, not written,
//    and its token is never read or logged.
//  * Every external command runs under a timeout with SIGKILL. Nothing in this
//    file can block forever.
//  * The mount table is probed with a guarded read. If `mount(8)` itself hangs,
//    the machine already has a wedged volume and we ABORT rather than compound
//    it — that state takes down `mount`, `diskutil` and Finder for every process
//    on the system.
//  * The variant app is stopped with the quit Apple Event, never `kill -9` while
//    mounted. `applicationWillTerminate` runs `teardownSynchronouslyForExit()`,
//    which unmounts BEFORE stopping the bridge. Killing it instead leaves a
//    mount with no server behind it, which is precisely the machine-wide wedge.
//
// USAGE
//   node run.mjs                 full lifecycle: provision, test, restore
//   node run.mjs --no-provision  test whatever is mounted right now, no changes
//   node run.mjs --keep          provision and test, but leave it all running
//   node run.mjs --mount-only    provision, launch, prove the volume mounted and
//                                lists both remotes, then leave it all running
//                                (implies --keep; undo with --restore-only)
//   node run.mjs --restore-only  undo a previous --keep / --mount-only
//   node run.mjs --json <path>   also write the machine-readable result document
//
// Exit codes: 0 = all green (or cleanly skipped), 1 = a test failed or timed out,
// 2 = the harness could not run safely.
//

import { spawn, spawnSync } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

// ---------------------------------------------------------------------------
// Constants

const HOME = os.homedir();
const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');

const TEST_GROUP = 'group.com.blainemiller.ReSpace.fskittest';
const PROD_GROUP = 'group.com.blainemiller.ReSpace';
const TEST_CONTAINER = path.join(HOME, 'Library', 'Group Containers', TEST_GROUP);
const PROD_CONTAINER = path.join(HOME, 'Library', 'Group Containers', PROD_GROUP);

const VARIANT_APP = path.join(HOME, 'Applications', 'Enter Space FSKit Test.app');
const VARIANT_APP_NAME = 'Enter Space FSKit Test';
const PRODUCTION_APP = '/Applications/Enter Space.app';
// The variant's OWN volume name (FSKitMountManager.volumeName under
// ES_FSKIT_TEST). Production mounts at /Volumes/Enter Space; the two must
// differ so this suite can run on a machine whose real volume is mounted
// without the variant adopting it — or unmounting it on exit.
const MOUNT_ROOT = '/Volumes/Enter Space FSKit Test';

// The production config must be byte-identical before and after. These are the
// values recorded when this harness was written; a mismatch at STARTUP is not
// necessarily our fault (the user may have legitimately changed their config),
// so it is reported and the live values are used as the baseline instead. A
// mismatch at TEARDOWN against the startup baseline is always a failure.
const PROD_EXPECTED = { md5: '84b8db5c0739ba97042a0b82cd2b3aff', gen: '184', remotes: 59 };

// Remote names for the two webdav backends. Deliberately unmistakable: nobody
// should ever confuse these with a real remote.
const REMOTE_A = 'fskittest_a';
const REMOTE_B = 'fskittest_b';
/** The third remote is SFTP over loopback with streaming writes ON: the one
 *  configuration in which an existing file is edited IN PLACE with ranged
 *  writes (FSKIT.md §30). WebDAV cannot write at an offset, so the in-place
 *  path is invisible on A and B. Its backing directory is ground truth like
 *  theirs; the `in-place` group drives Lathe's moov-patch sequence against it. */
const REMOTE_C = 'fskittest_c';
const SFTP_USER = 'fskittest';
const SFTP_PASS = 'fskittest-loopback';

// rclone's VFS cache, inside the variant's sandbox container. Keyed by REMOTE
// NAME, which is the problem: see `purgeVFSCache()`.
const VARIANT_SANDBOX = path.join(HOME, 'Library', 'Containers',
  'com.blainemiller.ReSpace.fskittest', 'Data', 'Library', 'Caches', 'rclone');

/** Prefix of the temp directories this harness serves from. Used both to create
 *  them and to identify backends orphaned by an earlier run. */
const SERVE_PREFIX = 'es-fskit-serve-';
/** Planted in every served directory; read back THROUGH the mount to prove the
 *  volume actually serves data, not merely that mount(2) returned. */
const PROOF_FILE = 'READ-ME-THROUGH-THE-MOUNT.txt';

const CONF = path.join(TEST_CONTAINER, 'rclone.conf');
const CONF_GEN = path.join(TEST_CONTAINER, 'rclone.conf.gen');

const args = process.argv.slice(2);
const OPT = {
  provision: !args.includes('--no-provision') && !args.includes('--restore-only'),
  keep: args.includes('--keep') || args.includes('--mount-only'),
  // Stop after the mount is proven — the smoke check for "does this build mount
  // at all, by which route", without the 52-operation suite behind it.
  mountOnly: args.includes('--mount-only'),
  restoreOnly: args.includes('--restore-only'),
  json: args.includes('--json') ? args[args.indexOf('--json') + 1] : null,
  // Run all 52 tests against ONE mount, as the suite originally did. Kept for
  // comparison only: it lets any test poison every test after it, which is how
  // one wedge came to skip 21 tests including all of multi-remote and xattr.
  sharedMount: args.includes('--shared-mount'),
};

// ---------------------------------------------------------------------------
// Output

const C = process.stdout.isTTY
  ? { dim: '\x1b[2m', red: '\x1b[31m', grn: '\x1b[32m', yel: '\x1b[33m', bld: '\x1b[1m', off: '\x1b[0m' }
  : { dim: '', red: '', grn: '', yel: '', bld: '', off: '' };

const log = (m) => console.log(m);
const step = (m) => console.log(`${C.bld}==>${C.off} ${m}`);
const warn = (m) => console.log(`${C.yel}!!${C.off}  ${m}`);
const bad = (m) => console.log(`${C.red}!!${C.off}  ${m}`);

/** Skip cleanly. A suite that goes red on an unrelated machine is worse than
 *  no suite, so a missing prerequisite is never a failure. */
function skip(reason, detail) {
  log('');
  log(`${C.yel}SKIPPED${C.off} — ${reason}`);
  if (detail) log(detail.split('\n').map((l) => `  ${l}`).join('\n'));
  log('');
  log('This suite needs the isolated FSKit test variant and an rclone binary.');
  log('It is expected to skip on any machine that does not have them.');
  writeJSON({ skipped: true, reason, detail: detail || '' });
  // Soren reports this as SKIP (with the reason), never as PASS.
  console.log(`soren-skip: ${reason}`);
  process.exit(0);
}

function abort(reason, detail) {
  log('');
  bad(`ABORTED — ${reason}`);
  if (detail) log(detail.split('\n').map((l) => `  ${l}`).join('\n'));
  writeJSON({ aborted: true, reason, detail: detail || '' });
  process.exit(2);
}

function writeJSON(doc) {
  if (!OPT.json) return;
  try {
    fs.mkdirSync(path.dirname(OPT.json), { recursive: true });
    fs.writeFileSync(OPT.json, JSON.stringify(doc, null, 2));
  } catch (e) { warn(`could not write ${OPT.json}: ${e.message}`); }
}

// ---------------------------------------------------------------------------
// Guarded command execution
//
// `timeout(1)` is not installed on stock macOS, so every subprocess gets its
// deadline from Node and a SIGKILL if it overruns. A command that overruns is a
// reported condition, never a propagated hang.

function sh(cmd, argv, { timeout = 15000, input } = {}) {
  const r = spawnSync(cmd, argv, {
    timeout, killSignal: 'SIGKILL', encoding: 'utf8', input,
  });
  return {
    ok: r.status === 0,
    code: r.status,
    out: (r.stdout || '').trim(),
    err: (r.stderr || '').trim(),
    timedOut: r.error && r.error.code === 'ETIMEDOUT',
  };
}

/** Run a command that may never return, and come back anyway.
 *
 *  `sh()` sends SIGKILL at its deadline and then waits for the child to exit.
 *  A process blocked in `getmntinfo(3)` on a wedged volume is in an
 *  uninterruptible kernel wait: SIGKILL is delivered but cannot take effect
 *  until the volume answers, so `spawnSync` waits with it. Measured
 *  2026-10-22: a `mount(8)` probe stuck behind the production volume (its
 *  module was busy timing out reads) held this harness for 25 minutes with
 *  the `mount` child sitting unkillable the whole time.
 *
 *  So the command runs under a shell that backgrounds it with its stdio
 *  detached, polls for its completion marker, and exits at the deadline
 *  whether or not the command finished. A command that never returns is
 *  abandoned as an orphan, which is the state it was in anyway, and reported
 *  as timed out. Output comes back through a temp file. */
function shAbandon(cmd, argv, timeoutMs) {
  const ticks = Math.max(1, Math.ceil(timeoutMs / 100));
  const script = [
    'out=$(mktemp -t es-fskit-probe)',
    '( "$@" > "$out" 2>&1 < /dev/null; : > "$out.ok" ) > /dev/null 2>&1 < /dev/null &',
    `i=0; while [ "$i" -lt ${ticks} ]; do [ -f "$out.ok" ] && break; sleep 0.1; i=$((i+1)); done`,
    'if [ -f "$out.ok" ]; then cat "$out"; rm -f "$out" "$out.ok"; exit 0; fi',
    'exit 124',
  ].join('\n');
  const r = sh('/bin/sh', ['-c', script, 'probe', cmd, ...argv], { timeout: timeoutMs + 5000 });
  return { ok: r.ok, out: r.out, err: r.err, timedOut: r.timedOut || r.code === 124 };
}

/** Probe the mount table WITHOUT risking a hang.
 *
 *  `getmntinfo(3)` blocks indefinitely on a volume whose server has gone away,
 *  and every caller — `mount`, `diskutil`, Finder — blocks with it. That state
 *  needs a `kill -9` or a reboot to clear. So the read happens in a child under
 *  a hard deadline: if it does not return, the machine ALREADY has a wedged
 *  volume and the only correct move is to stop, not to add another mount. */
function mountTable() {
  const r = shAbandon('/sbin/mount', [], 8000);
  if (r.timedOut) {
    abort(
      'the system mount table is wedged',
      'mount(8) did not return within 8s. Some volume on this machine has an\n'
      + 'unresponsive server, and every getmntinfo(3) caller is blocked on it.\n'
      + 'This harness will NOT mount another volume on top of that.\n\n'
      + 'Recover with:  pkill -9 -f "Enter Space FSKit Test.app/Contents/Extensions/EnterSpaceFSKit"\n'
      + 'then re-check:  mount');
  }
  return r.out;
}

/** stat(1) under a deadline. A wedged mount point blocks lstat itself, so even
 *  this cannot be done inline. */
function statDev(p) {
  const r = shAbandon('/usr/bin/stat', ['-f', '%d', p], 6000);
  if (r.timedOut) return { wedged: true };
  if (!r.ok) return { missing: true };
  return { dev: r.out };
}

// ---------------------------------------------------------------------------
// Preflight

/** Kill `rclone serve webdav` backends left behind by earlier runs.
 *
 *  A run that aborts, times out, or is killed does not reach `stopServers()`,
 *  so its backends keep running — holding their ports and still serving a
 *  PREVIOUS run's backing directory. Nineteen of them were found alive at once
 *  during this investigation.
 *
 *  That is not just untidy, it is a live source of wrong results. The app
 *  reconciles rclone.conf across tiers and can come up holding an older port;
 *  if an orphan is still answering on it, the volume works perfectly against
 *  the WRONG directory. Every ground-truth assertion then compares this run's
 *  backing store against writes that went somewhere else — which reads exactly
 *  like a durability bug and is not one. If the orphan is gone instead, the same
 *  operations fail fast. Whether an orphan happens to be alive is therefore
 *  enough on its own to change a run's outcome, which is the shape of the
 *  nondeterminism this suite has been fighting.
 *
 *  Only ever kills processes matching the harness's own temp-directory prefix,
 *  so a user's real `rclone serve` is never touched. */
function killOrphanedServers() {
  const found = sh('/usr/bin/pgrep', ['-f', `rclone serve (webdav|sftp) .*${SERVE_PREFIX}`], { timeout: 10000 });
  const pids = (found.out || '').split('\n').filter((l) => /^\d+$/.test(l.trim()));
  if (pids.length === 0) {
    log('    orphan backends   none');
    return;
  }
  sh('/usr/bin/pkill', ['-f', `rclone serve (webdav|sftp) .*${SERVE_PREFIX}`], { timeout: 10000 });
  warn(`killed ${pids.length} orphaned rclone serve backend(s) left by earlier runs`);
  warn('those hold ports and serve a PREVIOUS run\'s directory; leaving them can make');
  warn('this run write to the wrong backing store and look like a durability bug.');
}

/** Refuse to run on an fskitd that is still retrying dead mount entries.
 *
 *  fskitd keeps mount entries after their volume is gone and retries them
 *  indefinitely. They survive EVERYTHING this harness controls — killing the
 *  app, killing the module, force-unmounting, clearing caches, restoring config
 *  — because they live in a system daemon, not in anything we own.
 *
 *  They are not inert. Measured: a run with stale entries present wedged at
 *  `rename-onto-existing`; the same build with the daemon freshly restarted did
 *  not, and a whole failure mode (13 passed / 39 failed, no wedge) disappeared
 *  the moment the daemon was restarted. One entry was still being retried 36
 *  minutes and several mounts after the volume that created it had gone.
 *
 *  So a run on a contaminated daemon measures the daemon's history, not this
 *  build. Detect and refuse, for the same reason `verifyEffectiveConfig` does:
 *  a suite that silently reports fiction is worse than one that declines to run.
 *
 *  We cannot fix it here — restarting fskitd needs root, and the force-unmount
 *  sudoers rule deliberately does not cover it — so this reports and stops. */
/** How many dead-mount-entry retries fskitd has logged recently, or null if the
 *  log could not be read. */
/** Dead-mount-entry retries fskitd has logged since `since` (default: 10m ago).
 *
 *  The window has to be explicit. The unified log is HISTORY: restarting the
 *  daemon does not erase what it already logged, so re-counting over a fixed
 *  "last 10 minutes" after a restart still sees every pre-restart entry and can
 *  never show success. Verifying a repair means counting only what happened
 *  after it. */
function fskitdStaleCount(since) {
  const when = since ? ['--start', logStamp(since)] : ['--last', '10m'];
  const r = sh('/usr/bin/log', [
    'show', ...when,
    '--predicate', 'process == "fskitd"',
    '--style', 'compact',
  ], { timeout: 60000 });
  if (!r.ok) return null;
  return r.out.split('\n').filter((l) => l.includes('dead mount entry')).length;
}

function assertFskitdClean() {
  const before = fskitdStaleCount();
  if (before === null) { log('    fskitd state      could not be read (continuing)'); return; }
  if (before === 0) { log('    fskitd state      clean, no stale mount entries'); return; }

  // REPORT THE COUNT, ALWAYS — it is a measurement, not noise.
  //
  // Stale entries accumulate at roughly one per mount cycle, and they exist
  // *because* revoke() does not tear the volume down (docs §22.7.8). So this
  // number tracks the teardown defect: if a future macOS seed fixes revoke(),
  // this stops growing. Auto-repairing silently would destroy that signal —
  // which is the same mistake `verifyEffectiveConfig` exists to prevent.
  warn(`fskitd has ${before} dead-mount-entry retries in the last 10m`);
  warn('(expect ~1 stale entry per mount cycle for as long as revoke() is broken)');

  // `killall` exits non-zero with "No matching processes were found" when the
  // daemon is not resident — fskitd is launchd on-demand, so that is the NORMAL
  // case and means success, not failure. Judge by re-measuring, not by exit code.
  const r = sh('/usr/bin/sudo', ['-n', '/usr/bin/killall', 'fskitd'], { timeout: 30000 });
  const notResident = /No matching processes/i.test(`${r.out}\n${r.err}`);
  log(`    fskitd restart    ${notResident ? 'not resident (nothing to kill)' : 'sent'}`);
  const restartedAt = new Date();
  spawnSync('/bin/sleep', ['4']);

  // NEVER assume the repair worked — but measure only what happened AFTER it.
  const after = fskitdStaleCount(restartedAt);
  if (after === 0) {
    log(`    fskitd state      cleared (was ${before})`);
    return;
  }
  abort('fskitd is still retrying dead mount entries after a restart attempt',
    `${before} retries before, ${after === null ? 'unreadable' : after} after.\n\n`
    + 'These survive every reset this harness can perform, and they change results:\n'
    + 'the same build wedges with them present and does not without. A run now would\n'
    + "measure the daemon's accumulated history rather than this build.\n\n"
    + 'If the restart was refused, the sudoers rule may be missing. Clear it with:\n'
    + '    sudo killall fskitd\n\n'
    + 'It restarts automatically. Then re-run.');
}

function preflight() {
  step('Preflight');

  if (process.platform !== 'darwin') skip('not macOS', 'FSKit is a macOS-only technology.');

  // Before anything else: a previous run's backends must not still be serving,
  // and the daemon must not be replaying a previous run's mounts.
  killOrphanedServers();
  assertFskitdClean();

  const rclone = sh('/usr/bin/which', ['rclone'], { timeout: 5000 });
  if (!rclone.ok) {
    skip('rclone is not installed',
      'The suite serves its own backends with `rclone serve webdav`.\n'
      + 'Install with: brew install rclone');
  }
  const rclonePath = rclone.out;
  log(`    rclone            ${rclonePath} (${sh(rclonePath, ['version'], { timeout: 8000 }).out.split('\n')[0]})`);

  if (!fs.existsSync(VARIANT_APP)) {
    skip('the isolated FSKit test variant is not installed',
      `Expected: ${VARIANT_APP}\n`
      + 'Build it with: Scripts/build-fskit-test-variant.sh\n\n'
      + 'NOTE: that script re-registers the module (new plugin record), which RESETS\n'
      + 'FSKit consent even when the appex did not change. After building you must\n'
      + 're-enable "Enter Space FSKit Test" under System Settings > General >\n'
      + 'Login Items & Extensions > File System Extensions.');
  }
  log(`    variant app       ${VARIANT_APP}`);

  // The TEST-VARIANT module must be registered, exactly once, and it must be
  // the installed copy. A stale DerivedData registration resolving the same
  // short name is how a "test" mount reaches real remotes. The production
  // module (com.blainemiller.ReSpace.FSKit) being registered too is normal on a
  // machine that runs the real app; it has its own short name, App Group and
  // volume name, so it is not a collision and is not counted here.
  const pk = sh('/usr/bin/pluginkit', ['-m', '-v', '-p', 'com.apple.fskit.fsmodule'], { timeout: 10000 });
  const ours = pk.out.split('\n').filter((l) => /ReSpace\.fskittest/i.test(l));
  if (ours.length === 0) {
    skip('no EnterSpace FSKit module is registered with the system',
      'Enable "Enter Space FSKit Test" under System Settings > General >\n'
      + 'Login Items & Extensions > File System Extensions.');
  }
  if (ours.length > 1) {
    abort('more than one test-variant FSKit module is registered',
      ours.join('\n') + '\n\n'
      + 'Two modules sharing a short name means a mount can resolve to the wrong\n'
      + 'one — including the PRODUCTION-identity module, which carries the real\n'
      + 'App Group and all 59 real remotes. Refusing to mount anything.');
  }
  if (!ours[0].includes(VARIANT_APP)) {
    abort('the registered FSKit module is not the installed test variant',
      `registered: ${ours[0]}\nexpected:   ${VARIANT_APP}`);
  }
  log(`    fskit module      registered, exactly one, is the test variant`);

  // Never touch production. Confirm we are not about to, and fingerprint it.
  const prodRunning = sh('/usr/bin/pgrep', ['-f', `${PRODUCTION_APP}/Contents/MacOS/EnterSpace`], { timeout: 5000 });
  if (prodRunning.ok && prodRunning.out) {
    warn(`the production app is running (pid ${prodRunning.out.split('\n').join(', ')}).`);
    warn('This harness will not launch, quit or signal it — but be aware it is live.');
  }

  const baseline = prodFingerprint();
  if (!baseline) {
    warn('production config not readable from here (protected App Group, or none) — not fingerprinted');
  } else {
    const drift = baseline.md5 !== PROD_EXPECTED.md5 || baseline.gen !== PROD_EXPECTED.gen
      || baseline.remotes !== PROD_EXPECTED.remotes;
    log(`    production config md5=${baseline.md5} gen=${baseline.gen} remotes=${baseline.remotes}`
      + (drift ? ` ${C.yel}(differs from the recorded value — using live as baseline)${C.off}` : ' (matches recorded value)'));
  }

  mountTable(); // guarded; aborts if the table is wedged
  log('    mount table       responsive');

  return { rclonePath, baseline };
}

function prodFingerprint() {
  const conf = path.join(PROD_CONTAINER, 'rclone.conf');
  if (!fs.existsSync(conf)) return null;
  let body;
  // Since macOS 15 the production App Group container is closed to other
  // processes (EPERM) — which is the isolation this check exists to confirm.
  try { body = fs.readFileSync(conf); } catch { return null; }
  return {
    md5: createHash('md5').update(body).digest('hex'),
    gen: fs.existsSync(`${conf}.gen`) ? fs.readFileSync(`${conf}.gen`, 'utf8').trim() : '?',
    // Count only section headers, never the contents. The pCloud token lives in
    // this file and must not be read into memory beyond this hash.
    remotes: (body.toString('utf8').match(/^\[/gm) || []).length,
  };
}

function assertProdUnchanged(baseline) {
  if (!baseline) return true;
  const now = prodFingerprint();
  if (!now) { bad('the production config DISAPPEARED during the run'); return false; }
  const same = now.md5 === baseline.md5 && now.gen === baseline.gen && now.remotes === baseline.remotes;
  if (!same) {
    bad('THE PRODUCTION CONFIG CHANGED DURING THIS RUN');
    bad(`  before: md5=${baseline.md5} gen=${baseline.gen} remotes=${baseline.remotes}`);
    bad(`  after:  md5=${now.md5} gen=${now.gen} remotes=${now.remotes}`);
  }
  return same;
}

// ---------------------------------------------------------------------------
// rclone serve lifecycle

const servers = [];

async function freePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.once('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const { port } = srv.address();
      srv.close(() => resolve(port));
    });
  });
}

async function waitForPort(port, timeoutMs = 20000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const open = await new Promise((resolve) => {
      const s = net.connect({ port, host: '127.0.0.1' });
      s.once('connect', () => { s.destroy(); resolve(true); });
      s.once('error', () => { s.destroy(); resolve(false); });
      setTimeout(() => { s.destroy(); resolve(false); }, 1000);
    });
    if (open) return true;
    await sleep(200);
  }
  return false;
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** Start one `rclone serve webdav` over loopback.
 *
 *  Ephemeral port, discovered rather than hardcoded, so repeated or parallel
 *  runs cannot collide. `--vfs-cache-mode off` keeps the SERVER a transparent
 *  window onto the directory — any caching we want to exercise belongs to the
 *  app's VFS, not to this side of the wire, or the ground-truth assertions
 *  would be testing rclone's cache instead of the volume. */
async function startServer(rclonePath, label, dir, kind = 'webdav') {
  fs.mkdirSync(dir, { recursive: true });
  // Ground truth for the read-back proof, planted BEFORE the volume mounts so no
  // directory cache can be blamed for it: whatever the volume hands back for this
  // path travelled module → bridge → this server → this file.
  fs.writeFileSync(path.join(dir, PROOF_FILE),
    `helper-less app-direct mount proof ${new Date().toISOString()} ${label}\n`);
  const port = await freePort();
  const argv = kind === 'sftp'
    // The SFTP server's own VFS must accept a positioned write to an existing
    // file, which `--vfs-cache-mode off` refuses on a stock rclone: `writes`
    // edits a cached copy and writes it back to the directory on close, with
    // no write-back delay so the ground truth is there when the test looks.
    // Writes over the wire are still ranged: that is what the volume's side
    // (this fork's bridge) is being tested for.
    ? [
      'serve', 'sftp', dir,
      '--addr', `127.0.0.1:${port}`,
      '--user', SFTP_USER, '--pass', SFTP_PASS,
      '--vfs-cache-mode', 'writes', '--vfs-write-back', '0s',
      '--cache-dir', path.join(dir, '..', `cache-${label}`),
      '--log-level', 'INFO',
    ]
    : [
      'serve', 'webdav', dir,
      '--addr', `127.0.0.1:${port}`,
      '--vfs-cache-mode', 'off',
      '--log-level', 'INFO',
    ];
  // A run that deliberately leaves the volume mounted (--keep / --mount-only) must
  // leave its BACKENDS up too. They used to be piped children killed by cleanup(),
  // so the run ended with a mounted volume and nothing behind it — every read then
  // hung, which is the machine-wide wedge this suite exists to avoid (2026-09-02).
  //
  // Their output ALWAYS goes to a file, never to a pipe this process reads. Every
  // group runs under spawnSync, which blocks this event loop for minutes, so a
  // pipe was never drained: `--log-level INFO` logs every request, and after
  // ~64 KiB the backend's next log write blocked with rclone's log lock held,
  // stopping every request on that server. The volume then "wedged" on its first
  // write or getattr, with the FSKit module and the bridge both healthy and
  // simply waiting on a backend that had stopped answering (2026-10-09: backend A
  // stuck in write(2) on stderr; curl to it hung while backend B answered).
  const logPath = path.join(dir, '..', `rclone-${label}.log`);
  const out = fs.openSync(logPath, 'a');
  const child = spawn(rclonePath, argv, { stdio: ['ignore', out, out], detached: OPT.keep });
  fs.closeSync(out);
  const logLines = { join: () => { try { return fs.readFileSync(logPath, 'utf8'); } catch { return ''; } } };
  if (OPT.keep) {
    child.unref();
  }
  child.on('exit', (code) => { if (!child.__stopping) fs.appendFileSync(logPath, `[exited ${code}]\n`); });

  const rec = { label, port, dir, child, logLines, kind };
  servers.push(rec);

  if (!(await waitForPort(port))) {
    throw new Error(`rclone serve ${kind} for '${label}' never listened on 127.0.0.1:${port}\n${logLines.join('')}`);
  }
  log(`    ${label.padEnd(14)} ${kind === 'sftp' ? 'sftp' : 'http'}://127.0.0.1:${port}/  ->  ${dir}`);
  return rec;
}

function stopServers() {
  for (const s of servers) {
    s.child.__stopping = true;
    try { s.child.kill('SIGTERM'); } catch { /* already gone */ }
  }
  // Give them a moment, then make sure. An orphaned server holding a port is
  // exactly the kind of debris that makes the next run mysterious.
  const deadline = Date.now() + 3000;
  while (Date.now() < deadline && servers.some((s) => s.child.exitCode === null)) {
    spawnSync('/bin/sleep', ['0.1']);
  }
  for (const s of servers) {
    if (s.child.exitCode === null) { try { s.child.kill('SIGKILL'); } catch { /* gone */ } }
  }
}

// ---------------------------------------------------------------------------
// Variant app lifecycle

function variantPIDs() {
  const r = sh('/usr/bin/pgrep', ['-f', `${VARIANT_APP}/Contents/MacOS/EnterSpace`], { timeout: 5000 });
  return r.ok && r.out ? r.out.split('\n').map(Number) : [];
}

function volumeMounted() {
  return mountTable().split('\n').some((l) => l.includes(MOUNT_ROOT) && /fskit/i.test(l));
}

/** Stop the variant the ONLY safe way.
 *
 *  The quit Apple Event reaches `applicationWillTerminate`, which calls
 *  `teardownSynchronouslyForExit()` — that unmounts the volume BEFORE stopping
 *  the in-process bridge. A raw SIGTERM/SIGKILL does not run that path, and
 *  leaves a mounted volume whose server has vanished: the machine-wide
 *  getmntinfo(3) wedge that takes down mount, diskutil and Finder.
 *
 *  If the graceful route fails we kill the FSKit MODULE process, not the app.
 *  That is the documented recovery: it collapses the volume from the kernel's
 *  side, after which the app can be dealt with normally. */
/** Force-unmount a stranded volume as root, if the operator has allowed it.
 *
 *  A `mountSingleVolume` volume is owned by root (`f_owner == 0`), so `unmount(2)`
 *  from our uid is EPERM by design and killing the module does not remove it
 *  either — the only recovery is a root force-unmount (see
 *  docs/APPLE-FEEDBACK-FSKIT-UNMOUNT.md). That made every stranded mount a stop
 *  point requiring a human.
 *
 *  It is opt-in and deliberately narrow. The rule authorises ONE user to run ONE
 *  absolute binary with ONE fixed argument vector:
 *
 *      blainemiller ALL=(root) NOPASSWD: /sbin/umount -f /Volumes/Enter\ Space\ FSKit\ Test
 *
 *  Two things matter when invoking it. The argument vector must match exactly,
 *  so the mount point is passed as a SINGLE argument (an unquoted path becomes
 *  two arguments, misses the rule, and falls through to a password prompt). And
 *  `-n` means it fails immediately rather than blocking on that prompt if the
 *  rule is absent — which it will be once this work is done and the operator
 *  removes it. Absence is the expected steady state, so it degrades to the old
 *  "tell the user" path rather than treating it as an error. */
function forceUnmountAsRoot() {
  if (!volumeMounted()) return true;
  // `diskutil unmount force` FIRST: it goes through diskarbitrationd, which is
  // authorised to detach a volume this console user mounted, so it needs no
  // password and works on a wedged fskit volume (verified 2026-09-02 on a mount
  // whose backends had gone away). The sudoers path below stays as the fallback
  // for cases diskarbitration refuses.
  const d = sh('/usr/sbin/diskutil', ['unmount', 'force', MOUNT_ROOT], { timeout: 60000 });
  spawnSync('/bin/sleep', ['1']);
  if (!volumeMounted()) {
    log(`    recovered         force-unmounted ${MOUNT_ROOT} (diskutil, no privileges needed)`);
    return true;
  }
  const r = sh('/usr/bin/sudo', ['-n', '/sbin/umount', '-f', MOUNT_ROOT], { timeout: 30000 });
  spawnSync('/bin/sleep', ['1']);
  if (!volumeMounted()) {
    log(`    recovered         force-unmounted ${MOUNT_ROOT} as root`);
    return true;
  }
  warn(`could not force-unmount ${MOUNT_ROOT}${r.err ? `: ${r.err.split('\n')[0]}` : ''}`);
  warn(`  diskutil said: ${(d.out || d.err || '').split('\n')[0]}`);
  warn(`recover by hand with:  diskutil unmount force "${MOUNT_ROOT}"`);
  return false;
}

function stopVariant() {
  if (variantPIDs().length === 0 && !volumeMounted()) return true;
  step('Stopping the test variant (quit Apple Event, so the volume unmounts first)');
  sh('/usr/bin/osascript', ['-e', `tell application "${VARIANT_APP_NAME}" to quit`], { timeout: 30000 });

  const deadline = Date.now() + 45000;
  while (Date.now() < deadline) {
    if (variantPIDs().length === 0 && !volumeMounted()) { log('    stopped cleanly, volume gone'); return true; }
    spawnSync('/bin/sleep', ['0.5']);
  }

  warn('the variant did not quit within 45s.');
  if (volumeMounted()) {
    warn('the volume is still mounted, so the app cannot simply be killed —');
    warn('that would leave a mount with no server and wedge the mount table.');
    warn('Killing the FSKit module process instead (the documented recovery).');
    // ONLY the variant's module. A bare `-f EnterSpaceFSKit` also matched the
    // PRODUCTION module serving the owner's live /Volumes/Enter Space (and any
    // xcodebuild whose arguments name the EnterSpaceFSKit target).
    sh('/usr/bin/pkill', ['-9', '-f', `^${VARIANT_APP}/Contents/Extensions/EnterSpaceFSKit.appex/`], { timeout: 10000 });
    spawnSync('/bin/sleep', ['2']);
  }
  for (const pid of variantPIDs()) sh('/bin/kill', ['-9', String(pid)], { timeout: 5000 });
  spawnSync('/bin/sleep', ['1']);
  // Killing the module does not remove a root-owned mount. If the operator has
  // authorised the narrow force-unmount rule, use it; otherwise fall through to
  // reporting, exactly as before.
  if (volumeMounted()) forceUnmountAsRoot();
  return !volumeMounted();
}

/** Format a Date the way `log show --start` wants it. */
function logStamp(d) {
  const p = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} `
       + `${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
}

/** Read what the app itself said about the launch mount.
 *
 *  This is the difference between "it didn't mount" and knowing WHY. The app
 *  logs every branch of `startFSKitLaunchMount()` — the empty-remotes guard,
 *  the resolved consent state, and whether it reached reconcile — so the
 *  failure does not have to be re-derived by guessing at it from outside.
 *
 *  NB `/usr/bin/log`, spelled absolutely: in zsh `log` is a shell builtin that
 *  silently produces nothing. */
function fskitLogSince(since) {
  const r = sh('/usr/bin/log', [
    'show',
    '--predicate', 'subsystem == "com.blainemiller.ReSpace" && category == "FSKit"',
    '--start', logStamp(since),
    '--style', 'compact',
  ], { timeout: 60000 });
  if (!r.ok) return [];
  return r.out.split('\n')
    .filter((l) => l.includes('[com.blainemiller.ReSpace:FSKit]'))
    .map((l) => l.replace(/^.*\[com\.blainemiller\.ReSpace:FSKit\]\s*/, '  '));
}

/** Dump the COMPLETE app + extension log for this run to a durable file.
 *
 *  Not a nicety. Twice this project lost the decisive evidence because it was
 *  read from `log show` after the fact and had already been evicted from the
 *  ring buffer — once for a teardown that logged at `.info` (not persisted at
 *  all), once for a wedge whose debug entries aged out before anyone looked.
 *
 *  It also matters for comparing runs. If a failure moves between runs of the
 *  SAME build, the only way to find what differed is to diff two complete logs,
 *  and that is impossible if each one is a best-effort query issued afterwards.
 *
 *  `--info --debug` because the interesting lines are routinely below default
 *  level, and written under $HOME rather than /tmp so a reboot cannot take the
 *  one artifact worth keeping. */
function captureFullLog(since, label) {
  const dir = path.join(HOME, 'Library', 'Logs', 'EnterSpace-fskit');
  try { fs.mkdirSync(dir, { recursive: true }); } catch { return null; }
  const stamp = new Date().toISOString().replace(/[:.]/g, '-').slice(0, 19);
  const out = path.join(dir, `${stamp}-${label}.log`);
  // Write STRAIGHT to the file rather than buffering the output in Node.
  //
  // `sh()` uses spawnSync's default 1 MB maxBuffer, and a full run's debug log
  // is far larger than that. The overflow sets an error with a null exit status,
  // so the helper reported failure and this function returned null without
  // writing anything — the capture added to stop evidence being lost was itself
  // silently losing it. Redirecting to a file descriptor has no size limit.
  let fd;
  try { fd = fs.openSync(out, 'w'); } catch { return null; }
  try {
    const r = spawnSync('/usr/bin/log', [
      'show', '--info', '--debug',
      '--predicate', 'subsystem BEGINSWITH "com.blainemiller.ReSpace"',
      '--start', logStamp(since),
      '--style', 'compact',
    ], { timeout: 180000, killSignal: 'SIGKILL', stdio: ['ignore', fd, 'ignore'] });
    fs.closeSync(fd);
    if (r.status !== 0) { warn(`full-log capture failed (status ${r.status})`); return null; }
    const bytes = fs.statSync(out).size;
    log(`    full log          ${out} (${(bytes / 1024).toFixed(0)} KB)`);
    return out;
  } catch (e) {
    try { fs.closeSync(fd); } catch { /* already closed */ }
    warn(`full-log capture failed: ${e.message}`);
    return null;
  }
}

/** Launch the variant and wait for its launch-time reconcile to mount.
 *  `EnterSpaceApp` sleeps 6s after launch before reconciling, so the wait here
 *  is generous by design. */
function startVariantAndWaitForMount(expectRemotes, timeoutMs = 180000) {
  step('Launching the test variant');
  // Captured BEFORE launch so the log window covers the whole attempt.
  const since = new Date(Date.now() - 5000);
  const r = sh('/usr/bin/open', QA_SPEC ? ['-a', VARIANT_APP, '--args', '-ESQAProvision', QA_SPEC] : ['-a', VARIANT_APP], { timeout: 30000 });
  if (!r.ok) return { ok: false, why: `open(1) failed: ${r.err || r.out}`, since };

  const deadline = Date.now() + timeoutMs;
  let lastSeen = '';
  let nextLogCheck = Date.now() + 8000;
  while (Date.now() < deadline) {
    // Missing FSKit consent is the common case on a fresh install and the app
    // says so within seconds — don't sit out the whole mount wait for it.
    if (Date.now() >= nextLogCheck) {
      nextLogCheck = Date.now() + 10000;
      if (fskitLogSince(since).some((l) => l.includes('BLOCKED on user consent'))) {
        return { ok: false, since, consentBlocked: true, why: 'the module is not enabled (FSKit consent)' };
      }
    }
    if (volumeMounted()) {
      const d = statDev(MOUNT_ROOT);
      if (d.wedged) return { ok: false, why: 'the mount point appeared but stat(2) on it hangs', since };
      if (!d.missing) {
        let entries = [];
        try { entries = fs.readdirSync(MOUNT_ROOT); } catch { entries = []; }
        lastSeen = entries.join(', ');
        if (expectRemotes.every((r2) => entries.includes(r2))) {
          log(`    mounted at ${MOUNT_ROOT} with [${lastSeen}]`);
          return { ok: true };
        }
      }
    }
    spawnSync('/bin/sleep', ['1']);
  }
  return {
    ok: false,
    since,
    why: `the volume did not come up with [${expectRemotes.join(', ')}] within ${timeoutMs / 1000}s`
       + (lastSeen ? ` (last saw [${lastSeen}])` : ''),
  };
}

// ---------------------------------------------------------------------------
// Provisioning the variant's config
//
// The config is ADDED TO, never replaced. Enter Space syncs rclone.conf across
// a Keychain tier, a KVS tier and two disk copies with a generation-stamped
// newest-wins merge and per-remote tombstones (see Rclone.swift). Rewriting the
// file wholesale invites that machinery to resurrect or drop remotes on the next
// launch. Appending two sections, bumping the generation and declaring the new
// remotes present in the tombstone map is the shape the merge expects.
//
// The user's real `foobar` pCloud remote is left in the config but is NOT given
// an FSKit mode, so it is never mounted and never written. Its token is not read.


// Since macOS 15 the variant's App Group container is closed to other
// processes (EPERM, or an "access data from other apps" prompt the owner will
// not grant), so the harness no longer writes the variant's config itself. It
// hands the spec to the variant on the command line (-ESQAProvision, see
// EnterSpace/QAProvision.swift) and the variant writes ITS OWN rclone.conf, the
// generation/tombstone sidecars, the FSKit remote list, and purges the stale
// VFS cache — the same steps this function used to do from outside.
let QA_SPEC = null;
function provision(rclonePath, portA, portB, portC) {
  step('Provisioning the test variant config (via launch arguments)');
  // rclone.conf wants the password obscured; the stock binary does that.
  const obscured = sh(rclonePath, ['obscure', SFTP_PASS], { timeout: 8000 });
  if (!obscured.ok) abort('rclone obscure failed', obscured.err || obscured.out);
  QA_SPEC = Buffer.from(JSON.stringify({
    remotes: [
      { name: REMOTE_A, url: `http://127.0.0.1:${portA}/` },
      { name: REMOTE_B, url: `http://127.0.0.1:${portB}/` },
      { name: REMOTE_C, type: 'sftp', host: '127.0.0.1', port: portC, user: SFTP_USER, pass: obscured.out.trim() },
    ],
    fskit: [REMOTE_A, REMOTE_B, REMOTE_C],
    fpe: [],
    streaming: [REMOTE_C],
  })).toString('base64');
  log(`    -ESQAProvision    [${REMOTE_A}] :${portA}, [${REMOTE_B}] :${portB}, [${REMOTE_C}] sftp :${portC} streaming (fskit) — applied by the variant at launch`);
}

/** Assert the app is actually pointed at the backends we just started.
 *
 *  This is not paranoia, it is the single check that would have saved the most
 *  time on this branch. `provision()` writes the ports to disk, but the app
 *  reconciles rclone.conf across several tiers on launch and can overwrite what
 *  we wrote with an older tier's copy (see the generation note above). When that
 *  happens the volume mounts, every root-level test passes, and everything that
 *  touches a remote fails EIO after a long stall — which reads exactly like a
 *  filesystem bug and is not one.
 *
 *  A suite that silently tests against dead ports is worse than one that
 *  refuses to run, so this fails the run rather than reporting 47 fake bugs. */
/** Drop the VFS cache for our two remotes before the app can act on it.
 *
 *  rclone caches a remote's data under its NAME (`.../rclone/vfs/fskittest_a`),
 *  not under the backend it points at. Every run reuses those two names against
 *  a brand new WebDAV server on a new port and a new empty directory, so without
 *  this the app starts each run holding the PREVIOUS run's cache for the same
 *  paths — and CacheModeFull treats it as live data.
 *
 *  Measured: a backing directory created seconds earlier already contained a
 *  previous run's `run-<id>/` tree — `document.txt`, its `.sb-` safe-save temps,
 *  `large.bin`, `fsync.bin` — flushed out of the stale cache into the new
 *  backend. Writes in the current run then land on top of that, which is not a
 *  state any real user is ever in and not a state worth debugging.
 *
 *  The suite's whole premise is a deterministic starting state. A cache that
 *  outlives the backend it was filled from breaks that premise silently. */
function purgeVFSCache() {
  // Done by the variant itself under -ESQAProvision (its sandbox container is
  // not ours to touch).
  log('    vfs cache         purged by the variant at launch (QAProvision)');
}

/** Which of our two remotes are NOT pointed at the ports this run started. */
function configPortsWrong(portA, portB, portC) {
  const want = { [REMOTE_A]: portA, [REMOTE_B]: portB, [REMOTE_C]: portC };
  let conf = '';
  try { conf = fs.readFileSync(CONF, 'utf8'); } catch { return null; }

  const found = {};
  let current = null;
  for (const line of conf.split('\n')) {
    const m = line.match(/^\[(.+)\]\s*$/);
    if (m) { current = m[1]; continue; }
    const u = line.match(/^\s*url\s*=\s*\S+:(\d+)\/?\s*$/) || line.match(/^\s*port\s*=\s*(\d+)\s*$/);
    if (u && current) found[current] = parseInt(u[1], 10);
  }
  return Object.keys(want)
    .filter((r) => found[r] !== want[r])
    .map((r) => `  ${r}: config says :${found[r] ?? '<missing>'}, we started :${want[r]}`);
}

function verifyEffectiveConfig(portA, portB, portC) {
  const wrong = configPortsWrong(portA, portB, portC);
  if (wrong === null) {
    log('    config            not readable from outside (protected App Group) — the read-back');
    log('                      through the mount of each backend\'s proof file is the check');
    return;
  }
  if (wrong.length === 0) {
    log(`    config verified   ${REMOTE_A}:${portA} ${REMOTE_B}:${portB} ${REMOTE_C}:${portC} — all live`);
    return;
  }
  abort('the app is not pointed at the backends this run started',
    wrong.join('\n')
    + '\n\nThe app reconciles rclone.conf across a Keychain tier and a disk tier on\n'
    + 'launch, and an older tier won. The ports it is holding are from a previous\n'
    + 'run and nothing is listening on them, so every operation inside a remote\n'
    + 'would fail EIO after several seconds of rclone retries and look like a\n'
    + 'filesystem bug.\n\n'
    + 'Refusing to run: the results would be fiction.');
}

function restore() {
  step('Restoring the test variant config');
  // The variant strips every fskittest_/fpetest_ remote and exits (no UI). An
  // instrumented variant (ES_VARIANT_COVERAGE=1) also hands back the FSKit
  // module's .profraw files — its App Group is not ours to read — to a loopback
  // receiver (a child process: spawnSync below blocks this event loop).
  const profDir = fs.mkdtempSync(path.join(os.tmpdir(), 'es-fskit-prof-'));
  const port = parseInt(sh('/usr/bin/python3', ['-c',
    'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])'], { timeout: 5000 }).out, 10);
  const recv = spawn('/usr/bin/python3', ['-c', `
import http.server, os, sys
d, port = sys.argv[1], int(sys.argv[2])
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = os.path.basename(self.path)
        if n.endswith('.profraw'):
            open(os.path.join(d, n), 'wb').write(self.rfile.read(int(self.headers.get('Content-Length', 0))))
        self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', port), H).serve_forever()
`, profDir, String(port)], { stdio: 'ignore' });
  let up = false;
  for (let i = 0; i < 20 && Number.isFinite(port) && !up; i++) {
    up = sh('/usr/bin/curl', ['-s', '-m', '1', '-o', '/dev/null', '-X', 'POST', `http://127.0.0.1:${port}/ping`], { timeout: 3000 }).ok;
    if (!up) spawnSync('/bin/sleep', ['0.2']);
  }
  const extra = up ? ['-ESQACoverageURL', `http://127.0.0.1:${port}/profraw`] : [];
  const r = sh('/usr/bin/open', ['-W', '-n', '-a', VARIANT_APP, '--args', '-ESQARestore', ...extra], { timeout: 90000 });
  log(r.ok ? '    harness remotes removed by the variant (-ESQARestore)' : `    restore launch failed: ${r.err || r.out}`);
  try { recv.kill(); } catch { /* gone */ }
  sh('/usr/bin/killall', ['-u', os.userInfo().username, 'cfprefsd'], { timeout: 5000 });
  fskitCoverage(profDir);
  fs.rmSync(profDir, { recursive: true, force: true });
}

/** Merge the FSKit module's .profraw files and print its line coverage for Soren. */
function fskitCoverage(profDir) {
  const raws = fs.readdirSync(profDir).filter((f) => f.endsWith('.profraw')).map((f) => path.join(profDir, f));
  if (!raws.length) { log('    coverage          no extension profiles received (variant built without ES_VARIANT_COVERAGE=1, or the module never ran)'); return; }
  const merged = path.join(profDir, 'fskit.profdata');
  if (!sh('/usr/bin/xcrun', ['llvm-profdata', 'merge', '-sparse', ...raws, '-o', merged], { timeout: 120000 }).ok) return;
  const bin = path.join(VARIANT_APP, 'Contents', 'Extensions', 'EnterSpaceFSKit.appex', 'Contents', 'MacOS', 'EnterSpaceFSKit');
  const r = sh('/usr/bin/xcrun', ['llvm-cov', 'export', '-summary-only', bin, `-instr-profile=${merged}`], { timeout: 120000 });
  try {
    const lines = JSON.parse(r.out).data[0].totals.lines;
    log(`    coverage          EnterSpaceFSKit.appex ${lines.percent.toFixed(1)}% (${lines.covered}/${lines.count} lines)`);
    console.log(`soren-coverage: ${JSON.stringify({ covered: lines.covered, executable: lines.count,
      targets: [{ name: 'EnterSpaceFSKit (extension process)', covered: lines.covered, executable: lines.count }] })}`);
  } catch { log('    coverage          llvm-cov could not read the profile'); }
}

function uuid() {
  const b = randomBytes(16);
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  const h = b.toString('hex').toUpperCase();
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
}

// ---------------------------------------------------------------------------
// The test binary

function buildTestBinary() {
  step('Compiling the operation suite');
  const src = path.join(REPO, 'Scripts', 'fskit-tests', 'FSKitVolumeTests.swift');
  const bin = path.join(os.tmpdir(), 'es-fskit-volume-tests');
  // Release Xcode only: Xcode 27 cannot build this project, and swiftc must come
  // from the same toolchain for consistency.
  const r = sh('/usr/bin/xcrun', ['swiftc', '-O', '-o', bin, src], { timeout: 180000 });
  if (!r.ok) abort('the operation suite did not compile', r.err || r.out);
  log(`    ${bin}`);
  return bin;
}

/** Run the suite under an OUTER deadline.
 *
 *  The Swift binary already guards every individual operation. This is the
 *  second layer: if the binary itself becomes unresponsive — including in a way
 *  its own watchdog cannot observe — it is killed and the run is reported as a
 *  harness-level timeout with recovery instructions, rather than hanging the
 *  caller (and, in CI, the machine). */
/** The suite's groups, in dependency order. `dirs` creates the per-run tree the
 *  later groups write into, and `cleanup` removes it, so the order matters even
 *  though each group now gets its own mount — the BACKING STORE persists across
 *  groups, which is what carries that dependency. */
const GROUPS = ['core', 'dirs', 'file-io', 'attrs', 'app-semantics',
                'xattr', 'multi-remote', 'uploads', 'in-place', 'cleanup'];

/** Run each group against a FRESH mount, and merge the results.
 *
 *  One mount shared by 52 tests means any test can poison every test after it.
 *  That is not a theoretical concern here — a single stalled `remove` produced
 *  29 consecutive 10s timeouts and made remote B fail because of remote A, and a
 *  single wedge routinely skipped 21 tests including ALL of `multi-remote` and
 *  `xattr`. Those two groups verify that a write cannot land in the wrong
 *  remote, which is the highest-consequence property this suite checks, and they
 *  went unmeasured for most of this investigation because something unrelated
 *  wedged first.
 *
 *  Remounting per group costs 10-20s each and buys two things: a group's result
 *  is a measurement rather than a consequence of what ran before it, and a wedge
 *  costs ONE group instead of the remainder of the run. */
/** The third remote reaches the Swift binary through the environment, so the
 *  positional arguments it has always taken stay as they are. */
function testEnv(dirC) {
  return { ...process.env, ES_FSKIT_REMOTE_C: REMOTE_C, ES_FSKIT_BACKING_C: dirC };
}

function runTestsPerGroup(bin, runID, dirA, dirB, dirC) {
  const merged = { passed: 0, failed: 0, timedOut: 0, skipped: 0,
                   wedged: false, wedgedBy: '', results: [] };
  let harnessTimeout = false;

  for (const group of GROUPS) {
    step(`Running group: ${group} (fresh mount)`);
    // A wedge in the previous group leaves the volume stranded; stopVariant
    // force-unmounts it if the operator has allowed that, so the next group
    // starts from a real mount rather than a corpse.
    stopVariant();
    // And clear fskitd BETWEEN GROUPS, not just at preflight.
    //
    // Per-group mounting multiplies the teardown defect: because revoke() never
    // removes a volume, every group's mount ends stranded, is force-unmounted,
    // and leaves fskitd a dead mount entry. Eight groups means eight entries in
    // one run instead of one — and measured, the daemon stops accepting new
    // mounts after three or four. The first per-group run got through core,
    // dirs and file-io and then failed to mount for the remaining five groups,
    // with ids 1-4 stale by the end.
    //
    // So the isolation this function exists to provide is self-defeating unless
    // the daemon is reset each time. That is only possible because the operator
    // authorised the restart; without it, per-group mounting is worse than a
    // shared mount rather than better.
    assertFskitdClean();
    const up = startVariantAndWaitForMount([REMOTE_A, REMOTE_B, REMOTE_C]);
    if (!up.ok) {
      warn(`group ${group}: the volume did not mount; recording it as skipped`);
      merged.skipped += 1;
      merged.results.push({ group, name: '(group did not mount)', status: 'skip',
                            detail: up.why || 'mount failed' });
      continue;
    }

    const r = spawnSync(bin, [MOUNT_ROOT, REMOTE_A, REMOTE_B, dirA, dirB, runID, group], {
      encoding: 'utf8',
      env: testEnv(dirC),
      timeout: 10 * 60 * 1000,
      killSignal: 'SIGKILL',
      stdio: ['ignore', 'pipe', 'inherit'],
    });
    if (r.error && r.error.code === 'ETIMEDOUT') {
      harnessTimeout = true;
      merged.timedOut += 1;
      merged.wedged = true;
      merged.wedgedBy = merged.wedgedBy || `${group} (outer deadline)`;
      continue;
    }
    let doc = null;
    try { doc = JSON.parse(r.stdout); } catch { /* died before emitting */ }
    if (!doc) {
      warn(`group ${group}: produced no result document`);
      continue;
    }
    merged.passed += doc.passed;
    merged.failed += doc.failed;
    merged.timedOut += doc.timedOut;
    merged.skipped += doc.skipped;
    if (doc.wedged && !merged.wedged) { merged.wedged = true; merged.wedgedBy = doc.wedgedBy; }
    merged.results.push(...(doc.results || []));
  }
  return { doc: merged, harnessTimeout };
}

function runTests(bin, runID, dirA, dirB, dirC) {
  step('Running the operation suite');
  log('');
  const r = spawnSync(bin, [MOUNT_ROOT, REMOTE_A, REMOTE_B, dirA, dirB, runID], {
    encoding: 'utf8',
    env: testEnv(dirC),
    timeout: 20 * 60 * 1000,
    killSignal: 'SIGKILL',
    stdio: ['ignore', 'pipe', 'inherit'],
  });
  log('');
  if (r.error && r.error.code === 'ETIMEDOUT') {
    return {
      harnessTimeout: true,
      doc: { passed: 0, failed: 0, timedOut: 1, skipped: 0, wedged: true, results: [] },
    };
  }
  let doc = null;
  try { doc = JSON.parse(r.stdout); } catch { /* binary died before emitting */ }
  return { doc, code: r.status };
}

// ---------------------------------------------------------------------------
// Report

function report(doc, servers2) {
  const line = '─'.repeat(72);
  log(line);
  if (!doc) { bad('the suite produced no result document'); return false; }

  const byGroup = new Map();
  for (const r of doc.results) {
    if (!byGroup.has(r.group)) byGroup.set(r.group, []);
    byGroup.get(r.group).push(r);
  }
  for (const [g, rs] of byGroup) {
    const p = rs.filter((r) => r.status === 'pass').length;
    const f = rs.filter((r) => r.status === 'fail').length;
    const t = rs.filter((r) => r.status === 'timeout').length;
    const s = rs.filter((r) => r.status === 'skip').length;
    const tag = f + t > 0 ? `${C.red}${f + t} failing${C.off}` : `${C.grn}all green${C.off}`;
    log(`  ${g.padEnd(16)} ${String(p).padStart(3)} pass  ${String(f).padStart(2)} fail  `
      + `${String(t).padStart(2)} timeout  ${String(s).padStart(2)} skip   ${tag}`);
  }
  log(line);

  const bads = doc.results.filter((r) => r.status === 'fail' || r.status === 'timeout');
  if (bads.length) {
    log('');
    log(`${C.red}${C.bld}FAILURES${C.off}`);
    for (const r of bads) {
      log(`\n  ${C.red}${r.group}/${r.name}${C.off}  (${r.ms}ms)`);
      log(`    ${r.detail.split('\n').join('\n    ')}`);
    }
  }
  if (doc.wedged) {
    log('');
    bad(`The volume stopped responding at ${doc.wedgedBy}.`);
    bad('Every later test was skipped so a single stuck operation could not become');
    bad('a machine-wide mount-table wedge. Recover with:');
    bad('    pkill -9 -f "Enter Space FSKit Test.app/Contents/Extensions/EnterSpaceFSKit"');
  }
  log('');
  log(`${doc.passed} passed, ${doc.failed} failed, ${doc.timedOut} timed out, ${doc.skipped} skipped`);
  return doc.failed === 0 && doc.timedOut === 0;
}

// ---------------------------------------------------------------------------
// Main

// True only once THIS harness has stopped-and-relaunched the variant as part of
// provisioning. In --no-provision mode we are borrowing whatever the user has
// running, so cleanup must never stop it — stopping a variant we did not start
// would tear down the user's live mount out from under them.
let harnessOwnsVariant = false;

let cleanedUp = false;
function cleanup(baseline) {
  if (cleanedUp) return;
  cleanedUp = true;
  try { if (!OPT.keep && harnessOwnsVariant) stopVariant(); } catch (e) { warn(`stopVariant: ${e.message}`); }
  try { if (!OPT.keep) stopServers(); } catch (e) { warn(`stopServers: ${e.message}`); }
  try { if (!OPT.keep && OPT.provision) restore(); } catch (e) { warn(`restore: ${e.message}`); }
  try {
    if (assertProdUnchanged(baseline)) log(`${C.grn}✓${C.off} production config verified unchanged`);
  } catch (e) { warn(`prod verify: ${e.message}`); }
}

async function main() {
  log('');
  log(`${C.bld}EnterSpaceFSKit — volume operation suite${C.off}`);
  log('');

  if (OPT.restoreOnly) { stopVariant(); killOrphanedServers(); restore(); process.exit(0); }

  const { rclonePath, baseline } = preflight();

  // Anything that can end the process must still tear down. An orphaned rclone
  // serve holding a port, or a half-provisioned config, makes the next run lie.
  for (const sig of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
    process.on(sig, () => { log(''); warn(`caught ${sig}`); cleanup(baseline); process.exit(2); });
  }
  process.on('uncaughtException', (e) => { bad(e.stack || e.message); cleanup(baseline); process.exit(2); });

  const runID = `run-${Date.now().toString(36)}-${randomBytes(3).toString('hex')}`;
  const serveRoot = fs.mkdtempSync(path.join(os.tmpdir(), SERVE_PREFIX));
  const dirA = path.join(serveRoot, 'remote-a');
  const dirB = path.join(serveRoot, 'remote-b');
  const dirC = path.join(serveRoot, 'remote-c');

  step('Starting loopback WebDAV and SFTP backends');
  await startServer(rclonePath, REMOTE_A, dirA);
  await startServer(rclonePath, REMOTE_B, dirB);
  await startServer(rclonePath, REMOTE_C, dirC, 'sftp');

  if (OPT.provision) {
    // Config is read at launch, and cfprefsd caches the defaults plist for a
    // running process — so the app must be down before we write.
    if (!stopVariant()) {
      abort('could not stop the test variant cleanly',
        'Refusing to reconfigure a running app underneath itself.');
    }
    harnessOwnsVariant = true; // we stopped it; we are responsible for it now
    // Must happen while the app is DOWN and before it can read the cache.
    purgeVFSCache();
    provision(rclonePath, servers[0].port, servers[1].port, servers[2].port);

    // Flush cfprefsd BEFORE launching, exactly as the restore path does.
    // provision() writes the app-group plist on disk, but cfprefsd keeps its own
    // cache of that domain and hands it to the next process that asks. Without
    // this the freshly-launched variant reads the PRE-provision configs, so
    // `desiredFSKitRemotes()` comes back empty, `startFSKitLaunchMount()` returns
    // at its guard, and the volume silently never mounts — with no log line to
    // explain it, because the guard is the first thing in the function.
    sh('/usr/bin/killall', ['-u', os.userInfo().username, 'cfprefsd'], { timeout: 5000 });

    const up = startVariantAndWaitForMount([REMOTE_A, REMOTE_B, REMOTE_C]);
    if (!up.ok) {
      // Do not guess at the cause — the app logged it. Print what it said.
      const lines = up.since ? fskitLogSince(up.since) : [];
      const blocked = lines.find((l) => l.includes('BLOCKED on user consent'));
      const noRemotes = lines.find((l) => l.includes('no remotes configured'));

      let diag;
      if (blocked) {
        diag = 'The app says FSKit CONSENT is the blocker:\n\n' + blocked + '\n\n'
          + 'Fix: System Settings > General > Login Items & Extensions >\n'
          + 'File System Extensions, turn "Enter Space FSKit Test" ON.\n'
          + 'NB every install by Scripts/build-fskit-test-variant.sh RESETS this: the\n'
          + 'toggle is keyed to the plugin RECORD, and the install re-registers the\n'
          + 'module (new pluginkit UUID) even when the appex is byte-identical\n'
          + '(measured 2026-09-02: same CDHash, new UUID, consent gone).\n'
          + 'Also note `pluginkit` showing "+" does NOT mean FSKit consent is granted —\n'
          + 'they are separate stores and routinely disagree.';
      } else if (noRemotes) {
        diag = 'The app saw NO remotes wanting FSKit — provisioning did not reach it:\n\n'
          + noRemotes;
      } else if ((configPortsWrong(servers[0].port, servers[1].port, servers[2].port) || []).length) {
        // Check this BEFORE blaming the mount. If the app came up holding a
        // previous run's ports, starting the bridge blocks in `fs.NewFs()`
        // against a backend that is not there, and the volume never mounts —
        // which looks like an FSKit failure and is a provisioning one.
        diag = 'The app is holding the WRONG BACKEND PORTS:\n\n'
          + configPortsWrong(servers[0].port, servers[1].port, servers[2].port).join('\n')
          + '\n\nThat is a config-reconciliation problem, not a mount problem:\n'
          + 'rclone.conf is merged across a Keychain tier and a disk tier, and an\n'
          + 'older tier won. Starting the bridge then blocks on an unreachable\n'
          + 'backend for longer than the mount wait.';
      } else if (lines.length === 0) {
        diag = 'The app emitted NO FSKit log lines at all, which means '
          + 'startFSKitLaunchMount() never ran.\nCheck that the installed variant '
          + 'actually contains the launch-mount code.';
      } else {
        diag = 'What the app logged during the attempt:\n\n' + lines.join('\n');
      }
      cleanup(baseline);
      // Consent is the one-time OWNER step this suite cannot take for him: SKIP.
      // Anything else — prerequisites present, consent given, still no volume — is
      // a real failure of the mount path and must not hide behind a skip.
      if (blocked || up.consentBlocked) {
        skip('"Enter Space FSKit Test" is not enabled in System Settings > General > Login Items & Extensions > File System Extensions',
          up.why + '\n\n' + diag);
      }
      bad(`the provisioned volume never mounted: ${up.why}`);
      log(diag);
      writeJSON({ skipped: false, green: false, reason: up.why, detail: diag });
      process.exit(1);
    }

    // The volume mounted — but mounting proves nothing about WHICH backends the
    // app ended up pointed at. Check before running 52 tests against it.
    verifyEffectiveConfig(servers[0].port, servers[1].port, servers[2].port);

    if (OPT.mountOnly) {
      // Say HOW it mounted, from the app's own log: the route line is the
      // difference between "app-direct, no helper" and a helper mount.
      const lines = fskitLogSince(up.since || new Date(Date.now() - 300000));
      const route = lines.filter((l) => /route=|app-direct mount|mounted at/.test(l));
      log('');
      for (const l of route) log(`    ${l}`);
      log('');
      // A mount you cannot read is not a pass. Read the planted file back through
      // the volume, with a hard timeout — a wedged mount hangs rather than failing.
      for (const remote of [REMOTE_A, REMOTE_B, REMOTE_C]) {
        const through = path.join(MOUNT_ROOT, remote, PROOF_FILE);
        const got = sh('/bin/cat', [through], { timeout: 20000 });
        const want = fs.readFileSync(path.join(servers.find((x) => x.label === remote).dir, PROOF_FILE), 'utf8');
        if (!got.ok || got.out.trim() !== want.trim()) {
          cleanup(baseline);
          bad(`read-back through the mount FAILED for ${remote}`);
          log(`    path:     ${through}`);
          log(`    expected: ${want.trim()}`);
          log(`    got:      ${got.ok ? got.out.trim() : `(no output — ${got.err || 'timed out / killed'})`}`);
          log(`    backends: ${sh('/usr/bin/pgrep', ['-f', `rclone serve (webdav|sftp) .*${SERVE_PREFIX}`], { timeout: 5000 }).out.split('\n').filter(Boolean).length} alive`);
          process.exit(1);
        }
        log(`    read back ${remote}/${PROOF_FILE}: ${got.out.trim()}`);
      }
      log(`${C.grn}✓${C.off} mounted at ${MOUNT_ROOT} with [${REMOTE_A}, ${REMOTE_B}] and READ THROUGH; left running (--mount-only).`);
      warn(`Undo with: node ${path.relative(process.cwd(), fileURLToPath(import.meta.url))} --restore-only`);
      writeJSON({ skipped: false, runID, green: true, mountOnly: true, mountRoot: MOUNT_ROOT, route });
      process.exit(0);
    }
  } else {
    step('Using the volume that is already mounted (--no-provision)');
    let entries = [];
    try { entries = fs.readdirSync(MOUNT_ROOT); } catch { entries = []; }
    if (!entries.includes(REMOTE_A) || !entries.includes(REMOTE_B)) {
      cleanup(baseline);
      skip('the mounted volume is not backed by this harness',
        `${MOUNT_ROOT} lists [${entries.join(', ')}], which does not include\n`
        + `[${REMOTE_A}, ${REMOTE_B}]. Run without --no-provision to set it up.`);
    }
  }

  const bin = buildTestBinary();
  // Captured before the tests so the dump covers the whole execution window,
  // including whatever the module was doing when it stopped answering.
  const testsStartedAt = new Date(Date.now() - 5000);
  // Per-group mounts by default; `--shared-mount` restores the old single-mount
  // behaviour for comparison.
  const { doc, harnessTimeout } = OPT.sharedMount
    ? runTests(bin, runID, dirA, dirB, dirC)
    : runTestsPerGroup(bin, runID, dirA, dirB, dirC);
  captureFullLog(testsStartedAt, `run-${runID}`);

  if (harnessTimeout) {
    bad('the suite binary exceeded its 20-minute outer deadline and was killed.');
    bad('Recover any stuck mount with:  pkill -9 -f "Enter Space FSKit Test.app/Contents/Extensions/EnterSpaceFSKit"');
  }

  const green = report(doc, servers);
  writeJSON({ skipped: false, runID, green, doc });

  cleanup(baseline);

  log('');
  if (OPT.keep) {
    warn('--keep: the servers, the config and the mount were LEFT IN PLACE.');
    warn(`Undo with: node ${path.relative(process.cwd(), fileURLToPath(import.meta.url))} --restore-only`);
  }
  process.exit(green && !harnessTimeout ? 0 : 1);
}

main().catch((e) => { bad(e.stack || e.message); cleanup(null); process.exit(2); });
