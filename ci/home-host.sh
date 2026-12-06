#!/usr/bin/env bash
# Tests the home host's deploy files (hosts/home, scripts/deploy-home.sh) without a host: the
# Quadlet generator over the units, the invariants that keep the backend private, and
# deploy-home.sh --check against generated throwaway secrets. Touches no host, no ssh.
#
#   bash ci/home-host.sh
#
# Prints "ok   ..." per case and stops with "FAIL ..." on the first failure.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"
q="$root/hosts/home/quadlet"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL $*"; exit 1; }
ok() { echo "ok   $*"; }

# Ports: home-server and the vault on the loopback only; nothing else publishes.
[ "$(grep -h '^PublishPort=' "$q"/* | sort -u | tr '\n' ' ')" = "PublishPort=127.0.0.1:8080:8080 PublishPort=127.0.0.1:8222:80 " ] || fail "something publishes a port besides 127.0.0.1:8080 and 127.0.0.1:8222"
# postgres and valkey: only the internal network.
for u in postgres valkey postgres-backup; do
  [ "$(grep -h '^Network=' "$q/$u.container")" = "Network=backend.network" ] || fail "$u is on a network besides backend"
done
grep -q '^Internal=true$' "$q/backend.network" || fail "the backend network is not internal"
# Pinned images, a digest for the two backend ones.
grep -hq '^Image=docker.io/library/postgres:18[.0-9]*-alpine@sha256:[0-9a-f]\{64\}$' "$q/postgres.container" || fail "postgres is not 18.x pinned by digest"
grep -hq '^Image=docker.io/valkey/valkey:[0-9.]*-alpine@sha256:[0-9a-f]\{64\}$' "$q/valkey.container" || fail "valkey is not pinned by digest"
grep -hq '^Image=docker.io/vaultwarden/server:[0-9.]*-alpine@sha256:[0-9a-f]\{64\}$' "$q/vaultwarden.container" || fail "vaultwarden is not pinned by digest"
grep -q '^Environment=SIGNUPS_ALLOWED=false$' "$q/vaultwarden.container" || fail "the vault lets anyone sign up"
# No password in a unit or in the example settings.
! grep -Eqi '(PASSWORD|KEY|TOKEN)=[^ ]' "$q"/*.container "$root/hosts/home/home.env.example" ||
  { grep -Ei '(PASSWORD|KEY|TOKEN)=' "$q"/*.container "$root/hosts/home/home.env.example" | grep -v '_FILE=\|PASSWORD_FILE\|^[^:]*:Secret=' && fail "a secret value is in a unit"; true; }
grep -q '^AddDevice=nvidia.com/gpu=all$' "$q/home-server.container" || fail "home-server has no GPU through CDI"
grep -q '^Volume=/var/srv/media/shows:/media/series:ro$' "$q/home-server.container" || fail "the series folder is not read only"
ok "ports, networks, pins and secrets as intended"

gen=/usr/lib/systemd/system-generators/podman-system-generator
if [ -x "$gen" ]; then
  mkdir "$work/units" && cp "$q"/* "$work/units/"
  mkdir "$work/units/home-server.container.d" && cp "$root/hosts/home/quadlet-optional/tmdb.conf" "$work/units/home-server.container.d/"
  QUADLET_UNIT_DIRS="$work/units" "$gen" --user --dryrun >"$work/q.log" 2>&1 || { cat "$work/q.log"; fail "Quadlet rejects the units"; }
  ! grep -q '^quadlet-generator.*\(Warning\|Error\)' "$work/q.log" || { cat "$work/q.log"; fail "Quadlet warns about the units"; }
  for s in home-server postgres valkey postgres-backup vaultwarden; do grep -q -- "---$s.service---" "$work/q.log" || fail "no $s.service generated"; done
  grep -q 'HOME_TMDB_READ_TOKEN_FILE' "$work/q.log" || fail "the TMDB drop-in did not merge"
  ok "Quadlet generates the five services"
else
  echo "skip Quadlet dry run: $gen is not installed"
fi

# deploy-home.sh --check on a copy with throwaway secrets.
mkdir -p "$work/r/scripts" "$work/r/hosts/home/secrets"
cp "$root/scripts/deploy-home.sh" "$work/r/scripts/"
cp -r "$q" "$work/r/hosts/home/quadlet"
sed -e 's/example-tailnet/mytailnet/' -e 's/example\.com/mydomain.org/' "$root/hosts/home/home.env.example" >"$work/r/hosts/home/home.env"
sed -e 's/<tailnet>/mytailnet/' "$root/hosts/home/vaultwarden.env.example" >"$work/r/hosts/home/vaultwarden.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed without secrets"; fi
printf 'smtp-pass-123456' >"$work/r/hosts/home/secrets/smtp-password"
bash "$work/r/scripts/deploy-home.sh" --init-secrets --check >"$work/c.log" 2>&1 || { cat "$work/c.log"; fail "--init-secrets --check failed"; }
for f in secret-key data-key postgres-password valkey-password; do [ -s "$work/r/hosts/home/secrets/$f" ] || fail "$f was not made"; done
[ "$(stat -c %a "$work/r/hosts/home/secrets/data-key")" = 600 ] || fail "a secret is not 0600"
! grep -rqF "$(cat "$work/r/hosts/home/secrets/postgres-password")" "$work/c.log" || fail "a secret reached the output"
ok "deploy-home.sh --check, --init-secrets, and no secret in the output"
