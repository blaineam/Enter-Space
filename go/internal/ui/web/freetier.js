'use strict';
// Free-tier helpers: what is paid (always labelled, always optional), and the
// free storage account picker. Pure functions first so node can test them.
// The Google Play edition ships play.js instead of this file (see ui.go).

// paid: does the licence cover this feature? `all` covers everything.
function hasFeature(license, feature) {
  const f = (license && license.features) || [];
  return f.includes('all') || f.includes(feature);
}

// freeAccountState says how to draw one remote in the Remotes tab.
//   tier: S.tier from /api/status; licence: S.license; name: the remote.
// Returns {isFree, canPick, wait} where wait is the time (ms) until the free
// account may be changed (0 when it may change now).
function freeAccountState(tier, license, name, now) {
  if (hasFeature(license, 'remotes')) return { isFree: false, canPick: false, wait: 0, applies: false };
  const free = (tier && tier.freeRemote) || '';
  const at = tier && tier.freeChangeAt ? Date.parse(tier.freeChangeAt) : 0;
  const wait = at > now ? at - now : 0;
  return { isFree: free === name, canPick: free !== name && wait === 0, wait, applies: true };
}

function waitText(ms) {
  const m = Math.ceil(ms / 60000);
  if (m < 60) return m + ' min';
  return Math.ceil(m / 60) + ' h';
}

// Free tier (one storage account, no saved syncs, nothing automatic): say what is paid, plainly, and where to look.
function limitReached(data) {
  if (data && data.paywall) toast(data.error + ' It is a paid feature, and paid features are optional: see Settings → Plans.', true);
}

const PAID_TAG = 'Paid · optional';
function paidTag() { return h('span', { class: 'badge paid', title: 'A paid feature. Paid features are optional; the free app stays free.' }, PAID_TAG); }

// Call from renderRemotes for each remote row's actions; returns nodes to add.
function freeAccountControls(r) {
  const st = freeAccountState(S.tier, S.license, r.name, Date.now());
  if (!st.applies) return { badge: null, button: null };
  if (st.isFree) return { badge: h('span', { class: 'badge' }, 'Free account'), button: null };
  const btn = h('button', {
    class: 'link', disabled: !st.canPick || undefined,
    title: st.wait ? 'The free account can be changed once a day. Try again in ' + waitText(st.wait) + '.' : 'Use this account for the free app',
    onclick: async () => { if (await act(() => api('PUT', '/api/free-remote', { name: r.name }), r.name + ' is now your free account')) refresh(); },
  }, 'Use as free account');
  return { badge: null, button: btn };
}

// Explains the free allowance at the top of Remotes and Syncs.
function freeTierNote() {
  if (hasFeature(S.license, 'remotes')) return null;
  return h('p', { class: 'hint' }, 'The free app works with one storage account (encryption layers on it are free), with up to two saved syncs you run by hand. More accounts, backups with old versions and anything that runs by itself are paid, and optional. Changing the free account is limited to once a day.');
}

// Labels the "When it runs" fieldset and the kinds of a sync dialog.
function labelSyncDialog(form) {
  if (!hasFeature(S.license, 'automation')) {
    const lg = form.querySelector('fieldset legend');
    if (lg) lg.append(paidTag());
  }
}

// Shown when a subscription ended: the other storage accounts are remembered, one can be used.
const LAPSED_NOTE = {
  en: 'Enter Space remembers your other storage accounts, but without a subscription only one can be used, and you can switch it once a day. Choose it in Remotes; renewing brings the rest back.',
  de: 'Enter Space merkt sich deine anderen Speicherkonten, aber ohne Abo kann nur eines genutzt werden, und du kannst es einmal am Tag wechseln. Wähle es unter Remotes; mit einem Abo sind alle wieder da.',
  es: 'Enter Space recuerda tus otras cuentas de almacenamiento, pero sin suscripción solo se puede usar una, y puedes cambiarla una vez al día. Elígela en Remotes; al renovar vuelven las demás.',
  fr: 'Enter Space se souvient de vos autres comptes de stockage, mais sans abonnement un seul est utilisable, et vous pouvez en changer une fois par jour. Choisissez-le dans Remotes ; le renouvellement rend les autres.',
  it: 'Enter Space ricorda i tuoi altri account di archiviazione, ma senza abbonamento se ne può usare uno solo, che puoi cambiare una volta al giorno. Sceglilo in Remotes; rinnovando tornano gli altri.',
  ja: 'Enter Space は他のストレージアカウントを記憶していますが、サブスクリプションがない間は 1 つだけ使え、切り替えは 1 日 1 回です。Remotes で選べます。更新すると残りも戻ります。',
  ko: 'Enter Space는 다른 저장소 계정을 기억하지만, 구독이 없으면 하나만 사용할 수 있고 하루에 한 번만 바꿀 수 있습니다. Remotes에서 선택하세요. 갱신하면 나머지가 돌아옵니다.',
  'pt-BR': 'O Enter Space lembra suas outras contas de armazenamento, mas sem assinatura só uma pode ser usada, e você pode trocá-la uma vez por dia. Escolha em Remotes; renovando, as outras voltam.',
  'zh-Hans': 'Enter Space 会记住你的其他存储账户，但没有订阅时只能使用一个，并且每天只能切换一次。请在 Remotes 中选择；续订后其余账户会恢复。',
};
function lapsedNote() {
  const l = navigator.language || 'en';
  return LAPSED_NOTE[l] || LAPSED_NOTE[l.split('-')[0]] || LAPSED_NOTE.en;
}

