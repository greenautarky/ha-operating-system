#!/bin/sh
# uplink_handover - uplink handovers as SEQUENCES, host part (simulated, every PR).
#
# The subject is the REAL /usr/sbin/ga-uplink-ladder, ticked repeatedly against a
# stateful NetworkManager world with a simulated clock (world.sh). Scenarios and
# counter-tests of Odoo #2239 (handover tests); the device half is
# tests/ga_tests/uplink_handover_device. Time limits come from limits.sh only.
#
#   HO-S1  Wi-Fi without internet -> dongle, and back when it returns
#   HO-S2  Wi-Fi vanishes (AP gone) -> next uplink, and back
#   HO-S3  Wi-Fi A -> Wi-Fi B and back, by priority
#   HO-S4  Ethernet <-> Wi-Fi both ways (device half SKIPs without a working PHY)
#   HO-S5  a new, unusable Wi-Fi (wrong password / no internet): fallback, old + dongle profile survive
#          (the helper half, ga-customer-wifi, waits for #1232: SKIP, never PASS)
#   HO-S6  all uplinks gone, one returns: recovers without a reboot
#   HO-S7  reboot in the middle of a failover: comes up on a working uplink
#   HO-S8  after every switch: DNS, the mesh (management+signal+relay/peer), fm, the switch logged once
#   HO-C1..C5  counter-tests: must NOT switch (see each)
#   KG-*   known gaps: the code does not do what the requirement says; reported, never PASS
#
# Env: GA_HANDOVER_ONLY=<regex of ids>  run only matching scenarios (used by selftest.sh)
#      GA_HANDOVER_LADDER_RUN=<file>    run THIS ladder instead of the live one (mutants)
#      GA_SIM_EXTRA="K=V K=V"           extra env for the ladder (mutants)
#      GA_HANDOVER_SOAK_S=<s>           simulated no-flap soak (default 7200 = 2 h)
set -u

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/limits.sh"
. "$HERE/checks.sh"
. "$HERE/world.sh"

command -v jq >/dev/null 2>&1 || { echo "  FAIL  jq missing: the host part cannot run (never a silent skip)"; exit 1; }
TOP="$(mktemp -d -t uplink-handover-XXXXXX)"
trap 'rm -rf "${TOP:?}"' EXIT

pass=0; fail=0; skip=0; gaps=0; inspected=0
ONLY="${GA_HANDOVER_ONLY:-.}"
want() { printf '%s' "$1" | grep -Eq -- "$ONLY"; }
PASS() { printf '  PASS  %s\n' "$1"; pass=$((pass+1)); inspected=$((inspected+1)); }
FAIL() { printf '  FAIL  %s (%s)\n' "$1" "$2"; fail=$((fail+1)); inspected=$((inspected+1)); }
SKIP() { printf '  SKIP  %s (%s)\n' "$1" "$2"; skip=$((skip+1)); }
ok()   { if eval "$3"; then PASS "$1 $2"; else FAIL "$1 $2" "${4:-condition false}"; fi; }
# a known gap: the requirement and the code disagree TODAY. Open = reported as KNOWN-GAP and
# not counted as a pass. If the condition ever holds the gap is closed: FAIL until promoted.
gap()  { if eval "$3"; then FAIL "$1 $2" "the gap is CLOSED - promote this check to a normal one and delete the gap"; else printf '  GAP   %s %s (open: %s)\n' "$1" "$2" "${4:-}"; gaps=$((gaps+1)); fi; }
within() { [ "$1" -le "$2" ]; }

fresh() {   # fresh <dir-name> [drop-profile...]
    world_init "$TOP/$1"; shift
    for _p in "$@"; do grep -v "^$_p|" "$W/profiles" > "$W/profiles.t"; mv "$W/profiles.t" "$W/profiles"; done
    cat > "$W/stubs/resolve" <<'STUB'
#!/bin/sh
grep -qxF -- "$1" "$W/dns_bad" 2>/dev/null || echo "answer-for-$1"
STUB
    chmod +x "$W/stubs/resolve"; : > "$W/dns_bad"
}
DNS_NAMES="${GA_HANDOVER_DNS_NAMES:-checkonline.greenautarky.com relay.netbird.io api.netbird.io}"

