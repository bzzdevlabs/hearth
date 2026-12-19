// Session cookie (spec section 4), the encrypted transient cookie of the OIDC flow, and the request
// context shared by the routes.

import { Account, b64u, cleanText, dec, enc, isPlainObject, unb64u } from "./util";

export interface Env {
  HOSTS: DurableObjectNamespace;
  USERS: DurableObjectNamespace;
  OIDC_ISSUER: string;
  OIDC_CLIENT_ID: string;
  OIDC_CLIENT_SECRET?: string;
  SESSION_SECRET: string;
  /** Optional: the relay's public origin (https://host). Requests for any other origin are refused. */
  RELAY_ORIGIN?: string;
  /** Optional: link-code lifetime in seconds, clamped to 2–600 (default 600). For tests. */
  LINK_CODE_TTL?: string;
}

export const SESSION_TTL_S = 12 * 60 * 60;
export const TRANSIENT_TTL_S = 10 * 60;

export class ConfigError extends Error {}

export interface Ctx {
  origin: string; // the relay's origin, no trailing slash
  secure: boolean; // https
  sessionCookie: string;
  transientCookie: string;
}

const LOCAL_HOSTS = new Set(["localhost", "127.0.0.1", "[::1]"]);

/** Works out the relay's own origin; refuses plain HTTP anywhere but on localhost. */
export function requestContext(request: Request, env: Env): Ctx | null {
  const url = new URL(request.url);
  const origin = url.origin;
  if (env.RELAY_ORIGIN && env.RELAY_ORIGIN.replace(/\/+$/, "") !== origin) return null;
  const secure = url.protocol === "https:";
  if (!secure && !(url.protocol === "http:" && LOCAL_HOSTS.has(url.hostname))) return null;
  return {
    origin,
    secure,
    sessionCookie: secure ? "__Host-hearth_session" : "hearth_session",
    transientCookie: secure ? "__Host-hearth_oidc" : "hearth_oidc",
  };
}

// ---- keys (imported once per isolate) ----

let keyCache: { secret: string; hmac: CryptoKey; aes: CryptoKey } | null = null;

async function keys(env: Env): Promise<{ hmac: CryptoKey; aes: CryptoKey }> {
  const secret = env.SESSION_SECRET;
  if (keyCache && keyCache.secret === secret) return keyCache;
  const raw = typeof secret === "string" ? unb64u(secret.trim()) : null;
  if (!raw || raw.length < 32) throw new ConfigError("SESSION_SECRET must be at least 32 bytes, base64url");
  const hmac = await crypto.subtle.importKey("raw", raw, { name: "HMAC", hash: "SHA-256" }, false, [
    "sign",
    "verify",
  ]);
  const ikm = await crypto.subtle.importKey("raw", raw, "HKDF", false, ["deriveKey"]);
  const aes = await crypto.subtle.deriveKey(
    { name: "HKDF", hash: "SHA-256", salt: enc.encode("hearth-v1"), info: enc.encode("relay oidc transient cookie") },
    ikm,
    { name: "AES-GCM", length: 256 },
    false,
    ["encrypt", "decrypt"],
  );
  keyCache = { secret, hmac, aes };
  return keyCache;
}

// ---- cookies ----

export function readCookie(request: Request, name: string): string | null {
  const header = request.headers.get("Cookie");
  if (!header || header.length > 8192) return null;
  let found: string | null = null;
  for (const part of header.split(";")) {
    const i = part.indexOf("=");
    if (i < 0) continue;
    if (part.slice(0, i).trim() === name) {
      if (found !== null) return null; // duplicated cookie name: ambiguous, refuse
      found = part.slice(i + 1).trim();
    }
  }
  return found;
}

function cookieHeader(ctx: Ctx, name: string, value: string, maxAge: number): string {
  // Spec section 4: HttpOnly; Secure; SameSite=Lax; Path=/.
  return `${name}=${value}; Max-Age=${maxAge}; Path=/; HttpOnly; Secure; SameSite=Lax`;
}

export function clearCookie(ctx: Ctx, name: string): string {
  return cookieHeader(ctx, name, "", 0);
}

// ---- session cookie: b64u(json{sub,name,email,exp}) "." b64u(HMAC(SESSION_SECRET, payload)) ----

