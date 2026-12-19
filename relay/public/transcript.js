// Transcript view: keyed, part-wise patching so a streaming message never rebuilds the list.
import { el, icon } from './dom.js';
import { renderMarkdown } from './md.js';

const STATUS_ICON = { pending: 'clock', awaitingApproval: 'shield', running: 'spinner', done: 'check', failed: 'x', denied: 'ban' };
const STATUS_LABEL = { pending: 'Pending', awaitingApproval: 'Waiting for approval', running: 'Running', done: 'Done', failed: 'Failed', denied: 'Denied' };

export class Transcript {
  // opts: { loadEarlier: async (beforeIndex) => messages[] , onScrollState }
  constructor(opts) {
    this.opts = opts;
    this.expanded = new Set();
    this.entries = new Map();      // id -> entry
    this.sorted = [];              // entries by index
    this.live = null;
    this.stick = true;
    this.loading = false;

    this.earlier = el('button', { class: 'btn quiet earlier', type: 'button', hidden: true, text: 'Load earlier messages', on: { click: () => this.loadEarlier() } });
    this.list = el('div', { class: 'msgs' });
    this.liveBox = el('div', { class: 'live-box' });
    this.tail = el('div', { class: 'tail', hidden: true });
    this.content = el('div', { class: 'transcript-inner' }, this.earlier, this.list, this.liveBox, this.tail);
    this.scroller = el('div', { class: 'transcript', tabindex: '0', role: 'log', 'aria-label': 'Conversation' }, this.content);
    this.jump = el('button', { class: 'btn jump', type: 'button', hidden: true, 'aria-label': 'Jump to latest', on: { click: () => this.toBottom(true) } }, icon('down'), el('span', { text: 'Jump to latest' }));
    this.root = el('div', { class: 'transcript-wrap' }, this.scroller, this.jump);

    this.scroller.addEventListener('scroll', () => {
      const near = this.scroller.scrollTop + this.scroller.clientHeight >= this.scroller.scrollHeight - 80;
      this.stick = near;
      this.jump.hidden = near;
      if (this.scroller.scrollTop < 60) this.loadEarlier();
    }, { passive: true });
    if ('ResizeObserver' in window) new ResizeObserver(() => { if (this.stick) this.toBottom(); }).observe(this.content);
    this.scroller.addEventListener('toggle', (ev) => {
      const k = ev.target?.dataset?.key;
      if (k) { if (ev.target.open) this.expanded.add(k); else this.expanded.delete(k); }
    }, true);

    this.total = 0;
    this.state = 'idle';
    this.status = '';
    this.error = '';
  }

  toBottom(smooth) {
    this.stick = true;
    this.jump.hidden = true;
    const s = this.scroller;
    if (smooth && !matchMedia('(prefers-reduced-motion: reduce)').matches) s.scrollTo({ top: s.scrollHeight, behavior: 'smooth' });
    else s.scrollTop = s.scrollHeight;
  }

  after() {
    if (this.stick) requestAnimationFrame(() => this.toBottom());
    else this.jump.hidden = false;
  }

  clear() {
    this.entries.clear(); this.sorted = [];
    this.list.replaceChildren(); this.liveBox.replaceChildren(); this.live = null;
    this.total = 0; this.state = 'idle'; this.status = ''; this.error = '';
    this.updateTail(); this.updateEarlier();
  }

  firstIndex() { return this.sorted.length ? this.sorted[0].index : 0; }

  updateEarlier() { this.earlier.hidden = !(this.sorted.length && this.firstIndex() > 0); }

  async loadEarlier() {
    if (this.loading || this.earlier.hidden) return;
    this.loading = true;
    this.earlier.disabled = true; this.earlier.textContent = 'Loading…';
    try {
      const msgs = await this.opts.loadEarlier(this.firstIndex());
      const s = this.scroller;
      const prevH = s.scrollHeight, prevT = s.scrollTop;
      for (const m of msgs) this.upsert(m);
      s.scrollTop = prevT + (s.scrollHeight - prevH);
    } catch { /* the caller shows a toast */ }
    finally { this.loading = false; this.earlier.disabled = false; this.earlier.textContent = 'Load earlier messages'; this.updateEarlier(); }
  }