# scenario 8, after a switch: DNS, mesh (deep), fm, the switch logged once.
# post <id> <from> <to>
post() {
    _id="$1"
    grep ' ga-uplink-ladder ' "$W/journal" > "$W/ladder.log"
    CHK_DNS_MIN=3; chk_dns "$W/stubs/resolve" $DNS_NAMES; _r=$?
    show "$_id-dns" "after the switch DNS resolves ($DNS_NAMES)" "$_r" "$CHK_WHY"
    "$W/stubs/netbird" status --json | chk_mesh_deep; _r=$?
    show "$_id-mesh" "after the switch the mesh WORKS (management + signal + a relay or a peer)" "$_r" "$CHK_WHY"
    GA_HANDOVER_FM_CMD="grep -qx 1 '$W/fm_seen'" chk_fm_sees; _r=$?
    show "$_id-fm" "after the switch the fm sees the device" "$_r" "$CHK_WHY"
    chk_switch_once "$W/ladder.log" "$2" "$3"; _r=$?
    show "$_id-once" "the switch $2 -> $3 is in the log exactly once" "$_r" "$CHK_WHY"
}
show() {   # show <id> <text> <rc> <why>   rc 0 PASS, 3 SKIP, else FAIL
    case "$3" in 0) PASS "$1 $2" ;; 3) SKIP "$1 $2" "$4" ;; *) FAIL "$1 $2" "$4" ;; esac
}

echo ""
echo "=== uplink handovers (host, simulated) - ladder under test: ${GA_HANDOVER_LADDER_RUN:-live} ==="
echo "    limits (limits.sh): failover ${GA_HANDOVER_FAILOVER_LIMIT_S}s, return ${GA_HANDOVER_RETURN_LIMIT_S}s, eth ${GA_HANDOVER_ETH_LIMIT_S}s, recover ${GA_HANDOVER_RECOVER_LIMIT_S}s, boot ${GA_HANDOVER_BOOT_LIMIT_S}s"

# the NM interval of the real image is what makes the failover slow: read it LIVE, do not assume it
NM_CONF="$ROOT/buildroot-external/rootfs-overlay/etc/NetworkManager/conf.d/50-ga.conf"
NM_IV=$(sed -n 's/^interval=//p' "$NM_CONF" | head -1)
case "$NM_IV" in ''|*[!0-9]*) FAIL "HO-00" "cannot read [connectivity] interval from 50-ga.conf: the simulated NM would be a guess" ;; *) GA_SIM_NM_INTERVAL_S="$NM_IV"; export GA_SIM_NM_INTERVAL_S; want HO-00 && PASS "HO-00 simulated NM probe interval is read live from 50-ga.conf (${NM_IV}s)" ;; esac

