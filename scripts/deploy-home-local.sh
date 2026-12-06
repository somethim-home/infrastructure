#!/usr/bin/env bash
# The laptop as the Home server while the real one is down: the same Quadlet setup as
# hosts/home/, as rootless Podman user units under ~/.config/containers/systemd/ (hosts/home-local/).
# Differs only where it must: image built locally, no GPU, ~/Media folders, and the one entry point,
# home-local-traefik, on the loopback: http://localhost:18080 (Home) and 127.0.0.1:8222 (the vault, for
# the laptop's `tailscale serve`). Nothing else publishes a port.
# Also reachable as `deploy-home.sh --local ...`. RUNBOOK.md, "Testing on the laptop".
#
#   deploy-home-local.sh [--build] [--init-secrets]   install units, make missing secrets, start, check health
#   deploy-home-local.sh --stop | --start             stop / start Home's services (the vault and Traefik stay)
#   deploy-home-local.sh --remove [--purge]           stop and remove units (--purge: also volumes and secrets = ALL DATA)
#
# MEDLEY_REPO (default ~/Projects/apps/medley) is built into localhost/home-server:dev
# through `heavy` (heavy.slice) with 6 jobs. HOME_LOCAL_OWNER_EMAIL sets the owner (first deploy).
# Secrets are generated into podman secrets and never printed. Needs no sudo.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
src="$(dirname "$here")/hosts/home-local"
units="$HOME/.config/containers/systemd"
conf="$HOME/.config/home-local"
repo="${MEDLEY_REPO:-$HOME/Projects/apps/medley}"
port=18080       # Home through home-local-traefik (home-local-traefik.container publishes it)
vault_port=8222  # the vault through home-local-traefik, for `tailscale serve`
vault_env="$HOME/.config/home/vaultwarden-local.env"
image=localhost/home-server:dev
services=(home-local-postgres home-local-valkey home-local-server)
secrets=(home-local-secret-key home-local-data-key home-local-postgres-password home-local-valkey-password home-local-database-url home-local-valkey-url)

log() { printf 'deploy-home-local: %s\n' "$*"; }
die() { printf 'deploy-home-local: FAILED: %s\n' "$*" >&2; exit 1; }

mode=deploy build=0 purge=0
for a in "$@"; do
  case "$a" in
    --build) build=1 ;;
    --init-secrets) ;; # secrets that are missing are always made; kept for parity with deploy-home.sh
    --stop) mode=stop ;; --start) mode=start ;; --remove) mode=remove ;; --purge) purge=1 ;;
    *) die "usage: deploy-home-local.sh [--build] [--init-secrets] | --stop | --start | --remove [--purge]" ;;
  esac
done
systemctl --user daemon-reload

case "$mode" in
  stop) systemctl --user stop "${services[@]/%/.service}"; log "stopped"; exit 0 ;;
  start) systemctl --user start home-local-postgres.service home-local-valkey.service home-local-server.service; log "started"; exit 0 ;;
  remove)
    systemctl --user stop "${services[@]/%/.service}" 2>/dev/null || true
    systemctl --user stop home-local-traefik.service home-local-vaultwarden.service 2>/dev/null || true
    rm -f "$units"/home-local-* "$conf"/home.env
    rm -rf "$conf"/traefik
    systemctl --user daemon-reload
    if [ "$purge" = 1 ]; then
      podman volume rm -f home-local-data home-local-postgres-data home-local-valkey-data >/dev/null || true
      podman secret rm "${secrets[@]}" >/dev/null 2>&1 || true
      podman network rm -f home-local-backend home-local-web home-local-edge >/dev/null 2>&1 || true
    fi
    log "removed the units"; [ "$purge" = 1 ] && log "purged volumes, secrets and networks"; exit 0 ;;
esac

command -v podman >/dev/null || die "podman is not installed"
[ "$(id -u)" != 0 ] || die "run as your own user, not root"

