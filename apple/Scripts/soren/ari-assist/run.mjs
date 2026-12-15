#!/usr/bin/env node
// run.mjs — the Soren `ari-assist` suite: Enter Space's Inline Assist (⌘I) through a REAL Ari, in the
// macOS QA VM.
//
//   ENTER_SPACE_ROOT="$PWD" node Scripts/soren/ari-assist/run.mjs       (or: soren run … ari-assist)
//
// What it proves: Enter Space's EditorAssistService POSTs the selection + instruction to Ari's Local
// Inference API (127.0.0.1:8765, bearer token, OpenAI shape), Ari routes it to a model and answers, and
// the editor applies the rewritten text. The "model" is Ari's own "OpenAI-compatible server" provider
// pointed at stub-openai-server.mjs (uppercases the selection), so the loop is offline, needs no
// provider key or Apple Intelligence, and the tests assert exact text.
//
// Flow (same shape as Soren's `vm: true` path in _shared/soren/lib/vm.mjs, plus a second app):
//   host   1. xcodebuild build        Ari.xcodeproj / scheme Ari / macOS, ad hoc, no sandbox, no
//                                      provisioned entitlements (the guest has no profile)
//          2. xcodebuild build-for-testing  EnterSpace, the ui-macos isolated .uitest identity
//          3. take the QA VM lock; rsync Ari.app + the stub + the test products to the guest
//   guest  4. start the stub (guest node) on 127.0.0.1:18765
//          5. launch Ari in the desktop session with -LocalAPI_Enabled YES, ARI_LOCAL_API_TOKEN=<random>
//             and its OpenAI-compatible endpoint seeded through launch arguments; wait for /v1/health,
//             check /v1/models lists the stub model, run one curl chat completion as a smoke test
//          6. xcodebuild test-without-building:
//               EnterSpaceTests/EditorAssistAriRoundTripTests   (service → Ari → stub, exact text, 401)
//               EnterSpaceUITests/InlineAssistAriUITests        (⌘I, prompt bar, Accept, buffer)
//             with TEST_RUNNER_ES_ARI_QA_{ENDPOINT,TOKEN,MODEL} so the tests run instead of skipping
//          7. quit Ari + the stub, print their logs, pull the .xcresult back
//
// Exit: xcodebuild's code; 0 tests or a skipped round-trip class is a failure. A missing Ari checkout,
// an unreachable VM or a busy lock prints `soren-skip:` (Soren reports SKIP, never PASS).
// ES_ARI_QA_REUSE_BUILDS=1 skips the two host builds when their products exist (iterating on the guest
// side). ARI_ROOT overrides the Ari checkout (default ~/Documents/mine/Personal/Apps/Ari/Ari).

