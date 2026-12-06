#!/usr/bin/env bash
# Deploys the Home server stack to the home host (uCore, user core) over SSH, idempotently:
# Quadlet units, Traefik's files and settings from hosts/home/, podman secrets from hosts/home/secrets/,
# then daemon-reload, start (restart only what changed), the DNS records of the app names (Cloudflare's
# API, A records to the host's tailnet address) and a health check through Traefik, the one entry
# point. Needs no Ansible and no Python on the host. Never prints or logs a secret; secrets travel on
# ssh's stdin (to the host) or a file descriptor (to Cloudflare).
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
generated=(secret-key data-key postgres-password valkey-password beszel-password beszel-agent-token)
required=(secret-key data-key smtp-password postgres-password valkey-password cloudflare-dns-token beszel-password beszel-agent-token)
# Traefik's published port: the template's TAILNET_IP becomes the host's `tailscale ip -4`.
publish_conf="$host_dir/traefik/publish.conf"
tailnet_ip_mark=TAILNET_IP
check_ip=100.64.0.1 # a stand-in address for --check's dry run
https_port=443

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
[ -f "$host_dir/vaultwarden.env" ] || die "hosts/home/vaultwarden.env is missing (copy vaultwarden.env.example)"
[ -f "$host_dir/ollama.env" ] || die "hosts/home/ollama.env is missing (copy ollama.env.example)"
# The app names, each set once: Home's public origin and the vault's DOMAIN. Traefik routes them, the DNS step
# points them at the host.
setting() { sed -n "s/^$2=//p" "$host_dir/$1" | tail -n 1; }
host_of() { local u="${1#https://}"; u="${u%%/*}"; printf '%s' "${u%%:*}"; } # https://name[:port][/path] -> name
home_origin="$(setting home.env HOME_PUBLIC_ORIGIN)"
vault_origin="$(setting vaultwarden.env DOMAIN)"
case "$home_origin" in https://?*) ;; *) die "HOME_PUBLIC_ORIGIN in hosts/home/home.env must be https://<name>" ;; esac
case "$vault_origin" in https://?*) ;; *) die "DOMAIN in hosts/home/vaultwarden.env must be https://<name>" ;; esac
home_host="$(host_of "$home_origin")"
vault_host="$(host_of "$vault_origin")"
[ "$home_host" != "$vault_host" ] || die "Home and the vault need two different names (HOME_PUBLIC_ORIGIN, DOMAIN)"
case "$home_host$vault_host" in *.ts.net*) die "the app names are tailnet names; they are names under your domain now (RUNBOOK.md, \"The entry point\")" ;; esac
# Ollama: home-server finds it at HOME_OLLAMA_URL; Ollama listens on OLLAMA_HOST. One port, set in both.
port_of() { local u="${1%/}"; [[ "$u" =~ :([0-9]+)$ ]] && printf '%s' "${BASH_REMATCH[1]}"; } # ...:<port>[/] -> port
ollama_url="$(setting home.env HOME_OLLAMA_URL)"
ollama_port="$(port_of "$(setting ollama.env OLLAMA_HOST)")" || die "OLLAMA_HOST in hosts/home/ollama.env must end in :<port>"
[ "$(port_of "$ollama_url")" = "$ollama_port" ] || die "HOME_OLLAMA_URL in hosts/home/home.env must be http://ollama:$ollama_port (OLLAMA_HOST's port)"
# The monitor (Beszel): a path of Home's name. The hub's settings (beszel.env) are made from home.env here.
monitor_path="$(setting home.env HOME_MONITOR_PATH)"
monitor_hub_url="$(setting home.env HOME_MONITOR_HUB_URL)"
[[ "$monitor_path" =~ ^/[a-z0-9-]+$ ]] || die "HOME_MONITOR_PATH in hosts/home/home.env must be one path part, like /monitor"
case "$monitor_hub_url" in http://?*) ;; *) die "HOME_MONITOR_HUB_URL in hosts/home/home.env must be http://<container>:<port>" ;; esac
beszel_env() { # the hub's, the pairing job's and the agent's settings; no secret
  printf 'BESZEL_HUB_APP_URL=%s\nBESZEL_HUB_USER_EMAIL=%s\nHUB_URL=%s\n' "${home_origin%/}$monitor_path" "$(setting home.env HOME_OWNER_EMAIL)" "$monitor_hub_url"
}
for name in "${required[@]}"; do
  [ -s "$secrets_dir/$name" ] || die "hosts/home/secrets/$name is missing or empty (./scripts/deploy-home.sh --init-secrets makes all but smtp-password and cloudflare-dns-token)"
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
    mkdir "$tmp/traefik.container.d"
    sed "s/$tailnet_ip_mark/$check_ip/" "$publish_conf" >"$tmp/traefik.container.d/publish.conf"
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
    cloudflare-dns-token) cat "$secrets_dir/cloudflare-dns-token" ;;
    beszel-password) cat "$secrets_dir/beszel-password" ;;
    beszel-agent-token) cat "$secrets_dir/beszel-agent-token" ;;
    postgres-password) cat "$secrets_dir/postgres-password" ;;
    valkey-password) cat "$secrets_dir/valkey-password" ;;
    home-database-url) printf 'postgres://home:%s@postgres:5432/home' "$(cat "$secrets_dir/postgres-password")" ;;
    home-valkey-url) printf 'redis://:%s@valkey:6379/0' "$(cat "$secrets_dir/valkey-password")" ;;
  esac
}
secret_names=(home-secret-key home-data-key home-smtp-password postgres-password valkey-password home-database-url home-valkey-url cloudflare-dns-token beszel-password beszel-agent-token)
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
for tool in jq curl; do command -v "$tool" >/dev/null || die "$tool is needed here (the DNS step)"; done
# Rootless Podman binds 443 only when the host allows it (hosts/home/sysctl/, once as root).
[ "$(remote 'sysctl -n net.ipv4.ip_unprivileged_port_start')" -le "$https_port" ] ||
  die "the host does not let core bind $https_port: sudo install -m 644 hosts/home/sysctl/90-unprivileged-ports.conf to /etc/sysctl.d/ and sudo sysctl --system (RUNBOOK.md, \"Install, once\")"
