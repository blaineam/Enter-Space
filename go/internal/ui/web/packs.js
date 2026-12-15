'use strict';
// Paid packs: Doppel (duplicate finder) and Space Inspector. Plain DOM like
// app.js, which loads first and supplies h, fill, $, api, bytes, toast, S.
// A locked pack shows what it does and a link to get it; the daemon is the
// real gate (HTTP 402), this file only decides what to draw.

// The optional-support note every paid surface carries, in the nine languages
// the Apple apps ship. Wording follows the portfolio's standard note.
const SUPPORT_NOTE = {
  en: 'Packs are completely optional. Enter Space is one of more than 24 apps maintained by one person in his spare time, and he doesn’t earn enough to live on. Your support funds new features and the fixes each new device and software update requires. If you find Enter Space useful, it is appreciated, and the free app stays free either way.',
  de: 'Packs sind völlig optional. Enter Space ist eine von mehr als 24 Apps, die eine einzelne Person in ihrer Freizeit pflegt – und davon kann er nicht leben. Deine Unterstützung finanziert neue Funktionen und die Anpassungen, die jedes neue Gerät und jedes Software-Update erfordert. Wenn dir Enter Space nützt, freut er sich darüber; die kostenlose App bleibt in jedem Fall kostenlos.',
  es: 'Los packs son totalmente opcionales. Enter Space es una de más de 24 apps que mantiene una sola persona en su tiempo libre, y no gana lo suficiente para vivir de ello. Tu apoyo financia nuevas funciones y las correcciones que exige cada nuevo dispositivo y actualización de software. Si Enter Space te resulta útil, se agradece, y la app gratuita seguirá siendo gratuita en cualquier caso.',
  fr: 'Les packs sont entièrement facultatifs. Enter Space fait partie de plus de 24 apps entretenues par une seule personne sur son temps libre, qui ne gagne pas assez pour en vivre. Votre soutien finance de nouvelles fonctionnalités et les correctifs que chaque nouvel appareil et chaque mise à jour logicielle exigent. Si Enter Space vous est utile, c’est apprécié, et l’app gratuite reste gratuite dans tous les cas.',
  it: 'I pack sono del tutto facoltativi. Enter Space è una delle oltre 24 app mantenute da una sola persona nel tempo libero, che non guadagna abbastanza per vivere. Il tuo sostegno finanzia nuove funzioni e gli interventi che ogni nuovo dispositivo e aggiornamento software richiede. Se Enter Space ti è utile, è apprezzato, e l’app gratuita resta gratuita in ogni caso.',
  ja: 'パックはあくまで任意です。Enter Space は、たった一人が空き時間に保守している 24 以上のアプリのひとつで、それだけでは生活できるほどの収入にはなっていません。いただいた支援は、新機能と、新しいデバイスやソフトウェアのアップデートごとに必要になる修正に使われます。Enter Space をお役に立てていただけたなら幸いです。無料版はどちらの場合も無料のままです。',
  ko: '팩은 전적으로 선택 사항입니다. Enter Space는 한 사람이 여가 시간에 관리하는 24개 이상의 앱 중 하나이며, 생계를 유지할 만큼의 수입은 되지 않습니다. 여러분의 후원은 새로운 기능과, 새 기기와 소프트웨어 업데이트마다 필요한 수정에 쓰입니다. Enter Space가 유용하셨다면 감사한 일이며, 무료 앱은 어느 쪽이든 계속 무료입니다.',
  'pt-BR': 'Os packs são totalmente opcionais. O Enter Space é um de mais de 24 apps mantidos por uma só pessoa no tempo livre, que não ganha o suficiente para viver disso. Seu apoio financia novos recursos e as correções que cada novo dispositivo e atualização de software exigem. Se o Enter Space é útil para você, isso é apreciado, e o app gratuito continua gratuito de qualquer forma.',
  'zh-Hans': '扩展包完全是可选的。Enter Space 是一个人利用业余时间维护的 24 多款应用之一，收入并不足以维持生活。你的支持将用于开发新功能，以及适配每一款新设备和每一次软件更新所需的修复。如果你觉得 Enter Space 有用，我们由衷感谢；无论如何，免费版都会一直免费。',
};

function supportNoteText(lang) {
  const l = (lang || (navigator.language || 'en')).toLowerCase();
  if (l.startsWith('pt')) return SUPPORT_NOTE['pt-BR'];
  if (l.startsWith('zh')) return SUPPORT_NOTE['zh-Hans'];
  return SUPPORT_NOTE[l.slice(0, 2)] || SUPPORT_NOTE.en;
}
function supportNote() { return h('p', { class: 'hint support-note', lang: (navigator.language || 'en') }, supportNoteText()); }

