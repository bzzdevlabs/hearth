// OpenID Connect relying party: discovery, JWKS, ID-token verification (RS256 and ES256 only).

import { Env } from "./session";
import { b64u, dec, enc, isPlainObject, safeEqual, sha256, unb64u } from "./util";

const DISCOVERY_TTL_MS = 60 * 60 * 1000;
const JWKS_TTL_MS = 60 * 60 * 1000;
const JWKS_MIN_REFETCH_MS = 30 * 1000;
const MAX_DOC = 256 * 1024;
const CLOCK_SKEW_S = 120;
const WAKE_WAIT_MS = 90 * 1000;

export class OidcError extends Error {}

export interface Discovery {
  issuer: string;
  authorization_endpoint: string;
  token_endpoint: string;
  jwks_uri: string;
}

let discoveryCache: { issuer: string; doc: Discovery; at: number } | null = null;

interface JwksEntry {
  kid?: string;
  alg: "RS256" | "ES256";
  key: CryptoKey;
}
let jwksCache: { uri: string; keys: JwksEntry[]; at: number } | null = null;

function isLocal(u: URL): boolean {
  return u.hostname === "localhost" || u.hostname === "127.0.0.1" || u.hostname === "[::1]";
}

/** Endpoints must be https, or http only when the issuer itself is a plain-HTTP localhost (tests). */
function checkEndpoint(value: unknown, issuer: URL): string {
  if (typeof value !== "string") throw new OidcError("discovery: missing endpoint");
  const u = new URL(value);
  if (u.protocol === "https:") return value;
  if (u.protocol === "http:" && issuer.protocol === "http:" && isLocal(issuer) && isLocal(u)) return value;
  throw new OidcError("discovery: endpoint is not https");
}

async function fetchJSON(url: string, init?: RequestInit, timeoutMs = 10_000): Promise<unknown> {
  const res = await fetch(url, { ...init, redirect: "manual", signal: AbortSignal.timeout(timeoutMs) });
  const text = await res.text();
  if (text.length > MAX_DOC) throw new OidcError(`response too large from ${new URL(url).pathname}`);
  if (!res.ok) throw new OidcError(`HTTP ${res.status} from ${new URL(url).pathname}`);
  try {
    return JSON.parse(text);
  } catch {
    throw new OidcError("invalid JSON");
  }
}

/**
 * The discovery document, waiting for a provider that is starting up: on a host that sleeps when
 * idle the first request can take about a minute, or be answered by a placeholder page meanwhile.
 * The time spent waiting is not CPU time.
 */
async function fetchDiscovery(url: string): Promise<unknown> {
  const deadline = Date.now() + WAKE_WAIT_MS;
  for (;;) {
    try {
      return await fetchJSON(url, undefined, 25_000);
    } catch (e) {
      if (Date.now() + 3_000 >= deadline) {
        throw e instanceof OidcError ? e : new OidcError("no answer from the identity provider");
      }
      await new Promise((resolve) => setTimeout(resolve, 3_000));
    }
  }
}

export function issuerOf(env: Env): string {
  if (!env.OIDC_ISSUER || !env.OIDC_CLIENT_ID) throw new OidcError("OIDC_ISSUER and OIDC_CLIENT_ID must be set");
  return env.OIDC_ISSUER;
}

export async function discovery(env: Env): Promise<Discovery> {
  const issuer = issuerOf(env);
  const now = Date.now();
  if (discoveryCache && discoveryCache.issuer === issuer && now - discoveryCache.at < DISCOVERY_TTL_MS) {
    return discoveryCache.doc;
  }
  const issuerURL = new URL(issuer);
  if (!(issuerURL.protocol === "https:" || (issuerURL.protocol === "http:" && isLocal(issuerURL)))) {
    throw new OidcError("OIDC_ISSUER must be https");
  }
  const v = await fetchDiscovery(`${issuer.replace(/\/+$/, "")}/.well-known/openid-configuration`);
  if (!isPlainObject(v)) throw new OidcError("discovery: not an object");
  if (v.issuer !== issuer) throw new OidcError("discovery: issuer mismatch");
  const doc: Discovery = {
    issuer,
    authorization_endpoint: checkEndpoint(v.authorization_endpoint, issuerURL),
    token_endpoint: checkEndpoint(v.token_endpoint, issuerURL),
    jwks_uri: checkEndpoint(v.jwks_uri, issuerURL),
  };
  discoveryCache = { issuer, doc, at: now };
  return doc;
}