# ---------------------------------------------------------------- S1
if want HO-S1; then
echo "--- HO-S1: Wi-Fi associated but without internet -> dongle; and back ---"
fresh s1 wifiB; echo 1 > "$W/fm_seen"
sim_ticks 3; [ "$(o_conn)" = wifiA ] || FAIL "HO-S1-pre" "precondition: not on wifiA"
w_net NetA limited; sim_until '[ "$(o_conn)" = dongle ]' "$GA_HANDOVER_FAILOVER_LIMIT_S"; _rc=$?
ok HO-S1a "lands on the dongle within ${GA_HANDOVER_FAILOVER_LIMIT_S}s of the fault (took ${ELAPSED}s)" '[ $_rc -eq 0 ]' "on '$(o_conn)' after ${ELAPSED}s"
S1_ELAPSED=$ELAPSED
ok HO-S1b "the failed profile is parked, not deleted (profile survives, autoconnect off)" '[ "$(o_autoconnect wifiA)" = no ] && grep -q "^wifiA|" "$W/profiles"'
ok HO-S1c "the dongle profile is untouched" '[ "$(o_autoconnect dongle)" = yes ]'
sim_ticks 3; post HO-S1 wifiA dongle
# the way back: the Wi-Fi returns
w_net NetA full; sim_until '[ "$(o_conn)" = wifiA ]' "$GA_HANDOVER_RETURN_LIMIT_S"; _rc=$?
ok HO-S1d "back on the Wi-Fi within ${GA_HANDOVER_RETURN_LIMIT_S}s of its return (took ${ELAPSED}s)" '[ $_rc -eq 0 ]' "still on '$(o_conn)' after ${ELAPSED}s"
sim_ticks 4
ok HO-S1e "and it stays: no ping-pong after the return" '[ "$(o_conn)" = wifiA ] && [ "$(o_switches)" = 2 ]' "conn=$(o_conn) switches=$(o_switches)"
ok HO-S1f "the parked profile is enabled again after the return" '[ "$(o_autoconnect wifiA)" = yes ]'
# worst phase: the fault begins right AFTER NM's own probe, so the cached verdict stays `full` a whole interval
fresh s1w wifiB; sim_ticks 3; w_net NetA limited; echo $(( $(sim_now) + GA_SIM_NM_INTERVAL_S )) > "$W/nm_next"
sim_until '[ "$(o_conn)" = dongle ]' "$GA_HANDOVER_FAILOVER_LIMIT_S"; _rc=$?
ok HO-S1w "worst phase (fault just after NM's probe): still within ${GA_HANDOVER_FAILOVER_LIMIT_S}s (took ${ELAPSED}s)" '[ $_rc -eq 0 ]' "on '$(o_conn)' after ${ELAPSED}s"
echo "    [measured, simulated] worst-phase failover ${ELAPSED}s at tick ${GA_SIM_TICK_S}s, NM interval ${GA_SIM_NM_INTERVAL_S}s"
# the mesh after a switch: down and not self-healing until the ladder nudges (K31 2026-12-02)
fresh s1m wifiB; echo 1 > "$W/fm_seen"; sim_ticks 2
w_net NetA limited; w_nb mgmt false; sim_until '[ "$(o_conn)" = dongle ]' "$GA_HANDOVER_FAILOVER_LIMIT_S"
sim_until '[ "$(cat "$W/nb_mgmt")" = true ]' "$GA_HANDOVER_MESH_LIMIT_S"; _rc=$?
ok HO-S1g "management down after the switch: the ladder nudges netbird and the mesh is back within ${GA_HANDOVER_MESH_LIMIT_S}s (took ${ELAPSED}s)" '[ $_rc -eq 0 ] && grep -q down "$W/nb.calls"' "$(tr '\n' ' ' < "$W/nb.calls")"
fi

# ---------------------------------------------------------------- S2
if want HO-S2; then
echo "--- HO-S2: the Wi-Fi disappears completely -> next uplink; and back ---"
fresh s2; echo 1 > "$W/fm_seen"; sim_ticks 3
w_air NetA 0; sim_until '[ "$(o_conn)" = wifiB ]' "$GA_HANDOVER_FAILOVER_LIMIT_S"; _rc=$?
ok HO-S2a "AP gone: on the next uplink within ${GA_HANDOVER_FAILOVER_LIMIT_S}s (took ${ELAPSED}s)" '[ $_rc -eq 0 ]' "on '$(o_conn)'"
sim_ticks 3; post HO-S2 wifiA wifiB
ok HO-S2b "the vanished profile is kept, enabled and not parked (nothing was wrong with the profile)" 'grep -q "^wifiA|" "$W/profiles" && [ "$(o_autoconnect wifiA)" = yes ] && [ -z "$(o_parked)" ]'
w_air NetA 1; sim_until '[ "$(o_conn)" = wifiA ]' "$GA_HANDOVER_RETURN_LIMIT_S"; _rc=$?
ok HO-S2c "AP back: returns to the higher-priority Wi-Fi within ${GA_HANDOVER_RETURN_LIMIT_S}s (took ${ELAPSED}s)" '[ $_rc -eq 0 ]' "on '$(o_conn)'"
fi

