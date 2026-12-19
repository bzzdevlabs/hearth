// Hearth remote control: bootstrap, screens, account.
import { el, icon, deviceName } from './dom.js';
import { getDevice, deleteDevice } from './store.js';
import { Conn } from './conn.js';
import { createMain } from './main.js';

const root = document.getElementById('root');
const PENDING = 'hearth.pending';
const LAST_HOST = 'hearth.lasthost';

const A = { me: null, conn: null, view: null, hello: null, host: null, record: null };

// ---------- the pairing / link fragment leaves the address bar at once
function takeFragment() {
  const h = location.hash.slice(1);
  let found = null;
  if (h) {
    const p = new URLSearchParams(h);
    const host = p.get('host') || '';
    if (/^[A-Za-z0-9_-]{22}$/.test(host)) {
      const pair = p.get('pair'), code = p.get('code');
      if (pair && /^[A-Za-z0-9_-]{43}$/.test(pair)) found = { kind: 'pair', host, secret: pair };
      else if (code && /^[A-Za-z0-9-]{4,16}$/.test(code)) found = { kind: 'link', host, code: code.toUpperCase() };
    }
    history.replaceState(null, '', location.pathname + location.search);
  }
  return found;
}

function takeStored() {
  try {
    const raw = sessionStorage.getItem(PENDING);
    sessionStorage.removeItem(PENDING);
    return raw ? JSON.parse(raw) : null;
  } catch { return null; }
}

// ---------- UI helpers
const toastBox = el('div', { class: 'toasts', role: 'status', 'aria-live': 'polite' });
document.body.append(toastBox);
function toast(text) {
  const t = el('div', { class: 'toast', text: String(text || 'Something went wrong') });
  toastBox.append(t);
  setTimeout(() => t.remove(), 5500);
}

function screen(title, ...body) {
  teardownMain();
  root.replaceChildren(el('div', { class: 'screen' }, el('div', { class: 'card' },
    el('div', { class: 'brand' }, el('img', { src: '/favicon.svg', alt: '', width: '28', height: '28' }), el('span', { text: 'Hearth' })),
    el('h1', { text: title }), ...body,
    A.me ? el('p', { class: 'foot' }, el('span', { text: 'Signed in as ' + (A.me.account.name || A.me.account.email || 'you') + ' · ' }), el('button', { class: 'linkbtn', type: 'button', text: 'Sign out', on: { click: signOut } })) : null)));
}

function teardownMain() {
  if (A.conn) { A.conn.stop(); A.conn = null; }
  if (A.view) { A.view.destroy(); A.view = null; }
}

const btn = (text, onClick, cls = '') => el('button', { class: 'btn ' + cls, type: 'button', text, on: { click: onClick } });

async function api(path, opts = {}) {
  const init = { credentials: 'same-origin', headers: { Accept: 'application/json' }, ...opts };
  if (opts.method === 'POST') init.headers = { 'Content-Type': 'application/json', 'X-Hearth': '1', ...(opts.headers || {}) };
  return fetch(path, init);
}

// ---------- sign-in
function signinScreen(pending) {
  A.me = null;
  const go = () => {
    if (pending) { try { sessionStorage.setItem(PENDING, JSON.stringify(pending)); } catch { /* private mode */ } }
    const ret = pending && pending.kind === 'link' ? '/link' : '/';
    // The identity provider may be asleep; the relay waits for it before redirecting.
    setTimeout(() => { wait.hidden = false; }, 2500);
    location.assign('/auth/login?return=' + encodeURIComponent(ret));
  };
  const wait = el('p', { class: 'muted', text: 'Starting the sign-in service. After a pause this can take up to a minute.' });
  wait.hidden = true;
  screen('Sign in', el('p', { class: 'lead', text: 'Follow and steer your Hearth sessions from this browser. Sign in with your passkey to continue.' }),
    btn('Sign in', go, 'primary wide'), wait,
    pending ? el('p', { class: 'muted', text: pending.kind === 'link' ? 'You will be asked to confirm linking your Mac afterwards.' : 'Your Mac will be paired with this browser after you sign in.' }) : null);
}

async function signOut() {
  try { await api('/auth/logout', { method: 'POST', body: '{}' }); } catch { /* ignore */ }
  teardownMain();
  A.me = null;
  signinScreen(null);
}

