// Run: node --test internal/ui/web/play.test.mjs
// The Google Play edition: draws its whole window in a stand-in DOM, with the answers the daemon
// gives there, and reads every sentence. The daemon's own refusals: internal/daemon/play_test.go.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { BUYING } from '../../../../android/tools/play-words.mjs';

const read = (f) => readFileSync(new URL('./' + f, import.meta.url), 'utf8');
// The same two steps as playPage in ui.go.
const PLAY_PAGE = read('index.html').replace(/[ \t]*<!--full-->[\s\S]*?<!--\/full-->\n?/g, '').replace(/[ \t]*<!--play\n([\s\S]*?)[ \t]*play-->\n?/g, '$1');
// Repeated until stable, so no comment can be left behind by a removal.
const noComments = (s) => { let out = s, prev; do { prev = out; out = out.replace(/<!--[\s\S]*?-->/g, ''); } while (out !== prev); return out; };
const FULL_PAGE = noComments(read('index.html'));
const SCRIPTS = { play: ['app.js', 'play.js'], direct: ['app.js', 'packs.js', 'freetier.js', 'plans.js'] };

// ---------- a stand-in for the few DOM calls the window makes ----------
class Node { constructor() { this.kids = []; } }
class Text extends Node { constructor(t) { super(); this.t = t; } get textContent() { return this.t; } }
class El extends Node {
  constructor(tag, attrs = {}) {
    super(); this.tag = tag; this.attrs = attrs; this.on = {}; this.style = {}; this.dataset = {}; this.value = attrs.value || ''; this.checked = false;
    const el = this;
    this.classList = {
      list: () => (el.attrs.class || '').split(' ').filter(Boolean),
      contains(c) { return this.list().includes(c); },
      toggle(c, on = !this.contains(c)) { el.attrs.class = [...this.list().filter((x) => x !== c), ...(on ? [c] : [])].join(' '); },
      add(c) { this.toggle(c, true); }, remove(c) { this.toggle(c, false); },
    };
  }
  set className(v) { this.attrs.class = v; } get className() { return this.attrs.class || ''; }
  get textContent() { return this.kids.map((k) => k.textContent).join(' '); } set textContent(t) { this.kids = [new Text(t)]; }
  set placeholder(v) { this.attrs.placeholder = v; }
  get firstChild() { return this.kids[0]; }
  get options() { return this.all((e) => e.tag === 'option'); } get selectedOptions() { return this.options.filter((o) => o.value === this.value); }
  append(...k) { this.kids.push(...k); } appendChild(k) { this.kids.push(k); } replaceChildren(...k) { this.kids = k.map((x) => (x instanceof Node ? x : new Text(String(x)))); }
  setAttribute(k, v) { this.attrs[k] = v; } getAttribute(k) { return this.attrs[k] ?? null; }
  addEventListener(n, f) { (this.on[n] ||= []).push(f); } focus() {} select() {} click() { for (const f of this.on.click || []) f({}); }
  querySelector(q) { return q.split(' ').reduce((at, t) => at && at.all((e) => e.tag === t)[0], this); }
  showModal() { this.open = true; } close() { this.open = false; }
  all(want) { return this.kids.flatMap((k) => (k instanceof El ? [...(want(k) ? [k] : []), ...k.all(want)] : [])); }
  // Everything a person can read or have read to them, hidden parts left out.
  shown() {
    if (this.classList.contains('hidden')) return [];
    return [...['placeholder', 'title', 'aria-label', 'href'].map((a) => this.attrs[a]).filter(Boolean), ...this.kids.flatMap((k) => (k instanceof El ? k.shown() : [k.textContent]))];
  }
}