tailnet_ip="$(remote 'tailscale ip -4' | head -n 1)"
[[ "$tailnet_ip" =~ ^100\.[0-9.]+$ ]] || die "the host has no tailnet address (sudo tailscale up on the host)"
# tailscale serve would take 443 on the tailnet address before Traefik sees it (the setup before Traefik used it).
if remote 'tailscale serve status 2>/dev/null' | grep -q 'proxy'; then
  die "tailscale serve is still on: run sudo tailscale serve reset on the host (Traefik is the entry point now)"
fi
remote 'mkdir -p ~/.config/containers/systemd/home-server.container.d ~/.config/containers/systemd/traefik.container.d ~/.config/home/traefik ~/.config/home/beszel ~/.config/home ~/.config/systemd/user && chmod 700 ~/.config/home'
for d in movies shows; do
  remote "test -d /var/srv/media/$d" || die "/var/srv/media/$d does not exist (is the media disk mounted at /var/srv/media?)"
done
# .beszel: an empty folder of the media disk, so the monitor agent sees the disk's size and nothing on it.
remote 'mkdir -p /var/srv/media/home-books /var/srv/media/backups/postgres /var/srv/media/.beszel'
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
units_hash="$(cd "$host_dir" && { cat quadlet/* systemd/* traefik/* beszel/* home.env vaultwarden.env ollama.env quadlet-optional/tmdb.conf; echo "$tailnet_ip"; } | sha256sum | cut -d' ' -f1)"
note units "$units_hash"
if [ "$(old units)" != "$units_hash" ]; then changed=1; fi
(cd "$host_dir/quadlet" && tar -c .) | remote 'tar -x -C ~/.config/containers/systemd --no-same-owner'
(cd "$host_dir/systemd" && tar -c .) | remote 'tar -x -C ~/.config/systemd/user --no-same-owner'
(cd "$host_dir/traefik" && tar -c traefik.yml dynamic.yml) | remote 'tar -x -C ~/.config/home/traefik --no-same-owner'
sed "s/$tailnet_ip_mark/$tailnet_ip/" "$publish_conf" | remote 'cat > ~/.config/containers/systemd/traefik.container.d/publish.conf'
remote 'cat > ~/.config/home/home.env && chmod 600 ~/.config/home/home.env' <"$host_dir/home.env"
remote 'cat > ~/.config/home/vaultwarden.env && chmod 600 ~/.config/home/vaultwarden.env' <"$host_dir/vaultwarden.env"
remote 'cat > ~/.config/home/ollama.env && chmod 600 ~/.config/home/ollama.env' <"$host_dir/ollama.env"
beszel_env | remote 'cat > ~/.config/home/beszel.env && chmod 600 ~/.config/home/beszel.env'
(cd "$host_dir/beszel" && tar -c pair.sh) | remote 'tar -x -C ~/.config/home/beszel --no-same-owner'