// What each pack is, for the locked view. Titles and blurbs come from the daemon's
// catalog so they cannot drift from what the Settings card shows.
async function lockedView(feature, buyUrl) {
  let info = { title: feature, blurb: '' };
  let purchases = false;
  const note = h('p', { class: 'hint' });
  const say = (t, bad) => { note.textContent = t; note.className = bad ? 'error' : 'hint'; };
  let sub = null;
  try {
    const L = await api('GET', '/api/license');
    info = (L.catalog || []).find((c) => c.feature === feature) || info;
    buyUrl = buyUrl || L.buyUrl;
    purchases = !!L.purchases;
    if (purchases) sub = await subscribeRow(say);
  } catch { /* the card still works without the blurb */ }
  return h('div', { class: 'card locked' },
    h('h2', {}, info.title + ' pack'),
    h('p', {}, info.blurb),
    h('p', { class: 'hint' }, 'It is part of the one Enter Space plan that unlocks every library and tool.'),
    purchases ? sub : null,
    h('div', { class: 'row' },
      purchases ? null : h('a', { class: 'button primary', href: buyUrl, target: '_blank', rel: 'noopener' }, 'Get Enter Space for Windows'),
      h('button', { onclick: () => showTab('settings') }, 'I have a key')),
    note,
    supportNote());
}

// A remote and folder to look at. Returns the elements and a getter.
function targetPicker() {
  const remotes = (S && S.config && S.config.remotes) || [];
  const sel = h('select', { 'aria-label': 'Storage' }, remotes.map((r) => h('option', { value: r.name + ':' }, `${r.name} (${r.type})`)));
  const path = h('input', { placeholder: 'Whole storage, or a folder such as Photos/2024', spellcheck: 'false' });
  // pathPicker writes "remote:folder" into its target when a folder is chosen;
  // keep only the folder in the box (the remote has its own dropdown).
  const picker = pathPicker(path, () => sel.value);
  const strip = () => { if (path.value.startsWith(sel.value)) path.value = path.value.slice(sel.value.length); };
  new MutationObserver(strip).observe(picker.box, { attributes: true, attributeFilter: ['class'] });
  return {
    nodes: h('div', { class: 'row target' }, sel, path, picker.btn),
    box: picker.box,
    get: () => { strip(); return { fs: sel.value, path: path.value.trim().replace(/^\/+|\/+$/g, '') }; },
    empty: !remotes.length,
  };
}

// Run fn against a pack route; a 402 swaps the whole tab for the locked view.
async function packCall(section, method, url, body) {
  try { return await api(method, url, body); }
  catch (e) {
    if (e.status === 402) { fill(section, await lockedView(e.data && e.data.feature, e.data && e.data.buyUrl)); return null; }
    throw e;
  }
}

// The window's CSP forbids inline style attributes; setting el.style from script is allowed.
function barFill(percent) { const i = document.createElement('i'); i.style.width = Math.max(percent, 0.5) + '%'; return i; }

function pct(n) { return (n >= 10 ? Math.round(n) : Math.round(n * 10) / 10) + '%'; }

// =====================================================================
// Space Inspector
// =====================================================================
const insp = { poll: null, cwd: '', sel: new Set(), kinds: new Map() };

async function inspectorOpen() {
  const sec = $('inspector');
  const tp = targetPicker();
  const body = h('div', { id: 'inspector-body' });
  const go = h('button', { class: 'primary', onclick: () => inspectorStart(sec, tp, body) }, 'Scan');
  fill(sec,
    h('div', { class: 'head' }, h('h1', {}, 'Space Inspector')),
    h('p', { class: 'lede' }, 'See what is using space in any storage, folder by folder. Nothing is downloaded: it only reads the listings.'),
    tp.empty ? h('p', { class: 'hint' }, 'Add a remote first (Remotes tab).') : [tp.nodes, tp.box, h('div', { class: 'row' }, go)],
    body, supportNote());
  const st = await packCall(sec, 'GET', '/api/inspector/state');
  if (st && (st.running || st.done)) { insp.cwd = ''; inspectorTick(body); }
}

async function inspectorStart(sec, tp, body) {
  const t = tp.get();
  insp.cwd = ''; insp.sel.clear();
  const r = await packCall(sec, 'POST', '/api/inspector/scan', t).catch((e) => { toast(e.message, true); return null; });
  if (r) inspectorTick(body);
}

async function inspectorTick(body) {
  clearTimeout(insp.poll);
  let st, lv;
  try {
    st = await api('GET', '/api/inspector/state');
    lv = await api('GET', '/api/inspector/level?path=' + encodeURIComponent(insp.cwd));
  } catch (e) { fill(body, h('p', { class: 'error' }, e.message)); return; }
  try { renderInspector(body, st, lv); } catch (e) { fill(body, h('p', { class: 'error' }, 'Could not draw the results: ' + e.message)); }
  if (st.running && $('inspector').classList.contains('on')) insp.poll = setTimeout(() => inspectorTick(body), 1000);
}