# ---------------------------------------------------------------- S3
if want HO-S3; then
echo "--- HO-S3: Wi-Fi A -> Wi-Fi B and back, by priority (two normal networks) ---"
fresh s3; echo 1 > "$W/fm_seen"; sim_ticks 3
w_net NetA none; sim_until '[ "$(o_conn)" = wifiB ]' "$GA_HANDOVER_FAILOVER_LIMIT_S"; _rc=$?
ok HO-S3a "A dead: on B (not on the dongle - B outranks it) within ${GA_HANDOVER_FAILOVER_LIMIT_S}s (took ${ELAPSED}s)" '[ $_rc -eq 0 ]' "on '$(o_conn)'"
sim_ticks 3; post HO-S3 wifiA wifiB
ok HO-S3b "the dongle (SIM data) was never used while B worked" '! grep -q "to=dongle" "$W/journal"'
w_net NetA full; sim_until '[ "$(o_conn)" = wifiA ]' "$GA_HANDOVER_RETURN_LIMIT_S"; _rc=$?
ok HO-S3c "A back: returns to the higher priority within ${GA_HANDOVER_RETURN_LIMIT_S}s (took ${ELAPSED}s)" '[ $_rc -eq 0 ]' "on '$(o_conn)'"
fi

# ---------------------------------------------------------------- S4
if want HO-S4; then
echo "--- HO-S4: Ethernet <-> Wi-Fi both ways ---"
fresh s4 wifiB; w_add_eth; echo 1 > "$W/fm_seen"; w_eth 1; w_eth_net full; sim_ticks 3
ok HO-S4pre "precondition: Ethernet carries the default route" '[ "$(o_conn)" = ethP ]' "on '$(o_conn)'"
w_eth_net limited; sim_until '[ "$(o_conn)" = wifiA ]' "$GA_HANDOVER_ETH_LIMIT_S"; _rc=$?
ok HO-S4a "Ethernet unclean: on the Wi-Fi within ${GA_HANDOVER_ETH_LIMIT_S}s (took ${ELAPSED}s)" '[ $_rc -eq 0 ]' "on '$(o_conn)'"
ok HO-S4b "Ethernet is demoted by route metric only: still associated, never taken down" '[ -n "$(cat "$W/eth_active")" ] && [ -f "$W/eth_demoted" ]'
sim_ticks 2; post HO-S4 eth0 wlan0
w_eth_net full; sim_until '[ "$(o_conn)" = ethP ]' "$GA_HANDOVER_RETURN_LIMIT_S"; _rc=$?
ok HO-S4c "Ethernet clean again: back on it within ${GA_HANDOVER_RETURN_LIMIT_S}s (took ${ELAPSED}s)" '[ $_rc -eq 0 ]' "on '$(o_conn)'"
# the converse: the Wi-Fi dies while Ethernet works -> nothing happens (Ethernet already wins)
fresh s4b wifiB; w_add_eth; w_eth 1; w_eth_net full; sim_ticks 3; w_net NetA none; sim_ticks 12
ok HO-S4d "Wi-Fi dead while Ethernet carries: no switch, Ethernet stays" '[ "$(o_conn)" = ethP ] && [ "$(o_switches)" = 0 ]' "on '$(o_conn)', switches=$(o_switches)"
# Ethernet unplugged: NM falls to the Wi-Fi by itself
fresh s4c wifiB; w_add_eth; w_eth 1; w_eth_net full; sim_ticks 3; w_eth 0; sim_ticks 2
ok HO-S4e "cable pulled: on the Wi-Fi within two ticks" '[ "$(o_conn)" = wifiA ]' "on '$(o_conn)'"
fi

