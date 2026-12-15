#!/usr/bin/env node
//
// capture-apple-hang.mjs — produce Apple Feedback attachments for the
// rename-hang / reply-rejection report:
//
//   1. Mount the isolated FSKit test variant on loopback WebDAV
//   2. Trigger rename(2) onto an existing destination (the hang case)
//   3. While rename is still blocked, capture a root sysdiagnose
//   4. Force-unmount, restore config, package evidence onto the Desktop
//
// Usage:
//   node Scripts/fskit-tests/capture-apple-hang.mjs
//   node Scripts/fskit-tests/capture-apple-hang.mjs --pkg /path/to/existing/pkg
//
// Sysdiagnose requires admin: a GUI password prompt will appear via
// osascript "with administrator privileges". Stay at the Mac to approve it.
//

import { spawn, spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HOME = os.homedir();
const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const TEST_GROUP = 'group.com.blainemiller.ReSpace.fskittest';
const TEST_CONTAINER = path.join(HOME, 'Library', 'Group Containers', TEST_GROUP);
const VARIANT_APP = path.join(HOME, 'Applications', 'Enter Space FSKit Test.app');
const VARIANT_APP_NAME = 'Enter Space FSKit Test';
const MOUNT_ROOT = '/Volumes/Enter Space';
const REMOTE_A = 'fskittest_a';
const REMOTE_B = 'fskittest_b';
const CONF = path.join(TEST_CONTAINER, 'rclone.conf');
const CONF_GEN = path.join(TEST_CONTAINER, 'rclone.conf.gen');
const CONF_TOMB = path.join(TEST_CONTAINER, 'rclone.conf.tombstones');
const DEFAULTS_PLIST = path.join(TEST_CONTAINER, 'Library', 'Preferences', `${TEST_GROUP}.plist`);
const BACKUP_DIR = path.join(TEST_CONTAINER, '.fskit-harness-backup');
const SERVE_PREFIX = 'es-fskit-serve-';
const VARIANT_SANDBOX = path.join(HOME, 'Library', 'Containers',
  'com.blainemiller.ReSpace.fskittest', 'Data', 'Library', 'Caches', 'rclone');

function uuid() {
  return randomBytes(16).toString('hex').replace(
    /^(.{8})(.{4})(.{4})(.{4})(.{12})$/,
    '$1-$2-$3-$4-$5',
  );
}

const args = process.argv.slice(2);
const pkgArg = args.includes('--pkg') ? args[args.indexOf('--pkg') + 1] : null;

const log = (m) => console.log(m);
const step = (m) => console.log(`\n==> ${m}`);
const warn = (m) => console.log(`!!  ${m}`);
const bad = (m) => console.log(`XX  ${m}`);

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

function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.listen(0, '127.0.0.1', () => {
      const { port } = s.address();
      s.close(() => resolve(port));
    });
    s.on('error', reject);
  });
}

function waitForPort(port, ms = 15000) {
  const deadline = Date.now() + ms;
  return new Promise((resolve) => {
    const tryOnce = () => {
      const c = net.connect({ host: '127.0.0.1', port }, () => {
        c.end();
        resolve(true);
      });
      c.on('error', () => {
        if (Date.now() > deadline) resolve(false);
        else setTimeout(tryOnce, 100);
      });
    };
    tryOnce();
  });
}

function mountTable() {
  const r = sh('/sbin/mount', [], { timeout: 8000 });
  if (r.timedOut) {
    throw new Error('mount table wedged — reboot before capturing');
  }
  return r.out;
}

function volumeMounted() {
  return mountTable().split('\n').some((l) => l.includes(MOUNT_ROOT) && /fskit/i.test(l));
}

function variantPIDs() {
  const r = sh('/usr/bin/pgrep', ['-f', `${VARIANT_APP}/Contents/MacOS/EnterSpace`], { timeout: 5000 });
  return r.ok && r.out ? r.out.split('\n').map(Number) : [];
}

function forceUnmountAsRoot() {
  if (!volumeMounted()) return true;
  const r = sh('/usr/bin/sudo', ['-n', '/sbin/umount', '-f', MOUNT_ROOT], { timeout: 30000 });
  spawnSync('/bin/sleep', ['1']);
  if (!volumeMounted()) {
    log(`    force-unmounted ${MOUNT_ROOT}`);
    return true;
  }
  warn(`force-unmount failed: ${r.err || r.out}`);
  return false;
}