function renderInspector(body, st, lv) {
  const crumbs = [h('button', { class: 'link', onclick: () => { insp.cwd = ''; inspectorTick(body); } }, st.fs + st.path)];
  const root = st.path;
  const rel = lv.path === root ? '' : lv.path.slice(root ? root.length + 1 : 0);
  let acc = root;
  for (const part of rel ? rel.split('/') : []) {
    acc = acc ? acc + '/' + part : part;
    const to = acc;
    crumbs.push(' / ', h('button', { class: 'link', onclick: () => { insp.cwd = to; inspectorTick(body); } }, part));
  }
  const rows = (lv.rows || []).map((r) => {
    const key = r.path + (r.isDir ? '/' : '');
    const deletable = r.name !== '';
    insp.kinds.set(key, r.isDir);
    return h('div', { class: 'space-row' },
      deletable ? h('input', { type: 'checkbox', 'aria-label': 'Select ' + r.name, checked: insp.sel.has(key), onchange: (e) => { e.target.checked ? insp.sel.add(key) : insp.sel.delete(key); inspectorTick(body); } }) : h('span'),
      h('div', { class: 'space-name' },
        r.isDir ? h('button', { class: 'link', onclick: () => { insp.cwd = r.path; inspectorTick(body); } }, '📁 ' + r.name)
          : h('span', {}, r.name ? '📄 ' + r.name : `${r.files.toLocaleString()} smaller files here`),
        h('div', { class: 'bar' }, barFill(r.percent))),
      h('div', { class: 'space-size' }, bytes(r.bytes), h('span', { class: 'hint' }, pct(r.percent) + (r.isDir && !r.ready ? ' · scanning…' : ''))));
  });
  const picked = [...insp.sel];
  fill(body,
    h('div', { class: 'card' },
      h('div', { class: 'row spread' }, h('div', {}, crumbs),
        h('div', { class: 'row' },
          st.running ? h('button', { onclick: async () => { await api('POST', '/api/inspector/stop'); inspectorTick(body); } }, 'Stop') : null,
          rows.length ? h('button', { onclick: () => { const all = (lv.rows || []).filter((r) => r.name !== ''); const every = all.every((r) => insp.sel.has(r.path + (r.isDir ? '/' : ''))); for (const r of all) { const k = r.path + (r.isDir ? '/' : ''); every ? insp.sel.delete(k) : insp.sel.add(k); } inspectorTick(body); } }, 'Select all here') : null,
          h('button', { class: 'danger', disabled: !picked.length, onclick: () => inspectorDelete(body, picked) }, picked.length ? `Delete ${picked.length}…` : 'Delete…'))),
      h('p', { class: 'hint' }, `${bytes(lv.bytes)} in ${lv.files.toLocaleString()} files` + (st.running ? ` · scanning ${st.current || ''}` : st.error ? ' · ' + st.error : '') + (st.skipped ? ` · ${st.skipped} folders could not be read` : '')),
      rows.length ? rows : h('p', { class: 'hint' }, st.running ? 'Looking…' : 'Nothing here.'),
      lv.more ? h('p', { class: 'hint' }, `${lv.more} smaller items not shown`) : null));
}

function inspectorDelete(body, picked) {
  const items = picked.map((k) => ({ path: k.replace(/\/$/, ''), isDir: k.endsWith('/') }));
  const { err } = openDialog('Delete from storage?', [
    h('p', {}, `${items.length} ${items.length === 1 ? 'item' : 'items'} will be deleted from the storage itself, not just from this list.`),
    h('p', { class: 'hint' }, 'Storage with a trash or recycle bin (Google Drive, OneDrive, …) keeps them there. Others delete for good.'),
    h('ul', {}, items.slice(0, 8).map((i) => h('li', {}, i.path)), items.length > 8 ? h('li', {}, `and ${items.length - 8} more`) : null)],
  [h('button', { type: 'button', onclick: () => closeDialog() }, 'Cancel'),
    h('button', { type: 'button', class: 'danger', onclick: async () => {
      try { const r = await api('POST', '/api/inspector/delete', { items }); insp.sel.clear(); closeDialog(); toast(`Freed ${bytes(r.freed)}`); inspectorTick(body); }
      catch (e) { err.textContent = e.message; }
    } }, 'Delete')]);
}

// =====================================================================
// Doppel
// =====================================================================
const dop = { poll: null, keep: 'oldest', sel: new Set() };

