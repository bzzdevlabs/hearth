# Remote control: design, protocol and security model

Hearth sessions run on the Mac. Remote control lets the owner follow and steer them from a browser:
read the transcript as it is written, send a message, stop a run, answer a permission prompt, start a
session. This document is the reference for the three parts that must agree: the Mac app
(`Sources/Hearth/Remote/`), the relay (`relay/src/`, a Cloudflare Worker) and the web UI
(`relay/public/`).

Examples use `hearth.example.org` for the relay and `login.example.org` for the identity provider.

## 1. Parts and trust

```
 Browser ── TLS ──▶ Relay (Cloudflare Worker + Durable Objects) ◀── TLS ── Hearth on the Mac
    │                       │                                              (outbound WebSocket only)
    │                       └── OIDC (authorization code + PKCE) ──▶ Pocket ID
    └──────────── end-to-end encrypted channel (AES-256-GCM) ───────────────┘
```

- **The Mac never listens.** It opens one outbound WebSocket to the relay. Nothing on the Mac is
  reachable from the network.
- **The relay is not trusted with content.** It authenticates people (Pocket ID) and Macs (a key
  pair), and forwards opaque frames between a Mac and the browsers of the account that Mac is linked
  to. Everything about sessions travels inside an end-to-end encrypted channel whose keys the relay
  never sees.
- **Two independent factors** stand between the internet and a session: a Pocket ID login (passkey),
  checked by the relay, and a device key created by pairing the browser with the Mac, checked by the
  Mac. A stolen web session, a compromised identity provider or a compromised relay alone can neither
  read a session nor send it a command.
- **Off by default.** Remote control connects only when the user switches it on, and never while
  offline mode is on.

Residual risk, stated plainly: the web UI's JavaScript is served by the relay. Whoever controls the
Cloudflare account can serve altered code to an already paired browser and act with its device key the
next time it is used. The Cloudflare account must therefore be protected like the Mac itself
(two-factor login), and a strict Content-Security-Policy forbids any script that is not served from
the relay's own origin.

## 2. Encodings and primitives

- `b64u(x)`: base64url without padding.
- Strings are UTF-8. In MAC, signature and hash inputs, fields are the exact strings sent in the
  message, joined with a single `\n`.
- Curve: NIST P-256. Public keys travel as the 65-byte uncompressed point (`0x04 ‖ X ‖ Y`;
  WebCrypto `raw`, CryptoKit `x963Representation`), base64url encoded.
- ECDH output `Z`: the 32-byte X coordinate (WebCrypto `deriveBits(…, 256)`, CryptoKit
  `SharedSecret` raw bytes).
- `HKDF(ikm, salt, info, L)`: HKDF-SHA256 (RFC 5869).
- `HMAC(key, msg)`: HMAC-SHA256, compared in constant time.
- Signatures: ECDSA P-256 with SHA-256, 64-byte `r ‖ s` (WebCrypto default, CryptoKit
  `rawRepresentation`).
- AEAD: AES-256-GCM, 12-byte nonce, 16-byte tag, output `ciphertext ‖ tag`.

## 3. Identities

| Who | Identity | Where the secret lives |
|---|---|---|
| Person | Pocket ID account (`sub`) | passkey, on the person's devices |
| Mac ("host") | P-256 signing key. `hostID = b64u(SHA-256(pub)[0..16])` (22 characters) | `remote.json`, mode 0600, in Hearth's support folder |
| Browser ("device") | 32-byte device key `Kd`, made by pairing | non-extractable `CryptoKey` in the browser's IndexedDB; the Mac keeps its copy in `remote.json` |

The host ID is the hash of the host's public key, so the relay needs no registration step to know
that a connection speaks for a host ID.

## 4. Relay HTTP interface

All responses carry: `Strict-Transport-Security`, `X-Content-Type-Options: nosniff`,
`Referrer-Policy: no-referrer`, `Cross-Origin-Opener-Policy: same-origin`,
`X-Frame-Options: DENY`, `Cache-Control: no-store` (API and auth routes) and

