'use strict';
// The plans screen: what the paid packs do, shown live, and the choice between
// yearly, monthly and Lifetime. Plain DOM like app.js (h, fill, api, buyPlan,
// renderLicense, showTab, supportNote come from app.js and packs.js). No inline
// style attributes (the CSP forbids them): motion and layout are classes.
//
// Prices come from the licensing service (price_cents + currency on each plan);
// nothing is hard-coded. Without a price a card says to see it at checkout and
// no saving is claimed. Microsoft Store policy 10.8.2/10.8.4 wording stays on
// the screen: the payment provider is named, the range of prices and the trial
// terms are stated, and nothing is charged until the buyer confirms.

// Pure helpers, exported for the unit tests.
function planMoney(cents, currency, locale) {
  if (!(cents > 0)) return '';
  try { return new Intl.NumberFormat(locale || undefined, { style: 'currency', currency: currency || 'USD' }).format(cents / 100); }
  catch { return (cents / 100).toFixed(2); }
}
// How much cheaper a year is than twelve months, in whole percent (0 if unknown).
function yearlySaving(monthly, yearly) {
  if (!(monthly > 0) || !(yearly > 0)) return 0;
  const pct = Math.round((1 - yearly / (monthly * 12)) * 100);
  return pct > 0 ? pct : 0;
}
// How many years of the yearly plan Lifetime costs (rounded), 0 if unknown.
function lifetimeYears(lifetime, yearly) {
  if (!(lifetime > 0) || !(yearly > 0)) return 0;
  return Math.max(1, Math.round(lifetime / yearly));
}
function priceRange(plans) {
  const cents = plans.map((p) => p.price_cents).filter((c) => c > 0);
  return cents.length ? { lo: Math.min(...cents), hi: Math.max(...cents), currency: (plans.find((p) => p.price_cents > 0) || {}).currency } : null;
}
// The free days of one plan. Each plan answers for itself: only the yearly one has a trial, and
// the monthly one is charged at once.
function trialDays(p) { return (p && p.free_trial_days) || 0; }
// The day a trial that starts now turns into a payment, as the buyer's calendar writes it.
function chargeDay(days, from, locale) {
  const d = new Date(from); d.setDate(d.getDate() + days);
  return d.toLocaleDateString(locale || undefined, { month: 'long', day: 'numeric' });
}
// What the chosen plan costs and when, said before anyone is sent to the checkout.
function planTerms(id, p, now, locale) {
  if (!p) return '';
  const price = planMoney(p.price_cents, p.currency, locale);
  if (id === 'lifetime-owner') return `One payment${price ? ' of ' + price : ''}, no subscription and no trial.`;
  const every = id === 'yearly' ? 'year' : 'month';
  const days = trialDays(p);
  if (!days) return `${price ? price + ' today, then the same every ' + every : 'You pay when you confirm, then every ' + every}. Cancel any time. There is no free trial on this plan.`;
  const day = chargeDay(days, now, locale);
  return `You pay nothing today. On ${day} ${price ? `it is ${price} for a ${every}` : `the first ${every} is charged`}, unless you cancel before then. Enter Space reminds you two days earlier.`;
}
if (typeof module !== 'undefined') module.exports = { planMoney, yearlySaving, lifetimeYears, priceRange, trialDays, chargeDay, planTerms };

const reducedMotion = () => !!(window.matchMedia && matchMedia('(prefers-reduced-motion: reduce)').matches);

