#!/bin/sh
# uplink_handover_device - uplink handovers ON a bench device (Odoo #2239). OPT-IN.
#
# The host part (tests/ga_tests/uplink_handover) proves the ladder's decisions against a
# simulated NetworkManager. This is the real thing: real NM, real radio, real dongle. It
# CUTS THE DEVICE OFF ITS OWN NETWORK, so:
#   * it does nothing unless GA_HANDOVER_RUN=1,
#   * it refuses (rc 2) on a device that is not marked bench=1 in /mnt/data/ga-bench-device or
#     whose fleet env is not explicitly `staging` (fault.sh guard),
#   * every fault is armed through fault.sh: record + dead-man timer first, fault second; the
#     timer reverts it without this process, without SSH, across a reboot,
#   * it detaches itself (systemd-run) so a lost SSH session does not stop the run, and writes its
#     results ON the device: /mnt/data/ga-handover/results/<run>/ (read them afterwards with
#     tests/ga_tests/uplink_handover/run.sh collect).
#
# Profiles:  GA_HANDOVER_PROFILE=gate|weekly (default gate)   - which scenarios (scenarios.tsv)
#            GA_HANDOVER_ONLY=<regex of scenario ids>
#            GA_HANDOVER_DRYRUN=1             print the plan, change nothing
# Env of the bench: GA_HANDOVER_PROFILE_A (default: the active Wi-Fi), GA_HANDOVER_PROFILE_B (optional),
#            GA_HANDOVER_PROFILE_DONGLE (default openstick-auto), GA_HANDOVER_DNS_NAMES, GA_HANDOVER_FM_CMD.
# Time limits: tests/ga_tests/uplink_handover/limits.sh (ONE place, Thomas decides).
set -u
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"
HO="$SCRIPT_DIR/../uplink_handover"
. "$HO/limits.sh"; . "$HO/checks.sh"
FAULT="${GA_HANDOVER_FAULT:-$HO/fault.sh}"
STATE_DIR="${GA_FAULT_STATE:-/mnt/data/ga-handover}"
PROFILE="${GA_HANDOVER_PROFILE:-gate}"; ONLY="${GA_HANDOVER_ONLY:-.}"
PA="${GA_HANDOVER_PROFILE_A:-}"; PB="${GA_HANDOVER_PROFILE_B:-}"; PD="${GA_HANDOVER_PROFILE_DONGLE:-openstick-auto}"
DNS_NAMES="${GA_HANDOVER_DNS_NAMES:-checkonline.greenautarky.com relay.netbird.io api.netbird.io}"
NB="${GA_HANDOVER_NETBIRD:-netbird}"; NB_SOCK="unix:///var/run/netbird.sock"
POLL_S="${GA_HANDOVER_POLL_S:-10}"

suite_start "Uplink handovers on a bench device (Odoo #2239)"

