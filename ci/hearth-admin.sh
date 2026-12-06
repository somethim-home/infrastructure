#!/usr/bin/env bash
# Tests scripts/hearth-admin without a server: --local with a throwaway HOME and stand-ins for podman, systemctl,
# journalctl and curl that only write down what they were asked. The destructive commands do nothing without their
# word, take a backup before they change anything, and never touch the vault or the media.
#
#   bash ci/hearth-admin.sh
#
# Prints "ok   ..." per case and stops with "FAIL ..." on the first failure.
# shellcheck disable=SC2015 # A && B || fail: fail when either check fails
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
admin="$(dirname "$here")/scripts/hearth-admin"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL $*"; exit 1; }
ok() { echo "ok   $*"; }

export HOME="$work/home" log="$work/log"
mkdir -p "$HOME/.config/home-local" "$work/bin" "$work/volume"
printf 'HOME_PUBLIC_ORIGIN=http://localhost:18080\nHOME_OWNER_EMAIL=owner@home.localhost\nHOME_MAILER=log\n' >"$HOME/.config/home-local/home.env"
for tool in podman systemctl journalctl curl; do
  cat >"$work/bin/$tool" <<EOF
#!/usr/bin/env bash
echo "$tool \$*" >>"\$log"
case "$tool \$*" in
  *pg_dump*) echo "a dump" ;;
  *"volume inspect"*) echo "$work/volume" ;;
  *"is-active"*) echo active ;;
  journalctl*) echo "WARN mail not sent link=http://localhost:18080/setup?token=abc code=" ;;
esac
EOF
  chmod +x "$work/bin/$tool"
done
export PATH="$work/bin:$PATH"
host="$(hostname)"
run() { : >"$log"; "$admin" --local "$@" >"$work/out" 2>&1; } # run <command> [args], stdin from the caller
asked() { grep -c -- "$1" "$log" || true; }
before() { # before <first> <second>: the first was asked before the second
  local a b
  a="$(grep -n -- "$1" "$log" | head -n 1 | cut -d: -f1)"
  b="$(grep -n -- "$2" "$log" | head -n 1 | cut -d: -f1)"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}

run help </dev/null || fail "help"
grep -q reset-password "$work/out" || fail "help does not name reset-password"
if run frobnicate </dev/null; then fail "an unknown command passed"; fi
ok "help, and an unknown command is refused"

run setup-link </dev/null || fail "setup-link"
grep -q 'http://localhost:18080/setup?token=abc' "$work/out" || fail "setup-link does not show the log's link"
ok "setup-link shows the newest link from the log"

run backup </dev/null || fail "backup"
dump="$(find "$HOME/.local/share/home-server/backups/postgres" -name 'home-*.dump')"
[ -n "$dump" ] && [ "$(stat -c %a "$dump")" = 600 ] || fail "backup wrote no dump only the user can read"
ok "backup writes a private home-<time>.dump"

for word in no "" YES; do
  printf '%s\n' "$word" | run restore "$(basename "$dump")" && fail "restore went on after \"$word\""
  [ "$(asked 'DROP DATABASE')$(asked pg_restore)$(asked 'systemctl --user stop')" = 000 ] || fail "restore changed something after \"$word\""
  printf '%s\n' "$word" | run reset-password && fail "reset-password went on after \"$word\""
  [ "$(asked reset-owner)$(asked 'auth/setup/start')" = 00 ] || fail "reset-password changed something after \"$word\""
  printf '%s\n' "$word" | run wipe && fail "wipe went on after \"$word\""
  [ "$(asked 'DROP DATABASE')$(asked FLUSHALL)$(asked unshare)" = 000 ] || fail "wipe changed something after \"$word\""
done
printf 'yes\n' | run wipe && fail "wipe went on after \"yes\" (it wants the host name)"
ok "restore, reset-password and wipe change nothing without their word"

printf 'yes\n' | run restore "$(basename "$dump")" || fail "restore"
before pg_dump 'DROP DATABASE' || fail "restore did not take a backup first"
before 'stop home-local-server' 'DROP DATABASE' && before pg_restore 'start home-local-server' || fail "restore ran with the server up"
ok "restore: a backup first, then the dump, with the server stopped"

printf 'yes\n' | run reset-password || fail "reset-password"
before reset-owner 'auth/setup/start' || fail "reset-password did not reset, then ask for a link"
grep -q 'http://localhost:18080/setup?token=abc' "$work/out" || fail "reset-password does not show the new link"
ok "reset-password resets the owner and shows the new setup link"

printf '%s\n' "$host" | run wipe || fail "wipe"
before pg_dump 'DROP DATABASE' || fail "wipe did not take a backup first"
[ "$(asked FLUSHALL)" = 1 ] && [ "$(asked "find $work/volume -mindepth 1 -delete")" = 1 ] || fail "wipe did not empty the cache and the data volume"
! grep -Eq 'vaultwarden|/Media|secret (rm|create)|volume rm' "$log" || fail "wipe touched the vault, the media or a secret"
grep -q 'This keeps' "$work/out" && grep -q 'your media files' "$work/out" || fail "wipe does not say what it keeps"
ok "wipe: a backup first, then the database, the cache and the data volume; never the vault, the media or a secret"
