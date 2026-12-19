#!/usr/bin/env node
// End-to-end tests of the relay: starts the mock OIDC provider (port 8798) and `wrangler dev`
// (port 8799, inspector 9339) with a fresh state folder, then talks to them like the browser and
// the Mac would.  Run with `npm test`.

import { spawn } from "node:child_process";
import { createHmac, randomBytes } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import http from "node:http";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import assert from "node:assert/strict";
import { startMockOIDC } from "./mock-oidc.mjs";
import { SimHost } from "./sim-host.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const RELAY_DIR = join(HERE, "..");
const PORT = 8799;
const OIDC_PORT = 8798;
const BASE = `http://127.0.0.1:${PORT}`;
const ORIGIN = BASE;
const CLIENT = "hearth-test";
const SECRET_BYTES = randomBytes(32);
const SESSION_SECRET = SECRET_BYTES.toString("base64url");
const LINK_TTL_S = 5;
const b64u = (b) => Buffer.from(b).toString("base64url");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ---------------------------------------------------------------- servers

function needsShim() {
  const [maj, min] = process.versions.node.split(".").map(Number);
  return maj < 22 || (maj === 22 && min < 19) || (maj === 23 && min < 8);
}

async function startWrangler(stateDir) {
  const env = { ...process.env, WRANGLER_SEND_METRICS: "false", CI: "1" };
  if (needsShim()) env.NODE_OPTIONS = `${env.NODE_OPTIONS ?? ""} --require ${join(HERE, "node-compat.cjs")}`.trim();
  const args = [
    join(RELAY_DIR, "node_modules", "wrangler", "bin", "wrangler.js"),
    "dev",
    "--ip", "127.0.0.1",
    "--port", String(PORT),
    "--inspector-port", "9339",
    "--persist-to", stateDir,
    "--var", `OIDC_ISSUER:http://127.0.0.1:${OIDC_PORT}`,
    "--var", `OIDC_CLIENT_ID:${CLIENT}`,
    "--var", `SESSION_SECRET:${SESSION_SECRET}`,
    "--var", `LINK_CODE_TTL:${LINK_TTL_S}`,
  ];
  const child = spawn(process.execPath, args, { cwd: RELAY_DIR, env, stdio: ["ignore", "pipe", "pipe"] });
  let out = "";
  child.stdout.on("data", (d) => (out += d));
  child.stderr.on("data", (d) => (out += d));
  const t0 = Date.now();
  for (;;) {
    if (child.exitCode !== null) throw new Error(`wrangler exited:\n${out}`);
    if (Date.now() - t0 > 60_000) throw new Error(`wrangler did not start:\n${out}`);
    try {
      const r = await fetch(`${BASE}/api/me`);
      if (r.status === 401) break;
    } catch {}
    await sleep(300);
  }
  return { child, log: () => out };
}

// ---------------------------------------------------------------- tiny test harness

const results = [];
async function test(name, fn) {
  const t0 = Date.now();
  try {
    await fn();
    results.push({ name, ok: true });
    console.log(`  ok   ${name} (${Date.now() - t0} ms)`);
  } catch (e) {
    results.push({ name, ok: false, e });
    console.log(`  FAIL ${name}\n       ${(e && e.stack) || e}`.replace(/\n/g, "\n       "));
  }
}

// ---------------------------------------------------------------- HTTP helpers

function setCookies(res) {
  return res.headers.getSetCookie();
}
function cookiePair(setCookie) {
  return setCookie.split(";")[0];
}

async function api(path, { method = "GET", body, cookie, origin = ORIGIN, xh = "1", ct = "application/json", headers = {} } = {}) {
  const h = { ...headers };
  if (cookie) h.Cookie = cookie;
  if (method === "POST") {
    if (origin) h.Origin = origin;
    if (xh) h["X-Hearth"] = xh;
    if (ct) h["Content-Type"] = ct;
  }
  const res = await fetch(`${BASE}${path}`, {
    method,
    headers: h,
    body: body === undefined ? undefined : typeof body === "string" ? body : JSON.stringify(body),
    redirect: "manual",
  });
  const text = await res.text();
  let json = null;
  try {
    json = JSON.parse(text);
  } catch {}
  return { status: res.status, headers: res.headers, json, text };
}