want() { printf "%s" "$1" | grep -Eq -- "$ONLY" && { [ "$PROFILE" = weekly ] || grep -q "^$1	gate	" "$HO/scenarios.tsv"; }; }
conn_now() { _d=$(ip -4 route show default 2>/dev/null | head -1 | sed -n 's/.* dev \([^ ]*\).*/\1/p'); [ -n "$_d" ] && nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null | awk -F: -v d="$_d" '$2==d {print $1; exit}'; }
ladder_log() { journalctl -t ga-uplink-ladder --since "@$1" -o cat --no-pager 2>/dev/null; }   # by TAG, never -u (drops lines, K10 2026-12-09)
wait_conn() {   # wait_conn <profile> <limit_s>  -> 0 on arrival; ELAPSED set
    _t0=$(date +%s); ELAPSED=0
    while :; do
        [ "$(conn_now)" = "$1" ] && { ELAPSED=$(( $(date +%s) - _t0 )); return 0; }
        ELAPSED=$(( $(date +%s) - _t0 )); [ "$ELAPSED" -ge "$2" ] && return 1
        sleep "$POLL_S"
    done
}
wait_mesh() {   # the mesh really works (management + signal + relay/peer) within the limit
    _t0=$(date +%s)
    while :; do
        $NB --daemon-addr "$NB_SOCK" status --json 2>/dev/null | chk_mesh_deep && return 0
        [ $(( $(date +%s) - _t0 )) -ge "$GA_HANDOVER_MESH_LIMIT_S" ] && return 1
        sleep "$POLL_S"
    done
}
resolve() { nslookup "$1" 2>/dev/null | sed -n '/^Name:/,$p' | grep -m1 '^Address' ; }
# scenario 8, after a switch from $2 to $3 that began at epoch $4
post_switch() {
    _id="$1"
    wait_mesh; _r=$?; show_verdict "$_id-mesh" "after the switch the mesh WORKS (management + signal + relay/peer)" "$_r" "$CHK_WHY"
    CHK_DNS_MIN=$(echo $DNS_NAMES | wc -w); chk_dns resolve $DNS_NAMES; show_verdict "$_id-dns" "after the switch DNS resolves ($DNS_NAMES)" "$?" "$CHK_WHY"
    chk_fm_sees; _r=$?
    case "$_r" in 3) skip_test "$_id-fm" "the fm sees the device after the switch" "$CHK_WHY" ;; *) show_verdict "$_id-fm" "the fm sees the device after the switch" "$_r" "$CHK_WHY" ;; esac
    ladder_log "$4" | grep ' SWITCH ' > "$RES/$_id.switchlog" 2>/dev/null; sed -n 's/^.*\(SWITCH seq=[0-9]* from=\)/\1/p' "$RES/$_id.switchlog" > "$RES/$_id.sw"
    chk_switch_once "$RES/$_id.sw" "$2" "$3"; show_verdict "$_id-once" "the switch $2 -> $3 is in the log exactly once" "$?" "$CHK_WHY"
}
arm() { sh "$FAULT" arm "$@" >> "$RES/faults.log" 2>&1; }
disarm() { sh "$FAULT" revert all >> "$RES/faults.log" 2>&1; }
no_faults_left() { sh "$FAULT" status 2>&1 | grep -q '^no fault armed'; }
precond() { skip_test "$1" "$2" "precondition not met: $3"; }

# A fault that does not bite is not a "no failover": on 2026-12-09 two K10 runs of 11 and 28 minutes
# blocked nothing NetworkManager could see (no connectivity transition, no path-probe change) and read
# as a ladder that never switches. After a block-egress the per-path probe must leave `clean` within 120 s,
# else the scenario is INVALID (a FAIL of the precondition), not evidence about the ladder.
fault_bites() {
    _w=0
    while [ "$_w" -lt 120 ]; do
        _v=$(/usr/libexec/ga-uplink-path-probe "$1" 2>/dev/null | head -1 | sed -n 's/.*"verdict":"\([a-z_]*\)".*/\1/p')
        [ -n "$_v" ] && [ "$_v" != clean ] && return 0
        sleep "$POLL_S"; _w=$((_w + POLL_S))
    done
    return 1
}
# the generic "fault the active rung, expect <rung>, revert, expect the way back"
fail_and_return() {   # id kind first-profile expected-profile limit-var
    _id="$1"; _t0=$(date +%s); arm "$2" "$3" || { show_verdict "$_id-arm" "the fault could be armed" 1 "see $RES/faults.log"; return; }
    if [ "$2" = block-egress ]; then
        fault_bites "$3" || { show_verdict "$_id-bites" "the fault took effect (path probe of $3 left 'clean' within 120 s)" 1 "INVALID run: the fault did not bite, this says nothing about the ladder"; disarm; return; }
    fi
    wait_conn "$4" "$GA_HANDOVER_FAILOVER_LIMIT_S"; show_verdict "$_id-fo" "on '$4' within ${GA_HANDOVER_FAILOVER_LIMIT_S}s of the fault (took ${ELAPSED}s)" "$?" "on '$(conn_now)'"
    echo "{\"scenario\":\"$_id\",\"failover_s\":$ELAPSED}" >> "$RES/timing.jsonl"
    post_switch "$_id" "$PA" "$4" "$_t0"
    disarm; _t1=$(date +%s)
    wait_conn "$PA" "$GA_HANDOVER_RETURN_LIMIT_S"; show_verdict "$_id-back" "back on '$PA' within ${GA_HANDOVER_RETURN_LIMIT_S}s of the revert (took ${ELAPSED}s)" "$?" "on '$(conn_now)'"
    echo "{\"scenario\":\"$_id\",\"return_s\":$ELAPSED}" >> "$RES/timing.jsonl"
    run_test "$_id-clean" "clean-up: no fault left armed" "no_faults_left"
}

# ---- opt-in, guard, detach ----------------------------------------------------------
if [ "${GA_HANDOVER_DRYRUN:-0}" = 1 ]; then
    sh "$HO/run.sh" plan "$PROFILE"; skip_test "HV-DRY" "dry run" "plan printed, nothing changed"; suite_end; exit 0
