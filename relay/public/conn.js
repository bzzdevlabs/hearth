// WebSocket + channel lifecycle (spec 5.3, 6, 7).
import * as E from './e2e.js';
import { putDevice } from './store.js';

const UI_VERSION = '1';

export class Conn {
  // opts: { record?, pair?: {secret, name}, handlers }
  constructor(hostId, opts) {
    this.hostId = hostId;
    this.record = opts.record || null;
    this.pair = opts.pair || null;
    this.h = opts.handlers || {};
    this.ws = null;
    this.channel = null;
    this.gen = 0;
    this.stopped = false;
    this.backoff = 1000;
    this.reconnectTimer = null;
    this.pingTimer = null;
    this.lastRx = 0;
    this.nextId = 1;
    this.pending = new Map();
    this.hostOnline = null;
    this.gotReady = false;
    this.pairState = null;
    this.onVis = () => { if (document.visibilityState === 'visible') this.wake(); };
    this.onNet = () => this.wake();
  }

  start() {
    document.addEventListener('visibilitychange', this.onVis);
    window.addEventListener('online', this.onNet);
    this.connect();
  }

  stop() {
    this.stopped = true;
    document.removeEventListener('visibilitychange', this.onVis);
    window.removeEventListener('online', this.onNet);
    clearTimeout(this.reconnectTimer);
    clearInterval(this.pingTimer);
    this.dropChannel();
    if (this.ws) { const w = this.ws; this.ws = null; w.onclose = w.onmessage = w.onerror = w.onopen = null; try { w.close(); } catch { /* ignore */ } }
    this.rejectAll('Disconnected');
  }

  get secure() { return !!this.channel; }

  emitState(link) {
    this.link = link || this.link || 'connecting';
    this.h.onState?.({ link: this.link, hostOnline: this.hostOnline, secure: !!this.channel, pairing: !!this.pair });
  }

  wake() {
    if (this.stopped) return;
    if (!this.ws || this.ws.readyState > 1) { clearTimeout(this.reconnectTimer); this.backoff = 1000; this.connect(); }
    else if (this.ws.readyState === 1) {
      try { this.ws.send('ping'); } catch { /* ignore */ }
      // if the socket died silently while hidden, the watchdog / next ping notices
      this.lastRx = Math.min(this.lastRx, Date.now() - 60000);
    }
  }

  connect() {
    if (this.stopped || this.ws) return;
    this.gotReady = false;
    this.emitState(this.backoff > 1000 || this.wasOpen ? 'reconnecting' : 'connecting');
    const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    let ws;
    try { ws = new WebSocket(`${proto}//${location.host}/api/connect?host=${encodeURIComponent(this.hostId)}`); }
    catch { this.scheduleReconnect(); return; }
    this.ws = ws;
    ws.onopen = () => {
      this.lastRx = Date.now();
      clearInterval(this.pingTimer);
      this.pingTimer = setInterval(() => {
        if (!this.ws || this.ws.readyState !== 1) return;
        if (Date.now() - this.lastRx > 75000) { try { this.ws.close(); } catch { /* ignore */ } return; }
        try { this.ws.send('ping'); } catch { /* ignore */ }
      }, 30000);
    };
    ws.onmessage = (ev) => {
      this.lastRx = Date.now();
      if (typeof ev.data !== 'string' || ev.data === 'pong') return;
      let m;
      try { m = JSON.parse(ev.data); } catch { return; }
      this.onFrame(m).catch(() => {});
    };
    ws.onclose = () => this.onClosed(ws);
    ws.onerror = () => { /* close follows */ };
  }

  async onClosed(ws) {
    if (this.ws !== ws) return;
    this.ws = null;
    clearInterval(this.pingTimer);
    this.dropChannel();
    this.rejectAll('Connection lost');
    if (this.stopped) return;
    if (this.gotReady) this.wasOpen = true;
    if (!this.gotReady) {
      // refused upgrade: probably signed out
      try {
        const r = await fetch('/api/me', { credentials: 'same-origin', headers: { Accept: 'application/json' } });
        if (r.status === 401) { this.stop(); this.h.onSignedOut?.(); return; }
      } catch { /* offline */ }
    }
    this.hostOnline = null;
    this.emitState('reconnecting');
    this.scheduleReconnect();
  }

  scheduleReconnect() {
    clearTimeout(this.reconnectTimer);
    const wait = this.backoff;
    this.backoff = Math.min(30000, this.backoff * 2);
    this.reconnectTimer = setTimeout(() => this.connect(), wait);
  }

  dropChannel() {
    this.gen++;
    const had = !!this.channel;
    this.channel = null;
    this.pairState = null;
    this.rejectAll('Connection lost');
    if (had) this.h.onChannelDown?.();
  }

  rejectAll(msg) {
    for (const p of this.pending.values()) { clearTimeout(p.timer); p.reject(new Error(msg)); }
    this.pending.clear();
  }