# ---- secrets: only the missing ones; composite URLs only when the passwords are new ----
have="$(podman secret ls --format '{{.Name}}')"
has() { grep -qx "$1" <<<"$have"; }
mk() { podman secret create "$1" - >/dev/null; log "secret $1 made"; } # value on stdin
b64() { head -c 32 /dev/urandom | base64 | tr -d '\n'; }
hex() { head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'; }
has home-local-secret-key || b64 | mk home-local-secret-key
has home-local-data-key || b64 | mk home-local-data-key
if ! has home-local-postgres-password; then
  pw="$(hex)"; printf %s "$pw" | mk home-local-postgres-password
  printf 'postgres://home:%s@home-local-postgres:5432/home' "$pw" | podman secret create --replace home-local-database-url - >/dev/null
  log "secret home-local-database-url made"
fi
if ! has home-local-valkey-password; then
  pw="$(hex)"; printf %s "$pw" | mk home-local-valkey-password
  printf 'redis://:%s@home-local-valkey:6379/0' "$pw" | podman secret create --replace home-local-valkey-url - >/dev/null
  log "secret home-local-valkey-url made"
fi
unset pw
for s in "${secrets[@]}"; do podman secret exists "$s" || die "secret $s is missing (a half-made set: --remove --purge, then deploy again)"; done

# ---- image ----
if [ "$build" = 1 ] || ! podman image exists "$image"; then
  [ -f "$repo/deploy/home-server.Containerfile" ] || die "MEDLEY_REPO=$repo has no deploy/home-server.Containerfile"
  log "building $image from $repo (long the first time)"
  (cd "$repo" && heavy podman build --format docker \
    -f deploy/home-server.Containerfile --build-arg CARGO_BUILD_JOBS=6 -t "$image" .)
fi

# ---- folders, settings, units ----
mkdir -p "$HOME/Media/Movies" "$HOME/Media/Shows" "$HOME/Media/Books" "$HOME/.local/share/home-server/books" "$HOME/.local/share/home-server/photo-uploads" "$HOME/.local/share/home-server/file-uploads" "$units" "$conf/traefik"
chmod 700 "$conf"
if [ ! -f "$conf/home.env" ]; then
  umask 077
  cat >"$conf/home.env" <<EOF
# Local test settings, no secrets. Edit, then: deploy-home-local.sh --start (or restart the unit).
HOME_OWNER_EMAIL=${HOME_LOCAL_OWNER_EMAIL:-owner@home.localhost}
HOME_PUBLIC_ORIGIN=http://localhost:$port
HOME_SERVER_ADDR=0.0.0.0:8080
HOME_DATA_DIR=/data
# Behind home-local-traefik: the client's address is the last X-Forwarded-For entry.
HOME_TRUST_FORWARDED_FOR=1
# No SMTP: mail (setup and sign-in links) goes to the log: journalctl --user -u home-local-server
HOME_MAILER=log
HOME_MEDIA_FILMS=/media/films
HOME_MEDIA_SERIES=/media/series
HOME_MEDIA_CACHE=/data/media-cache
HOME_MEDIA_HWACCEL=cpu
HOME_MEDIA_TRANSCODES=1
HOME_MEDIA_TIMEZONE=Europe/Berlin
HOME_BOOKS_LIBRARY=/books
HOME_BOOKS_SHELF=/shelf
EOF
  log "wrote $conf/home.env"
fi
# The vault is in daily use: it restarts only when its unit changed.
vault_changed=0
cmp -s "$src/quadlet/home-local-vaultwarden.container" "$units/home-local-vaultwarden.container" || vault_changed=1
cp "$src"/traefik/traefik.yml "$src"/traefik/dynamic.yml "$conf/traefik/"
cp "$src"/quadlet/* "$units"/
cp "$src"/quadlet-extra/home-local-* "$units"/ 2>/dev/null || true
systemctl --user daemon-reload
systemctl --user cat home-local-server.service >/dev/null 2>&1 || die "Quadlet rejected the units (/usr/lib/systemd/system-generators/podman-system-generator --user --dryrun)"

systemctl --user start home-local-postgres.service home-local-valkey.service || die "postgres or valkey did not start (journalctl --user -u home-local-postgres)"
systemctl --user restart home-local-server.service || die "home-server did not start (journalctl --user -u home-local-server)"
if [ -f "$vault_env" ] && [ "$vault_changed" = 1 ]; then
  systemctl --user restart home-local-vaultwarden.service || die "the vault did not start (journalctl --user -u home-local-vaultwarden)"
fi
# Last: it takes the ports the apps held before they moved behind it.
systemctl --user restart home-local-traefik.service || die "traefik did not start (journalctl --user -u home-local-traefik)"
healthy=0
for _ in $(seq 1 30); do
  curl -fsS --max-time 5 "http://localhost:$port/healthz" >/dev/null 2>&1 && { healthy=1; break; }
  sleep 2
done
[ "$healthy" = 1 ] || die "http://localhost:$port/healthz does not answer through home-local-traefik (journalctl --user -u home-local-server -u home-local-traefik)"
log "healthy: http://localhost:$port"
if [ -f "$vault_env" ]; then
  curl -fsS --max-time 5 "http://127.0.0.1:$vault_port/alive" >/dev/null 2>&1 ||
    die "the vault does not answer on 127.0.0.1:$vault_port through home-local-traefik (journalctl --user -u home-local-vaultwarden -u home-local-traefik)"
  log "healthy: the vault on 127.0.0.1:$vault_port (tailscale serve)"
fi