async function doppelOpen() {
  const sec = $('doppel');
  const tp = targetPicker();
  const visual = h('input', { type: 'checkbox' });
  const body = h('div', { id: 'doppel-body' });
  const go = h('button', { class: 'primary', onclick: async () => {
    dop.sel.clear();
    const r = await packCall(sec, 'POST', '/api/doppel/scan', { ...tp.get(), visual: visual.checked }).catch((e) => { toast(e.message, true); return null; });
    if (r) doppelTick(body);
  } }, 'Find duplicates');
  fill(sec,
    h('div', { class: 'head' }, h('h1', {}, 'Doppel')),
    h('p', { class: 'lede' }, 'Find duplicate files, exact and look-alike, and clean them up safely. Exact matches use the storage’s own fingerprints where it has them; nothing is deleted until you choose, and one copy of everything always stays.'),
    tp.empty ? h('p', { class: 'hint' }, 'Add a remote first (Remotes tab).') : [tp.nodes, tp.box,
      h('label', { class: 'check' }, visual, 'Also find look-alike pictures ', h('span', { class: 'hint' }, 'resized or re-saved copies; downloads each picture once to compare it')),
      h('div', { class: 'row' }, go)],
    body, supportNote());
  const st = await packCall(sec, 'GET', '/api/doppel/state');
  if (st && (st.running || st.done)) doppelTick(body);
}

async function doppelTick(body) {
  clearTimeout(dop.poll);
  let r;
  try { r = await api('GET', '/api/doppel/groups?keep=' + encodeURIComponent(dop.keep)); }
  catch (e) { fill(body, h('p', { class: 'error' }, e.message)); return; }
  try { renderDoppel(body, r.state, r.groups || []); } catch (e) { fill(body, h('p', { class: 'error' }, 'Could not draw the results: ' + e.message)); }
  if (r.state.running && $('doppel').classList.contains('on')) dop.poll = setTimeout(() => doppelTick(body), 1000);
}

// Selection helpers for the duplicate list. Pure, so they are unit tested.
// extrasOf: every file the keep rule did not mark as the one to keep.
function extrasOf(groups) { return new Set(groups.flatMap((g) => g.files.filter((f) => !f.keep).map((f) => f.path))); }
// invertPick: flip every file in every shown group (what was ticked becomes
// unticked and the reverse). The daemon still refuses to delete a whole group.
function invertPick(groups, sel) {
  const out = new Set();
  for (const g of groups) for (const f of g.files) if (!sel.has(f.path)) out.add(f.path);
  return out;
}

const PHASES = { listing: 'Listing files', hashing: 'Comparing fingerprints', looking: 'Looking at pictures', done: 'Done' };

function renderDoppel(body, st, groups) {
  const keepSel = h('select', { 'aria-label': 'Keep', onchange: (e) => { dop.keep = e.target.value; dop.sel.clear(); doppelTick(body); } },
    [['oldest', 'Keep the oldest'], ['newest', 'Keep the newest'], ['largest', 'Keep the largest'], ['shortest', 'Keep the shortest name']].map(([v, t]) => h('option', { value: v, selected: v === dop.keep }, t)));
  const picked = [...dop.sel];
  const status = st.running ? `${PHASES[st.phase] || st.phase}… ${st.files.toLocaleString()} files${st.current ? ' · ' + st.current : ''}`
    : st.error ? st.error
    : st.done ? (groups.length ? `${groups.length} groups, ${bytes(groups.reduce((a, g) => a + g.wasted, 0))} could be freed` : 'No duplicates found.') : '';
  fill(body,
    h('div', { class: 'card' },
      h('div', { class: 'row spread' }, h('span', { class: 'hint' }, status + (st.skipped ? ` · ${st.skipped} items skipped` : '')),
        h('div', { class: 'row' },
          st.running ? h('button', { onclick: async () => { await api('POST', '/api/doppel/stop'); doppelTick(body); } }, 'Stop') : null,
          groups.length ? [keepSel,
            h('button', { onclick: () => { dop.sel = extrasOf(groups); doppelTick(body); } }, 'Select the extras'),
            h('button', { onclick: () => { dop.sel = invertPick(groups, dop.sel); doppelTick(body); } }, 'Invert'),
            h('button', { disabled: !picked.length, onclick: () => { dop.sel = new Set(); doppelTick(body); } }, 'Keep all'),
            h('button', { class: 'danger', disabled: !picked.length, onclick: () => doppelDelete(body, picked) }, picked.length ? `Delete ${picked.length}…` : 'Delete…')] : null))),
    ...groups.slice(0, 200).map((g) => h('div', { class: 'card group' },
      h('div', { class: 'row spread' }, h('b', {}, g.kind === 'exact' ? 'Exact copies' : 'Look-alikes'), h('span', { class: 'hint' }, `${g.files.length} files · ${bytes(g.wasted)} to free`)),
      ...g.files.map((f) => h('label', { class: 'check dop-file' },
        h('input', { type: 'checkbox', checked: dop.sel.has(f.path), onchange: (e) => { e.target.checked ? dop.sel.add(f.path) : dop.sel.delete(f.path); doppelTick(body); } }),
        h('span', {}, f.path, f.keep ? h('span', { class: 'saved' }, ' keep') : null),
        h('span', { class: 'hint' }, `${bytes(f.size)} · ${(f.modTime || '').slice(0, 10)}`))))),
    groups.length > 200 ? h('p', { class: 'hint' }, `${groups.length - 200} more groups; clean these up and scan again.`) : null);
}

