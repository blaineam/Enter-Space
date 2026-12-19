// Run: node --test internal/ui/web/freetier.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const src = readFileSync(new URL('./freetier.js', import.meta.url), 'utf8');
const ctx = { h() {} };
vm.createContext(ctx);
vm.runInContext(src.replace(/^'use strict';/, '') + '\nthis.f = { hasFeature, freeAccountState, waitText };', ctx);
const { hasFeature, freeAccountState, waitText } = ctx.f;

test('"all" covers every feature, a named feature covers only itself', () => {
  assert.equal(hasFeature({ features: ['all'] }, 'remotes'), true);
  assert.equal(hasFeature({ features: ['sync'] }, 'remotes'), false);
  assert.equal(hasFeature({ features: ['sync'] }, 'sync'), true);
  assert.equal(hasFeature(null, 'sync'), false);
});

test('free account: the pinned one is marked, others can be picked only after the cooldown', () => {
  const now = Date.parse('2026-12-18T12:00:00Z');
  const tier = { freeRemote: 'drive' };
  const own = freeAccountState(tier, { features: [] }, 'drive', now);
  assert.equal(own.isFree, true);
  assert.equal(own.canPick, false);
  assert.equal(freeAccountState(tier, { features: [] }, 's3', now).canPick, true);
  const locked = { freeRemote: 'drive', freeChangeAt: '2026-12-18T15:00:00Z' };
  const st = freeAccountState(locked, { features: [] }, 's3', now);
  assert.equal(st.canPick, false);
  assert.equal(st.wait, 3 * 3600 * 1000);
  assert.equal(waitText(st.wait), '3 h');
  assert.equal(waitText(20 * 60000), '20 min');
});

test('a licence with more remotes hides the free-account UI', () => {
  assert.equal(freeAccountState({ freeRemote: 'a' }, { features: ['all'] }, 'b', 0).applies, false);
});
