#!/usr/bin/env bash
# Deploys the Home server stack to the home host (uCore, user core) over SSH, idempotently:
# Quadlet units and settings from hosts/home/, podman secrets from hosts/home/secrets/, then
# daemon-reload, start (restart only what changed) and a health check. Needs no Ansible and no
# Python on the host. Never prints or logs a secret; secrets travel on ssh's stdin.
#
#   scripts/deploy-home.sh              deploy
#   scripts/deploy-home.sh --init-secrets   first make the generated secrets that are missing
#   scripts/deploy-home.sh --local ...  the laptop instead of the host (deploy-home-local.sh, RUNBOOK "Testing on the laptop")
#   scripts/deploy-home.sh --check      validate hosts/home/ locally, touch nothing
#   scripts/deploy-home.sh --force-keys allow replacing home-data-key / home-secret-key (data loss)
#
# HOME_SSH (default core@home) names the host. RUNBOOK.md, "Home server on uCore".
# shellcheck disable=SC2029,SC2016
set -euo pipefail

# The laptop as the server: deploy-home.sh --local [options] is deploy-home-local.sh.
if [ "${1:-}" = --local ]; then shift; exec "$(dirname "$0")/deploy-home-local.sh" "$@"; fi

here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"
host_dir="$root/hosts/home"
secrets_dir="$host_dir/secrets"
target="${HOME_SSH:-core@home}"
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=15)

init=0 check=0 force_keys=0
for arg in "$@"; do
  case "$arg" in
    --init-secrets) init=1 ;;
    --check) check=1 ;;
    --force-keys) force_keys=1 ;;
    *) echo "usage: deploy-home.sh [--init-secrets] [--check] [--force-keys]" >&2; exit 64 ;;
  esac
done

log() { printf 'deploy-home: %s\n' "$*"; }
die() { printf 'deploy-home: FAILED: %s\n' "$*" >&2; exit 1; }
remote() { ssh "${ssh_opts[@]}" "$target" "$@"; }

# Secrets: file in hosts/home/secrets/ -> podman secret. Required unless marked optional;
# "gen" ones are made by --init-secrets (hex, so they fit a URL).
generated=(secret-key data-key postgres-password valkey-password)
required=(secret-key data-key smtp-password postgres-password valkey-password)

make_secret() { # make_secret <file>: 32 random bytes, base64 (the keys) or hex (the passwords)
  local name="$1" file="$secrets_dir/$1"
  [ -e "$file" ] && return 0
  umask 077
  case "$name" in
    secret-key | data-key) head -c 32 /dev/urandom | base64 | tr -d '\n' >"$file" ;;
    *) head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$file" ;;
  esac
  log "made hosts/home/secrets/$name"
}

if [ "$init" = 1 ]; then
  mkdir -p "$secrets_dir"
  for name in "${generated[@]}"; do make_secret "$name"; done
fi

# ---- local checks (also --check) ----
[ -f "$host_dir/home.env" ] || die "hosts/home/home.env is missing (copy home.env.example and edit it)"
grep -q 'example\.com\|example-tailnet' "$host_dir/home.env" && die "hosts/home/home.env still holds example values"
[ -f "$host_dir/vaultwarden.env" ] || die "hosts/home/vaultwarden.env is missing (copy vaultwarden.env.example and set the tailnet)"
grep -q '<tailnet>' "$host_dir/vaultwarden.env" && die "hosts/home/vaultwarden.env still holds <tailnet>"
for name in "${required[@]}"; do
  [ -s "$secrets_dir/$name" ] || die "hosts/home/secrets/$name is missing or empty (./scripts/deploy-home.sh --init-secrets makes all but smtp-password)"
done
for name in postgres-password valkey-password; do
  grep -Eqx '[A-Za-z0-9]{32,}' "$secrets_dir/$name" || die "hosts/home/secrets/$name must be 32+ letters and digits only (it goes into a URL)"
done
for name in secret-key data-key; do
  grep -Eqx '[A-Za-z0-9+/]{43}=' "$secrets_dir/$name" || die "hosts/home/secrets/$name must be base64 of 32 bytes"
