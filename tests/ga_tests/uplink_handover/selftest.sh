#!/bin/sh
# selftest.sh - proves the uplink handover checks can go RED (rules 6, 45, 50, 51).
#
# A handover test that has never failed says nothing. Here every check family is
# run against a ladder (or a world) that is broken in exactly the way the check
# exists to catch, and the SPECIFIC check must fire - not "something failed" -
# while its neighbour that must stay green does stay green (must-not-flag).
#
#   A  mutants of the LIVE ladder (made at run time from the live file; if a mutation no longer
#      applies the self-test FAILS, it never skips - rule 51c)
#        M1 the ladder before the #2228 fix (reverse patch)  -> the return tests must fail, failover must stay green
#        M2 a ladder that does nothing                      -> the failover tests must fail
#        M3 return switched off                             -> the return tests must fail
#        M4 eager (one strike switches)                     -> the short-drop counter-test must fail
#        M5 flapping return guards (no ticks/dwell/gap)     -> the dead-better-network counter-test must fail
#        M6 Ethernet failover off                           -> the Ethernet test must fail
#        M7 a limit that is too tight                       -> the failover tests must fail (the limit is not decorative)
#   B  the check library: empty input, a mesh without relays, a partial DNS answer, a double
#      switch line are red; "fm not asked" is SKIP and never PASS
#   C  the harness: SKIP is never counted as PASS; a run that inspects nothing fails
#   D  reboot checks (KG-03, closed by #1275): green on the live ladder; red when the record lives only in /run
#   E  the device fault injector (fault_selftest.sh)
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
LIVE="$ROOT/buildroot-external/rootfs-overlay/usr/sbin/ga-uplink-ladder"
T="$(mktemp -d -t handover-selftest-XXXXXX)"
trap 'rm -rf "${T:?}"' EXIT
pass=0; fail=0
P() { echo "  PASS  $1"; pass=$((pass+1)); }
F() { echo "  FAIL  $1 ($2)"; fail=$((fail+1)); }
ok() { if eval "$2"; then P "$1"; else F "$1" "${3:-condition false}"; fi; }

# run the host part; $1 = ids regexp, rest = env assignments. Output in $T/out, exit code in $RC.
ho() {
    _only="$1"; shift
    env GA_HANDOVER_ONLY="$_only" "$@" sh "$HERE/test.sh" > "$T/out" 2>&1; RC=$?
}
red()   { grep -q "^  FAIL  $1" "$T/out"; }
green() { grep -q "^  PASS  $1" "$T/out"; }

echo ""
echo "=== uplink_handover selftest ==="
echo "--- green baseline (the live ladder, the checks used below) ---"
ho 'HO-(S1|C1)' ; ok "BASE-1 the live ladder passes the failover/return and the short-drop checks" '[ $RC -eq 0 ] && green HO-S1a && green HO-S1d && green HO-C1a' "rc=$RC $(grep '^  FAIL' "$T/out" | head -3)"

echo "--- A: mutants of the live ladder ---"
mk() { cp "$LIVE" "$T/$1"; chmod +x "$T/$1"; }
# M1: the ladder as it was before #2228 (the fix hunk reversed)
mk m1; if patch -s -R -p1 "$T/m1" < "$HERE/fixtures/fix-2228-record-clear.patch" >/dev/null 2>&1; then
    ho 'HO-S1' GA_HANDOVER_LADDER_RUN="$T/m1"
    ok "M1a before the #2228 fix: the return after a failover FAILS (HO-S1d)" 'red HO-S1d' "$(grep 'HO-S1d' "$T/out")"
    ok "M1b ...and the failover itself stays green (HO-S1a): the red is the return, not everything" 'green HO-S1a'
    ho 'HO-S3' GA_HANDOVER_LADDER_RUN="$T/m1"
    ok "M1c ...same for Wi-Fi A -> B -> A (HO-S3c)" 'red HO-S3c'