// ---- the live previews: small, honest sketches of the real screens ----------
function previewDoppel() {
  const tile = (cls) => h('span', { class: 'pv-photo ' + cls }, h('i', {}), h('i', {}));
  return h('div', { class: 'pv pv-doppel', 'aria-hidden': 'true' },
    h('div', { class: 'pv-pair' },
      h('div', { class: 'pv-cell keep' }, tile('a'), h('b', {}, 'Keep')),
      h('div', { class: 'pv-cell drop' }, tile('a'), h('b', {}, 'Remove'))),
    h('div', { class: 'pv-meta' }, 'Same photo · 2 copies · save 4.2 MB'));
}
function previewInspector() {
  const rows = [['Videos', 'w9', '38 GB'], ['Photos', 'w7', '21 GB'], ['Backups', 'w5', '12 GB'], ['Music', 'w3', '6 GB'], ['Documents', 'w2', '3 GB']];
  return h('div', { class: 'pv pv-inspector', 'aria-hidden': 'true' },
    ...rows.map(([n, w, sz], i) => h('div', { class: 'pv-row r' + i }, h('span', {}, n), h('span', { class: 'pv-bar ' + w }), h('em', {}, sz))));
}
function previewPhotos() {
  return h('div', { class: 'pv pv-photos', 'aria-hidden': 'true' },
    ...['a', 'b', 'c', 'd', 'e', 'f'].map((k, i) => h('span', { class: 'pv-photo ' + k + ' t' + i }, h('i', {}), h('i', {}))));
}
function previewMusic() {
  return h('div', { class: 'pv pv-music', 'aria-hidden': 'true' },
    h('span', { class: 'pv-art' }),
    h('div', { class: 'pv-eq' }, ...[0, 1, 2, 3, 4, 5, 6].map((i) => h('i', { class: 'e' + i }))),
    h('div', { class: 'pv-meta' }, 'Artist · Album · 3:42'));
}
function previewTheater() {
  return h('div', { class: 'pv pv-theater', 'aria-hidden': 'true' },
    ...['a', 'b', 'c'].map((k, i) => h('span', { class: 'pv-poster ' + k + ' p' + i }, h('i', {}))));
}

const BENEFITS = [
  { id: 'doppel', title: 'Doppel', line: 'Finds the same photo twice, even renamed, and lets you keep the best.', pv: previewDoppel },
  { id: 'inspector', title: 'Space Inspector', line: 'See which folders use your space, biggest first, and clean up in one go.', pv: previewInspector },
  { id: 'photos', title: 'Photos', line: 'Your cloud folders as a timeline and albums, with a slideshow.', pv: previewPhotos },
  { id: 'music', title: 'Music', line: 'Artists, albums and play history from the tags in your files.', pv: previewMusic },
  { id: 'theater', title: 'Theater', line: 'A shelf of your movies and shows, with subtitles and search.', pv: previewTheater },
];

