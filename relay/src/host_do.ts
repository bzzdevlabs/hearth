// HostDO: one per host ID. Holds the host socket and the browser sockets of the owner, and, only
// once the host is linked, a single storage entry (public key, owner, name, link date).
//
// Free-plan hygiene: an unauthenticated host socket writes nothing to storage (its state lives in
// the socket attachment) and is closed after 10 s by an alarm. Storage is wiped on unlink.

import { DurableObject } from "cloudflare:workers";
import { Env } from "./session";
import {
  Account,
  CLOSE_NORMAL,
  CLOSE_POLICY,
  CLOSE_TOO_BIG,
  b64u,
  cleanText,
  enc,
  frameTooBig,
  hostIDFromPub,
  isHostID,
  isPlainObject,
  parseFrame,
  randomB64u,
  safeEqual,
  unb64u,
} from "./util";

const AUTH_TIMEOUT_MS = 10_000;
const MAX_PENDING_HOST_SOCKETS = 4;
const MAX_BROWSERS = 8;
const LINK_ATTEMPTS = 5;
const CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"; // A–Z without I and O, then 2–9

interface PendingHost {
  k: "h";
  authed: false;
  hostID: string;
  origin: string;
  nonce: string;
  deadline: number;
}

interface LinkState {
  code: string;
  expires: number;
  attempts: number;
}

interface AuthedHost {
  k: "h";
  authed: true;
  hostID: string;
  pub: string;
  name: string;
  version: string;
  link?: LinkState;
  replaced?: true;
}

interface BrowserAtt {
  k: "b";
  conn: string;
  sub: string;
  closing?: true;
}

type Att = PendingHost | AuthedHost | BrowserAtt;

interface Stored {
  id: string;
  pub: string;
  owner: Account;
  name: string;
  linkedAt: number;
}

const STORE_KEY = "host";

export function linkCode(): string {
  // CSPRNG with rejection sampling (the alphabet has 32 symbols, so nothing is ever rejected,
  // but the loop stays correct if the alphabet changes).
  const n = CODE_ALPHABET.length;
  const limit = 256 - (256 % n);
  let out = "";
  while (out.length < 8) {
    const buf = new Uint8Array(16);
    crypto.getRandomValues(buf);
    for (const b of buf) {
      if (b < limit && out.length < 8) out += CODE_ALPHABET[b % n];
    }
  }
  return `${out.slice(0, 4)}-${out.slice(4)}`;
}

function att(ws: WebSocket): Att | null {
  try {
    return ws.deserializeAttachment() as Att | null;
  } catch {
    return null;
  }
}

function setAtt(ws: WebSocket, a: Att): void {
  try {
    ws.serializeAttachment(a);
  } catch {
    /* socket already gone */
  }
}

function send(ws: WebSocket, frame: unknown): void {
  try {
    ws.send(typeof frame === "string" ? frame : JSON.stringify(frame));
  } catch {
    /* socket already gone */
  }
}

function closeWS(ws: WebSocket, code: number, reason: string): void {
  try {
    ws.close(code, reason);
  } catch {
    /* already closed */
  }
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
}

export class HostDO extends DurableObject<Env> {
  private stored: Stored | null | undefined = undefined; // undefined: not read yet

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    // Answered by the runtime without waking the object.
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  // ---- state helpers ----

  private async load(): Promise<Stored | null> {
    if (this.stored === undefined) this.stored = (await this.ctx.storage.get<Stored>(STORE_KEY)) ?? null;
    return this.stored;
  }

  private open(ws: WebSocket): boolean {
    return ws.readyState === WebSocket.OPEN;
  }

  private currentHost(): { ws: WebSocket; a: AuthedHost } | null {
    for (const ws of this.ctx.getWebSockets("h")) {
      const a = att(ws);
      if (a && a.k === "h" && a.authed && !a.replaced && this.open(ws)) return { ws, a };
    }
    return null;
  }

  private browsers(): { ws: WebSocket; a: BrowserAtt }[] {
    const out: { ws: WebSocket; a: BrowserAtt }[] = [];
    for (const ws of this.ctx.getWebSockets("b")) {
      const a = att(ws);
      if (a && a.k === "b" && !a.closing && this.open(ws)) out.push({ ws, a });
    }
    return out;
  }

  private closeBrowsers(reason: string): void {
    for (const { ws, a } of this.browsers()) {
      setAtt(ws, { ...a, closing: true } satisfies BrowserAtt);
      closeWS(ws, CLOSE_NORMAL, reason);
    }
  }