  // --- data in
  setSnapshot(snap) {
    this.clear();
    for (const m of snap.messages || []) this.upsert(m);
    this.setMeta(snap);
    this.setLive(snap.live || null);
    this.stick = true;
    this.updateEarlier();
    requestAnimationFrame(() => this.toBottom());
  }

  applyUpdate(up) {
    if (up.reset) { this.entries.clear(); this.sorted = []; this.list.replaceChildren(); }
    for (const m of up.messages || []) this.upsert(m);
    this.setMeta(up);
    this.setLive(up.live || null);
    this.updateEarlier();
    this.after();
  }

  setMeta(o) {
    if (typeof o.total === 'number') this.total = o.total;
    this.state = o.state || 'idle';
    this.status = o.status || '';
    this.error = o.error || '';
    this.updateTail();
  }

  updateTail() {
    const busy = this.state === 'running' || this.state === 'waitingApproval';
    this.tail.replaceChildren();
    if (this.error) this.tail.append(el('div', { class: 'errline', role: 'alert' }, icon('warn'), el('span', { text: this.error })));
    if (busy) {
      this.tail.append(el('div', { class: 'streaming' + (this.state === 'waitingApproval' ? ' waiting' : '') },
        el('span', { class: 'dots', 'aria-hidden': 'true' }, el('i'), el('i'), el('i')),
        el('span', { text: this.status || (this.state === 'waitingApproval' ? 'Waiting for your approval' : 'Working…') })));
    }
    this.tail.hidden = !this.tail.firstChild;
  }

  upsert(msg) {
    if (!msg || typeof msg.id !== 'string' && typeof msg.id !== 'number') return;
    const id = String(msg.id);
    // a message at the same index with another id replaces the old one
    const at = this.sorted.findIndex((e) => e.index === msg.index);
    if (at >= 0 && this.sorted[at].id !== id) { this.sorted[at].root.remove(); this.entries.delete(this.sorted[at].id); this.sorted.splice(at, 1); }
    let e = this.entries.get(id);
    if (!e) {
      e = this.makeEntry(id, msg);
      this.entries.set(id, e);
      let pos = this.sorted.length;
      while (pos > 0 && this.sorted[pos - 1].index > msg.index) pos--;
      this.sorted.splice(pos, 0, e);
      this.list.insertBefore(e.root, this.sorted[pos + 1] ? this.sorted[pos + 1].root : null);
    }
    e.index = msg.index;
    this.patch(e, msg);
  }

  setLive(msg) {
    if (!msg) { if (this.live) { this.live.root.remove(); this.live = null; } return; }
    if (!this.live) {
      this.live = this.makeEntry('live', msg);
      this.live.root.classList.add('live');
      this.liveBox.append(this.live.root);
    }
    this.patch(this.live, msg);
  }

  // --- message DOM
  makeEntry(id, msg) {
    const role = msg.role === 'user' ? 'user' : 'assistant';
    const e = { id, index: msg.index, role, sig: {}, parts: {} };
    e.root = el('article', { class: 'msg ' + role, 'data-id': id });
    if (role === 'user') {
      e.parts.text = el('div', { class: 'bubble' });
      e.parts.chips = el('div', { class: 'chips' });
      e.root.append(e.parts.text, e.parts.chips);
    } else {
      e.parts.thinking = el('div', { class: 'part' });
      e.parts.calls = el('div', { class: 'part' });
      e.parts.text = el('div', { class: 'md' });
      e.parts.chips = el('div', { class: 'chips' });
      e.root.append(e.parts.thinking, e.parts.text, e.parts.calls, e.parts.chips);
    }
    return e;
  }

