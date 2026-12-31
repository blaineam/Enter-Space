'use strict';
// The Google Play edition's own words and controls, in place of the scripts index.html lists for the
// other editions. It states each limit plainly and stops there. play.test.mjs reads this file and
// everything the window draws with it.

// A limit really stopped something: the daemon's sentence says which one.
function limitReached(data) {
  if (data && data.error) toast(data.error, true);
}

// accountState says how to draw one remote: is it the account in use, may it be chosen now, and
// how long (ms) until it may be.
function accountState(tier, name, now) {
  const at = tier && tier.freeChangeAt ? Date.parse(tier.freeChangeAt) : 0;
  const wait = at > now ? at - now : 0;
  const inUse = ((tier && tier.freeRemote) || '') === name;
  return { inUse, canPick: !inUse && wait === 0, wait };
}

function waitText(ms) {
  const m = Math.ceil(ms / 60000);
  return m < 60 ? m + ' min' : Math.ceil(m / 60) + ' h';
}

const ACCOUNT_LIMIT = 'Enter Space works with one storage account at a time. You can switch it once a day.';

// Called from renderRemotes for each remote row.
function freeAccountControls(r) {
  const st = accountState(S.tier, r.name, Date.now());
  if (st.inUse) return { badge: h('span', { class: 'badge' }, 'In use'), button: null };
  // An encryption or alias layer goes with the account under it: only accounts can be chosen.
  if (r.backend && r.backend !== r.type) return { badge: null, button: null };
  return { badge: null, button: h('button', {
    class: 'link', disabled: !st.canPick || undefined,
    title: st.wait ? 'You can switch again in ' + waitText(st.wait) + '.' : 'Use this storage account',
    onclick: async () => { if (await act(() => api('PUT', '/api/free-remote', { name: r.name }), 'Enter Space now uses ' + r.name)) refresh(); },
  }, 'Use this account') };
}

function freeTierNote() { return h('p', { class: 'hint' }, ACCOUNT_LIMIT + ' Encryption layers on that account work too.'); }
function lapsedNote() { return ACCOUNT_LIMIT + ' Your other accounts are remembered: choose one in Remotes.'; }
function accountBanner() { return null; }
function labelSyncDialog() { /* nothing to label */ }