else F "M1 the #2228 reverse patch no longer applies to the live ladder" "update fixtures/fix-2228-record-clear.patch - never skip"; fi
printf '#!/bin/sh\nexit 0\n' > "$T/m2"; chmod +x "$T/m2"
ho 'HO-S[13]' GA_HANDOVER_LADDER_RUN="$T/m2"
ok "M2a a ladder that does nothing: failover to the dongle FAILS (HO-S1a)" 'red HO-S1a'
ok "M2b ...and to Wi-Fi B (HO-S3a)" 'red HO-S3a'
ho 'HO-S1' GA_SIM_EXTRA="GA_LADDER_RETURN=0"
ok "M3 return switched off: HO-S1d FAILS, HO-S1a stays green" 'red HO-S1d && green HO-S1a'
ho 'HO-C1' GA_SIM_EXTRA="GA_LADDER_FAILS=1 GA_UPLINK_FAST_STRIKES=1"
ok "M4 one strike switches: the short-drop counter-test FAILS (HO-C1a)" 'red HO-C1a' "$(grep 'HO-C1' "$T/out" | head -2)"
ho 'HO-C4' GA_SIM_EXTRA="GA_LADDER_RETURN_TICKS=1 GA_LADDER_RETURN_GAP_S=0 GA_LADDER_RETURN_DWELL_S=0 GA_LADDER_TRIED_COOLDOWN_S=0"
ok "M5 no return guards: the dead-better-network counter-test FAILS (HO-C4a)" 'red HO-C4a' "$(grep 'HO-C4' "$T/out" | head -2)"
ho 'HO-S4' GA_SIM_EXTRA="GA_UPLINK_FAILOVER=0"
ok "M6 Ethernet failover off: HO-S4a FAILS" 'red HO-S4a'
ho 'HO-S1' GA_HANDOVER_FAILOVER_LIMIT_S=200
ok "M7 a 200 s limit: the failover checks FAIL (HO-S1a and the worst phase HO-S1w)" 'red HO-S1a && red HO-S1w'
ho 'HO-S1' GA_SIM_EXTRA="GA_UPLINK_WIFI_FAST=0"
ok "M8 without the ladder's own Wi-Fi probe (#2228) the 330 s limit FAILS in the worst phase (HO-S1w)" 'red HO-S1w'

echo "--- B: the check library ---"
. "$HERE/checks.sh"
: > "$T/empty"
printf '' | chk_mesh_deep; ok "B1 empty netbird status is red (nothing inspected)" '[ $? -eq 1 ]' ""
echo '{"management":{"connected":true},"signal":{"connected":true},"relays":{"total":5,"available":0},"peers":{"total":3,"connected":0}}' | chk_mesh_deep
ok "B2 management+signal up but no relay and no peer is RED (the K10 case)" '[ $? -eq 1 ]'
echo '{"management":{"connected":true},"signal":{"connected":true},"relays":{"total":5,"available":2},"peers":{"total":3,"connected":0}}' | chk_mesh_deep
ok "B3 ...a relay is enough (must-not-flag)" '[ $? -eq 0 ]'
echo '{"management":{"connected":true},"signal":{"connected":true},"relays":{"total":5,"available":0},"peers":{"total":3,"connected":1}}' | chk_mesh_deep
ok "B4 ...a connected peer is enough (must-not-flag)" '[ $? -eq 0 ]'
echo '{"management":{"connected":false},"signal":{"connected":true},"relays":{"total":5,"available":5},"peers":{"total":3,"connected":3}}' | chk_mesh_deep
ok "B5 management down is red even with relays" '[ $? -eq 1 ]'
printf '#!/bin/sh\ncase "$1" in relay.netbird.io) exit 1 ;; *) echo x ;; esac\n' > "$T/res"; chmod +x "$T/res"
CHK_DNS_MIN=3 chk_dns "$T/res" github.com relay.netbird.io api.netbird.io; ok "B6 DNS: one failing name (relay.netbird.io, the K10 case) is red" '[ $? -eq 1 ]'
CHK_DNS_MIN=2 chk_dns "$T/res" github.com relay.netbird.io api.netbird.io; ok "B7 ...and green when the threshold allows it (must-not-flag)" '[ $? -eq 0 ]'
chk_dns "$T/res"; ok "B8 DNS with no names is red (nothing inspected)" '[ $? -eq 1 ]'
( unset GA_HANDOVER_FM_CMD; chk_fm_sees ); ok "B9 fm not asked is SKIP (rc 3), never PASS" '[ $? -eq 3 ]'
GA_HANDOVER_FM_CMD=false chk_fm_sees; ok "B10 fm says no: red" '[ $? -eq 1 ]'
GA_HANDOVER_FM_CMD=true chk_fm_sees; ok "B11 fm says yes: green" '[ $? -eq 0 ]'
chk_switch_once "$T/empty" a b; ok "B12 an empty log is red (nothing inspected)" '[ $? -eq 1 ]'
printf 'x SWITCH seq=1 from=a to=b reason=r probes=p\nx SWITCH seq=2 from=a to=b reason=r probes=p\n' > "$T/two"
chk_switch_once "$T/two" a b; ok "B13 the same switch twice is red" '[ $? -eq 1 ]'
printf 'x SWITCH seq=1 from=a to=b reason=r probes=p\nx SWITCH seq=2 from=b to=a reason=r probes=p\n' > "$T/one"
chk_switch_once "$T/one" a b; ok "B14 one switch a->b with a b->a beside it is green (must-not-flag)" '[ $? -eq 0 ]'
printf '{"seq":1}\n{"seq":1}\n' > "$T/dup"; chk_seq_unique "$T/dup"; ok "B15 a repeated seq is red" '[ $? -eq 1 ]'
printf '{"seq":1}\n{"seq":2}\n' > "$T/nodup"; chk_seq_unique "$T/nodup"; ok "B16 distinct seq is green" '[ $? -eq 0 ]'

