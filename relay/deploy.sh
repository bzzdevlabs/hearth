#!/usr/bin/env bash
# Deploys the Hearth relay to Cloudflare Workers with a custom domain.
#
#   cp .deploy.env.example .deploy.env   # then edit it
#   ./deploy.sh
#
# Safe to re-run. Reads relay/.deploy.env (git-ignored). Needs `wrangler login` done once.
# - SESSION_SECRET is created with `openssl rand` the first time only (never printed).
# - OIDC_CLIENT_SECRET is uploaded only when it is set in the environment of this script.
# - The domain and the OIDC settings are passed on the command line; nothing account- or
#   domain-specific is written to a tracked file.
set -euo pipefail

cd "$(dirname "$0")"

env_file=".deploy.env"
if [[ ! -f "$env_file" ]]; then
  echo "Missing relay/$env_file: copy .deploy.env.example and fill it in." >&2
  exit 1
fi

# Parse KEY=VALUE lines without executing the file. Only known keys are read.
RELAY_DOMAIN="" OIDC_ISSUER="" OIDC_CLIENT_ID=""
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line%$'\r'}"
  [[ -z "$line" || "$line" == \#* ]] && continue
  key="${line%%=*}"
  value="${line#*=}"
  value="${value#\"}"; value="${value%\"}"
  value="${value#\'}"; value="${value%\'}"
  case "$key" in
    RELAY_DOMAIN) RELAY_DOMAIN="$value" ;;
    OIDC_ISSUER) OIDC_ISSUER="$value" ;;
    OIDC_CLIENT_ID) OIDC_CLIENT_ID="$value" ;;
    *) echo "Ignoring unknown key in $env_file: $key" >&2 ;;
  esac
done < "$env_file"

fail() { echo "$*" >&2; exit 1; }
[[ "$RELAY_DOMAIN" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] ||
  fail "RELAY_DOMAIN must be a host name such as hearth.example.org"
[[ "$OIDC_ISSUER" =~ ^https://[^[:space:]]+$ ]] || fail "OIDC_ISSUER must be an https:// URL"
[[ -n "$OIDC_CLIENT_ID" && ! "$OIDC_CLIENT_ID" =~ [[:space:]] ]] || fail "OIDC_CLIENT_ID is required"

[[ -d node_modules/wrangler ]] || npm install --no-audit --no-fund

# Wrangler wants Node >= 22.19. Node 23.0–23.7 lacks zstd in zlib; a shim lets it run.
node_ok=$(node -e 'const [a,b]=process.versions.node.split(".").map(Number);console.log(a>23||(a===23&&b>=8)||(a===22&&b>=19)?1:0)')
if [[ "$node_ok" != 1 ]]; then
  echo "Note: Node $(node -v) is older than wrangler expects; using test/node-compat.cjs." >&2
  export NODE_OPTIONS="${NODE_OPTIONS:-} --require $PWD/test/node-compat.cjs"
fi
wrangler() { node node_modules/wrangler/bin/wrangler.js "$@"; }

wrangler whoami >/dev/null 2>&1 || fail "Not logged in to Cloudflare: run 'npx wrangler login' first."

# Secrets: only create SESSION_SECRET when the Worker has none (first deploy).
existing=$(wrangler secret list --format json 2>/dev/null || echo "[]")
has_session_secret=$(printf '%s' "$existing" | node -e '
  let s = ""; process.stdin.on("data", d => s += d).on("end", () => {
    try { const v = JSON.parse(s); console.log(Array.isArray(v) && v.some(x => x && x.name === "SESSION_SECRET") ? 1 : 0); }
    catch { console.log(0); }
  });')

secrets_dir=$(mktemp -d)
chmod 700 "$secrets_dir"
trap 'rm -rf "$secrets_dir"' EXIT
secrets_file="$secrets_dir/secrets.json"
secret_args=()
(
  umask 077
  SESSION_SECRET_NEW=""
  if [[ "$has_session_secret" != 1 ]]; then
    SESSION_SECRET_NEW=$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n')
  fi
  SESSION_SECRET_NEW="$SESSION_SECRET_NEW" OIDC_CLIENT_SECRET="${OIDC_CLIENT_SECRET:-}" node -e '
    const out = {};
    if (process.env.SESSION_SECRET_NEW) out.SESSION_SECRET = process.env.SESSION_SECRET_NEW;
    if (process.env.OIDC_CLIENT_SECRET) out.OIDC_CLIENT_SECRET = process.env.OIDC_CLIENT_SECRET;
    process.stdout.write(JSON.stringify(out));' > "$secrets_file"
)
if [[ "$(cat "$secrets_file")" != "{}" ]]; then
  secret_args=(--secrets-file "$secrets_file")
  [[ "$has_session_secret" != 1 ]] && echo "Creating SESSION_SECRET (first deploy)."
  [[ -n "${OIDC_CLIENT_SECRET:-}" ]] && echo "Uploading OIDC_CLIENT_SECRET."
fi

var_args=(
  --var "RELAY_ORIGIN:https://$RELAY_DOMAIN"
  --var "OIDC_ISSUER:$OIDC_ISSUER"
  --var "OIDC_CLIENT_ID:$OIDC_CLIENT_ID"
)

wrangler deploy --domain "$RELAY_DOMAIN" "${var_args[@]}" ${secret_args[@]+"${secret_args[@]}"}

echo
echo "Deployed to https://$RELAY_DOMAIN"
echo "Identity provider callback URL: https://$RELAY_DOMAIN/auth/callback"