import { spawn, spawnSync } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { existsSync, mkdirSync, rmSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(process.env.ENTER_SPACE_ROOT || join(HERE, '../../..'));
const ARI = resolve(process.env.ARI_ROOT || join(homedir(), 'Documents/mine/Personal/Apps/Ari/Ari'));
const SOREN_DIR = process.env.SOREN_DIR || join(homedir(), 'Documents/mine/Personal/Apps/_shared/soren');
const XCODE = '/Applications/Xcode.app/Contents/Developer';
const env = { ...process.env, DEVELOPER_DIR: process.env.DEVELOPER_DIR || XCODE };

const log = (m) => console.log(`[ari-assist] ${m}`);
const skip = (why) => { console.log(`soren-skip: ${why}`); process.exit(0); };
const shq = (s) => `'${String(s).replace(/'/g, `'\\''`)}'`;

if (!existsSync(join(SOREN_DIR, 'lib/vm.mjs'))) skip(`Soren not found at ${SOREN_DIR} (set SOREN_DIR)`);
const vm = await import(pathToFileURL(join(SOREN_DIR, 'lib/vm.mjs')).href);
const { xcodeTestCounts } = await import(pathToFileURL(join(SOREN_DIR, 'lib/runners.mjs')).href);
if (!existsSync(join(ARI, 'Ari.xcodeproj'))) skip(`no Ari checkout at ${ARI} (set ARI_ROOT)`);
if (!existsSync(join(ROOT, 'EnterSpace.xcodeproj'))) { console.error(`not an Enter Space checkout: ${ROOT}`); process.exit(2); }

// Soren's per-checkout DerivedData naming (runners.mjs derivedDataPath / checkoutTag).
const tag = ROOT.startsWith(join(homedir(), 'Documents') + '/') ? '' : `-wt-${createHash('sha1').update(ROOT).digest('hex').slice(0, 8)}`;
const DD_ES = `/tmp/soren-dd-enter-space-ari-assist${tag}`;
const DD_ARI = `/tmp/soren-dd-enter-space-ari-assist-ari${tag}`;
const ARI_APP = join(DD_ARI, 'Build/Products/Debug/Ari.app');
const REUSE = process.env.ES_ARI_QA_REUSE_BUILDS === '1';

// The isolated .uitest identity exactly as the ui-macos suite builds it (build settings only).
const sorenConfig = (await import(pathToFileURL(join(ROOT, 'Scripts/soren/soren.config.mjs')).href)).default;
const UITEST_SETTINGS = sorenConfig.suites['ui-macos'].extraArgs.filter((a) => /^[A-Za-z0-9_]+=/.test(a));   // `SETTING=value`, incl. ES_TEST_BID_<Target>=…

const STUB_PORT = 18765, ARI_PORT = 8765, ENDPOINT_ID = 'esqa', STUB_MODEL = 'upper';
const ARI_MODEL = `OpenAI-Compatible::${ENDPOINT_ID}::${STUB_MODEL}`;   // "<Provider>::<endpoint id>::<model>"
const TOKEN = 'ari-' + randomBytes(32).toString('hex');
// ES_ARI_QA_ONLY="A/B,C/D" narrows (or widens, e.g. to a ui-macos test for comparison) the guest selection.
const SELECTION = (process.env.ES_ARI_QA_ONLY ? process.env.ES_ARI_QA_ONLY.split(',')
  : ['EnterSpaceTests/EditorAssistAriRoundTripTests', 'EnterSpaceUITests/InlineAssistAriUITests']).map((t) => `-only-testing:${t.trim()}`);

function run(cmd, args, { cwd, timeoutMs } = {}) {
  return new Promise((res) => {
    let out = '';
    const child = spawn(cmd, args, { cwd, env, stdio: ['ignore', 'pipe', 'pipe'] });
    const timer = timeoutMs ? setTimeout(() => child.kill('SIGTERM'), timeoutMs) : null;
    const onData = (d) => { const s = d.toString(); out += s; process.stdout.write(s); };
    child.stdout.on('data', onData); child.stderr.on('data', onData);
    child.on('error', (e) => { out += `${cmd}: ${e.message}\n`; });
    child.on('close', (code) => { if (timer) clearTimeout(timer); res({ code: code ?? 1, out }); });
  });
}

// ---- 1. Ari (host build) ----------------------------------------------------------------------------
async function buildAri() {
  if (REUSE && existsSync(ARI_APP)) { log(`reusing ${ARI_APP}`); return; }
  log(`building Ari for macOS from ${ARI}`);
  const t0 = Date.now();
  const r = await run('xcodebuild', ['build', '-project', join(ARI, 'Ari.xcodeproj'), '-scheme', 'Ari', '-configuration', 'Debug',
    '-destination', 'platform=macOS,arch=arm64', '-derivedDataPath', DD_ARI,
    // Ad hoc, no provisioning: the guest has no profile, and AMFI kills a build that carries
    // profile-bound entitlements (iCloud, keychain groups, Siri, push). No sandbox either, so the
    // stub endpoint and the API port need no synthesized network entitlements.
    'CODE_SIGNING_ALLOWED=YES', 'CODE_SIGN_STYLE=Manual', 'CODE_SIGN_IDENTITY=-', 'CODE_SIGN_ENTITLEMENTS=',
    'PROVISIONING_PROFILE_SPECIFIER=', 'DEVELOPMENT_TEAM=', 'ENABLE_APP_SANDBOX=NO', 'ENABLE_HARDENED_RUNTIME=NO',
    'ONLY_ACTIVE_ARCH=YES',
    // Ari's packages carry build plugins and macros; its own QA and release builds trust them the same way.
    '-skipMacroValidation', '-skipPackagePluginValidation'], { cwd: ARI });
  log(`Ari build: exit ${r.code} in ${Math.round((Date.now() - t0) / 1000)}s`);
  if (r.code !== 0 || !existsSync(ARI_APP)) { console.error(`Ari build failed (exit ${r.code}); no ${ARI_APP}`); process.exit(1); }
}

// ---- 2. Enter Space tests (host build-for-testing) ----------------------------------------------------
async function buildEnterSpace() {
  if (REUSE && vm.findXctestrun(DD_ES)) { log(`reusing ${vm.findXctestrun(DD_ES)}`); return; }
  log('building Enter Space for testing (ui-macos .uitest identity)');
  const t0 = Date.now();
  const args = vm.hostBuildArgs({ projFlag: '-project', projPath: join(ROOT, 'EnterSpace.xcodeproj'), scheme: 'EnterSpace',
    destination: 'platform=macOS,arch=arm64', signArgs: ['CODE_SIGNING_ALLOWED=NO'], dd: DD_ES, coverage: false,
    extraArgs: UITEST_SETTINGS });   // no -only-testing here: the xctestrun stays unfiltered, selection happens in the guest
  const r = await run('xcodebuild', args, { cwd: ROOT });
  log(`Enter Space build-for-testing: exit ${r.code} in ${Math.round((Date.now() - t0) / 1000)}s`);
  if (r.code !== 0 || !vm.findXctestrun(DD_ES)) { console.error('Enter Space build-for-testing failed'); process.exit(1); }
}

await buildAri();
await buildEnterSpace();
const xctestrun = vm.findXctestrun(DD_ES);

// ---- 3. the guest -------------------------------------------------------------------------------------
const cfg0 = vm.resolveVmConfig(true, process.env);
if (!existsSync(cfg0.key)) skip(`no QA VM key at ${cfg0.key}`);
const found = vm.ensureHost(cfg0);
if (found.error) skip(found.error);
const c = found.cfg;
const sshT = [...vm.sshBaseArgs(c), vm.target(c)];
const ssh = (cmd, timeout = 60_000) => spawnSync('ssh', [...sshT, cmd], { encoding: 'utf8', timeout, env });
const sshStream = (cmd, timeoutMs) => run('ssh', [...sshT, cmd], { timeoutMs });
log(`QA VM: ${vm.target(c)}`);

const lock = await vm.acquireLock('Enter Space/ari-assist', { timeoutMs: c.lockTimeoutMs, log });
if (!lock.ok) skip(`the QA VM stayed busy (${lock.owner?.label || 'another suite'}); not run`);

const G_HOME = `/Users/${c.user}`, G_QA = `${G_HOME}/qa/ari-assist`, G_TOOLS = `${G_HOME}/qa/tools`;
const G_ARI_BIN = `${G_QA}/Ari.app/Contents/MacOS/Ari`;
const stopAll = `pkill -f ${shq(G_QA + '/Ari.app')}; pkill -f stub-openai-server.mjs; ${vm.stopWatcherCommand}`;
const stamp = new Date().toISOString().replace(/[-:T]/g, '').slice(0, 14) + '-' + process.pid;
const runDir = `${G_HOME}/qa/run-${stamp}`;
let cleaned = false;
const cleanup = () => {
  if (cleaned) return; cleaned = true;
  spawnSync('ssh', [...vm.sshBaseArgs(c, { connectTimeoutS: 5 }), vm.target(c), stopAll + '; ' + vm.guestKillCommand(runDir)], { timeout: 20_000 });
  lock.release();
};
process.on('exit', cleanup);
for (const [sig, code] of [['SIGINT', 130], ['SIGTERM', 143]]) process.on(sig, () => { cleanup(); process.exit(code); });

// The UI test needs a live, UNLOCKED desktop session: a locked one raises no window, every query times
// out and the app dies inside XCTest's snapshot code (seen 2026-10-21 — the guest's screen-saver idle
// timer had locked the session after 20 idle minutes despite the "Never" provisioning setting). Same
// check as Scripts/fskit-tests/run-in-vm.sh; recovery is documented in Documentation/AriAssistQA.md.
const lockedCount = (ssh('ioreg -a -n Root -d1 2>/dev/null | plutil -p - 2>/dev/null | grep -c \'"CGSSessionScreenIsLocked" => true\'; true').stdout || '').trim();
if (lockedCount === '1') skip('the QA VM\'s screen is locked: unlock it (or restart loginwindow so auto-login returns) and set the screen saver to Never — see Documentation/AriAssistQA.md');

const rsyncE = vm.rsyncSshArg(c);
async function sync(from, to) {
  const r = await run('rsync', ['-a', '--delete', '-e', rsyncE, '--rsync-path', `mkdir -p ${shq(to)} && rsync`, from + '/', `${vm.target(c)}:${to}/`], { timeoutMs: 20 * 60_000 });
  if (r.code !== 0) { console.error(`rsync to the guest failed (exit ${r.code})`); process.exit(1); }
}
ssh(stopAll);
log('syncing Ari.app, the stub and the test products to the guest');
await sync(ARI_APP, `${G_QA}/Ari.app`);
spawnSync('scp', ['-q', ...vm.sshBaseArgs(c), join(HERE, 'stub-openai-server.mjs'), `${vm.target(c)}:${G_QA}/`], { timeout: 30_000 });
await sync(vm.productsDir(DD_ES), vm.productsDir(DD_ES));

// 4. the stub
const stub = ssh(`cd ${G_QA} && : > stub.log && { nohup ${G_HOME}/qa/bin/node ${G_QA}/stub-openai-server.mjs ${STUB_PORT} >> stub.log 2>&1 & } ; sleep 1; curl -s -m 3 http://127.0.0.1:${STUB_PORT}/v1/models`);
if (!/"id":"upper"/.test(stub.stdout || '')) { console.error(`the stub did not come up in the guest: ${stub.stdout} ${stub.stderr}`); process.exit(1); }
log(`stub up on 127.0.0.1:${STUB_PORT}`);

// 5. Ari, in the desktop session as the QA user, API on, token pinned, the stub as its endpoint.
//    A sandboxed guest build ignores `defaults write` from ssh, so everything travels as -Key Value
//    launch arguments (the argument domain accepts plist fragments: `<data>` for the endpoint list).
const endpoints = Buffer.from(JSON.stringify([{ id: ENDPOINT_ID, label: 'Soren QA stub', baseURL: `http://127.0.0.1:${STUB_PORT}/v1`, nativeTools: false, cachedModels: [STUB_MODEL] }])).toString('base64');
const ariArgs = ['-LocalAPI_Enabled', 'YES', '-LocalAPI_Port', String(ARI_PORT), '-LocalAPI_AllowTailnet', 'NO',
  '-OpenAICompatible_Endpoints', `<data>${endpoints}</data>`, '-SelectedOpenAICompatibleModel', `${ENDPOINT_ID}::${STUB_MODEL}`,
  '-UseSelectedModel', 'YES', '-SelectedCloudProvider', 'OpenAI-Compatible', '-AppleLanguages', '(en)'];
const ariEnv = `ARI_LOCAL_API_TOKEN=${shq(TOKEN)} ARI_TEST_SANDBOX=1 DEVELOPER_DIR=${shq(vm.GUEST_DEVELOPER_DIR)}`;
const launch = `cd ${G_QA} && : > ari.log && { nohup sudo launchctl asuser $(id -u) sudo -u ${c.user} -H env ${ariEnv} ${shq(G_ARI_BIN)} ${ariArgs.map(shq).join(' ')} >> ari.log 2>&1 & }`;
const auth = `-H ${shq('Authorization: Bearer ' + TOKEN)}`;
const health = `http://127.0.0.1:${ARI_PORT}/v1/health`;
const wait = `for i in $(seq 1 90); do [ "$(curl -s -m 3 -o /dev/null -w '%{http_code}' ${auth} ${health})" = 200 ] && break; sleep 1; done; curl -s -m 3 ${auth} ${health}; echo; echo MODELS; curl -s -m 5 ${auth} http://127.0.0.1:${ARI_PORT}/v1/models`;
log('launching Ari in the guest');
const up = ssh(`${launch}; ${wait}`, 150_000);
const healthy = /"status"\s*:\s*"ok"/.test(up.stdout || '');
const listed = (up.stdout || '').includes(`"${ARI_MODEL}"`);
log(`Ari health: ${healthy ? 'ok' : 'NOT ANSWERING'}; catalog lists ${ARI_MODEL}: ${listed}`);
if (!healthy || !listed) {
  console.log(up.stdout?.slice(-1500) || ''); console.log(ssh(`tail -n 80 ${G_QA}/ari.log; echo; pgrep -lf Ari.app`).stdout);
  console.error(healthy ? 'Ari came up but its catalog lacks the stub model (endpoint seeding failed)' : `Ari's Local Inference API never answered on ${ARI_PORT}`);
  process.exit(1);
}
const smokeBody = JSON.stringify({ model: ARI_MODEL, messages: [{ role: 'user', content: 'ping from soren' }], stream: false });
const smoke = ssh(`curl -s -m 60 ${auth} -H 'Content-Type: application/json' -d ${shq(smokeBody)} http://127.0.0.1:${ARI_PORT}/v1/chat/completions`, 90_000);
if (!(smoke.stdout || '').includes('PING FROM SOREN')) {
  console.log(smoke.stdout); console.log(ssh(`tail -n 60 ${G_QA}/ari.log; echo STUB; tail -n 20 ${G_QA}/stub.log`).stdout);
  console.error('curl smoke test: Ari did not relay a chat completion to the stub'); process.exit(1);
}
log('curl smoke test through Ari → stub: ok');

// 6. the tests. System prompts (Automation / notifications) over the app are pressed Allow by the
//    same watcher Soren's vm path uses; the guest already has vmprep from earlier runs.
if (c.dismissDialogs) {
  const watcher = `# soren-dialog-watch\nL=${G_HOME}/qa/dialog-watch.log; : > $L\nwhile :; do R=$(${G_TOOLS}/vmprep ax-click '${vm.DIALOG_BUTTONS}' 20 '${vm.DIALOG_OWNERS}' 2>/dev/null) && echo "$(date +%T) $R" >> $L; sleep 1; done`;
  ssh(`test -x ${G_TOOLS}/vmprep && { nohup sudo launchctl asuser $(id -u) bash -c ${shq(watcher)} >/dev/null 2>&1 & }; true`);
}
const testEnv = { TEST_RUNNER_ES_ARI_QA_ENDPOINT: `http://127.0.0.1:${ARI_PORT}`, TEST_RUNNER_ES_ARI_QA_TOKEN: TOKEN, TEST_RUNNER_ES_ARI_QA_MODEL: ARI_MODEL };
const exports_ = Object.entries(testEnv).map(([k, v]) => `export ${k}=${shq(v)}`).join('; ');
log('running test-without-building in the guest');
const t = await sshStream(`${exports_}; ${vm.guestTestCommand({ runDir, xctestrun, selection: SELECTION, diagMode: 'never', coverage: false })}`, c.timeoutMs);
let out = t.out.replace(/\*\* TEST EXECUTE (SUCCEEDED|FAILED) \*\*/g, '** TEST $1 **');
let code = t.code;

// 7. tear down, logs, result bundle
ssh(stopAll);
const tails = ssh(`echo '--- ari.log (tail)'; tail -n 40 ${G_QA}/ari.log; echo '--- stub.log'; cat ${G_QA}/stub.log; echo '--- dialogs'; cat ${G_HOME}/qa/dialog-watch.log 2>/dev/null`).stdout || '';
console.log(tails);
const resultBundle = join(DD_ES, `soren-ari-assist-${stamp}.xcresult`);
rmSync(resultBundle, { recursive: true, force: true }); mkdirSync(resultBundle, { recursive: true });
const pull = await run('rsync', ['-a', '-e', rsyncE, `${vm.target(c)}:${runDir}/result.xcresult/`, resultBundle + '/'], { timeoutMs: 10 * 60_000 });
if (pull.code === 0) log(`result bundle: ${resultBundle}`); else { rmSync(resultBundle, { recursive: true, force: true }); log('could not pull the result bundle'); }
ssh(vm.guestPruneCommand('qa', c.keepRuns));

({ code, out } = vm.failIfNoTests(code, out, xcodeTestCounts(out)));
if (code === 0 && /Test Case '-\[EnterSpaceTests\.EditorAssistAriRoundTripTests [^\]]+\]' skipped/.test(out)) {
  console.log('** TEST FAILED **\nsoren: the round-trip tests SKIPPED (the QA env did not reach the test host)');
  code = 1;
}
if (!/Executed \d+ tests?/.test(out) && code === 0) code = 1;
log(code === 0 ? 'green' : `exit ${code}`);
process.exit(code);