fi
if [ "${GA_HANDOVER_RUN:-0}" != 1 ]; then
    skip_test "HV-OPTIN" "uplink handovers on a bench device" "opt-in: set GA_HANDOVER_RUN=1 on a device marked bench=1 (it cuts the device off its own network); never a default run"
    suite_end; exit 0
fi
sh "$FAULT" guard; _g=$?
[ "$_g" -eq 0 ] || { show_verdict "HV-GUARD" "this device may be used as a handover bench" 1 "refused (rc $_g): see the message above"; suite_end; exit 1; }
if [ "${GA_HANDOVER_DETACHED:-0}" != 1 ]; then
    RUN="run-$(date -u +%Y%m%dT%H%M%SZ)"; mkdir -p "$STATE_DIR/results/$RUN" "$STATE_DIR/bin" || exit 1
    cp -r "$HO" "$STATE_DIR/bin/uplink_handover"; cp "$0" "$STATE_DIR/bin/device-test.sh"; cp "$SCRIPT_DIR/../lib/test_helpers.sh" "$STATE_DIR/bin/test_helpers.sh"
    echo "$RUN" > "$STATE_DIR/results/latest"
    if command -v systemd-run >/dev/null 2>&1 && systemd-run --unit="ga-handover-$RUN" --collect \
        -E GA_HANDOVER_DETACHED=1 -E GA_HANDOVER_RUN=1 -E GA_HANDOVER_RESULTS="$STATE_DIR/results/$RUN" -E GA_HANDOVER_PROFILE="$PROFILE" -E GA_HANDOVER_ONLY="$ONLY" \
        -E GA_HANDOVER_FAULT="$STATE_DIR/bin/uplink_handover/fault.sh" -E GA_HANDOVER_HELPERS="$STATE_DIR/bin" \
        -E GA_HANDOVER_PROFILE_A="$PA" -E GA_HANDOVER_PROFILE_B="$PB" -E GA_HANDOVER_PROFILE_DONGLE="$PD" -E GA_HANDOVER_FM_CMD="${GA_HANDOVER_FM_CMD:-}" \
        sh "$STATE_DIR/bin/device-test.sh" >/dev/null 2>&1; then
        skip_test "HV-DETACH" "the run" "launched detached as ga-handover-$RUN; results appear in $STATE_DIR/results/$RUN (read: run.sh collect). Nothing was judged by this call."
    else
        show_verdict "HV-DETACH" "the run could be detached (systemd-run)" 1 "cannot detach: a run tied to an SSH session is refused"
    fi
    suite_end; exit 0
fi
RES="${GA_HANDOVER_RESULTS:-$STATE_DIR/results/manual}"; mkdir -p "$RES"; exec > "$RES/output.txt" 2>&1
trap 'sh "$FAULT" revert all >/dev/null 2>&1' EXIT   # the dead-man timer is the real guarantee; this is the courtesy

echo "run started $(date -u +%FT%TZ) profile=$PROFILE limits: failover=$GA_HANDOVER_FAILOVER_LIMIT_S return=$GA_HANDOVER_RETURN_LIMIT_S"
[ -n "$PA" ] || PA=$(conn_now)
STARTED_ON="$(conn_now)"
run_test "HV-PRE1" "precondition: the device is on its Wi-Fi A ('$PA') and NM says full" "[ '$STARTED_ON' = '$PA' ] && [ \"\$(nmcli -t -f CONNECTIVITY general status)\" = full ]"
no_faults_left || { show_verdict "HV-PRE2" "no fault armed from an earlier run" 1 "$(sh "$FAULT" status)"; suite_end; exit 1; }
[ "$STARTED_ON" = "$PA" ] || { suite_end; exit 1; }
PD_OK=0; nmcli -t -f NAME connection show 2>/dev/null | grep -qx "$PD" && PD_OK=1
ETH_OK=0; [ "$(cat /sys/class/net/eth0/carrier 2>/dev/null)" = 1 ] && [ "$(cat /sys/class/net/eth0/operstate 2>/dev/null)" = up ] && [ "$(cat /sys/class/net/eth0/speed 2>/dev/null || echo -1)" -gt 0 ] 2>/dev/null && ETH_OK=1

if want S1; then
    if [ "$PD_OK" = 1 ]; then fail_and_return S1 block-egress wlan0 "$PD"; else precond S1 "Wi-Fi without internet -> dongle" "profile '$PD' not on this device"; fi
