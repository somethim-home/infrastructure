#!/usr/bin/env bash
# Deploys the Home server stack to the home host (uCore, user core) over SSH, idempotently:
# Quadlet units, Traefik's files and settings from hosts/home/, podman secrets from hosts/home/secrets/,
# then daemon-reload, start (restart only what changed), the DNS records of the app names (Cloudflare's
# API, A records to the host's tailnet address; the public Send page's name a CNAME to its Cloudflare Tunnel) and a
# health check through Traefik, the one entry point. Needs no Ansible and no Python on the host. Never prints or logs a secret; secrets travel on
# ssh's stdin (to the host) or a file descriptor (to Cloudflare).
#
#   scripts/deploy-home.sh              deploy
#   scripts/deploy-home.sh --init-secrets   first make the generated secrets that are missing
#   scripts/deploy-home.sh --local ...  the laptop instead of the host (deploy-home-local.sh, RUNBOOK "Testing on the laptop")
#   scripts/deploy-home.sh --check      validate hosts/home/ locally, touch nothing
#   scripts/deploy-home.sh --force-keys allow replacing home-data-key / home-secret-key (data loss)
#   scripts/deploy-home.sh --verify-sources [study|atlas|learning|all]   the gate: check the content sources, print the report
#   scripts/deploy-home.sh --content [study|atlas|learning|all]          then start the content download (default: all)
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
# The content disk (Study, Atlas, Learning; RUNBOOK.md, "The content disk"). Its two system units sit in
# hosts/home/systemd/ but go to /etc/systemd/system/ (sudo), not to the user's units; the mount unit's two marks are
# filled from CONTENT_DISK_UUID.
content_dir=/var/mnt/content
content_root=/content # in the containers (HOME_CONTENT_ROOT)
content_marker=.hearth-content
content_marker_text='hearth-content 1'
content_places=(study atlas learning)
content_all=all
content_mount_unit=var-mnt-content.mount
content_online_unit=hearth-content-online.service
content_uuid_mark=CONTENT_DISK_UUID
content_device_mark=CONTENT_DISK_DEVICE
content_fetch_unit=home-content-fetch # a template: home-content-fetch@<place>.service
content_staging=.config/home/content-units # under the user's home on the host, for sudo to install from
content_download_unit="content-download-network.service" # Quadlet's unit of content-download.network
app_uid=65532 # home-server's user (home-server.container's User=), also home-content-fetch's

init=0 check=0 force_keys=0 verify_place="" fetch_place=""
usage="usage: deploy-home.sh [--init-secrets] [--check] [--force-keys] | --verify-sources [${content_places[*]// /|}|$content_all] | --content [...]"
while [ $# -gt 0 ]; do
  case "$1" in
    --init-secrets) init=1 ;;
    --check) check=1 ;;
    --force-keys) force_keys=1 ;;
    --verify-sources | --content)
      flag="$1" place="$content_all"
      if [[ -n "${2:-}" && " ${content_places[*]} $content_all " == *" $2 "* ]]; then place="$2"; shift; fi
      if [ "$flag" = --verify-sources ]; then verify_place="$place"; else fetch_place="$place"; fi ;;
    *) echo "$usage" >&2; exit 64 ;;
  esac
  shift
done
[ -z "$verify_place" ] || [ -z "$fetch_place" ] || { echo "deploy-home: --verify-sources and --content are two steps: read the report first" >&2; exit 64; }

log() { printf 'deploy-home: %s\n' "$*"; }
die() { printf 'deploy-home: FAILED: %s\n' "$*" >&2; exit 1; }
remote() { ssh "${ssh_opts[@]}" "$target" "$@"; }

