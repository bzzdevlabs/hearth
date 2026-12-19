// Hearth relay: the Worker. Serves /auth/* and /api/* (static files are served by the assets
// binding without invoking the Worker; see wrangler.jsonc).

import {
  ConfigError,
  Ctx,
  Env,
  clearCookie,
  makeSession,
  openTransient,
  readSession,
  requestContext,
  safeReturn,
  sealTransient,
} from "./session";
import { OidcError, discovery, exchangeCode, pkceChallenge, verifyIdToken } from "./oidc";
import { Account, cleanText, isHostID, isPlainObject, randomB64u, safeEqual } from "./util";

export { HostDO } from "./host_do";
export { UserDO } from "./user_do";

const CSP =
  "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; " +
  "connect-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'";

const SECURITY_HEADERS: Record<string, string> = {
  "Strict-Transport-Security": "max-age=31536000; includeSubDomains",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
  "Cross-Origin-Opener-Policy": "same-origin",
  "X-Frame-Options": "DENY",
  "Cache-Control": "no-store",
  "Content-Security-Policy": CSP,
};

const MAX_BODY = 4096;
const CODE_RE = /^[A-HJ-NP-Z2-9]{8}$/;

function withHeaders(res: Response): Response {
  const headers = new Headers(res.headers);
  for (const [k, v] of Object.entries(SECURITY_HEADERS)) headers.set(k, v);
  if (res.status === 101) return new Response(null, { status: 101, webSocket: res.webSocket, headers });
  return new Response(res.body, { status: res.status, statusText: res.statusText, headers });
}

function json(body: unknown, status = 200, extra?: HeadersInit): Response {
  const headers = new Headers(extra);
  headers.set("Content-Type", "application/json; charset=utf-8");
  return new Response(JSON.stringify(body), { status, headers });
}

function text(body: string, status: number, extra?: HeadersInit): Response {
  const headers = new Headers(extra);
  headers.set("Content-Type", "text/plain; charset=utf-8");
  return new Response(body, { status, headers });
}

function empty(status: number, extra?: HeadersInit): Response {
  return new Response(null, { status, headers: extra });
}

function isUpgrade(request: Request): boolean {
  return (request.headers.get("Upgrade") ?? "").toLowerCase() === "websocket";
}

/** The single `host` query value, validated before any Durable Object is touched. */
function hostParam(url: URL): string | null {
  const all = url.searchParams.getAll("host");
  return all.length === 1 && isHostID(all[0]) ? all[0]! : null;
}

/** CSRF rules for POST: same Origin, application/json, X-Hearth: 1. */
function postAllowed(request: Request, ctx: Ctx): boolean {
  if (request.headers.get("Origin") !== ctx.origin) return false;
  if (request.headers.get("X-Hearth") !== "1") return false;
  const ct = (request.headers.get("Content-Type") ?? "").split(";")[0]!.trim().toLowerCase();
  return ct === "application/json";
}

async function readJSON(request: Request): Promise<Record<string, unknown> | null> {
  const len = Number(request.headers.get("Content-Length") ?? "0");
  if (len > MAX_BODY) return null;
  const reader = request.body?.getReader();
  if (!reader) return null;
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > MAX_BODY) {
      await reader.cancel();
      return null;
    }
    chunks.push(value);
  }
  const buf = new Uint8Array(total);
  let o = 0;
  for (const c of chunks) {
    buf.set(c, o);
    o += c.byteLength;
  }
  try {
    const v: unknown = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(buf));
    return isPlainObject(v) ? v : null;
  } catch {
    return null;
  }
}

function hostStub(env: Env, hostID: string): DurableObjectStub {
  return env.HOSTS.get(env.HOSTS.idFromName(hostID));
}

function userStub(env: Env, sub: string): DurableObjectStub {
  return env.USERS.get(env.USERS.idFromName(sub));
}

// ---- auth routes ----

