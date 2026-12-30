// Which release-gate suites run in which GitHub job, and which only the Mac can run.
//   node plan.mjs plan <Enter Space checkout>          → fails when a gate suite has no group (a new one): give it a place here
//   node plan.mjs summary <Enter Space checkout> <dir> → one table of every group's results; fails unless every gate suite passed
import { appendFileSync, existsSync, readdirSync, readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

// Suites marked + run too but aren't in a release gate today.
export const GROUPS = {
  go: ['unit', 'ui', 'cross-vet'],
  'go-e2e': ['e2e'],
  rclone: ['go-bridge', 'upload-durability', 'client-cert-mtls'],
  'rclone-cov': ['rclone-fork-cov'],
  core: ['+core', '+worker', '+worker-syntax'],
  android: ['android'],
  mounts: ['real-mounts'],
  'mac-tools': ['apple-compat', 'sync-engine', 'client-cert-e2e', '+mount-helper'],
  'mac-unit': ['macos-unit'],
  iphone: ['ios-unit'],
  'iphone-ui': ['ui-ios'],
  ipad: ['ui-ipad'],
  tvos: ['tvos-unit', 'ui-tvos'],
  photos: ['photos-restore'],
  watch: ['+watchos-build', '+ui-watchos'],
};
// The File Provider and FSKit suites need the signed test variant and a consent in System Settings, ari-assist needs a
// second app beside this one, and ui-macos needs its own signed identity in the Mac's test machine.
export const MAC_ONLY = ['fpe', 'fskit', 'fskit-vm', 'ari-assist', 'ui-macos'];

const [cmd, root, dir] = process.argv.slice(2);
process.env.ENTER_SPACE_ROOT ||= resolve(root, 'apple');
const load = async (p) => (await import(pathToFileURL(resolve(root, p)).href)).default;
const gates = [await load('go/soren.config.mjs'), await load('apple/Scripts/soren/soren.config.mjs')];
const gate = gates.flatMap((c) => c.release.requireGreen);
const placed = Object.values(GROUPS).flat().map((s) => s.replace('+', ''));

if (cmd === 'plan') {
  const lost = gate.filter((s) => !placed.includes(s) && !MAC_ONLY.includes(s));
  if (lost.length) { console.error(`::error::no group runs: ${lost.join(', ')} (see .github/qa/plan.mjs)`); process.exit(1); }
  // Blank = every group.
  const groups = (process.env.QA_GROUPS || '').trim() || Object.keys(GROUPS).join(' ');
  const bad = groups.split(/\s+/).filter((g) => !GROUPS[g]);
  if (bad.length) { console.error(`::error::no such group: ${bad.join(', ')}`); process.exit(1); }
  appendFileSync(process.env.GITHUB_OUTPUT, `groups= ${groups} \nall=${!(process.env.QA_GROUPS || '').trim()}\n`);
  console.log(groups);
} else if (cmd === 'summary') {
  const seen = new Map();
  for (const d of existsSync(dir) ? readdirSync(dir).flatMap((d) => [d, join(d, 'apple')]) : []) {
    const f = join(dir, d, 'soren-results.json');
    if (!existsSync(f)) continue;
    const j = JSON.parse(readFileSync(f, 'utf8'));
    for (const s of j.suites || j.results || []) seen.set(s.name, s);
  }
  let bad = 0;
  const rows = [...new Set([...gate.filter((s) => !MAC_ONLY.includes(s)), ...placed])].map((s) => {
    const r = seen.get(s);
    const state = !r ? 'NO RESULT' : r.skipped ? 'SKIPPED' : r.ok ? 'PASS' : 'FAIL';
    if (state !== 'PASS') bad++;
    return `| ${s} | ${state} | ${String(r?.summary || '').replace(/[|\n]/g, ' ').slice(0, 300)} | ${r ? Math.round((r.ms || 0) / 6000) / 10 : ''} |`;
  });
  const text = `### Enter Space QA on GitHub\n\n| suite | result | detail | minutes |\n|---|---|---|---|\n${rows.join('\n')}\n\nOnly on the Mac: ${MAC_ONLY.join(', ')}\n`;
  console.log(text);
  if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, text);
  process.exit(bad ? 1 : 0);
}