// ---------- link a Mac (5.2)
function linkScreen(p) {
  const short = p.host.slice(0, 6) + '…' + p.host.slice(-4);
  const status = el('p', { class: 'status', role: 'status' });
  const confirm = btn('Confirm', async () => {
    confirm.disabled = cancel.disabled = true;
    status.textContent = 'Linking…'; status.className = 'status';
    try {
      const r = await api('/api/link', { method: 'POST', body: JSON.stringify({ host: p.host, code: p.code }) });
      if (r.ok) {
        screen('Mac linked', el('p', { class: 'lead', text: 'You can close this tab; Hearth is now signed in.' }),
          btn('Open remote control', () => { location.assign('/'); }, 'wide'));
      } else {
        const msg = r.status === 403 ? 'The code is wrong or has expired. Press Sign in again in Hearth to get a new one.'
          : r.status === 409 ? 'Hearth is not waiting for a link. Press Sign in in Hearth on your Mac, then try again.'
            : r.status === 401 ? 'Your session expired. Reload this page and sign in again.' : 'Linking failed (' + r.status + ').';
        status.textContent = msg; status.className = 'status err';
        cancel.disabled = false;
      }
    } catch { status.textContent = 'Could not reach the server.'; status.className = 'status err'; confirm.disabled = cancel.disabled = false; }
  }, 'primary');
  const cancel = btn('Cancel', () => {
    screen('Cancelled', el('p', { class: 'lead', text: 'Nothing was linked. You can close this tab.' }));
  });
  screen('Link this Mac to your account?',
    el('p', { class: 'muted', text: 'Mac ID ' + short }),
    el('div', { class: 'code', 'aria-label': 'Code ' + p.code.split('').join(' ') , text: p.code }),
    el('p', { class: 'lead', text: 'Check that Hearth on your Mac shows the same code. Only confirm if you just pressed Sign in there.' }),
    el('div', { class: 'row' }, confirm, cancel), status);
}

// ---------- hosts
function startHosts(pending) {
  const hosts = A.me.hosts || [];
  if (pending && pending.kind === 'pair') {
    const h = hosts.find((x) => x.id === pending.host);
    if (!h) { screen('This Mac is not linked', el('p', { class: 'lead', text: 'The Mac in this pairing link is not linked to your account. On your Mac: Hearth → Settings → Account → Sign in, then pair again.' })); return; }
    openHost(h, pending);
    return;
  }
  if (!hosts.length) {
    screen('No Mac linked yet', el('p', { class: 'lead', text: 'Open Hearth on your Mac → Settings → Account → Sign in.' }));
    return;
  }
  if (hosts.length === 1) { openHost(hosts[0], null); return; }
  const last = localStorage.getItem(LAST_HOST);
  const auto = hosts.find((h) => h.id === last);
  if (auto && !chooserForced) { openHost(auto, null); return; }
  screen('Choose a Mac', el('div', { class: 'choices' }, hosts.map((h) => el('button', { class: 'choice', type: 'button', on: { click: () => { chooserForced = false; openHost(h, null); } } },
    el('span', { class: 'dot ' + (h.online ? 'running' : 'idle') }), el('span', { class: 'ctext' }, el('strong', { text: h.name || 'Mac' }), el('span', { class: 'muted', text: h.online ? 'Online' : 'Offline' }))))));
}
let chooserForced = false;

async function openHost(host, pending) {
  teardownMain();
  A.host = host;
  try { localStorage.setItem(LAST_HOST, host.id); } catch { /* ignore */ }
  let record = null;
  try { record = await getDevice(host.id); } catch { /* storage blocked */ }
  A.record = record;
  const pair = pending && pending.kind === 'pair' ? { secret: pending.secret, name: deviceName() } : null;
  if (!record && !pair) { unpairedScreen(); return; }

  const shell = el('div', { class: 'shell' });
  const banner = el('div', { class: 'banner', role: 'status', hidden: true });
  shell.append(banner);
  if (pair) screen('Pairing with ' + (host.name || 'your Mac'), el('p', { class: 'lead', text: 'Pairing this browser…' }), el('p', { class: 'muted', id: 'pairnote', text: 'Connecting…' }));

  const view = () => A.view;
  const mount = () => {
    if (A.view) return;
    const v = createMain({ conn, toast, onMenu: accountSheet, hostName: host.name });
    A.view = v;
    shell.append(v.root);
    root.replaceChildren(shell);
  };
  const conn = new Conn(host.id, {
    record, pair,
    handlers: {
      onState(st) {
        let text = '';
        if (st.link === 'connecting') text = 'Connecting…';
        else if (st.link === 'reconnecting') text = 'Reconnecting…';
        else if (st.hostOnline === false) text = 'Mac offline';
        else if (!st.secure && !st.pairing) text = 'Securing the connection…';
        banner.textContent = text; banner.hidden = !text;
        banner.classList.toggle('bad', text === 'Mac offline');
        const note = document.getElementById('pairnote');
        if (note) note.textContent = st.hostOnline === false ? 'Your Mac is offline. Open Hearth on it and keep it running.' : st.link === 'open' ? 'Waiting for your Mac…' : 'Connecting…';
      },
      onPaired(rec) { A.record = rec; mount(); },
      onChannelUp() { mount(); view()?.setChannel(true); },
      onChannelDown() { view()?.setChannel(false); },
      onHello(h) { A.hello = h; mount(); view().setHello(h); },
      onEvent(ev) { view()?.onEvent(ev); },
      onError(e) { toast(e.message); },
      onTooMany() { toast('Too many browsers are connected to your Mac.'); },
      onSignedOut() { signinScreen(null); },
      async onUnknownDevice() { try { await deleteDevice(host.id); } catch { /* ignore */ } A.record = null; teardownMain(); unpairedScreen('This browser is no longer paired with your Mac (it may have been revoked).'); },
      onPairError(code) {
        teardownMain();
        const msg = code === 'pairing-unknown' ? 'This pairing link has expired or was already used. In Hearth on your Mac, choose Pair a browser to make a new one.'
          : code === 'pairing-failed' ? 'Pairing was refused. In Hearth on your Mac, choose Pair a browser to make a new link.'
            : code === 'storage' ? 'This browser would not store the key. Private browsing may be blocking storage.'
              : 'Your Mac’s reply could not be verified. Start a new pairing from Hearth.';
        screen('Pairing failed', el('p', { class: 'lead', text: msg }));
      },
      onFatal(e) { teardownMain(); screen('Something went wrong', el('p', { class: 'lead', text: 'Secure connection could not start: ' + (e && e.message || e) })); },
    },
  });
  A.conn = conn;
  if (!pair) { mount(); }
  conn.start();
}