export async function makeSession(ctx: Ctx, env: Env, account: Account): Promise<string> {
  const { hmac } = await keys(env);
  const exp = Math.floor(Date.now() / 1000) + SESSION_TTL_S;
  const payload = b64u(enc.encode(JSON.stringify({ sub: account.sub, name: account.name, email: account.email, exp })));
  const mac = b64u(await crypto.subtle.sign("HMAC", hmac, enc.encode(payload)));
  return cookieHeader(ctx, ctx.sessionCookie, `${payload}.${mac}`, SESSION_TTL_S);
}

export async function readSession(request: Request, ctx: Ctx, env: Env): Promise<Account | null> {
  const value = readCookie(request, ctx.sessionCookie);
  if (!value || value.length > 2048) return null;
  const parts = value.split(".");
  if (parts.length !== 2) return null;
  const [payload, macText] = parts as [string, string];
  const mac = unb64u(macText);
  if (!mac || mac.length !== 32) return null;
  const { hmac } = await keys(env);
  // subtle.verify compares in constant time.
  if (!(await crypto.subtle.verify("HMAC", hmac, mac, enc.encode(payload)))) return null;
  const raw = unb64u(payload);
  if (!raw) return null;
  let v: unknown;
  try {
    v = JSON.parse(dec.decode(raw));
  } catch {
    return null;
  }
  if (!isPlainObject(v)) return null;
  const now = Math.floor(Date.now() / 1000);
  if (typeof v.exp !== "number" || !(v.exp > now) || v.exp > now + SESSION_TTL_S + 300) return null;
  if (typeof v.sub !== "string" || v.sub.length === 0 || v.sub.length > 255) return null;
  return { sub: v.sub, name: cleanText(v.name, 128), email: cleanText(v.email, 254) };
}

// ---- transient OIDC cookie: AES-256-GCM, key from HKDF(SESSION_SECRET) ----

export interface Transient {
  state: string;
  nonce: string;
  verifier: string;
  ret: string;
  exp: number;
}

export async function sealTransient(ctx: Ctx, env: Env, t: Omit<Transient, "exp">): Promise<string> {
  const { aes } = await keys(env);
  const iv = new Uint8Array(12);
  crypto.getRandomValues(iv);
  const body: Transient = { ...t, exp: Math.floor(Date.now() / 1000) + TRANSIENT_TTL_S };
  const ct = new Uint8Array(
    await crypto.subtle.encrypt(
      { name: "AES-GCM", iv, additionalData: enc.encode(ctx.transientCookie) },
      aes,
      enc.encode(JSON.stringify(body)),
    ),
  );
  const out = new Uint8Array(12 + ct.length);
  out.set(iv);
  out.set(ct, 12);
  return cookieHeader(ctx, ctx.transientCookie, b64u(out), TRANSIENT_TTL_S);
}

export async function openTransient(request: Request, ctx: Ctx, env: Env): Promise<Transient | null> {
  const value = readCookie(request, ctx.transientCookie);
  if (!value || value.length > 2048) return null;
  const raw = unb64u(value);
  if (!raw || raw.length < 12 + 16) return null;
  const { aes } = await keys(env);
  let plain: ArrayBuffer;
  try {
    plain = await crypto.subtle.decrypt(
      { name: "AES-GCM", iv: raw.subarray(0, 12), additionalData: enc.encode(ctx.transientCookie) },
      aes,
      raw.subarray(12),
    );
  } catch {
    return null;
  }
  let v: unknown;
  try {
    v = JSON.parse(dec.decode(plain));
  } catch {
    return null;
  }
  if (!isPlainObject(v)) return null;
  const { state, nonce, verifier, ret, exp } = v;
  if (
    typeof state !== "string" ||
    typeof nonce !== "string" ||
    typeof verifier !== "string" ||
    typeof ret !== "string" ||
    typeof exp !== "number"
  )
    return null;
  if (exp <= Math.floor(Date.now() / 1000)) return null;
  return { state, nonce, verifier, ret, exp };
}

/**
 * Open-redirect-safe return path: must start with exactly one "/", contain no backslash or control
 * character, and resolve to the relay's own origin.
 */
export function safeReturn(value: string | null, origin: string): string {
  if (value === null || value === "") return "/";
  if (value.length > 1024) return "/";
  if (!value.startsWith("/") || value.startsWith("//")) return "/";
  // eslint-disable-next-line no-control-regex
  if (/[\\\u0000-\u001f\u007f\s]/.test(value)) return "/";
  try {
    const u = new URL(value, origin);
    if (u.origin !== origin) return "/";
    return u.pathname + u.search + u.hash;
  } catch {
    return "/";
  }
}
