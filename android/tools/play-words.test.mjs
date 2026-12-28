// node --test android/tools/play-words.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { BUYING, STORE, scanBundle, scanStoreText } from './play-words.mjs';

const web = (f) => readFileSync(new URL('../../go/internal/ui/web/' + f, import.meta.url));

test('the store text of every language keeps to what the Play edition does', () => {
  assert.deepEqual(scanStoreText(), []);
  assert.deepEqual(Object.keys(STORE).sort(), readdirSync(new URL('../play/listings', import.meta.url)).sort());
});

test('buying words are found, look-alikes are not', () => {
  for (const s of ['This is a paid feature.', 'See Plans', 'Upgrade now', 'Paste your license key', 'the free tier', 'Start your 7-day trial', 'the full version']) assert.match(s, BUYING, s);
  for (const s of ['Free and open source', 'Open source licenses', 'en arrière-plan', 'free disk space', 'Display', 'Unlock rclone.conf', 'Folder on this phone (optional)']) assert.doesNotMatch(s, BUYING, s);
});

test('a bundle is refused when it is the wrong edition or says the wrong thing', () => {
  const lib = 'base/lib/arm64-v8a/libgojni.so';
  const ui = [web('index.html'), web('app.js'), web('play.js'), web('style.css')];
  const good = {
    [lib]: Buffer.concat([Buffer.from('build\t-buildmode=c-shared\nbuild\t-tags=play\n'), ...ui]),
    'base/dex/classes.dex': Buffer.from('\0PaymentPlan\0Access to files on this phone\0'),
    'base/resources.pb': Buffer.from('\0Sync problems\0'),
  };
  const scan = (over = {}) => { const all = { ...good, ...over }; return scanBundle(Object.keys(all), (n) => all[n]); };
  assert.deepEqual(scan(), []);
  assert.match(scan({ [lib]: Buffer.concat(ui) }).join(), /not built with the play tag/);
  assert.match(scan({ [lib]: Buffer.concat([good[lib], web('plans.js')]) }).join(), /carries plans\.js/);
  assert.match(scan({ [lib]: Buffer.concat([good[lib].subarray(0, 60), ...ui.slice(0, 2)]) }).join(), /does not carry this play\.js/);
  assert.match(scan({ 'base/resources.pb': Buffer.from('\0Get the paid version\0') }).join(), /resources\.pb says/);
  assert.match(scanBundle([], () => null).join(), /no engine/);
});