function unpairedScreen(prefix) {
  screen('Pair this browser', prefix ? el('p', { class: 'status err', text: prefix }) : null,
    el('p', { class: 'lead', text: 'On your Mac: Hearth → Settings → Account → Pair a browser, then scan the QR code or open the link in this browser.' }),
    (A.me && A.me.hosts.length > 1) ? btn('Choose another Mac', () => { chooserForced = true; startHosts(null); }) : null);
}

// ---------- account sheet
function accountSheet() {
  const prev = document.activeElement;
  const close = () => { sheet.remove(); document.removeEventListener('keydown', onKey, true); prev?.focus?.(); };
  const onKey = (ev) => { if (ev.key === 'Escape') close(); };
  const acct = (A.hello && A.hello.account) || A.me.account;
  const rows = [
    ['Account', acct.name || ''], ['Email', acct.email || A.me.account.email || ''],
    ['Mac', (A.hello && A.hello.host && A.hello.host.name) || (A.host && A.host.name) || ''],
    ['This device', (A.record && A.record.name) || (A.hello && A.hello.device && A.hello.device.name) || ''],
  ].filter((r) => r[1]);
  const sheet = el('div', { class: 'sheet-backdrop', on: { click: (e) => { if (e.target === sheet) close(); } } },
    el('div', { class: 'sheet', role: 'dialog', 'aria-modal': 'true', 'aria-label': 'Account' },
      el('dl', { class: 'kv' }, rows.map(([k, v]) => [el('dt', { text: k }), el('dd', { text: v })]).flat()),
      (A.me.hosts.length > 1) ? btn('Switch Mac', () => { close(); chooserForced = true; startHosts(null); }, 'wide') : null,
      btn('Forget this device', async () => {
        if (!confirm('Forget this device? You will have to pair this browser with your Mac again.')) return;
        try { if (A.host) await deleteDevice(A.host.id); } catch { /* ignore */ }
        A.record = null; close(); teardownMain(); unpairedScreen('This device was forgotten.');
      }, 'wide'),
      btn('Sign out', () => { close(); signOut(); }, 'wide danger'),
      btn('Close', close, 'wide quiet')));
  document.body.append(sheet);
  document.addEventListener('keydown', onKey, true);
  sheet.querySelector('button')?.focus();
}

// ---------- mobile viewport (keyboard)
if (window.visualViewport) {
  const set = () => document.documentElement.style.setProperty('--vvh', window.visualViewport.height + 'px');
  window.visualViewport.addEventListener('resize', () => { set(); window.scrollTo(0, 0); });
  set();
}

// ---------- boot
(async function boot() {
  const frag = takeFragment();
  const stored = takeStored();
  let pending = frag || stored;
  let r;
  try { r = await api('/api/me'); }
  catch { screen('Cannot reach the server', el('p', { class: 'lead', text: 'Check your connection and reload.' }), btn('Reload', () => location.reload())); return; }
  if (r.status === 401) { signinScreen(pending); return; }
  if (!r.ok) { screen('Something went wrong', el('p', { class: 'lead', text: 'The server answered ' + r.status + '.' })); return; }
  try { A.me = await r.json(); } catch { screen('Something went wrong', el('p', { class: 'lead', text: 'Unexpected answer from the server.' })); return; }
  if (!A.me || !A.me.account) { screen('Something went wrong'); return; }
  if (!Array.isArray(A.me.hosts)) A.me.hosts = [];

  if (pending && pending.kind === 'link') { linkScreen(pending); return; }
  if (location.pathname === '/link') {
    screen('Link a Mac', el('p', { class: 'lead', text: 'Open this page from Hearth on your Mac: Settings → Account → Sign in.' }));
    return;
  }
  startHosts(pending && pending.kind === 'pair' ? pending : null);
})();