log "daemon-reload and start"
remote 'systemctl --user daemon-reload'
action=start
[ "$changed" = 1 ] && action=restart
# Dependencies first; the backup is a timer.
remote "systemctl --user $action postgres.service valkey.service" || die "postgres or valkey did not start (journalctl --user -u postgres)"
remote "systemctl --user $action vaultwarden.service" || die "vaultwarden did not start (journalctl --user -u vaultwarden)"
remote "systemctl --user $action ollama.service" || die "ollama did not start (journalctl --user -u ollama)"
remote "systemctl --user $action snowflake.service" || die "snowflake did not start (journalctl --user -u snowflake)"
# The monitor: the agent's read-only window on Podman needs the user's Podman socket.
remote 'systemctl --user enable --now podman.socket' >/dev/null
remote "systemctl --user $action beszel.service beszel-socket-proxy.service" || die "the monitor hub or its socket proxy did not start (journalctl --user -u beszel -u beszel-socket-proxy)"
remote "systemctl --user $action beszel-pair.service" || die "beszel-pair failed (journalctl --user -u beszel-pair)"
remote "systemctl --user $action beszel-agent.service" || die "beszel-agent did not start (journalctl --user -u beszel-agent)"
remote "systemctl --user $action home-server.service" || die "home-server did not start: if the image pull is denied, podman login ghcr.io on the host (journalctl --user -u home-server)"
remote "systemctl --user $action traefik.service" || die "traefik did not start (journalctl --user -u traefik)"
remote 'systemctl --user enable --now postgres-backup.timer vaultwarden-backup.timer podman-auto-update.timer' >/dev/null

