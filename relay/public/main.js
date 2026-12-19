// Main view: session list, transcript, approvals, tasks, composer.
import { el, icon, popMenu, timeAgo } from './dom.js';
import { Transcript } from './transcript.js';

const RISK_LABEL = { safe: 'Safe', read: 'Reads', write: 'Writes', execute: 'Runs a command', network: 'Network', browser: 'Browser' };
const STATE_LABEL = { idle: 'Idle', running: 'Running', waitingApproval: 'Waiting for approval' };
const isWide = () => matchMedia('(min-width: 761px)').matches;
const isCoarse = () => matchMedia('(pointer: coarse)').matches;

export function createMain({ conn, toast, onMenu, hostName }) {
  const S = {
    sessions: [], projects: [], selected: null, summary: null, token: 0,
    approvals: [], tasks: [], state: 'idle', channelUp: false,
    drafts: new Map(), busyApprovals: new Set(), sending: false, listSig: '',
  };

  // ---------- skeleton
  const lockSidebar = el('span', { class: 'lock off', title: 'Not connected' }, icon('lock'), el('span', { class: 'sr', text: 'Not encrypted yet' }));
  const lockPane = lockSidebar.cloneNode(true);
  const locks = [lockSidebar, lockPane];

  const menuBtn = el('button', { class: 'iconbtn', type: 'button', 'aria-label': 'Account', on: { click: () => onMenu(menuBtn) } }, icon('user'));
  const newBtn = el('button', { class: 'btn primary small', type: 'button', 'aria-label': 'New session' }, icon('plus'), el('span', { text: 'New' }));
  const newWrap = popMenu(newBtn, (close) => {
    if (!S.projects.length) { close(); startNew(null); return null; }
    return [
      el('div', { class: 'menu-title', text: 'New session in…' }),
      ...S.projects.map((p) => el('button', { class: 'menu-item', type: 'button', role: 'menuitem', text: p.name, on: { click: () => { close(); startNew(p.id); } } })),
      el('button', { class: 'menu-item', type: 'button', role: 'menuitem', text: 'No project', on: { click: () => { close(); startNew(null); } } }),
    ];
  });

  const listEl = el('div', { class: 'sessions', role: 'list' });
  const sideHead = el('header', { class: 'side-head' }, el('h1', { text: 'Hearth' }), lockSidebar, el('span', { class: 'grow' }), newWrap, menuBtn);
  const sidebar = el('aside', { class: 'sidebar' }, sideHead, el('div', { class: 'host-line', text: hostName || '' }), listEl);

  const backBtn = el('button', { class: 'iconbtn back', type: 'button', 'aria-label': 'Back to sessions', on: { click: back } }, icon('back'));
  const titleEl = el('h2', { class: 'pane-title', text: '' });
  const metaEl = el('div', { class: 'pane-meta' });
  const paneHead = el('header', { class: 'pane-head' }, backBtn, el('div', { class: 'pane-titles' }, titleEl, metaEl), lockPane);

  const transcript = new Transcript({
    loadEarlier: async (before) => {
      try {
        const r = await conn.request('history', { session: S.selected, before, limit: 50 });
        return r.messages || [];
      } catch (e) { toast(e.message); throw e; }
    },
  });

  const approvalsEl = el('div', { class: 'approvals' });
  const tasksEl = el('div', { class: 'tasks-wrap', hidden: true });
  const ta = el('textarea', { class: 'input', rows: '1', placeholder: 'Message', 'aria-label': 'Message', enterkeyhint: isCoarse() ? 'enter' : 'send', autocomplete: 'off', autocapitalize: 'sentences' });
  const sendBtn = el('button', { class: 'btn primary sendbtn', type: 'submit', 'aria-label': 'Send' }, icon('send'));
  const composer = el('form', { class: 'composer' }, ta, sendBtn);
  const dock = el('div', { class: 'dock' }, approvalsEl, tasksEl, composer);
  const empty = el('div', { class: 'empty' }, el('p', { text: 'Select a session, or start a new one.' }));
  const chat = el('div', { class: 'chat', hidden: true }, paneHead, transcript.root, dock);
  const pane = el('main', { class: 'pane' }, chat, empty);
  const root = el('div', { class: 'app', 'data-view': 'list' }, sidebar, pane);

  // ---------- helpers
  function setLock() {
    const on = S.channelUp;
    for (const l of locks) {
      l.classList.toggle('off', !on);
      l.title = on ? 'End-to-end encrypted: only your Mac and this browser can read this session' : 'Not connected';
      l.querySelector('.sr').textContent = on ? 'End-to-end encrypted' : 'Not encrypted yet';
    }
  }

  function back() {
    root.dataset.view = 'list';
    if (S.selected && S.channelUp) conn.request('unwatch').catch(() => {});
    S.selected = null; S.token++;
    chat.hidden = true; empty.hidden = false;
    renderList(true);
  }

  async function startNew(project) {
    try {
      const r = await conn.request('new', { project: project ?? null });
      if (r.session) select(String(r.session));
    } catch (e) { toast(e.message); }
  }

  // ---------- session list
  function stateDot(s) {
    return el('span', { class: 'dot ' + (s.state === 'running' ? 'running' : s.state === 'waitingApproval' ? 'waiting' : 'idle'), title: STATE_LABEL[s.state] || '' });
  }

  function renderList(force) {
    const sig = JSON.stringify([S.sessions, S.selected]);
    if (!force && sig === S.listSig) return;
    S.listSig = sig;
    const groups = new Map();
    for (const s of S.sessions) {
      const k = s.project || '';
      if (!groups.has(k)) groups.set(k, []);
      groups.get(k).push(s);
    }
    const ordered = [...groups.entries()].map(([k, arr]) => [k, arr.sort((a, b) => b.updatedAt - a.updatedAt)])
      .sort((a, b) => b[1][0].updatedAt - a[1][0].updatedAt);
    const nodes = [];
    if (!S.sessions.length) nodes.push(el('p', { class: 'muted pad', text: 'No sessions yet. Press New to start one.' }));
    for (const [k, arr] of ordered) {
      nodes.push(el('section', { class: 'group' },
        el('h3', { class: 'group-title', text: k || 'No project' }),
        arr.map((s) => el('button', { class: 'session' + (s.id === S.selected ? ' sel' : ''), type: 'button', role: 'listitem', 'aria-current': s.id === S.selected ? 'true' : null, on: { click: () => select(s.id) } },
          stateDot(s),
          el('span', { class: 'stext' },
            el('span', { class: 'stitle', text: s.title || 'Untitled' }),
            el('span', { class: 'ssub', text: [s.folder, s.model].filter(Boolean).join(' · ') + (s.approvals ? ` · ${s.approvals} to approve` : '') })),
          el('time', { class: 'stime', text: timeAgo(s.updatedAt) })))));
    }
    listEl.replaceChildren(...nodes);
  }

  // ---------- selection & watching
  function select(id) {
    if (S.selected === id && !chat.hidden) { root.dataset.view = 'chat'; return; }
    ta_saveDraft();
    S.selected = id;
    S.summary = S.sessions.find((s) => s.id === id) || null;
    chat.hidden = false; empty.hidden = true;
    root.dataset.view = 'chat';
    transcript.clear();
    S.approvals = []; S.tasks = []; S.state = S.summary?.state || 'idle';
    renderApprovals(); renderTasks();
    titleEl.textContent = S.summary?.title || 'Session';
    renderMeta();
    ta.value = S.drafts.get(id) || ''; grow();
    updateComposer();
    renderList(true);
    watch();
  }

  async function watch() {
    const id = S.selected, token = ++S.token;
    if (!id || !S.channelUp) return;
    try {
      const r = await conn.request('watch', { session: id });
      if (token !== S.token) return;
      const snap = r.snapshot;
      if (!snap) return;
      transcript.setSnapshot(snap);
      applyMeta(snap);
    } catch (e) { if (token === S.token) toast(e.message); }
  }

  function applyMeta(o) {
    if (o.title) { titleEl.textContent = o.title; }
    S.state = o.state || 'idle';
    S.approvals = o.approvals || [];
    S.tasks = o.tasks || [];
    renderMeta(); renderApprovals(); renderTasks(); updateComposer();
  }

  function renderMeta() {
    const s = S.summary;
    const parts = [STATE_LABEL[S.state] || ''];
    if (s) { if (s.project) parts.push(s.project); if (s.folder) parts.push(s.folder); if (s.model) parts.push(s.model); }
    metaEl.replaceChildren(el('span', { class: 'dot ' + (S.state === 'running' ? 'running' : S.state === 'waitingApproval' ? 'waiting' : 'idle') }), el('span', { text: parts.filter(Boolean).join(' · ') }));
  }

  // ---------- approvals
  function renderApprovals() {
    const known = new Map([...approvalsEl.children].map((c) => [c.dataset.id, c]));
    const keep = new Set();
    for (const a of S.approvals) {
      const id = String(a.id);
      keep.add(id);
      const sig = JSON.stringify(a);
      let card = known.get(id);
      if (!card || card.dataset.sig !== sig) {
        const n = buildApproval(a);
        n.dataset.sig = sig;
        if (card) card.replaceWith(n); else approvalsEl.append(n);
        card = n;
      }
      for (const b of card.querySelectorAll('.abtns button')) b.disabled = S.busyApprovals.has(id);
    }
    for (const [id, c] of known) if (!keep.has(id)) c.remove();
  }

  function buildApproval(a) {
    const id = String(a.id);
    const risk = RISK_LABEL[a.risk] ? a.risk : 'execute';
    const decide = (decision) => async () => {
      S.busyApprovals.add(id); renderApprovals();
      try { await conn.request('approve', { session: S.selected, approval: a.id, decision }); }
      catch (e) { toast(e.message); }
      finally { S.busyApprovals.delete(id); renderApprovals(); }
    };
    const showDetail = a.detail && a.detail !== a.preview;
    return el('section', { class: 'approval', 'data-id': id, 'data-risk': risk, role: 'group', 'aria-label': 'Permission request' },
      el('div', { class: 'ahead' }, icon('shield'), el('strong', { text: a.tool || 'Tool' }), el('span', { class: 'risk risk-' + risk, text: RISK_LABEL[risk] }),
        a.agent ? el('span', { class: 'agent', text: 'Subagent: ' + a.agent }) : null),
      a.preview ? el('pre', { class: 'apreview', text: a.preview }) : null,
      showDetail ? el('details', { class: 'adetail' }, el('summary', { text: 'Details' }), el('pre', { text: a.detail })) : null,
      el('div', { class: 'abtns' },
        el('button', { class: 'btn primary', type: 'button', text: 'Allow once', on: { click: decide('once') } }),
        el('button', { class: 'btn', type: 'button', text: 'Always allow (this session)', on: { click: decide('always') } }),
        el('button', { class: 'btn danger', type: 'button', text: 'Deny', on: { click: decide('deny') } })));
  }

  // ---------- tasks
  function renderTasks() {
    const open = tasksEl.querySelector('details')?.open;
    tasksEl.replaceChildren();
    tasksEl.hidden = !S.tasks.length;
    if (!S.tasks.length) return;
    const done = S.tasks.filter((t) => /done|complete/i.test(t.status)).length;
    const d = el('details', { class: 'tasks fold' }, el('summary', {}, icon('chevron', 'chev'), icon('list'), el('span', { text: `Tasks ${done}/${S.tasks.length}` })),
      el('ul', { class: 'tasklist' }, S.tasks.map((t) => {
        const st = /done|complete/i.test(t.status) ? 'done' : /progress|running|active/i.test(t.status) ? 'active' : 'todo';
        return el('li', { class: st }, el('span', { class: 'tbox', 'aria-hidden': 'true' }, st === 'done' ? icon('check') : null), el('span', { text: t.title }), el('span', { class: 'sr', text: ' (' + st + ')' }));
      })));
    d.open = !!open;
    tasksEl.append(d);
  }

  // ---------- composer
  function grow() { ta.style.height = 'auto'; ta.style.height = Math.min(ta.scrollHeight, 200) + 'px'; }
  function ta_saveDraft() { if (S.selected) S.drafts.set(S.selected, ta.value); }
  function updateComposer() {
    const busy = S.state !== 'idle';
    sendBtn.replaceChildren(icon(busy ? 'stop' : 'send'));
    sendBtn.setAttribute('aria-label', busy ? 'Stop' : 'Send');
    sendBtn.classList.toggle('stop', busy);
    sendBtn.disabled = !S.channelUp || S.sending || (!busy && !ta.value.trim());
    ta.placeholder = busy ? 'Working… you can stop the run' : 'Message';
  }
  ta.addEventListener('input', () => { grow(); ta_saveDraft(); updateComposer(); });
  ta.addEventListener('keydown', (ev) => {
    if (ev.key === 'Enter' && !ev.shiftKey && !ev.isComposing && !isCoarse()) { ev.preventDefault(); if (S.state === 'idle') composer.requestSubmit(); }
  });
  composer.addEventListener('submit', async (ev) => {
    ev.preventDefault();
    if (!S.channelUp || S.sending || !S.selected) return;
    if (S.state !== 'idle') {
      try { await conn.request('stop', { session: S.selected }); } catch (e) { toast(e.message); }
      return;
    }
    const text = ta.value.trim();
    if (!text) return;
    S.sending = true; updateComposer();
    try {
      await conn.request('send', { session: S.selected, text });
      ta.value = ''; S.drafts.delete(S.selected); grow();
      transcript.toBottom();
    } catch (e) { toast(e.message); }
    finally { S.sending = false; updateComposer(); if (!isCoarse()) ta.focus(); }
  });

  // ---------- inbound
  setLock();
  renderList(true);
  return {
    root,
    setChannel(up) {
      S.channelUp = up; setLock(); updateComposer();
    },
    setHello(h) {
      S.sessions = h.sessions || [];
      S.projects = h.projects || [];
      if (S.selected) S.summary = S.sessions.find((s) => s.id === S.selected) || S.summary;
      renderList(true);
      if (S.selected) watch();
      else if (isWide() && S.sessions.length) select([...S.sessions].sort((a, b) => b.updatedAt - a.updatedAt)[0].id);
    },
    onEvent(ev) {
      if (ev.ev === 'sessions' && Array.isArray(ev.sessions)) {
        S.sessions = ev.sessions;
        if (S.selected) { const s = S.sessions.find((x) => x.id === S.selected); if (s) { S.summary = s; renderMeta(); } }
        renderList();
      } else if (ev.ev === 'session' && ev.session === S.selected) {
        if (S.token === 0) return;
        transcript.applyUpdate(ev);
        applyMeta(ev);
      }
    },
    destroy() { ta_saveDraft(); },
  };
}