let oidc;

/** Runs the whole OIDC dance. Returns the session cookie pair and the responses. */
async function login(user = "alice", { ret = "/after", tamper = null, editCallback = null } = {}) {
  oidc.setUser(user);
  if (tamper) oidc.tamper(tamper);
  const r1 = await fetch(`${BASE}/auth/login?return=${encodeURIComponent(ret)}`, { redirect: "manual" });
  assert.equal(r1.status, 302);
  const transient = setCookies(r1)[0];
  const r2 = await fetch(r1.headers.get("location"), { redirect: "manual" });
  assert.equal(r2.status, 302, "provider must redirect back");
  let cb = r2.headers.get("location");
  if (editCallback) cb = editCallback(cb);
  const r3 = await fetch(cb, { headers: { Cookie: cookiePair(transient) }, redirect: "manual" });
  const sc = setCookies(r3);
  const session = sc.find((c) => c.startsWith("hearth_session="));
  return { r1, r2, r3, transient, callbackURL: cb, setCookie: sc, cookie: session ? cookiePair(session) : null };
}

function forgeSession(claims, secret = SECRET_BYTES) {
  const payload = b64u(JSON.stringify(claims));
  const mac = b64u(createHmac("sha256", secret).update(payload).digest());
  return `hearth_session=${payload}.${mac}`;
}

/** Raw WebSocket upgrade, to read the HTTP status of a refused upgrade. */
function upgradeStatus(path, headers = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request(`${BASE}${path}`, {
      headers: {
        Connection: "Upgrade",
        Upgrade: "websocket",
        "Sec-WebSocket-Version": "13",
        "Sec-WebSocket-Key": randomBytes(16).toString("base64"),
        ...headers,
      },
    });
    req.on("upgrade", (res, socket) => {
      socket.destroy();
      resolve(101);
    });
    req.on("response", (res) => {
      res.resume();
      resolve(res.statusCode);
    });
    req.on("error", reject);
    req.end();
  });
}

/** A browser socket. */
class Browser {
  constructor(hostID, cookie, origin = ORIGIN) {
    this.frames = [];
    this.waiters = [];
    this.closed = null;
    const headers = { Origin: origin };
    if (cookie) headers.Cookie = cookie;
    this.ws = new WebSocket(`${BASE.replace("http", "ws")}/api/connect?host=${hostID}`, { headers });
    this.opened = new Promise((resolve, reject) => {
      this.ws.addEventListener("open", () => resolve(true));
      this.ws.addEventListener("error", () => reject(new Error("refused")));
    });
    this.opened.catch(() => {});
    this.ws.addEventListener("message", (ev) => {
      this.frames.push(ev.data === "pong" ? { t: "__pong" } : JSON.parse(ev.data));
      this.flush();
    });
    this.ws.addEventListener("close", (ev) => {
      this.closed = { code: ev.code, reason: ev.reason };
      this.flush();
    });
  }
  flush() {
    for (const w of [...this.waiters]) {
      const i = this.frames.findIndex(w.pred);
      if (i >= 0) {
        const [f] = this.frames.splice(i, 1);
        this.waiters.splice(this.waiters.indexOf(w), 1);
        clearTimeout(w.timer);
        w.resolve(f);
      } else if (this.closed) {
        this.waiters.splice(this.waiters.indexOf(w), 1);
        clearTimeout(w.timer);
        w.reject(new Error(`closed ${this.closed.code}`));
      }
    }
  }
  next(pred, timeout = 5000) {
    const p = typeof pred === "string" ? (f) => f.t === pred : pred;
    return new Promise((resolve, reject) => {
      const w = { pred: p, resolve, reject };
      w.timer = setTimeout(() => {
        this.waiters.splice(this.waiters.indexOf(w), 1);
        reject(new Error("timeout waiting for browser frame"));
      }, timeout);
      this.waiters.push(w);
      this.flush();
    });
  }
  async waitClosed(timeout = 15000) {
    const t0 = Date.now();
    while (!this.closed) {
      if (Date.now() - t0 > timeout) throw new Error("timeout waiting for browser close");
      await sleep(20);
    }
    return this.closed;
  }
  send(f) {
    this.ws.send(typeof f === "string" ? f : JSON.stringify(f));
  }
  close() {
    try {
      this.ws.close(1000);
    } catch {}
  }
}

