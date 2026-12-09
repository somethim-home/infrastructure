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
grep -q '^    address: ":8444"$' "$t/traefik.yml" || fail "Traefik's share entry point (the public Send page) is not :8444"
[ "$(grep -c '^    address:' "$t/traefik.yml")" = 3 ] || fail "Traefik has an entry point besides websecure, share and ping"
grep -q '^    address: "127.0.0.1:8082"$' "$t/traefik.yml" || fail "Traefik's ping is not on the container's loopback"
# Networks: the apps only on internal ones (plus home-server's route out); Traefik on edge and its own route out.
grep -q '^Internal=true$' "$q/edge.network" || fail "the edge network is not internal"
[ "$(grep -h '^Network=' "$q/home-server.container" | sort | tr '\n' ' ')" = "Network=backend.network Network=content.network Network=edge.network Network=home.network Network=llama.network " ] || fail "home-server's networks are not edge, home, backend, llama and content"
[ "$(grep -h '^Network=' "$q/vaultwarden.container" | sort | tr '\n' ' ')" = "Network=edge.network Network=vault-out.network " ] || fail "vaultwarden's networks are not edge and vault-out"
! grep -q '^Internal=' "$q/vault-out.network" || fail "the vault-out network has no route out"
grep -q '^Environment=DISABLE_ICON_DOWNLOAD=true$' "$q/vaultwarden.container" || fail "the vault fetches website icons"
grep -q '^Environment=INVITATIONS_ALLOWED=true$' "$q/vaultwarden.container" || fail "the vault does not allow invitations"
grep -q '^Environment=SMTP_PASSWORD_FILE=/run/secrets/' "$q/vaultwarden.container" || fail "the vault's SMTP password is not a mounted secret"
grep -q '^SMTP_FROM=' "$root/hosts/home/vaultwarden.env.example" || fail "vaultwarden.env.example has no SMTP_FROM"
[ "$(grep -h '^Network=' "$q/traefik.container" | sort | tr '\n' ' ')" = "Network=edge-out.network Network=edge.network Network=share.network " ] || fail "traefik's networks are not edge, edge-out and share"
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
# The public Send page: cloudflared only with Traefik (internal share) and on its own route out, never on edge;
# send-filter only on edge, with no route out.
grep -q '^Internal=true$' "$q/share.network" || fail "the share network is not internal"
! grep -q '^Internal=' "$q/share-out.network" || fail "the share-out network has no route out"
[ "$(grep -h '^Network=' "$q/cloudflared.container" | sort | tr '\n' ' ')" = "Network=share-out.network Network=share.network " ] || fail "cloudflared's networks are not share and share-out"
[ "$(on share)" = "cloudflared.container traefik.container " ] || fail "a unit besides cloudflared and traefik is on the share network"
[ "$(on share-out)" = "cloudflared.container " ] || fail "a unit besides cloudflared is on share-out"
[ "$(grep -h '^Network=' "$q/send-filter.container")" = "Network=edge.network" ] || fail "send-filter is on a network besides edge"
grep -q '^Secret=cloudflare-tunnel-token,type=mount,' "$q/cloudflared.container" || fail "cloudflared does not read its token from a mounted secret"
grep -q -- '--no-autoupdate .*--token-file /run/secrets/tunnel_token' "$q/cloudflared.container" || fail "cloudflared updates itself or takes its token another way"
for u in cloudflared send-filter; do
  for k in ReadOnly=true DropCapability=ALL NoNewPrivileges=true 'Memory=[0-9]' 'User=[0-9]'; do
    grep -q "^$k" "$q/$u.container" || fail "$u lacks $k"
  done
done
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
grep -q 'env "DOMAIN"' "$t/dynamic.yml" || fail "dynamic.yml does not take the vault's name from DOMAIN"
# postgres and valkey: only the internal network.
for u in postgres valkey postgres-backup; do
  [ "$(grep -h '^Network=' "$q/$u.container")" = "Network=backend.network" ] || fail "$u is on a network besides backend"