# Secrets: file in hosts/home/secrets/ -> podman secret. Required unless marked optional;
# "gen" ones are made by --init-secrets (hex, so they fit a URL).
generated=(secret-key data-key postgres-password valkey-password beszel-password beszel-agent-token)
required=(secret-key data-key smtp-password postgres-password valkey-password cloudflare-dns-token beszel-password beszel-agent-token)
# HOME_MAILER=log writes mail to the log and sends none: the SMTP password is then not needed, and its podman secret
# (home-server.container mounts it) holds this stand-in.
mailer_log=log
smtp_unused=unused-mailer-is-log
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
[ -f "$host_dir/llama.env" ] || die "hosts/home/llama.env is missing (copy llama.env.example)"
[ -f "$host_dir/ntfy.env" ] || die "hosts/home/ntfy.env is missing (copy ntfy.env.example)"
# The app names, each set once: Home's public origin and the vault's DOMAIN. Traefik routes them, the DNS step
# points them at the host.
setting() { sed -n "s/^$2=//p" "$host_dir/$1" | tail -n 1; }
host_of() { local u="${1#https://}"; u="${u%%/*}"; printf '%s' "${u%%:*}"; } # https://name[:port][/path] -> name
home_origin="$(setting home.env HOME_PUBLIC_ORIGIN)"
vault_origin="$(setting vaultwarden.env DOMAIN)"
send_origin="$(setting vaultwarden.env SEND_ORIGIN)" # the public Send page (RUNBOOK.md, "Sharing from the vault (Send)")
push_origin="$(setting ntfy.env NTFY_BASE_URL)" # push to phones (RUNBOOK.md, "Push to phones")
[[ "$push_origin" =~ ^https://[a-z0-9.-]+$ ]] || die "NTFY_BASE_URL in hosts/home/ntfy.env must be https://<name> (ntfy.env.example)"
[ "$(setting home.env HOME_PUSH_URL)" = "$push_origin" ] || die "HOME_PUSH_URL in hosts/home/home.env must be NTFY_BASE_URL of ntfy.env"
case "$home_origin" in https://?*) ;; *) die "HOME_PUBLIC_ORIGIN in hosts/home/home.env must be https://<name>" ;; esac
case "$vault_origin" in https://?*) ;; *) die "DOMAIN in hosts/home/vaultwarden.env must be https://<name>" ;; esac
# The vault's mail (vaultwarden.container): the sender, an address of the owner's domain.
[[ "$(setting vaultwarden.env SMTP_FROM)" =~ ^[^@[:space:]]+@[a-z0-9.-]+$ ]] || die "SMTP_FROM in hosts/home/vaultwarden.env must be the vault's mail sender, like vault@<domain> (vaultwarden.env.example)"
[[ "$send_origin" =~ ^https://[a-z0-9.-]+$ ]] || die "SEND_ORIGIN in hosts/home/vaultwarden.env must be https://<name> (vaultwarden.env.example)"
home_host="$(host_of "$home_origin")"
vault_host="$(host_of "$vault_origin")"
send_host="$(host_of "$send_origin")"
push_host="$(host_of "$push_origin")"
[ "$home_host" != "$vault_host" ] || die "Home and the vault need two different names (HOME_PUBLIC_ORIGIN, DOMAIN)"
[ "$send_host" != "$vault_host" ] && [ "$send_host" != "$home_host" ] || die "the public Send page needs a name of its own (SEND_ORIGIN)"
case "$push_host" in "$home_host" | "$vault_host" | "$send_host") die "the push server needs a name of its own (NTFY_BASE_URL)" ;; esac
case "$home_host$vault_host$send_host$push_host" in *.ts.net*) die "the app names are tailnet names; they are names under your domain now (RUNBOOK.md, \"The entry point\")" ;; esac
# The language model: home-server finds llama-server at HOME_LLM_URL; llama-server listens on LLAMA_ARG_PORT. One
# port, set in both. The container name, the network, the volume's path and the curl image come from the units.
unit_value() { sed -n "s/^$2=//p" "$host_dir/quadlet/$1" | head -n 1; } # unit_value <unit file> <key>
llama_name="$(unit_value llama-server.container ContainerName)"
llama_net="$(unit_value llama.network NetworkName)"
llama_models_dir="$(unit_value llama-server.container Volume | sed -n 's/^llama-models\.volume:\([^:]*\).*/\1/p')"
curl_image="$(unit_value llama-model.container Image)"
llm_url="$(setting home.env HOME_LLM_URL)"
llm_url="${llm_url%/}"
llama_port="$(setting llama.env LLAMA_ARG_PORT)"
[[ "$llama_port" =~ ^[0-9]+$ ]] || die "LLAMA_ARG_PORT in hosts/home/llama.env must be a port number"
[ "$llm_url" = "http://$llama_name:$llama_port" ] || die "HOME_LLM_URL in hosts/home/home.env must be http://$llama_name:$llama_port (LLAMA_ARG_PORT's port)"
llm_alias="$(setting llama.env LLAMA_ARG_ALIAS)"
llm_model="$(setting llama.env LLAMA_ARG_MODEL)"
[[ "$llm_alias" =~ ^[A-Za-z0-9._-]+$ ]] || die "LLAMA_ARG_ALIAS in hosts/home/llama.env must be one name (letters, digits, . _ -)"
[[ "$llm_model" =~ ^$llama_models_dir/[A-Za-z0-9._-]+\.gguf$ ]] || die "LLAMA_ARG_MODEL in hosts/home/llama.env must be $llama_models_dir/<file>.gguf"
[[ "$(setting llama.env LLAMA_MODEL_REPO)" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || die "LLAMA_MODEL_REPO in hosts/home/llama.env must be <owner>/<repository>"
[[ "$(setting llama.env LLAMA_MODEL_REVISION)" =~ ^[0-9a-f]{40}$ ]] || die "LLAMA_MODEL_REVISION in hosts/home/llama.env must be a full commit hash (a pin, not a branch)"
[[ "$(setting llama.env LLAMA_MODEL_SIZE)" =~ ^[1-9][0-9]*$ ]] || die "LLAMA_MODEL_SIZE in hosts/home/llama.env must be the file's size in bytes"
[[ "$(setting llama.env LLAMA_MODEL_SHA256)" =~ ^[0-9a-f]{64}$ ]] || die "LLAMA_MODEL_SHA256 in hosts/home/llama.env must be the file's sha256 (64 hex digits)"
# The monitor (Beszel): a path of Home's name. The hub's settings (beszel.env) are made from home.env here.
monitor_path="$(setting home.env HOME_MONITOR_PATH)"
monitor_hub_url="$(setting home.env HOME_MONITOR_HUB_URL)"
[[ "$monitor_path" =~ ^/[a-z0-9-]+$ ]] || die "HOME_MONITOR_PATH in hosts/home/home.env must be one path part, like /monitor"
case "$monitor_hub_url" in http://?*) ;; *) die "HOME_MONITOR_HUB_URL in hosts/home/home.env must be http://<container>:<port>" ;; esac
beszel_env() { # the hub's, the pairing job's, the agent's and home-server's settings; no secret
  printf 'BESZEL_HUB_APP_URL=%s\nBESZEL_HUB_USER_EMAIL=%s\nHUB_URL=%s\n' "${home_origin%/}$monitor_path" "$(setting home.env HOME_OWNER_EMAIL)" "$monitor_hub_url"
  # home-server reads the hub for Admin → Server's status, as the owner's Beszel user (its password: beszel-password)
  printf 'HOME_BESZEL_URL=%s\nHOME_BESZEL_USER=%s\n' "$monitor_hub_url" "$(setting home.env HOME_OWNER_EMAIL)"
}
mailer="$(setting home.env HOME_MAILER)"
for name in "${required[@]}"; do
  [ "$name" = smtp-password ] && [ "$mailer" = "$mailer_log" ] && continue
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
# The public Send page's tunnel is optional: without its token the deploy leaves cloudflared out. The token is base64
# of {"a": account, "t": tunnel id, "s": secret}; the tunnel id names the DNS record's target.
tunnel_token="$secrets_dir/cloudflare-tunnel-token"
tunnel_id=""
if [ -s "$tunnel_token" ]; then
  tunnel_id="$(tr -d '\n' <"$tunnel_token" | base64 -d 2>/dev/null | jq -r '.t // empty' 2>/dev/null || true)"
  [[ "$tunnel_id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] ||
    die "hosts/home/secrets/cloudflare-tunnel-token is not a Cloudflare Tunnel token (RUNBOOK.md, \"Sharing from the vault (Send)\")"
fi
# The content disk: one UUID, or empty while there is no disk.
content_uuid="$(setting home.env CONTENT_DISK_UUID)"
[ -z "$content_uuid" ] || [[ "$content_uuid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] ||
  die "CONTENT_DISK_UUID in hosts/home/home.env must be the filesystem UUID of the content disk (lsblk -f), or empty"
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

# ---- the content gate and download (RUNBOOK.md, "The content disk"): only these steps, the units must be deployed ----
if [ -n "$verify_place$fetch_place" ]; then
  remote "systemctl --user cat $content_fetch_unit@$content_all.service" >/dev/null 2>&1 ||
    die "the content units are not on $target: run scripts/deploy-home.sh first"
  remote "mountpoint -q $content_dir" ||
    log "WARNING: $content_dir is not mounted: the content disk is not connected or CONTENT_DISK_UUID is not set (the free space is then the SSD's)"
  if [ -n "$verify_place" ]; then
    # As home-content-fetch@.container runs the image, with the content root read only. The report also goes to
    # /data/content/ in home-data, where the fetch looks for it.
    content_net="$(unit_value content-download.network NetworkName)"
    data_volume="$(unit_value home-data.volume VolumeName)"
    server_image="$(unit_value home-server.container Image)"
    log "verify-sources $verify_place: no download, a dry run against the pins (some minutes for learning)"
    remote "systemctl --user start $content_download_unit && podman run --rm --user $app_uid:$app_uid --read-only --cap-drop all \
      --security-opt no-new-privileges --security-opt label=disable --memory 1536m --tmpfs /tmp --network $content_net \
      -v $data_volume:/data -v $content_dir:$content_root:ro --env-file \$HOME/.config/home/home.env -e HOME_CONTENT_ROOT=$content_root \
      $server_image content $verify_place verify-sources" ||
      die "verify-sources $verify_place failed: the report above names the source (fix it, then run --verify-sources again)"
    log "verify-sources $verify_place passed. Read the report, then: scripts/deploy-home.sh --content $verify_place (within 24 hours)"
  else
    remote "systemctl --user start --no-block $content_fetch_unit@$fetch_place.service" || die "cannot start $content_fetch_unit@$fetch_place"
    log "content download of $fetch_place started (hours). Follow it: ssh $target journalctl --user -fu $content_fetch_unit@$fetch_place"
    log "it stops at once without a passed report of the last 24 hours (--verify-sources $fetch_place) or without the disk's marker"
  fi
  exit 0
fi

# ---- the composite secrets (built here, never stored locally) ----
# name -> value, as shell functions so no value sits in a variable's name or the process list.
secret_value() {
  case "$1" in
    home-secret-key) cat "$secrets_dir/secret-key" ;;
    home-data-key) cat "$secrets_dir/data-key" ;;
    home-smtp-password) if [ "$mailer" = "$mailer_log" ]; then printf '%s' "$smtp_unused"; else cat "$secrets_dir/smtp-password"; fi ;;
    home-tmdb-read-token) cat "$secrets_dir/tmdb-read-token" ;;
    cloudflare-dns-token) cat "$secrets_dir/cloudflare-dns-token" ;;
    cloudflare-tunnel-token) tr -d '\n' <"$tunnel_token" ;;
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
[ -n "$tunnel_id" ] && secret_names+=(cloudflare-tunnel-token)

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
remote 'mkdir -p ~/.config/containers/systemd/home-server.container.d ~/.config/containers/systemd/traefik.container.d ~/.config/home/traefik ~/.config/home/send-filter ~/.config/home/beszel ~/.config/home/llama ~/.config/home ~/.config/systemd/user && chmod 700 ~/.config/home'
for d in movies shows; do
  remote "test -d /var/srv/media/$d" || die "/var/srv/media/$d does not exist (is the media disk mounted at /var/srv/media?)"
done
# .beszel: an empty folder of the media disk, so the monitor agent sees the disk's size and nothing on it.
remote 'mkdir -p /var/srv/media/home-books /var/srv/media/backups/postgres /var/srv/media/.beszel'
# home-server mounts the content disk's mount point: it must exist, with the disk or without it (root's /var/mnt).
remote "test -d $content_dir || sudo -n mkdir -p $content_dir" ||
  die "$content_dir does not exist and sudo cannot make it: sudo mkdir -p $content_dir on the host"
# home-server runs as its user (app_uid) in core's default user namespace: it owns the folders it writes
# (Cinema's uploads, the books, the photo and file uploads). Only the folders: what it writes in them is its own.
# app_uid: at the top.
app_writes=(/var/srv/media/movies /var/srv/media/home-books /var/srv/media/photo-uploads /var/srv/media/files)
remote "mkdir -p ${app_writes[*]} && podman unshare chown $app_uid:$app_uid ${app_writes[*]}" ||
  log "WARNING: cannot give ${app_writes[*]} to home-server's user (a folder owned by root? sudo chown core: it first)"
remote 'test -w /var/srv/media/backups/postgres' ||
  log "WARNING: the user cannot write /var/srv/media/backups/postgres; sudo chown -R \$USER ... (the dumps need it)"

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
units_hash="$(cd "$host_dir" && { cat quadlet/* systemd/* traefik/* send-filter/* beszel/* llama/* home.env vaultwarden.env llama.env ntfy.env quadlet-optional/tmdb.conf; echo "$tailnet_ip"; } | sha256sum | cut -d' ' -f1)"
note units "$units_hash"
if [ "$(old units)" != "$units_hash" ]; then changed=1; fi
# The language model restarts only when its own files change: a restart loads 15 GB again.
llama_hash="$(cd "$host_dir" && cat quadlet/llama* llama/* llama.env | sha256sum | cut -d' ' -f1)"
note llama "$llama_hash"
llama_action=start
[ "$(old llama)" != "$llama_hash" ] && llama_action=restart
(cd "$host_dir/quadlet" && tar -c .) | remote 'tar -x -C ~/.config/containers/systemd --no-same-owner'
# The content disk's two system units are not user units (the content step below installs them).
(cd "$host_dir/systemd" && tar -c --exclude="$content_mount_unit" --exclude="$content_online_unit" .) | remote 'tar -x -C ~/.config/systemd/user --no-same-owner'
(cd "$host_dir/traefik" && tar -c traefik.yml dynamic.yml) | remote 'tar -x -C ~/.config/home/traefik --no-same-owner'
(cd "$host_dir/send-filter" && tar -c haproxy.cfg share.html share.css share.js) | remote 'tar -x -C ~/.config/home/send-filter --no-same-owner'
# The public Send page's tunnel: only with its token. Without it, its unit goes, so it does not start at boot.
if [ -z "$tunnel_id" ]; then
  log "no hosts/home/secrets/cloudflare-tunnel-token: the public Send page's tunnel (cloudflared) is left out (RUNBOOK.md, \"Sharing from the vault (Send)\")"
  remote 'systemctl --user stop cloudflared.service 2>/dev/null; rm -f ~/.config/containers/systemd/cloudflared.container'
fi
sed "s/$tailnet_ip_mark/$tailnet_ip/" "$publish_conf" | remote 'cat > ~/.config/containers/systemd/traefik.container.d/publish.conf'
remote 'cat > ~/.config/home/home.env && chmod 600 ~/.config/home/home.env' <"$host_dir/home.env"
remote 'cat > ~/.config/home/vaultwarden.env && chmod 600 ~/.config/home/vaultwarden.env' <"$host_dir/vaultwarden.env"
remote 'cat > ~/.config/home/llama.env && chmod 600 ~/.config/home/llama.env' <"$host_dir/llama.env"
remote 'cat > ~/.config/home/ntfy.env && chmod 600 ~/.config/home/ntfy.env' <"$host_dir/ntfy.env"
beszel_env | remote 'cat > ~/.config/home/beszel.env && chmod 600 ~/.config/home/beszel.env'
(cd "$host_dir/beszel" && tar -c pair.sh) | remote 'tar -x -C ~/.config/home/beszel --no-same-owner'
(cd "$host_dir/llama" && tar -c download.sh) | remote 'tar -x -C ~/.config/home/llama --no-same-owner'
# Ollama is gone (llama-server replaces it): stop it and remove its units and settings, so it does not start again.
# Its volume ollama-models stays until the owner removes it (RUNBOOK.md, "Local language model (llama.cpp)").
remote 'systemctl --user stop ollama.service 2>/dev/null; cd ~/.config/containers/systemd && rm -f ollama.container ollama.network ollama-out.network ollama-models.volume ~/.config/home/ollama.env'

log "daemon-reload and start"
remote 'systemctl --user daemon-reload'
action=start
[ "$changed" = 1 ] && action=restart
# Dependencies first; the backup is a timer.
remote "systemctl --user $action postgres.service valkey.service" || die "postgres or valkey did not start (journalctl --user -u postgres)"
remote "systemctl --user $action vaultwarden.service" || die "vaultwarden did not start (journalctl --user -u vaultwarden)"
remote "systemctl --user $action ntfy.service" || die "ntfy did not start (journalctl --user -u ntfy)"
# The model download first (15 GB the first time): queued, then watched, with the size so far every 30 seconds. Its
# unit's TimeoutStartSec limits the wait. A restart of llama-model also restarts a running llama-server (Requires=), so
# llama-server then only needs `start`, which waits for that restart and its health.
remote "systemctl --user $llama_action --no-block llama-model.service"
llm_part="$llm_model.part"
llm_mb="$(($(setting llama.env LLAMA_MODEL_SIZE) / 1000000))"
while remote 'systemctl --user list-jobs --no-legend llama-model.service' | grep -q . ||
  [ "$(remote 'systemctl --user show -p ActiveState --value llama-model.service')" = activating ]; do
  have="$(remote "podman exec llama-model stat -c %s '$llm_part' 2>/dev/null" || true)"
  [[ "$have" =~ ^[0-9]+$ ]] && log "llama-model: $((have / 1000000)) of $llm_mb MB"
  sleep 30
done
remote 'systemctl --user is-active --quiet llama-model.service' || die "the model download failed (journalctl --user -u llama-model)"
remote 'systemctl --user start llama-server.service' || die "llama-server did not start (journalctl --user -u llama-server)"
remote "systemctl --user $action snowflake.service" || die "snowflake did not start (journalctl --user -u snowflake)"
# The monitor: the agent's read-only window on Podman needs the user's Podman socket.
remote 'systemctl --user enable --now podman.socket' >/dev/null
remote "systemctl --user $action beszel.service beszel-socket-proxy.service" || die "the monitor hub or its socket proxy did not start (journalctl --user -u beszel -u beszel-socket-proxy)"
remote "systemctl --user $action beszel-pair.service" || die "beszel-pair failed (journalctl --user -u beszel-pair)"
remote "systemctl --user $action beszel-agent.service" || die "beszel-agent did not start (journalctl --user -u beszel-agent)"
# A new image under the same tag (images move by hand) changes no unit: restart when the running image differs.
server_action="$action"
remote "[ \"\$(podman inspect home-server --format '{{.Image}}' 2>/dev/null)\" = \"\$(podman image inspect $(unit_value home-server.container Image) --format '{{.Id}}')\" ]" ||
  server_action=restart
remote "systemctl --user $server_action home-server.service" || die "home-server did not start: if the image pull is denied, podman login ghcr.io on the host (journalctl --user -u home-server)"
remote "systemctl --user $action send-filter.service" || die "send-filter did not start (journalctl --user -u send-filter)"
remote "systemctl --user $action traefik.service" || die "traefik did not start (journalctl --user -u traefik)"
if [ -n "$tunnel_id" ]; then
  remote "systemctl --user $action cloudflared.service" || die "cloudflared did not start (journalctl --user -u cloudflared)"
fi
# podman-auto-update.timer stays off: the owner moves images by hand (deploy, or podman load), never on a timer.
remote 'systemctl --user enable --now postgres-backup.timer vaultwarden-backup.timer && systemctl --user disable --now podman-auto-update.timer' >/dev/null

# ---- DNS: each app name is an A record (DNS only, not proxied) to the host's tailnet address ----
# Off the tailnet that address leads nowhere. The public Send page's name is a proxied CNAME to its tunnel. Created
# when missing, corrected when it differs, else left.
cf() { # cf <method> <path> [json]: Cloudflare's API; the token goes in on a file descriptor, never a command line
  curl -fsS --max-time 20 -X "$1" -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$secrets_dir/cloudflare-dns-token")") \
    -H 'Content-Type: application/json' ${3:+--data "$3"} "https://api.cloudflare.com/client/v4$2"
}
dns_record() { # dns_record <name> <type> <content> <proxied: true|false> <comment>
  local name="$1" type="$2" content="$3" proxied="$4" zone_id rec body
  zone_id="$(cf GET '/zones?per_page=50' | jq -r --arg n "$name" '[.result[] | select(.name as $z | $n == $z or ($n | endswith("." + $z)))][0].id // empty')" ||
    die "Cloudflare refused the token (hosts/home/secrets/cloudflare-dns-token; RUNBOOK.md, \"The entry point\")"
  [ -n "$zone_id" ] || die "the Cloudflare token sees no zone for $name (it needs Zone Read and DNS Edit on that zone)"
  rec="$(cf GET "/zones/$zone_id/dns_records?type=$type&name=$name" | jq -c '.result[0] // empty')" || die "Cloudflare: cannot read the records of $name"
  body="$(jq -nc --arg n "$name" --arg t "$type" --arg c "$content" --argjson p "$proxied" --arg m "$5" '{type: $t, name: $n, content: $c, proxied: $p, ttl: 1, comment: $m}')"
  if [ -z "$rec" ]; then
    cf POST "/zones/$zone_id/dns_records" "$body" >/dev/null || die "Cloudflare: cannot create the record of $name"
    log "DNS $name: created"
  elif [ "$(jq -r '"\(.content) \(.proxied)"' <<<"$rec")" != "$content $proxied" ]; then
    cf PUT "/zones/$zone_id/dns_records/$(jq -r .id <<<"$rec")" "$body" >/dev/null || die "Cloudflare: cannot update the record of $name"
    log "DNS $name: corrected to $content"
  fi
}
log "DNS"
for name in "$home_host" "$vault_host" "$push_host"; do
  dns_record "$name" A "$tailnet_ip" false "tailnet only: Traefik on the home server (scripts/deploy-home.sh)"
done
if [ -n "$tunnel_id" ]; then
  dns_record "$send_host" CNAME "$tunnel_id.cfargotunnel.com" true "public Send page: Cloudflare Tunnel to the home server (scripts/deploy-home.sh)"
fi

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
remote 'podman healthcheck run ntfy' >/dev/null || die "ntfy is not healthy (journalctl --user -u ntfy)"
remote 'podman healthcheck run traefik' >/dev/null || die "traefik is not healthy (journalctl --user -u traefik)"
remote "podman healthcheck run $llama_name" >/dev/null || die "llama-server is not healthy (journalctl --user -u llama-server)"
# As home-server sees it: a throwaway curl container on the llama network asks HOME_LLM_URL for /health and one token.
llm_ask() { # llm_ask <path> [json]
  remote "podman run --rm --network '$llama_net' '$curl_image' -fsS --max-time 300 ${2:+-H 'Content-Type: application/json' -d '$2'} '$llm_url$1'"
}
llm_ask /health >/dev/null || die "llama-server does not answer $llm_url/health on the $llama_net network"
llm_ask /v1/chat/completions "{\"model\":\"$llm_alias\",\"messages\":[{\"role\":\"user\",\"content\":\"Say OK.\"}],\"max_tokens\":1}" | grep -q '"choices"' ||
  die "llama-server gives no answer at $llm_url/v1/chat/completions (journalctl --user -u llama-server)"
# llama-server runs on the CPU when CDI fails, only slowly: a warning, not a stop. The GPU says it (the model
# takes gigabytes of its memory); llama.cpp's own log lines change between versions.
llama_vram_min_mib=1024
remote "nvidia-smi --query-compute-apps=used_memory --format=csv,noheader,nounits | awk '\$1 >= $llama_vram_min_mib { ok = 1 } END { exit !ok }'" ||
  log "WARNING: llama-server is not on the GPU: no process holds ${llama_vram_min_mib} MiB of it (nvidia-smi; nvidia-ctk cdi list on the host)"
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
wait_through_traefik "$push_host" /v1/health
# The monitor is behind Home's sign-in (dynamic.yml, monitor-auth): without a session the hub's health answers 401, and
# a browser's page goes to Home's sign-in (303). The hub's own health is its container's health check above.
code_through_traefik() { # code_through_traefik <name> <path> [accept]: the HTTP status
  remote "curl -sS -o /dev/null -w '%{http_code}' --max-time 10 ${3:+-H 'Accept: $3'} --resolve '$1:$https_port:$tailnet_ip' 'https://$1:$https_port$2'" 2>/dev/null || true
}
[ "$(code_through_traefik "$home_host" "$monitor_path/api/health")" = 401 ] ||
  die "https://$home_host$monitor_path/api/health does not answer 401 without a session: the monitor is not behind Home's sign-in (journalctl --user -u traefik; hosts/home/traefik/dynamic.yml, monitor-auth)"
[ "$(code_through_traefik "$home_host" "$monitor_path/" text/html)" = 303 ] ||
  die "https://$home_host$monitor_path/ does not send a browser to Home's sign-in (journalctl --user -u traefik -u home-server)"
# The public Send page's entry point, as cloudflared sees it (a throwaway curl container on the share network): the
# Send page's settings answer; sign-in, sync and admin do not.
share_code() { # share_code <method> <path> [form]: the HTTP status from Traefik's share entry point
  remote "podman run --rm --network share '$curl_image' -sS -o /dev/null -w '%{http_code}' --max-time 10 -X '$1' -H 'Host: $send_host' ${3:+-H 'Content-Type: application/x-www-form-urlencoded' --data '$3'} 'http://traefik:8444$2'"
}
[ "$(share_code GET /api/config)" = 200 ] || die "the share entry point does not answer /api/config (journalctl --user -u traefik)"
for p in / /share/landing.js "/?send"; do
  [ "$(share_code GET "$p")" = 200 ] || die "the share entry point does not answer $p (journalctl --user -u send-filter)"
done
for p in /api/sync /admin /api/accounts/profile; do
  [ "$(share_code GET "$p")" = 404 ] || die "the share entry point does not refuse $p (hosts/home/traefik/dynamic.yml, the share-* routers)"
done
[ "$(share_code POST /identity/connect/token 'grant_type=password&username=x&password=x&client_id=web&scope=api')" = 404 ] ||
  die "the share entry point lets a sign-in through (journalctl --user -u send-filter)"
if [ -n "$tunnel_id" ]; then
  # Through Cloudflare, as a visitor sees it. A new tunnel and record can take a minute.
  public_code() { curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$send_origin$1" 2>/dev/null || true; }
  for _ in $(seq 1 24); do [ "$(public_code /api/config)" = 200 ] && break; sleep 5; done
  if [ "$(public_code /api/config)" = 200 ]; then
    [ "$(public_code /api/sync)" = 404 ] || die "$send_origin/api/sync is not refused (the tunnel's public hostname must be http://traefik:8444)"
  else
    log "WARNING: $send_origin/api/config does not answer: the tunnel's public hostname in Cloudflare must be $send_host -> http://traefik:8444 (journalctl --user -u cloudflared)"
  fi
fi
# ---- the content disk: its system units (sudo), the marker on a new disk, the state ----
if [ -z "$content_uuid" ]; then
  log "content disk: not set (CONTENT_DISK_UUID in hosts/home/home.env; RUNBOOK.md, \"The content disk\")"
else
  # systemd's name of the device unit (the UUID's dashes are escaped), for the mount's WantedBy=.
  content_device="$(systemd-escape --path --suffix=device "/dev/disk/by-uuid/$content_uuid")"
  remote "mkdir -p ~/$content_staging"
  sed -e "/^What=/s|$content_uuid_mark|$content_uuid|" -e "/^WantedBy=/s|$content_device_mark|${content_device//\\/\\\\}|" \
    "$host_dir/systemd/$content_mount_unit" | remote "cat > ~/$content_staging/$content_mount_unit"
  remote "cat > ~/$content_staging/$content_online_unit" <"$host_dir/systemd/$content_online_unit"
  # As root: install and enable the two units when they changed (a new UUID: the old device's link goes with disable),
  # mount the disk when it is there, and on a new disk write the marker and the place folders (the user's, then
  # home-content-fetch's user below). Only a mount point gets a marker, never the empty folder on the SSD.
  remote "sudo -n sh -s -- ~/$content_staging $content_mount_unit $content_online_unit /dev/disk/by-uuid/$content_uuid $content_dir $content_marker '$content_marker_text' \$(id -un) ${content_places[*]}" <<'EOF' ||
set -eu
src=$1 mount=$2 online=$3 dev=$4 dir=$5 marker=$6 text=$7 owner=$8
shift 8
etc=/etc/systemd/system
if ! cmp -s "$src/$mount" "$etc/$mount" || ! cmp -s "$src/$online" "$etc/$online"; then
  if [ -e "$etc/$mount" ]; then systemctl disable --now "$mount" "$online"; fi
  install -m 644 "$src/$mount" "$src/$online" "$etc/"
  systemctl daemon-reload
  systemctl enable "$mount" "$online"
fi
if [ -e "$dev" ]; then systemctl start "$mount"; fi
if mountpoint -q "$dir" && [ ! -f "$dir/$marker" ]; then
  printf '%s\n' "$text" >"$dir/$marker"
  for p in "$@"; do mkdir -p "$dir/$p"; done
  chown "$owner:" "$dir" "$dir/$marker"
  for p in "$@"; do chown "$owner:" "$dir/$p"; done
  echo "deploy-home: wrote $dir/$marker and the place folders"
fi
EOF
    die "cannot install the content disk's units: core needs sudo without a password on the host (sudo -n)"
  if remote "mountpoint -q $content_dir && test -f $content_dir/$content_marker"; then
    remote "cd $content_dir && podman unshare chown $app_uid:$app_uid ${content_places[*]}" ||
      log "WARNING: cannot give the place folders of $content_dir to home-content-fetch's user (podman unshare chown)"
    log "content disk: $content_uuid, mounted at $content_dir, marker present"
  else
    log "content disk: $content_uuid, not connected (nothing mounted at $content_dir; the services start when it is)"
  fi
fi

log "home-server, postgres, valkey, vaultwarden, llama-server, snowflake, the monitor and traefik are healthy; https://$home_host and https://$vault_host answer, https://$home_host$monitor_path only after Home's sign-in; the share entry point passes only the Send page"

printf '%s' "$new_state" | remote 'cat > ~/.config/home/deployed.state && chmod 600 ~/.config/home/deployed.state'
log "done"