```
Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:;
  connect-src 'self'; manifest-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'
```

(`connect-src 'self'` covers `wss:` to the same host in current browsers.)

| Route | Purpose |
|---|---|
| `GET /auth/login?return=<path>` | starts the OIDC flow (state, nonce and PKCE verifier kept in an encrypted, HttpOnly, 10-minute cookie); 302 to the provider. `return` must be a same-origin path. |
| `GET /auth/callback` | checks state (and `iss` when the provider sends it), exchanges the code with the PKCE verifier (and the client secret when one is configured), verifies the ID token (signature against the provider's JWKS, `iss`, `aud`, `exp`, `nonce`), sets the session cookie, 302 to the return path. |
| `POST /auth/logout` | clears the session cookie. 204. |
| `GET /api/me` | 200 `{"account":{"sub","name","email"},"hosts":[{"id","name","online","linkedAt"}]}`, or 401. |
| `POST /api/link` `{"host","code"}` | links a host to the signed-in account (see 5.2). 200 `{"host":{"id","name"}}`; 403 wrong or expired code; 409 host not waiting for a link. |
| `POST /api/unlink` `{"host"}` | removes the link (owner only). 204. |
| `GET /api/host/connect?host=<hostID>` | WebSocket for the Mac (5.1). No cookie. |
| `GET /api/connect?host=<hostID>` | WebSocket for a browser (5.3). Needs the session cookie, an `Origin` header equal to the relay's origin, and the host must be linked to the cookie's account. |
| anything else | static files of the web UI. `/link` serves the same page as `/`. |

Session cookie: `__Host-hearth_session` (plain `hearth_session` when the relay runs on plain HTTP on
localhost for tests), `HttpOnly; Secure; SameSite=Lax; Path=/`, 12 hours, holding
`b64u(json{sub,name,email,exp}) "." b64u(HMAC(SESSION_SECRET, payload))`.

State-changing requests (`POST`) must carry an `Origin` header equal to the relay's origin,
`Content-Type: application/json` and the header `X-Hearth: 1`; otherwise 403.

Worker configuration: `OIDC_ISSUER`, `OIDC_CLIENT_ID`, optional secret `OIDC_CLIENT_SECRET`, secret
`SESSION_SECRET` (32 random bytes, base64url), and `RELAY_ORIGIN` (requests for any other origin get
421). The provider's endpoints come from `<issuer>/.well-known/openid-configuration`; the relay
waits up to 90 seconds for that document, because a provider on a free host may be asleep.

Durable Objects (SQLite-backed, WebSocket Hibernation API):

- `HostDO`, one per host ID: the host's public key, owner (`sub`, name, email), name, link date; the
  host socket and the browser sockets.
- `UserDO`, one per `sub`: the list of host IDs linked to the account.

## 5. Relay WebSocket protocols

Frames are JSON text. Either side sends the bare text `ping` every 30 s; the relay answers `pong`
(auto-response, the Durable Object stays hibernated). A side that hears nothing for 75 s reconnects
(the Mac: with backoff 1 s → 60 s, and at once when the network comes back or the Mac wakes).

### 5.1 Host socket (Mac ↔ relay)

1. relay → host `{"t":"challenge","nonce":"<b64u 32 bytes>"}`
2. host → relay `{"t":"auth","pub":"<b64u>","sig":"<b64u>","name":"<Mac name>","version":"<app version>"}`
   with `sig = ECDSA(hostKey, "hearth host auth\n" + origin + "\n" + hostID + "\n" + nonce)`. `origin`
   is the relay's origin as an `https://…` (or `http://…`) URL without a trailing slash. The relay
   checks that `hostID` (from the query) is the hash of `pub`, that the origin is its own, and the
   signature. The key is stored when the host is linked (an unlinked host leaves nothing in
   storage); from then on the same key is required.
3. relay → host `{"t":"ready","linked":true|false,"account":{"sub","name","email"}}` (`account` only
   when linked). Before `ready` the relay accepts nothing else. A second host socket for the same
   host ID replaces the first.

Then:

| Direction | Frame | Meaning |
|---|---|---|
| host → relay | `{"t":"link-open"}` | the user pressed *Sign in*. The relay answers `{"t":"link-code","code":"XXXX-XXXX","expires":<ms since epoch>}` (8 characters from `A–Z` without `I O`, and `2–9`; 10 minutes; 5 attempts). |
| relay → host | `{"t":"linked","account":{…}}` | someone signed in and confirmed the code (5.2). |
| host → relay | `{"t":"unlink"}` | sign out. The relay forgets the owner, closes the browser sockets and answers `{"t":"ready","linked":false}`. |
| relay → host | `{"t":"unlinked"}` | the owner removed the link from the web UI. |
| relay → host | `{"t":"open","conn":"<id>"}` | a browser of the owner connected. |
| relay → host | `{"t":"msg","conn":"<id>","d":{…}}` | payload from that browser (section 6), forwarded untouched. |
| host → relay | `{"t":"msg","conn":"<id>","d":{…}}` | payload for that browser. |
| relay → host | `{"t":"close","conn":"<id>"}` | that browser went away. |
| host → relay | `{"t":"close","conn":"<id>"}` | drop that browser. |

### 5.2 Linking a Mac to an account ("Sign in" in the app)

1. Hearth sends `link-open`, shows the code it gets back, and opens
   `https://<relay>/link#host=<hostID>&code=<code>` in the default browser.
2. The page asks the person to sign in (Pocket ID) if needed, then shows the Mac's name and the code
   and asks for confirmation. The fragment never reaches the relay; the page sends
   `POST /api/link {"host","code"}` only when the person confirms.
3. The relay checks the code, records the owner, adds the host to the account's `UserDO`, and tells
   the Mac `linked`. Hearth stores the account (`sub`, name, email) for display.

A Mac is linked to one account at a time; confirming its code from another account moves it there
and closes the previous account's browser connections. Linking is refused when the host is not
connected and waiting (`link-open` within the last 10 minutes): 409; a wrong or expired code, or a
sixth attempt: 403.

### 5.3 Browser socket (browser ↔ relay)

After the upgrade: relay → browser `{"t":"ready","host":{"id","name","online":true|false}}`.

| Direction | Frame | Meaning |
|---|---|---|
| browser → relay | `{"t":"msg","d":{…}}` | payload for the host (section 6). Dropped with `{"t":"host","online":false}` when the host is away. |
| relay → browser | `{"t":"msg","d":{…}}` | payload from the host. |
| relay → browser | `{"t":"host","online":true|false}` | the host came or went. A channel does not survive either: open a new one. |

Limits: 8 browser sockets per host (a ninth is refused with 429 before the upgrade); frames up to
512 KiB; a socket that sends a malformed frame or an unknown `t` is closed. A host socket that has
not authenticated within 10 seconds is closed.

## 6. End-to-end layer (browser ↔ Mac)

Payloads `d` carried by `msg` frames. The relay cannot read or forge the encrypted ones, and learns
nothing from the others that lets it derive a key.

### 6.1 Pairing a browser

In Hearth, *Pair a browser* creates a pairing secret `S` (32 random bytes), valid 10 minutes, usable
once, and shows it as a QR code and a link: `https://<relay>/#pair=<b64u(S)>&host=<hostID>`.
The fragment is never sent to the relay; the page removes it from the address bar and the history
entry at once.

```
pid = b64u( SHA-256("hearth pair id\n" ‖ S)[0..16] )
Kp  = HKDF(S, salt = "hearth-v1", info = "pair mac", 32)
```

1. browser → host `{"k":"pair1","pid","epub":"<b64u ephemeral public key>","name":"<device name>",
   "mac": b64u(HMAC(Kp, "pair1\n"+pid+"\n"+epub+"\n"+name))}`.
   `name`: 1–64 characters, no control characters.
2. The host finds the pending pairing by `pid`, checks the MAC, makes its own ephemeral key, a
   `device` ID (`b64u` of 16 random bytes), and

   ```
   Z  = ECDH(host ephemeral, browser ephemeral)
   Kd = HKDF(Z, salt = S, info = "device key\n"+device+"\n"+epub_browser+"\n"+epub_host, 32)
   ```

   stores the device, marks the pairing used, and answers
   `{"k":"pair2","pid","device","epub":"<b64u>","mac": b64u(HMAC(Kp, "pair2\n"+pid+"\n"+epub_browser+"\n"+epub_host+"\n"+device))}`.
3. The browser checks the MAC, derives `Kd`, imports it as a non-extractable HKDF key and stores it
   with `device` and the host ID.

A pairing is dropped after 5 failed `pair1` or when it expires. Errors:
`{"k":"err","code":"pairing-unknown"|"pairing-failed"}`.

`S` has 256 bits of entropy, so the MACs cannot be guessed offline by anyone who relays them, and
because `Kd` also depends on the ephemeral keys, a pairing link that leaks after it was used is
worthless.

### 6.2 Opening a channel

Each browser connection opens a fresh channel.

1. browser → host `{"k":"open","device","epub":"<b64u ephemeral>","cn":"<b64u 16 random bytes>"}`
2. host → browser `{"k":"accept","epub":"<b64u ephemeral>","sn":"<b64u 16 random bytes>","cf":"<b64u>"}`

```
Z    = ECDH(ephemeral, ephemeral)
psk  = HKDF(Kd, salt = bytes(cn) ‖ bytes(sn), info = "channel psk", 32)
th   = SHA-256("hearth channel\n"+device+"\n"+epub_browser+"\n"+epub_host+"\n"+cn+"\n"+sn)
okm  = HKDF(Z ‖ psk, salt = th, info = "channel keys", 96)
Kc2h = okm[0..32]   Kh2c = okm[32..64]   Kcf = okm[64..96]
cf   = HMAC(Kcf, "host")
```

The browser checks `cf` (only a host holding `Kd` can produce it). The host treats the channel as
authenticated once the first encrypted frame from the browser decrypts (only a browser holding `Kd`
can produce it). Ephemeral keys give forward secrecy: recorded traffic stays unreadable even if `Kd`
leaks later.

Errors: `{"k":"err","code":"unknown-device"|"bad-frame"|"too-many"}`. After `err` the channel is gone.

### 6.3 Encrypted frames

`{"k":"m","n":<counter>,"c":"<b64u(ciphertext ‖ tag)>"}`

- One counter per direction, starting at 0, +1 per frame. The receiver accepts only the next
  expected value; anything else ends the channel (`bad-frame`).
- Nonce: 4 zero bytes ‖ the counter as 8 bytes big-endian.
- Key: `Kc2h` browser → host, `Kh2c` host → browser. Additional data: the ASCII bytes `c2h` or `h2c`.
- Plaintext: one JSON object, at most 256 KiB.

## 7. Application messages (inside encrypted frames)

Browser → host requests: `{"id":<int>,"op":"…",…}`. Host answers `{"re":<id>,"ok":true,…}` or
`{"re":<id>,"ok":false,"error":"<text for the person>"}`. Host events: `{"ev":"…",…}`.

| op | Arguments | Answer / effect |
|---|---|---|
| `hello` | `{"ui":"<web UI version>"}` | `{"host":{"name","version"},"account":{"name","email"},"device":{"id","name"},"sessions":[Summary],"projects":[{"id","name"}]}`. From now on the host sends `{"ev":"sessions","sessions":[Summary]}` when the list changes (at most twice a second). |
| `watch` | `{"session"}` | `{"snapshot":Snapshot}`; then `{"ev":"session",…Update}` while that session changes (at most twice a second). One watched session per channel; a new `watch` replaces it. |
| `unwatch` | | stops updates. |
| `history` | `{"session","before":<index>,"limit":<≤50>}` | `{"messages":[Message],"from":<index of the first one>}` — older messages. |
| `send` | `{"session","text"}` | sends the message as the user would in the app. Refused while the session is busy or `text` is empty or longer than 100,000 characters. |
| `stop` | `{"session"}` | stops the run. |
| `approve` | `{"session","approval","decision":"once"|"always"|"deny"}` | answers a permission prompt. |
| `new` | `{"project":<id or null>}` | `{"session":"<id>"}` — a new session with the app's defaults (or the project's). |