function doppelDelete(body, paths) {
  const { err } = openDialog('Delete these copies?', [
    h('p', {}, `${paths.length} ${paths.length === 1 ? 'file' : 'files'} will be deleted from the storage itself. At least one copy in every group stays.`),
    h('p', { class: 'hint' }, 'Storage with a trash or recycle bin keeps them there. Others delete for good.')],
  [h('button', { type: 'button', onclick: () => closeDialog() }, 'Cancel'),
    h('button', { type: 'button', class: 'danger', onclick: async () => {
      try { const r = await api('POST', '/api/doppel/delete', { paths }); dop.sel.clear(); closeDialog(); toast(`Freed ${bytes(r.freed)}`); doppelTick(body); }
      catch (e) { err.textContent = e.message; }
    } }, 'Delete')]);
}

// =====================================================================
// Libraries: Photos, Music, Theater
// =====================================================================
// One shell for all three: pick where the media lives, scan, then browse.
// Scans only read listings (plus small .nfo files for Theater); pictures and
// posters are fetched as small previews, and music and video stream with seeking.
const lib = {};

async function libraryOpen(kind, title, lede, noun, draw) {
  const sec = $(kind);
  const tp = targetPicker();
  const status = h('p', { class: 'hint' });
  const body = h('div', { class: 'lib-body' });
  const st0 = await packCall(sec, 'GET', `/api/${kind}/state`).catch(() => null);
  if (st0 === null) return; // locked: the tab already shows the pack
  const scan = h('button', { class: 'primary', onclick: async () => {
    const r = await packCall(sec, 'POST', `/api/${kind}/scan`, tp.get()).catch((e) => { toast(e.message, true); return null; });
    if (r) tick();
  } }, st0.done ? 'Rescan' : 'Scan');
  fill(sec,
    h('div', { class: 'head' }, h('h1', {}, title)),
    h('p', { class: 'lede' }, lede),
    tp.empty ? h('p', { class: 'hint' }, 'Add a remote first (Remotes tab).') : [tp.nodes, tp.box, h('div', { class: 'row' }, scan, h('button', { onclick: async () => { await api('POST', `/api/${kind}/stop`); tick(); } }, 'Stop'))],
    status, body, supportNote());
  let drawn = false;
  async function tick() {
    clearTimeout(lib[kind]);
    let st;
    try { st = await api('GET', `/api/${kind}/state`); } catch (e) { status.textContent = e.message; return; }
    scan.textContent = st.done ? 'Rescan' : 'Scan';
    status.textContent = st.running ? `Scanning… ${st.seen.toLocaleString()} files seen, ${st.items.toLocaleString()} ${noun}${st.current ? ' · ' + st.current : ''}`
      : st.error ? 'Scan: ' + st.error
      : st.done ? `${st.items.toLocaleString()} ${noun} in ${st.fs}${st.path}` + (st.skipped ? ` · ${st.skipped} folders could not be read` : '')
      : `Choose where your ${noun} are and scan. Only listings are read.`;
    if (st.done && (!drawn || st.running === false && !body.dataset.scanned)) { drawn = true; body.dataset.scanned = '1'; draw(body); }
    if (st.running && $(kind).classList.contains('on')) { delete body.dataset.scanned; lib[kind] = setTimeout(tick, 1000); }
  }
  tick();
}

function thumb(kind, p, size) { return `/api/${kind}/thumb?size=${size || 240}&path=${encodeURIComponent(p)}`; }
function stream(kind, p) { return `/api/${kind}/stream?path=${encodeURIComponent(p)}`; }
// Run fn when the shared dialog really closes. closeDialog() then openDialog()
// (details → Play) leaves the first dialog's "close" event still queued, and it
// arrives after the second dialog is open; an open dialog means it is stale.
function onDialogClosed(fn) {
  const dlg = $('dlg');
  const handler = () => { if (dlg.open) return; dlg.removeEventListener('close', handler); fn(); };
  dlg.addEventListener('close', handler);
}
function stopMediaOnClose(el) {
  onDialogClosed(() => { try { el.pause(); el.removeAttribute('src'); el.load(); } catch { /* gone */ } });
}

