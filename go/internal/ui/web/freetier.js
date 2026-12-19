'use strict';
// Free-tier helpers: what is paid (always labelled, always optional), and the
// free storage account picker. Pure functions first so node can test them.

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
function labelPaidInSyncDialog(form) {
  if (!hasFeature(S.license, 'automation')) {
    const lg = form.querySelector('fieldset legend');
    if (lg) lg.append(paidTag());
  }
}

// "Get a link": a public share link for a file or folder, like Share link on Apple.
function linkDialog(remoteName) {
  const path = h('input', { placeholder: 'Documents/report.pdf', required: true, spellcheck: 'false', autocomplete: 'off' });
  const result = h('input', { readonly: true, class: 'hidden', 'aria-label': 'Link' });
  const go = h('button', { class: 'primary', type: 'submit' }, 'Get link');
  const { err, form } = openDialog('Get a link on ' + remoteName, [
    field('Path of the file or folder', path, 'Anyone with the link can open it. Not every kind of storage can make one.'),
    result,
  ], [go]);
  form.onsubmit = async (e) => {
    e.preventDefault(); err.textContent = ''; go.disabled = true;
    try {
      const r = await api('POST', '/api/link', { fs: remoteName + ':', path: path.value.trim() });
      result.value = r.url; result.classList.remove('hidden'); result.select();
      try { await navigator.clipboard.writeText(r.url); toast('Link copied'); } catch { /* the field is selected for copying */ }
    } catch (x) { err.textContent = x.message; } finally { go.disabled = false; }
  };
}