// --- Packs (license) -------------------------------------------------------
// One plan (monthly, or yearly with a free trial) unlocks every pack. Purchases
// go through the licensing service: the checkout page opens in the browser,
// this window polls until it is confirmed, then installs the licence. Mac/iOS
// Lifetime owners redeem a one-time code instead. A purchase works on up to 10
// computers.
// The Mac and iPhone app doesn't hand out Lifetime codes yet. Set this to true
// once it does: it shows the code field here and the line about it in plans.js.
const LIFETIME_CODES = false;
let buyPoll = 0;
async function buyPlan(plan, say) {
  const mine = ++buyPoll;
  say('Opening the secure checkout page...');
  let r;
  try { r = await api('POST', '/api/license/checkout', { plan }); } catch (e) { say(e.message || String(e), true); return; }
  if (r.licensed) { say('Unlocked. Thank you!'); renderLicense(); return; } // an earlier purchase was paid meanwhile
  window.open(r.url, '_blank', 'noopener');
  say('Waiting for the checkout. Finish it in the browser tab that just opened; this updates by itself.');
  for (let i = 0; i < 225 && mine === buyPoll; i++) {
    await new Promise((res) => setTimeout(res, 4000));
    if (mine !== buyPoll) return;
    try {
      const got = await api('POST', '/api/license/claim', { sessionId: r.sessionId });
      if (got && got.licensed) { say('Unlocked. Thank you!'); renderLicense(); return; }
    } catch (e) { say(e.message || String(e), true); return; }
  }
  if (mine === buyPoll) say('Still waiting. If you finished checkout, press the button again to check.', true);
}

// The compact call to action on the Packs card and the locked tabs: one button
// that opens the plans screen (plans.js). The trial and Stripe wording are
// repeated there, where the buyer chooses.
// Where a purchase is cancelled or refunded. Stripe sells it through Link, which mails the receipt.
function manageNote() {
  return ['Cancel a plan, or ask for your money back, at ',
    h('a', { href: 'https://link.com', target: '_blank', rel: 'noopener' }, 'link.com'),
    ' with the email address you paid with. Your receipt links there too. When a plan ends, none of your files are deleted.'];
}

// trialText says when a running trial turns into a payment. `trial` comes from the daemon, which
// remembers the trial that was started on this computer (a later cancellation is only known to Stripe).
const TRIAL_REMINDER_MS = 2 * 24 * 3600 * 1000;
function trialText(trial, now, locale) {
  const ends = trial ? Date.parse(trial.ends) : 0;
  if (!(ends > now)) return '';
  const day = new Date(ends).toLocaleDateString(locale || undefined, { weekday: 'long', month: 'long', day: 'numeric' });
  const price = planMoney(trial.priceCents, trial.currency, locale);
  return `Your free days end on ${day}. ${price ? price + ' is charged then' : 'Your plan is charged then'}, unless you cancelled.`;
}
function trialEndsSoon(trial, now) { const left = trial ? Date.parse(trial.ends) - now : 0; return left > 0 && left <= TRIAL_REMINDER_MS; }
// The banner of the last two days. Empty the rest of the time.
function accountBanner() {
  const t = S.tier && S.tier.trial;
  return trialEndsSoon(t, Date.now()) ? h('div', { class: 'banner info trial-ending' }, h('span', {}, trialText(t, Date.now()), ' ', ...manageNote())) : null;
}

