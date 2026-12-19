// Dev server for the Hearth remote control web UI. Fakes the relay AND the Mac in one process.
//   bun relay/ui-dev/server.ts --port 8797
// Dev only: nothing here is a production component.
import { join, normalize } from 'node:path';
import { b64u, sha256, hostPair, hostOpen, pairId, unb64u } from './hostcrypto.mjs';

const argPort = process.argv.indexOf('--port');
const PORT = argPort > 0 ? Number(process.argv[argPort + 1]) : 8797;
const PUBLIC = join(import.meta.dir, '..', 'public');
const COOKIE = 'hearth_session';
const LINK_CODE = 'ABCD-2345';

const CSP = "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'";
const BASE_HEADERS: Record<string, string> = {
  'Strict-Transport-Security': 'max-age=63072000; includeSubDomains; preload',
  'X-Content-Type-Options': 'nosniff',
  'Referrer-Policy': 'no-referrer',
  'Cross-Origin-Opener-Policy': 'same-origin',
  'X-Frame-Options': 'DENY',
  'Content-Security-Policy': CSP,
};
const TYPES: Record<string, string> = {
  '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8',
  '.svg': 'image/svg+xml', '.webmanifest': 'application/manifest+json', '.json': 'application/json',
};

const HOST_ID = b64u((await sha256(new TextEncoder().encode('hearth-ui-dev-fake-mac'))).slice(0, 16));
const ACCOUNT = { sub: 'dev-sub', name: 'Ada Dev', email: 'ada@example.org' };
let hostOnline = true;

// ---------------------------------------------------------------- fake Mac state
const now = () => Date.now();
let rev = 1;
const lorem = ['Let me look at that.', 'Done. The change is in place.', 'That works as expected.', 'I checked the logs; nothing unusual.'];

type Msg = any;
const sessions = new Map<string, any>();
let seq = 1;
const nid = (p: string) => p + (seq++);

function addMsg(s: any, m: Msg) {
  m.id = m.id || nid('m'); m.index = s.messages.length; m.images = m.images || 0; m.at = m.at || now(); m._rev = ++rev;
  s.messages.push(m); s.updatedAt = now(); return m;
}

const HOSTILE = `Here is some hostile content that must render as inert text:

<script>alert(1)</script>

<img src=x onerror=alert(1)>

[click me](javascript:alert(1)) and [data link](data:text/html,<script>alert(1)</script>) and [safe link](https://example.org/docs?a=1&b=2 "Example").

\`<b onmouseover=alert(1)>inline</b>\`
`;

const RICH = `# Summary of the refactor

I split the **session store** into three parts and made the *loading path* lazy. ~~The old cache~~ is gone.

## What changed

1. \`SessionStore\` now owns persistence
2. \`TranscriptModel\` is derived
   - nested bullet one
   - nested bullet two with a [link](https://example.org/nested)
     1. deep ordered item
3. Tests were added

- [x] migrate storage
- [x] update the docs
- [ ] benchmark on the M1

> A quoted remark from the issue:
> "Startup is too slow on large histories."

### Code

\`\`\`swift
func load(_ id: String) async throws -> Session {
    let data = try await store.read(id)
    return try decoder.decode(Session.self, from: data)
}
\`\`\`

\`\`\`bash
swift build -c release && .build/release/hearth --version
\`\`\`

### Numbers

| Step | Before | After |
|:-----|-------:|------:|
| Cold start | 1.9 s | 0.7 s |
| Open 10k messages | 840 ms | 120 ms |
| Memory | 310 MB | 190 MB |

---

Visit https://example.org/very/long/path/that/keeps/going/and/going/and/going/and/going/and/going/and/going?query=1 for details.
Line one with a hard break\x20\x20
line two after the break.

\`\`\`
an unterminated fence that is still being written`;

function mk(id: string, title: string, project: string | null, folder: string, state = 'idle') {
  const s: any = { id, title, project, folder, model: 'Qwen4 35B-A3B', state, status: '', updatedAt: now() - Math.random() * 3600e3, messages: [], live: null, approvals: [], tasks: [], permissionMode: 'ask', run: null };
  sessions.set(id, s); return s;
}

