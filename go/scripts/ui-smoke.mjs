// Click-through of the paid tabs in a real Chrome. Started by
// internal/daemon/e2e_packsui_test.go (TestE2EPacksUI), which seeds a sandboxed
// daemon and passes everything in through the environment:
//   ESL_LOGIN_URL    one-time login link for the settings window
//   ESL_LICENSE_KEY  a key that unlocks every pack (typed into Settings → Packs)
//   ESL_MEDIA_ROOT   folder behind the remote "media", to check deletes on disk
//                    (empty when the storage is a simulated cloud; the Go side checks)
//   ESL_UI_DOPPEL_PATH  folder for Doppel to scan (default: the whole storage)
//   ESL_EXPECT_VIDEO  the sample video is a real one: it must actually play
//   ESL_UI_SHOTS     folder for screenshots (CI uploads it)
// Needs playwright-core and a Chrome: `npm i playwright-core` (NODE_PATH works).
// Prints "UI SMOKE OK" only when every step passed.
import assert from 'node:assert/strict';
import { existsSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const { chromium } = require('playwright-core');

const { ESL_LOGIN_URL, ESL_LICENSE_KEY, ESL_MEDIA_ROOT, ESL_UI_SHOTS } = process.env;
for (const [k, v] of Object.entries({ ESL_LOGIN_URL, ESL_LICENSE_KEY, ESL_UI_SHOTS })) assert.ok(v, `${k} is required`);
mkdirSync(ESL_UI_SHOTS, { recursive: true });

const browser = await chromium.launch({ channel: process.env.ESL_BROWSER_CHANNEL || 'chrome', args: ['--autoplay-policy=no-user-gesture-required'] });
const page = await browser.newPage({ viewport: { width: 1200, height: 900 } });
const problems = [];
page.on('pageerror', (e) => problems.push('page error: ' + e.message));
page.on('console', (m) => { if (m.type() === 'error' && !/402|Failed to load resource/.test(m.text())) problems.push('console: ' + m.text()); });

let step = 0;
async function shot(name) { await page.screenshot({ path: join(ESL_UI_SHOTS, `${String(++step).padStart(2, '0')}-${name}.png`) }); }
async function tab(name) { await page.click(`#tabs button[data-tab="${name}"]`); await page.waitForSelector(`#${name}.tab.on`); }
const section = (name) => page.locator(`#${name}`);
async function run(name, fn) {
  try { await fn(); console.log('ok  ' + name); }
  catch (e) { await shot('FAILED-' + name.replace(/\W+/g, '-')).catch(() => {}); console.log('FAIL ' + name + ': ' + e.message); throw e; }
}

const SUPPORT = /completely optional/i;

await page.goto(ESL_LOGIN_URL);
await page.waitForSelector('#tabs');

// 1. Locked: every pack shows what it is, a way to get it, and the support note.
await run('every pack is locked without a key', async () => {
  for (const [id, title] of [['photos', 'Photos'], ['music', 'Music'], ['theater', 'Theater'], ['doppel', 'Doppel'], ['inspector', 'Space Inspector']]) {
    await tab(id);
    const s = section(id);
    await s.locator('.card.locked').waitFor();
    assert.match(await s.locator('.card.locked h2').innerText(), new RegExp(title.split(' ').pop(), 'i'));
    assert.equal(await s.locator('.card.locked button.primary').count(), 1, `${id}: one button that opens the plans`);
    assert.match(await s.locator('.card.locked').innerText(), /Stripe/, `${id}: the payment provider is named`);
    assert.match(await s.locator('.support-note').innerText(), SUPPORT, `${id}: support note`);
  }
  await shot('locked');
});

// 1b. The plans screen: premium, accessible, honest. Captured in light, dark,
// reduced motion and a narrow window for the contact sheet.
await run('the plans screen sells the plans and keeps the disclosures', async () => {
  await tab('photos');
  await section('photos').locator('.card.locked button.primary').click();
  const dlg = page.locator('dialog.plans');
  await dlg.waitFor();
  await dlg.locator('.plan').first().waitFor();
  assert.equal(await dlg.locator('.plan').count(), 3, 'yearly, monthly and lifetime');
  assert.equal(await dlg.locator('.benefit').count(), 5, 'five live previews');
  const text = await dlg.innerText();
  assert.match(text, /Save 58%/, 'the saving is computed from the prices');
  assert.match(text, /\$49\.99/); assert.match(text, /\$9\.99/); assert.match(text, /\$149\.99/);
  assert.match(text, /between \$9\.99 and \$149\.99/, 'price range stated (policy 10.8.4)');
  assert.match(text, /Stripe/, 'the payment provider is named (policy 10.8.2)');
  assert.match(text, /You pay nothing today\. On \w+ \d+ it is \$49\.99 for a year, unless you cancel before then\./, 'the day and price of the first payment');
  assert.match(text, /link\.com/, 'where to cancel or ask for the money back');
  assert.match(text, SUPPORT, 'the optional-support note');
  assert.equal(await dlg.locator('.plan input:checked').getAttribute('value'), 'yearly', 'yearly is preselected');
  assert.match(await dlg.locator('.cta').innerText(), /Start 7-day free trial/);
  await page.waitForTimeout(900);
  await shot('plans-light');
  await dlg.locator('.plan[data-plan="lifetime-owner"]').click();
  assert.match(await dlg.locator('.cta').innerText(), /Buy Lifetime/);
  assert.match(await dlg.locator('.plans-terms').innerText(), /One payment/);
  await shot('plans-lifetime');
  await dlg.locator('.plan[data-plan="monthly"]').click();
  assert.equal(await dlg.locator('.cta').innerText(), 'Subscribe', 'the monthly plan has no free trial');
  assert.match(await dlg.locator('.plans-terms').innerText(), /^\$9\.99 today.*no free trial/);
  assert.doesNotMatch(await dlg.locator('.plan[data-plan="monthly"]').innerText(), /free/i);
  await page.keyboard.press('ArrowLeft'); // radio group is keyboard operable
  await page.emulateMedia({ colorScheme: 'dark' });
  await page.waitForTimeout(500);
  await shot('plans-dark');
  await page.emulateMedia({ colorScheme: 'light', reducedMotion: 'reduce' });
  await page.waitForTimeout(300);
  const anim = await dlg.locator('.pv-bar').first().evaluate((el) => getComputedStyle(el).animationName);
  assert.equal(anim, 'none', 'reduced motion stops the previews');
  await shot('plans-reduced-motion');
  await page.setViewportSize({ width: 560, height: 900 });
  await page.waitForTimeout(300);
  await shot('plans-narrow');
  const overflow = await dlg.evaluate((el) => el.scrollWidth > el.clientWidth + 1);
  assert.ok(!overflow, 'no sideways scroll when narrow');
  await page.setViewportSize({ width: 1200, height: 900 });
  await page.emulateMedia({ colorScheme: null, reducedMotion: null });
  await page.keyboard.press('Escape');
  await dlg.waitFor({ state: 'hidden' });
});

// 2. Free core stays usable while locked.
await run('free tabs still work while locked', async () => {
  await tab('drives');
  await section('drives').locator('h1').waitFor();
  await tab('syncs');
  await tab('remotes');
  assert.ok(await page.locator('#remote-list').innerText(), 'remotes list');
});

// 3. Unlock through the UI.
await run('a license key unlocks the packs from Settings', async () => {
  await tab('settings');
  const card = page.locator('#license-card');
  await card.locator('.support-note').waitFor();
  await card.getByPlaceholder('Paste your license key').fill(ESL_LICENSE_KEY);
  await card.getByRole('button', { name: 'Unlock' }).click();
  await card.getByText('Licensed').first().waitFor();
  assert.equal(await card.getByText('Unlocked', { exact: true }).count(), 5);
  await shot('unlocked');
});

// 4. Space Inspector.
await run('Space Inspector scans, drills down and deletes', async () => {
  await tab('inspector');
  const s = section('inspector');
  await s.getByRole('button', { name: 'Scan', exact: true }).click();
  await s.getByRole('button', { name: /Junk/ }).waitFor();
  await shot('inspector-root');
  // Junk holds one big and one small file; Photos and others are folders too.
  await s.getByRole('button', { name: /Junk/ }).click();
  await s.getByText('big.bin').waitFor();
  const row = s.locator('.space-row', { hasText: 'big.bin' });
  assert.match(await row.innerText(), /KB|MB|bytes|B/i);
  // Select all here ticks both files, and pressing it again clears them.
  await s.getByRole('button', { name: 'Select all here' }).click();
  await page.waitForFunction(() => document.querySelectorAll('#inspector .space-row input:checked').length === 2, null, { timeout: 15000 });
  await s.getByRole('button', { name: 'Select all here' }).click();
  await page.waitForFunction(() => document.querySelectorAll('#inspector .space-row input:checked').length === 0, null, { timeout: 15000 });
  await s.locator('.space-row', { hasText: 'big.bin' }).locator('input[type=checkbox]').check();
  await page.waitForFunction(() => document.querySelectorAll('#inspector .space-row input:checked').length === 1, null, { timeout: 15000 });
  await shot('inspector-selected');
  await s.getByRole('button', { name: /^Delete 1/ }).click();
  await page.locator('#dlg').getByRole('button', { name: 'Delete', exact: true }).click();
  await s.locator('.space-row', { hasText: 'big.bin' }).waitFor({ state: 'detached' });
  if (ESL_MEDIA_ROOT) {
    assert.ok(!existsSync(join(ESL_MEDIA_ROOT, 'Junk', 'big.bin')), 'big.bin should be gone from the storage');
    assert.ok(existsSync(join(ESL_MEDIA_ROOT, 'Junk', 'small.bin')), 'small.bin must stay');
  }
});

// 5. Doppel.
await run('Doppel finds exact and look-alike pictures and cleans up safely', async () => {
  await tab('doppel');
  const s = section('doppel');
  if (process.env.ESL_UI_DOPPEL_PATH) await s.locator('input[placeholder^="Whole storage"]').fill(process.env.ESL_UI_DOPPEL_PATH);
  await s.getByText('Also find look-alike pictures').click();
  await s.getByRole('button', { name: 'Find duplicates' }).click();
  await s.getByText('Exact copies').first().waitFor({ timeout: 60000 });
  await s.getByText('Look-alikes').first().waitFor({ timeout: 60000 });
  await shot('doppel-groups');
  await s.getByRole('button', { name: 'Select the extras' }).click();
  await page.waitForFunction(() => document.querySelectorAll('#doppel .dop-file input:checked').length >= 2, null, { timeout: 15000 });
  // Every group keeps one file unselected.
  assert.ok(await s.locator('.dop-file input:not(:checked)').count() >= 2);
  // Keep all clears the selection; Invert swaps it; the extras come back with one click.
  await s.getByRole('button', { name: 'Keep all' }).click();
  await page.waitForFunction(() => document.querySelectorAll('#doppel .dop-file input:checked').length === 0, null, { timeout: 15000 });
  await s.getByRole('button', { name: 'Invert' }).click();
  await page.waitForFunction(() => { const all = document.querySelectorAll('#doppel .dop-file input'); return all.length >= 4 && document.querySelectorAll('#doppel .dop-file input:checked').length === all.length; }, null, { timeout: 15000 });
  await s.getByRole('button', { name: 'Select the extras' }).click();
  await page.waitForFunction(() => document.querySelectorAll('#doppel .dop-file input:checked').length >= 2 && document.querySelectorAll('#doppel .dop-file input:not(:checked)').length >= 2, null, { timeout: 15000 });
  await s.getByRole('button', { name: /^Delete \d+/ }).click();
  await page.locator('#dlg').getByRole('button', { name: 'Delete', exact: true }).click();
  await s.getByText('No duplicates found.').waitFor({ timeout: 30000 });
  if (ESL_MEDIA_ROOT) {
    const left = ['IMG_20240315_a.png', 'IMG_20240316_b.png', 'IMG_20240317_copy.png'].filter((n) => existsSync(join(ESL_MEDIA_ROOT, 'Photos', '2024', '03', n)));
    assert.ok(left.length >= 1 && left.length < 3, `one copy must always stay, files left: ${left}`);
  }
});

// 6. Photos: timeline → month → real previews → viewer.
await run('Photos browses by date and shows previews', async () => {
  await tab('photos');
  const s = section('photos');
  await s.getByRole('button', { name: 'Scan', exact: true }).click();
  await s.getByRole('button', { name: 'Timeline' }).waitFor({ timeout: 60000 });
  await s.getByRole('button', { name: /^Whole year/ }).first().waitFor();
  await s.getByRole('button', { name: /^Mar/ }).first().click();
  const img = s.locator('.tile img').first();
  await img.waitFor();
  await page.waitForFunction((el) => el.complete && el.naturalWidth > 0, await img.elementHandle());
  await shot('photos-month');
  await img.click();
  const big = page.locator('#dlg .stage img');
  await big.waitFor();
  await page.waitForFunction((el) => el.complete && el.naturalWidth > 0, await big.elementHandle());
  await shot('photos-viewer');
  await page.locator('#dlg').getByRole('button', { name: 'Close' }).last().click();
  await s.getByRole('button', { name: 'Albums' }).click();
  await s.locator('.tile').first().waitFor();
});

// 7. Music: a real song really plays, and seeking works.
await run('Music plays a song and seeks within it', async () => {
  await tab('music');
  const s = section('music');
  await s.getByRole('button', { name: 'Scan', exact: true }).click();
  await s.getByRole('button', { name: 'Test Band' }).waitFor({ timeout: 60000 });
  // Embedded tags win over folder names: the song in Misc/ lists under its tagged artist.
  await s.getByRole('button', { name: 'Tagged Artist' }).waitFor({ timeout: 30000 });
  await s.getByRole('button', { name: 'Test Band' }).click();
  await s.getByRole('button', { name: /Tone/ }).click();
  await page.waitForFunction(() => { const a = document.querySelector('#music audio'); return a && a.duration > 1 && a.currentTime > 0; }, null, { timeout: 30000 });
  const ok = await page.evaluate(async () => {
    const a = document.querySelector('#music audio');
    a.currentTime = 1.2;
    await new Promise((r) => a.addEventListener('seeked', r, { once: true }));
    return a.currentTime > 1 && !a.error;
  });
  assert.ok(ok, 'seek failed');
  await shot('music');
  await s.getByRole('button', { name: '＋' }).first().click();
  await page.locator('#dlg input[placeholder="Playlist name"]').fill('Smoke');
  await page.locator('#dlg').getByRole('button', { name: 'Add' }).click();
  await page.waitForFunction(() => /Added to Smoke/.test(document.getElementById('toast').textContent));
  // The listen was counted, so it shows under Recently played.
  await s.getByRole('button', { name: '← Artists' }).click();
  await s.getByRole('button', { name: 'Recently played' }).click();
  await s.getByRole('button', { name: /Tone/ }).waitFor({ timeout: 30000 });
  await s.getByText(/1 play/).waitFor();
});

// 8. Theater: shelf with details from .nfo, poster, and the video stream is reachable.
await run('Theater shows the shelf, details and streams the file', async () => {
  await tab('theater');
  const s = section('theater');
  await s.getByRole('button', { name: 'Scan', exact: true }).click();
  await s.getByRole('button', { name: /Sample Film/ }).waitFor({ timeout: 60000 });
  await s.getByRole('button', { name: /Show/ }).first().waitFor();
  const poster = s.locator('.tile.poster img').first();
  await page.waitForFunction((el) => el.complete && el.naturalWidth > 0, await poster.elementHandle());
  await shot('theater-shelf');
  await s.getByRole('button', { name: /Sample Film/ }).click();
  await page.locator('#dlg').getByText('A film made for the click-through test.').waitFor();
  await page.locator('#dlg').getByRole('button', { name: 'Play' }).click();
  const video = page.locator('#dlg video.theater-video');
  await video.waitFor();
  const src = await video.getAttribute('src');
  const res = await page.request.get(new URL(src, ESL_LOGIN_URL).toString(), { headers: { Range: 'bytes=0-9' } });
  assert.equal(res.status(), 206);
  assert.equal((await res.body()).length, 10);
  if (process.env.ESL_EXPECT_VIDEO) {
    // A real H.264/AAC clip: it must decode and play, and seeking must work.
    await page.waitForFunction(() => { const v = document.querySelector('#dlg video'); return v && v.readyState >= 2 && v.duration > 5 && v.currentTime > 0.2 && !v.error; }, null, { timeout: 60000 });
    const seeked = await page.evaluate(async () => {
      const v = document.querySelector('#dlg video');
      v.currentTime = 4;
      await new Promise((r) => v.addEventListener('seeked', r, { once: true }));
      return v.currentTime >= 3.9 && !v.error && v.videoWidth === 320;
    });
    assert.ok(seeked, 'the video would not seek');
  }
  // The .srt beside the film is offered as a subtitle track and its cues load.
  await page.waitForFunction(() => { const v = document.querySelector('#dlg video'); return v && v.textTracks.length === 1; }, null, { timeout: 15000 });
  const cue = await page.evaluate(async () => {
    const v = document.querySelector('#dlg video');
    const t = v.textTracks[0];
    t.mode = 'showing';
    for (let i = 0; i < 100 && !(t.cues && t.cues.length); i++) await new Promise((r) => setTimeout(r, 100));
    return t.cues && t.cues.length ? t.cues[0].text : '';
  });
  assert.equal(cue, 'Subtitle line one.');
  await shot('theater-player');
  await page.locator('#dlg').getByRole('button', { name: 'Close' }).last().click();
  // Search finds titles and episodes.
  await s.locator('input[type=search]').fill('pilot');
  await s.getByRole('button', { name: /Show .*Pilot/ }).waitFor({ timeout: 15000 });
});

await browser.close();
assert.deepEqual(problems, [], 'the page reported errors:\n' + problems.join('\n'));
console.log('UI SMOKE OK');