  sendRaw(d) {
    if (this.ws && this.ws.readyState === 1) this.ws.send(JSON.stringify({ t: 'msg', d }));
  }

  async beginChannel() {
    if (this.stopped) return;
    this.dropChannel();
    const gen = this.gen;
    try {
      if (this.pair) {
        const { msg, state } = await E.pairStart(this.pair.secret, this.pair.name);
        if (gen !== this.gen) return;
        this.pairState = state;
        this.sendRaw(msg);
        this.emitState();
      } else if (this.record) {
        const { msg, state } = await E.channelStart(this.record.device, this.record.key);
        if (gen !== this.gen) return;
        this.chanState = state;
        this.sendRaw(msg);
      }
    } catch (e) {
      if (gen === this.gen) this.h.onFatal?.(e);
    }
  }

  async onFrame(m) {
    if (!m || typeof m !== 'object') return;
    if (m.t === 'ready') {
      this.gotReady = true;
      this.backoff = 1000;
      this.hostOnline = !!(m.host && m.host.online);
      this.hostInfo = m.host || null;
      this.emitState('open');
      if (this.hostOnline) this.beginChannel();
      return;
    }
    if (m.t === 'host') {
      this.hostOnline = !!m.online;
      this.dropChannel();
      this.emitState('open');
      if (this.hostOnline) this.beginChannel();
      return;
    }
    if (m.t === 'msg' && m.d && typeof m.d === 'object') await this.onPayload(m.d);
  }

  async onPayload(d) {
    const gen = this.gen;
    switch (d.k) {
      case 'pair2': {
        if (!this.pairState) return;
        const st = this.pairState;
        let res;
        try { res = await E.pairFinish(st, d); } catch (e) { if (gen === this.gen) this.h.onPairError?.('mismatch'); return; }
        if (gen !== this.gen) return;
        const record = { host: this.hostId, device: res.device, key: res.key, name: this.pair.name, pairedAt: Date.now() };
        try { await putDevice(record); } catch { this.h.onPairError?.('storage'); return; }
        this.record = record;
        this.pair = null;
        this.pairState = null;
        this.h.onPaired?.(record);
        this.beginChannel();
        return;
      }
      case 'accept': {
        if (!this.chanState || this.channel) return;
        let ch;
        try { ch = await E.channelFinish(this.chanState, d); } catch { if (gen === this.gen) this.channelFailed('bad-accept'); return; }
        if (gen !== this.gen) return;
        this.chanState = null;
        this.channel = ch;
        this.emitState();
        this.h.onChannelUp?.();
        this.request('hello', { ui: UI_VERSION }).then((r) => { if (gen === this.gen) this.h.onHello?.(r); })
          .catch((e) => { if (gen === this.gen) this.h.onError?.(e); });
        return;
      }
      case 'm': {
        if (!this.channel) return;
        let obj;
        try { obj = await this.channel.open(d); } catch { if (gen === this.gen) this.channelFailed('bad-frame'); return; }
        if (gen !== this.gen) return;
        this.onApp(obj);
        return;
      }
      case 'err': {
        const code = d.code;
        if (code === 'unknown-device') { this.dropChannel(); this.h.onUnknownDevice?.(); }
        else if (code === 'pairing-unknown' || code === 'pairing-failed') { this.h.onPairError?.(code); }
        else if (code === 'too-many') { this.dropChannel(); this.h.onTooMany?.(); this.retryChannelLater(10000); }
        else this.channelFailed(String(code || 'error'));
        return;
      }
      default: return;
    }
  }

  channelFailed() {
    this.dropChannel();
    this.emitState();
    this.retryChannelLater(2000);
  }

  retryChannelLater(ms) {
    const gen = this.gen;
    setTimeout(() => { if (gen === this.gen && !this.stopped && this.hostOnline && this.ws && !this.channel && !this.pair) this.beginChannel(); }, ms);
  }

  onApp(o) {
    if (typeof o.re === 'number') {
      const p = this.pending.get(o.re);
      if (!p) return;
      this.pending.delete(o.re);
      clearTimeout(p.timer);
      if (o.ok) p.resolve(o); else p.reject(new Error(typeof o.error === 'string' && o.error ? o.error : 'Request failed'));
    } else if (typeof o.ev === 'string') {
      this.h.onEvent?.(o);
    }
  }

  request(op, args = {}, timeoutMs = 30000) {
    const ch = this.channel;
    if (!ch) return Promise.reject(new Error('Not connected to your Mac'));
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => { this.pending.delete(id); reject(new Error('Your Mac did not answer in time')); }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      ch.seal({ id, op, ...args }).then((f) => this.sendRaw(f)).catch((e) => { clearTimeout(timer); this.pending.delete(id); reject(e); });
    });
  }
}