  patch(e, m) {
    const sig = (k, v) => { const s = typeof v === 'string' ? v : JSON.stringify(v); if (e.sig[k] === s) return false; e.sig[k] = s; return true; };
    e.root.classList.toggle('error', !!m.error);
    const text = typeof m.text === 'string' ? m.text : '';
    if (e.role === 'user') {
      if (sig('text', text)) e.parts.text.textContent = text;
      e.parts.text.hidden = !text;
    } else {
      if (sig('text', [text, !!m.error])) {
        if (m.error) e.parts.text.replaceChildren(el('div', { class: 'errline' }, icon('warn'), el('span', { text })));
        else e.parts.text.replaceChildren(renderMarkdown(text));
      }
      e.parts.text.hidden = !text;
      this.patchThinking(e, m.thinking);
      const calls = m.calls || [];
      if (sig('calls', calls)) { if (calls.length) this.buildCalls(e, calls); else e.parts.calls.replaceChildren(); }
      e.parts.calls.hidden = !(m.calls && m.calls.length);
    }
    const chips = [];
    if (m.images > 0) chips.push(m.images + (m.images === 1 ? ' image' : ' images'));
    for (const a of m.attachments || []) chips.push(String(a));
    if (sig('chips', chips)) e.parts.chips.replaceChildren(...chips.map((c) => el('span', { class: 'chip', text: c })));
    e.parts.chips.hidden = !chips.length;
  }

  patchThinking(e, thinking) {
    const slot = e.parts.thinking;
    if (!thinking) { slot.hidden = true; return; }
    slot.hidden = false;
    if (!e.thinkBody) {
      const key = 'think:' + e.id;
      e.thinkBody = el('div', { class: 'think-body' });
      const d = el('details', { class: 'fold', 'data-key': key }, el('summary', {}, icon('chevron', 'chev'), el('span', { text: 'Reasoning' })), e.thinkBody);
      d.open = this.expanded.has(key);
      slot.append(d);
    }
    if (e.sig.thinking !== thinking) { e.sig.thinking = thinking; e.thinkBody.textContent = thinking; }
  }

  buildCalls(e, calls) {
    const key = 'calls:' + e.id;
    const rows = calls.map((c) => this.callRow(c));
    const bad = calls.filter((c) => c.status === 'failed' || c.status === 'denied').length;
    const running = calls.some((c) => c.status === 'running' || c.status === 'awaitingApproval' || c.status === 'pending');
    const label = calls.length + (calls.length === 1 ? ' step' : ' steps') + (bad ? ` · ${bad} failed` : '') + (running ? ' · running' : '');
    const d = el('details', { class: 'fold calls', 'data-key': key }, el('summary', {}, icon('chevron', 'chev'), el('span', { text: label })), el('div', { class: 'rows' }, rows));
    d.open = this.expanded.has(key);
    e.parts.calls.replaceChildren(d);
  }

  callRow(c) {
    const key = 'call:' + c.id;
    const status = STATUS_ICON[c.status] ? c.status : 'pending';
    const head = el('button', { class: 'call-head', type: 'button', 'aria-expanded': 'false' },
      el('span', { class: 'cstat ' + status, title: STATUS_LABEL[status] }, icon(STATUS_ICON[status], status === 'running' ? 'spin' : '')),
      el('span', { class: 'ctitle', text: c.title || c.name || 'Step' }),
      c.preview ? el('span', { class: 'cprev', text: c.preview }) : null);
    const row = el('div', { class: 'call', 'data-status': status }, head);
    if (c.result) {
      const body = el('div', { class: 'call-result' }, el('pre', { text: c.result }), c.truncated ? el('div', { class: 'note', text: 'Output truncated' }) : null);
      body.hidden = !this.expanded.has(key);
      head.setAttribute('aria-expanded', String(!body.hidden));
      head.addEventListener('click', () => {
        body.hidden = !body.hidden;
        head.setAttribute('aria-expanded', String(!body.hidden));
        if (body.hidden) this.expanded.delete(key); else this.expanded.add(key);
      });
      row.append(body);
    } else head.classList.add('static');
    return row;
  }
}