fi
if want S2; then
    if [ "$PD_OK" = 1 ] || [ -n "$PB" ]; then fail_and_return S2 ap-gone "$PA" "${PB:-$PD}"; else precond S2 "AP gone -> next uplink" "no spare rung"; fi
fi
if want S3; then
    if [ -n "$PB" ]; then fail_and_return S3 block-egress wlan0 "$PB"; else precond S3 "Wi-Fi A -> B -> A" "GA_HANDOVER_PROFILE_B not set"; fi
fi
if want S4; then
    if [ "$ETH_OK" = 1 ]; then
        _t0=$(date +%s); arm block-egress eth0; fault_bites eth0 || show_verdict S4-bites "the Ethernet fault took effect" 1 "INVALID run"; wait_conn "$PA" "$GA_HANDOVER_ETH_LIMIT_S"; show_verdict S4-fo "Ethernet unclean: on Wi-Fi within ${GA_HANDOVER_ETH_LIMIT_S}s (took ${ELAPSED}s)" "$?" "on '$(conn_now)'"
        post_switch S4 eth0 wlan0 "$_t0"; disarm
        ETHP=$(nmcli -t -f NAME,DEVICE connection show --active | awk -F: '$2=="eth0"{print $1;exit}'); wait_conn "$ETHP" "$GA_HANDOVER_RETURN_LIMIT_S"; show_verdict S4-back "Ethernet clean again: back on it within ${GA_HANDOVER_RETURN_LIMIT_S}s" "$?" "on '$(conn_now)'"
    else skip_test S4 "Ethernet <-> Wi-Fi" "no working Ethernet PHY on this device (carrier/operstate/speed) - SKIP, never PASS"; fi
fi
if want S5; then skip_test S5 "new Wi-Fi with a wrong password / without internet" "device-pending: needs ga-customer-wifi (PR 1232 merged) and a bench AP"; fi
if want S6; then
    if [ "$ETH_OK" = 1 ]; then precond S6 "all uplinks gone" "Ethernet carrier present: pull the cable"
    elif [ "$PD_OK" = 0 ] && [ -z "$PB" ]; then precond S6 "all uplinks gone" "only one rung exists"
    else
        _t0=$(date +%s); BOOT0=$(cat /proc/sys/kernel/random/boot_id)
        for _p in "$PA" ${PB:+"$PB"} "$PD"; do arm ap-gone "$_p"; done
        sleep $(( GA_HANDOVER_FAILOVER_LIMIT_S / 2 ))
        run_test S6-offline "offline and searching (ga-uplink.json says so)" "jq -e '.searching == true' /mnt/data/supervisor/share/ga-uplink.json"
        sh "$FAULT" revert "ap-gone.$(printf '%s' "${PB:-$PD}" | tr -c 'A-Za-z0-9' '_')" >> "$RES/faults.log" 2>&1
        wait_conn "${PB:-$PD}" "$GA_HANDOVER_RECOVER_LIMIT_S"; show_verdict S6-up "one rung returns: online within ${GA_HANDOVER_RECOVER_LIMIT_S}s, no reboot (took ${ELAPSED}s)" "$?" "on '$(conn_now)'"
        run_test S6-noboot "no reboot happened" "[ \"\$(cat /proc/sys/kernel/random/boot_id)\" = '$BOOT0' ]"
        post_switch S6 none "${PB:-$PD}" "$_t0"; disarm
    fi
fi
if want S7; then
    if [ "$PD_OK" = 1 ] || [ -n "$PB" ]; then
        if [ -f "$STATE_DIR/s7.phase" ]; then
            read -r _ph _pt < "$STATE_DIR/s7.phase"; rm -f "$STATE_DIR/s7.phase"
            _b=$(date +%s); until [ -n "$(conn_now)" ]; do [ $(( $(date +%s) - _b )) -ge "$GA_HANDOVER_BOOT_LIMIT_S" ] && break; sleep "$POLL_S"; done
            show_verdict S7-up "after the reboot the device stands on a working rung within ${GA_HANDOVER_BOOT_LIMIT_S}s" "$([ -n "$(conn_now)" ] && echo 0 || echo 1)" "on '$(conn_now)'"
            run_test S7-net "...and has internet (NM full)" "[ \"\$(nmcli -t -f CONNECTIVITY general status)\" = full ]"
            disarm
            wait_conn "$PA" "$GA_HANDOVER_RETURN_LIMIT_S"; show_verdict S7-back "after the revert the parked profile is lifted and the device is back on '$PA' within ${GA_HANDOVER_RETURN_LIMIT_S}s" "$?" "on '$(conn_now)' - a reboot between park and unpark leaves the profile off (host gap KG-03)"
        else
            arm ap-gone "$PA" --keep-over-reboot; _t0=$(date +%s)
            until ladder_log "$_t0" | grep -q "parked '$PA'"; do [ $(( $(date +%s) - _t0 )) -ge "$GA_HANDOVER_FAILOVER_LIMIT_S" ] && break; sleep "$POLL_S"; done
            echo "pre $(date +%s)" > "$STATE_DIR/s7.phase"
            skip_test S7-pre "reboot mid-failover: phase 1" "rebooting now; phase 2 runs after the boot: run.sh resume (GA_HANDOVER_ONLY=S7)"
            sync; systemctl reboot
        fi
    else precond S7 "reboot in the middle of a failover" "no spare rung"; fi
