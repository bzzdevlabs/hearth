#!/usr/bin/env node
// A minimal OpenID Connect provider for local tests. Never use it for anything else.
//
//   node relay/test/mock-oidc.mjs --port 8798 --client hearth-test --user alice [--secret s3cret]
//
// It auto-approves every authorization request as the configured test user. Endpoints:
//   /.well-known/openid-configuration, /authorize, /token, /jwks
// Test controls (plain HTTP GET, localhost only):
//   /_test/user?name=bob          switch the auto-approved user
//   /_test/tamper?what=<x>        tamper with the NEXT ID token: nonce | aud | aud-array | sig | iss |
//                                 alg-none | alg-hs256 | expired | es256 | no-kid | unknown-kid
//
// As a library: `import { startMockOIDC } from "./mock-oidc.mjs"` → { url, close(), setUser(), tamper() }.

import http from "node:http";
import { createHash, generateKeyPairSync, randomBytes, sign as nodeSign, createHmac } from "node:crypto";
import { fileURLToPath } from "node:url";

const b64u = (buf) => Buffer.from(buf).toString("base64url");

export function startMockOIDC({ port = 8798, host = "127.0.0.1", client = "hearth-test", user = "alice", secret = null, log = false } = {}) {
  const issuer = `http://${host === "0.0.0.0" ? "127.0.0.1" : host}:${port}`;
  const rsa = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const ec = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const rsaJwk = { ...rsa.publicKey.export({ format: "jwk" }), kid: "rsa-1", alg: "RS256", use: "sig" };
  const ecJwk = { ...ec.publicKey.export({ format: "jwk" }), kid: "ec-1", alg: "ES256", use: "sig" };
  const codes = new Map(); // code -> {clientID, redirectURI, challenge, nonce, user, exp}
  const state = { user, tamper: null };

  const users = (name) => ({ sub: `sub-${name}`, name: name[0].toUpperCase() + name.slice(1), email: `${name}@example.test` });

  function idToken(entry) {
    const t = state.tamper;
    state.tamper = null;
    const now = Math.floor(Date.now() / 1000);
    const u = users(entry.user);
    const claims = {
      iss: t === "iss" ? "http://evil.example" : issuer,
      sub: u.sub,
      aud: t === "aud" ? "someone-else" : t === "aud-array" ? ["someone-else", "other"] : client,
      exp: t === "expired" ? now - 3600 : now + 300,
      iat: t === "expired" ? now - 3700 : now,
      nonce: t === "nonce" ? b64u(randomBytes(32)) : entry.nonce,
      name: u.name,
      email: u.email,
      email_verified: true,
    };
    const es = t === "es256";
    const header = { alg: es ? "ES256" : "RS256", typ: "JWT", kid: es ? "ec-1" : "rsa-1" };
    if (t === "no-kid") delete header.kid;
    if (t === "unknown-kid") header.kid = "nope";
    if (t === "alg-none") header.alg = "none";
    if (t === "alg-hs256") header.alg = "HS256";
    const input = `${b64u(JSON.stringify(header))}.${b64u(JSON.stringify(claims))}`;
    if (t === "alg-none") return `${input}.`;
    if (t === "alg-hs256") return `${input}.${b64u(createHmac("sha256", JSON.stringify(rsaJwk)).update(input).digest())}`;
    let sig = es
      ? nodeSign("sha256", Buffer.from(input), { key: ec.privateKey, dsaEncoding: "ieee-p1363" })
      : nodeSign("sha256", Buffer.from(input), rsa.privateKey);
    if (t === "sig") {
      sig = Buffer.from(sig);
      sig[10] ^= 0x01;
    }
    return `${input}.${b64u(sig)}`;
  }

  function send(res, status, body, headers = {}) {
    const isJSON = typeof body !== "string";
    res.writeHead(status, { "Content-Type": isJSON ? "application/json" : "text/plain", "Cache-Control": "no-store", ...headers });
    res.end(isJSON ? JSON.stringify(body) : body);
  }

  const server = http.createServer(async (req, res) => {
    const url = new URL(req.url, issuer);
    if (log) console.log(`[mock-oidc] ${req.method} ${url.pathname}`);
    try {
      if (url.pathname === "/.well-known/openid-configuration") {
        return send(res, 200, {
          issuer,
          authorization_endpoint: `${issuer}/authorize`,
          token_endpoint: `${issuer}/token`,
          jwks_uri: `${issuer}/jwks`,
          response_types_supported: ["code"],
          subject_types_supported: ["public"],
          id_token_signing_alg_values_supported: ["RS256", "ES256"],
          code_challenge_methods_supported: ["S256"],
          token_endpoint_auth_methods_supported: secret ? ["client_secret_basic"] : ["none"],
          authorization_response_iss_parameter_supported: true,
        });
      }
      if (url.pathname === "/jwks") return send(res, 200, { keys: [rsaJwk, ecJwk] });
      if (url.pathname === "/authorize") {
        const p = url.searchParams;
        const redirect = p.get("redirect_uri") ?? "";
        let r;
        try {
          r = new URL(redirect);
        } catch {
          return send(res, 400, "bad redirect_uri");
        }
        if (!["127.0.0.1", "localhost", "[::1]"].includes(r.hostname)) return send(res, 400, "redirect_uri must be local");
        if (p.get("client_id") !== client) return send(res, 400, "unknown client");
        if (p.get("response_type") !== "code") return send(res, 400, "response_type must be code");
        if (p.get("code_challenge_method") !== "S256" || !p.get("code_challenge")) return send(res, 400, "PKCE S256 required");
        if (!(p.get("scope") ?? "").split(" ").includes("openid")) return send(res, 400, "scope openid required");
        const code = b64u(randomBytes(24));
        codes.set(code, {
          redirectURI: redirect,
          challenge: p.get("code_challenge"),
          nonce: p.get("nonce"),
          user: state.user,
          exp: Date.now() + 60_000,
        });
        r.searchParams.set("code", code);
        if (p.get("state") !== null) r.searchParams.set("state", p.get("state"));
        r.searchParams.set("iss", issuer);
        return send(res, 302, "", { Location: r.toString() });
      }
      if (url.pathname === "/token" && req.method === "POST") {
        let body = "";
        for await (const c of req) body += c;
        const p = new URLSearchParams(body);
        const auth = req.headers.authorization ?? "";
        if (secret) {
          const expected = `Basic ${Buffer.from(`${encodeURIComponent(client)}:${encodeURIComponent(secret)}`).toString("base64")}`;
          if (auth !== expected) return send(res, 401, { error: "invalid_client" });
        } else if (p.get("client_id") !== client) {
          return send(res, 401, { error: "invalid_client" });
        }
        if (p.get("grant_type") !== "authorization_code") return send(res, 400, { error: "unsupported_grant_type" });
        const code = p.get("code") ?? "";
        const entry = codes.get(code);
        codes.delete(code); // one-time
        if (!entry || entry.exp < Date.now()) return send(res, 400, { error: "invalid_grant" });
        if (p.get("redirect_uri") !== entry.redirectURI) return send(res, 400, { error: "invalid_grant" });
        const verifier = p.get("code_verifier") ?? "";
        if (!/^[A-Za-z0-9._~-]{43,128}$/.test(verifier)) return send(res, 400, { error: "invalid_grant" });
        if (b64u(createHash("sha256").update(verifier).digest()) !== entry.challenge) {
          return send(res, 400, { error: "invalid_grant", error_description: "PKCE" });
        }
        return send(res, 200, {
          access_token: b64u(randomBytes(24)),
          token_type: "Bearer",
          expires_in: 300,
          id_token: idToken(entry),
        });
      }
      if (url.pathname === "/_test/user") {
        state.user = url.searchParams.get("name") ?? user;
        return send(res, 200, { user: state.user });
      }
      if (url.pathname === "/_test/tamper") {
        state.tamper = url.searchParams.get("what");
        return send(res, 200, { tamper: state.tamper });
      }
      return send(res, 404, "not found");
    } catch (e) {
      return send(res, 500, String(e));
    }
  });

  return new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(port, host, () =>
      resolve({
        url: issuer,
        setUser: (name) => (state.user = name),
        tamper: (what) => (state.tamper = what),
        close: () => new Promise((r) => server.close(r)),
      }),
    );
  });
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  const args = process.argv.slice(2);
  const opt = (name, def) => {
    const i = args.indexOf(`--${name}`);
    return i >= 0 ? args[i + 1] : def;
  };
  const p = await startMockOIDC({
    port: Number(opt("port", "8798")),
    host: opt("host", "127.0.0.1"),
    client: opt("client", "hearth-test"),
    user: opt("user", "alice"),
    secret: opt("secret", null),
    log: true,
  });
  console.log(`mock OIDC provider: issuer ${p.url}, client ${opt("client", "hearth-test")}, user ${opt("user", "alice")}`);
}