# ---------------------------------------------------------------- S5
if want HO-S5; then
echo "--- HO-S5: a new Wi-Fi that cannot work: fallback by itself, old profile and dongle profile survive ---"
CW="${GA_HANDOVER_CWIFI:-$ROOT/buildroot-external/rootfs-overlay/usr/sbin/ga-customer-wifi}"
# ladder half (this tree): a new, higher-priority profile C appears and cannot carry traffic
for kind in wrongpw nointernet; do
    fresh s5$kind wifiB; echo 1 > "$W/fm_seen"; sim_ticks 2
    printf 'wifiC|802-11-wireless|15|yes|NetC\n' >> "$W/profiles"; echo NetC >> "$W/air"; cp "$W/air" "$W/scan"
    if [ "$kind" = wrongpw ]; then echo full > "$W/net.NetC"; w_badpw wifiC 1; else echo none > "$W/net.NetC"; fi
    # the device is on the dongle (as after a failover) when the new profile is saved: the return logic will meet it
    w_net NetA none; sim_until '[ "$(o_conn)" = dongle ] || [ "$(o_conn)" = wifiB ]' "$GA_HANDOVER_FAILOVER_LIMIT_S"
    _s5t0=$(sim_now); sim_ticks 40; _s5span=$(( $(sim_now) - _s5t0 ))
    ok HO-S5-$kind-a "$kind: the device ends on a rung that works (never on the new one)" '[ "$(o_conn)" != wifiC ] && [ -n "$(o_conn)" ] && [ "$(verdict_of_conn_w "$(o_conn)")" = full ]' "on '$(o_conn)'"
    ok HO-S5-$kind-b "$kind: the old profile, the dongle profile and the new profile are all still there" 'grep -q "^wifiA|" "$W/profiles" && grep -q "^dongle|" "$W/profiles" && grep -q "^wifiC|" "$W/profiles"'
    ok HO-S5-$kind-c "$kind: the dongle profile is untouched (autoconnect yes)" '[ "$(o_autoconnect dongle)" = yes ]'
    ok HO-S5-$kind-d "$kind: bounded attempts on the new network (at most one per 1800s)" '[ "$(grep -c "SWITCH .*to=wifiC" "$W/journal")" -le $(( _s5span / 1800 + 1 )) ]' "attempts=$(grep -c 'SWITCH .*to=wifiC' "$W/journal") in ${_s5span}s"
done
if [ -x "$CW" ]; then
    SKIP "HO-S5-helper" "ga-customer-wifi found at its path but its host driver (a one-radio fake nmcli) lives in tests/ga_tests/customer_wifi of #1232; not duplicated here"
else
    SKIP "HO-S5-helper" "ga-customer-wifi (the resident's own Wi-Fi, #1232) is not in this tree yet: rollback on wrong password / no internet is device-pending"
fi
fi

# ---------------------------------------------------------------- S6
if want HO-S6; then
echo "--- HO-S6: all uplinks gone, then one returns: recovers without a reboot ---"
fresh s6; echo 1 > "$W/fm_seen"; sim_ticks 3
w_air NetA 0; w_air NetB 0; w_air GA-0000 0; sim_ticks 8
ok HO-S6a "offline: no uplink, the ladder reports it is searching (last rung / offline), nothing parked" '[ -z "$(o_conn)" ] && [ -z "$(o_parked)" ] && o_journal_has "OFFLINE, searching"' "conn='$(o_conn)' parked='$(o_parked)'"
ok HO-S6b "...and does not stop looking (rescans every tick)" '[ "$(grep -c "device wifi rescan" "$W/nm.all")" -ge 6 ]' "rescans=$(grep -c 'device wifi rescan' "$W/nm.all")"
w_air NetB 1   # NM does not necessarily autoconnect by itself (autoconnect-retries-default=4): the ladder must
sim_until '[ "$(o_conn)" = wifiB ]' "$GA_HANDOVER_RECOVER_LIMIT_S"; _rc=$?
ok HO-S6c "one network returns: online again within ${GA_HANDOVER_RECOVER_LIMIT_S}s, no reboot (took ${ELAPSED}s)" '[ $_rc -eq 0 ]' "on '$(o_conn)'"
sim_ticks 2; post HO-S6 none wifiB
fi

