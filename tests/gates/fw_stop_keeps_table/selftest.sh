#!/bin/bash
# fw_stop_keeps_table/selftest.sh - stopping ga-firewall.service must not delete the firewall table.
# The unit is ordered After=docker.service, so at shutdown it stops BEFORE docker; a table-deleting
# stop action leaves the containers running without the firewall.
#   must-flag : a unit with ExecStop / ExecStopPost / ExecStopPre that deletes or flushes the table,
#               and a unit that lost its ExecStart (the check must not pass on an empty unit)
#   must-pass : the live unit
# GA_FWSTOP_REPO points it at another tree (red proof). The live unit missing = FAIL, never skip.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="${GA_FWSTOP_REPO:-$(cd "$HERE/../../.." && pwd)}"
UNIT="$ROOT/buildroot-external/rootfs-overlay/etc/systemd/system/ga-firewall.service"
W="$(mktemp -d "${TMPDIR:-/tmp}/fwstop-XXXXXX")"; trap 'rm -rf "$W"' EXIT
ran=0; bad=0
ok() { ran=$((ran+1)); echo "  ok    $1"; }
no() { ran=$((ran+1)); bad=$((bad+1)); echo "  FAIL  $1"; }
[ -f "$UNIT" ] || { echo "FAIL: $UNIT missing"; exit 1; }

# verdict <unit>: 0 = fine. Active (non-comment) lines only; continuation lines are joined first.
verdict() {
  local act; act=$(sed -e ':a' -e '/\\$/N; s/\\\n//; ta' "$1" | grep -vE '^[[:space:]]*#')
  grep -qE '^ExecStart=/usr/libexec/ga-firewall-gate$' <<<"$act" || return 2
  grep -qE '^After=.*docker\.service' <<<"$act" || return 3
  if grep -E '^ExecStop(Pre|Post)?=' <<<"$act" | grep -qiE 'delete|flush|ga_firewall|nft'; then return 1; fi
  return 0
}
mk() { sed "$2" "$UNIT" > "$W/$1"; }
echo "== must-flag"
mk stop.service 's|^\(ExecStart=.*\)$|\1\nExecStop=/bin/sh -c "nft delete table inet ga_firewall"|'
verdict "$W/stop.service"; [ $? = 1 ] && ok "ExecStop deleting the table is flagged" || no "ExecStop deleting the table is flagged"
mk stoppost.service 's|^\(ExecStart=.*\)$|\1\nExecStopPost=/usr/sbin/nft flush ruleset|'
verdict "$W/stoppost.service"; [ $? = 1 ] && ok "ExecStopPost flushing is flagged" || no "ExecStopPost flushing is flagged"
mk cont.service 's|^\(ExecStart=.*\)$|\1\nExecStop=/bin/sh -c "command -v nft \\\\\n  \&\& nft delete table inet ga_firewall"|'
verdict "$W/cont.service"; [ $? = 1 ] && ok "continuation-line ExecStop is flagged" || no "continuation-line ExecStop is flagged"
mk empty.service '/^ExecStart=/d'
verdict "$W/empty.service"; [ $? = 2 ] && ok "a unit without ExecStart is flagged (not a pass by absence)" || no "a unit without ExecStart is flagged"
echo "== must-pass"
verdict "$UNIT"; rc=$?; [ $rc = 0 ] && ok "live unit: no table-deleting stop action, ExecStart and After=docker intact" || no "live unit (verdict $rc): $(grep -E '^ExecStop' "$UNIT")"
printf '# ExecStop=/bin/sh -c "nft delete table inet ga_firewall"\n' | cat "$UNIT" - > "$W/commented.service"
verdict "$W/commented.service"; [ $? = 0 ] && ok "a commented-out ExecStop does not flag" || no "a commented-out ExecStop does not flag"
echo "== nothing else removes the table at stop"
n=$(grep -rlE '^ExecStop(Pre|Post)?=.*ga_firewall' "$ROOT/buildroot-external" "$ROOT/buildroot-ihost" "$ROOT/buildroot-dsgw210" 2>/dev/null | wc -l)
[ "$n" = 0 ] && ok "no unit in the tree has a stop action naming the table" || no "$n unit(s) with a stop action naming the table"
[ "$ran" -ge 7 ] || { echo "FAIL: only $ran checks ran"; exit 1; }
echo "$ran checks, $bad failed"; exit $((bad > 0))
