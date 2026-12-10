#!/bin/sh
# fault_selftest.sh - the fault injector (fault.sh) is tested ITSELF, host-side, against stubs.
#
# A fault injector that cannot be reverted is the outage. What this proves, each with the
# case that must NOT be flagged next to it:
#   F1-F4   the guard: no bench mark / absent fleet env (= prod) / prod: REFUSED; marked + staging: allowed
#   F5      the dead-man timer is installed AND started BEFORE the fault is applied
#   F6      no timer, no fault: if the timer cannot start nothing is applied
#   F7      the revert needs neither the arming process nor the session: the poll alone undoes it
#           once the deadline has passed - and does NOT touch it before
#   F8      a reboot undoes a fault at once, unless it was armed with --keep-over-reboot
#   F9      ap-gone restores exactly what was there (a value, and "unset")
#   F10     a revert that cannot be verified keeps its record and is retried
#   F11     an injection the device cannot do is rc 4 (SKIP), never a pass
#   F12     a corrupt record fails SAFE (reverted)
# Red proof of the checks: F6/F7/F10 each have a mutated fault.sh run (timer start ignored; poll
# that never reverts; revert that deletes the record unverified) and must go red.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d -t fault-selftest-XXXXXX)"; trap 'rm -rf "${T:?}"' EXIT
pass=0; fail=0
P() { echo "  PASS  $1"; pass=$((pass+1)); }
F() { echo "  FAIL  $1 ($2)"; fail=$((fail+1)); }
ok() { if eval "$2"; then P "$1"; else F "$1" "${3:-condition false}"; fi; }

B="$T/bin"; mkdir -p "$B"
cat > "$B/iptables" <<'STUB'
#!/bin/sh
echo "iptables $*" >> "$S/seq.log"
f="$S/ipt"; touch "$f"
case "$1" in
  -N) grep -qx "chain $2" "$f" && exit 1; echo "chain $2" >> "$f" ;;
  -F) grep -v "^rule $2 " "$f" > "$f.t"; mv "$f.t" "$f" ;;
  -A) c="$2"; shift 2; echo "rule $c $*" >> "$f" ;;
  -C) grep -qx "hook $2 $4" "$f" ;;
  -I) echo "hook $2 $5" >> "$f" ;;
  -D) grep -qx "hook $2 $4" "$f" || exit 1; grep -vx "hook $2 $4" "$f" > "$f.t"; mv "$f.t" "$f" ;;
  -X) [ -n "${FAIL_X:-}" ] && exit 1; grep -vx "chain $2" "$f" > "$f.t"; mv "$f.t" "$f" ;;
  -S) sed -n 's/^chain \(.*\)/-N \1/p; s/^hook \(.*\) \(.*\)/-A \1 -j \2/p; s/^rule /-A /p' "$f" ;;
esac
STUB
cat > "$B/nmcli" <<'STUB'
#!/bin/sh
echo "nmcli $*" >> "$S/seq.log"
case "$*" in
  "-g 802-11-wireless.bssid connection show "*) for a; do :; done; cat "$S/bssid.$a" 2>/dev/null ;;
  "connection modify "*) n="$3"; printf '%s\n' "$5" > "$S/bssid.$n" ;;
esac
exit 0
STUB
cat > "$B/ip" <<'STUB'
#!/bin/sh
case "$*" in
  *"addr show dev"*) echo "3: wlan0    inet 198.51.100.7/24 brd 198.51.100.255 scope global wlan0" ;;
  *"route show dev"*) echo "198.51.100.0/24 proto kernel scope link src 198.51.100.7" ;;
esac
STUB
cat > "$B/systemctl" <<'STUB'
#!/bin/sh
echo "systemctl $*" >> "$S/seq.log"
case "$1" in
  start) [ -n "${FAIL_TIMER:-}" ] && exit 1; echo active > "$S/timer" ;;
  disable) rm -f "$S/timer" ;;
  is-active) [ -f "$S/timer" ] ;;
