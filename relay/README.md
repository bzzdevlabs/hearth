# Hearth relay

The relay lets a browser reach a Hearth session running on a Mac, without the Mac listening on the
network. It is a Cloudflare Worker with two Durable Object classes, and it serves the web UI in
`public/` as static files. The protocol and the security model are in
[`docs/remote-control.md`](../docs/remote-control.md); this file covers running and deploying it.

What the relay does:

- signs people in with OpenID Connect (authorization code, PKCE S256, state and nonce) against
  Pocket ID or another provider, and keeps a signed 12-hour session cookie;
- authenticates each Mac by its P-256 key (the host ID is the hash of the public key);
- links a Mac to one account with a short code shown by the app;
- forwards end-to-end encrypted frames between a Mac and the browsers of its owner, without
  being able to read them.

## Layout

| Path | Contents |
|---|---|
| `src/index.ts` | Worker: `/auth/*` and `/api/*` routes, security headers |
| `src/session.ts` | session cookie, encrypted OIDC transient cookie, return-path check |
| `src/oidc.ts` | discovery, JWKS, ID-token verification (RS256, ES256) |
| `src/host_do.ts` | `HostDO`: host and browser sockets, handshake, linking, relaying |
| `src/user_do.ts` | `UserDO`: host IDs linked to an account |
| `public/` | web UI (static files); `public/_headers` sets the security headers on them |
| `test/` | mock OIDC provider, simulated Mac, end-to-end tests |
| `deploy.sh` | deployment with the custom domain |

## Local development

Requirements: Node.js 22.19 or later (Node 23.0–23.7 works through `test/node-compat.cjs`, which
the scripts add automatically) and npm.

```sh
cd relay
npm install
npm test          # type check, then the end-to-end tests (about 1 minute)
```

`npm test` starts the mock provider on port 8798 and `wrangler dev` on port 8799 (inspector
9339) with an empty state folder, runs the tests, and stops both.

To run the relay by hand:

```sh
cp .dev.vars.example .dev.vars           # then set SESSION_SECRET
node test/mock-oidc.mjs --port 8798 --client hearth-test --user alice
npm run dev                              # http://127.0.0.1:8799
node test/sim-host.mjs --relay http://127.0.0.1:8799 --link --echo
```

`sim-host.mjs` plays the Mac: it authenticates, asks for a link code and prints the `/link` URL to
open in a browser; with `--echo` it answers every payload. `--key file.json` keeps its key between
runs. Both test helpers can also be imported from other scripts (`startMockOIDC`, `SimHost`).

On plain HTTP the cookies are named `hearth_session` and `hearth_oidc` instead of
`__Host-hearth_session` and `__Host-hearth_oidc`. Plain HTTP is refused for any host other than
`localhost`, `127.0.0.1` and `[::1]`. The cookies keep the `Secure` attribute on localhost too;
Chromium and Firefox accept that, Safari does not.

## Deployment

1. In Pocket ID, create an OIDC client for the relay with the callback URL
   `https://<relay domain>/auth/callback`. A public client with PKCE is enough; a confidential
   client works too (`client_secret_basic`).
2. `cp .deploy.env.example .deploy.env` and fill it in.
3. `npx wrangler login` once.
4. `./deploy.sh`. For a confidential client: `OIDC_CLIENT_SECRET=... ./deploy.sh` (only needed on
   the deploy that sets or changes it).

`deploy.sh` can be re-run at any time. It creates `SESSION_SECRET` with `openssl rand` on the first
deploy only and never prints it, passes the domain and the OIDC settings on the command line
(`--domain`, `--var`), and uploads secrets with `--secrets-file` from a temporary file that is
deleted afterwards. The committed `wrangler.jsonc` contains nothing specific to an account or a
domain. The Worker is reachable only on the custom domain (`workers_dev` and `preview_urls` are off).

Rotating `SESSION_SECRET` (`npx wrangler secret put SESSION_SECRET`) signs everyone out; links
between Macs and accounts are kept.

Protect the Cloudflare account with two-factor login: whoever controls it can change the web UI
served to paired browsers (see section 1 of the design document).

## Configuration

| Name | Kind | Meaning |
|---|---|---|
| `OIDC_ISSUER` | var | issuer URL; must equal the `issuer` of `<issuer>/.well-known/openid-configuration` |
| `OIDC_CLIENT_ID` | var | client ID registered at the provider |
| `OIDC_CLIENT_SECRET` | secret, optional | client secret; when set, the token request uses `client_secret_basic`, otherwise the relay is a public client |
| `SESSION_SECRET` | secret | at least 32 random bytes, base64url; signs the session cookie and, through HKDF, encrypts the transient OIDC cookie |
| `RELAY_ORIGIN` | var, optional | `https://<domain>`; requests for any other origin get 421. Set by `deploy.sh` |
| `LINK_CODE_TTL` | var, optional | link-code lifetime in seconds, 2–600, default 600. Only the tests shorten it |

WebSocket close codes sent by the relay: 1000 (replaced by a newer host socket, dropped by the
host, unlinked), 1008 (authentication failed, malformed frame, no `auth` within 10 s), 1009 (frame
over 512 KiB).

## Free-plan budget

Everything runs on the Workers free plan. The limits that matter, per day:

- Workers: 100,000 requests. Only `/api/*` and `/auth/*` invoke the Worker (`run_worker_first`);
  static files are served without it and are not counted. A WebSocket counts once, when it opens.
  When the daily limit is reached, these routes answer 429 until the next day.
- Durable Objects (SQLite-backed, the only kind on the free plan): 100,000 requests, where incoming
  WebSocket messages count 20 to 1; 13,000 GB-s of duration. Objects that hibernate are not billed
  for duration. `ping` is answered by the runtime's auto-response without waking the object.
- Durable Object storage: rows are written only when a Mac is linked, renamed or unlinked, when an
  account's host list changes, and when the 10-second alarm for an unauthenticated host socket is
  set. Unlinking wipes the object's storage.
- CPU: 10 ms per request. Imported keys (session HMAC, cookie AES key, provider JWKS) and the
  provider's discovery document are cached in memory.

Rough figures: a Mac connected all day sends 2,880 pings; a session followed in a browser for an
hour with two updates a second is 7,200 messages, 360 Durable Object requests. Duration is the
bigger constraint: an object that stays awake (messages more often than every few seconds) uses
about 0.128 GB-s per second, so the free allowance is about 28 hours of continuous activity a day.

## Logs

The relay logs only short reasons for refused sign-ins and internal errors, never tokens, cookies,
codes or payloads. Workers observability is off in `wrangler.jsonc`; use `npx wrangler tail` to
watch the logs live.