function stopVariant() {
  if (variantPIDs().length === 0 && !volumeMounted()) return true;
  step('Stopping test variant');
  sh('/usr/bin/osascript', ['-e', `tell application "${VARIANT_APP_NAME}" to quit`], { timeout: 30000 });
  const deadline = Date.now() + 45000;
  while (Date.now() < deadline) {
    if (variantPIDs().length === 0 && !volumeMounted()) return true;
    spawnSync('/bin/sleep', ['0.5']);
  }
  if (volumeMounted()) {
    sh('/usr/bin/pkill', ['-9', '-f', 'EnterSpaceFSKit'], { timeout: 10000 });
    spawnSync('/bin/sleep', ['2']);
  }
  for (const pid of variantPIDs()) sh('/bin/kill', ['-9', String(pid)], { timeout: 5000 });
  forceUnmountAsRoot();
  return !volumeMounted();
}

function stripHarnessSections(conf) {
  const lines = conf.split('\n');
  const out = [];
  let skip = false;
  for (const line of lines) {
    const m = line.match(/^\[([^\]]+)\]/);
    if (m) {
      skip = m[1] === REMOTE_A || m[1] === REMOTE_B;
    }
    if (!skip) out.push(line);
  }
  return out.join('\n').replace(/\n{3,}/g, '\n\n');
}

function backupPath(p) {
  return path.join(BACKUP_DIR, path.basename(p));
}

function purgeVFSCache() {
  let removed = 0;
  for (const sub of ['vfs', 'vfsMeta']) {
    for (const remote of [REMOTE_A, REMOTE_B]) {
      const p = path.join(VARIANT_SANDBOX, sub, remote);
      if (!fs.existsSync(p)) continue;
      try { fs.rmSync(p, { recursive: true, force: true }); removed += 1; } catch { /* */ }
    }
  }
  log(`    vfs cache purged ${removed} dir(s)`);
}

function provision(portA, portB) {
  step('Provisioning test variant config');
  fs.mkdirSync(BACKUP_DIR, { recursive: true });
  for (const f of [CONF, CONF_GEN, CONF_TOMB, DEFAULTS_PLIST]) {
    if (fs.existsSync(f) && !fs.existsSync(backupPath(f))) {
      fs.copyFileSync(f, backupPath(f));
    }
  }

  let conf = fs.existsSync(CONF) ? fs.readFileSync(CONF, 'utf8') : '';
  conf = stripHarnessSections(conf);
  if (conf.length && !conf.endsWith('\n')) conf += '\n';
  conf += [
    '',
    `[${REMOTE_A}]`,
    'type = webdav',
    `url = http://127.0.0.1:${portA}/`,
    'vendor = other',
    '',
    `[${REMOTE_B}]`,
    'type = webdav',
    `url = http://127.0.0.1:${portB}/`,
    'vendor = other',
    '',
  ].join('\n');
  fs.writeFileSync(CONF, conf, { mode: 0o600 });

  const gen = (fs.existsSync(CONF_GEN) ? parseInt(fs.readFileSync(CONF_GEN, 'utf8').trim(), 10) : 0) || 0;
  const nextGen = Math.max(gen + 1000, Math.floor(Date.now() / 1000));
  fs.writeFileSync(CONF_GEN, String(nextGen));

  let tomb = {};
  try { tomb = JSON.parse(fs.readFileSync(CONF_TOMB, 'utf8')); } catch { tomb = {}; }
  tomb[REMOTE_A] = { d: false, g: nextGen };
  tomb[REMOTE_B] = { d: false, g: nextGen };
  fs.writeFileSync(CONF_TOMB, JSON.stringify(tomb));

  // Same key the app's desiredFSKitRemotes() reads (see run.mjs provision).
  const configs = [
    { id: uuid(), remoteName: REMOTE_A, mode: 'fskit' },
    { id: uuid(), remoteName: REMOTE_B, mode: 'fskit' },
  ];
  const hex = Buffer.from(JSON.stringify(configs), 'utf8').toString('hex');
  const domain = DEFAULTS_PLIST.replace(/\.plist$/, '');
  fs.mkdirSync(path.dirname(DEFAULTS_PLIST), { recursive: true });
  const w = sh('/usr/bin/defaults',
    ['write', domain, 'remoteFilesystemConfigs', '-data', hex],
    { timeout: 15000 });
  if (!w.ok) throw new Error(`remoteFilesystemConfigs: ${w.err || w.out}`);

  log(`    remotes ${REMOTE_A}:${portA} ${REMOTE_B}:${portB} gen ${gen}->${nextGen}`);
}

