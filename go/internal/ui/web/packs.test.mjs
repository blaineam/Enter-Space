// Run: node --test internal/ui/web/packs.test.mjs
// The paid-pack screens must carry the optional-support note in all nine languages.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const src = readFileSync(new URL('./packs.js', import.meta.url), 'utf8');
const ctx = { navigator: { language: 'en-US' }, document: { addEventListener() {} }, h() {} };
vm.createContext(ctx);
vm.runInContext(src.replace(/^'use strict';/, '') + '\nthis.__n = SUPPORT_NOTE; this.__t = supportNoteText; this.__x = extrasOf; this.__i = invertPick;', ctx);
const notes = ctx.__n;

test('support note exists in the nine shipped languages and each differs', () => {
  const langs = ['en', 'de', 'es', 'fr', 'it', 'ja', 'ko', 'pt-BR', 'zh-Hans'];
  assert.deepEqual(Object.keys(notes).sort(), langs.slice().sort());
  assert.equal(new Set(Object.values(notes)).size, 9);
  for (const l of langs) assert.ok(notes[l].length > 60, l);
});

test('every note says the same things: optional, 24+ apps, the app keeps working', () => {
  for (const [l, n] of Object.entries(notes)) assert.match(n, /24/, l);
  assert.match(notes.en, /the app keeps working either way\.$/);
});

test('language choice follows the browser, falling back to English', () => {
  const t = ctx.__t;
  assert.equal(t('de-AT'), notes.de);
  assert.equal(t('pt-PT'), notes['pt-BR']);
  assert.equal(t('zh-TW'), notes['zh-Hans']);
  assert.equal(t('ja'), notes.ja);
  assert.equal(t('sv'), notes.en);
});

test('every paid screen draws the note and a locked screen exists', () => {
  assert.ok((src.match(/supportNote\(\)/g) || []).length >= 4);
  assert.match(src, /e\.status === 402/);
});

test('Doppel selection helpers: extras, invert, and a full invert twice is a no-op', () => {
  const groups = [
    { files: [{ path: 'a', keep: true }, { path: 'b' }, { path: 'c' }] },
    { files: [{ path: 'd', keep: true }, { path: 'e' }] },
  ];
  assert.deepEqual([...ctx.__x(groups)].sort(), ['b', 'c', 'e']);
  const inv = ctx.__i(groups, new Set(['b', 'c', 'e']));
  assert.deepEqual([...inv].sort(), ['a', 'd']);
  assert.deepEqual([...ctx.__i(groups, inv)].sort(), ['b', 'c', 'e']);
  assert.deepEqual([...ctx.__i(groups, new Set())].sort(), ['a', 'b', 'c', 'd', 'e']);
});

test('plan prices: savings and lifetime maths come from the service prices', () => {
  const src2 = readFileSync(new URL('./plans.js', import.meta.url), 'utf8');
  const c = { navigator: { language: 'en-US' }, window: {} };
  vm.createContext(c);
  vm.runInContext(src2.replace(/^'use strict';/, '') + '\nthis.__p = { planMoney, yearlySaving, lifetimeYears, priceRange };', c);
  const p = c.__p;
  assert.equal(p.yearlySaving(1000, 5000), 58);      // 12 x 10.00 = 120.00 vs 50.00
  assert.equal(p.yearlySaving(0, 5000), 0);           // unknown price claims nothing
  assert.equal(p.yearlySaving(100, 1300), 0);         // never a negative saving
  assert.equal(p.lifetimeYears(15000, 5000), 3);
  assert.equal(p.lifetimeYears(0, 5000), 0);
  assert.equal(p.planMoney(0, 'USD', 'en-US'), '');
  assert.equal(p.planMoney(5000, 'USD', 'en-US'), '$50.00');
  const r = p.priceRange([{ price_cents: 1000, currency: 'USD' }, { price_cents: 15000 }, { price_cents: null }]);
  assert.deepEqual([r.lo, r.hi, r.currency], [1000, 15000, 'USD']);
  assert.equal(p.priceRange([{}]), null);
});

test('each plan states its own terms: only a plan with free days promises them', () => {
  const c = { navigator: { language: 'en-US' }, window: {} };
  vm.createContext(c);
  vm.runInContext(readFileSync(new URL('./plans.js', import.meta.url), 'utf8').replace(/^'use strict';/, '') + '\nthis.__t = planTerms; this.__d = trialDays;', c);
  const now = new Date(2026, 11, 31, 15).getTime();
  const yearly = { plan: 'yearly', free_trial_days: 7, price_cents: 4999, currency: 'USD' };
  const monthly = { plan: 'monthly', free_trial_days: 0, price_cents: 999, currency: 'USD' };
  assert.equal(c.__t('yearly', yearly, now, 'en-US'), 'You pay nothing today. On January 7 it is $49.99 for a year, unless you cancel before then. Enter Space reminds you two days earlier.');
  const m = c.__t('monthly', monthly, now, 'en-US');
  assert.match(m, /^\$9\.99 today/);
  assert.match(m, /no free trial on this plan/);
  assert.equal(c.__d(monthly), 0);
  assert.equal(c.__d(undefined), 0);
  assert.match(c.__t('lifetime-owner', { price_cents: 14999, currency: 'USD' }, now, 'en-US'), /^One payment of \$149\.99/);
  // Without a price nothing is invented.
  assert.doesNotMatch(c.__t('yearly', { free_trial_days: 7 }, now, 'en-US'), /undefined|NaN|\$/);
  assert.doesNotMatch(c.__t('monthly', {}, now, 'en-US'), /undefined|NaN|\$|nothing today/);
});

test('a running trial says when it is charged, and the banner waits for the last two days', () => {
  const read = (f) => readFileSync(new URL(f, import.meta.url), 'utf8').replace(/^'use strict';/, '');
  const c = { navigator: { language: 'en-US' }, window: {} };
  vm.createContext(c);
  vm.runInContext(read('./plans.js') + read('./freetier.js') + '\nthis.__x = trialText; this.__s = trialEndsSoon;', c);
  const now = new Date(2026, 11, 31, 15).getTime(), day = 24 * 3600 * 1000;
  const t = { ends: new Date(now + 7 * day).toISOString(), priceCents: 4999, currency: 'USD' };
  assert.equal(c.__x(t, now, 'en-US'), 'Your free days end on Thursday, January 7. $49.99 is charged then, unless you cancelled.');
  assert.equal(c.__x(t, now + 8 * day, 'en-US'), '');
  assert.equal(c.__x(null, now, 'en-US'), '');
  assert.equal(c.__s(t, now + 4 * day), false);
  assert.equal(c.__s(t, now + 5 * day + 1), true);
  assert.equal(c.__s(t, now + 7 * day), false);
  assert.equal(c.__s(undefined, now), false);
});