// ---------- Photos ----------
function photosOpen() {
  libraryOpen('photos', 'Photos', 'A photo timeline over any storage: years, months, albums and a slideshow. Dates come from file names and year/month folders, else the modified time. Previews are small and cached; the originals stay where they are.', 'photos and videos', async (body) => {
    const tabs = h('div', { class: 'row' });
    const grid = h('div', { class: 'photo-grid' });
    const crumb = h('div', { class: 'row' });
    let mode = 'timeline';
    const show = async (m) => { mode = m; await draw(); };
    async function draw() {
      fill(tabs, ...['timeline', 'albums'].map((m) => h('button', { class: m === mode ? 'primary' : '', onclick: () => show(m) }, m === 'timeline' ? 'Timeline' : 'Albums')));
      fill(crumb); fill(grid);
      if (mode === 'timeline') {
        const years = await api('GET', '/api/photos/timeline');
        fill(grid, years.map((y) => h('div', { class: 'card wide' },
          h('b', {}, y.year), h('span', { class: 'hint' }, ` ${y.count.toLocaleString()} items`),
          h('div', { class: 'row' }, h('button', { class: 'link', onclick: () => openItems(`${y.year}`, `/api/photos/month?year=${y.year}&month=0`) }, 'Whole year'),
            y.months.map((m) => h('button', { class: 'link', onclick: () => openItems(`${y.year}-${String(m.month).padStart(2, '0')}`, `/api/photos/month?year=${y.year}&month=${m.month}`) }, `${new Date(2000, m.month - 1).toLocaleString(undefined, { month: 'short' })} (${m.count})`))))));
      } else {
        const als = await api('GET', '/api/photos/albums');
        fill(grid, als.map((a) => h('button', { class: 'tile', onclick: () => openItems(a.name, '/api/photos/folder?path=' + encodeURIComponent(a.folder)) },
          a.cover ? h('img', { src: thumb('photos', a.cover), loading: 'lazy', alt: '' }) : h('div', { class: 'ph' }, '🎞'),
          h('span', {}, a.name), h('span', { class: 'hint' }, a.count.toLocaleString() + ' items'))));
      }
    }
    async function openItems(title, url) {
      const items = await api('GET', url);
      fill(crumb, h('button', { class: 'link', onclick: draw }, '← Back'), h('b', {}, title), h('span', { class: 'hint' }, ` ${items.length.toLocaleString()} items`),
        h('button', { onclick: () => viewer(items, 0, true) }, 'Slideshow'));
      fill(grid, items.map((it, i) => h('button', { class: 'tile small', onclick: () => viewer(items, i, false) },
        it.video ? h('div', { class: 'ph' }, '▶') : h('img', { src: thumb('photos', it.path), loading: 'lazy', alt: it.name }), h('span', { class: 'hint' }, it.name))));
    }
    fill(body, tabs, crumb, grid);
    draw();
  });
}

function viewer(items, start, slideshow) {
  let i = start, timer = null;
  const stage = h('div', { class: 'stage' });
  const caption = h('p', { class: 'hint' });
  const play = h('button', { type: 'button' }, '');
  function paint() {
    const it = items[i];
    stopMediaOnClose(stage);
    fill(stage, it.video ? h('video', { src: stream('photos', it.path), controls: true, autoplay: true }) : h('img', { src: stream('photos', it.path), alt: it.name }));
    caption.textContent = `${it.name} · ${(it.date || '').slice(0, 10)} · ${i + 1} of ${items.length}`;
    play.textContent = timer ? 'Pause' : 'Slideshow';
  }
  const go = (d) => { i = (i + d + items.length) % items.length; paint(); };
  const toggle = () => { if (timer) { clearInterval(timer); timer = null; } else timer = setInterval(() => go(1), 4000); paint(); };
  play.onclick = toggle;
  openDialog('Photos', [stage, caption], [h('button', { type: 'button', onclick: () => go(-1) }, '‹'), play, h('button', { type: 'button', onclick: () => go(1) }, '›'),
    h('button', { type: 'button', onclick: () => closeDialog() }, 'Close')]);
  onDialogClosed(() => clearInterval(timer));
  paint();
  if (slideshow) toggle();
}

