# Hosting accounts and remote control for free

Three things run outside the Mac. None needs a payment card, so none can produce a bill.

| What | Where | Free allowance used |
|---|---|---|
| Identity provider: [Pocket ID](https://pocket-id.org) at `login.example.org` | [Render](https://render.com) free web service, Frankfurt | 512 MB, sleeps after 15 idle minutes |
| Its database | [Neon](https://neon.com) free Postgres, Frankfurt | 1 GB, 100 compute-hours a month, sleeps after 5 idle minutes |
| Relay and web UI at `hearth.example.org` | Cloudflare Workers free plan (see [`relay/`](../relay/README.md)) | about 1–2 % of the daily request allowance |

The Mac itself opens no port: Hearth makes one outbound connection to the relay. How the parts
authenticate each other and what is encrypted end to end is in
[docs/remote-control.md](../docs/remote-control.md).

Replace `example.org` with your domain throughout. The domain's DNS must be on Cloudflare for the
relay; the identity provider only needs one DNS record.

## Why it is set up this way

- **Pocket ID runs without a disk.** `FILE_BACKEND=database` keeps uploads in Postgres and the
  signing keys are stored there encrypted with `ENCRYPTION_KEY`, so the container holds nothing: the
  host may restart or replace it at any time. Checked with Pocket ID 3.2.0 against Postgres: it
  starts, serves the OIDC endpoints and takes about 60 MB of memory.
- **It is allowed to sleep.** An awake Pocket ID writes a heartbeat to its database every 80
  seconds (measured), which would keep the Neon database awake around the clock: about 180
  compute-hours a month against a free allowance of 100. Left alone, Render puts the service to sleep
  after 15 minutes, the database follows, and both use next to nothing. The price is the first
  sign-in after a pause: Render needs about a minute to start the service (it shows a waiting page,
  then the passkey prompt). Do **not** add an uptime monitor that pings the service, and leave the
  relay's `KEEPWARM_URL` unset. Any request wakes it, including a stray scanner's: Neon's dashboard
  shows the compute-hours used, worth a look after the first weeks.
- **`login.` is not proxied by Cloudflare** (grey cloud). Render terminates TLS with its own
  certificate, so sign-ins do not pass through a second party, and passkeys see the real host.

## 1. Database (Neon)

1. Create an account at neon.com and a project in region **AWS Europe (Frankfurt)**.
2. Copy the **direct** connection string (host without `-pooler`): Pocket ID runs migrations and
   keeps sessions, which the pooled endpoint does not support. It looks like
   `postgresql://user:password@ep-…​.eu-central-1.aws.neon.tech/neondb?sslmode=require`.

## 2. Pocket ID (Render)

1. Create an account at render.com. *New → Web Service → Existing Image*, image URL
   `ghcr.io/pocket-id/pocket-id:v3`, region **Frankfurt**, instance type **Free**.
2. Environment variables:

   | Key | Value |
   |---|---|
   | `APP_URL` | `https://login.example.org` |
   | `PORT` | `10000` |
   | `DB_CONNECTION_STRING` | the Neon connection string |
   | `ENCRYPTION_KEY` | output of `openssl rand -base64 32` — keep a copy in your password manager: without it the database cannot be read |
   | `FILE_BACKEND` | `database` |
   | `TRUST_PROXY` | `true` |
   | `ALLOW_USER_SIGNUPS` | `disabled` |
   | `ANALYTICS_DISABLED` | `true` |
   | `VERSION_CHECK_DISABLED` | `true` |

   Health check path: `/healthz`.
3. *Settings → Custom Domains*: add `login.example.org`. In Cloudflare DNS create
   `CNAME login → <service>.onrender.com`, proxy status **DNS only**; no AAAA record for that name.
   Back in Render press *Verify*; the certificate follows within minutes.
4. Add one more environment variable, for the next step only: `STATIC_API_KEY` = output of
   `openssl rand -hex 24`. A new Pocket ID lets whoever opens `/setup` first become the
   administrator; with this key the script below creates the administrator itself, which closes
   that page, then the OIDC client the relay uses:

   ```bash
   read -s STATIC_API_KEY && export STATIC_API_KEY     # paste the key, press Return
   ./deploy/pocket-id-bootstrap.sh \
       --service https://<service>.onrender.com \
       --login https://login.example.org --relay https://hearth.example.org \
       --user alice --email alice@example.org --first Alice --last Example
   ```

   It prints the client ID and secret for section 3, and a one-time link. Run it as soon as the
   service is up; it stops with a warning if an account it did not create is already there.
5. Open the one-time link and register a passkey (*Settings → Passkeys*), then a second one on
   another device or a hardware key: a passkey is the only way in.
6. Remove `STATIC_API_KEY` from the service's environment (Render redeploys): it is a full
   administrator key.
7. Optional: in *Administration → OIDC Clients → Hearth → Who can sign in*, restrict the client to
   a group. Everyone with an account on this Pocket ID can otherwise sign in to the relay (each
   person only ever reaches Macs they linked themselves).

Pocket ID image updates are not automatic: *Manual Deploy → Deploy latest reference* pulls the
current `v3`.

## 3. Relay and web UI (Cloudflare)

```bash
cd relay
cp .deploy.env.example .deploy.env     # set RELAY_DOMAIN, OIDC_ISSUER, OIDC_CLIENT_ID
npm install
npx wrangler login                     # opens the browser: allow access to your Cloudflare account
OIDC_CLIENT_SECRET='…' ./deploy.sh
```

Then, in the Cloudflare dashboard, protect the account with two-factor sign-in: the relay serves the
web UI's code, so the account is as sensitive as the Mac (see the security model).

## 4. The Mac

Hearth → Settings → Account: relay `https://hearth.example.org` → **Sign in** (the browser opens;
sign in with the passkey and confirm the code Hearth shows) → switch **Remote control** on →
**Pair a browser…** and scan the QR code with the phone, or open the link in a desktop browser,
signed in to the same account.

## Backups

Neon's free plan keeps six hours of history. For a copy of your own, with the same `ENCRYPTION_KEY`:

```bash
pg_dump "$NEON_CONNECTION_STRING" | gzip > pocket-id-$(date +%F).sql.gz
```

Losing the database means creating the administrator, passkeys and the OIDC client again; Hearth's
sessions are not affected (they never leave the Mac).

## If a card is acceptable

Google Cloud Run (a billing account is required) starts the same container in a few seconds instead
of a minute and also scales to zero. The settings above apply unchanged, with `PORT` left to Cloud Run.