Deliberately absent: changing a session's permission mode, tools, model or folder, deleting sessions,
and any access to settings. Those stay at the Mac.

```
Summary  = {"id","title","state":"idle"|"running"|"waitingApproval","updatedAt":<ms>,"model":"<display name>",
            "project":"<name>"|null,"folder":"<last path component>","approvals":<count>}
Message  = {"id","index":<position among the visible messages>,"role":"user"|"assistant","text","thinking"?,
            "calls"?:[Call],"images":<count>,"attachments"?:["<file name>"],"error":true?,"at":<ms>}
Call     = {"id","name","title","status":"pending"|"awaitingApproval"|"running"|"done"|"failed"|"denied",
            "preview"?,"result"?,"truncated":true?}
Approval = {"id","tool","preview","detail","risk":"safe"|"read"|"write"|"execute"|"network"|"browser","agent"?}
Snapshot = {"session","title","state","status","error"?,"permissionMode","total":<visible messages>,
            "messages":[Message],            // the last 40
            "live":Message|null,"approvals":[Approval],"tasks":[{"title","status"}]}
Update   = {"session","title","state","status","error"?,"total",
            "messages"?:[Message],           // new or changed since the previous update, by index
            "reset":true?,                   // the list was rebuilt: drop what you hold, `messages` is the last 40
            "live":Message|null,"approvals":[Approval],"tasks":[…]}
```

