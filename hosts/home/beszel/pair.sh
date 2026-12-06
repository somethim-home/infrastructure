#!/bin/sh
# Run by beszel-pair.container (curl's image, sh): the owner's login makes the agent's token the owner's permanent
# universal token, so the agent is added on its first connection; the hub's public key goes into the agent's volume
# (/agent/hub.pub) for the agent to check the hub with. Prints no secret. HUB_URL, BESZEL_HUB_USER_EMAIL: beszel.env;
# OWNER_PASSWORD, AGENT_TOKEN: podman secrets.
set -eu
i=0
until [ "$(curl -s -o /dev/null -w '%{http_code}' "$HUB_URL/api/health")" = 200 ]; do
  i=$((i + 1))
  [ "$i" -lt 60 ] || { echo "beszel-pair: the hub did not answer within 2 minutes" >&2; exit 1; }
  sleep 2
done
field() { tr -d '\n' | sed -n "s/.*\"$1\": *\"\([^\"]*\)\".*/\1/p" | head -n 1; }
login="$(printf '{"identity":"%s","password":"%s"}' "$BESZEL_HUB_USER_EMAIL" "$OWNER_PASSWORD")"
auth="$(printf '%s' "$login" | curl -sS -f -H 'Content-Type: application/json' --data @- \
  "$HUB_URL/api/collections/users/auth-with-password" | field token)" ||
  { echo "beszel-pair: the hub refused the owner's login (beszel-password changed after the hub's first start?)" >&2; exit 1; }
[ -n "$auth" ] || { echo "beszel-pair: no session token in the hub's login answer" >&2; exit 1; }
curl -sS -f -o /dev/null -H @- "$HUB_URL/api/beszel/universal-token?enable=1&permanent=1&token=$AGENT_TOKEN" <<HDR
Authorization: $auth
HDR
key="$(curl -sS -f -H @- "$HUB_URL/api/beszel/info" <<HDR | field key
Authorization: $auth
HDR
)"
case "$key" in
  ssh-ed25519\ *) printf '%s\n' "$key" >/agent/hub.pub.tmp && mv -f /agent/hub.pub.tmp /agent/hub.pub ;;
  *) echo "beszel-pair: the hub returned no ed25519 public key" >&2; exit 1 ;;
esac
echo "beszel-pair: the agent's token is the owner's universal token; the hub's key is in place"
