#!/usr/bin/env bash
# One-time import of Medley's laptop database into the laptop's local Home PostgreSQL
# (RUNBOOK.md, "Testing on the laptop"). The live desk.db is only copied, never opened; the import
# reads the copy. The services publish no port, so the importer runs inside the rootless network
# namespace (podman unshare --rootless-netns), where the containers' IPs answer. Secrets go to a
# 700 temp dir that is removed on exit; nothing is printed but the importer's summary.
#
#   scripts/home-local-import.sh OWNER_EMAIL               (the owner must have finished first-open setup)
#   scripts/home-local-import.sh OWNER_EMAIL --archive DIR (the photo archive copy instead: DIR/database.db,
#                                                          DIR/Photos/All, DIR/Drive/Tools/photo-sorting/faces.json)
#
# MEDLEY_REPO (default ~/Projects/apps/medley), CARGO_TARGET_DIR (default its target/).
set -euo pipefail
email="${1:?usage: home-local-import.sh OWNER_EMAIL [--archive DIR]}"
archive=""; [ "${2:-}" = --archive ] && archive="${3:?--archive needs a folder}"
repo="${MEDLEY_REPO:-$HOME/Projects/apps/medley}"
target="${CARGO_TARGET_DIR:-$HOME/Projects/apps/medley/target}"
bin="$target/debug/home-import-desk"; pkg=home-import-desk
[ -n "$archive" ] && { bin="$target/debug/home-import-archive"; pkg=home-import-archive; }
desk="${DESK_DB:-$HOME/.local/share/desk/desk.db}"

if [ ! -x "$bin" ]; then
  (cd "$repo" && heavy env CARGO_BUILD_JOBS=6 CARGO_TARGET_DIR="$target" cargo build --locked -p "$pkg")
fi
tmp="$(mktemp -d)"; chmod 700 "$tmp"; trap 'rm -rf "$tmp"' EXIT
[ -n "$archive" ] || for ext in "" -wal -shm; do [ -e "$desk$ext" ] && cp "$desk$ext" "$tmp/desk.db$ext"; done
secret() { podman secret inspect --showsecret --format '{{.SecretData}}' "$1"; }
ip() { podman inspect -f '{{(index .NetworkSettings.Networks "home-local-backend").IPAddress}}' "$1"; }
secret home-local-secret-key >"$tmp/secret.key"; secret home-local-data-key >"$tmp/data.key"
pg="$(secret home-local-database-url | sed "s/@home-local-postgres:/@$(ip home-local-postgres):/")"
vk="$(secret home-local-valkey-url | sed "s/@home-local-valkey:/@$(ip home-local-valkey):/")"
origin="$(sed -n 's/^HOME_PUBLIC_ORIGIN=//p' "$HOME/.config/home-local/home.env")"
if [ -n "$archive" ]; then
  args=(--db "$archive/database.db" --faces "$archive/Drive/Tools/photo-sorting/faces.json" --photos "$archive/Photos/All")
else
  args=(--user "$email" --db "$tmp/desk.db" --media "$HOME/Media")
fi
podman unshare --rootless-netns env DATABASE_URL="$pg" VALKEY_URL="$vk" \
  HOME_SECRET_KEY_FILE="$tmp/secret.key" HOME_DATA_KEY_FILE="$tmp/data.key" \
  HOME_PUBLIC_ORIGIN="$origin" HOME_OWNER_EMAIL="$email" HOME_MAILER=log \
  "$bin" "${args[@]}"
