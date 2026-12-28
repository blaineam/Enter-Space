#!/usr/bin/env node
// The Google Play edition must not mention that anything can be bought: not in the store text, not
// in the app. No dependencies.
//
//   node tools/play-words.mjs                 the store text and screenshot headlines in play/
//   node tools/play-words.mjs <file.aab>      also a built Play bundle (build-android.sh runs this)
//
// In a bundle it proves four things: the engine was built with the `play` tag, its window is the
// Play one byte for byte, no line of the direct edition's purchase screens is inside, and the Android
// shell's own sentences have none of the words below. It can't prove that no Go message is wrong: the
// engine is one binary with the direct edition's sentences still in it, picked at run time. Go tests
// (internal/daemon/play_test.go) read what each limit really answers. Nor can it see pictures.
import { execFileSync } from 'node:child_process';
import { readFileSync, readdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const here = (p) => fileURLToPath(new URL(p, import.meta.url));
const WEB = here('../../go/internal/ui/web/');
const PLAY = here('../play/');

// Whole words in Latin script. "Free and open source" and "Open source licenses" are fine.
const words = (list) => new RegExp(`(?<![\\p{L}\\p{N}_-])(?:${list})(?![\\p{L}\\p{N}_])`, 'iu');
export const BUYING = words([
  'paid', 'pay', 'pays', 'payments?', 'paywall\\w*', 'buy', 'bought', 'purchas\\w*', 'subscri(?:be|bed|ber|bers|ption|ptions)', 'premium', 'upgrad\\w*',
  'packs?', 'plans?', 'pricing', 'prices?', 'checkout', 'lifetime', 'trials?', 'stripe', 'licen[cs]e key', 'your licen[cs]e',
  'free (?:tier|app|account|plan|version|edition)', '(?:pro|full|paid|direct|other) (?:version|edition|build)',
].join('|'));

// The store text also may not send anyone to another edition, or promise what this one doesn't do
// (schedules, making versioned backups, several accounts).
export const STORE = {
  'en-US': words('schedul\\w*|daily|automatic backups?|every account|old versions'),
  'de-DE': words('kostenpflichtig\\w*|bezahl\\w*|kauf\\w*|abo\\w*|testversion|freischalt\\w*|zeitplan\\w*|täglich|geplante\\w*|alle konten|alten versionen'),
  'es-ES': words('de pago|pag(?:o|os|ar)|compr(?:a|as|ar)|suscri\\w*|prueba gratuita|desbloque\\w*|program(?:a|ar|adas?|ados?)|a diario|todas tus cuentas|versiones'),
  'fr-FR': words('payant\\w*|achat\\w*|achet\\w*|abonn\\w*|essai|débloqu\\w*|planifi\\w*|horaire\\w*|chaque jour|tous vos comptes|versions'),
  'it-IT': words('a pagamento|acquist\\w*|abbonament\\w*|prova gratuita|sblocc\\w*|pianific\\w*|ogni giorno|tutti gli account|versioni'),
  'pt-BR': words('pag[oa]s?|pagamento\\w*|compr(?:a|as|ar)|assin\\w*|teste grátis|desbloque\\w*|agend\\w*|todos os dias|todas as contas|versões'),
  'ja-JP': /有料|購入|課金|サブスク|定期購読|プレミアム|アンロック|スケジュール|毎日|すべてのアカウント|古い版/u,
  'ko-KR': /유료|구매|결제|구독|프리미엄|잠금 해제|일정에|예약|매일|모든 계정|이전 버전/u,
  'zh-CN': /付费|购买|订阅|高级版|专业版|解锁|定时|按计划|每天多次|所有账户|旧版本/u,
};
const ELSEWHERE = /https?:|www\.|wemiller|\bAPK\b|F-Droid|GitHub|iPhone|iPad|Apple TV|\bMac\b/iu;

/** Every sentence of play/ that says something it may not: [{ where, word, text }]. */
export function scanStoreText(dir = PLAY) {
  const found = [];
  const check = (where, language, text) => {
    if (!STORE[language]) return found.push({ where, word: '(no word list for this language: add one to STORE)', text: '' });
    for (const line of text.split('\n')) {
      for (const rule of [BUYING, STORE[language], ELSEWHERE]) {
        const hit = line.match(rule);
        if (hit) found.push({ where, word: hit[0], text: line });
      }
    }
  };
  for (const language of readdirSync(dir + 'listings')) {
    for (const file of ['title.txt', 'short_description.txt', 'full_description.txt']) check(`listings/${language}/${file}`, language, readFileSync(`${dir}listings/${language}/${file}`, 'utf8'));
  }
  for (const [language, lines] of Object.entries(JSON.parse(readFileSync(dir + 'shots/headlines.json', 'utf8')))) {
    for (const [name, text] of Object.entries(lines)) check(`shots/headlines.json ${language} ${name}`, language, text.replaceAll('\n', ' '));
  }
  return found;
}

/** Readable text inside a compiled file. */
function strings(bytes) { return bytes.toString('latin1').match(/[\x20-\x7e]{6,}/g) || []; }

const PLAY_FILES = ['index.html', 'app.js', 'play.js', 'style.css'];
const DIRECT_FILES = ['freetier.js', 'packs.js', 'plans.js'];

/** Problems with a built bundle, as sentences. `read(name)` gives an entry's bytes. */
export function scanBundle(names, read) {
  const problems = [];
  const engines = names.filter((n) => /^base\/lib\/[^/]+\/libgojni\.so$/.test(n));
  if (!engines.length) problems.push('no engine (libgojni.so) in the bundle');
  const shared = new Set(PLAY_FILES.flatMap((f) => readFileSync(WEB + f, 'utf8').split('\n')));
  for (const name of engines) {
    const lib = read(name);
    const tags = lib.toString('latin1').match(/build\t-tags=([^\n]*)\n/);
    if (!tags || !tags[1].split(',').includes('play')) problems.push(`${name} was not built with the play tag`);
    for (const file of PLAY_FILES) if (!lib.includes(readFileSync(WEB + file))) problems.push(`${name} does not carry this ${file}`);
    for (const file of DIRECT_FILES) {
      // Short lines ("});") prove nothing; a long one is that file's own.
      const line = readFileSync(WEB + file, 'utf8').split('\n').find((l) => l.length >= 40 && !shared.has(l) && lib.includes(l));
      if (line) problems.push(`${name} carries ${file}: ${line.trim().slice(0, 90)}`);
    }
  }
  const shell = names.filter((n) => /^base\/(dex\/.*\.dex|resources\.pb|manifest\/AndroidManifest\.xml)$/.test(n));
  if (!shell.some((n) => n.endsWith('.dex')) || !shell.includes('base/resources.pb')) problems.push('no Android code or resources in the bundle');
  for (const name of shell) {
    // Only sentences: single words are class and method names.
    for (const s of strings(read(name))) if (s.includes(' ') && BUYING.test(s)) problems.push(`${name} says: ${s.trim().slice(0, 160)}`);
  }
  return problems;
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  const problems = scanStoreText().map((f) => `${f.where}: “${f.word}” in: ${f.text}`);
  const bundle = process.argv[2];
  if (bundle) {
    const zip = (...args) => execFileSync('unzip', args, { maxBuffer: 1 << 30 });
    problems.push(...scanBundle(zip('-Z1', bundle).toString().trim().split('\n'), (name) => zip('-p', bundle, name)));
  }
  if (problems.length) {
    console.error(problems.join('\n') + `\n${problems.length} problem(s): the Google Play edition may not say this.`);
    process.exit(1);
  }
  console.log(`Play edition: nothing about buying in the store text${bundle ? ' or in the bundle' : ''}.`);
}