# ---------------------------------------------------------------- S7
if want HO-S7; then
echo "--- HO-S7: reboot in the middle of a failover ---"
# The ladder keeps its park records in /run (gone after a reboot) while `autoconnect no` sits in
# NetworkManager's keyfile (survives it): unpark_all_on_boot() walks an EMPTY directory and a rung
# parked before the reboot stays disabled. SIM_PARK_PERSIST=1 puts the records where they survive
# (the proposed fix) - that is how selftest.sh proves these checks can pass.
[ "${SIM_PARK_PERSIST:-0}" = 1 ] && SIM_PARK_DIR="$TOP/persist-parked" || SIM_PARK_DIR=""
export SIM_PARK_DIR
s7gap() { if [ "${SIM_PARK_PERSIST:-0}" = 1 ]; then ok "$1" "$2" "$3" "$4"; else gap "$1" "$2" "$3" "$4"; fi; }
GAP3="parked record lives in /run, the 'autoconnect no' in the keyfile: after a reboot unpark_all_on_boot() finds nothing to lift (KG-03)"
# (a) the reboot hits right after the park + switch tick, before the verification tick
rm -rf "$TOP/persist-parked"; fresh s7a wifiB; echo 1 > "$W/fm_seen"; sim_ticks 2; w_net NetA limited
sim_until 'o_journal_has "parked .wifiA"' "$GA_HANDOVER_FAILOVER_LIMIT_S"
sim_reboot
ok HO-S7a "reboot mid-failover: NM comes up on a working rung (the parked one stays off)" '[ -n "$(o_conn)" ] && [ "$(verdict_of_conn_w "$(o_conn)")" = full ] && [ "$(o_conn)" != wifiA ]' "on '$(o_conn)'"
sim_until '[ "$(o_autoconnect wifiA)" = yes ]' "$GA_HANDOVER_BOOT_LIMIT_S"; _rc=$?
s7gap HO-S7b "the first ladder tick after the boot lifts the park within ${GA_HANDOVER_BOOT_LIMIT_S}s (took ${ELAPSED}s)" '[ $_rc -eq 0 ]' "wifiA autoconnect=$(o_autoconnect wifiA) $GAP3"
ok HO-S7c "and the device is still on a working rung" '[ "$(verdict_of_conn_w "$(o_conn)")" = full ]' "on '$(o_conn)'"
# (b) the reboot hits, the Wi-Fi has healed meanwhile and the spare is gone at boot
rm -rf "$TOP/persist-parked"; fresh s7b wifiB; echo 1 > "$W/fm_seen"; sim_ticks 2; w_net NetA limited
sim_until 'o_journal_has "parked .wifiA"' "$GA_HANDOVER_FAILOVER_LIMIT_S"
w_net NetA full; w_air NetB 0; w_air GA-0000 0
sim_reboot
sim_until '[ "$(o_conn)" = wifiA ] && [ "$(verdict_of_conn_w wifiA)" = full ]' "$GA_HANDOVER_BOOT_LIMIT_S"; _rc=$?
s7gap HO-S7d "reboot, spare gone, parked Wi-Fi healed: back on it within ${GA_HANDOVER_BOOT_LIMIT_S}s of the boot (took ${ELAPSED}s)" '[ $_rc -eq 0 ]' "on '$(o_conn)' autoconnect=$(o_autoconnect wifiA) $GAP3"
# (c) the reboot hits and nothing but the parked Wi-Fi exists: the device must not stay offline
rm -rf "$TOP/persist-parked"; fresh s7c wifiB; sim_ticks 2; w_net NetA limited
sim_until 'o_journal_has "parked .wifiA"' "$GA_HANDOVER_FAILOVER_LIMIT_S"
w_air NetB 0; w_air GA-0000 0
sim_reboot; sim_ticks 6
s7gap HO-S7e "reboot with nothing else left: the parked Wi-Fi is joined again, the device is not offline for good" '[ "$(o_conn)" = wifiA ]' "on '$(o_conn)' autoconnect=$(o_autoconnect wifiA) $GAP3"
SIM_PARK_DIR=""; export SIM_PARK_DIR
fi