  private async armAlarm(): Promise<void> {
    let next = Infinity;
    for (const ws of this.ctx.getWebSockets("h")) {
      const a = att(ws);
      if (a && a.k === "h" && !a.authed && this.open(ws)) next = Math.min(next, a.deadline);
    }
    if (next === Infinity) return;
    const current = await this.ctx.storage.getAlarm();
    if (current === null || current > next) await this.ctx.storage.setAlarm(next);
  }

  private userStub(sub: string): DurableObjectStub {
    return this.env.USERS.get(this.env.USERS.idFromName(sub));
  }

  private async forget(): Promise<string | null> {
    const s = await this.load();
    await this.ctx.storage.deleteAll();
    this.stored = null;
    await this.armAlarm(); // deleteAll may also drop a pending alarm
    return s ? s.owner.sub : null;
  }

  // ---- internal HTTP interface (called by the Worker only) ----

  override async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    switch (url.pathname) {
      case "/host-connect":
        return this.hostConnect(request);
      case "/browser-connect":
        return this.browserConnect(request);
      case "/link":
        return this.link(request);
      case "/unlink":
        return this.unlinkFromWeb(request);
      case "/status":
        return this.status(url);
      default:
        return new Response(null, { status: 404 });
    }
  }

  private hostConnect(request: Request): Response {
    const hostID = request.headers.get("X-Host-ID") ?? "";
    const origin = request.headers.get("X-Relay-Origin") ?? "";
    if (!isHostID(hostID) || !origin) return new Response(null, { status: 400 });
    let pending = 0;
    for (const ws of this.ctx.getWebSockets("h")) {
      const a = att(ws);
      if (a && a.k === "h" && !a.authed && this.open(ws)) pending++;
    }
    if (pending >= MAX_PENDING_HOST_SOCKETS) return new Response(null, { status: 429 });

    const pair = new WebSocketPair();
    const [client, server] = [pair[0], pair[1]];
    this.ctx.acceptWebSocket(server, ["h"]);
    const nonce = randomB64u(32);
    const a: PendingHost = { k: "h", authed: false, hostID, origin, nonce, deadline: Date.now() + AUTH_TIMEOUT_MS };
    setAtt(server, a);
    send(server, { t: "challenge", nonce });
    this.ctx.waitUntil(this.armAlarm());
    return new Response(null, { status: 101, webSocket: client });
  }

  private async browserConnect(request: Request): Promise<Response> {
    const hostID = request.headers.get("X-Host-ID") ?? "";
    const sub = request.headers.get("X-Account-Sub") ?? "";
    if (!isHostID(hostID) || !sub) return new Response(null, { status: 400 });
    const s = await this.load();
    if (!s || s.id !== hostID || !safeEqual(s.owner.sub, sub)) return new Response(null, { status: 403 });
    if (this.browsers().length >= MAX_BROWSERS) return new Response(null, { status: 429 });

    const pair = new WebSocketPair();
    const [client, server] = [pair[0], pair[1]];
    const conn = randomB64u(12);
    this.ctx.acceptWebSocket(server, ["b", `c:${conn}`]);
    setAtt(server, { k: "b", conn, sub } satisfies BrowserAtt);
    const host = this.currentHost();
    send(server, { t: "ready", host: { id: s.id, name: s.name, online: host !== null } });
    if (host) send(host.ws, { t: "open", conn });
    return new Response(null, { status: 101, webSocket: client });
  }

  private async link(request: Request): Promise<Response> {
    let body: unknown;
    try {
      body = await request.json();
    } catch {
      return new Response(null, { status: 400 });
    }
    if (!isPlainObject(body) || typeof body.code !== "string" || !isPlainObject(body.account)) {
      return new Response(null, { status: 400 });
    }
    const account = body.account as unknown as Account;
    const host = this.currentHost();
    if (!host || !host.a.link) return json({ error: "host-not-waiting" }, 409);
    const link = host.a.link;
    if (link.attempts >= LINK_ATTEMPTS || link.expires <= Date.now()) {
      return json({ error: "code-expired" }, 403);
    }
    if (!safeEqual(body.code, link.code)) {
      link.attempts++;
      setAtt(host.ws, host.a);
      return json({ error: "wrong-code" }, 403);
    }
    // Right code: the code is spent whatever happens next.
    const a: AuthedHost = { ...host.a };
    delete a.link;
    setAtt(host.ws, a);

    const previous = await this.load();
    const owner: Account = {
      sub: account.sub,
      name: cleanText(account.name, 128),
      email: cleanText(account.email, 254),
    };
    const s: Stored = { id: a.hostID, pub: a.pub, owner, name: a.name, linkedAt: Date.now() };
    await this.ctx.storage.put(STORE_KEY, s);
    this.stored = s;
    if (previous && previous.owner.sub !== owner.sub) {
      this.closeBrowsers("relinked");
      await this.userStub(previous.owner.sub).fetch("https://do/remove", {
        method: "POST",
        body: JSON.stringify({ id: a.hostID }),
      });
    }
    const added = await this.userStub(owner.sub).fetch("https://do/add", {
      method: "POST",
      body: JSON.stringify({ id: a.hostID }),
    });
    if (!added.ok) {
      await this.forget();
      return json({ error: "too-many-hosts" }, 409);
    }
    send(host.ws, { t: "linked", account: owner });
    return json({ host: { id: s.id, name: s.name } });
  }

  private async unlinkFromWeb(request: Request): Promise<Response> {
    const sub = request.headers.get("X-Account-Sub") ?? "";
    const s = await this.load();
    if (!s || !sub || !safeEqual(s.owner.sub, sub)) return new Response(null, { status: 403 });
    await this.forget();
    this.closeBrowsers("unlinked");
    const host = this.currentHost();
    if (host) send(host.ws, { t: "unlinked" });
    return new Response(null, { status: 204 });
  }

  private async status(url: URL): Promise<Response> {
    const sub = url.searchParams.get("sub") ?? "";
    const s = await this.load();
    if (!s || !sub || !safeEqual(s.owner.sub, sub)) return json({ linked: false });
    return json({ linked: true, id: s.id, name: s.name, online: this.currentHost() !== null, linkedAt: s.linkedAt });
  }

  // ---- WebSocket handlers (hibernation API) ----

  override async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    const a = att(ws);
    if (!a) return closeWS(ws, CLOSE_POLICY, "no state");
    if (frameTooBig(message)) return closeWS(ws, CLOSE_TOO_BIG, "frame too big");
    const f = parseFrame(message);
    if (!f) return closeWS(ws, CLOSE_POLICY, "malformed frame");
    if (a.k === "b") return this.fromBrowser(ws, a, f);
    if (!a.authed) return this.authenticate(ws, a, f);
    if (a.replaced) return;
    return this.fromHost(ws, a, f);
  }

  private async authenticate(ws: WebSocket, a: PendingHost, f: Record<string, unknown>): Promise<void> {
    const fail = (why: string) => closeWS(ws, CLOSE_POLICY, why);
    if (f.t !== "auth") return fail("expected auth");
    if (Date.now() > a.deadline) return fail("timeout");
    if (typeof f.pub !== "string" || typeof f.sig !== "string") return fail("bad auth");
    const pub = unb64u(f.pub);
    const sig = unb64u(f.sig);
    if (!pub || pub.length !== 65 || pub[0] !== 0x04 || !sig || sig.length !== 64) return fail("bad auth");
    if ((await hostIDFromPub(pub)) !== a.hostID) return fail("host ID does not match key");
    let key: CryptoKey;
    try {
      key = await crypto.subtle.importKey("raw", pub, { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
    } catch {
      return fail("bad key");
    }
    const msg = enc.encode(`hearth host auth\n${a.origin}\n${a.hostID}\n${a.nonce}`);
    if (!(await crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key, sig, msg))) {
      return fail("bad signature");
    }
    const s = await this.load();
    if (s && (s.id !== a.hostID || s.pub !== b64u(pub))) return fail("key mismatch");
    if (ws.readyState !== WebSocket.OPEN) return;

    // A second host socket replaces the first.
    for (const other of this.ctx.getWebSockets("h")) {
      if (other === ws) continue;
      const o = att(other);
      if (o && o.k === "h" && o.authed && !o.replaced) {
        setAtt(other, { ...o, replaced: true } satisfies AuthedHost);
        closeWS(other, CLOSE_NORMAL, "replaced");
      }
    }

    const name = cleanText(f.name, 64) || "Mac";
    const version = cleanText(f.version, 32);
    const authed: AuthedHost = { k: "h", authed: true, hostID: a.hostID, pub: b64u(pub), name, version };
    setAtt(ws, authed);
    if (s && s.name !== name) {
      s.name = name;
      await this.ctx.storage.put(STORE_KEY, s);
    }
    if (s) {
      send(ws, { t: "ready", linked: true, account: s.owner });
      for (const b of this.browsers()) {
        send(b.ws, { t: "host", online: true });
        send(ws, { t: "open", conn: b.a.conn });
      }
    } else {
      send(ws, { t: "ready", linked: false });
    }
  }

  private async fromHost(ws: WebSocket, a: AuthedHost, f: Record<string, unknown>): Promise<void> {
    switch (f.t) {
      case "msg": {
        if (typeof f.conn !== "string" || f.conn.length > 64 || !isPlainObject(f.d)) {
          return closeWS(ws, CLOSE_POLICY, "malformed frame");
        }
        const target = this.ctx.getWebSockets(`c:${f.conn}`)[0];
        if (!target) return;
        const ta = att(target);
        if (!ta || ta.k !== "b" || ta.closing || !this.open(target)) return;
        send(target, `{"t":"msg","d":${JSON.stringify(f.d)}}`);
        return;
      }
      case "close": {
        if (typeof f.conn !== "string" || f.conn.length > 64) return closeWS(ws, CLOSE_POLICY, "malformed frame");
        const target = this.ctx.getWebSockets(`c:${f.conn}`)[0];
        if (!target) return;
        const ta = att(target);
        if (!ta || ta.k !== "b") return;
        setAtt(target, { ...ta, closing: true } satisfies BrowserAtt);
        closeWS(target, CLOSE_NORMAL, "closed by host");
        return;
      }
      case "link-open": {
        const link: LinkState = { code: linkCode(), expires: Date.now() + this.linkTTL(), attempts: 0 };
        setAtt(ws, { ...a, link } satisfies AuthedHost);
        send(ws, { t: "link-code", code: link.code, expires: link.expires });
        return;
      }
      case "unlink": {
        const oldSub = await this.forget();
        this.closeBrowsers("unlinked");
        if (oldSub) {
          await this.userStub(oldSub).fetch("https://do/remove", {
            method: "POST",
            body: JSON.stringify({ id: a.hostID }),
          });
        }
        send(ws, { t: "ready", linked: false });
        return;
      }
      default:
        return closeWS(ws, CLOSE_POLICY, "malformed frame");
    }
  }

  private linkTTL(): number {
    const v = Number(this.env.LINK_CODE_TTL);
    const s = Number.isFinite(v) && v > 0 ? Math.min(600, Math.max(2, Math.floor(v))) : 600;
    return s * 1000;
  }

  private fromBrowser(ws: WebSocket, a: BrowserAtt, f: Record<string, unknown>): void {
    if (f.t !== "msg" || !isPlainObject(f.d)) return closeWS(ws, CLOSE_POLICY, "malformed frame");
    if (a.closing) return;
    const host = this.currentHost();
    if (!host) return send(ws, { t: "host", online: false });
    send(host.ws, `{"t":"msg","conn":${JSON.stringify(a.conn)},"d":${JSON.stringify(f.d)}}`);
  }

  override async webSocketClose(ws: WebSocket, code: number, reason: string): Promise<void> {
    // Complete the closing handshake (harmless if the runtime already did).
    closeWS(ws, code === 1005 || code === 1006 || code === 1015 ? CLOSE_NORMAL : code, reason.slice(0, 120));
    this.cleanup(ws);
  }

  override async webSocketError(ws: WebSocket): Promise<void> {
    this.cleanup(ws);
  }

  private cleanup(ws: WebSocket): void {
    const a = att(ws);
    if (!a) return;
    if (a.k === "b") {
      if (a.closing) return;
      setAtt(ws, { ...a, closing: true } satisfies BrowserAtt);
      const host = this.currentHost();
      if (host) send(host.ws, { t: "close", conn: a.conn });
      return;
    }
    if (a.authed && !a.replaced) {
      setAtt(ws, { ...a, replaced: true } satisfies AuthedHost);
      if (this.currentHost() === null) {
        for (const b of this.browsers()) send(b.ws, { t: "host", online: false });
      }
    }
  }

  override async alarm(): Promise<void> {
    const now = Date.now();
    for (const ws of this.ctx.getWebSockets("h")) {
      const a = att(ws);
      if (a && a.k === "h" && !a.authed && a.deadline <= now) closeWS(ws, CLOSE_POLICY, "timeout");
    }
    await this.armAlarm();
  }
}