{
  const s = mk('s-docs', 'Refactor the session store', 'Hearth', 'hearth');
  for (let i = 0; i < 52; i++) {
    addMsg(s, { role: i % 2 ? 'assistant' : 'user', text: i % 2 ? `Answer ${Math.ceil(i / 2)}: ${lorem[i % 4]}` : `Question ${i / 2 + 1}: can you check item ${i}?` });
  }
  addMsg(s, { role: 'user', text: 'Please summarise the refactor. Also test hostile input: <script>alert(1)</script> <img src=x onerror=alert(1)>', attachments: ['notes.md'], images: 2 });
  addMsg(s, {
    role: 'assistant', thinking: 'The user wants a summary.\nI should mention the store split, lazy loading and the numbers.\n<img src=x onerror=alert(1)>',
    text: RICH,
    calls: [
      { id: nid('c'), name: 'Read', title: 'Read SessionStore.swift', status: 'done', preview: 'Sources/Hearth/SessionStore.swift', result: 'import Foundation\n\nfinal class SessionStore {\n  // ...\n}\n' },
      { id: nid('c'), name: 'Bash', title: 'swift build', status: 'done', preview: 'swift build -c release', result: 'Compiling Hearth...\nBuild complete! (34.2s)\n' + 'warning: something long\n'.repeat(60), truncated: true },
      { id: nid('c'), name: 'Bash', title: 'swift test', status: 'failed', preview: 'swift test --filter Store', result: 'error: 1 test failed\n' },
    ],
  });
  addMsg(s, { role: 'user', text: 'Anything dangerous in that?' });
  addMsg(s, { role: 'assistant', text: HOSTILE, calls: [{ id: nid('c'), name: 'Web', title: '<img src=x onerror=alert(1)>', status: 'done', preview: 'javascript:alert(1)', result: '<script>alert(1)</script>' }] });
  addMsg(s, { role: 'assistant', text: 'The previous turn failed.', error: true });
  s.tasks = [{ title: 'Split the store', status: 'completed' }, { title: 'Write migration', status: 'in_progress' }, { title: 'Benchmark', status: 'pending' }];
}
mk('s-run', 'Streaming demo: write release notes', 'Hearth', 'hearth');
{
  const s = mk('s-appr', 'Publish the website', 'Website', 'site', 'waitingApproval');
  addMsg(s, { role: 'user', text: 'Publish the site to production.' });
  s.live = { id: 'live-appr', index: 1, role: 'assistant', text: 'I will build and publish the site now.', calls: [{ id: 'c-appr', name: 'Bash', title: 'Run shell command', status: 'awaitingApproval', preview: 'rm -rf ./build && npm run release --tag latest' }], images: 0, at: now() };
  s.status = 'Waiting for approval';
  s.approvals = [{ id: 'ap1', tool: 'Bash', preview: 'rm -rf ./build && npm run release --tag latest', detail: 'Working directory: /Users/ada/site\nEnvironment: NODE_ENV=production\nThis command deletes ./build and publishes to the registry.', risk: 'execute', agent: 'release-helper' }];
}
{
  const s = mk('s-misc', 'Fix the contact form', 'Website', 'site');
  addMsg(s, { role: 'user', text: 'The form eats the message field.' });
  addMsg(s, { role: 'assistant', text: 'Found it: the field name was `msg`, not `message`. Fixed in `form.js`.' });
}
{
  const s = mk('s-solo', 'Quick question about regex', null, 'tmp');
  addMsg(s, { role: 'user', text: 'How do I match a UUID?' });
  addMsg(s, { role: 'assistant', text: 'Use `[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}`.' });
}
const PROJECTS = [{ id: 'p-hearth', name: 'Hearth' }, { id: 'p-site', name: 'Website' }];

const STREAM = `Here are the **release notes** for this version.

## Highlights

- Remote control from any browser
- End-to-end encrypted sessions
- A faster *session store*

\`\`\`json
{ "version": "1.4.0", "channel": "stable" }
\`\`\`

| Area | Change |
|------|--------|
| Remote | New web UI |
| Store | Lazy loading |

I will now double-check the changelog before publishing.`;