fi
# ---- counter-tests ---------------------------------------------------------------
if want C1; then
    _t0=$(date +%s); arm block-egress wlan0 --ttl "$GA_HANDOVER_BLIP_S"; sleep "$GA_HANDOVER_BLIP_S"; disarm; sleep "$GA_HANDOVER_SETTLE_S"
    _n=$(ladder_log "$_t0" | grep -c ' SWITCH \| SWITCH seq'); 
    show_verdict C1-noswitch "a ${GA_HANDOVER_BLIP_S}s drop does not switch" "$([ "$_n" = 0 ] && [ "$(conn_now)" = "$PA" ] && echo 0 || echo 1)" "SWITCH lines=$_n on '$(conn_now)'"
fi
if want C2; then
    if arm slow wlan0; then sleep "$GA_HANDOVER_NOFLAP_S"; _n=$(ladder_log "$(( $(date +%s) - GA_HANDOVER_NOFLAP_S ))" | grep -c 'SWITCH seq'); disarm
        show_verdict C2-noswitch "slow but working Wi-Fi does not switch" "$([ "$_n" = 0 ] && echo 0 || echo 1)" "SWITCH lines=$_n"
    else skip_test C2 "slow Wi-Fi" "cannot inject (no tc on this device)"; fi
fi
if want C3; then
    if [ "$PD_OK" = 1 ] && nmcli -t -f SSID device wifi list 2>/dev/null | grep -q .; then
        _t0=$(date +%s); sleep "$GA_HANDOVER_NOFLAP_S"; _log=$(ladder_log "$_t0")
        show_verdict C3-noflap "dongle in range, Wi-Fi healthy: ${GA_HANDOVER_NOFLAP_S}s without a switch" "$(printf '%s' "$_log" | grep -q 'SWITCH seq' && echo 1 || echo 0)" "$(printf '%s' "$_log" | grep -c 'SWITCH seq') SWITCH line(s)"
        show_verdict C3-quiet "...and without a rescan on the healthy device" "$(printf '%s' "$_log" | grep -q 'forcing a Wi-Fi rescan' && echo 1 || echo 0)" ""
        run_test C3-same "...and still on '$PA'" "[ '$(conn_now)' = '$PA' ]"
    else precond C3 "dongle in range, no flapping" "dongle profile or a scan result missing"; fi
fi
if want C4; then
    if [ -n "$PB" ]; then
        _t0=$(date +%s); arm block-egress wlan0 --ttl $(( GA_HANDOVER_TWO_GAPS_S + GA_HANDOVER_FAILOVER_LIMIT_S + 600 ))
        sleep $(( GA_HANDOVER_FAILOVER_LIMIT_S + GA_HANDOVER_TWO_GAPS_S )); _log=$(ladder_log "$_t0")
        _att=$(printf '%s' "$_log" | grep -c "SWITCH .*to=$PA "); _fb=$(printf '%s' "$_log" | grep -c "fell back: candidate '$PA'")
        disarm
        show_verdict C4-bounded "at most 3 return attempts in 2 h-ish, each rolled back (documented bound; KG-01 is the strict 'none')" "$([ "$_att" -le 3 ] && [ "$_att" = "$_fb" ] && echo 0 || echo 1)" "attempts=$_att fell_back=$_fb"
    else precond C4 "better-priority network without internet" "GA_HANDOVER_PROFILE_B not set"; fi
fi
if want C5; then skip_test C5 "captive-portal-like answer" "device-pending: the portal fault kind is not built (the verdict logic is host-proven: HO-C5)"; fi

echo "run finished $(date -u +%FT%TZ)"
suite_end