# ---- DNS: each app name is an A record (DNS only, not proxied) to the host's tailnet address ----
# Off the tailnet that address leads nowhere. Created when missing, corrected when it differs, else left.
cf() { # cf <method> <path> [json]: Cloudflare's API; the token goes in on a file descriptor, never a command line
  curl -fsS --max-time 20 -X "$1" -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$secrets_dir/cloudflare-dns-token")") \
    -H 'Content-Type: application/json' ${3:+--data "$3"} "https://api.cloudflare.com/client/v4$2"
}
dns_record() { # dns_record <name>
  local name="$1" zone_id rec body
  zone_id="$(cf GET '/zones?per_page=50' | jq -r --arg n "$name" '[.result[] | select(.name as $z | $n == $z or ($n | endswith("." + $z)))][0].id // empty')" ||
    die "Cloudflare refused the token (hosts/home/secrets/cloudflare-dns-token; RUNBOOK.md, \"The entry point\")"
  [ -n "$zone_id" ] || die "the Cloudflare token sees no zone for $name (it needs Zone Read and DNS Edit on that zone)"
  rec="$(cf GET "/zones/$zone_id/dns_records?type=A&name=$name" | jq -c '.result[0] // empty')" || die "Cloudflare: cannot read the records of $name"
  body="$(jq -nc --arg n "$name" --arg ip "$tailnet_ip" '{type: "A", name: $n, content: $ip, proxied: false, ttl: 1, comment: "tailnet only: Traefik on the home server (scripts/deploy-home.sh)"}')"
  if [ -z "$rec" ]; then
    cf POST "/zones/$zone_id/dns_records" "$body" >/dev/null || die "Cloudflare: cannot create the record of $name"
    log "DNS $name: created"
  elif [ "$(jq -r '"\(.content) \(.proxied)"' <<<"$rec")" != "$tailnet_ip false" ]; then
    cf PUT "/zones/$zone_id/dns_records/$(jq -r .id <<<"$rec")" "$body" >/dev/null || die "Cloudflare: cannot update the record of $name"
    log "DNS $name: corrected to the tailnet address"
  fi
}
log "DNS"
for name in "$home_host" "$vault_host"; do dns_record "$name"; done

log "health"
ok=0
for _ in $(seq 1 30); do
  if remote 'podman healthcheck run home-server' >/dev/null 2>&1; then ok=1; break; fi
  sleep 5
done
[ "$ok" = 1 ] || die "home-server is not healthy (journalctl --user -u home-server)"
remote 'podman exec postgres pg_isready -U home -d home' >/dev/null || die "postgres is not ready"
remote 'podman healthcheck run valkey' >/dev/null || die "valkey is not healthy"
remote 'podman healthcheck run vaultwarden' >/dev/null || die "vaultwarden is not healthy (journalctl --user -u vaultwarden)"
remote 'podman healthcheck run traefik' >/dev/null || die "traefik is not healthy (journalctl --user -u traefik)"
remote 'podman healthcheck run ollama' >/dev/null || die "ollama is not healthy (journalctl --user -u ollama)"
# Ollama runs without the GPU when CDI fails, only slowly: a warning, not a stop.
remote "podman logs ollama 2>&1 | grep -qi 'inference compute.*library=cuda'" ||
  log "WARNING: ollama found no CUDA GPU (podman logs ollama; nvidia-ctk cdi list on the host)"
# Snowflake has no shell for a health command: its unit must be running.
remote 'systemctl --user is-active --quiet snowflake.service' || die "snowflake is not running (journalctl --user -u snowflake)"
remote 'podman healthcheck run beszel' >/dev/null || die "the monitor hub is not healthy (journalctl --user -u beszel)"
remote 'podman healthcheck run beszel-agent' >/dev/null || die "the monitor agent is not healthy (journalctl --user -u beszel-agent)"
# Through the entry point, as a tailnet device sees it: the name, a trusted certificate, the app behind it. The first
# certificate can take a few minutes (DNS-01).
through_traefik() { # through_traefik <name> <path>
  remote "curl -fsS --max-time 10 -o /dev/null --resolve '$1:$https_port:$tailnet_ip' 'https://$1:$https_port$2'" 2>/dev/null
}
wait_through_traefik() { # wait_through_traefik <name> <path>
  for _ in $(seq 1 60); do
    through_traefik "$1" "$2" && return 0
    sleep 5
  done
  die "https://$1$2 does not answer through Traefik with a trusted certificate (journalctl --user -u traefik: a refused token, a missing route)"
}
wait_through_traefik "$home_host" /healthz
wait_through_traefik "$vault_host" /alive
wait_through_traefik "$home_host" "$monitor_path/api/health"
log "home-server, postgres, valkey, vaultwarden, ollama, snowflake, the monitor and traefik are healthy; https://$home_host, https://$home_host$monitor_path and https://$vault_host answer"

printf '%s' "$new_state" | remote 'cat > ~/.config/home/deployed.state && chmod 600 ~/.config/home/deployed.state'
log "done"