Text fields are capped by the host (message text 60,000 characters, `thinking` 8,000, call `result`
4,000 with `truncated`, approval `preview` 2,000 and `detail` 20,000). A snapshot, update or history
answer carries at most about 200 KB of messages, filled from the newest back, so it may hold fewer
than 40; an update too large to send as a difference arrives as a `reset`. The `live` message has
`index` = `total`, the place it will take once complete. Images are not sent; `images` is their count.

## 8. What the Mac enforces

- Remote control is off until switched on in Settings, needs a linked account, and is suspended
  while offline mode is on.
- A browser needs a channel (so: a paired, unrevoked device key) before any request is looked at.
  The relay's word that a connection belongs to the owner is not relied on.
- Devices are listed in Settings with their name, pairing date and last use, and can be revoked one
  by one; revoking closes any open channel and deletes the key.
- At most 8 channels at a time; requests are rate limited per channel (20 a second).
- If the relay reports that the Mac is no longer linked, or linked to another account, the app
  forgets the account and every paired browser. The relay address cannot be edited while signed in.
- Every pairing, channel opening, sent message, stop and approval decision from a remote device is
  written to `remote.log` in the support folder with the device's name and the time.
- The app shows when a remote device is connected.

## 9. Threats considered

| If this happens | The attacker can | The attacker cannot |
|---|---|---|
| Relay / Cloudflare reads or logs traffic | see when the Mac and browsers are connected and how much they exchange | read sessions, forge commands, pair a device |
| Web session cookie stolen | list the account's Macs, link/unlink | open a channel (no device key) |
| Pocket ID compromised, or the passkey stolen | the same as with a stolen cookie | open a channel |
| A paired browser profile is copied | nothing without also signing in | — (revoke the device in Settings) |
| A pairing link is seen after use | nothing (single use, and the device key depends on ephemeral keys) | |
| A pairing link is seen before use, by someone already signed in as the owner | pair their own browser | — (the person sees an unknown device in Settings; links last 10 minutes) |
| Recorded traffic + a device key leaked later | nothing for past traffic (ephemeral ECDH) | |
| Cloudflare account taken over | serve altered JavaScript to a paired browser | reach the Mac directly; act without a paired browser being used |