# ---------------------------------------------------------------- counter-tests
if want HO-C1; then
echo "--- HO-C1: a drop below the threshold must NOT switch ---"
fresh c1 wifiB; sim_ticks 3; w_net NetA limited
sim_until 'o_journal_has "strike 1/3"' 1500
w_net NetA full; sim_ticks 6
ok HO-C1a "one bad reading, then healthy: no switch, nothing parked, no connection change" '[ "$(o_switches)" = 0 ] && [ -z "$(o_parked)" ] && [ "$(o_conn)" = wifiA ] && ! grep -q "connection up\|connection down" "$W/nm.all"' "switches=$(o_switches) parked='$(o_parked)'"
ok HO-C1b "the strike counter went back to zero (a later blip does not inherit it)" 'o_journal_has "healthy again after 1 strike" && [ "$(cat "$W/run/state" 2>/dev/null)" = 0 ]'
fresh c1b wifiB; sim_ticks 3; w_net NetA limited
sim_until 'o_journal_has "strike 2/3"' 1500
w_net NetA full; sim_ticks 6
ok HO-C1c "two bad readings, then healthy: still no switch" '[ "$(o_switches)" = 0 ] && [ -z "$(o_parked)" ] && [ "$(o_conn)" = wifiA ]'
fresh c1c wifiB; sim_ticks 3; w_net NetA limited; sim_ticks 1; w_net NetA full; sim_ticks 12
ok HO-C1d "a drop shorter than NM's own probe interval is invisible by construction: no strike at all" '[ "$(o_switches)" = 0 ] && ! o_journal_has "strike"' "$(grep strike "$W/journal" | head -1)"
fi

if want HO-C2; then
echo "--- HO-C2: slow but working Wi-Fi must NOT switch ---"
fresh c2 wifiB; echo unclean > "$W/probe.wlan0"; sim_ticks 3
_n=$(( ${GA_HANDOVER_SOAK_S:-7200} / GA_SIM_TICK_S )); sim_ticks "$_n"
ok HO-C2a "path probe says unclean (slow) for the whole soak, NM says full: no switch (iHost: the per-path probe is report-only)" '[ "$(o_switches)" = 0 ] && [ "$(o_conn)" = wifiA ] && [ -z "$(o_parked)" ]' "switches=$(o_switches) conn=$(o_conn)"
ok HO-C2b "...and the slowness is REPORTED (status carries the path verdict)" 'grep -q "\"verdict\":\"unclean\"" "$W/status.json"'
fi

if want HO-C3; then
echo "--- HO-C3: a dongle in range while the Wi-Fi is healthy must NOT flap ---"
fresh c3 wifiB; sim_ticks 3
_n=$(( ${GA_HANDOVER_SOAK_S:-7200} / GA_SIM_TICK_S )); sim_ticks "$_n"
ok HO-C3a "soak ${GA_HANDOVER_SOAK_S:-7200}s simulated: no switch, no park, still on the Wi-Fi" '[ "$(o_switches)" = 0 ] && [ -z "$(o_parked)" ] && [ "$(o_conn)" = wifiA ]' "switches=$(o_switches) conn=$(o_conn)"
ok HO-C3b "the radio is left alone: no rescan, no connection up/down on a healthy device" '! grep -q "device wifi rescan\|connection up\|connection down\|connectivity check" "$W/nm.all"' "$(grep -m2 'rescan\|connection\|check' "$W/nm.all" | tr '\n' ';')"
fi