done
[ "$(cat "$secrets_dir/secret-key")" != "$(cat "$secrets_dir/data-key")" ] || die "secret-key and data-key must differ"
for f in "$secrets_dir"/*; do
  [ -e "$f" ] || continue
  [ "$(stat -c %a "$f")" = 600 ] || chmod 600 "$f"
done
log "hosts/home/ is complete"
if [ "$check" = 1 ]; then
  gen=/usr/lib/systemd/system-generators/podman-system-generator
  if [ -x "$gen" ]; then
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    cp "$host_dir"/quadlet/* "$tmp/"
    QUADLET_UNIT_DIRS="$tmp" "$gen" --user --dryrun >/dev/null 2>"$tmp.err" || { cat "$tmp.err" >&2; die "Quadlet rejects the units"; }
    rm -f "$tmp.err"
    log "Quadlet accepts the units"
  fi
  exit 0
fi

# ---- the composite secrets (built here, never stored locally) ----
# name -> value, as shell functions so no value sits in a variable's name or the process list.
secret_value() {
  case "$1" in
    home-secret-key) cat "$secrets_dir/secret-key" ;;
    home-data-key) cat "$secrets_dir/data-key" ;;
    home-smtp-password) cat "$secrets_dir/smtp-password" ;;
    home-tmdb-read-token) cat "$secrets_dir/tmdb-read-token" ;;
    postgres-password) cat "$secrets_dir/postgres-password" ;;
    valkey-password) cat "$secrets_dir/valkey-password" ;;
    home-database-url) printf 'postgres://home:%s@postgres:5432/home' "$(cat "$secrets_dir/postgres-password")" ;;
    home-valkey-url) printf 'redis://:%s@valkey:6379/0' "$(cat "$secrets_dir/valkey-password")" ;;
  esac
}
secret_names=(home-secret-key home-data-key home-smtp-password postgres-password valkey-password home-database-url home-valkey-url)
[ -s "$secrets_dir/tmdb-read-token" ] && secret_names+=(home-tmdb-read-token)

digest() { # a salted digest of one secret's value, stored on the host to see what changed
  { printf '%s:' "$1"; secret_value "$1"; } | sha256sum | cut -d' ' -f1
}

# ---- the host ----
log "checking $target"
remote 'test "$(id -un)" != root' || die "$target must be the unprivileged user (core), not root"
remote 'loginctl show-user "$(id -un)" -p Linger --value' | grep -qx yes || die "linger is off for the user: sudo loginctl enable-linger \$USER on the host"
remote 'command -v podman >/dev/null' || die "podman is not on the host"
if ! remote 'nvidia-ctk cdi list 2>/dev/null' | grep -qx 'nvidia.com/gpu=all'; then
  die "no CDI spec for the GPU: on the host run sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml (RUNBOOK.md, first boot)"
fi
remote 'mkdir -p ~/.config/containers/systemd/home-server.container.d ~/.config/home ~/.config/systemd/user && chmod 700 ~/.config/home'
for d in movies shows; do
  remote "test -d /var/srv/media/$d" || die "/var/srv/media/$d does not exist (is the media disk mounted at /var/srv/media?)"
done
remote 'mkdir -p /var/srv/media/home-books /var/srv/media/backups/postgres'
remote 'test -w /var/srv/media/movies && test -w /var/srv/media/home-books && test -w /var/srv/media/backups/postgres' ||
  log "WARNING: the user cannot write /var/srv/media/movies, home-books or backups/postgres; sudo chown -R \$USER ... (Cinema uploads and the dumps need it)"

changed=0
state="$(remote 'cat ~/.config/home/deployed.state 2>/dev/null || true')"
new_state=""
note() { new_state+="$1 $2"$'\n'; }
old() { printf '%s' "$state" | sed -n "s/^$1 //p"; }

log "secrets"
existing="$(remote 'podman secret ls --format "{{.Name}}"')"
for name in "${secret_names[@]}"; do
  d="$(digest "$name")"
  note "secret:$name" "$d"
  if grep -qx "$name" <<<"$existing" && [ "$(old "secret:$name")" = "$d" ]; then continue; fi
  if grep -qx "$name" <<<"$existing" && [ -z "$(old "secret:$name")" ]; then
    log "secret $name already exists on the host with no record here: kept (replace it with podman secret rm $name)"
    continue
  fi
  case "$name" in
    home-secret-key | home-data-key)
      if grep -qx "$name" <<<"$existing" && [ "$force_keys" != 1 ]; then
        die "$name differs from the one on the host; replacing it locks out every user. Restore the old file, or pass --force-keys if the data is gone"
      fi ;;
  esac
  secret_value "$name" | remote "podman secret create --replace $name - >/dev/null"
  log "secret $name set"
  changed=1
done
# The optional TMDB token's unit drop-in follows its file.
if [ -s "$secrets_dir/tmdb-read-token" ]; then
  remote 'cat > ~/.config/containers/systemd/home-server.container.d/tmdb.conf' <"$host_dir/quadlet-optional/tmdb.conf"
else
  remote 'rm -f ~/.config/containers/systemd/home-server.container.d/tmdb.conf'
fi

log "units and settings"
units_hash="$(cd "$host_dir" && cat quadlet/* systemd/* home.env vaultwarden.env quadlet-optional/tmdb.conf | sha256sum | cut -d' ' -f1)"
note units "$units_hash"
if [ "$(old units)" != "$units_hash" ]; then changed=1; fi
(cd "$host_dir/quadlet" && tar -c .) | remote 'tar -x -C ~/.config/containers/systemd --no-same-owner'
(cd "$host_dir/systemd" && tar -c .) | remote 'tar -x -C ~/.config/systemd/user --no-same-owner'
remote 'cat > ~/.config/home/home.env && chmod 600 ~/.config/home/home.env' <"$host_dir/home.env"
remote 'cat > ~/.config/home/vaultwarden.env && chmod 600 ~/.config/home/vaultwarden.env' <"$host_dir/vaultwarden.env"

log "daemon-reload and start"
remote 'systemctl --user daemon-reload'
action=start
[ "$changed" = 1 ] && action=restart
# Dependencies first; the backup is a timer.
remote "systemctl --user $action postgres.service valkey.service" || die "postgres or valkey did not start (journalctl --user -u postgres)"
remote "systemctl --user $action vaultwarden.service" || die "vaultwarden did not start (journalctl --user -u vaultwarden)"
remote "systemctl --user $action home-server.service" || die "home-server did not start: if the image pull is denied, podman login ghcr.io on the host (journalctl --user -u home-server)"
remote 'systemctl --user enable --now postgres-backup.timer vaultwarden-backup.timer podman-auto-update.timer' >/dev/null

log "health"
ok=0
for _ in $(seq 1 30); do
  if remote 'curl -fsS --max-time 5 http://127.0.0.1:8080/healthz >/dev/null' 2>/dev/null; then ok=1; break; fi
  sleep 5
done
[ "$ok" = 1 ] || die "http://127.0.0.1:8080/healthz does not answer on the host (journalctl --user -u home-server)"
remote 'podman exec postgres pg_isready -U home -d home' >/dev/null || die "postgres is not ready"
remote 'podman healthcheck run valkey' >/dev/null || die "valkey is not healthy"
remote 'curl -fsS --max-time 5 http://127.0.0.1:8222/alive >/dev/null' || die "vaultwarden does not answer on the host (journalctl --user -u vaultwarden)"
log "home-server, postgres, valkey and vaultwarden are healthy"

# tailscale serve: the tailnet address, HTTPS with the tailnet certificate. Idempotent.
if remote 'tailscale serve --bg --https=443 http://127.0.0.1:8080' >/dev/null 2>&1; then
  log "tailscale serve is on: $(remote 'tailscale serve status 2>/dev/null | head -n 1' || true)"
else
  log "WARNING: tailscale serve could not be set (run once on the host: sudo tailscale set --operator=\$USER, then deploy again)"
fi
# The password vault on its own HTTPS port of the same name (443 is home-server's).
remote 'tailscale serve --bg --https=8443 http://127.0.0.1:8222' >/dev/null 2>&1 || log "WARNING: tailscale serve for the vault (port 8443) could not be set"

printf '%s' "$new_state" | remote 'cat > ~/.config/home/deployed.state && chmod 600 ~/.config/home/deployed.state'
log "done"