async function subscribeRow() {
  return h('div', { class: 'plans-teaser' },
    h('button', { class: 'primary big', onclick: () => openPlans() }, 'See plans'),
    h('p', { class: 'hint' }, 'One plan unlocks every pack on up to 10 of your computers. Payment is handled by Stripe in your browser; nothing is charged until you confirm there.'));
}

async function renderInstalls(box) {
  let I;
  try { I = await api('GET', '/api/license/installs'); } catch { return; }
  if (!I.limit) return;
  fill(box,
    h('p', { class: 'hint' }, `This plan is on ${I.used} of ${I.limit} computers.`),
    ...(I.installs || []).map((x) => h('div', { class: 'permission' },
      h('div', {}, h('b', {}, x.label || 'A computer'), x.this ? h('span', { class: 'hint' }, 'this computer') : null),
      h('button', { onclick: async () => { try { await api('POST', '/api/license/unlink', { installId: x.install_id }); renderLicense(); } catch (e) { toast(e.message || String(e)); } } }, x.this ? 'Remove from this computer' : 'Remove'))));
}

async function renderLicense() {
  const card = $('license-card');
  let L;
  try { L = await api('GET', '/api/license'); } catch (e) { fill(card); return; }
  const have = new Set(L.features || []);
  const key = h('input', { placeholder: 'Paste your license key', spellcheck: 'false', autocomplete: 'off' });
  const msg = h('span', { class: 'hint' });
  const say = (t, bad) => { msg.textContent = t; msg.className = bad ? 'error' : 'hint'; };
  const save = async () => {
    say('');
    try {
      const got = await api('PUT', '/api/license', { key: key.value });
      key.value = '';
      if (got && got.status === 'pending') { say('The payment is not confirmed yet. Your plan unlocks by itself once it is.'); return; }
      renderLicense();
    }
    catch (e) { say(e.message || String(e), true); }
  };
  const code = h('input', { placeholder: 'Code from the Mac or iPhone app (ABCD-2345)', spellcheck: 'false', autocomplete: 'off', 'aria-label': 'Lifetime code' });
  const redeem = async () => {
    say('');
    try { await api('POST', '/api/license/redeem', { code: code.value }); code.value = ''; renderLicense(); }
    catch (e) { say(e.message || String(e), true); }
  };
  const installs = h('div', {});
  if (L.licensed && L.refreshable) renderInstalls(installs);
  const subscribe = L.purchases && !L.licensed ? await subscribeRow(say) : null;
  fill(card,
    h('h2', {}, 'Packs'),
    h('p', {}, 'The drive, syncs and backups are free. One plan adds every library and tool below, on up to 10 of your computers.'),
    supportNote(),
    ...(L.catalog || []).map((c) => h('div', { class: 'permission' },
      h('div', {}, h('b', {}, c.title), h('span', { class: 'hint' }, c.blurb)),
      have.has(c.feature) ? h('span', { class: 'saved' }, 'Unlocked') : h('span', { class: 'hint' }, 'In the plan'))),
    subscribe,
    !L.purchases && !L.licensed ? h('p', {}, h('a', { class: 'button', href: L.buyUrl, target: '_blank', rel: 'noopener' }, 'Get Enter Space for Windows')) : null,
    L.problem ? h('p', { class: 'hint' }, 'Your license is not active: ' + L.problem + '.') : null,
    L.inGrace ? h('p', { class: 'hint' }, 'Your license is waiting to refresh. Connect to the internet; it keeps working meanwhile.') : null,
    L.licensed ? h('p', { class: 'hint' }, 'Licensed' + (L.holder ? ' to ' + L.holder : '') + '. ') : null,
    L.licensed && L.trial ? h('p', { class: 'hint trial' }, trialText(L.trial, Date.now())) : null,
    L.licensed && L.refreshable ? h('p', { class: 'hint' }, ...manageNote()) : null,
    h('div', { class: 'row' }, key, h('button', { class: 'primary', onclick: save }, 'Unlock'),
      L.licensed || L.problem ? h('button', { class: 'danger', onclick: async () => { await api('DELETE', '/api/license'); renderLicense(); } }, 'Remove key') : null),
    L.purchases && LIFETIME_CODES ? h('div', {},
      h('p', { class: 'hint' }, 'Own Enter Space Lifetime on Mac or iPhone? In that app choose "Unlock Windows packs", then enter the code here. It works on up to 10 computers.'),
      h('div', { class: 'row' }, code, h('button', { onclick: redeem }, 'Use Lifetime code'))) : null,
    installs,
    msg);
}