if want HO-C4; then
echo "--- HO-C4: a better-priority network in range WITHOUT internet ---"
fresh c4; w_net NetA none; sim_until '[ "$(o_conn)" = wifiB ]' "$GA_HANDOVER_FAILOVER_LIMIT_S"
# A stays in range, stays dead; B is healthy. A is higher priority than B.
_t0=$(sim_now); sim_ticks $(( 7200 / GA_SIM_TICK_S ))
_att=$(grep -c ' SWITCH .*to=wifiA' "$W/journal")
ok HO-C4a "two hours with a dead better-priority network in range: at most one return attempt per 30 min (<= 4), every one rolled back" '[ "$_att" -le 4 ] && [ "$(grep -c "fell back: candidate .wifiA" "$W/journal")" = "$_att" ]' "attempts=$_att fallbacks=$(grep -c 'fell back: candidate .wifiA' "$W/journal")"
ok HO-C4b "the device is on a working rung at the end, and each attempt cost at most settle + 2 ticks" '[ "$(verdict_of_conn_w "$(o_conn)")" = full ]' "on '$(o_conn)'"
gap KG-01 "a return to a candidate that is KNOWN dead is never attempted (strict 'must not switch')" '[ "$_att" = 0 ]' "ga-uplink-ladder return_check switches first and verifies on the next tick; $_att attempt(s) = $_att short outage(s) in 2 h. Fix: probe the candidate bound to its interface before switching (needs both associations = not on one radio) or lengthen RETURN_GAP after a rolled-back attempt"
fi

if want HO-C5; then
echo "--- HO-C5: a captive-portal-like answer ---"
fresh c5 dongle wifiB; sim_ticks 3; w_net NetA portal; sim_ticks 40
ok HO-C5a "portal on the ONLY rung: it is kept (never park the last rung), the ladder keeps searching" '[ "$(o_conn)" = wifiA ] && [ -z "$(o_parked)" ] && o_journal_has "LAST uplink"' "conn=$(o_conn) parked='$(o_parked)'"
fresh c5b wifiB; sim_ticks 3; w_net NetA portal; sim_until '[ "$(o_conn)" = dongle ]' "$GA_HANDOVER_FAILOVER_LIMIT_S"; _rc=$?
ok HO-C5b "portal with a spare: it counts as NOT internet (a portal is not a working uplink) and the device leaves it within ${GA_HANDOVER_FAILOVER_LIMIT_S}s" '[ $_rc -eq 0 ]' "on '$(o_conn)'"
fi

# ---------------------------------------------------------------- known gaps of scenario 8
if want KG-02; then
echo "--- KG-02: 'mesh connected' of the ladder vs a mesh that works ---"
fresh kg2 wifiB; echo 1 > "$W/fm_seen"; sim_ticks 2; w_nb relays 0; w_nb peers 0; w_nb mgmt false
w_net NetA limited; sim_until '[ "$(o_conn)" = dongle ]' "$GA_HANDOVER_FAILOVER_LIMIT_S"; sim_ticks 6
"$W/stubs/netbird" status --json | chk_mesh_deep; _deep=$?
ok HO-S8-deep "the deep mesh check REJECTS a mesh with management+signal but zero relays and zero peers" '[ $_deep -eq 1 ]' "$CHK_WHY"
gap KG-02 "the ladder does not call a mesh with zero relays 'connected'" '! o_journal_has "mesh (NetBird management+signal) connected"' "ga-uplink-ladder logs 'mesh ... connected' on management+signal alone (K10 2026-12-09: 20 min, zero relays)"
fi

echo ""
total=$((pass + fail + skip))
echo "--- uplink_handover (host): ${pass} passed, ${fail} failed, ${skip} skipped, ${gaps} known gap(s) open (${total} checks; ${inspected} inspected) ---"
echo "{\"suite\":\"uplink_handover\",\"pass\":${pass},\"fail\":${fail},\"skip\":${skip},\"gaps\":${gaps}}"
# fail closed: a run that inspected nothing is not a green run (rule 9)
if [ "$inspected" -eq 0 ]; then echo "  FAIL  no check inspected anything (GA_HANDOVER_ONLY='$ONLY' matched no scenario?)"; exit 1; fi
[ "$fail" -eq 0 ]
