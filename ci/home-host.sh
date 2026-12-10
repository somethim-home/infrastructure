#!/usr/bin/env bash
# Tests the home host's deploy files (hosts/home, scripts/deploy-home.sh) without a host: the
# Quadlet generator over the units, the invariants that keep the backend private, and
# deploy-home.sh --check against generated throwaway secrets. Touches no host, no ssh.
#
#   bash ci/home-host.sh
#
# Prints "ok   ..." per case and stops with "FAIL ..." on the first failure.
# shellcheck disable=SC2016 # backticks of Traefik rules, not shell
set -euo pipefail
export LC_ALL=C # sort as bytes

here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"
q="$root/hosts/home/quadlet"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL $*"; exit 1; }
ok() { echo "ok   $*"; }

t="$root/hosts/home/traefik"
# Ports: Traefik is the one entry point. No unit publishes; Traefik's drop-in publishes 443 on the tailnet address only.
! grep -q '^PublishPort=' "$q"/* || fail "a unit publishes a port (only Traefik's publish.conf may)"
[ "$(grep -h '^PublishPort=' "$t/publish.conf")" = "PublishPort=TAILNET_IP:443:8443" ] || fail "Traefik does not publish exactly TAILNET_IP:443:8443"
grep -q '^    address: ":8443"$' "$t/traefik.yml" || fail "Traefik's websecure entry point is not :8443"
[ "$(grep -c '^    address:' "$t/traefik.yml")" = 2 ] || fail "Traefik has an entry point besides websecure and ping"
grep -q '^    address: "127.0.0.1:8082"$' "$t/traefik.yml" || fail "Traefik's ping is not on the container's loopback"
# Networks: the apps only on internal ones (plus home-server's route out); Traefik on edge and its own route out.
grep -q '^Internal=true$' "$q/edge.network" || fail "the edge network is not internal"
[ "$(grep -h '^Network=' "$q/home-server.container" | sort | tr '\n' ' ')" = "Network=backend.network Network=content.network Network=edge.network Network=home.network Network=llama.network " ] || fail "home-server's networks are not edge, home, backend, llama and content"
[ "$(grep -h '^Network=' "$q/traefik.container" | sort | tr '\n' ' ')" = "Network=edge-out.network Network=edge.network " ] || fail "traefik's networks are not edge and edge-out"
# on() <network>: the units on it, sorted, space separated.
on() { grep -l "^Network=$1.network$" "$q"/*.container | xargs -n1 basename | sort | tr '\n' ' '; }
# llama-server has no authentication: only on the internal llama network, with home-server alone; no route out, no
# route in Traefik. The model comes from the one-shot llama-model, alone on its own route out (llama-download).
grep -q '^Internal=true$' "$q/llama.network" || fail "the llama network is not internal"
[ "$(grep -h '^Network=' "$q/llama-server.container")" = "Network=llama.network" ] || fail "llama-server is on a network besides llama"
[ "$(on llama)" = "home-server.container llama-server.container " ] || fail "a unit besides home-server and llama-server is on the llama network"
! grep -q '^Internal=' "$q/llama-download.network" || fail "the llama-download network has no route out"
[ "$(grep -h '^Network=' "$q/llama-model.container")" = "Network=llama-download.network" ] || fail "llama-model is on a network besides llama-download"
[ "$(on llama-download)" = "llama-model.container " ] || fail "a unit besides llama-model is on llama-download"
! grep -v '^ *#' "$t/dynamic.yml" | grep -qi 'llama' || fail "dynamic.yml has a route to llama-server"
! grep -rqi 'ollama' "$q" "$t" "$root/hosts/home/"*.example || fail "an Ollama unit or setting is still in hosts/home"
grep -q '^AddDevice=nvidia.com/gpu=all$' "$q/llama-server.container" || fail "llama-server has no GPU through CDI"
for u in llama-server llama-model; do
  for k in ReadOnly=true DropCapability=ALL NoNewPrivileges=true User=65532:65532 'Memory=[0-9]'; do
    grep -q "^$k" "$q/$u.container" || fail "$u lacks $k"
  done
done
# One volume, at one path: llama-model writes it, llama-server only reads it; LLAMA_ARG_MODEL is a file in it.
models_dir="$(sed -n 's/^Volume=llama-models\.volume:\([^:]*\):ro$/\1/p' "$q/llama-server.container")"
[ -n "$models_dir" ] || fail "llama-server does not mount llama-models read-only"
grep -qx "Volume=llama-models.volume:$models_dir" "$q/llama-model.container" || fail "llama-model does not write llama-models at llama-server's path"
grep -q "^LLAMA_ARG_MODEL=$models_dir/" "$root/hosts/home/llama.env.example" || fail "LLAMA_ARG_MODEL is not in the llama-models volume"
grep -qx 'Requires=llama-model.service' "$q/llama-server.container" || fail "llama-server does not require the model download"
grep -q '^After=.*llama-model.service' "$q/llama-server.container" || fail "llama-server does not start after the model download"
grep -q '^HOME_LLM_URL=http://llama-server:' "$root/hosts/home/home.env.example" || fail "home.env.example does not point home-server at llama-server"
# The content disk: home-server reads it (read only, rslave, and only Wants= its mount, so it stays up when the disk
# goes); the one-shot fetch alone writes it, alone on its own route out (content-download). content is internal.
grep -q '^Internal=true$' "$q/content.network" || fail "the content network is not internal"
! grep -q '^Internal=' "$q/content-download.network" || fail "the content-download network has no route out"
fetch="$q/home-content-fetch@.container"
[ "$(grep -h '^Network=' "$fetch")" = "Network=content-download.network" ] || fail "home-content-fetch is on a network besides content-download"
[ "$(on content-download)" = "home-content-fetch@.container " ] || fail "a unit besides home-content-fetch is on content-download"
grep -qx 'Volume=/var/mnt/content:/content:ro,rslave' "$q/home-server.container" || fail "home-server does not mount the content disk read only with rslave"
grep -qx 'SetMountsDependency=Wants' "$q/home-server.container" || fail "home-server Requires= its mounts: it would stop when the content disk goes"
grep -qx 'Volume=/var/mnt/content:/content:rw' "$fetch" || fail "home-content-fetch does not write the content disk"
[ "$(grep -l '^Volume=/var/mnt/content:.*:rw' "$q"/*.container | xargs -n1 basename)" = "home-content-fetch@.container" ] || fail "a unit besides home-content-fetch writes the content disk"
[ "$(grep -h '^Image=' "$fetch")" = "$(grep -h '^Image=' "$q/home-server.container")" ] || fail "home-content-fetch does not run home-server's image"
! grep -q '^WantedBy=' "$fetch" || fail "home-content-fetch is wanted by a target (it runs only by hand)"
for k in ReadOnly=true DropCapability=ALL NoNewPrivileges=true User=65532:65532 'Memory=[0-9]'; do
  grep -q "^$k" "$fetch" || fail "home-content-fetch lacks $k"
done
! grep -q '^WantedBy=' "$root/hosts/home/systemd/home-content.target" || fail "home-content.target is wanted at boot (only the disk's mount starts it)"
# Snowflake: alone on its own network (with a route out), no network in common with any other unit; locked down.
[ "$(grep -h '^Network=' "$q/snowflake.container")" = "Network=snowflake.network" ] || fail "snowflake is on a network besides its own"
[ "$(on snowflake)" = "snowflake.container " ] || fail "a unit besides snowflake is on the snowflake network"
! grep -q '^Internal=' "$q/snowflake.network" || fail "the snowflake network has no route out"
for k in ReadOnly=true DropCapability=ALL NoNewPrivileges=true 'Memory=[0-9]'; do
  grep -q "^$k" "$q/snowflake.container" || fail "snowflake lacks $k"
done
# The monitor: the hub on edge (Traefik) and beszel, the agent on beszel and beszel-socket, the proxy alone with it;
# all internal, no route out. The path route comes from HOME_MONITOR_PATH; the socket is mounted read-only.
for n in beszel beszel-socket; do grep -q '^Internal=true$' "$q/$n.network" || fail "the $n network is not internal"; done
[ "$(grep -h '^Network=' "$q/beszel.container" | sort | tr '\n' ' ')" = "Network=beszel.network Network=edge.network " ] || fail "the monitor hub's networks are not edge and beszel"
[ "$(grep -h '^Network=' "$q/beszel-agent.container" | sort | tr '\n' ' ')" = "Network=beszel-socket.network Network=beszel.network " ] || fail "the monitor agent's networks are not beszel and beszel-socket"
[ "$(on beszel)" = "beszel-agent.container beszel-pair.container beszel.container " ] || fail "a unit besides the monitor's is on the beszel network"
[ "$(on beszel-socket)" = "beszel-agent.container beszel-socket-proxy.container " ] || fail "a unit besides the agent and its proxy is on beszel-socket"
grep -q '^Volume=%t/podman/podman.sock:/var/run/docker.sock:ro$' "$q/beszel-socket-proxy.container" || fail "the Podman socket is not mounted read-only into the proxy only"
grep -q 'allowGET=' "$q/beszel-socket-proxy.container" || fail "the socket proxy allows no reads"
! grep -q 'allow\(POST\|PUT\|DELETE\|PATCH\|HEAD\)=' "$q/beszel-socket-proxy.container" || fail "the socket proxy allows more than reads"
grep -qF 'PathPrefix(`{{ env "HOME_MONITOR_PATH" }}`)' "$t/dynamic.yml" || fail "dynamic.yml does not take the monitor's path from HOME_MONITOR_PATH"
# The monitor is behind Home's sign-in, the owner only: Home's check first, then the path is stripped.
grep -q '^      middlewares: \[monitor-auth, monitor-path\]$' "$t/dynamic.yml" || fail "the monitor's route does not ask Home's sign-in first (monitor-auth)"
grep -qF '/api/auth/check?role=owner"' "$t/dynamic.yml" || fail "monitor-auth does not ask home-server for the owner"
grep -q '^Environment=DISABLE_SSH=true$' "$q/beszel-agent.container" || fail "the monitor agent listens for SSH"
# Traefik: pinned, no dashboard or API, no container socket, routes from the file provider only.
grep -hq '^Image=docker.io/library/traefik:v3[.0-9]*@sha256:[0-9a-f]\{64\}$' "$q/traefik.container" || fail "traefik is not v3 pinned by digest"
! grep -v '^ *#' "$t/traefik.yml" | grep -Eq '^(api|accessLog):|dashboard|insecure|docker|podman' || fail "Traefik has its API, dashboard, access log or a container provider on"
# A container socket: only Beszel's read-only proxy mounts one (checked below).
[ "$(grep -l '^Volume=.*\(podman\|docker\)\.sock' "$q"/*.container | xargs -n1 basename)" = "beszel-socket-proxy.container" ] || fail "a unit besides beszel-socket-proxy mounts a container socket"
# Hearth's host helper: only home-server reaches its socket (RUNBOOK.md, "Hearth's host helper").
[ "$(grep -l '^Volume=%t/hearth-ops:' "$q"/*.container | xargs -n1 basename)" = "home-server.container" ] || fail "a unit besides home-server mounts Hearth's host helper"
grep -q '^ListenStream=%t/hearth-ops/' "$root/hosts/home/systemd/hearth-ops.socket" || fail "the helper's socket is not in the folder home-server mounts"
grep -q 'sec@file' "$t/traefik.yml" || fail "the sec headers middleware is not on the entry point"
grep -q 'contentTypeNosniff: true' "$t/dynamic.yml" || fail "the sec middleware does not stop MIME sniffing"
grep -q 'env "HOME_PUBLIC_ORIGIN"' "$t/dynamic.yml" || fail "dynamic.yml does not take Home's name from HOME_PUBLIC_ORIGIN"
# postgres and valkey: only the internal network.
for u in postgres valkey postgres-backup; do
  [ "$(grep -h '^Network=' "$q/$u.container")" = "Network=backend.network" ] || fail "$u is on a network besides backend"
done
grep -q '^Internal=true$' "$q/backend.network" || fail "the backend network is not internal"
# Pinned images, a digest for the two backend ones.
grep -hq '^Image=docker.io/library/postgres:18[.0-9]*-alpine@sha256:[0-9a-f]\{64\}$' "$q/postgres.container" || fail "postgres is not 18.x pinned by digest"
grep -hq '^Image=docker.io/valkey/valkey:[0-9.]*-alpine@sha256:[0-9a-f]\{64\}$' "$q/valkey.container" || fail "valkey is not pinned by digest"
for u in "$q"/*.container; do
  grep -q '^Image=.*:[^:@]*@sha256:[0-9a-f]\{64\}$' "$u" || [ "$(grep -h '^Image=' "$u")" = "$(grep -h '^Image=' "$q/home-server.container")" ] || fail "$(basename "$u") is not pinned by digest"
done
# No password in a unit or in the example settings.
! grep -Eqi '(PASSWORD|KEY|TOKEN)=[^ ]' "$q"/*.container "$root/hosts/home/"*.env.example "$t"/* ||
  { grep -Ei '(PASSWORD|KEY|TOKEN)=' "$q"/*.container "$root/hosts/home/"*.env.example "$t"/* | grep -v '_FILE=\|PASSWORD_FILE\|^[^:]*:Secret=' && fail "a secret value is in a unit"; true; }
! grep -rEq 'ts\.net|100\.[0-9]+\.[0-9]+\.[0-9]+' "$q" "$t" "$root/hosts/home/"*.example || fail "a tailnet name or address is in the repository"
grep -q '^AddDevice=nvidia.com/gpu=all$' "$q/home-server.container" || fail "home-server has no GPU through CDI"
grep -q '^Volume=/var/srv/media/shows:/media/series:ro$' "$q/home-server.container" || fail "the series folder is not read only"
ok "ports, networks, pins and secrets as intended"

gen=/usr/lib/systemd/system-generators/podman-system-generator
if [ -x "$gen" ]; then
  mkdir "$work/units" && cp "$q"/* "$work/units/"
  mkdir "$work/units/home-server.container.d" && cp "$root/hosts/home/quadlet-optional/tmdb.conf" "$work/units/home-server.container.d/"
  mkdir "$work/units/traefik.container.d" && sed 's/TAILNET_IP/100.64.0.1/' "$t/publish.conf" >"$work/units/traefik.container.d/publish.conf"
  QUADLET_UNIT_DIRS="$work/units" "$gen" --user --dryrun >"$work/q.log" 2>&1 || { cat "$work/q.log"; fail "Quadlet rejects the units"; }
  ! grep -q '^quadlet-generator.*\(Warning\|Error\)' "$work/q.log" || { cat "$work/q.log"; fail "Quadlet warns about the units"; }
  for s in home-server postgres valkey postgres-backup traefik llama-server llama-model snowflake beszel beszel-pair beszel-agent beszel-socket-proxy home-content-fetch@; do grep -q -- "---$s.service---" "$work/q.log" || fail "no $s.service generated"; done
  grep -q 'HOME_TMDB_READ_TOKEN_FILE' "$work/q.log" || fail "the TMDB drop-in did not merge"
  grep -q -- '--publish 100.64.0.1:443:8443' "$work/q.log" || fail "Traefik's publish drop-in did not merge"
  grep -qF -- '--env "POSTGRES_INITDB_ARGS=--auth-host=scram-sha-256\x20--data-checksums"' "$work/q.log" || fail "Postgres initdb loses --data-checksums (quote the Environment= value)"
  [ "$(grep -c -- '--publish' "$work/q.log")" = 1 ] || fail "a service besides traefik publishes a port"
  ok "Quadlet generates the services; only traefik publishes"
else
  echo "skip Quadlet dry run: $gen is not installed"
fi

# deploy-home.sh --check on a copy with throwaway secrets.
mkdir -p "$work/r/scripts" "$work/r/hosts/home/secrets"
cp "$root/scripts/deploy-home.sh" "$work/r/scripts/"
cp -r "$q" "$work/r/hosts/home/quadlet"
cp -r "$t" "$work/r/hosts/home/traefik"
cp -r "$root/hosts/home/beszel" "$work/r/hosts/home/beszel"
cp -r "$root/hosts/home/llama" "$work/r/hosts/home/llama"
sed -e 's/example-tailnet/mytailnet/' -e 's/example\.com/mydomain.org/' "$root/hosts/home/home.env.example" >"$work/r/hosts/home/home.env"
cp "$root/hosts/home/llama.env.example" "$work/r/hosts/home/llama.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed without secrets"; fi
printf 'smtp-pass-123456' >"$work/r/hosts/home/secrets/smtp-password"
printf 'cf-token-throwaway-123456' >"$work/r/hosts/home/secrets/cloudflare-dns-token"
bash "$work/r/scripts/deploy-home.sh" --init-secrets --check >"$work/c.log" 2>&1 || { cat "$work/c.log"; fail "--init-secrets --check failed"; }
for f in secret-key data-key postgres-password valkey-password beszel-password beszel-agent-token; do [ -s "$work/r/hosts/home/secrets/$f" ] || fail "$f was not made"; done
[ "$(stat -c %a "$work/r/hosts/home/secrets/data-key")" = 600 ] || fail "a secret is not 0600"
! grep -rqF "$(cat "$work/r/hosts/home/secrets/postgres-password")" "$work/c.log" || fail "a secret reached the output"
ok "deploy-home.sh --check, --init-secrets, and no secret in the output"
# A tailnet name is refused.
cp "$work/r/hosts/home/home.env" "$work/home.env"
sed -i 's|^HOME_PUBLIC_ORIGIN=.*|HOME_PUBLIC_ORIGIN=https://home.mytailnet.ts.net|' "$work/r/hosts/home/home.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed with a tailnet name"; fi
cp "$work/home.env" "$work/r/hosts/home/home.env"
# llama-server's port in two places must agree; the model's pin is complete; the monitor's path is one path part.
cp "$work/r/hosts/home/llama.env" "$work/llama.env"
sed -i 's|^HOME_LLM_URL=.*|HOME_LLM_URL=http://llama-server:1|' "$work/r/hosts/home/home.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed with HOME_LLM_URL on another port than LLAMA_ARG_PORT"; fi
cp "$work/home.env" "$work/r/hosts/home/home.env"
sed -i '/^LLAMA_MODEL_SHA256=/d' "$work/r/hosts/home/llama.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed without LLAMA_MODEL_SHA256"; fi
cp "$work/llama.env" "$work/r/hosts/home/llama.env"
sed -i 's|^LLAMA_MODEL_REVISION=.*|LLAMA_MODEL_REVISION=main|' "$work/r/hosts/home/llama.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed with a branch in place of a pinned revision"; fi
cp "$work/llama.env" "$work/r/hosts/home/llama.env"
sed -i 's|^HOME_MONITOR_PATH=.*|HOME_MONITOR_PATH=monitor|' "$work/r/hosts/home/home.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed with a monitor path that is not /<part>"; fi
cp "$work/home.env" "$work/r/hosts/home/home.env"
bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1 || fail "--check fails after the settings are put back"
# The content disk's UUID: empty (no disk yet) or a filesystem UUID; nothing else.
sed -i 's|^CONTENT_DISK_UUID=.*|CONTENT_DISK_UUID=/dev/sdb1|' "$work/r/hosts/home/home.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed with a CONTENT_DISK_UUID that is not a UUID"; fi
sed -i 's|^CONTENT_DISK_UUID=.*|CONTENT_DISK_UUID=0123abcd-0123-4567-89ab-0123456789ab|' "$work/r/hosts/home/home.env"
bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1 || fail "--check refuses a well-formed CONTENT_DISK_UUID"
cp "$work/home.env" "$work/r/hosts/home/home.env"
ok "deploy-home.sh --check refuses a tailnet name, llama-server's ports apart, a model without its sha256 or pin, a bad monitor path and a bad CONTENT_DISK_UUID"