done
grep -q '^Internal=true$' "$q/backend.network" || fail "the backend network is not internal"
# Pinned images, a digest for the two backend ones.
grep -hq '^Image=docker.io/library/postgres:18[.0-9]*-alpine@sha256:[0-9a-f]\{64\}$' "$q/postgres.container" || fail "postgres is not 18.x pinned by digest"
grep -hq '^Image=docker.io/valkey/valkey:[0-9.]*-alpine@sha256:[0-9a-f]\{64\}$' "$q/valkey.container" || fail "valkey is not pinned by digest"
grep -hq '^Image=docker.io/vaultwarden/server:[0-9.]*-alpine@sha256:[0-9a-f]\{64\}$' "$q/vaultwarden.container" || fail "vaultwarden is not pinned by digest"
for u in "$q"/*.container; do
  grep -q '^Image=.*:[^:@]*@sha256:[0-9a-f]\{64\}$' "$u" || [ "$(grep -h '^Image=' "$u")" = "$(grep -h '^Image=' "$q/home-server.container")" ] || fail "$(basename "$u") is not pinned by digest"
done
grep -q '^Environment=SIGNUPS_ALLOWED=false$' "$q/vaultwarden.container" || fail "the vault lets anyone sign up"
# No password in a unit or in the example settings.
! grep -Eqi '(PASSWORD|KEY|TOKEN)=[^ ]' "$q"/*.container "$root/hosts/home/"*.env.example "$t"/* ||
  { grep -Ei '(PASSWORD|KEY|TOKEN)=' "$q"/*.container "$root/hosts/home/"*.env.example "$t"/* | grep -v '_FILE=\|PASSWORD_FILE\|^[^:]*:Secret=' && fail "a secret value is in a unit"; true; }
! grep -rEq 'ts\.net|100\.[0-9]+\.[0-9]+\.[0-9]+' "$q" "$t" "$root/hosts/home/"*.example || fail "a tailnet name or address is in the repository"
grep -q '^AddDevice=nvidia.com/gpu=all$' "$q/home-server.container" || fail "home-server has no GPU through CDI"
grep -q '^Volume=/var/srv/media/shows:/media/series:ro$' "$q/home-server.container" || fail "the series folder is not read only"
ok "ports, networks, pins and secrets as intended"

# The public Send page's allow-list: the share-* routers (dynamic.yml) on the share entry point, as Traefik matches
# them (Path is exact, PathRegexp is a Go regexp; these patterns mean the same in Python), and send-filter's form
# rules (haproxy.cfg, PCRE2; the same here). Needs python3 and PyYAML.
python3 - "$t/dynamic.yml" "$root/hosts/home/send-filter/haproxy.cfg" <<'EOF' || fail "the public Send page's allow-list is wrong"
import re, sys, yaml
text = re.sub(r"\{\{.*?\}\}", "share.example.org", open(sys.argv[1]).read())  # Traefik's templates: the name
routers = yaml.safe_load(text)["http"]["routers"]
share = {n: r for n, r in routers.items() if r.get("entryPoints") == ["share"]}
assert set(share) == {n for n in routers if n.startswith("share-")}, "a share-* router is not on the share entry point alone"
assert all(r.get("entryPoints") for r in routers.values()), "a router has no entry point (Traefik puts it on all)"
def allowed(method, path):
    for r in share.values():
        rule = r["rule"]
        assert rule.startswith("Host(`share.example.org`) && "), rule
        if f"Method(`{method}`)" not in rule:
            continue
        exact = re.findall(r"&& Path\(`([^`]*)`\)", rule)
        regex = re.findall(r"PathRegexp\(`([^`]*)`\)", rule)
        if path in exact or any(re.search(x, path) for x in regex):
            return r["service"]
    return None
send_paths = [("GET", "/"), ("GET", "/share/landing.js"), ("GET", "/share/landing.css"),
    ("GET", "/app/main.1176a28a68b7b4809391.js"),
    ("GET", "/locales/en/messages.json"), ("GET", "/images/icon-white.svg"), ("GET", "/fonts/bwi-font.woff2"),
    ("GET", "/styles.7b4e836b041b0b1d10ae.css"), ("GET", "/466839efc4da38d60ce3.module.wasm"),
    ("GET", "/css/vaultwarden.css"), ("GET", "/alive"), ("GET", "/api/config"),
    ("POST", "/identity/connect/token"), ("POST", "/api/sends/access"), ("POST", "/api/sends/access/file/abc123"),
    ("GET", "/api/sends/Ab-1_x/abc123")]
refused = [("POST", "/identity/accounts/prelogin"), ("GET", "/identity/connect/token"),
    ("GET", "/identity/connect/authorize"), ("POST", "/api/accounts/prelogin"), ("GET", "/api/accounts/profile"),
    ("GET", "/api/sync"), ("GET", "/api/ciphers"), ("POST", "/api/ciphers"), ("GET", "/api/sends"), ("POST", "/api/sends"),
    ("GET", "/api/sends/abc"), ("DELETE", "/api/sends/abc"), ("PUT", "/api/sends/abc"), ("GET", "/admin"),
    ("GET", "/admin/diagnostics"), ("POST", "/admin"), ("GET", "/notifications/hub"),
    ("GET", "/notifications/anonymous-hub"), ("GET", "/attachments/a/b"), ("GET", "/api/two-factor"),
    ("GET", "/api/config/x"), ("GET", "/app/../api/sync"), ("GET", "/images/.hidden"), ("GET", "/.well-known/x.json"),
    ("GET", "/vw_static/admin.js"), ("GET", "/sso-connector.html"), ("GET", "/connectors/webauthn.html"),
    ("GET", "/api/devices/knowndevice"), ("POST", "/api/sends/abc/access/file/x"), ("POST", "/api/sends/access/file/a/b"),
    ("GET", "/alive/x"), ("POST", "/alive"), ("GET", "/index.html"), ("POST", "/"), ("GET", "/share/other.js"),
    ("GET", "/share/landing.html"), ("GET", "/send.html")]
for m, p in send_paths:
    assert allowed(m, p), f"the Send page needs {m} {p}, the allow-list refuses it"
for m, p in refused:
    assert not allowed(m, p), f"the allow-list lets {m} {p} through"
assert allowed("POST", "/identity/connect/token") == "send-filter", "the token request bypasses send-filter"
assert allowed("POST", "/api/sends/access/file/abc") == "send-filter", "the file request bypasses send-filter"
for p in ["/", "/share/landing.js", "/share/landing.css"]:
    assert allowed("GET", p) == "send-filter", f"GET {p} bypasses send-filter (the vault's sign-in page would show)"
cfg = open(sys.argv[2]).read()
def acl(name):
    return re.search(rf"^  acl {name} req\.body -m reg (-i )?(\S+)$", cfg, re.M)
plain, grant, two = acl("plain_form"), acl("send_grant"), acl("two_grants")
assert plain and grant and two and grant.group(1) and two.group(1), "send-filter's form rules are missing or not case-blind"
def passes(body):
    return bool(re.search(plain.group(2), body) and re.search(grant.group(2), body, re.I)
                and not re.search(two.group(2), body, re.I))
assert passes("scope=api.send.access&client_id=send&grant_type=send_access&send_id=Ab-1_x")
assert passes("grant_type=send_access&send_id=Ab-1_x&password_hash_b64=aGk%2Bx%2Fy%3D")
for body in ["grant_type=password&username=a&password=b&client_id=web&scope=api",
             "grant_type=refresh_token&refresh_token=x", "grant_type=client_credentials&client_id=user.x",
             "grant_type=send_access&GRANT_TYPE=password", "grant_type=send_access&grant%5Ftype=password",
             "grant_type=send_access&grant_type.x=password", "Grant_Type=send_access_x", "grant_type=send_access;x",
             "grant_type=send_access&a=b+c", "x=1&grant_type=send_accessx", ""]:
    assert not passes(body), f"send-filter lets {body!r} through"
EOF
ok "the public Send page's allow-list passes the Send paths and refuses sign-in, sync, admin and the rest"
# The landing page: no inline script or style (its CSP is 'self' only), its files on send-filter, and the link parser.
sf="$root/hosts/home/send-filter"
! grep -Eq '<script>|<script [^>]*>[^<]|<style|[[:space:]]style=|[[:space:]]on[a-z]+=' "$sf/share.html" || fail "share.html has an inline script, style or handler"
grep -q "script-src 'self'; style-src 'self'" "$sf/haproxy.cfg" || fail "the landing page has no strict CSP"
! grep -q 'unsafe-inline' "$sf/haproxy.cfg" || fail "the landing page's CSP allows inline code"
for f in share.html share.js share.css; do grep -q "file /usr/local/etc/haproxy/$f " "$sf/haproxy.cfg" || fail "send-filter does not serve $f"; done
grep -q 'if get landing !vault_query$' "$sf/haproxy.cfg" || fail "send-filter does not answer / with the landing page"
grep -q '^  acl vault_query query -m str send$' "$sf/haproxy.cfg" || fail "send-filter does not answer /?send with the web vault"
if command -v node >/dev/null; then
  node -e '
    const { sendTarget } = require(process.argv[1]);
    const t = "/?send#/send/OfjweLuYShK2sG9EULJvhg/HBUi9yVcOnXjig4UXFiRFg";
    const cases = [
      ["https://share.example.org/#/send/OfjweLuYShK2sG9EULJvhg/HBUi9yVcOnXjig4UXFiRFg", t],
      ["https://vault.example.org/#/send/OfjweLuYShK2sG9EULJvhg/HBUi9yVcOnXjig4UXFiRFg/", t],
      ["  OfjweLuYShK2sG9EULJvhg/HBUi9yVcOnXjig4UXFiRFg\n", t],
      ["/send/OfjweLuYShK2sG9EULJvhg/HBUi9yVcOnXjig4UXFiRFg", t],
      ["", null], ["hello", null], ["OfjweLuYShK2sG9EULJvhg", null], ["a/b/c", null],
      ["#/send/x/y\"><script>", null], ["javascript:alert(1)//x/y", null],
    ];
    for (const [input, want] of cases) {
      const got = sendTarget(input);
      if (got !== want) { console.error(`sendTarget(${JSON.stringify(input)}) = ${got}, want ${want}`); process.exit(1); }
    }' "$sf/share.js" || fail "the landing page reads a Send link or code wrongly"
  ok "the landing page: no inline code, a strict CSP, and it reads a Send link or its code"
else
  echo "skip the landing page's link parser: node is not installed"
fi

gen=/usr/lib/systemd/system-generators/podman-system-generator
if [ -x "$gen" ]; then
  mkdir "$work/units" && cp "$q"/* "$work/units/"
  mkdir "$work/units/home-server.container.d" && cp "$root/hosts/home/quadlet-optional/tmdb.conf" "$work/units/home-server.container.d/"
  mkdir "$work/units/traefik.container.d" && sed 's/TAILNET_IP/100.64.0.1/' "$t/publish.conf" >"$work/units/traefik.container.d/publish.conf"
  QUADLET_UNIT_DIRS="$work/units" "$gen" --user --dryrun >"$work/q.log" 2>&1 || { cat "$work/q.log"; fail "Quadlet rejects the units"; }
  ! grep -q '^quadlet-generator.*\(Warning\|Error\)' "$work/q.log" || { cat "$work/q.log"; fail "Quadlet warns about the units"; }
  for s in home-server postgres valkey postgres-backup vaultwarden traefik send-filter cloudflared llama-server llama-model snowflake beszel beszel-pair beszel-agent beszel-socket-proxy home-content-fetch@; do grep -q -- "---$s.service---" "$work/q.log" || fail "no $s.service generated"; done
  grep -q 'HOME_TMDB_READ_TOKEN_FILE' "$work/q.log" || fail "the TMDB drop-in did not merge"
  grep -q -- '--publish 100.64.0.1:443:8443' "$work/q.log" || fail "Traefik's publish drop-in did not merge"
  grep -qF -- '--env "POSTGRES_INITDB_ARGS=--auth-host=scram-sha-256\x20--data-checksums"' "$work/q.log" || fail "Postgres initdb loses --data-checksums (quote the Environment= value)"
  [ "$(grep -c -- '--publish' "$work/q.log")" = 1 ] || fail "a service besides traefik publishes a port"
  ok "Quadlet generates the sixteen services; only traefik publishes"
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
cp "$root/hosts/home/vaultwarden.env.example" "$work/r/hosts/home/vaultwarden.env"
cp "$root/hosts/home/llama.env.example" "$work/r/hosts/home/llama.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed without secrets"; fi
printf 'smtp-pass-123456' >"$work/r/hosts/home/secrets/smtp-password"
printf 'cf-token-throwaway-123456' >"$work/r/hosts/home/secrets/cloudflare-dns-token"
bash "$work/r/scripts/deploy-home.sh" --init-secrets --check >"$work/c.log" 2>&1 || { cat "$work/c.log"; fail "--init-secrets --check failed"; }
for f in secret-key data-key postgres-password valkey-password beszel-password beszel-agent-token; do [ -s "$work/r/hosts/home/secrets/$f" ] || fail "$f was not made"; done
[ "$(stat -c %a "$work/r/hosts/home/secrets/data-key")" = 600 ] || fail "a secret is not 0600"
! grep -rqF "$(cat "$work/r/hosts/home/secrets/postgres-password")" "$work/c.log" || fail "a secret reached the output"
ok "deploy-home.sh --check, --init-secrets, and no secret in the output"
# One name for both apps, or a tailnet name, is refused.
cp "$work/r/hosts/home/vaultwarden.env" "$work/vw.env"
send_line="$(grep '^SEND_ORIGIN=' "$work/vw.env")"
{ sed -n 's/^HOME_PUBLIC_ORIGIN=/DOMAIN=/p' "$work/r/hosts/home/home.env"; echo "$send_line"; } >"$work/r/hosts/home/vaultwarden.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed with one name for Home and the vault"; fi
printf 'DOMAIN=https://home.mytailnet.ts.net\n%s\n' "$send_line" >"$work/r/hosts/home/vaultwarden.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed with a tailnet name"; fi
grep -v '^SEND_ORIGIN=' "$work/vw.env" >"$work/r/hosts/home/vaultwarden.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed without SEND_ORIGIN"; fi
{ cat "$work/vw.env"; sed -n 's/^DOMAIN=/SEND_ORIGIN=/p' "$work/vw.env"; } >"$work/r/hosts/home/vaultwarden.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed with the vault's name as SEND_ORIGIN"; fi
cp "$work/vw.env" "$work/r/hosts/home/vaultwarden.env"
# The vault's mail needs its sender.
grep -v '^SMTP_FROM=' "$work/vw.env" >"$work/r/hosts/home/vaultwarden.env"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed without SMTP_FROM"; fi
cp "$work/vw.env" "$work/r/hosts/home/vaultwarden.env"
# The tunnel's token is optional; one that is no Cloudflare Tunnel token is refused.
printf 'not-a-token' >"$work/r/hosts/home/secrets/cloudflare-tunnel-token"
if bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1; then fail "--check passed with a bad tunnel token"; fi
printf '{"a":"x","t":"0123abcd-0123-4567-89ab-0123456789ab","s":"x"}' | base64 -w0 >"$work/r/hosts/home/secrets/cloudflare-tunnel-token"
bash "$work/r/scripts/deploy-home.sh" --check >/dev/null 2>&1 || fail "--check refuses a well-formed tunnel token"
rm "$work/r/hosts/home/secrets/cloudflare-tunnel-token"
# llama-server's port in two places must agree; the model's pin is complete; the monitor's path is one path part.
cp "$work/r/hosts/home/home.env" "$work/home.env"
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
ok "deploy-home.sh --check refuses one name for two apps, tailnet names, a missing or reused SEND_ORIGIN, no SMTP_FROM, a bad tunnel token, llama-server's ports apart, a model without its sha256 or pin, a bad monitor path and a bad CONTENT_DISK_UUID"
