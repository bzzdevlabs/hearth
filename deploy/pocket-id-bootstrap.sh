#!/bin/zsh
# First-time setup of a fresh Pocket ID instance for Hearth, through its admin API.
#
# A new Pocket ID lets whoever opens /setup first become the administrator. This script closes that
# door as soon as the service answers: it creates the administrator itself, then the OIDC client
# the relay uses, and prints a one-time link with which the administrator registers a passkey.
#
#   STATIC_API_KEY=… ./pocket-id-bootstrap.sh \
#       --service https://my-service.onrender.com \   # where the instance answers now
#       --login   https://login.example.org \         # its APP_URL (passkeys are bound to it)
#       --relay   https://hearth.example.org \        # the relay, for the callback URL
#       --user alice --email alice@example.org --first Alice --last Example
#
# STATIC_API_KEY must be the value set in the instance's environment (at least 16 characters).
# Remove it from the instance once this script has finished: it is a full administrator key.
# Nothing secret is printed except the one-time link and, once, the client secret.
set -euo pipefail

SVC_URL="" LOGIN_URL="" RELAY_URL="" ADMIN_USER="" ADMIN_EMAIL="" ADMIN_FIRST="" ADMIN_LAST="" CLIENT_NAME="Hearth"
while [ $# -gt 0 ]; do
  case "$1" in
    --service) SVC_URL="${2%/}"; shift 2 ;;
    --login) LOGIN_URL="${2%/}"; shift 2 ;;
    --relay) RELAY_URL="${2%/}"; shift 2 ;;
    --user) ADMIN_USER="$2"; shift 2 ;;
    --email) ADMIN_EMAIL="$2"; shift 2 ;;
    --first) ADMIN_FIRST="$2"; shift 2 ;;
    --last) ADMIN_LAST="$2"; shift 2 ;;
    --client-name) CLIENT_NAME="$2"; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[ -n "$LOGIN_URL" ] && [ -n "$RELAY_URL" ] && [ -n "$ADMIN_USER" ] && [ -n "$ADMIN_EMAIL" ] || { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
[ -n "$SVC_URL" ] || SVC_URL="$LOGIN_URL"
[ -n "${STATIC_API_KEY:-}" ] || { echo "STATIC_API_KEY is not set" >&2; exit 2; }
case "$SVC_URL" in https://*|http://localhost:*|http://127.0.0.1:*) ;; *) echo "--service must be https" >&2; exit 2 ;; esac
command -v jq >/dev/null || { echo "jq is needed (brew install jq)" >&2; exit 2; }

# The key travels in a header file, never on a command line that `ps` could show.
HDR=$(mktemp); chmod 600 "$HDR"; trap 'rm -f "$HDR"' EXIT
printf 'X-API-Key: %s\n' "$STATIC_API_KEY" > "$HDR"
api() {  # api METHOD PATH [JSON] -> body on stdout, fails on HTTP >= 400
  local method="$1" apipath="$2" body="${3:-}" out code
  out=$(mktemp)
  if [ -n "$body" ]; then
    code=$(curl -g -sS -m 90 -o "$out" -w '%{http_code}' -X "$method" "$SVC_URL$apipath" -H @"$HDR" -H 'Content-Type: application/json' --data-binary "$body")
  else
    code=$(curl -g -sS -m 90 -o "$out" -w '%{http_code}' -X "$method" "$SVC_URL$apipath" -H @"$HDR")
  fi
  if [ "$code" -ge 400 ]; then echo "$method $apipath failed ($code): $(head -c 300 "$out")" >&2; rm -f "$out"; return 1; fi
  cat "$out"; rm -f "$out"
}

echo "Waiting for $SVC_URL (a sleeping instance takes about a minute)…"
for i in {1..40}; do
  [ "$(curl -sS -m 20 -o /dev/null -w '%{http_code}' "$SVC_URL/healthz" 2>/dev/null || true)" = 204 ] && break
  [ "$i" = 40 ] && { echo "no answer from $SVC_URL/healthz" >&2; exit 1; }
  sleep 5
done

ISSUER=$(curl -sS -m 30 "$SVC_URL/.well-known/openid-configuration" | jq -r .issuer)
[ "$ISSUER" = "$LOGIN_URL" ] || { echo "The instance's APP_URL is $ISSUER, not $LOGIN_URL: fix APP_URL first." >&2; exit 1; }

USERS=$(api GET '/api/admin/users?pagination[limit]=100')
COUNT=$(printf '%s' "$USERS" | jq '(.data // .) | length')
EXISTING=$(printf '%s' "$USERS" | jq -r --arg u "$ADMIN_USER" '(.data // .)[] | select(.username == $u) | .id' | head -1)
if [ "$COUNT" != 0 ] && [ -z "$EXISTING" ]; then
  echo "This instance already has $COUNT account(s) and none is \"$ADMIN_USER\":" >&2
  printf '%s' "$USERS" | jq -r '(.data // .)[] | "  \(.username)  \(.email)  admin=\(.isAdmin)"' >&2
  echo "If you did not create them, someone else reached the setup page first: wipe the database and start again." >&2
  exit 1
fi

if [ -n "$EXISTING" ]; then
  USER_ID="$EXISTING"; echo "Administrator \"$ADMIN_USER\" exists already."
else
  USER_ID=$(api POST /api/admin/users "$(jq -n --arg u "$ADMIN_USER" --arg e "$ADMIN_EMAIL" --arg f "$ADMIN_FIRST" --arg l "$ADMIN_LAST" \
      '{username:$u, email:$e, firstName:$f, lastName:$l, displayName:(($f+" "+$l)|sub("^ +| +$";"")), isAdmin:true}')" | jq -r .id)
  echo "Administrator \"$ADMIN_USER\" created: the setup page is now closed."
fi

CALLBACK="$RELAY_URL/auth/callback"
CLIENTS=$(api GET '/api/admin/clients?pagination[limit]=100')
CLIENT_ID=$(printf '%s' "$CLIENTS" | jq -r --arg n "$CLIENT_NAME" '(.data // .)[] | select(.name == $n) | .id' | head -1)
SECRET=""
if [ -n "$CLIENT_ID" ]; then
  echo "OIDC client \"$CLIENT_NAME\" exists already (its secret cannot be read again; create a new one in the admin UI if it is lost)."
else
  CREATED=$(api POST /api/admin/clients "$(jq -n --arg n "$CLIENT_NAME" --arg cb "$CALLBACK" \
      '{name:$n, callbackURLs:[$cb], logoutCallbackURLs:[], isPublic:false, pkceEnabled:true, isGroupRestricted:false}')")
  CLIENT_ID=$(printf '%s' "$CREATED" | jq -r .id)
  SECRET=$(printf '%s' "$CREATED" | jq -r '.createdSecret.secret // empty')
  echo "OIDC client \"$CLIENT_NAME\" created, callback $CALLBACK, PKCE required."
fi

TOKEN=$(api POST "/api/admin/users/$USER_ID/one-time-access-token" "$(jq -n --arg id "$USER_ID" '{userId:$id, ttl:"1h"}')" | jq -r .token)

echo
echo "OIDC_ISSUER=$LOGIN_URL"
echo "OIDC_CLIENT_ID=$CLIENT_ID"
if [ -n "$SECRET" ]; then
  # Shown once. Kept out of files by default; pass it to relay/deploy.sh in the environment.
  echo "OIDC_CLIENT_SECRET=$SECRET"
fi
echo
echo "Now, in this order:"
echo "  1. Open this link once (valid one hour) and add a passkey under Settings; add a second one on another device:"
echo "       $LOGIN_URL/lc/$TOKEN"
echo "  2. Remove STATIC_API_KEY from the instance's environment and redeploy it."
echo "  3. Deploy the relay with the three values above."