function startRun(s: any, userText?: string) {
  if (s.run) return;
  if (userText) addMsg(s, { role: 'user', text: userText });
  s.state = 'running'; s.status = 'Thinking…';
  const text = userText ? `You said: "${userText.slice(0, 60)}". ${STREAM}` : STREAM;
  s.run = { text, pos: 0, calls: [] as any[], tick: 0 };
  s.live = { id: nid('live'), index: s.messages.length, role: 'assistant', text: '', thinking: 'Planning the answer…', calls: [], images: 0, at: now() };
  s.updatedAt = now();
}
function finishRun(s: any, aborted = false) {
  if (s.live) {
    const m = { ...s.live, role: 'assistant', calls: (s.live.calls || []).map((c: any) => ({ ...c, status: c.status === 'running' || c.status === 'awaitingApproval' ? (aborted ? 'failed' : 'done') : c.status })) };
    if (aborted) m.text += '\n\n*(stopped)*';
    delete m.index; m.id = nid('m'); addMsg(s, m);
  }
  s.live = null; s.run = null; s.state = 'idle'; s.status = ''; s.updatedAt = now(); s.approvals = [];
}
function stepRuns() {
  for (const s of sessions.values()) {
    const r = s.run; if (!r) continue;
    r.tick++;
    if (s.state === 'waitingApproval') continue;
    r.pos = Math.min(r.text.length, r.pos + 28);
    s.live.text = r.text.slice(0, r.pos);
    if (r.tick === 2 || r.tick === 7) {
      s.live.calls.push({ id: nid('c'), name: 'Read', title: r.tick === 2 ? 'Read CHANGELOG.md' : 'Search for TODO', status: 'running', preview: r.tick === 2 ? 'CHANGELOG.md' : 'grep -rn TODO Sources' });
      s.status = 'Running tools…';
    }
    for (const c of s.live.calls) if (c.status === 'running' && r.tick % 3 === 0) { c.status = 'done'; c.result = 'ok\n' + 'line of output\n'.repeat(5); s.status = 'Writing…'; }
    s.updatedAt = now();
    if (r.pos >= r.text.length) finishRun(s);
  }
}
startRun(sessions.get('s-run'));
setInterval(() => { stepRuns(); pushAll(); }, 500);
// the demo session restarts a run now and then so the live stream can be watched again
setInterval(() => { const s = sessions.get('s-run'); if (!s.run && s.state === 'idle') startRun(s); }, 20000);

const summary = (s: any) => ({ id: s.id, title: s.title, state: s.state, updatedAt: s.updatedAt, model: s.model, project: s.project, folder: s.folder, approvals: s.approvals.length });
const strip = (m: any) => { const { _rev, ...rest } = m; return rest; };
const snapshot = (s: any) => ({
  session: s.id, title: s.title, state: s.state, status: s.status, ...(s.error ? { error: s.error } : {}), permissionMode: s.permissionMode, total: s.messages.length,
  messages: s.messages.slice(-40).map(strip), live: s.live, approvals: s.approvals, tasks: s.tasks,
});

// ---------------------------------------------------------------- fake relay + Mac
const pairings = new Map<string, any>(); // pid -> {S, expires, used, fails}
const devices = new Map<string, any>();  // device -> {Kd, name, at}
const sockets = new Set<any>();

async function newPairing() {
  const S = crypto.getRandomValues(new Uint8Array(32));
  const pid = await pairId(S);
  pairings.set(pid, { S, expires: now() + 10 * 60e3, used: false, fails: 0 });
  const origin = `http://127.0.0.1:${PORT}`;
  return `${origin}/#pair=${b64u(S)}&host=${HOST_ID}`;
}

function relayOrigin(req: Request) { return 'http://' + req.headers.get('host'); }
function signedIn(req: Request) { return (req.headers.get('cookie') || '').split(/;\s*/).includes(COOKIE + '=fake'); }
const json = (obj: any, status = 200, extra: Record<string, string> = {}) =>
  new Response(JSON.stringify(obj), { status, headers: { ...BASE_HEADERS, 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...extra } });
const plain = (status: number, extra: Record<string, string> = {}) => new Response(null, { status, headers: { ...BASE_HEADERS, 'Cache-Control': 'no-store', ...extra } });

