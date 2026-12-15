#!/usr/bin/env node
//
// run.mjs — File Provider (FPE) end-to-end suite (Soren suite `fpe`).
//
// Drives the REAL EnterSpaceFiles extension through NSFileProviderManager +
// NSFileCoordinator, hermetically:
//
//   1. starts a loopback `rclone serve webdav` over a fresh temp directory —
//      the "cloud"; its directory on disk is the GROUND TRUTH;
//   2. launches the ISOLATED "Enter Space FSKit Test" variant (own bundle id
//      com.blainemiller.ReSpace.fskittest, own App Group, own File Provider
//      extension …fskittest.ReSpaceFiles, own domain) with
//        -ESQAProvision <spec>    → it writes ITS OWN config: one webdav remote
//                                   `fpetest_a`, shown in the File Provider
//        -ESFPESelfTest <runID>   → EnterSpace/FPESelfTest.swift: add the domain,
//                                   mkdir / create / read / modify / rename /
//                                   remote-change / delete via NSFileCoordinator,
//                                   each checked against the backend, then
//                                   remove the domain and quit
//        -ESFPEReportURL <url>    → the step report comes back over loopback
//        -EnterSpaceDebugUnlock 1 → a local debug build past the paywall
//   3. checks the served directory on disk (the run folder must be gone, the
//      file bytes must have matched while it existed — see the report),
//   4. restores the variant's config (-ESQARestore) and stops the backend.
//
// WHY THE APP DOES THE FILE OPERATIONS: the domain's files belong to the app
// that owns it; any other process touching ~/Library/CloudStorage/<domain>
// triggers "would like to access files managed by…", and the variant's App
// Group container is likewise closed to other processes since macOS 15. So the
// harness never reads either: it passes the spec on the command line and gets
// the report over loopback.
//
// NEVER touches production: /Applications/Enter Space.app is never launched or
// signalled; the production domain, container and rclone.conf are not read.
//
// SKIPS (exit 0 + `soren-skip:` → Soren shows SKIP, not PASS) when the variant is
// not installed (Scripts/build-fskit-test-variant.sh) or rclone is missing.
// FAILS when the variant is installed but the extension misbehaves.
//
// Coverage: when the variant was built with ES_VARIANT_COVERAGE=1 the extension
// writes .profraw files into the test App Group (FPECoverageFlush.swift); the
// app posts them back over the loopback channel at the end of the run, and this
// harness merges them (llvm-profdata) and reports the extension's line coverage
// as a `soren-coverage:` line (llvm-cov report over the appex binary).
//
import { spawn, spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';

const HOME = os.homedir();
const VARIANT_APP = path.join(HOME, 'Applications', 'Enter Space FSKit Test.app');
const VARIANT_BID = 'com.blainemiller.ReSpace.fskittest';
const FPE_APPEX = path.join(VARIANT_APP, 'Contents', 'PlugIns', 'EnterSpaceFiles.appex');
// ES_FPE_BACKEND=sftp-crypt serves the directory over `rclone serve sftp` and gives the app a crypt
// remote (filename + directory encryption) on top of it: the shape of an SFTP server holding an
// encrypted tree. Default is the webdav backend every other step was written against.
const BACKEND = process.env.ES_FPE_BACKEND || 'webdav';
const REMOTE = BACKEND === 'sftp-crypt' ? 'fpetest_crypt' : 'fpetest_a';
// ES_FPE_BENCH=<count> runs only the small-file throughput step and compares it with `rclone copy`
// of the same files to the same backend (see benchmark below). Measures; asserts no threshold unless
// ES_FPE_BENCH_MAX_RATIO is set.
const BENCH = Number(process.env.ES_FPE_BENCH || 0) || 0;
const SFTP_USER = 'fpe';
const SFTP_PASS = randomBytes(9).toString('hex');
const CRYPT_PASS = randomBytes(9).toString('hex');
const CRYPT_SALT = randomBytes(9).toString('hex');
const RUN_TIMEOUT_MS = 45 * 60 * 1000;   // the offline steps wait for rclone to give up on a stopped backend

const log = (m) => console.log(m);
function skip(reason, detail) {
  log(`SKIPPED — ${reason}`);
  if (detail) log(detail.split('\n').map((l) => `  ${l}`).join('\n'));
  console.log(`soren-skip: ${reason}`);
  process.exit(0);
}
function fail(reason) { log(`FAIL — ${reason}`); process.exitCode = 1; }
function sh(cmd, argv, timeout = 15000) {
  const r = spawnSync(cmd, argv, { encoding: 'utf8', timeout, killSignal: 'SIGKILL' });
  return { ok: r.status === 0, out: (r.stdout || '').trim(), err: (r.stderr || '').trim() };
}
const freePort = () => new Promise((res) => { const s = net.createServer(); s.listen(0, '127.0.0.1', () => { const p = s.address().port; s.close(() => res(p)); }); });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const variantRunning = () => sh('/usr/bin/pgrep', ['-f', `${VARIANT_APP}/Contents/MacOS/`]).out.split('\n').filter(Boolean);

function quitVariant() {
  if (!variantRunning().length) return true;
  sh('/usr/bin/osascript', ['-e', `tell application id "${VARIANT_BID}" to quit`], 20000);
  for (let i = 0; i < 40 && variantRunning().length; i++) spawnSync('/bin/sleep', ['0.5']);
  return variantRunning().length === 0;
}

/** The variant's File Provider must not carry the PRODUCTION App Group literal —
 *  builds before the ESAppGroup fix reached for the real container. */
function fpeIsIsolated() {
  const dir = path.join(FPE_APPEX, 'Contents', 'MacOS');
  let files = [];
  try { files = fs.readdirSync(dir).map((f) => path.join(dir, f)); } catch { return false; }
  const needle = Buffer.from('group.com.blainemiller.ReSpace');
  // The Info.plist's NSExtensionFileProviderDocumentGroup must name the
  // variant's group too. With the production group there (the plist used to
  // hard-code it) fileproviderd refuses the provider outright:
  // NSFileProviderManager.add answers -2001 / -2014 "ApplicationExtensionNotFound"
  // even with the extension enabled — the same answer as "not enabled".
  for (const appex of ['EnterSpaceFiles.appex', 'EnterSpaceFilesUI.appex']) {
    const plist = path.join(VARIANT_APP, 'Contents', 'PlugIns', appex, 'Contents', 'Info.plist');
    if (!fs.existsSync(plist)) continue;
    const group = sh('/usr/bin/plutil', ['-extract', 'NSExtension.NSExtensionFileProviderDocumentGroup', 'raw', plist], 10000).out.trim();
    if (group && !group.startsWith('group.com.blainemiller.ReSpace.')) return false;
  }
  for (const f of files) {
    const buf = fs.readFileSync(f);
    for (let i = buf.indexOf(needle); i !== -1; i = buf.indexOf(needle, i + 1)) {
      if (buf[i + needle.length] !== 0x2e /* '.' → …fskittest */) return false;
    }
  }
  return true;
}

/** Merge the extension's .profraw files and print its line coverage for Soren. */
function extensionCoverage(profDir) {
  const raws = fs.readdirSync(profDir).filter((f) => f.endsWith('.profraw')).map((f) => path.join(profDir, f));
  if (!raws.length) { log('coverage  no extension profiles received (variant built without ES_VARIANT_COVERAGE=1, or the extension never ran)'); return; }
  const merged = path.join(profDir, 'fpe.profdata');
  const m = sh('/usr/bin/xcrun', ['llvm-profdata', 'merge', '-sparse', ...raws, '-o', merged], 120000);
  if (!m.ok) { log(`coverage  merge failed: ${m.err}`); return; }
  const bin = path.join(FPE_APPEX, 'Contents', 'MacOS', 'EnterSpaceFiles');
  const r = sh('/usr/bin/xcrun', ['llvm-cov', 'export', '-summary-only', bin, `-instr-profile=${merged}`], 120000);
  try {
    const lines = JSON.parse(r.out).data[0].totals.lines;
    log(`coverage  EnterSpaceFiles.appex ${lines.percent.toFixed(1)}% (${lines.covered}/${lines.count} lines, ${raws.length} process profile(s))`);
    console.log(`soren-coverage: ${JSON.stringify({ covered: lines.covered, executable: lines.count,
      targets: [{ name: 'EnterSpaceFiles (extension process)', covered: lines.covered, executable: lines.count }] })}`);
  } catch { log(`coverage  llvm-cov failed: ${r.err.slice(0, 300)}`); }
}

// ---- small-file benchmark ------------------------------------------------------------------

// The bytes of file i, identical to FPESelfTest's perf step.
function benchBytes(i) {
  const size = 1024 + (i * 733) % 7168;
  const b = Buffer.alloc(size);
  for (let j = 0; j < size; j++) b[j] = (i * 31 + j) & 0xff;
  return b;
}

function benchCli({ rclone, port, count, obscure }) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'es-fpe-bench-'));
  const files = path.join(dir, 'files');
  fs.mkdirSync(files);
  let bytes = 0;
  for (let i = 0; i < count; i++) { const b = benchBytes(i); bytes += b.length; fs.writeFileSync(path.join(files, `f${String(i).padStart(4, '0')}.bin`), b); }
  const conf = path.join(dir, 'rclone.conf');
  let dest;
  if (BACKEND === 'sftp-crypt') {
    fs.writeFileSync(conf, `[raw]\ntype = sftp\nhost = 127.0.0.1\nport = ${port}\nuser = ${SFTP_USER}\npass = ${obscure(SFTP_PASS)}\nknown_hosts_file = none\nshell_type = none\n`
      + `[enc]\ntype = crypt\nremote = raw:\nfilename_encryption = standard\ndirectory_name_encryption = true\npassword = ${obscure(CRYPT_PASS)}\npassword2 = ${obscure(CRYPT_SALT)}\n`);
    dest = 'enc:bench-cli';
  } else {
    fs.writeFileSync(conf, `[enc]\ntype = webdav\nurl = http://127.0.0.1:${port}/\nvendor = other\n`);
    dest = 'enc:bench-cli';
  }
  const t0 = Date.now();
  // rclone's defaults (4 transfers, 8 checkers): what someone comparing against "the CLI" runs.
  const r = spawnSync(rclone, ['copy', files, dest, '--config', conf], { encoding: 'utf8', timeout: 20 * 60 * 1000 });
  const ms = Date.now() - t0;
  fs.rmSync(dir, { recursive: true, force: true });
  if (r.status !== 0) { fail(`rclone copy baseline failed: ${(r.stderr || '').slice(0, 300)}`); return null; }
  log(`baseline  rclone copy ${count} files (${bytes} bytes) → ${BACKEND}: ${ms} ms (${Math.round(ms / count)} ms/file)`);
  return { ms, count, bytes };
}