function restore() {
  step('Restoring test variant config');
  if (!fs.existsSync(BACKUP_DIR)) {
    warn('no backup dir — nothing to restore');
    return;
  }
  for (const f of [CONF, CONF_GEN, CONF_TOMB, DEFAULTS_PLIST]) {
    const b = backupPath(f);
    if (fs.existsSync(b)) {
      fs.mkdirSync(path.dirname(f), { recursive: true });
      fs.copyFileSync(b, f);
      log(`    restored ${path.basename(f)}`);
    }
  }
}

async function startServer(rclonePath, label, dir) {
  fs.mkdirSync(dir, { recursive: true });
  const port = await freePort();
  const child = spawn(rclonePath, [
    'serve', 'webdav', dir,
    '--addr', `127.0.0.1:${port}`,
    '--vfs-cache-mode', 'off',
    '--log-level', 'INFO',
  ], { stdio: ['ignore', 'pipe', 'pipe'] });
  const logLines = [];
  child.stdout.on('data', (d) => logLines.push(d.toString()));
  child.stderr.on('data', (d) => logLines.push(d.toString()));
  if (!(await waitForPort(port))) {
    child.kill('SIGKILL');
    throw new Error(`webdav ${label} never listened: ${logLines.join('')}`);
  }
  log(`    ${label} http://127.0.0.1:${port}/ -> ${dir}`);
  return { label, port, dir, child };
}

function startVariantAndWait(timeoutMs = 180000) {
  step('Launching test variant');
  const r = sh('/usr/bin/open', ['-a', VARIANT_APP], { timeout: 30000 });
  if (!r.ok) throw new Error(`open failed: ${r.err || r.out}`);
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (volumeMounted()) {
      try {
        const entries = fs.readdirSync(MOUNT_ROOT);
        if (entries.includes(REMOTE_A) && entries.includes(REMOTE_B)) {
          log(`    mounted ${MOUNT_ROOT} [${entries.join(', ')}]`);
          return true;
        }
      } catch { /* not ready */ }
    }
    spawnSync('/bin/sleep', ['1']);
  }
  return false;
}

/** Kick off rename in a detached child that stays blocked. Returns {pid, logPath}. */
function startHangRename(dir) {
  fs.mkdirSync(dir, { recursive: true });
  const src = path.join(dir, 'src.txt');
  const dst = path.join(dir, 'dst.txt');
  fs.writeFileSync(dst, 'OLD-CONTENT-FOR-APPLE-FB\n');
  fs.writeFileSync(src, 'NEW-CONTENT-FOR-APPLE-FB\n');

  const logPath = path.join(dir, 'hang-command.log');
  // Use a tiny C/python-less pure shell: /bin/mv uses rename(2) under the hood
  // for same-volume renames. Also try the rename(1) util if present — on macOS
  // we use a node child that calls fs.renameSync which is rename(2).
  const script = `
const fs = require('fs');
const src = ${JSON.stringify(src)};
const dst = ${JSON.stringify(dst)};
const log = ${JSON.stringify(logPath)};
const started = new Date().toISOString();
fs.appendFileSync(log, 'START ' + started + ' rename ' + src + ' -> ' + dst + '\\n');
try {
  fs.renameSync(src, dst);
  fs.appendFileSync(log, 'RETURNED unexpectedly at ' + new Date().toISOString() + '\\n');
  process.exit(0);
} catch (e) {
  fs.appendFileSync(log, 'ERROR ' + e.message + '\\n');
  process.exit(1);
}
`;
  const child = spawn(process.execPath, ['-e', script], {
    stdio: 'ignore',
    detached: true,
  });
  child.unref();
  return { pid: child.pid, src, dst, logPath };
}