async function login(request: Request, url: URL, ctx: Ctx, env: Env): Promise<Response> {
  const doc = await discovery(env);
  const state = randomB64u(32);
  const nonce = randomB64u(32);
  const verifier = randomB64u(32);
  const ret = safeReturn(url.searchParams.get("return"), ctx.origin);
  const cookie = await sealTransient(ctx, env, { state, nonce, verifier, ret });
  const auth = new URL(doc.authorization_endpoint);
  auth.searchParams.set("response_type", "code");
  auth.searchParams.set("client_id", env.OIDC_CLIENT_ID);
  auth.searchParams.set("redirect_uri", `${ctx.origin}/auth/callback`);
  auth.searchParams.set("scope", "openid profile email");
  auth.searchParams.set("state", state);
  auth.searchParams.set("nonce", nonce);
  auth.searchParams.set("code_challenge", await pkceChallenge(verifier));
  auth.searchParams.set("code_challenge_method", "S256");
  return empty(302, { Location: auth.toString(), "Set-Cookie": cookie });
}

async function callback(request: Request, url: URL, ctx: Ctx, env: Env): Promise<Response> {
  const fail = (why: string) => {
    console.warn(`sign-in refused: ${why}`);
    return text("Sign-in failed. Go back and try again.\n", 400, {
      "Set-Cookie": clearCookie(ctx, ctx.transientCookie),
    });
  };
  const t = await openTransient(request, ctx, env);
  if (!t) return fail("no or invalid transient cookie");
  const p = url.searchParams;
  if (p.has("error")) return fail("provider returned an error");
  const code = p.get("code");
  const state = p.get("state");
  if (!code || !state || code.length > 2048 || p.getAll("code").length !== 1 || p.getAll("state").length !== 1) {
    return fail("missing code or state");
  }
  // state: a CSRF check; its value is not secret from the person but is compared in constant time.
  if (!safeEqual(state, t.state)) return fail("state mismatch");
  let doc;
  try {
    doc = await discovery(env);
    const iss = p.getAll("iss");
    if (iss.length > 1 || (iss.length === 1 && iss[0] !== doc.issuer)) return fail("iss mismatch");
    const idToken = await exchangeCode(env, doc, code, `${ctx.origin}/auth/callback`, t.verifier);
    const claims = await verifyIdToken(env, doc, idToken, t.nonce);
    const account: Account = {
      sub: claims.sub,
      name: cleanText(claims.name, 128),
      email: cleanText(claims.email, 254),
    };
    const headers = new Headers({ Location: `${ctx.origin}${t.ret}` });
    headers.append("Set-Cookie", clearCookie(ctx, ctx.transientCookie));
    headers.append("Set-Cookie", await makeSession(ctx, env, account));
    return new Response(null, { status: 302, headers });
  } catch (e) {
    if (e instanceof OidcError) return fail(e.message);
    throw e;
  }
}

// ---- API routes ----

async function me(account: Account, env: Env): Promise<Response> {
  const list = (await (await userStub(env, account.sub).fetch("https://do/list")).json()) as { hosts: string[] };
  const hosts = await Promise.all(
    list.hosts.map(async (id) => {
      const r = await hostStub(env, id).fetch(`https://do/status?sub=${encodeURIComponent(account.sub)}`);
      const s = (await r.json()) as { linked: boolean; name?: string; online?: boolean; linkedAt?: number };
      return s.linked ? { id, name: s.name, online: s.online, linkedAt: s.linkedAt } : { id, stale: true };
    }),
  );
  for (const h of hosts) {
    if ("stale" in h) {
      await userStub(env, account.sub).fetch("https://do/remove", {
        method: "POST",
        body: JSON.stringify({ id: h.id }),
      });
    }
  }
  return json({
    account: { sub: account.sub, name: account.name, email: account.email },
    hosts: hosts.filter((h) => !("stale" in h)),
  });
}