function benchReport(report, cli) {
  const step = (report.steps || []).find((s) => s.name.startsWith('perf:'));
  const m = step && /total_ms=(\d+)/.exec(step.detail || '');
  if (!step || !step.ok || !m) { fail(`perf step did not produce a number: ${step ? step.detail : 'missing'}`); return; }
  const fpeMs = Number(m[1]);
  const ratio = fpeMs / Math.max(cli.ms, 1);
  log(`\nbenchmark ${cli.count} small files, backend ${BACKEND}${process.env.ES_FPE_NATIVE ? ', native (iOS-style) upload path' : ''}`);
  log(`  File Provider   ${fpeMs} ms   (${Math.round(fpeMs / cli.count)} ms/file)   ${step.detail}`);
  log(`  rclone copy     ${cli.ms} ms   (${Math.round(cli.ms / cli.count)} ms/file)`);
  log(`  ratio           ${ratio.toFixed(1)}x`);
  log(`soren-metric: fpe_small_files_ms=${fpeMs}`);
  log(`soren-metric: cli_small_files_ms=${cli.ms}`);
  log(`soren-metric: fpe_vs_cli_ratio=${ratio.toFixed(2)}`);
  const max = Number(process.env.ES_FPE_BENCH_MAX_RATIO || 0);
  if (max && ratio > max) fail(`File Provider is ${ratio.toFixed(1)}x slower than rclone copy (limit ${max}x)`);
}