function processStillRunning(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

/** GUI admin password prompt for sysdiagnose. */
function runSysdiagnose(outDir, archiveName) {
  step('Capturing sysdiagnose (GUI admin password prompt — please approve)');
  fs.mkdirSync(outDir, { recursive: true });
  // -u disable UI feedback progress, -b no Finder reveal, -f output dir, -A name
  // Use full path; must run as root.
  const cmd = `/usr/bin/sysdiagnose -u -b -f ${JSON.stringify(outDir)} -A ${JSON.stringify(archiveName)}`;
  // osascript with administrator privileges elevates via macOS auth dialog
  const apple = `do shell script ${JSON.stringify(cmd)} with administrator privileges`;
  log('    A macOS password dialog should appear. Enter your password and wait.');
  log('    sysdiagnose can take 5–20+ minutes while the machine is partially hung.');
  const r = sh('/usr/bin/osascript', ['-e', apple], { timeout: 0 }); // no node timeout — long
  // spawnSync timeout 0 may not work; use 45 min
  return r;
}

function runSysdiagnoseLong(outDir, archiveName) {
  step('Capturing sysdiagnose (GUI admin password prompt — please approve)');
  fs.mkdirSync(outDir, { recursive: true });
  const cmd = `/usr/bin/sysdiagnose -u -b -f ${JSON.stringify(outDir)} -A ${JSON.stringify(archiveName)}`;
  const apple = `do shell script ${JSON.stringify(cmd)} with administrator privileges`;
  log('    A macOS password dialog should appear. Enter your password and wait.');
  log('    sysdiagnose can take 5–20+ minutes while the machine is partially hung.');
  const r = spawnSync('/usr/bin/osascript', ['-e', apple], {
    encoding: 'utf8',
    timeout: 45 * 60 * 1000,
    killSignal: 'SIGKILL',
  });
  return {
    ok: r.status === 0,
    code: r.status,
    out: (r.stdout || '').trim(),
    err: (r.stderr || '').trim(),
    timedOut: r.error && r.error.code === 'ETIMEDOUT',
  };
}

async function main() {
  const stamp = new Date().toISOString().replace(/[:.]/g, '-').slice(0, 19);
  const pkg = pkgArg || path.join(HOME, 'Desktop', `Apple-FSKit-FB-rename-hang-${stamp}`);
  fs.mkdirSync(pkg, { recursive: true });
  const evidence = path.join(pkg, 'hang-evidence');
  fs.mkdirSync(evidence, { recursive: true });

  log('Apple Feedback capture — rename hang + sysdiagnose + module source');
  log(`Package: ${pkg}`);

  if (!fs.existsSync(VARIANT_APP)) {
    throw new Error(`Missing test variant at ${VARIANT_APP}`);
  }
  const rclone = sh('/usr/bin/which', ['rclone']).out || '/opt/homebrew/bin/rclone';
  if (!fs.existsSync(rclone)) throw new Error('rclone not found');

  // Preflight
  step('Preflight');
  mountTable();
  log('    mount table responsive');

  // Clean prior
  stopVariant();

  const serveRoot = fs.mkdtempSync(path.join(os.tmpdir(), SERVE_PREFIX));
  const dirA = path.join(serveRoot, 'remote-a');
  const dirB = path.join(serveRoot, 'remote-b');
  const servers = [];

  try {
    step('Starting loopback WebDAV');
    servers.push(await startServer(rclone, REMOTE_A, dirA));
    servers.push(await startServer(rclone, REMOTE_B, dirB));

    purgeVFSCache();
    provision(servers[0].port, servers[1].port);
    sh('/usr/bin/killall', ['-u', os.userInfo().username, 'cfprefsd'], { timeout: 5000 });

    if (!startVariantAndWait()) {
      throw new Error('volume did not mount with fskittest_a/b — check FSKit consent in System Settings');
    }

    // Capture pre-hang log window start
    const since = new Date(Date.now() - 10000);

    // Induce hang
    step('Inducing rename(2) hang (plain rename onto existing destination)');
    const hangDir = path.join(MOUNT_ROOT, REMOTE_A, `apple-fb-hang-${Date.now().toString(36)}`);
    const hang = startHangRename(hangDir);
    log(`    hang pid ${hang.pid}`);
    log(`    src ${hang.src}`);
    log(`    dst ${hang.dst}`);
    log(`    log ${hang.logPath}`);

    // Wait for rename to either hang (still running after 8s) or return
    spawnSync('/bin/sleep', ['8']);
    const stillHung = processStillRunning(hang.pid);
    let hangLog = '';
    try { hangLog = fs.readFileSync(hang.logPath, 'utf8'); } catch { /* */ }

    fs.writeFileSync(path.join(evidence, 'hang-status.txt'), [
      `started: ${new Date().toISOString()}`,
      `pid: ${hang.pid}`,
      `still_running_after_8s: ${stillHung}`,
      `src: ${hang.src}`,
      `dst: ${hang.dst}`,
      `mount: ${MOUNT_ROOT}`,
      `macOS: ${sh('/usr/bin/sw_vers', []).out}`,
      '',
      '--- hang-command.log ---',
      hangLog,
      '',
      stillHung
        ? 'INTERPRETATION: rename child still running after 8s — hang reproduced (sysdiagnose will capture live state).'
        : 'INTERPRETATION: rename returned within 8s — hang did not reproduce this run. sysdiagnose will still capture current fskitd/module state; re-run if Apple needs a mid-hang capture specifically.',
      '',
    ].join('\n'));

    if (stillHung) {
      log('    rename still blocked after 8s — hang reproduced');
    } else {
      warn('rename returned within 8s — hang did not stick this run');
      warn('will still capture sysdiagnose + module source for Apple');
      // Try a second rename in case first was lucky
      const hang2Dir = path.join(MOUNT_ROOT, REMOTE_A, `apple-fb-hang2-${Date.now().toString(36)}`);
      const hang2 = startHangRename(hang2Dir);
      spawnSync('/bin/sleep', ['12']);
      const hung2 = processStillRunning(hang2.pid);
      fs.appendFileSync(path.join(evidence, 'hang-status.txt'),
        `\nsecond attempt pid=${hang2.pid} still_running_after_12s=${hung2}\n`);
      if (hung2) log('    second attempt: hang reproduced');
      else warn('    second attempt also returned — capturing ambient state');
    }

    // Module notes
    fs.writeFileSync(path.join(evidence, 'module-notes.txt'), [
      'FSKit module: EnterSpaceFSKit (test variant bundle)',
      'Host: Enter Space FSKit Test.app',
      'Mount: FSClient.mountSingleVolume',
      'Backend: rclone serve webdav on 127.0.0.1 (transparent, --vfs-cache-mode off)',
      'Trigger: fs.renameSync(src, dst) onto existing destination (rename(2), no flags)',
      'Expected module behaviour: renameItem replies promptly with success',
      'Observed system behaviour when hung: rename(2) never returns; getmntinfo may block',
      `Capture package: ${pkg}`,
      `Repo: ${REPO}`,
      '',
    ].join('\n'));

    // Copy hang log if any
    try {
      if (fs.existsSync(hang.logPath)) {
        fs.copyFileSync(hang.logPath, path.join(evidence, 'hang-command.log'));
      }
    } catch { /* */ }

    // sysdiagnose WHILE possibly hung
    const archiveName = `fskit-rename-hang-${stamp}`;
    const sd = runSysdiagnoseLong(pkg, archiveName);
    fs.writeFileSync(path.join(evidence, 'sysdiagnose-result.txt'), [
      `ok: ${sd.ok}`,
      `code: ${sd.code}`,
      `timedOut: ${sd.timedOut}`,
      `stdout: ${sd.out}`,
      `stderr: ${sd.err}`,
      '',
    ].join('\n'));

    if (sd.ok) {
      log('    sysdiagnose completed');
    } else {
      bad(`sysdiagnose failed: ${sd.err || sd.out || 'status ' + sd.code}`);
      if (sd.timedOut) bad('sysdiagnose timed out after 45 min');
    }

    // Collect any sysdiagnose output into package
    const found = [];
    for (const name of fs.readdirSync(pkg)) {
      if (name.includes('sysdiagnose') || name.includes('fskit-rename-hang') || name.endsWith('.tar.gz')) {
        found.push(name);
      }
    }
    // Default sysdiagnose location sometimes
    const def = sh('/usr/bin/sysdiagnose', ['-H']).out;
    if (def && fs.existsSync(def)) {
      for (const name of fs.readdirSync(def)) {
        if (name.includes(archiveName) || name.includes('sysdiagnose')) {
          const src = path.join(def, name);
          const dst = path.join(pkg, name);
          if (!fs.existsSync(dst)) {
            try {
              fs.renameSync(src, dst);
              found.push(name);
            } catch {
              try {
                fs.copyFileSync(src, dst);
                found.push(name);
              } catch { /* */ }
            }
          }
        }
      }
    }
    log(`    package artifacts: ${found.join(', ') || '(see pkg dir)'}`);

    // Capture unified log excerpt around hang
    step('Capturing FSKit unified log excerpt');
    const logOut = path.join(evidence, 'fskit-unified-log.txt');
    const fd = fs.openSync(logOut, 'w');
    spawnSync('/usr/bin/log', [
      'show', '--info', '--debug',
      '--predicate', 'subsystem BEGINSWITH "com.blainemiller.ReSpace" OR process CONTAINS "fskit" OR process == "fskitd"',
      '--last', '15m',
      '--style', 'compact',
    ], { stdio: ['ignore', fd, 'ignore'], timeout: 120000 });
    try { fs.closeSync(fd); } catch { /* */ }
    log(`    wrote ${logOut}`);

  } finally {
    step('Recovery');
    // Kill hanging rename children
    sh('/usr/bin/pkill', ['-9', '-f', 'apple-fb-hang'], { timeout: 5000 });
    stopVariant();
    for (const s of servers) {
      try { s.child.kill('SIGTERM'); } catch { /* */ }
    }
    spawnSync('/bin/sleep', ['1']);
    for (const s of servers) {
      if (s.child.exitCode === null) {
        try { s.child.kill('SIGKILL'); } catch { /* */ }
      }
    }
    restore();
  }

  // Ensure module zip exists in package
  if (!fs.existsSync(path.join(pkg, 'EnterSpaceFSKit-module-source.zip'))) {
    step('Zipping module source');
    spawnSync('/usr/bin/zip', [
      '-r', path.join(pkg, 'EnterSpaceFSKit-module-source.zip'),
      'EnterSpaceFSKit/',
      '-x', '* 2.swift', '-x', '*.xcuserstate', '-x', '*/.DS_Store',
    ], { cwd: REPO, timeout: 60000 });
  }

  // Reply draft
  fs.writeFileSync(path.join(pkg, 'REPLY-TO-PASTE-IN-FEEDBACK-ASSISTANT.txt'), `Hello,

Thank you for looking into this. Attachments:

1. sysdiagnose — captured while attempting a plain rename(2) onto an existing destination on the FSKit volume (see hang-evidence/hang-status.txt for whether the syscall was still blocked at capture time). Capture was started without recovering the mount first.

2. EnterSpaceFSKit-module-source.zip — the FSUnaryFileSystem + FSVolume implementation that reproduces the hang. Host mounts with FSClient.mountSingleVolume. Backend for this capture was loopback WebDAV (rclone serve) so no cloud credentials are involved.

3. hang-evidence/ — hang command log, module notes, and a unified log excerpt around the attempt.

4. APPLE-FEEDBACK-FSKIT-REPLY-REJECTION.md — original report with timing evidence that renameItem replies in under a millisecond before silence.

Reproduction (short form):
- Mount the module.
- Create dst.txt and src.txt with different content.
- rename(src, dst) over the existing destination (no flags).
- Observe rename hang; module log shows renameItem completed then no further FSVolume callbacks; getmntinfo(3) may block system-wide.

Happy to provide a fuller host harness or a stripped memory-backed sample if that would help.

Thanks,
Blaine
`);

  step('Done');
  log(`Package ready: ${pkg}`);
  log('Attach everything in that folder to Feedback Assistant.');
  // Reveal in Finder
  sh('/usr/bin/open', ['-R', pkg], { timeout: 5000 });
}

main().catch((e) => {
  bad(e.stack || e.message);
  try { forceUnmountAsRoot(); } catch { /* */ }
  process.exit(1);
});