async function link(request: Request, account: Account, env: Env): Promise<Response> {
  const body = await readJSON(request);
  if (!body || !isHostID(body.host) || typeof body.code !== "string" || body.code.length > 32) {
    return json({ error: "bad-request" }, 400);
  }
  const raw = body.code.toUpperCase().replace(/[\s-]/g, "");
  if (!CODE_RE.test(raw)) return json({ error: "wrong-code" }, 403);
  const code = `${raw.slice(0, 4)}-${raw.slice(4)}`;
  const r = await hostStub(env, body.host).fetch("https://do/link", {
    method: "POST",
    body: JSON.stringify({ code, account }),
  });
  if (r.status === 200) return json(await r.json(), 200);
  if (r.status === 403 || r.status === 409) return json(await r.json(), r.status);
  return json({ error: "failed" }, 500);
}

async function unlink(request: Request, account: Account, env: Env): Promise<Response> {
  const body = await readJSON(request);
  if (!body || !isHostID(body.host)) return json({ error: "bad-request" }, 400);
  const r1 = await hostStub(env, body.host).fetch("https://do/unlink", {
    method: "POST",
    headers: { "X-Account-Sub": account.sub },
  });
  const r2 = await userStub(env, account.sub).fetch("https://do/remove", {
    method: "POST",
    body: JSON.stringify({ id: body.host }),
  });
  return r1.status === 204 || r2.status === 204 ? empty(204) : json({ error: "not-owner" }, 403);
}

async function route(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url);
  const ctx = requestContext(request, env);
  if (!ctx) return text("Misdirected request\n", 421);
  const path = url.pathname;
  const method = request.method;

  if (path === "/auth/login") return method === "GET" ? login(request, url, ctx, env) : empty(405);
  if (path === "/auth/callback") return method === "GET" ? callback(request, url, ctx, env) : empty(405);

  if (method === "POST") {
    if (path !== "/auth/logout" && path !== "/api/link" && path !== "/api/unlink") return empty(404);
    if (!postAllowed(request, ctx)) return json({ error: "forbidden" }, 403);
    if (path === "/auth/logout") return empty(204, { "Set-Cookie": clearCookie(ctx, ctx.sessionCookie) });
    const account = await readSession(request, ctx, env);
    if (!account) return json({ error: "unauthorized" }, 401);
    return path === "/api/link" ? link(request, account, env) : unlink(request, account, env);
  }
  if (method !== "GET") return empty(405);

  if (path === "/api/me") {
    const account = await readSession(request, ctx, env);
    return account ? me(account, env) : json({ error: "unauthorized" }, 401);
  }
  if (path === "/api/host/connect") {
    const host = hostParam(url);
    if (!host) return json({ error: "bad-host" }, 400);
    if (!isUpgrade(request)) return text("Expected a WebSocket upgrade\n", 426);
    return hostStub(env, host).fetch("https://do/host-connect", {
      headers: { Upgrade: "websocket", "X-Host-ID": host, "X-Relay-Origin": ctx.origin },
    });
  }
  if (path === "/api/connect") {
    if (request.headers.get("Origin") !== ctx.origin) return json({ error: "forbidden" }, 403);
    const account = await readSession(request, ctx, env);
    if (!account) return json({ error: "unauthorized" }, 401);
    const host = hostParam(url);
    if (!host) return json({ error: "bad-host" }, 400);
    if (!isUpgrade(request)) return text("Expected a WebSocket upgrade\n", 426);
    return hostStub(env, host).fetch("https://do/browser-connect", {
      headers: { Upgrade: "websocket", "X-Host-ID": host, "X-Account-Sub": account.sub },
    });
  }
  if (path === "/auth/logout" || path === "/api/link" || path === "/api/unlink") return empty(405);
  return empty(404);
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    try {
      return withHeaders(await route(request, env));
    } catch (e) {
      if (e instanceof ConfigError) console.error(`configuration: ${e.message}`);
      else if (e instanceof OidcError) {
        console.warn(`identity provider: ${e.message}`);
        return withHeaders(text("The identity provider is unavailable.\n", 502));
      } else console.error(`internal error: ${e instanceof Error ? e.name : "unknown"}`);
      return withHeaders(text("Internal error\n", 500));
    }
  },
} satisfies ExportedHandler<Env>;
