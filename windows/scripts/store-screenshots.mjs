// Drives the app window (an Edge app window started with --remote-debugging-port) so the
// screenshot script can capture the screen. Usage: node store-screenshots.mjs <syncs|packs|drives>
import { chromium } from 'playwright-core';

const view = process.argv[2];
const browser = await chromium.connectOverCDP('http://127.0.0.1:9222');
const page = browser.contexts().flatMap((c) => c.pages()).find((p) => p.url().startsWith('http://127.0.0.1') || p.url().startsWith('http://localhost'));
if (!page) throw new Error('no app page');
await page.bringToFront();
if (view === 'syncs') {
  await page.evaluate(() => showTab('syncs'));
  await page.waitForSelector('#sync-list .item');
} else if (view === 'drives') {
  await page.evaluate(() => showTab('drives'));
  await page.waitForSelector('#drive-list .item');
} else if (view === 'packs') {
  await page.evaluate(() => showTab('settings'));
  await page.waitForSelector('#license-card h2');
  await page.evaluate(() => {
    const c = document.getElementById('license-card');
    window.scrollTo(0, 0);
    c.scrollIntoView({ block: 'start' });
    window.scrollBy(0, -120);
  });
}
await page.evaluate(() => document.activeElement && document.activeElement.blur());
await page.waitForTimeout(800);
await browser.close().catch(() => {});