function postOk(req: Request) {
  return req.method === 'POST' && req.headers.get('origin') === relayOrigin(req) && (req.headers.get('content-type') || '').startsWith('application/json') && req.headers.get('x-hearth') === '1';
}

async function serveStatic(pathname: string) {
  let p = pathname === '/' || pathname === '/link' ? '/index.html' : pathname;
  p = normalize(p);
  if (p.includes('..')) return plain(404);
  const file = Bun.file(join(PUBLIC, p));
  if (!(await file.exists())) return plain(404);
  const ext = p.slice(p.lastIndexOf('.'));
  return new Response(file, { headers: { ...BASE_HEADERS, 'Content-Type': TYPES[ext] || 'application/octet-stream', 'Cache-Control': 'no-store' } });
}

function sendRaw(ws: any, d: any) { try { ws.send(JSON.stringify({ t: 'msg', d })); } catch { /* closed */ } }

// per-socket host state: ws.data = { ch, queue, watching, lastRev, lastSessions }
async function sendApp(ws: any, obj: any) {
  const ch = ws.data.ch; if (!ch) return;
  ws.data.sendQ = (ws.data.sendQ || Promise.resolve()).then(async () => { sendRaw(ws, await ch.channel.seal(obj)); });
  return ws.data.sendQ;
}

function updateFor(ws: any, s: any) {
  const d = ws.data;
  const msgs = s.messages.filter((m: any) => m._rev > d.lastRev).map(strip);
  const live = s.live;
  const liveSig = JSON.stringify(live);
  const meta = JSON.stringify([s.state, s.status, s.title, s.messages.length, s.approvals, s.tasks]);
  if (!msgs.length && liveSig === d.liveSig && meta === d.metaSig) return;
  d.lastRev = rev; d.liveSig = liveSig; d.metaSig = meta;
  sendApp(ws, { ev: 'session', session: s.id, title: s.title, state: s.state, status: s.status, total: s.messages.length, ...(msgs.length ? { messages: msgs } : {}), live, approvals: s.approvals, tasks: s.tasks });
}

function pushAll() {
  const list = [...sessions.values()].map(summary);
  const sig = JSON.stringify(list);
  for (const ws of sockets) {
    const d = ws.data; if (!d.ch || !d.helloDone) continue;
    if (sig !== d.sessSig) { d.sessSig = sig; sendApp(ws, { ev: 'sessions', sessions: list }); }
    if (d.watching) { const s = sessions.get(d.watching); if (s) updateFor(ws, s); }
  }
}