// ---------- Music ----------
function musicOpen() {
  libraryOpen('music', 'Music', 'A music library over your own storage: artists, albums, search and playlists. Names come from the songs’ own tags when they have them (mp3, m4a, flac, ogg), else from your folders (Artist / Album / 01 - Title); songs play straight from the storage and seek without downloading.', 'songs', async (body) => {
    const audio = h('audio', { controls: true, preload: 'none' });
    const now = h('p', { class: 'hint' }, 'Nothing playing');
    const list = h('div', { class: 'card' });
    const search = h('input', { type: 'search', placeholder: 'Search songs, artists, albums' });
    let queue = [], at = 0;
    let counted = '';
    const playAt = (n) => { if (n >= queue.length) return; at = n; counted = ''; audio.src = stream('music', queue[n].path); audio.play().catch(() => {}); now.textContent = `${queue[n].title} · ${queue[n].artist} · ${queue[n].album}`; };
    audio.addEventListener('ended', () => playAt(at + 1));
    // A listen counts once the song is 10 seconds in (or halfway, for short ones).
    audio.addEventListener('timeupdate', () => {
      const p = queue[at] && queue[at].path;
      if (!p || counted === p || !audio.duration) return;
      if (audio.currentTime >= Math.min(10, audio.duration / 2)) { counted = p; api('POST', '/api/music/played', { path: p }).catch(() => {}); }
    });
    audio.addEventListener('error', () => { now.textContent = 'This file can’t be played here. Its format may not be supported by this window.'; });
    const trackRows = (tracks) => tracks.map((t, n) => h('div', { class: 'track' },
      h('button', { class: 'link', onclick: () => { queue = tracks; playAt(n); } }, `${t.track ? t.track + '. ' : ''}${t.title}`), h('span', { class: 'hint' }, `${t.artist} — ${t.album}`),
      h('button', { class: 'link', title: 'Add to a playlist', onclick: () => addToPlaylist(t.path) }, '＋')));
    async function artists() {
      const a = await api('GET', '/api/music/artists');
      fill(list, h('div', { class: 'row' }, h('button', { class: 'link', onclick: playlists }, 'Playlists'), h('button', { class: 'link', onclick: recent }, 'Recently played')),
        a.map((x) => h('div', { class: 'track' }, h('button', { class: 'link', onclick: () => albums(x.name) }, x.name), h('span', { class: 'hint' }, `${x.albums} albums · ${x.tracks} songs`))));
    }
    async function albums(artist) {
      const tr = await api('GET', '/api/music/tracks?artist=' + encodeURIComponent(artist));
      const by = new Map();
      for (const t of tr) { if (!by.has(t.album)) by.set(t.album, []); by.get(t.album).push(t); }
      fill(list, h('button', { class: 'link', onclick: artists }, '← Artists'), h('h2', {}, artist),
        h('button', { onclick: () => { queue = tr; playAt(0); } }, 'Play all'),
        [...by].map(([al, ts]) => h('div', {}, h('h3', {}, al), trackRows(ts))));
    }
    async function recent() {
      const hist = await api('GET', '/api/music/history');
      fill(list, h('button', { class: 'link', onclick: artists }, '← Artists'), h('h2', {}, 'Recently played'),
        hist.length ? hist.map((x, n) => h('div', { class: 'track' },
          h('button', { class: 'link', onclick: () => { queue = hist; playAt(n); } }, x.title),
          h('span', { class: 'hint' }, `${x.artist} — ${x.album} · ${x.plays} ${x.plays === 1 ? 'play' : 'plays'}`)))
          : h('p', { class: 'hint' }, 'Nothing played yet.'));
    }
    async function playlists() {
      const ps = await api('GET', '/api/music/playlists');
      fill(list, h('button', { class: 'link', onclick: artists }, '← Artists'), h('h2', {}, 'Playlists'),
        ps.length ? ps.map((p) => h('div', { class: 'track' }, h('button', { class: 'link', onclick: () => { queue = p.paths.map((x) => ({ path: x, title: x.split('/').pop().replace(/\.[^.]+$/, ''), artist: '', album: p.name })); playAt(0); } }, `${p.name} (${p.paths.length})`),
          h('button', { class: 'link danger', onclick: async () => { await api('DELETE', '/api/music/playlists?name=' + encodeURIComponent(p.name)); playlists(); } }, 'Delete'))) : h('p', { class: 'hint' }, 'No playlists yet. Use ＋ beside a song.'));
    }
    async function addToPlaylist(path) {
      const ps = await api('GET', '/api/music/playlists');
      const sel = h('select', {}, ps.map((p) => h('option', { value: p.name }, p.name)), h('option', { value: '' }, 'New playlist…'));
      const name = h('input', { placeholder: 'Playlist name' });
      const { err } = openDialog('Add to playlist', [field('Playlist', sel), field('Name', name)], [h('button', { type: 'button', onclick: () => closeDialog() }, 'Cancel'),
        h('button', { type: 'button', class: 'primary', onclick: async () => {
          const n = sel.value || name.value.trim(); const cur = ps.find((p) => p.name === n);
          try { await api('PUT', '/api/music/playlists', { name: n, paths: [...(cur ? cur.paths : []), path] }); closeDialog(); toast('Added to ' + n); }
          catch (e) { err.textContent = e.message; }
        } }, 'Add')]);
    }
    search.addEventListener('input', async () => {
      if (!search.value.trim()) { artists(); return; }
      const r = await api('GET', '/api/music/search?q=' + encodeURIComponent(search.value));
      fill(list, h('p', { class: 'hint' }, `${r.length} found`), trackRows(r));
    });
    fill(body, h('div', { class: 'card player' }, audio, now), search, list);
    artists();
  });
}

