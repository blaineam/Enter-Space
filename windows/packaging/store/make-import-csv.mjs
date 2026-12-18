// Builds the Partner Center "Import listings" CSV from an "Export listings" CSV.
//   Partner Center → draft submission → Store listings → Export listings (a .csv)
//   node packaging/windows/store/make-import-csv.mjs ~/Downloads/listingData-*.csv --prices "<monthly price>, <yearly price> or <lifetime price>" [--version 0.4.0]
//   Partner Center → Import listings → the generated *.import.csv
// The prices come from the command line only (they live in the Licensing service, never in this
// public repo). The optional-support note is read from go/internal/ui/web/packs.js so the store
// listing and the app say the same thing. Screenshot cells are copied from the en-us column.
import { readFileSync, writeFileSync } from 'node:fs';

const die = (m) => { console.error(m); process.exit(1); };
const args = process.argv.slice(2);
const flag = (n) => { const i = args.indexOf(n); return i < 0 ? null : args.splice(i, 2)[1]; };
const PRICES = flag('--prices');
// --prices "<monthly>|<yearly>|<lifetime>"; the words around them are localised here.
const PRICE_FORMS = {
  'en-us': (m, y, o) => `${m} a month, ${y} a year or ${o} once`,
  de: (m, y, o) => `${m} pro Monat, ${y} pro Jahr oder ${o} einmalig`,
  es: (m, y, o) => `${m} al mes, ${y} al año o ${o} una sola vez`,
  fr: (m, y, o) => `${m} par mois, ${y} par an ou ${o} en une fois`,
  it: (m, y, o) => `${m} al mese, ${y} all’anno o ${o} una tantum`,
  ja: (m, y, o) => `月額 ${m}、年額 ${y}、または買い切り ${o}`,
  ko: (m, y, o) => `월 ${m}, 연 ${y}, 또는 한 번 결제 ${o}`,
  'pt-br': (m, y, o) => `${m} por mês, ${y} por ano ou ${o} uma única vez`,
  'zh-cn': (m, y, o) => `每月 ${m}，每年 ${y}，或一次性 ${o}`,
};
const VERSION = flag('--version') || '';
const SRC = args[0] || die('usage: make-import-csv.mjs <exported.csv> --prices "..." [--version X.Y.Z] [out.csv]');
const OUT = args[1] || SRC.replace(/\.csv$/, '') + '.import.csv';
if (!PRICES || PRICES.split('|').length !== 3) die('--prices "monthly|yearly|lifetime" is required: Microsoft policy 10.8.4 wants the types of in-product purchases and the range of prices in the listing');
const here = new URL('.', import.meta.url).pathname;
const L = JSON.parse(readFileSync(here + 'listings.json', 'utf8'));
const packs = readFileSync(here + '../../../go/internal/ui/web/packs.js', 'utf8');
const m = packs.match(/const SUPPORT_NOTE = (\{[\s\S]*?\n\});/);
const NOTE = m ? new Function('return ' + m[1])() : die('SUPPORT_NOTE not found in packs.js');
const noteFor = { 'en-us': 'en', de: 'de', es: 'es', fr: 'fr', it: 'it', ja: 'ja', ko: 'ko', 'pt-br': 'pt-BR', 'zh-cn': 'zh-Hans' };

function parseCsv(s) {
  if (s.charCodeAt(0) === 0xfeff) s = s.slice(1);
  const rows = []; let row = [], cell = '', q = false;
  for (let i = 0; i < s.length; i++) {
    const c = s[i];
    if (q) { if (c === '"') { if (s[i + 1] === '"') { cell += '"'; i++; } else q = false; } else cell += c; }
    else if (c === '"') q = true;
    else if (c === ',') { row.push(cell); cell = ''; }
    else if (c === '\n' || c === '\r') { if (c === '\r' && s[i + 1] === '\n') i++; row.push(cell); cell = ''; rows.push(row); row = []; }
    else cell += c;
  }
  if (cell.length || row.length) { row.push(cell); rows.push(row); }
  return rows;
}
const esc = (v) => /[",\n\r]/.test(v) ? '"' + v.replace(/"/g, '""') + '"' : v;
const cap = (v, n, what) => { if (v.length > n) die(`${what} is ${v.length} chars, the limit is ${n}`); return v; };

const rows = parseCsv(readFileSync(SRC, 'utf8'));
const hdr = rows[0];
const enIdx = hdr.indexOf('en-us');
if (enIdx < 0) die('en-us column not found');
const fieldRow = new Map();
for (const r of rows.slice(1)) if (r[0]) fieldRow.set(r[0], r);
const enCell = (f) => fieldRow.get(f)?.[enIdx] ?? '';

for (const [code, t] of Object.entries(L)) {
  if (code.startsWith('_')) continue;
  let col = hdr.indexOf(code);
  if (col < 0) { hdr.push(code); col = hdr.length - 1; }
  const put = (field, val) => { const r = fieldRow.get(field); if (r) { while (r.length <= col) r.push(''); r[col] = val ?? ''; } else if (val) console.log(`note: template has no row "${field}" (${code})`); };
  const description = [t.intro, '', t.freeHead, ...t.free.map((x) => '• ' + x), '', t.packsHead, t.packs, '', t.priceLine.replace('{PRICES}', PRICE_FORMS[code](...PRICES.split('|').map((x) => x.trim()))), '', NOTE[noteFor[code]]].join('\n');
  put('Title', 'Enter Space Light');
  put('ShortTitle', 'Enter Space Light');
  put('Description', cap(description, 10000, `${code} description`));
  put('ShortDescription', cap(t.short, 200, `${code} short description`));
  put('ReleaseNotes', cap((VERSION ? VERSION + ' · ' : '') + t.notes, 1500, `${code} release notes`));
  t.features.forEach((f, i) => put(`Feature${i + 1}`, cap(f, 200, `${code} feature ${i + 1}`)));
  t.keywords.forEach((k, i) => put(`SearchTerm${i + 1}`, cap(k, 30, `${code} keyword ${i + 1}`)));
  put('DevStudio', enCell('DevStudio'));
  put('CopyrightTrademarkInformation', enCell('CopyrightTrademarkInformation'));
  put('OverrideLogosForWin10', 'False');
  for (let i = 1; i <= 3; i++) { put(`DesktopScreenshot${i}`, enCell(`DesktopScreenshot${i}`)); put(`DesktopScreenshotCaption${i}`, t.captions[i - 1]); }
}
const width = hdr.length;
for (const r of rows) while (r.length < width) r.push('');
writeFileSync(OUT, '﻿' + rows.map((r) => r.map(esc).join(',')).join('\r\n') + '\r\n');
console.log(`wrote ${OUT}: ${rows.length} rows x ${width} cols`);