echo "--- C: the harness ---"
ho 'HO-S5'
ok "C1 a SKIP is reported as SKIP and not counted as a pass" 'grep -q "^  SKIP  HO-S5-helper" "$T/out" && [ "$(grep -c "^  PASS" "$T/out")" = "$(sed -n "s/.*: \([0-9]*\) passed.*/\1/p" "$T/out")" ] && grep -q "1 skipped" "$T/out"' "$(tail -3 "$T/out")"
ho 'NO-SUCH-SCENARIO'
ok "C2 a run that inspects nothing FAILS (exit non-zero)" '[ $RC -ne 0 ]' "rc=$RC"

echo "--- D: the reboot checks (KG-03, fixed by #1275) ---"
ho 'HO-S7'
ok "D1 on the live ladder HO-S7a-e all PASS" 'green HO-S7a && green HO-S7b && green HO-S7d && green HO-S7e && [ $RC -eq 0 ]' "$(grep 'HO-S7' "$T/out" | head -6)"
ho 'HO-S7' SIM_KEEP_VOLATILE=1
ok "D2 mutant: the park record only in /run (as before #1275): HO-S7b, d and e go RED, S7a stays green" 'red HO-S7b && red HO-S7d && red HO-S7e && green HO-S7a' "$(grep 'HO-S7' "$T/out" | head -6)"

echo "--- F: the device half, without a device ---"
DEVT="$ROOT/tests/ga_tests/uplink_handover_device/test.sh"
sh "$HERE/run.sh" plan gate > "$T/plan" 2>&1; _prc=$?
ok "F1 the gate plan prints, sums and names its limits" '[ $_prc -eq 0 ] && grep -q "^profile gate: [0-9]* scenarios, worst case [0-9]* min" "$T/plan"' "$(tail -2 "$T/plan")"
for _id in $(sed 1d "$HERE/scenarios.tsv" | cut -f1); do
    grep -q "want $_id\b" "$DEVT" || F "F2 scenario $_id of scenarios.tsv is implemented in the device suite" "no 'want $_id'"
done; P "F2 every scenario in scenarios.tsv has its branch in the device suite (or F2 failed above)"
sed 's/	FAILOVER+RETURN	/	NO_SUCH_LIMIT	/' "$HERE/scenarios.tsv" > "$T/bad.tsv"; GA_HANDOVER_TSV="$T/bad.tsv" sh "$HERE/run.sh" plan gate >/dev/null 2>&1
ok "F3 an unknown limit name in the table makes the plan FAIL (red proof)" '[ $? -ne 0 ]'
mkdir -p "$T/fb"; for _c in nmcli iptables systemctl systemd-run tc reboot; do printf '#!/bin/sh\necho "TOUCHED %s" >> "%s/touched"\nexit 9\n' "$_c" "$T" > "$T/fb/$_c"; chmod +x "$T/fb/$_c"; done
PATH="$T/fb:$PATH" sh "$DEVT" > "$T/dev1" 2>&1; _d1=$?
ok "F4 without GA_HANDOVER_RUN=1 the device suite SKIPs and touches nothing" '[ $_d1 -eq 0 ] && grep -q "SKIP.*HV-OPTIN" "$T/dev1" && [ ! -e "$T/touched" ]' "$(tail -3 "$T/dev1")"
PATH="$T/fb:$PATH" GA_HANDOVER_RUN=1 sh "$DEVT" > "$T/dev2" 2>&1; _d2=$?
ok "F5 opted in on a device that is not marked bench: REFUSED, FAIL, nothing touched (red proof of the guard on the real entry path)" '[ $_d2 -ne 0 ] && grep -q "FAIL.*HV-GUARD" "$T/dev2" && [ ! -e "$T/touched" ]' "$(tail -4 "$T/dev2")"
PATH="$T/fb:$PATH" GA_HANDOVER_DRYRUN=1 sh "$DEVT" > "$T/dev3" 2>&1; _d3=$?
ok "F6 the dry run prints the plan and touches nothing" '[ $_d3 -eq 0 ] && grep -q "^profile gate" "$T/dev3" && [ ! -e "$T/touched" ]' "$(tail -3 "$T/dev3")"

echo "--- E: the device fault injector ---"
if [ -f "$HERE/fault_selftest.sh" ]; then
    sh "$HERE/fault_selftest.sh" > "$T/fault.out" 2>&1; _frc=$?; cat "$T/fault.out"
    ok "E1 fault_selftest.sh passes" '[ $_frc -eq 0 ]'
else F "E1 fault_selftest.sh is missing" "the injector must be tested itself"; fi

echo ""
echo "--- uplink_handover selftest: ${pass} passed, ${fail} failed ---"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