esac
STUB
cat > "$B/tc" <<'STUB'
#!/bin/sh
echo "tc $*" >> "$S/seq.log"; case "$1 $2" in "qdisc show") [ -f "$S/netem" ] && echo "qdisc netem" ;; "qdisc replace") touch "$S/netem" ;; "qdisc del") rm -f "$S/netem" ;; esac; exit 0
STUB
chmod +x "$B"/*

# a fresh device: marked as bench, staging
dev() {
    S="$T/$1"; rm -rf "$S"; mkdir -p "$S/state" "$S/units"; export S
    echo 'bench=1' > "$S/bench"
    printf 'GA_FLEET_ENV=staging\n' > "$S/svc-override"; : > "$S/svc-default"
    FAULT="${FAULT_SH:-$HERE/fault.sh}"
}
fa() {   # fa <fault.sh args>   (runs with the stubs, in the current device)
    env PATH="$B:$PATH" S="$S" GA_FAULT_STATE="$S/state" GA_FAULT_UNIT_DIR="$S/units" GA_FAULT_BENCH_MARK="$S/bench" \
        GA_FAULT_SVC_DEFAULT="$S/svc-default" GA_FAULT_SVC_OVERRIDE="$S/svc-override" GA_FAULT_SVC_LIB="$S/none" \
        GA_FAULT_NOW="${NOW:-1000}" GA_FAULT_BOOT_ID="${BOOT:-boot1}" GA_FAULT_IPTABLES="$B/iptables" GA_FAULT_NMCLI="$B/nmcli" \
        GA_FAULT_IP="$B/ip" GA_FAULT_TC="${TCBIN:-$B/tc}" GA_FAULT_SYSTEMCTL="$B/systemctl" FAIL_X="${FAIL_X:-}" FAIL_TIMER="${FAIL_TIMER:-}" \
        sh "${FAULT_SH:-$HERE/fault.sh}" "$@"
}

echo ""
echo "=== fault.sh (device fault injector), host selftest ==="
echo "--- F1-F4: the guard ---"
dev g1; rm -f "$S/bench"; fa arm block-egress wlan0 >/dev/null 2>&1; rc=$?
ok "F1 no bench mark: REFUSED (rc 2), nothing applied" '[ $rc -eq 2 ] && ! grep -q "iptables" "$S/seq.log" 2>/dev/null'
dev g2; : > "$S/svc-override"; fa arm block-egress wlan0 >/dev/null 2>&1; rc=$?
ok "F2 fleet env absent (= production): REFUSED" '[ $rc -eq 2 ] && [ ! -s "$S/seq.log" ]'
dev g3; echo 'GA_FLEET_ENV=prod' > "$S/svc-override"; fa arm block-egress wlan0 >/dev/null 2>&1; rc=$?
ok "F3 fleet env prod: REFUSED" '[ $rc -eq 2 ]'
dev g4; echo 'bench=0' > "$S/bench"; fa arm block-egress wlan0 >/dev/null 2>&1; rc=$?
ok "F3b a mark that does not say bench=1: REFUSED" '[ $rc -eq 2 ]'
dev g5; fa arm block-egress wlan0 >/dev/null 2>&1; rc=$?
ok "F4 bench mark + staging: allowed (must-not-flag)" '[ $rc -eq 0 ] && grep -q "hook OUTPUT GA_HANDOVER" "$S/ipt"'

echo "--- F5/F6: the dead-man timer comes first ---"
dev o1; fa arm block-egress wlan0 >/dev/null 2>&1
ok "F5a the timer is started BEFORE the first firewall change" '[ "$(grep -n "systemctl start" "$S/seq.log" | head -1 | cut -d: -f1)" -lt "$(grep -n "^iptables -N" "$S/seq.log" | head -1 | cut -d: -f1)" ]' "$(head -8 "$S/seq.log" | tr '\n' ';')"
ok "F5b the revert units exist on disk (they survive a reboot) and the helper is copied to persistent storage" '[ -f "$S/units/ga-handover-revert.timer" ] && [ -f "$S/units/ga-handover-revert.service" ] && [ -x "$S/state/bin/ga-handover-fault" ]'
dev o2; FAIL_TIMER=1 fa arm block-egress wlan0 >/dev/null 2>&1; rc=$?
ok "F6 the timer cannot start: rc!=0, the firewall is NEVER touched, no record is left" '[ $rc -ne 0 ] && ! grep -q "^iptables" "$S/seq.log" && [ -z "$(ls "$S/state/armed" 2>/dev/null)" ]' "rc=$rc $(cat "$S/seq.log" | tr '\n' ';')"
M="$T/mut-f6.sh"; sed 's/if ! install_revert_timer; then/if false; then/' "$HERE/fault.sh" > "$M"
dev o3; FAULT_SH="$M" FAIL_TIMER=1 fa arm block-egress wlan0 >/dev/null 2>&1
ok "F6-red a fault.sh that ignores the timer result DOES touch the firewall (the check can fail)" 'grep -q "^iptables -N" "$S/seq.log"'
unset FAULT_SH

echo "--- F7: the revert needs no session ---"
dev r1; NOW=1000 fa arm block-egress wlan0 --ttl 100 >/dev/null 2>&1
NOW=1050 fa poll >/dev/null 2>&1
ok "F7a before the deadline the poll leaves the fault alone (must-not-flag)" 'grep -q "hook OUTPUT GA_HANDOVER" "$S/ipt" && [ -f "$S/timer" ]'
NOW=1100 fa poll >/dev/null 2>&1
ok "F7b at the deadline the poll alone removes it: hook, chain, record, timer, units" '! grep -q GA_HANDOVER "$S/ipt" && [ -z "$(ls "$S/state/armed" 2>/dev/null)" ] && [ ! -f "$S/timer" ] && [ ! -f "$S/units/ga-handover-revert.timer" ]' "$(cat "$S/ipt")"
M="$T/mut-f7.sh"; sed 's/if \[ "\$_n" -ge "\$_dl" \]; then/if false; then/' "$HERE/fault.sh" > "$M"
dev r2; FAULT_SH="$M" NOW=1000 fa arm block-egress wlan0 --ttl 100 >/dev/null 2>&1; FAULT_SH="$M" NOW=5000 fa poll >/dev/null 2>&1
ok "F7-red a poll that never reverts leaves the fault in place (the check can fail)" 'grep -q "hook OUTPUT GA_HANDOVER" "$S/ipt"'
unset FAULT_SH

echo "--- F8: a reboot ---"
dev b1; BOOT=boot1 fa arm block-egress wlan0 --ttl 1000 >/dev/null 2>&1; BOOT=boot2 fa poll >/dev/null 2>&1
ok "F8a after a reboot the fault is gone at the first poll, long before its deadline" '! grep -q GA_HANDOVER "$S/ipt"'
dev b2; BOOT=boot1 fa arm ap-gone homewifi --ttl 1000 --keep-over-reboot >/dev/null 2>&1; BOOT=boot2 NOW=1100 fa poll >/dev/null 2>&1
ok "F8b --keep-over-reboot keeps it across the boot (it is how 'reboot in the middle of a failover' is tested)" '[ "$(cat "$S/bssid.homewifi")" = "02:00:00:00:00:01" ]'
BOOT=boot2 NOW=2100 fa poll >/dev/null 2>&1
ok "F8c ...but the deadline still reverts it" '[ -z "$(cat "$S/bssid.homewifi")" ] && [ -z "$(ls "$S/state/armed" 2>/dev/null)" ]'

echo "--- F9: ap-gone restores exactly what was there ---"
dev a1; printf 'AA:BB:CC:DD:EE:01\n' > "$S/bssid.homewifi"; fa arm ap-gone homewifi >/dev/null 2>&1
ok "F9a armed: the profile is pinned to the bogus BSSID and taken down" '[ "$(cat "$S/bssid.homewifi")" = "02:00:00:00:00:01" ] && grep -q "connection down homewifi" "$S/seq.log"'
fa revert all >/dev/null 2>&1
ok "F9b reverted: the original BSSID is back" '[ "$(cat "$S/bssid.homewifi")" = "AA:BB:CC:DD:EE:01" ]'
dev a2; fa arm ap-gone homewifi >/dev/null 2>&1; fa revert all >/dev/null 2>&1
ok "F9c a profile that had NO bssid gets none back (not the bogus one)" '[ -z "$(cat "$S/bssid.homewifi")" ]'

echo "--- F10: an unverified revert is not forgotten ---"
dev v1; fa arm block-egress wlan0 >/dev/null 2>&1; FAIL_X=1 fa revert all >/dev/null 2>&1; rc=$?
ok "F10a the chain cannot be deleted: rc!=0 and the record is KEPT" '[ $rc -ne 0 ] && [ -n "$(ls "$S/state/armed" 2>/dev/null)" ]'
fa poll >/dev/null 2>&1; NOW=999999 fa poll >/dev/null 2>&1
ok "F10b the next poll retries and finishes it" '! grep -q GA_HANDOVER "$S/ipt" && [ -z "$(ls "$S/state/armed" 2>/dev/null)" ]'
M="$T/mut-f10.sh"; sed 's/if \[ "\$_rc" -eq 0 \]; then rm -f "\$rec"; say "reverted \$id (verified)"; else/if true; then rm -f "$rec"; say "reverted"; else/' "$HERE/fault.sh" > "$M"
dev v2; FAULT_SH="$M" fa arm block-egress wlan0 >/dev/null 2>&1; FAULT_SH="$M" FAIL_X=1 fa revert all >/dev/null 2>&1
ok "F10-red a revert that forgets unverified faults loses the record while the chain is still there (the check can fail)" '[ -z "$(ls "$S/state/armed" 2>/dev/null)" ] && grep -q "chain GA_HANDOVER" "$S/ipt"'
unset FAULT_SH

echo "--- F11/F12 ---"
dev s1; export TCBIN="$T/no-such-tc"; fa arm slow wlan0 >/dev/null 2>&1; rc=$?; unset TCBIN
ok "F11 no tc on the device: rc 4 (a SKIP), no record left, nothing claimed" '[ $rc -eq 4 ] && [ -z "$(ls "$S/state/armed" 2>/dev/null)" ]' "rc=$rc"
dev s2; fa arm slow wlan0 >/dev/null 2>&1; rc=$?; fa revert all >/dev/null 2>&1
ok "F11b with tc: armed, then reverted and verified (must-not-flag)" '[ $rc -eq 0 ] && [ ! -f "$S/netem" ]'
dev c1; fa arm block-egress wlan0 >/dev/null 2>&1; f=$(ls "$S/state/armed" | head -1); sed -i 's/^deadline=.*/deadline=garbage/' "$S/state/armed/$f"; fa poll >/dev/null 2>&1
ok "F12 a corrupt deadline fails SAFE: the fault is reverted" '! grep -q GA_HANDOVER "$S/ipt"'

echo ""
echo "--- fault selftest: ${pass} passed, ${fail} failed ---"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
