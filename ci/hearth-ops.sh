#!/usr/bin/env bash
# Tests hosts/home/ops/hearth-ops, Hearth's host helper, with stand-ins for systemctl and journalctl that only write down
# what they were asked (HEARTH_OPS_SYSTEMCTL, HEARTH_OPS_JOURNALCTL; HEARTH_OPS_STATE, HEARTH_OPS_QUADLETS,
# HEARTH_OPS_NOW sets the clock). Only the allowed units pass, odd requests are refused before anything runs, restart and
# stop are rate limited, and a followed log ends when the reader goes. Touches no unit.
#
#   bash ci/hearth-ops.sh
#
# Prints "ok   ..." per case and stops with "FAIL ..." on the first failure.
# shellcheck disable=SC2015 # A && B || fail: fail when either check fails
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
ops="$(dirname "$here")/hosts/home/ops/hearth-ops"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL $*"; exit 1; }
ok() { echo "ok   $*"; }

mkdir -p "$work/bin" "$work/quadlets"
cat >"$work/bin/systemctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE/systemctl.calls"
if [ "$2" = show ]; then
  printf 'ActiveState=active\nSubState=running\nStateChangeTimestamp=@1792500000\nSourcePath=%s/home-server.container\n' "$HEARTH_OPS_QUADLETS"
fi
SH
cat >"$work/bin/journalctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FAKE/journalctl.calls"
case " $* " in
  *" --follow "*) while :; do echo "2026-12-09T10:00:00+0000 home home-server[1]: a line"; sleep 0.02; done ;;
  *) echo "2026-12-09T10:00:00+0000 home home-server[1]: ERROR one line" ;;
esac
SH
chmod +x "$work/bin/systemctl" "$work/bin/journalctl"
printf '[Container]\nImage=ghcr.io/somethim-home/home-server:latest\n' >"$work/quadlets/home-server.container"

export FAKE="$work" HEARTH_OPS_SYSTEMCTL="$work/bin/systemctl" HEARTH_OPS_JOURNALCTL="$work/bin/journalctl" \
  HEARTH_OPS_STATE="$work/state" HEARTH_OPS_QUADLETS="$work/quadlets" HEARTH_OPS_NOW=1792500000

# ask <request>: the answer on stdout, the helper's log in $work/stderr
ask() { printf '%s\n' "$1" | bash "$ops" 2>"$work/stderr"; }
calls() { cat "$work/systemctl.calls" "$work/journalctl.calls" 2>/dev/null || true; }
reset() { rm -f "$work/systemctl.calls" "$work/journalctl.calls"; rm -rf "$work/state"; }

reset
out="$(ask 'status home-server')"
[ "$(head -n 1 <<<"$out")" = ok ] || fail "status: $out"
grep -qx 'ActiveState=active' <<<"$out" && grep -qx 'StateChangeTimestamp=@1792500000' <<<"$out" || fail "status fields: $out"
grep -qx 'Image=ghcr.io/somethim-home/home-server:latest' <<<"$out" || fail "status image: $out"
! grep -q '^SourcePath=' <<<"$out" || fail "the quadlet path is not handed out: $out"
grep -qx -- '--user show --timestamp=unix -p ActiveState -p SubState -p StateChangeTimestamp -p SourcePath -- home-server.service' "$work/systemctl.calls" ||
  fail "status call: $(calls)"
ok "status says the state, since when and the image"

reset
[ "$(ask 'restart postgres')" = ok ] || fail "restart"
grep -qx -- '--user --no-block restart -- postgres.service' "$work/systemctl.calls" || fail "restart call: $(calls)"
[ "$(ask 'stop postgres')" = "error rate_limited" ] || fail "a second action within 30 s"
grep -q 'rate limited stop postgres' "$work/stderr" || fail "the limit is logged"
[ "$(ask 'restart valkey')" = ok ] || fail "another unit has its own limit"
[ "$(ask 'start postgres')" = ok ] || fail "start is not limited"
[ "$(HEARTH_OPS_NOW=1792500031 ask 'stop postgres')" = ok ] || fail "after 30 s"
[ "$(ask 'restart home-content-fetch@atlas')" = ok ] || fail "a place's fetch"
ok "restart and stop act once per unit per 30 s; start is free"

reset
for request in 'status freehire-private-api' 'restart freehire-private-db' 'stop beszel-agent' 'logs snowflake follow' \
  'restart home-content-fetch@evil' 'restart home-server@x'; do
  [ "$(ask "$request")" = "error not_allowed" ] || fail "not refused as not allowed: $request"
  grep -q 'refused (not_allowed)' "$work/stderr" || fail "the refusal is logged: $request"
done
# shellcheck disable=SC2016 # the requests are literal text
for request in 'status home-server.service' 'status Home-Server' 'status ../home-server' 'status home-server; systemctl --user stop postgres' 'status $(id)' 'status `id`' 'restart home-server postgres' \
  'status  home-server' 'status home-server ' 'logs home-server --since=x' 'logs home-server 1 follow extra' \
  'logs home-server follow 1' 'logs home-server -1' 'exec home-server' 'Status home-server' 'status' '' \
  "status home-server$(printf '\t')" "restart $(printf 'x%.0s' {1..200})" 'status home-server|id'; do
  [ "$(ask "$request")" = "error bad_request" ] || fail "not refused as a bad request: $request"
done
[ -z "$(calls)" ] || fail "something ran for a refused request: $(calls)"
[ "$(printf 'restart postgres\0stop valkey\n' | bash "$ops" 2>/dev/null)" != ok ] || fail "a NUL in the request"
[ "$(printf 'status home-server\nstop postgres\n' | bash "$ops" 2>/dev/null | head -n 1)" = ok ] || fail "the first line"
grep -q 'stop' "$work/systemctl.calls" && fail "only the first line is read"
ok "other units, injection attempts and odd arguments are refused, logged, and run nothing"

reset
out="$(ask 'logs home-server 1792400000')"
[ "$(head -n 1 <<<"$out")" = ok ] && grep -q 'ERROR one line' <<<"$out" || fail "logs: $out"
grep -qx -- '--user --no-pager --output=short-iso --lines=1000 -u home-server.service --since=@1792400000' "$work/journalctl.calls" ||
  fail "logs call: $(calls)"
ok "logs read the unit's journal since a time"

reset
start=$SECONDS
printf 'logs home-server follow\n' | timeout 10 bash "$ops" 2>/dev/null | head -n 5 >"$work/followed" || true
[ $((SECONDS - start)) -lt 5 ] || fail "the followed log did not end when the reader went"
[ "$(wc -l <"$work/followed")" = 5 ] || fail "followed lines"
grep -q -- '--follow' "$work/journalctl.calls" || fail "follow: $(calls)"
ok "a followed log ends when the reader closes"