// ---- the dialog --------------------------------------------------------------
async function openPlans() {
  let dlg = $('plans-dlg');
  if (!dlg) {
    dlg = h('dialog', { id: 'plans-dlg', class: 'plans', 'aria-labelledby': 'plans-title' });
    document.body.appendChild(dlg);
    dlg.addEventListener('click', (e) => { if (e.target === dlg) dlg.close(); }); // the backdrop
  }
  let offered = [];
  let err = '';
  try { offered = await api('GET', '/api/license/plans'); } catch (e) { err = e.message || String(e); }
  const by = (id) => offered.find((p) => p.plan === id);
  const yearly = by('yearly'), monthly = by('monthly'), life = by('lifetime-owner');
  const locale = navigator.language;
  const money = (p) => (p ? planMoney(p.price_cents, p.currency, locale) : '');
  const saving = yearlySaving(monthly && monthly.price_cents, yearly && yearly.price_cents);
  const years = lifetimeYears(life && life.price_cents, yearly && yearly.price_cents);
  const range = priceRange(offered);

  const status = h('p', { class: 'plans-status', role: 'status', 'aria-live': 'polite' });
  const say = (t, bad) => { status.textContent = t || ''; status.className = 'plans-status' + (bad ? ' error' : ''); };
  if (err) say(err, true);

  let choice = yearly ? 'yearly' : monthly ? 'monthly' : life ? 'lifetime-owner' : '';
  const cta = h('button', { class: 'primary big cta', type: 'button' });
  const terms = h('p', { class: 'plans-terms' });
  const radios = [];
  const refresh = () => {
    const p = by(choice);
    const isLife = choice === 'lifetime-owner';
    const trial = trialDays(p);
    cta.textContent = isLife ? 'Buy Lifetime' : trial ? `Start ${trial}-day free trial` : 'Subscribe';
    cta.disabled = !p;
    terms.textContent = planTerms(choice, p, Date.now(), locale);
    for (const r of radios) r.card.classList.toggle('on', r.input.value === choice);
  };
  const card = (id, p, name, big, per, extra, flag) => {
    if (!p) return null;
    const input = h('input', { type: 'radio', name: 'plan', value: id, checked: id === choice, 'aria-describedby': 'plan-' + id });
    input.addEventListener('change', () => { choice = id; refresh(); });
    const label = h('label', { class: 'plan' + (flag ? ' best' : ''), 'data-plan': id },
      input,
      flag ? h('span', { class: 'plan-flag' }, flag) : null,
      h('span', { class: 'plan-name' }, name),
      h('span', { class: 'plan-price', id: 'plan-' + id }, big || 'See price at checkout', per ? h('small', {}, ' ' + per) : null),
      h('span', { class: 'plan-extra' }, extra));
    radios.push({ input, card: label });
    return label;
  };
  const plansRow = h('div', { class: 'plans-row', role: 'radiogroup', 'aria-label': 'Choose a plan' },
    card('yearly', yearly, 'Yearly', money(yearly), 'per year', [saving ? `Save ${saving}% vs monthly` : '', trialDays(yearly) ? `Free until ${chargeDay(trialDays(yearly), Date.now(), locale)}` : ''].filter(Boolean).join(' · '), saving ? 'Best value' : 'Popular'),
    card('monthly', monthly, 'Monthly', money(monthly), 'per month', trialDays(monthly) ? `Free until ${chargeDay(trialDays(monthly), Date.now(), locale)}` : 'Cancel any time'),
    card('lifetime-owner', life, 'Lifetime', money(life), 'once', years > 1 ? `Pays for itself in ${years} years of yearly` : 'No subscription'));

  cta.addEventListener('click', async () => {
    cta.disabled = true;
    await buyPlan(choice, say);
    cta.disabled = false;
    if ($('license-card')) renderLicense();
    try { const L = await api('GET', '/api/license'); if (L.licensed) { dlg.close(); showTab('settings'); } } catch { /* stay open */ }
  });

  const rangeLine = range
    ? `Plans cost between ${planMoney(range.lo, range.currency, locale)} and ${planMoney(range.hi, range.currency, locale)}. `
    : '';
  fill(dlg,
    h('div', { class: 'plans-hero' },
      h('div', { class: 'plans-glow g1', 'aria-hidden': 'true' }), h('div', { class: 'plans-glow g2', 'aria-hidden': 'true' }),
      h('button', { class: 'plans-close', type: 'button', 'aria-label': 'Close', onclick: () => dlg.close() }, '×'),
      h('p', { class: 'plans-eyebrow' }, 'Enter Space'),
      h('h2', { id: 'plans-title' }, 'Everything in your cloud, ' , h('span', {}, 'unlocked.')),
      h('p', { class: 'plans-sub' }, 'Drives, syncs and backups stay free. One plan adds the tools that tidy and enjoy what you have stored.'),
      h('div', { class: 'plans-showcase' }, ...BENEFITS.map((b) => h('div', { class: 'benefit b-' + b.id }, b.pv(), h('h3', {}, b.title), h('p', {}, b.line))))),
    h('div', { class: 'plans-body' },
      plansRow,
      h('div', { class: 'plans-cta' }, cta, terms, status),
      h('ul', { class: 'plans-facts' },
        h('li', {}, 'One plan covers up to 10 of your computers.'),
        h('li', {}, 'Payment is handled by Stripe on a secure page in your browser. ' + rangeLine + 'Nothing is charged until you confirm there.'),
        h('li', {}, 'Changed your mind? ', ...manageNote()),
        LIFETIME_CODES ? h('li', {}, 'Mac or iPhone Lifetime owner? Use your code in Settings → Packs.') : null),
      supportNote(),
      h('div', { class: 'row end' }, h('button', { type: 'button', onclick: () => { dlg.close(); showTab('settings'); } }, LIFETIME_CODES ? 'I have a key or code' : 'I have a key'))));
  refresh();
  if (typeof dlg.showModal === 'function') { if (!dlg.open) dlg.showModal(); } else dlg.setAttribute('open', '');
  dlg.classList.toggle('still', reducedMotion());
  (radios.find((r) => r.input.checked) || { input: cta }).input.focus();
}