/** Opens the window over `status`; returns the page and what the script asked the daemon. */
async function open(edition, status, answers = {}) {
  const page = edition === 'play' ? PLAY_PAGE : FULL_PAGE;
  const body = new El('body');
  const byId = {};
  for (const m of page.matchAll(/<(\w+)([^>]*)>/g)) {
    const attrs = Object.fromEntries([...m[2].matchAll(/([\w-]+)(?:="([^"]*)")?/g)].map((a) => [a[1], a[2] ?? '']));
    const el = new El(m[1], attrs);
    if (attrs['data-tab']) el.dataset.tab = attrs['data-tab'];
    if (attrs.id) byId[attrs.id] = el;
    body.append(el);
  }
  const asked = [];
  const document = {
    body, getElementById: (id) => byId[id] || null, createElement: (t) => new El(t), createTextNode: (t) => new Text(t), addEventListener() {}, dispatchEvent() {},
    querySelectorAll: (q) => (q === '#tabs button' ? body.all((e) => e.dataset.tab) : body.all((e) => e.classList.contains(q.replace('.', '')))),
  };
  const context = {
    document, Node, navigator: { language: 'en-US', clipboard: {} }, window: {}, console, URL, CustomEvent: class {}, MutationObserver: class { observe() {} },
    localStorage: { getItem: () => 'photos', setItem() {} }, // a tab remembered from the direct edition
    EventSource: class { addEventListener() {} close() {} }, setInterval() {}, clearInterval() {}, setTimeout() {}, clearTimeout() {}, confirm: () => true,
    fetch: async (path, opt) => {
      const key = `${opt.method} ${path}`;
      asked.push({ key, body: opt.body && JSON.parse(opt.body) });
      const [code, data] = answers[key] || (path === '/api/status' ? [200, status] : [200, {}]);
      return { status: code, ok: code < 400, json: async () => data };
    },
  };
  vm.createContext(context);
  for (const f of SCRIPTS[edition]) vm.runInContext(read(f), context, { filename: f });
  await vm.runInContext('refresh()', context);
  return { byId, body, asked, run: (js) => vm.runInContext(js, context), text: () => ['drive-list', 'drives-lede', 'syncs-lede', 'sync-list', 'remote-list', 'conf-path', 'banners', 'portal-body', 'portal-pick', 'permissions-card', 'license-card', 'conf-card', 'about-version', 'quit', 'dlg-form', 'toast'].flatMap((id) => (byId[id] ? byId[id].shown() : [])).join('\n') };
}

const status = (over = {}) => ({
  version: '8.0.0', rclone: 'v1', os: 'android', arch: 'arm64', play: true, prefs: {}, volumes: [], license: { features: [] }, mountRoot: '',
  tier: { freeRemote: 'gdrive', freeChangeAt: '2100-01-01T00:00:00Z' },
  config: { path: '/x/rclone.conf', remotes: [{ name: 'gdrive', type: 'drive', backend: 'drive' }, { name: 'dbx', type: 'dropbox', backend: 'dropbox' }, { name: 'secret', type: 'crypt', backend: 'drive' }] },
  mounts: [{ id: 'm', name: 'Drive', remote: 'gdrive:', autoMount: true, state: { status: 'mounted' } }],
  jobs: [{ id: 'j', name: 'Camera', kind: 'copy', enabled: true, source: '/storage/emulated/0/DCIM', dest: 'gdrive:Camera', triggers: {}, state: {} }],
  android: { storage: '/storage/emulated/0', permissions: [] }, ...over,
});
const clean = (text, what) => { const m = text.match(BUYING); assert.equal(m && text.slice(Math.max(0, m.index - 60), m.index + 60), null, what); };
const SCHEDULE = /schedul|every \d|daily|at sign-in|phone starts|drive is connected|plugged in|metered/i;

test('no file of the Play edition has a word about buying, not even in a comment', () => {
  // style.css, also shared, only names classes of the other editions' screens.
  for (const [name, text] of [['index.html', PLAY_PAGE], ['app.js', read('app.js')], ['play.js', read('play.js')]]) clean(text, name);
});

test('the window says what the edition does and nothing about buying', async () => {
  const w = await open('play', status());
  assert.match(w.text(), /works with one storage account at a time\. You can switch it once a day/);
  assert.match(w.text(), /In use/);
  assert.match(w.text(), /Runs when you start it, up to once a day/);
  assert.doesNotMatch(w.text(), SCHEDULE);
  clean(w.text(), 'window');
  assert.equal(w.asked.some((a) => a.key.includes('/api/license')), false, 'the Play edition never asks about a licence');
  assert.ok(w.byId['pref-mobiledata']); // still there for the settings form, only hidden
});

test('empty lists, an open backup and a remembered second account stay in plain words', async () => {
  const w = await open('play', status({ jobs: [], tier: { lapsed: true, freeRemote: 'gdrive' } }));
  w.run('portalOpen()');
  assert.match(w.text(), /No syncs yet/);
  assert.match(w.text(), /No backup open/);
  assert.match(w.text(), /Your other accounts are remembered/);
  assert.doesNotMatch(w.text(), /Set up a backup/);
  clean(w.text(), 'empty window');
  w.run('portalOther()');
  assert.doesNotMatch(w.text(), /Mac|iPhone|iPad/);
});

test('the other account can be chosen once the wait is over, an encryption layer cannot', async () => {
  const buttons = (w) => w.byId['remote-list'].all((e) => e.tag === 'button' && /Use this account/.test(e.textContent));
  let w = await open('play', status());
  assert.equal(buttons(w).length, 1);
  assert.equal(buttons(w)[0].attrs.disabled, '');
  assert.match(buttons(w)[0].attrs.title, /You can switch again in \d+ h/);
  w = await open('play', status({ tier: { freeRemote: 'gdrive' } }));
  assert.equal('disabled' in buttons(w)[0].attrs, false);
});

test('adding a sync shows no schedule and sends none', async () => {
  const w = await open('play', status());
  w.run('syncDialog(null)');
  const form = w.byId['dlg-form'];
  assert.doesNotMatch(form.shown().join('\n'), SCHEDULE);
  assert.doesNotMatch(form.shown().join('\n'), /When it runs|\{volume\}/);
  clean(form.shown().join('\n'), 'sync dialog');
  await form.onsubmit({ preventDefault() {} });
  assert.deepEqual(w.asked.find((a) => a.key === 'POST /api/jobs').body.triggers, {});
});

test('a sync that kept its schedule from an earlier version can still be read and edited', async () => {
  const kept = { id: 'k', name: 'Old', kind: 'copy', enabled: true, source: '/a', dest: 'gdrive:b', triggers: { every: '6h' }, state: {} };
  const w = await open('play', status({ jobs: [kept], prefs: { kept: ['k'] } }));
  assert.match(w.text(), /Runs every 6h/);
  w.run('syncDialog(S.jobs[0])');
  assert.match(w.byId['dlg-form'].shown().join('\n'), /When it runs/);
  await w.byId['dlg-form'].onsubmit({ preventDefault() {} });
  assert.deepEqual(w.asked.find((a) => a.key === 'PUT /api/jobs/k').body.triggers, { every: '6h' });
  // The same schedule on a sync that isn't kept doesn't run, so it isn't shown or saved.
  const x = await open('play', status({ jobs: [{ ...kept, id: 'n' }] }));
  assert.doesNotMatch(x.text(), SCHEDULE);
});

test('a refusal is the daemon’s sentence and nothing more', async () => {
  const error = 'Enter Space keeps up to two saved syncs. Delete one to add another.';
  const answers = { 'POST /api/jobs': [402, { error, paywall: true, store: 'play', feature: 'sync' }] };
  const w = await open('play', status(), answers);
  await assert.rejects(w.run("api('POST', '/api/jobs', {})"), { message: error });
  assert.equal(w.byId.toast.textContent, error);
  const d = await open('direct', status({ play: undefined }), { 'POST /api/jobs': [402, { error: 'Limit.', paywall: true, buyUrl: 'x' }] });
  await assert.rejects(d.run("api('POST', '/api/jobs', {})"), { message: 'Limit.' });
  assert.equal(d.byId.toast.textContent, 'Limit. It is a paid feature, and paid features are optional: see Settings → Plans.');
});

test('nothing points at a Lifetime code while no app hands one out', async () => {
  const plan = { plan: 'yearly', interval: 'year', free_trial_days: 7, price_cents: 4999, currency: 'USD' };
  const w = await open('direct', status({ play: undefined }), { 'GET /api/license': [200, { features: [], purchases: true, catalog: [] }], 'GET /api/license/plans': [200, [plan]] });
  await new Promise((r) => setImmediate(r));
  assert.match(w.text(), /See plans/);
  await w.run('openPlans()');
  const dialog = w.body.all((e) => e.tag === 'dialog' && e.attrs.id === 'plans-dlg')[0];
  assert.match(dialog.textContent, /One plan covers up to 10/);
  for (const text of [w.text(), dialog.textContent]) assert.doesNotMatch(text, /Lifetime (owner|code)|Unlock Windows|Own Enter Space Lifetime/);
});

test('the direct Android edition keeps its schedule, its labels and its plans', async () => {
  const L = { features: [], buyUrl: 'https://example.com', purchases: true, catalog: [{ feature: 'doppel', title: 'Doppel', blurb: 'Find duplicates.' }] };
  const w = await open('direct', status({ play: undefined }), { 'GET /api/license': [200, L] });
  await new Promise((r) => setImmediate(r));
  assert.match(w.text(), /Free account/);
  assert.match(w.text(), /are paid, and optional/);
  assert.match(w.text(), /Packs/);
  assert.match(w.text(), /See plans/);
  assert.match(w.text(), /Backups keep earlier versions/);
  assert.match(w.text(), /Runs manual only/);
  w.run('syncDialog(null)');
  assert.match(w.byId['dlg-form'].shown().join('\n'), /When it runs/);
  assert.match(w.byId['dlg-form'].shown().join('\n'), /Paid · optional/);
  await w.byId['dlg-form'].onsubmit({ preventDefault() {} });
  assert.deepEqual(w.asked.find((a) => a.key === 'POST /api/jobs').body.triggers, { every: '6h' });
});

test('a purchase paid meanwhile unlocks from the Buy button, and an unpaid one is told apart in the key field', async () => {
  const answers = { 'POST /api/license/checkout': [200, { licensed: true }], 'PUT /api/license': [202, { status: 'pending' }] };
  const w = await open('direct', status({ play: undefined }), answers);
  const said = [];
  w.run('window.open = () => { throw new Error("no page to open"); }');
  await w.run('buyPlan')('yearly', (t) => said.push(t));
  assert.equal(said.at(-1), 'Unlocked. Thank you!');
  assert.equal(w.asked.some((a) => a.key.endsWith('/claim')), false);
  await new Promise((r) => setImmediate(r));
  const button = w.byId['license-card'].all((e) => e.tag === 'button' && e.textContent === 'Unlock')[0];
  await button.on.click[0]({});
  assert.match(w.text(), /not confirmed yet\. Your plan unlocks by itself once it is/);
});