async function newHost(name = "Test Mac") {
  const h = await SimHost.create({ relay: BASE, name });
  const ready = await h.connect();
  assert.deepEqual(ready, { t: "ready", linked: false });
  return h;
}

async function linkHost(host, cookie) {
  const { code } = await host.linkOpen();
  const r = await api("/api/link", { method: "POST", cookie, body: { host: host.hostID, code } });
  assert.equal(r.status, 200, r.text);
  return r;
}

// ---------------------------------------------------------------- tests

async function main() {
  const stateDir = await mkdtemp(join(tmpdir(), "hearth-relay-test-"));
  oidc = await startMockOIDC({ port: OIDC_PORT, client: CLIENT, user: "alice" });
  let wr;
  try {
    wr = await startWrangler(stateDir);
  } catch (e) {
    await oidc.close();
    throw e;
  }
  console.log(`relay on ${BASE}, mock OIDC on ${oidc.url}`);

  let alice, bob;

  // An unauthenticated host socket that never answers: must be closed after ~10 s.
  const idleHost = await SimHost.create({ relay: BASE });
  await idleHost.open();
  const idleOpenedAt = Date.now();

  console.log("auth");
  await test("login round trip, cookie flags", async () => {
    const r = await login("alice");
    const t = r.transient;
    assert.match(t, /^hearth_oidc=[A-Za-z0-9_-]+;/);
    for (const flag of ["HttpOnly", "Secure", "SameSite=Lax", "Path=/", "Max-Age=600"]) assert.ok(t.includes(flag), `transient ${flag}`);
    const auth = new URL(r.r1.headers.get("location"));
    assert.equal(auth.searchParams.get("code_challenge_method"), "S256");
    assert.ok(auth.searchParams.get("state") && auth.searchParams.get("nonce"));
    assert.equal(r.r3.status, 302);
    assert.equal(r.r3.headers.get("location"), `${BASE}/after`);
    const s = r.setCookie.find((c) => c.startsWith("hearth_session="));
    for (const flag of ["HttpOnly", "Secure", "SameSite=Lax", "Path=/", "Max-Age=43200"]) assert.ok(s.includes(flag), `session ${flag}`);
    assert.ok(r.setCookie.some((c) => c.startsWith("hearth_oidc=;") && c.includes("Max-Age=0")), "transient cleared");
    alice = r.cookie;
    const me = await api("/api/me", { cookie: alice });
    assert.equal(me.status, 200);
    assert.deepEqual(me.json, { account: { sub: "sub-alice", name: "Alice", email: "alice@example.test" }, hosts: [] });
    bob = (await login("bob")).cookie;
    assert.ok(bob);
  });

  await test("security headers on Worker and static responses", async () => {
    for (const path of ["/api/me", "/", "/link"]) {
      const r = await fetch(`${BASE}${path}`);
      await r.text();
      const h = r.headers;
      assert.ok(h.get("strict-transport-security"), `${path} HSTS`);
      assert.equal(h.get("x-content-type-options"), "nosniff");
      assert.equal(h.get("referrer-policy"), "no-referrer");
      assert.equal(h.get("cross-origin-opener-policy"), "same-origin");
      assert.equal(h.get("x-frame-options"), "DENY");
      assert.equal(
        h.get("content-security-policy"),
        "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'",
      );
      if (path.startsWith("/api")) assert.equal(h.get("cache-control"), "no-store");
    }
    const idx = await (await fetch(`${BASE}/`)).text();
    const lnk = await (await fetch(`${BASE}/link`)).text();
    assert.equal(lnk, idx, "/link serves the same page as /");
    const hf = await (await fetch(`${BASE}/_headers`)).text();
    assert.ok(!hf.includes("Content-Security-Policy:"), "_headers is not served as a file");
  });

  await test("tampered, forged and expired session cookies → 401", async () => {
    const [payload, mac] = alice.split("=")[1].split(".");
    const flip = (s) => (s[0] === "A" ? "B" : "A") + s.slice(1);
    for (const c of [
      `hearth_session=${flip(payload)}.${mac}`,
      `hearth_session=${payload}.${flip(mac)}`,
      `hearth_session=${payload}`,
      `hearth_session=${payload}.${mac}.x`,
      `hearth_session=`,
      forgeSession({ sub: "sub-alice", name: "A", email: "", exp: Math.floor(Date.now() / 1000) - 10 }),
      forgeSession({ sub: "sub-alice", name: "A", email: "", exp: Math.floor(Date.now() / 1000) + 3600 }, randomBytes(32)),
      `${alice}; ${alice}`,
    ]) {
      const r = await api("/api/me", { cookie: c });
      assert.equal(r.status, 401, c);
    }
    const ok = await api("/api/me", { cookie: forgeSession({ sub: "sub-alice", name: "A", email: "", exp: Math.floor(Date.now() / 1000) + 3600 }) });
    assert.equal(ok.status, 200, "control: a correctly signed cookie is accepted");
  });

  await test("wrong state, missing transient cookie, replayed code → 400", async () => {
    const r = await login("alice", { editCallback: (u) => u.replace(/state=[^&]+/, "state=wrong") });
    assert.equal(r.r3.status, 400);
    assert.equal(r.cookie, null);
    oidc.setUser("alice");
    const r1 = await fetch(`${BASE}/auth/login`, { redirect: "manual" });
    const r2 = await fetch(r1.headers.get("location"), { redirect: "manual" });
    const r3 = await fetch(r2.headers.get("location"), { redirect: "manual" });
    assert.equal(r3.status, 400, "no transient cookie");
    const ok = await login("alice");
    assert.equal(ok.r3.status, 302);
    const replay = await fetch(ok.callbackURL, { headers: { Cookie: cookiePair(ok.transient) }, redirect: "manual" });
    assert.equal(replay.status, 400, "one-time code");
  });

  await test("ID token checks: nonce, aud, sig, iss, alg, exp, kid → 400; ES256 accepted", async () => {
    for (const t of ["nonce", "aud", "aud-array", "sig", "iss", "alg-none", "alg-hs256", "expired", "unknown-kid"]) {
      const r = await login("alice", { tamper: t });
      assert.equal(r.r3.status, 400, t);
      assert.equal(r.cookie, null, t);
    }
    const es = await login("alice", { tamper: "es256" });
    assert.equal(es.r3.status, 302, "ES256");
    assert.ok(es.cookie);
    const nokid = await login("alice", { tamper: "no-kid" });
    assert.equal(nokid.r3.status, 302, "RS256 without kid");
  });

  await test("iss authorization-response parameter must match", async () => {
    const r = await login("alice", { editCallback: (u) => u.replace(/iss=[^&]+/, "iss=" + encodeURIComponent("http://evil.example")) });
    assert.equal(r.r3.status, 400);
  });

  await test("open-redirect attempts on return fall back to /", async () => {
    const bad = ["//evil.example/x", "/\\evil.example", "https://evil.example/", "javascript:alert(1)", "/%0d%0aX:y", "\\\\evil", "/ /x", "evil"];
    for (const ret of bad) {
      const r = await login("alice", { ret });
      assert.equal(r.r3.status, 302, ret);
      const loc = r.r3.headers.get("location");
      assert.ok(loc === `${BASE}/` || (loc.startsWith(`${BASE}/`) && !loc.startsWith(`${BASE}//`)), `${ret} → ${loc}`);
      assert.equal(new URL(loc).origin, BASE, ret);
    }
    const good = await login("alice", { ret: "/link?x=1#host=abc" });
    assert.equal(good.r3.headers.get("location"), `${BASE}/link?x=1#host=abc`);
  });

  await test("CSRF rules on POST", async () => {
    const body = { host: "A".repeat(22), code: "AAAA-AAAA" };
    for (const [opts, why] of [
      [{ origin: null }, "no Origin"],
      [{ origin: "http://evil.example" }, "foreign Origin"],
      [{ origin: "http://127.0.0.1:8798" }, "other port"],
      [{ xh: null }, "no X-Hearth"],
      [{ xh: "0" }, "X-Hearth 0"],
      [{ ct: "text/plain" }, "text/plain"],
      [{ ct: "application/x-www-form-urlencoded" }, "form"],
      [{ ct: null }, "no content type"],
    ]) {
      const r = await api("/api/link", { method: "POST", cookie: alice, body, ...opts });
      assert.equal(r.status, 403, why);
      const r2 = await api("/auth/logout", { method: "POST", cookie: alice, ...opts });
      assert.equal(r2.status, 403, `logout ${why}`);
    }
    const r = await api("/api/link", { method: "POST", body });
    assert.equal(r.status, 401, "no cookie");
    const out = await api("/auth/logout", { method: "POST", cookie: alice });
    assert.equal(out.status, 204);
    assert.ok(setCookies({ headers: out.headers }).some((c) => c.startsWith("hearth_session=;") && c.includes("Max-Age=0")));
  });

  console.log("host socket");
  await test("host handshake: good", async () => {
    const h = await newHost();
    h.send("ping");
    await h.next("__pong");
    h.close();
  });

  for (const [tamper, why] of [["sig", "bad signature"], ["origin", "wrong origin"], ["hostid", "host ID not matching key"]]) {
    await test(`host handshake: ${why} → closed`, async () => {
      const h = await SimHost.create({ relay: BASE });
      await assert.rejects(h.connect({ tamper }));
      const c = await h.waitClosed();
      assert.equal(c.code, 1008);
    });
  }

  await test("host handshake: other frame before auth, bad host param", async () => {
    const h = await SimHost.create({ relay: BASE });
    await h.open();
    await h.next("challenge");
    h.send({ t: "link-open" });
    assert.equal((await h.waitClosed()).code, 1008);
    assert.equal(await upgradeStatus("/api/host/connect?host=short"), 400);
    assert.equal(await upgradeStatus(`/api/host/connect?host=${"A".repeat(21)}*`), 400);
    assert.equal(await upgradeStatus(`/api/host/connect?host=${"A".repeat(22)}&host=${"B".repeat(22)}`), 400);
    assert.equal(await upgradeStatus(`/api/host/connect?host=${"A".repeat(21)}B`), 400, "non-canonical base64url");
  });

  console.log("linking");
  let mac; // linked to alice for the rest of the tests
  await test("link with the right code; GET /api/me", async () => {
    mac = await newHost("Alice's Mac");
    const lc = await mac.linkOpen();
    assert.match(lc.code, /^[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}$/);
    assert.ok(lc.expires > Date.now() && lc.expires <= Date.now() + LINK_TTL_S * 1000 + 1000);
    const r = await api("/api/link", { method: "POST", cookie: alice, body: { host: mac.hostID, code: lc.code.toLowerCase() } });
    assert.equal(r.status, 200, r.text);
    assert.deepEqual(r.json, { host: { id: mac.hostID, name: "Alice's Mac" } });
    const linked = await mac.next("linked");
    assert.deepEqual(linked.account, { sub: "sub-alice", name: "Alice", email: "alice@example.test" });
    const me = await api("/api/me", { cookie: alice });
    assert.equal(me.json.hosts.length, 1);
    const h = me.json.hosts[0];
    assert.equal(h.id, mac.hostID);
    assert.equal(h.name, "Alice's Mac");
    assert.equal(h.online, true);
    assert.equal(typeof h.linkedAt, "number");
    const meBob = await api("/api/me", { cookie: bob });
    assert.deepEqual(meBob.json.hosts, []);
    // The same code does not work twice.
    const again = await api("/api/link", { method: "POST", cookie: bob, body: { host: mac.hostID, code: lc.code } });
    assert.equal(again.status, 409);
  });

  await test("linked host reconnects: ready with account; offline in /api/me", async () => {
    mac.close();
    await mac.waitClosed();
    await sleep(100);
    const me = await api("/api/me", { cookie: alice });
    assert.equal(me.json.hosts[0].online, false);
    const ready = await mac.connect();
    assert.deepEqual(ready, { t: "ready", linked: true, account: { sub: "sub-alice", name: "Alice", email: "alice@example.test" } });
  });

  await test("link refused when the host is not waiting → 409", async () => {
    const h = await newHost();
    const r = await api("/api/link", { method: "POST", cookie: bob, body: { host: h.hostID, code: "ABCD-EFGH" } });
    assert.equal(r.status, 409);
    h.close();
    const ghost = await SimHost.create({ relay: BASE });
    const r2 = await api("/api/link", { method: "POST", cookie: bob, body: { host: ghost.hostID, code: "ABCD-EFGH" } });
    assert.equal(r2.status, 409);
  });

  await test("wrong code ×5, then the right code is refused (403)", async () => {
    const h = await newHost();
    const { code } = await h.linkOpen();
    const wrong = code === "AAAA-AAAA" ? "BBBB-BBBB" : "AAAA-AAAA";
    for (let i = 0; i < 5; i++) {
      const r = await api("/api/link", { method: "POST", cookie: bob, body: { host: h.hostID, code: wrong } });
      assert.equal(r.status, 403, `attempt ${i + 1}`);
    }
    const r = await api("/api/link", { method: "POST", cookie: bob, body: { host: h.hostID, code } });
    assert.equal(r.status, 403, "locked after 5 failures");
    const bad = await api("/api/link", { method: "POST", cookie: bob, body: { host: h.hostID, code: "IIII-OOOO" } });
    assert.equal(bad.status, 403, "malformed code");
    h.close();
  });

  await test("expired code → 403", async () => {
    const h = await newHost();
    const { code } = await h.linkOpen();
    await sleep(LINK_TTL_S * 1000 + 300);
    const r = await api("/api/link", { method: "POST", cookie: bob, body: { host: h.hostID, code } });
    assert.equal(r.status, 403);
    h.close();
  });

  await test("unauthenticated host socket closed after 10 s", async () => {
    const c = await idleHost.waitClosed(Math.max(1000, 25_000 - (Date.now() - idleOpenedAt)));
    assert.equal(c.code, 1008);
    const elapsed = Date.now() - idleOpenedAt;
    assert.ok(elapsed >= 9_500, `closed after ${elapsed} ms`);
  });

  console.log("browser socket");
  await test("browser socket refused: no cookie, foreign/no Origin, other account's host, bad host", async () => {
    const path = `/api/connect?host=${mac.hostID}`;
    assert.equal(await upgradeStatus(path, { Origin: ORIGIN }), 401);
    assert.equal(await upgradeStatus(path, { Origin: "http://evil.example", Cookie: alice }), 403);
    assert.equal(await upgradeStatus(path, { Cookie: alice }), 403);
    assert.equal(await upgradeStatus(path, { Origin: ORIGIN, Cookie: bob }), 403);
    assert.equal(await upgradeStatus(`/api/connect?host=nope`, { Origin: ORIGIN, Cookie: alice }), 400);
    assert.equal(await upgradeStatus(path, { Origin: ORIGIN, Cookie: alice }), 101);
    const b = new Browser(mac.hostID, bob);
    await assert.rejects(b.opened);
  });

  await test("relaying both ways with conn ids, open/close notifications", async () => {
    // The 101 probe above opened and dropped a socket: let its close notification pass.
    await mac.next("close").catch(() => {});
    mac.frames.length = 0;
    const b1 = new Browser(mac.hostID, alice);
    const ready = await b1.next("ready");
    assert.deepEqual(ready, { t: "ready", host: { id: mac.hostID, name: "Alice's Mac", online: true } });
    const open1 = await mac.next("open");
    assert.equal(typeof open1.conn, "string");
    const b2 = new Browser(mac.hostID, alice);
    await b2.next("ready");
    const open2 = await mac.next("open");
    assert.notEqual(open1.conn, open2.conn);

    const payload = { k: "m", n: 0, c: "QUJD", nested: { a: [1, 2, "é"] } };
    b1.send({ t: "msg", d: payload });
    const m = await mac.next("msg");
    assert.deepEqual(m, { t: "msg", conn: open1.conn, d: payload });
    mac.send({ t: "msg", conn: open2.conn, d: { k: "accept", x: 1 } });
    assert.deepEqual(await b2.next("msg"), { t: "msg", d: { k: "accept", x: 1 } });
    assert.equal(b1.frames.filter((f) => f.t === "msg").length, 0, "only the addressed browser receives it");
    mac.send({ t: "msg", conn: "unknown", d: {} }); // dropped silently

    b1.send("ping");
    await b1.next("__pong");

    b1.close();
    const cl = await mac.next("close");
    assert.equal(cl.conn, open1.conn);

    mac.send({ t: "close", conn: open2.conn });
    await b2.waitClosed();
  });

  await test("host online/offline notifications; msg while host away", async () => {
    const b = new Browser(mac.hostID, alice);
    await b.next("ready");
    await mac.next("open");
    mac.close();
    assert.deepEqual(await b.next("host"), { t: "host", online: false });
    b.send({ t: "msg", d: { x: 1 } });
    assert.deepEqual(await b.next("host"), { t: "host", online: false });
    const ready = await mac.connect();
    assert.equal(ready.linked, true);
    assert.deepEqual(await b.next("host"), { t: "host", online: true });
    await mac.next("open");
    b.close();
    await mac.next("close");
  });

  await test("second host socket replaces the first", async () => {
    const b = new Browser(mac.hostID, alice);
    await b.next("ready");
    await mac.next("open");
    const twin = new SimHost({ relay: BASE, name: "Alice's Mac", version: "2", kp: mac.kp, pub: mac.pub, hostID: mac.hostID });
    const ready = await twin.connect();
    assert.equal(ready.linked, true);
    const c = await mac.waitClosed();
    assert.equal(c.code, 1000);
    assert.deepEqual(await b.next("host"), { t: "host", online: true });
    const op = await twin.next("open");
    b.send({ t: "msg", d: { hello: 1 } });
    assert.deepEqual(await twin.next("msg"), { t: "msg", conn: op.conn, d: { hello: 1 } });
    b.close();
    await twin.next("close");
    mac = twin;
  });

  await test("9th browser socket refused", async () => {
    const bs = [];
    for (let i = 0; i < 8; i++) {
      const b = new Browser(mac.hostID, alice);
      await b.next("ready");
      bs.push(b);
    }
    assert.equal(await upgradeStatus(`/api/connect?host=${mac.hostID}`, { Origin: ORIGIN, Cookie: alice }), 429);
    for (const b of bs) b.close();
    for (const b of bs) await b.waitClosed();
    for (let i = 0; i < 16; i++) await mac.next((f) => f.t === "open" || f.t === "close", 2000).catch(() => {});
  });

  await test("oversized and malformed frames close the socket", async () => {
    const b = new Browser(mac.hostID, alice);
    await b.next("ready");
    b.send({ t: "msg", d: { big: "x".repeat(512 * 1024) } });
    assert.equal((await b.waitClosed()).code, 1009);
    for (const bad of ["not json", '{"t":"msg","d":[1]}', '{"t":"other"}', "[]", '{"d":{}}']) {
      const b2 = new Browser(mac.hostID, alice);
      await b2.next("ready");
      b2.send(bad);
      assert.equal((await b2.waitClosed()).code, 1008, bad);
    }
    // Exactly at the limit is accepted.
    const b3 = new Browser(mac.hostID, alice);
    await b3.next("ready");
    const frame = JSON.stringify({ t: "msg", d: { s: "" } });
    const fill = 512 * 1024 - frame.length;
    b3.send(JSON.stringify({ t: "msg", d: { s: "y".repeat(fill) } }));
    const got = await mac.next((f) => f.t === "msg" && f.d.s, 10_000);
    assert.equal(got.d.s.length, fill);
    b3.close();
    // A host that sends a malformed frame is closed too.
    const h = await newHost();
    h.send({ t: "msg", conn: 5, d: {} });
    assert.equal((await h.waitClosed()).code, 1008);
    for (let i = 0; i < 16; i++) await mac.next((f) => f.t === "open" || f.t === "close", 500).catch(() => {});
  });

  await test("unlink from the host", async () => {
    const b = new Browser(mac.hostID, alice);
    await b.next("ready");
    mac.send({ t: "unlink" });
    assert.deepEqual(await mac.next("ready"), { t: "ready", linked: false });
    await b.waitClosed();
    const me = await api("/api/me", { cookie: alice });
    assert.deepEqual(me.json.hosts, []);
    assert.equal(await upgradeStatus(`/api/connect?host=${mac.hostID}`, { Origin: ORIGIN, Cookie: alice }), 403);
  });

  await test("unlink from the web; owner only", async () => {
    await linkHost(mac, alice);
    await mac.next("linked");
    const b = new Browser(mac.hostID, alice);
    await b.next("ready");
    const notOwner = await api("/api/unlink", { method: "POST", cookie: bob, body: { host: mac.hostID } });
    assert.equal(notOwner.status, 403);
    const r = await api("/api/unlink", { method: "POST", cookie: alice, body: { host: mac.hostID } });
    assert.equal(r.status, 204);
    assert.deepEqual(await mac.next("unlinked"), { t: "unlinked" });
    await b.waitClosed();
    assert.deepEqual((await api("/api/me", { cookie: alice })).json.hosts, []);
  });

  await test("relinking to another account moves the host", async () => {
    await linkHost(mac, alice);
    await mac.next("linked");
    await linkHost(mac, bob);
    const l = await mac.next("linked");
    assert.equal(l.account.sub, "sub-bob");
    assert.deepEqual((await api("/api/me", { cookie: alice })).json.hosts, []);
    assert.equal((await api("/api/me", { cookie: bob })).json.hosts[0].id, mac.hostID);
  });

  await test("unknown routes and methods", async () => {
    assert.equal((await api("/api/nope")).status, 404);
    assert.equal((await api("/api/me", { method: "DELETE" })).status, 405);
    assert.equal((await api("/auth/logout")).status, 405);
    assert.equal(await upgradeStatus("/api/host/connect"), 400);
  });

  mac.close();
  wr.child.kill("SIGTERM");
  await oidc.close();
  await rm(stateDir, { recursive: true, force: true });

  const failed = results.filter((r) => !r.ok);
  console.log(`\n${results.length - failed.length} passed, ${failed.length} failed`);
  if (failed.length) {
    if (process.env.RELAY_TEST_LOG) console.log(wr.log());
    process.exit(1);
  }
  process.exit(0);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