async function main() {
  log('EnterSpaceFiles — File Provider end-to-end suite\n');
  if (process.platform !== 'darwin') skip('not macOS');
  const rclone = sh('/usr/bin/which', ['rclone']).out;
  if (!rclone) skip('rclone is not installed (brew install rclone)');
  if (!fs.existsSync(VARIANT_APP)) {
    skip('the isolated test variant is not installed',
      `Expected ${VARIANT_APP}\nBuild + install it once with: Scripts/build-fskit-test-variant.sh`);
  }
  if (!fs.existsSync(FPE_APPEX)) skip('the installed variant has no EnterSpaceFiles.appex');
  if (!fpeIsIsolated()) {
    fail('the installed variant\'s File Provider still references the PRODUCTION App Group '
      + '(in its binary or as its Info.plist NSExtensionFileProviderDocumentGroup) — it predates '
      + 'the isolation fixes. Rebuild it: Scripts/build-fskit-test-variant.sh');
    process.exit(1);
  }
  // The extension must be ENABLED for the system to run it (NSFileProviderManager
  // answers -2001/-2014 "ApplicationExtensionNotFound" otherwise). That is the
  // owner's one-time switch, keyed to the bundle id, so it survives rebuilds.
  const fpeBid = `${VARIANT_BID}.ReSpaceFiles`;
  const election = sh('/usr/bin/pluginkit', ['-m', '-v', '-i', fpeBid], 10000).out.split('\n')
    .find((l) => l.includes(FPE_APPEX)) || '';
  if (!election.trimStart().startsWith('+') && !election.startsWith('+')) {
    skip('the test variant\'s File Provider extension is not enabled',
      'One-time step (keyed to the bundle id, so it is expected to survive rebuilds):\n'
      + '  System Settings > General > Login Items & Extensions > File Providers >\n'
      + '  turn "Enter Space FSKit Test" on\n'
      + `or, in Terminal:  pluginkit -e use -i ${fpeBid}\n`
      + `pluginkit now says: ${election.trim() || '(not registered)'}`);
  }
  if (!quitVariant()) { fail('could not quit the running test variant'); process.exit(2); }

  const runID = `${Date.now().toString(36)}-${randomBytes(3).toString('hex')}`;
  const serveDir = fs.mkdtempSync(path.join(os.tmpdir(), 'es-fpe-serve-'));
  const port = await freePort();
  // The backend can be stopped and started again mid-run: the offline steps
  // (Keep Offline served by the extension) ask for that over the loopback
  // listener below. Same directory, same port, so the remote is "unreachable"
  // while it is down and unchanged when it returns.
  let serverLog = '';
  let server = null;
  const startBackend = () => {
    if (server) return;
    const serveArgs = BACKEND === 'sftp-crypt'
      ? ['serve', 'sftp', serveDir, '--addr', `127.0.0.1:${port}`, '--user', SFTP_USER, '--pass', SFTP_PASS, '--config', '/dev/null']
      : ['serve', 'webdav', serveDir, '--addr', `127.0.0.1:${port}`, '--config', '/dev/null'];
    const child = spawn(rclone, serveArgs, { stdio: ['ignore', 'ignore', 'pipe'] });
    child.stderr.on('data', (d) => { serverLog += d; });
    child.on('exit', () => { if (server === child) server = null; });
    server = child;
  };
  const stopBackend = () => new Promise((resolve) => {
    const child = server;
    if (!child) { resolve(); return; }
    server = null;
    child.once('exit', () => resolve());
    child.kill('SIGKILL');
  });
  const portOpen = () => new Promise((resolve) => {
    const socket = net.connect({ host: '127.0.0.1', port });
    socket.once('connect', () => { socket.destroy(); resolve(true); });
    socket.once('error', () => resolve(false));
  });
  const waitForPort = async (open) => {
    for (let i = 0; i < 80; i++) {
      if (await portOpen() === open) return true;
      await sleep(250);
    }
    return false;
  };
  const backendControl = async (action) => {
    if (action === 'ping') return true;
    if (action === 'stop') { await stopBackend(); const ok = await waitForPort(false); log(`backend   stopped on request (${ok ? 'port closed' : 'PORT STILL OPEN'})`); return ok; }
    if (action === 'start') { startBackend(); const ok = await waitForPort(true); log(`backend   started on request (${ok ? 'listening' : 'NOT LISTENING'})`); return ok; }
    return false;
  };
  startBackend();

  // Loopback report listener.
  let report = null; let finished = false;
  const profDir = fs.mkdtempSync(path.join(os.tmpdir(), 'es-fpe-prof-'));
  const listener = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', (d) => { chunks.push(d); });
    req.on('end', () => {
      // `/backend/put/<path>`: write the body into the served directory, as
      // another client changing the backend while the app cannot reach it.
      const put = /^\/backend\/put\/(.+)$/.exec(req.url || '');
      if (put) {
        try {
          const relative = decodeURIComponent(put[1]);
          const target = path.resolve(serveDir, relative);
          if (!target.startsWith(path.resolve(serveDir) + path.sep)) throw new Error('outside the served directory');
          fs.mkdirSync(path.dirname(target), { recursive: true });
          fs.writeFileSync(target, Buffer.concat(chunks));
          log(`backend   wrote ${relative} directly (${Buffer.concat(chunks).length} bytes)`);
          res.end('ok');
        } catch (e) { res.statusCode = 500; res.setHeader('Content-Type', 'text/plain; charset=utf-8'); res.end(String(e.message).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`)); }
        return;
      }
      const control = /^\/backend\/(ping|stop|start)$/.exec(req.url || '');
      if (control) {
        backendControl(control[1]).then((ok) => { res.statusCode = ok ? 200 : 500; res.end(ok ? 'ok' : 'failed'); },
          () => { res.statusCode = 500; res.end('failed'); });
        return;
      }
      const m = /^\/profraw\/([\w.%-]+\.profraw)$/.exec(req.url || '');
      if (m) { try { fs.writeFileSync(path.join(profDir, path.basename(m[1])), Buffer.concat(chunks)); } catch (e) { log(`coverage  dropped ${m[1]}: ${e.message}`); } }
      else { try { report = JSON.parse(Buffer.concat(chunks).toString('utf8')); finished = !!report.finished; } catch { /* partial */ } }
      res.end('ok');
    });
  });
  await new Promise((r) => listener.listen(0, '127.0.0.1', r));
  const reportURL = `http://127.0.0.1:${listener.address().port}/report`;

  const cleanup = () => {
    quitVariant();
    sh('/usr/bin/open', ['-W', '-n', '-a', VARIANT_APP, '--args', '-ESQARestore'], 60000);
    try { server?.kill(); } catch { /* gone */ }
    listener.close();
    fs.rmSync(serveDir, { recursive: true, force: true });
  };
  for (const sig of ['SIGINT', 'SIGTERM']) process.on(sig, () => { cleanup(); process.exit(2); });

  for (let i = 0; i < 40; i++) {
    if (BACKEND === 'sftp-crypt') { if (await portOpen()) break; await sleep(250); continue; }
    const r = sh('/usr/bin/curl', ['-sf', '-m', '2', '-o', '/dev/null', '-X', 'PROPFIND', '-H', 'Depth: 0', `http://127.0.0.1:${port}/`]);
    if (r.ok) break;
    await sleep(250);
  }
  log(`backend   rclone serve ${BACKEND === 'sftp-crypt' ? 'sftp (+ crypt layer in the app)' : 'webdav'} ${serveDir} on :${port}`);

  const obscure = (v) => sh(rclone, ['obscure', v]).out.trim();
  const specRemotes = BACKEND === 'sftp-crypt'
    ? [{ name: 'fpetest_sftp', type: 'sftp', host: '127.0.0.1', port, user: SFTP_USER, pass: obscure(SFTP_PASS) },
       { name: REMOTE, type: 'crypt', remote: 'fpetest_sftp:', pass: obscure(CRYPT_PASS), pass2: obscure(CRYPT_SALT) }]
    : [{ name: REMOTE, url: `http://127.0.0.1:${port}/` }];
  const spec = Buffer.from(JSON.stringify({ remotes: specRemotes, fskit: [], fpe: [REMOTE] })).toString('base64');

  // Baseline for the benchmark: the rclone CLI copying the same files to the same backend, through
  // the same crypt layer, before the app is launched so nothing else competes for it.
  let cli = null;
  if (BENCH) cli = benchCli({ rclone, port, count: BENCH, obscure });
  // cfprefsd caches the group defaults; flush so the variant reads what it writes.
  sh('/usr/bin/killall', ['-u', os.userInfo().username, 'cfprefsd'], 5000);
  // The app's own stdout/stderr (rclone, the RC server, the self-test's prints)
  // go to a file next to the served directory: the only place they survive.
  const appLog = path.join(os.tmpdir(), `es-fpe-app-${runID}.log`);
  const launched = sh('/usr/bin/open', ['-n', '--stdout', appLog, '--stderr', appLog, '-a', VARIANT_APP, '--args',
    '-ESQAProvision', spec, '-ESFPESelfTest', runID, '-ESFPERemote', REMOTE,
    '-ESFPEReportURL', reportURL, '-EnterSpaceDebugUnlock', '1',
    // ES_FPE_SOFT_SCALE=0.25 shrinks the soft steps' waits (they run to their full timeout in practice).
    ...(process.env.ES_FPE_SOFT_SCALE ? ['-ESFPESoftScale', process.env.ES_FPE_SOFT_SCALE] : []),
    // ES_FPE_ONLY=offline runs only the set-up steps and those whose name starts with the prefix.
    ...(process.env.ES_FPE_NATIVE ? ['-ESFPENative'] : []),   // extension takes the in-process path iOS uses
    ...(BENCH ? ['-ESFPEBench', String(BENCH)] : []),
    ...((process.env.ES_FPE_ONLY || BENCH) ? ['-ESFPEOnly', process.env.ES_FPE_ONLY || 'perf'] : [])], 30000);
  if (process.env.ES_FPE_ONLY || BENCH) log(`NOTE      filtered run (${BENCH ? 'ES_FPE_BENCH' : 'ES_FPE_ONLY=' + process.env.ES_FPE_ONLY}): not a suite result`);
  if (!launched.ok) { cleanup(); fail(`open(1) failed: ${launched.err}`); process.exit(1); }
  log(`variant   launched (run ${runID}); waiting for the self-test report…`);
  log(`app log   ${appLog}`);

  const deadline = Date.now() + RUN_TIMEOUT_MS;
  let lastSteps = 0;
  while (!finished && Date.now() < deadline) {
    await sleep(1000);
    const n = report?.steps?.length || 0;
    for (const s of (report?.steps || []).slice(lastSteps)) {
      log(`  ${s.ok ? 'PASS' : (s.soft ? 'WARN' : 'FAIL')}  ${s.name}  (${s.ms} ms)${s.ok ? '' : `\n        ${s.detail}`}`);
    }
    lastSteps = n;
    if (!finished && report && !variantRunning().length) break; // app died mid-run
  }

  // Ground truth after the run: everything the test made must be gone again.
  // (With filename encryption the folder name on disk is not `run-<id>`: not checkable from here.)
  const leftovers = BACKEND === 'webdav' && !BENCH && fs.existsSync(path.join(serveDir, `run-${runID}`));
  cleanup();

  if (!report) { fail('no report from the variant (did it launch? check Console for EnterSpace)'); process.exit(1); }
  if (!finished) fail(`the self-test did not finish within ${RUN_TIMEOUT_MS / 60000} min or the app exited early`);
  if (leftovers) fail(`run-${runID}/ is still on the backend after the delete steps`);
  const hard = report.steps.filter((s) => !s.ok && !s.soft);
  const soft = report.steps.filter((s) => !s.ok && s.soft);
  log(`\n${report.steps.length} steps: ${report.steps.filter((s) => s.ok).length} passed, ${hard.length} failed, ${soft.length} warned`);
  log(`domain    ${report.domainURL || '(never resolved)'}`);
  if (hard.length) fail(`${hard.length} step(s) failed`);
  if (BENCH && cli) benchReport(report, cli);
  extensionCoverage(profDir);
  fs.rmSync(profDir, { recursive: true, force: true });
  process.exit(process.exitCode || 0);
}

main().catch((e) => { console.error(e); process.exit(2); });
