#!/usr/bin/env node
// with-vm-lock.mjs — run a command while holding Soren's QA VM lock.
//
//   node with-vm-lock.mjs <label> <command> [args...]
//
// Soren's own VM suites take turns on the single guest through a host lock
// ($TMPDIR/soren-vm.lock). A script that drives the guest outside Soren's `vm: true` path has to
// take the same lock, or it would run its FSKit suite while another suite's tests are using the VM.
// Uses Soren's own implementation (lib/vm.mjs), so stale-lock handling is identical.
import { spawn } from 'node:child_process';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const [label, ...cmd] = process.argv.slice(2);
if (!label || cmd.length === 0) { console.error('usage: with-vm-lock.mjs <label> <command> [args...]'); process.exit(64); }

const sorenDir = process.env.SOREN_DIR || join(homedir(), 'Documents/mine/Personal/Apps/_shared/soren');
const { acquireLock } = await import(pathToFileURL(join(sorenDir, 'lib/vm.mjs')).href);

const lock = await acquireLock(label, { timeoutMs: 3 * 60 * 60_000, log: (m) => console.log(m) });
if (!lock.ok) {
  console.log(`soren-skip: the QA VM stayed busy (${lock.owner?.label || 'another suite'}); not run`);
  process.exit(0);
}
const child = spawn(cmd[0], cmd.slice(1), { stdio: 'inherit', env: { ...process.env, SOREN_VM_LOCKED: '1' } });
const done = (code) => { lock.release(); process.exit(code ?? 1); };
child.on('exit', (code, signal) => done(signal ? 1 : code));
for (const sig of ['SIGINT', 'SIGTERM']) process.on(sig, () => { child.kill(sig); });