async function handleRequest(ws: any, r: any) {
  const d = ws.data;
  const reply = (extra: any) => sendApp(ws, { re: r.id, ok: true, ...extra });
  const fail = (error: string) => sendApp(ws, { re: r.id, ok: false, error });
  const sess = () => sessions.get(r.session);
  switch (r.op) {
    case 'hello': {
      d.helloDone = true; const list = [...sessions.values()].map(summary); d.sessSig = JSON.stringify(list);
      return reply({ host: { name: 'Fake Mac (dev)', version: 'ui-dev' }, account: { name: ACCOUNT.name, email: ACCOUNT.email }, device: { id: d.device, name: devices.get(d.device)?.name || '?' }, sessions: list, projects: PROJECTS });
    }
    case 'watch': {
      const s = sess(); if (!s) return fail('Unknown session');
      d.watching = s.id; d.lastRev = rev; d.liveSig = JSON.stringify(s.live); d.metaSig = JSON.stringify([s.state, s.status, s.title, s.messages.length, s.approvals, s.tasks]);
      return reply({ snapshot: snapshot(s) });
    }
    case 'unwatch': d.watching = null; return reply({});
    case 'history': {
      const s = sess(); if (!s) return fail('Unknown session');
      const before = Math.min(Number(r.before) || 0, s.messages.length), limit = Math.min(Number(r.limit) || 50, 50);
      const from = Math.max(0, before - limit);
      return reply({ messages: s.messages.slice(from, before).map(strip), from });
    }
    case 'send': {
      const s = sess(); if (!s) return fail('Unknown session');
      if (s.state !== 'idle') return fail('This session is busy. Stop it first or wait.');
      const text = String(r.text || '');
      if (!text.trim()) return fail('The message is empty.');
      if (text.length > 100000) return fail('The message is too long.');
      if (/^\/fail/.test(text)) return fail('Simulated failure from the fake Mac.');
      if (/^\/approve/.test(text)) { // demo: a run that needs approval
        addMsg(s, { role: 'user', text });
        s.state = 'waitingApproval'; s.status = 'Waiting for approval';
        s.live = { id: nid('live'), index: s.messages.length, role: 'assistant', text: 'I need to run a command.', calls: [{ id: 'c-ap2', name: 'Bash', title: 'Run shell command', status: 'awaitingApproval', preview: 'git push --force origin main' }], images: 0, at: now() };
        s.approvals = [{ id: nid('ap'), tool: 'Bash', preview: 'git push --force origin main', detail: '', risk: 'network' }];
        s.run = { text: 'Pushed. Done.', pos: 0, calls: [], tick: 0 };
        return reply({});
      }
      startRun(s, text);
      return reply({});
    }
    case 'stop': { const s = sess(); if (!s) return fail('Unknown session'); if (s.run || s.state !== 'idle') finishRun(s, true); return reply({}); }
    case 'approve': {
      const s = sess(); if (!s) return fail('Unknown session');
      const a = s.approvals.find((x: any) => x.id === r.approval);
      if (!a) return fail('That request is no longer pending.');
      if (!['once', 'always', 'deny'].includes(r.decision)) return fail('Bad decision.');
      s.approvals = s.approvals.filter((x: any) => x.id !== a.id);
      const call = s.live?.calls?.find((c: any) => c.status === 'awaitingApproval');
      if (call) { call.status = r.decision === 'deny' ? 'denied' : 'running'; if (r.decision !== 'deny') call.result = 'ok\n'; }
      s.live && (s.live.calls = s.live.calls.slice());
      if (!s.run) s.run = { text: s.live?.text + '\n\nDone.', pos: (s.live?.text || '').length, calls: [], tick: 0 };
      s.state = 'running'; s.status = r.decision === 'deny' ? 'Continuing without it…' : 'Running…';
      console.log(`[host] approval ${a.id}: ${r.decision}`);
      return reply({});
    }
    case 'new': {
      const proj = PROJECTS.find((p) => p.id === r.project);
      const s = mk(nid('s-new'), 'New session', proj ? proj.name : null, proj ? proj.name.toLowerCase() : 'home');
      s.updatedAt = now();
      return reply({ session: s.id });
    }
    default: return fail('Unknown request.');
  }
}

async function onWsMessage(ws: any, text: string) {
  if (text === 'ping') { ws.send('pong'); return; }
  let m: any; try { m = JSON.parse(text); } catch { ws.close(); return; }
  if (m.t !== 'msg' || !m.d) return;
  if (!hostOnline) { ws.send(JSON.stringify({ t: 'host', online: false })); return; }
  const d = m.d, data = ws.data;
  if (d.k === 'pair1') {
    let found: any = null;
    for (const [pid, p] of pairings) if (pid === d.pid) found = p;
    if (!found || found.used || found.expires < now()) return sendRaw(ws, { k: 'err', code: 'pairing-unknown' });
    try {
      const out = await hostPair(found.S, d, {});
      found.used = true;
      devices.set(out.pair2.device, { Kd: out.Kd, name: d.name, at: now() });
      console.log(`[host] paired device "${d.name}" (${out.pair2.device})`);
      sendRaw(ws, out.pair2);
      console.log('[host] next pairing link: ' + await newPairing());
    } catch (e: any) {
      found.fails++; if (found.fails >= 5) pairings.delete(d.pid);
      sendRaw(ws, { k: 'err', code: 'pairing-failed' });
    }
  } else if (d.k === 'open') {
    const dev = devices.get(d.device);
    if (!dev) return sendRaw(ws, { k: 'err', code: 'unknown-device' });
    const out = await hostOpen(dev.Kd, d.device, d, {});
    data.ch = { channel: out.channel }; data.device = d.device; data.helloDone = false; data.watching = null; data.sendQ = Promise.resolve();
    sendRaw(ws, out.accept);
  } else if (d.k === 'm') {
    if (!data.ch) return sendRaw(ws, { k: 'err', code: 'bad-frame' });
    data.inQ = (data.inQ || Promise.resolve()).then(async () => {
      let req;
      try { req = await data.ch.channel.open(d); } catch { data.ch = null; sendRaw(ws, { k: 'err', code: 'bad-frame' }); console.log('[host] bad frame, channel closed'); return; }
      console.log('[host] <-', req.op, JSON.stringify({ ...req, id: undefined, op: undefined }).slice(0, 120));
      await handleRequest(ws, req);
    });
  }
}