async function importJwk(jwk: Record<string, unknown>): Promise<JwksEntry | null> {
  if (jwk.use !== undefined && jwk.use !== "sig") return null;
  const kid = typeof jwk.kid === "string" ? jwk.kid : undefined;
  try {
    if (jwk.kty === "RSA" && (jwk.alg === undefined || jwk.alg === "RS256")) {
      if (typeof jwk.n !== "string" || typeof jwk.e !== "string") return null;
      const n = unb64u(jwk.n);
      if (!n || n.length < 256) return null; // at least 2048-bit modulus
      const key = await crypto.subtle.importKey(
        "jwk",
        { kty: "RSA", n: jwk.n, e: jwk.e, ext: true },
        { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
        false,
        ["verify"],
      );
      return { kid, alg: "RS256", key };
    }
    if (jwk.kty === "EC" && jwk.crv === "P-256" && (jwk.alg === undefined || jwk.alg === "ES256")) {
      if (typeof jwk.x !== "string" || typeof jwk.y !== "string") return null;
      const key = await crypto.subtle.importKey(
        "jwk",
        { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y, ext: true },
        { name: "ECDSA", namedCurve: "P-256" },
        false,
        ["verify"],
      );
      return { kid, alg: "ES256", key };
    }
  } catch {
    return null;
  }
  return null;
}

async function loadJwks(uri: string, force: boolean): Promise<JwksEntry[]> {
  const now = Date.now();
  if (jwksCache && jwksCache.uri === uri) {
    const age = now - jwksCache.at;
    if (!force && age < JWKS_TTL_MS) return jwksCache.keys;
    if (force && age < JWKS_MIN_REFETCH_MS) return jwksCache.keys;
  }
  const v = await fetchJSON(uri);
  if (!isPlainObject(v) || !Array.isArray(v.keys)) throw new OidcError("jwks: no keys");
  const keys: JwksEntry[] = [];
  for (const k of v.keys.slice(0, 32)) {
    if (!isPlainObject(k)) continue;
    const e = await importJwk(k);
    if (e) keys.push(e);
  }
  jwksCache = { uri, keys, at: now };
  return keys;
}

function pick(keys: JwksEntry[], alg: string, kid: string | undefined): JwksEntry[] {
  return keys.filter((k) => k.alg === alg && (kid === undefined || k.kid === kid));
}

export interface IdClaims {
  sub: string;
  name: string;
  email: string;
}

function jsonPart(part: string): Record<string, unknown> {
  const raw = unb64u(part);
  if (!raw) throw new OidcError("id token: bad encoding");
  let v: unknown;
  try {
    v = JSON.parse(dec.decode(raw));
  } catch {
    throw new OidcError("id token: bad JSON");
  }
  if (!isPlainObject(v)) throw new OidcError("id token: not an object");
  return v;
}

export async function verifyIdToken(env: Env, doc: Discovery, token: string, nonce: string): Promise<IdClaims> {
  if (typeof token !== "string" || token.length > 16384) throw new OidcError("id token: missing or too long");
  const parts = token.split(".");
  if (parts.length !== 3) throw new OidcError("id token: not a JWS");
  const [h, p, s] = parts as [string, string, string];
  const header = jsonPart(h);
  const alg = header.alg;
  if (alg !== "RS256" && alg !== "ES256") throw new OidcError("id token: algorithm not allowed");
  if (header.crit !== undefined) throw new OidcError("id token: crit not supported");
  const kid = typeof header.kid === "string" ? header.kid : undefined;
  const sig = unb64u(s);
  if (!sig) throw new OidcError("id token: bad signature encoding");
  if (alg === "ES256" && sig.length !== 64) throw new OidcError("id token: bad signature length");
  const signed = enc.encode(`${h}.${p}`);

  let candidates = pick(await loadJwks(doc.jwks_uri, false), alg, kid);
  if (candidates.length === 0) candidates = pick(await loadJwks(doc.jwks_uri, true), alg, kid);
  if (candidates.length === 0) throw new OidcError("id token: no matching key");
  let ok = false;
  for (const c of candidates.slice(0, 4)) {
    const params = alg === "RS256" ? { name: "RSASSA-PKCS1-v1_5" } : { name: "ECDSA", hash: "SHA-256" };
    if (await crypto.subtle.verify(params, c.key, sig, signed)) {
      ok = true;
      break;
    }
  }
  if (!ok) throw new OidcError("id token: bad signature");

  const c = jsonPart(p);
  const now = Math.floor(Date.now() / 1000);
  if (c.iss !== doc.issuer) throw new OidcError("id token: iss");
  const aud = c.aud;
  const clientID = env.OIDC_CLIENT_ID;
  const audOK =
    typeof aud === "string"
      ? aud === clientID
      : Array.isArray(aud) && aud.length > 0 && aud.every((a) => typeof a === "string") && aud.includes(clientID);
  if (!audOK) throw new OidcError("id token: aud");
  if (Array.isArray(aud) && aud.length > 1 && c.azp !== clientID) throw new OidcError("id token: azp");
  if (c.azp !== undefined && c.azp !== clientID) throw new OidcError("id token: azp");
  if (typeof c.exp !== "number" || !(c.exp > now - CLOCK_SKEW_S)) throw new OidcError("id token: expired");
  if (typeof c.iat !== "number" || c.iat > now + CLOCK_SKEW_S || c.iat < now - 3600) {
    throw new OidcError("id token: iat");
  }
  if (typeof c.nonce !== "string" || !safeEqual(c.nonce, nonce)) throw new OidcError("id token: nonce");
  if (typeof c.sub !== "string" || c.sub.length === 0 || c.sub.length > 255) throw new OidcError("id token: sub");

  let name = typeof c.name === "string" ? c.name : "";
  if (!name && typeof c.preferred_username === "string") name = c.preferred_username;
  if (!name) name = [c.given_name, c.family_name].filter((x) => typeof x === "string").join(" ");
  const email = typeof c.email === "string" ? c.email : "";
  return { sub: c.sub, name, email };
}

export async function pkceChallenge(verifier: string): Promise<string> {
  return b64u(await sha256(verifier));
}

/** Exchanges the authorization code. client_secret_basic when a secret is configured, else a public client. */
export async function exchangeCode(
  env: Env,
  doc: Discovery,
  code: string,
  redirectURI: string,
  verifier: string,
): Promise<string> {
  const body = new URLSearchParams({
    grant_type: "authorization_code",
    code,
    redirect_uri: redirectURI,
    code_verifier: verifier,
  });
  const headers: Record<string, string> = {
    "Content-Type": "application/x-www-form-urlencoded",
    Accept: "application/json",
  };
  if (env.OIDC_CLIENT_SECRET) {
    // RFC 6749 2.3.1: form-urlencode both parts before base64.
    const id = encodeURIComponent(env.OIDC_CLIENT_ID);
    const secret = encodeURIComponent(env.OIDC_CLIENT_SECRET);
    headers.Authorization = `Basic ${btoa(`${id}:${secret}`)}`;
  } else {
    body.set("client_id", env.OIDC_CLIENT_ID);
  }
  const v = await fetchJSON(doc.token_endpoint, { method: "POST", headers, body });
  if (!isPlainObject(v) || typeof v.id_token !== "string") throw new OidcError("token: no id_token");
  return v.id_token;
}