// ---------- Theater ----------
function theaterOpen() {
  libraryOpen('theater', 'Theater', 'A movie and TV shelf over your own storage with posters, details, subtitles, search and continue watching. Titles come from file and folder names (and .nfo files if you have them); posters from poster.jpg or folder.jpg and subtitles from .srt or .vtt files beside the video.', 'movies and episodes', async (body) => {
    const shelf = await api('GET', '/api/theater/shelf');
    const card = (it, label, onclick) => h('button', { class: 'tile poster', onclick },
      it.poster ? h('img', { src: thumb('theater', it.poster, 320), loading: 'lazy', alt: '' }) : h('div', { class: 'ph' }, '🎬'), h('span', {}, label), h('span', { class: 'hint' }, ''));
    const row = (title, cards) => cards.length ? h('div', {}, h('h2', {}, title), h('div', { class: 'photo-grid' }, cards)) : null;
    const results = h('div', {});
    const search = h('input', { type: 'search', placeholder: 'Search movies and shows', 'aria-label': 'Search Theater' });
    search.addEventListener('input', async () => {
      const q = search.value.trim();
      if (!q) { fill(results); return; }
      const r = await api('GET', '/api/theater/search?q=' + encodeURIComponent(q));
      fill(results, h('p', { class: 'hint' }, `${r.length} found`), r.map((it) => h('div', { class: 'track' },
        h('button', { class: 'link', onclick: () => (it.show ? play(it, shelf) : details(it, shelf)) }, it.show ? `${it.show} · S${it.season}E${it.episode} ${it.title || ''}` : it.title + (it.year ? ` (${it.year})` : '')),
        h('span', { class: 'hint' }, it.path))));
    });
    fill(body, search, results,
      row('Continue watching', shelf.continue.map((it) => card(it, it.show ? `${it.show} S${it.season}E${it.episode}` : it.title, () => play(it, shelf)))),
      row('Movies', shelf.movies.map((it) => card(it, it.title + (it.year ? ` (${it.year})` : ''), () => details(it, shelf)))),
      row('Shows', shelf.shows.map((s) => card({ poster: s.poster }, s.name, () => showDialog(s, shelf)))),
      !shelf.movies.length && !shelf.shows.length ? h('p', { class: 'hint' }, 'No videos found in that folder.') : null);
  });
}

function details(it, shelf) {
  openDialog(it.title + (it.year ? ` (${it.year})` : ''), [it.poster ? h('img', { class: 'poster-big', src: thumb('theater', it.poster, 480), alt: '' }) : null, h('p', {}, it.plot || 'No description.'), h('p', { class: 'hint' }, it.path)],
    [h('button', { type: 'button', onclick: () => closeDialog() }, 'Close'), h('button', { type: 'button', class: 'primary', onclick: () => { closeDialog(); play(it, shelf); } }, 'Play')]);
}

function showDialog(s, shelf) {
  const seasons = new Map();
  for (const e of s.episodes) { if (!seasons.has(e.season)) seasons.set(e.season, []); seasons.get(e.season).push(e); }
  openDialog(s.name, [...seasons].map(([n, eps]) => h('div', {}, h('h3', {}, 'Season ' + n),
    eps.map((e) => h('div', { class: 'track' }, h('button', { class: 'link', onclick: () => { closeDialog(); play(e, shelf); } }, `${e.episode}. ${e.title || 'Episode ' + e.episode}`),
      h('span', { class: 'hint' }, shelf.progress[e.path] ? Math.round(shelf.progress[e.path].position / 60) + ' min in' : ''))))) , [h('button', { type: 'button', onclick: () => closeDialog() }, 'Close')]);
}

function play(it, shelf) {
  const v = h('video', { src: stream('theater', it.path), controls: true, autoplay: true, class: 'theater-video' },
    (it.subs || []).map((sub, n) => h('track', { kind: 'subtitles', label: sub.label, srclang: sub.lang || 'und', src: `/api/theater/subtitle?n=${n}&path=${encodeURIComponent(it.path)}` })));
  const msg = h('p', { class: 'hint' });
  const p0 = (shelf.progress || {})[it.path];
  if (p0 && p0.duration && p0.position < p0.duration * 0.95) v.addEventListener('loadedmetadata', () => { v.currentTime = p0.position; }, { once: true });
  v.addEventListener('error', () => { msg.textContent = 'This video can’t be played in this window; its format or codec may not be supported.'; });
  let last = 0;
  const save = () => { if (v.duration) api('POST', '/api/theater/progress', { path: it.path, position: v.currentTime, duration: v.duration }).catch(() => {}); };
  v.addEventListener('timeupdate', () => { if (Date.now() - last > 10000) { last = Date.now(); save(); } });
  v.addEventListener('pause', save);
  stopMediaOnClose(v);
  onDialogClosed(save);
  openDialog(it.show ? `${it.show} · S${it.season}E${it.episode}` : it.title, [v, msg], [h('button', { type: 'button', onclick: () => closeDialog() }, 'Close')]);
}

// ---------- wire into the tabs ----------
document.addEventListener('esl-tab', (e) => {
  if (e.detail === 'doppel') doppelOpen();
  if (e.detail === 'inspector') inspectorOpen();
  if (e.detail === 'photos') photosOpen();
  if (e.detail === 'music') musicOpen();
  if (e.detail === 'theater') theaterOpen();
});