const server = Bun.serve({
  port: PORT, hostname: '127.0.0.1',
  async fetch(req, srv) {
    const url = new URL(req.url);
    const p = url.pathname;
    if (p === '/api/me') {
      if (!signedIn(req)) return json({ error: 'unauthorized' }, 401);
      return json({ account: ACCOUNT, hosts: [{ id: HOST_ID, name: 'Fake Mac (dev)', online: hostOnline, linkedAt: now() - 86400e3 }] });
    }
    if (p === '/auth/login') {
      const ret = url.searchParams.get('return') || '/';
      const safe = ret.startsWith('/') && !ret.startsWith('//') && !ret.includes('\\') ? ret : '/';
      return plain(302, { Location: safe, 'Set-Cookie': `${COOKIE}=fake; Path=/; HttpOnly; SameSite=Lax; Max-Age=43200` });
    }
    if (p === '/auth/logout') {
      if (!postOk(req)) return plain(403);
      return plain(204, { 'Set-Cookie': `${COOKIE}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0` });
    }
    if (p === '/api/link') {
      if (!postOk(req)) return plain(403);
      if (!signedIn(req)) return plain(401);
      const body: any = await req.json().catch(() => ({}));
      if (body.host !== HOST_ID) return plain(409);
      if (String(body.code).replace(/-/g, '') !== LINK_CODE.replace('-', '')) return plain(403);
      return json({ host: { id: HOST_ID, name: 'Fake Mac (dev)' } });
    }
    if (p === '/api/unlink') return postOk(req) ? plain(204) : plain(403);
    if (p === '/api/connect') {
      if (!signedIn(req)) return plain(401);
      if (req.headers.get('origin') !== relayOrigin(req)) return plain(403);
      if (url.searchParams.get('host') !== HOST_ID) return plain(403);
      if (srv.upgrade(req, { data: { ch: null } })) return undefined as any;
      return plain(400);
    }
    // dev helpers (not part of the real relay)
    if (p === '/dev/pairlink') return new Response(await newPairing() + '\n', { headers: { 'Content-Type': 'text/plain' } });
    if (p === '/dev/revoke') { devices.clear(); for (const ws of sockets) { ws.data.ch = null; } return new Response('all devices revoked\n'); }
    if (p === '/dev/offline') {
      hostOnline = url.searchParams.get('on') !== '0' ? false : true;
      for (const ws of sockets) { ws.data.ch = null; ws.send(JSON.stringify({ t: 'host', online: hostOnline })); }
      return new Response('host online=' + hostOnline + '\n');
    }
    if (req.method !== 'GET' && req.method !== 'HEAD') return plain(405);
    return serveStatic(p);
  },
  websocket: {
    open(ws: any) { sockets.add(ws); ws.send(JSON.stringify({ t: 'ready', host: { id: HOST_ID, name: 'Fake Mac (dev)', online: hostOnline } })); },
    message(ws: any, msg: any) { onWsMessage(ws, typeof msg === 'string' ? msg : new TextDecoder().decode(msg)).catch((e) => console.log('[host] error', e)); },
    close(ws: any) { sockets.delete(ws); },
  },
});

console.log(`Hearth UI dev server on http://127.0.0.1:${server.port}  (fake relay + fake Mac, host ${HOST_ID})`);
console.log('Pairing link (single use, 10 min):');
console.log(await newPairing());
console.log(`Link page (code ${LINK_CODE}):  http://127.0.0.1:${PORT}/link#host=${HOST_ID}&code=${LINK_CODE}`);
console.log('Helpers: /dev/pairlink  /dev/revoke  /dev/offline?on=1|0   Chat commands: "/approve" (needs approval), "/fail" (host error)');
