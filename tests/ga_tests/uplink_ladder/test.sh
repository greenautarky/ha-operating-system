#!/bin/sh
# The uplink ladder's decisions, driven against a stub NetworkManager.
#
# The subject under test is the REAL script. Only `nmcli` and `ip` are stubbed,
# because they are the seam to the network — everything the script decides runs
# for real, including the two rules it must never break:
#
#   * never park the last rung (parking it would cause the outage)
#   * a healthy device costs no probe traffic (the "fast only when suspicious"
#     rule — on a metered SIM this is the difference between free and billed)
#
# Half of the checks below are must-NOT-flag for that reason: a ladder that
# parks eagerly, or probes every two minutes on a healthy device, would be
# switched off by the first person who reads a data bill.
set -u

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
LADDER="${LADDER:-$ROOT/buildroot-external/rootfs-overlay/usr/sbin/ga-uplink-ladder}"
WORK="$(mktemp -d -t uplink-ladder-XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

pass=0; fail=0
PASS() { echo "  PASS  $1"; pass=$((pass+1)); }
FAIL() { echo "  FAIL  $1 ($2)"; fail=$((fail+1)); }

# ── the stub: a NetworkManager whose answers the test controls ──────────────
cat > "$WORK/nmcli" <<'STUB'
#!/bin/sh
echo "$*" >> "$NM_LOG"
case "$*" in
  *"-f CONNECTIVITY general status")   cat "$NM_CACHED" ;;
  "networking connectivity check")     cat "$NM_FORCED" ;;
  *"-f NAME,DEVICE connection show --active") cat "$NM_ACTIVE" ;;
  *"-t -f NAME connection show --active")  cut -d: -f1 "$NM_ACTIVE" ;;
  *"-t -f NAME connection show")           cut -d: -f1 "$NM_PROFILES" ;;
  *"-t -f DEVICE,TYPE,STATE device")       cat "${NM_DEVICES:-/dev/null}" ;;
  *"-f connection.type connection show "*)
      for _a in "$@"; do :; done
      awk -F: -v n="$_a" '$1==n {print "connection.type:" $2; exit}' "$NM_PROFILES" ;;
  *"-g gsm.apn connection show "*)         cat "${NM_APN:-/dev/null}" ;;
  *"-g GENERAL.IP-IFACE device show "*)    # a gsm profile's DEVICE is the control port, the IP lives on ppp0 (real DSGW)
      for _a in "$@"; do :; done
      case "$_a" in ttyUSB2|cdc-wdm0) echo "${NM_IPIFACE:-ppp0}" ;; *) echo "$_a" ;; esac ;;
  *"-f NAME,TYPE,AUTOCONNECT connection show") cat "$NM_PROFILES" ;;
  *"-f connection.interface-name connection show "*) [ -n "${NM_IFACE_NONE:-}" ] && echo "connection.interface-name:" || echo "connection.interface-name:${NM_IFACE:-eth0}" ;;
  *"-f 802-11-wireless.ssid connection show "*)
      # the ssid of the profile named last on the command line
      for _a in $*; do :; done; echo "802-11-wireless.ssid:${_a}" ;;
  *"-f connection.autoconnect-priority connection show "*)
      for _a in "$@"; do :; done
      awk -F: -v n="$_a" '$1==n {print "connection.autoconnect-priority:" $2; f=1} END{if(!f) print "connection.autoconnect-priority:0"}' "${NM_PRIO:-/dev/null}" ;;
  *"connection down "*)  [ -n "${NM_DOWN_DROPS_ROUTE:-}" ] && : > "$IP_ROUTE" ;;   # a real downed rung loses its default route (Odoo #2358 review)
  *"-f SSID device wifi list")          cat "${NM_SCAN:-/dev/null}" ;;
  *"-f GENERAL.CONNECTION device show "*) echo "GENERAL.CONNECTION:${NM_CONN:-home-wifi}" ;;
  "device wifi rescan")                 # a rescan refreshes the scan cache
      [ -n "${NM_SCAN_AFTER:-}" ] && cp "$NM_SCAN_AFTER" "$NM_SCAN" ;;
  *) : ;;
esac
STUB
cat > "$WORK/ip" <<'STUB'
#!/bin/sh
# `ip -4 route show default [dev X]`: filtered by dev when one is named
d=""; while [ $# -gt 0 ]; do [ "$1" = dev ] && d="$2"; shift; done
if [ -n "$d" ]; then grep " dev $d\( \|$\)" "$IP_ROUTE"; else cat "$IP_ROUTE"; fi
exit 0
STUB
cat > "$WORK/mmcli" <<'STUB'
#!/bin/sh
echo "mmcli $*" >> "$NM_LOG"
[ -s "$MM_OUT" ] || exit 1
cat "$MM_OUT"
STUB
# the per-path probe (D2) is its own helper with its own selftest
# (tests/ga_tests/uplink_path_probe); here it is a stub that records the call
cat > "$WORK/path-probe" <<'STUB'
#!/bin/sh
for i; do echo "$i" >> "$PROBE_LOG"; v=$(cat "$PROBE_DIR/pv.$i" 2>/dev/null || echo "$PROBE_VERDICT"); n=${GA_UPLINK_PROBE_ATTEMPTS:-3}; o=0; [ "$v" = clean ] && o=$n; [ "$v" = unclean ] && o=1; printf '{"iface":"%s","verdict":"%s","ok":%s,"of":'"$n"',"ms_median":null,"reason":"stub"}\n' "$i" "$v" "$o"; done
STUB
chmod +x "$WORK/nmcli" "$WORK/ip" "$WORK/mmcli" "$WORK/path-probe"

# GA_LADDER_RECHECK is pinned to 0 here (shipped default: 1). This suite drives ONE strike per run with fixed stub verdicts, and a stub
# verdict cannot change inside a run, so with the re-check on every failing run would count three strikes at once. The ~28 checks that
# need that (the strike/park/cooldown/score/modem decisions: PP-03, RET-STATE-*, SW-2358-01..20, the stale scan-cache replay, "iHost
# unchanged", ...) therefore run with ONE strike per tick; their behaviour with the re-check ON is covered by matrix/timing.py
# (T1..T7), the matrix scenarios with GA_LADDER_RECHECK=1 and by uplink_handover (HO-C1a..c, in-run healing). The SPEED/CARRIER
# checks below switch it on explicitly.
run() {   # run <cached> <forced> <profiles-file> [now]
    : > "$WORK/nm.log"
    printf '%s\n' "$1" > "$WORK/cached"
    printf '%s\n' "$2" > "$WORK/forced"
    NM_LOG="$WORK/nm.log" NM_CACHED="$WORK/cached" NM_FORCED="$WORK/forced" \
    NM_ACTIVE="$WORK/active" NM_PROFILES="$3" IP_ROUTE="$WORK/route" \
    NM_DEVICES="${NM_DEVICES:-}" NM_APN="${NM_APN:-}" GA_MMCLI="$WORK/mmcli" MM_OUT="${MM_OUT:-$WORK/mm-none}" \
    GA_BOARD_CONF="$WORK/no-board.conf" GA_LTE_APN_FILE="${GA_LTE_APN_FILE:-$WORK/no-apn-file}" \
    NM_PRIO="${NM_PRIO:-}" NM_SCAN="${NM_SCAN:-$WORK/scan-two}" NM_IFACE="${NM_IFACE:-eth0}" NM_SCAN_AFTER="${NM_SCAN_AFTER:-}" \
    GA_LADDER_RESCAN_WAIT_S=0 GA_LADDER_TRIED_DIR="$WORK/tried" \
    GA_NMCLI="${GA_NMCLI_OVERRIDE:-$WORK/nmcli}" GA_IP="$WORK/ip" GA_LADDER_SYS_NET="$WORK/sys" \
    GA_LADDER_STATE="$WORK/state" GA_LADDER_BOOT_MARK="$WORK/booted" \
    GA_LADDER_PARK_DIR="$WORK/parked" GA_LADDER_STATUS="$WORK/status.json" \
    GA_SHARE_PUBLISH="$ROOT/buildroot-external/rootfs-overlay/usr/libexec/ga-share-publish" \
    GA_SHARE_STAGE_DIR="$WORK/stage" \
    GA_UPLINK_PATH_PROBE="$WORK/path-probe" GA_UPLINK_PATHS_DIR="$WORK/paths" NM_CONN="${NM_CONN:-}" \
    PROBE_VERDICT="${PROBE_VERDICT:-clean}" PROBE_LOG="$WORK/probe.log" GA_UPLINK_STRIKE_GAP_S=0 PROBE_DIR="$WORK" GA_UPLINK_FAILOVER="${GA_UPLINK_FAILOVER:-1}" GA_UPLINK_HIST_DIR="$WORK/hist" GA_UPLINK_SWITCH_KEEP="${GA_UPLINK_SWITCH_KEEP:-20}" \
    GA_LADDER_NOW="${RUN_NOW-${4:-1000000}}" GA_LADDER_COOLDOWN_S=900 GA_LADDER_RECHECK="${GA_LADDER_RECHECK:-0}" \
      timeout 60 sh "$LADDER" >/dev/null 2>&1
}
rescans() { grep -c "device wifi rescan" "$WORK/nm.log"; }
nmlog_all() { cat "$WORK/nm.all" 2>/dev/null; }
parked_count() { ls "$WORK/parked" 2>/dev/null | wc -l | tr -d ' '; }
probed() { grep -c "networking connectivity check" "$WORK/nm.log"; }

# a device on the customer WiFi, with the LTE stick as a spare rung
printf 'default dev wlan0 scope link\n' > "$WORK/route"  # no address: the script only reads the interface, and this repo is public
printf 'home-wifi:wlan0\n' > "$WORK/active"
printf 'home-wifi:802-11-wireless:yes\nopenstick-auto:802-11-wireless:yes\nGreenAutarky-Install:802-11-wireless:yes\n' > "$WORK/two-rungs"
printf 'home-wifi:802-11-wireless:yes\n' > "$WORK/one-rung"

#: What K31 actually had when the ladder parked its only uplink (rc42,
#: 2026-09-19): an Ethernet profile with no cable, the loopback, and the mesh
#: WireGuard link — three profiles, no way out.
printf 'home-wifi:802-11-wireless:yes\nWired connection 1:802-3-ethernet:yes\nlo:loopback:yes\nwt0:wireguard:yes\n' > "$WORK/k31-rungs"
#: An Ethernet spare that really is one: cable in, carrier up.
printf 'home-wifi:802-11-wireless:yes\nWired connection 1:802-3-ethernet:yes\n' > "$WORK/eth-spare"

# the SSIDs a scan can see; profiles named here are in range
printf 'openstick-auto\nGreenAutarky-Install\n' > "$WORK/scan-two"
printf '' > "$WORK/scan-none"
mkdir -p "$WORK/sys/eth0" "$WORK/sys/wlan0"
printf '0\n' > "$WORK/sys/eth0/carrier"      # no cable — the K31 case

echo ""
echo "=== uplink ladder ==="

# ── healthy: no probe, no park, strike counter at zero ──────────────────────
echo "--- a healthy device is left alone ---"
rm -rf "$WORK/state" "$WORK/parked" "$WORK/booted"
run full full "$WORK/two-rungs"
[ "$(probed)" = "0" ] && PASS "cached 'full' costs no probe (metered SIM stays unbilled)" \
    || FAIL "healthy device does not probe" "forced a connectivity check"
[ "$(parked_count)" = "0" ] && PASS "nothing parked while the uplink works" || FAIL "healthy device untouched" "something was parked"
grep -q '"verdict":"full"' "$WORK/status.json" && PASS "status names the rung and the verdict" || FAIL "status written" "$(cat "$WORK/status.json" 2>/dev/null)"

# ── suspicion: one probe, still no park before the threshold ────────────────
echo "--- suspicion probes once, and waits ---"
rm -rf "$WORK/state" "$WORK/parked" "$WORK/booted"
run limited limited "$WORK/two-rungs"
[ "$(probed)" = "1" ] && PASS "a suspect tick forces exactly one probe" || FAIL "suspicion probes once" "probes=$(probed)"
[ "$(parked_count)" = "0" ] && PASS "one bad reading is not enough to switch" || FAIL "no park on strike 1" "parked too early"
run limited limited "$WORK/two-rungs"
[ "$(parked_count)" = "0" ] && PASS "two bad readings are still not enough" || FAIL "no park on strike 2" "parked too early"

# ── third strike: park, and only then ───────────────────────────────────────
echo "--- the third strike switches ---"
run limited limited "$WORK/two-rungs"
[ "$(parked_count)" = "1" ] && PASS "three confirmed strikes park the dead rung" || FAIL "park on strike 3" "parked=$(parked_count)"
grep -q "connection down home-wifi" "$WORK/nm.log" \
    && PASS "parking takes the profile DOWN (one radio, one association)" \
    || FAIL "park downs the connection" "$(tr '\n' ';' < "$WORK/nm.log")"
grep -q "connection modify home-wifi connection.autoconnect no" "$WORK/nm.log" \
    && PASS "parking also stops it from coming straight back" || FAIL "park disables autoconnect" "missing"

# ── a recovered uplink clears the strikes ───────────────────────────────────
echo "--- recovery ---"
rm -rf "$WORK/state" "$WORK/parked" "$WORK/booted"
run limited limited "$WORK/two-rungs"; run limited limited "$WORK/two-rungs"
run full full "$WORK/two-rungs"
[ "$(cat "$WORK/state")" = "0" ] && PASS "a good reading resets the strike count" || FAIL "recovery resets strikes" "state=$(cat "$WORK/state")"

# ── the rule that matters most: never park the last rung ────────────────────
echo "--- the last rung is never parked ---"
rm -rf "$WORK/state" "$WORK/parked" "$WORK/booted"
run none none "$WORK/one-rung"; run none none "$WORK/one-rung"; run none none "$WORK/one-rung"
[ "$(parked_count)" = "0" ] \
    && PASS "a device with nowhere to fall keeps what it has" \
    || FAIL "last rung is never parked" "the ladder took the device off the network"

# ── cooldown: unpark only when it has expired ───────────────────────────────
echo "--- cooldown ---"
rm -rf "$WORK/state" "$WORK/parked" "$WORK/booted"
run limited limited "$WORK/two-rungs"; run limited limited "$WORK/two-rungs"; run limited limited "$WORK/two-rungs"
run full full "$WORK/two-rungs" 1000300     # 300 s later, cooldown is 900 s
[ "$(parked_count)" = "1" ] && PASS "a parked rung stays parked until its cooldown ends" || FAIL "cooldown holds" "released too early"
run full full "$WORK/two-rungs" 1001000     # past the cooldown
[ "$(parked_count)" = "0" ] && PASS "after the cooldown it may compete again" || FAIL "cooldown releases" "still parked"
grep -q "connection modify home-wifi connection.autoconnect yes" "$WORK/nm.log" \
    && PASS "unparking restores autoconnect" || FAIL "unpark restores autoconnect" "missing"

# ── a reboot is a fresh start ───────────────────────────────────────────────
echo "--- reboot clears every park ---"
rm -rf "$WORK/state" "$WORK/parked" "$WORK/booted"
run limited limited "$WORK/two-rungs"; run limited limited "$WORK/two-rungs"; run limited limited "$WORK/two-rungs"
[ "$(parked_count)" = "1" ] || FAIL "precondition: something is parked" "nothing parked"
rm -f "$WORK/booted"                        # what a reboot looks like to the script
run full full "$WORK/two-rungs"
[ "$(parked_count)" = "0" ] \
    && PASS "after a reboot every rung gets to try again" \
    || FAIL "reboot unparks" "a decision from before the reboot still disables a rung"

# ── what counts as a rung at all ────────────────────────────────────────────
#
# THE DEVICE CAUGHT THIS ONE. On K31 (rc42, 2026-09-19) the ladder parked the
# only working uplink: it had counted an Ethernet profile with no cable, the
# loopback and the mesh WireGuard link as spare rungs. Three profiles, no way
# out, and the device took itself off the network to reach them. The host-side
# tests could not see it because the fixture had only ever listed profiles that
# were real uplinks — the stub was honest, the WORLD it described was not.
echo "--- a rung needs a medium, not just a profile ---"
rm -rf "$WORK/state" "$WORK/parked" "$WORK/booted"
run limited limited "$WORK/k31-rungs"; run limited limited "$WORK/k31-rungs"; run limited limited "$WORK/k31-rungs"
[ "$(parked_count)" = "0" ] \
    && PASS "cable-less Ethernet, loopback and WireGuard are not spare rungs" \
    || FAIL "K31 case: nothing to fall to" "the ladder parked the only working uplink"

echo "--- an Ethernet spare with a cable IS a rung ---"
rm -rf "$WORK/state" "$WORK/parked" "$WORK/booted"
printf '1\n' > "$WORK/sys/eth0/carrier"
run limited limited "$WORK/eth-spare"; run limited limited "$WORK/eth-spare"; run limited limited "$WORK/eth-spare"
[ "$(parked_count)" = "1" ] && PASS "carrier present -> the dead WiFi is parked" || FAIL "eth spare with carrier" "did not park"
printf '0\n' > "$WORK/sys/eth0/carrier"

echo "--- a WiFi spare that is not in range is not a rung ---"
rm -rf "$WORK/state" "$WORK/parked" "$WORK/booted"
NM_SCAN="$WORK/scan-none" run limited limited "$WORK/two-rungs"
NM_SCAN="$WORK/scan-none" run limited limited "$WORK/two-rungs"
NM_SCAN="$WORK/scan-none" run limited limited "$WORK/two-rungs"
[ "$(parked_count)" = "0" ] \
    && PASS "an SSID nobody can see is not somewhere to fall to" \
    || FAIL "out-of-range WiFi is not a spare" "parked anyway"


# ── Odoo #2112: a device without internet never stops looking ───────────────
#
# K31, 2026-11-16: hours on a GA dongle Wi-Fi with no data while the bench
# Wi-Fi was in range. The spare test read the NM scan CACHE, the cache had aged
# the SSID out, and the ladder said "LAST uplink - keeping it" for ever.
printf 'openstick-auto:wlan0\n' > "$WORK/active"
printf 'openstick-auto:802-11-wireless:yes\nGreenAutarky-Install:802-11-wireless:yes\nWired connection 1:802-3-ethernet:yes\nlo:loopback:yes\nwt0:wireguard:yes\n' > "$WORK/k31-now"
printf 'GA-5320\n' > "$WORK/scan-stale"
printf 'GA-5320\nGreenAutarky-Install\n' > "$WORK/scan-fresh"
reset_state() { rm -rf "$WORK/state" "$WORK/state.switch" "$WORK/state.rescan" "$WORK/parked" "$WORK/booted" "$WORK/tried"; : > "$WORK/nm.all"; }
tick() { run "$1" "$1" "$2" "$3"; cat "$WORK/nm.log" >> "$WORK/nm.all"; }
firstline() { grep -n "$1" "$WORK/nm.all" | head -1 | cut -d: -f1; }
# GA_T_ONLY=1 runs only the SPEED/CARRIER checks at the end (seconds instead of minutes): the mutant runs use it
if [ -z "${GA_T_ONLY:-}" ]; then

echo "--- K31 replay: stale scan cache, SSID in range -> rescan, then park + move ---"
reset_state
cp "$WORK/scan-stale" "$WORK/scan-live"
for t in 1000120 1000240 1000360; do NM_SCAN="$WORK/scan-live" NM_SCAN_AFTER="$WORK/scan-fresh" tick limited "$WORK/k31-now" $t; done
[ "$(parked_count)" = "1" ] && PASS "stale cache: the dead dongle Wi-Fi is parked after the rescan found the bench SSID" \
    || FAIL "K31 stale cache parks" "parks=$(parked_count) (0 = the 2026-11-16 outage)"
r=$(firstline "device wifi rescan"); d=$(firstline "connection down openstick-auto")
[ -n "$r" ] && [ -n "$d" ] && [ "$r" -lt "$d" ] && PASS "the rescan is logged BEFORE the park" || FAIL "rescan precedes park" "rescan@${r:-none} down@${d:-none}"
grep -q "connection up GreenAutarky-Install" "$WORK/nm.all" && PASS "the found profile is brought up explicitly (bounded)" || FAIL "explicit up of the candidate" "missing"
grep -q '"spare":"GreenAutarky-Install"' "$WORK/status.json" || grep -q '"rung":"switching"' "$WORK/status.json" \
    && PASS "status file reports the switch" || FAIL "status after switch" "$(cat "$WORK/status.json")"

echo "--- offline on the last rung, a known SSID appears later -> found, moved ---"
reset_state
printf 'GA-5320\n' > "$WORK/scan-live"
for t in 1000120 1000240 1000360; do NM_SCAN="$WORK/scan-live" NM_SCAN_AFTER="$WORK/scan-live" tick limited "$WORK/k31-now" $t; done
[ "$(parked_count)" = "0" ] && PASS "nothing in range: the last rung is kept" || FAIL "last rung kept" "parked"
[ "$(rescans)" -ge 1 ] && PASS "it rescanned before saying so" || FAIL "rescan before giving up" "none"
grep -q '"last_rung":true' "$WORK/status.json" && grep -q '"searching":true' "$WORK/status.json" && grep -q '"last_rescan":"[0-9]' "$WORK/status.json" \
    && PASS "status says last_rung, searching and when it last rescanned" || FAIL "status diagnostics" "$(cat "$WORK/status.json")"
NM_SCAN="$WORK/scan-live" NM_SCAN_AFTER="$WORK/scan-live" tick limited "$WORK/k31-now" 1000480
[ "$(rescans)" -ge 1 ] && PASS "it keeps rescanning on every offline tick" || FAIL "rescan every tick while offline" "none on tick 4"
[ "$(parked_count)" = "0" ] || FAIL "still nothing to move to" "parked"
NM_SCAN="$WORK/scan-live" NM_SCAN_AFTER="$WORK/scan-fresh" tick limited "$WORK/k31-now" 1000600   # the bench Wi-Fi switches on
[ "$(parked_count)" = "1" ] && grep -q "connection up GreenAutarky-Install" "$WORK/nm.log" \
    && PASS "the SSID that appeared later is found and used" || FAIL "late SSID found" "parks=$(parked_count)"

echo "--- no spare is logged loudly with the reason ---"
reset_state
printf 'GA-5320\n' > "$WORK/scan-live"
: > "$WORK/logger.out"
printf '#!/bin/sh\necho "$*" >> "%s/logger.out"\n' "$WORK" > "$WORK/logger"; chmod +x "$WORK/logger"
for t in 1000120 1000240 1000360; do PATH="$WORK:$PATH" NM_SCAN="$WORK/scan-live" tick limited "$WORK/k31-now" $t; done
grep -q "GreenAutarky-Install: SSID not in range" "$WORK/logger.out" && grep -q "Wired connection 1: no carrier" "$WORK/logger.out" \
    && grep -q "daemon.warning" "$WORK/logger.out" \
    && PASS "rejected candidates are logged at warning with the reason" || FAIL "loud diagnostics" "$(cat "$WORK/logger.out")"

echo "--- a healthy device never rescans or probes ---"
reset_state
for t in 1000120 1000240 1000360 1000480; do NM_SCAN="$WORK/scan-stale" tick full full "$WORK/k31-now" $t; done
{ [ "$(rescans)" = "0" ] && [ "$(probed)" = "0" ] && ! grep -qE "rescan|connectivity check|connection up" "$WORK/nm.all"; } \
    && PASS "four healthy ticks: no rescan, no probe, no connection up" || FAIL "healthy is free" "$(tr '\n' ';' < "$WORK/nm.all")"

echo "--- a candidate that is not full either: previous restored, no flapping ---"
reset_state
printf 'home-wifi:wlan0\n' > "$WORK/active"
n=0; t=1000000
while [ $n -lt 12 ]; do
    n=$((n+1)); t=$((t+120)); NM_SCAN="$WORK/scan-two" tick limited "$WORK/two-rungs" $t
done
ups=$(grep -c "connection up openstick-auto" "$WORK/nm.all")
[ "$ups" -ge 1 ] && [ "$ups" -le 2 ] && PASS "12 dead ticks: the candidate was tried at most twice (cooldown holds), got $ups" || FAIL "no flapping" "ups=$ups"
grep -q "connection up home-wifi" "$WORK/nm.all" && PASS "the previous rung was restored when the candidate was not full" || FAIL "fallback to previous" "never restored"
grep -q "connection modify home-wifi connection.autoconnect yes" "$WORK/nm.all" && PASS "and it is un-parked, so NM may keep it" || FAIL "previous unparked" "missing"
printf 'home-wifi:wlan0\n' > "$WORK/active"

# ── Odoo #2358: judge a not-full candidate against the rung it replaced ──────
# NM's verdict is one flag for the device. Observed on DUT2 (2026-12-17): eth with
# zero internet was kept, LTE with working HTTPS (only NetBird blocked) was barred.
# The existing scenario above (both probes clean -> fall back) stays correct: a tie
# is not "better". Only the cases below are new.
swtest() {   # <prev-probe-verdict> <candidate-probe-verdict>; leaves the ladder after the settle time
    reset_state; rm -f "$WORK"/pv.*
    printf 'home-wifi:wlan0\n' > "$WORK/active"; printf 'default dev wlan0 scope link\n' > "$WORK/route"
    printf '%s\n' "$1" > "$WORK/pv.wlan0"; printf '%s\n' "$2" > "$WORK/pv.ppp0"
    : > "$WORK/logger.out"
    for t in 1000120 1000240 1000360; do NM_DOWN_DROPS_ROUTE=1 PATH="$WORK:$PATH" NM_SCAN="$WORK/scan-two" tick limited "$WORK/two-rungs" $t; done
    printf 'openstick-auto:ppp0\n' > "$WORK/active"; printf 'default dev ppp0 scope link\n' > "$WORK/route"
    : > "$WORK/nm.all"
    PATH="$WORK:$PATH" NM_SCAN="$WORK/scan-two" tick limited "$WORK/two-rungs" 1000480
}
echo "--- SW-2358-01 previous rung dead, candidate partly working: stay on the candidate ---"
swtest dead unclean
{ ! grep -q "connection up home-wifi" "$WORK/nm.all" && [ ! -e "$WORK/tried/openstick-auto" ] && [ ! -f "$WORK/state.switch" ]; } \
    && PASS "SW-2358-01 candidate (1/3 probes) kept over a dead previous rung, not barred" || FAIL "SW-2358-01" "$(tr '\n' ';' < "$WORK/nm.all") tried=$(ls "$WORK/tried" 2>/dev/null)"
grep -q "daemon.warning.*passes 1/3 probes, previous 'home-wifi' (wlan0) only 0/3.*Odoo #2358" "$WORK/logger.out" \
    && PASS "SW-2358-02 the decision is logged at warning with both scores" || FAIL "SW-2358-02" "$(tail -3 "$WORK/logger.out")"
echo "--- SW-2358-03 must-not-flag: candidate really worse (dead) still falls back ---"
swtest unclean dead
{ grep -q "connection up home-wifi" "$WORK/nm.all" && [ -e "$WORK/tried/openstick-auto" ]; } \
    && PASS "SW-2358-03 dead candidate refused, previous restored, candidate barred" || FAIL "SW-2358-03" "$(tr '\n' ';' < "$WORK/nm.all")"
echo "--- SW-2358-04 must-not-flag: both dead -> old behaviour (fall back), nothing better to stay for ---"
swtest dead dead
grep -q "connection up home-wifi" "$WORK/nm.all" && PASS "SW-2358-04 equal (0 vs 0) falls back as before" || FAIL "SW-2358-04" "$(tr '\n' ';' < "$WORK/nm.all")"
echo "--- SW-2358-05 must-not-flag: previous clearly better than a partly working candidate -> fall back ---"
swtest clean unclean
grep -q "connection up home-wifi" "$WORK/nm.all" && PASS "SW-2358-05 previous (3/3) beats candidate (1/3): fell back" || FAIL "SW-2358-05" "$(tr '\n' ';' < "$WORK/nm.all")"
echo "--- SW-2358-06 must-not-flag: both perfectly clean (same attempt count) is a tie -> fall back ---"
swtest clean clean
grep -q "connection up home-wifi" "$WORK/nm.all" && PASS "SW-2358-06 3/3 vs 3/3 falls back (no attempt-count asymmetry)" || FAIL "SW-2358-06" "$(tr '\n' ';' < "$WORK/nm.all")"
echo "--- SW-2358-07 must-not-flag: a metered previous rung is not scored (no probe, unknown -> fall back) ---"
GA_UPLINK_METERED_RE='^home-wifi$' swtest dead unclean
grep -q "connection up home-wifi" "$WORK/nm.all" && grep -q "daemon.warning Odoo #2358 comparison skipped: no score for the previous rung" "$WORK/logger.out" && PASS "SW-2358-07 metered previous: old behaviour, and the skip is logged at warning" || FAIL "SW-2358-07" "$(tr '\n' ';' < "$WORK/nm.all")"
rm -f "$WORK"/pv.*
printf 'home-wifi:wlan0\n' > "$WORK/active"; printf 'default dev wlan0 scope link\n' > "$WORK/route"

# ── Odoo #2176: the built-in modem rung (DSGW-210) ───────────────────────────
#
# The ladder already listed any `gsm` profile as a rung with no check that a
# modem exists. On a board with a soldered modem that means a device without a
# SIM parks its working Ethernet for a rung that cannot carry a packet. And the
# modem state was invisible to ga_manager (add-on container: no mmcli, no
# host interfaces). Everything below is gated on GA_BUILTIN_MODEM=1 (board file);
# the iHost block pins that it stays as it was.
LTE="DSGW-210 LTE"
printf 'Wired connection 1:end0\n' > "$WORK/active"; printf 'default dev end0 scope link\n' > "$WORK/route"
printf 'Wired connection 1:802-3-ethernet:yes\n%s:gsm:yes\nlo:loopback:yes\n' "$LTE" > "$WORK/dsgw-profiles"
printf 'end0:ethernet:connected\nttyUSB2:gsm:disconnected\nlo:loopback:unmanaged\n' > "$WORK/dev-modem-ok"
printf 'end0:ethernet:connected\nlo:loopback:unmanaged\n' > "$WORK/dev-no-modem"
printf 'end0:ethernet:connected\nttyUSB2:gsm:unavailable\nlo:loopback:unmanaged\n' > "$WORK/dev-no-sim"
printf 'end0:ethernet:connected\nttyUSB2:gsm:connected\nlo:loopback:unmanaged\n' > "$WORK/dev-modem-up"
cat > "$WORK/mm-reg" <<'MM'
modem.generic.state                      : registered
modem.generic.state-failed-reason        : --
modem.3gpp.operator-name                 : TestNet
modem.generic.access-technologies.value[1] : lte
modem.generic.signal-quality.value       : 64
modem.generic.equipment-identifier       : 000000000000000
MM
cat > "$WORK/mm-nosim" <<'MM'
modem.generic.state                      : failed
modem.generic.state-failed-reason        : sim-missing
MM
: > "$WORK/mm-none"
mkdir -p "$WORK/sys/end0"; printf '1\n' > "$WORK/sys/end0/carrier"
dsgw_env() { export GA_BUILTIN_MODEM=1 NM_IFACE=end0; }
dsgw_off() { unset GA_BUILTIN_MODEM; export NM_IFACE=eth0; }
dead3() { for t in 1000120 1000240 1000360; do NM_DEVICES="$1" tick limited "$WORK/dsgw-profiles" $t; done; }
parkfile() { cat "$WORK/parked/$1" 2>/dev/null; }
mtick() {   # mtick <verdict> <now> [devices-file]: a tick on the DSGW with a registered modem
    MM_OUT="$WORK/mm-reg" NM_DEVICES="${3:-$WORK/dev-modem-up}" tick "$1" "$WORK/dsgw-profiles" "$2"
}

echo "--- DSGW: Ethernet dead, modem usable -> Ethernet parked short, modem brought up ---"
reset_state; dsgw_env
MM_OUT="$WORK/mm-reg" dead3 "$WORK/dev-modem-ok"
[ "$(parked_count)" = "1" ] && [ -f "$WORK/parked/Wired connection 1" ] && PASS "3 strikes park the dead Ethernet" || FAIL "park eth on modem fallback" "parked=$(ls "$WORK/parked" 2>/dev/null)"
[ "$(parkfile 'Wired connection 1')" = "1000960" ] && PASS "falling to the modem parks for the SHORT modem-back window (600 s), not 900 s" || FAIL "short park for modem fallback" "until=$(parkfile 'Wired connection 1')"
grep -q "connection up $LTE" "$WORK/nm.all" && PASS "the modem profile is brought up explicitly (bounded)" || FAIL "modem up" "$(tr '\n' ';' < "$WORK/nm.all")"

echo "--- DSGW: no modem device -> not a rung, Ethernet is the last rung and is kept ---"
reset_state; dsgw_env
: > "$WORK/logger.out"; printf '#!/bin/sh\necho "$*" >> "%s/logger.out"\n' "$WORK" > "$WORK/logger"; chmod +x "$WORK/logger"
for t in 1000120 1000240 1000360; do PATH="$WORK:$PATH" NM_DEVICES="$WORK/dev-no-modem" tick limited "$WORK/dsgw-profiles" $t; done
[ "$(parked_count)" = "0" ] && PASS "a board whose modem is missing does not park its working uplink" || FAIL "absent modem is no rung" "parked $(ls "$WORK/parked")"
grep -q "$LTE: no usable modem" "$WORK/logger.out" && PASS "and says why, at warning" || FAIL "loud rejection" "$(cat "$WORK/logger.out")"

echo "--- DSGW: modem present but no SIM (unavailable) -> not a rung ---"
reset_state; dsgw_env
MM_OUT="$WORK/mm-nosim" dead3 "$WORK/dev-no-sim"
[ "$(parked_count)" = "0" ] && PASS "a SIM-less modem is not somewhere to fall to" || FAIL "no-SIM modem is no rung" "parked"

echo "--- DSGW: back to Ethernet when its park window ends, verified, modem restored if it is still dead ---"
reset_state; dsgw_env
printf '%s:ttyUSB2\n' "$LTE" > "$WORK/active"; printf 'default dev ppp0 scope link\n' > "$WORK/route"
mkdir -p "$WORK/parked"; echo 1000500 > "$WORK/parked/Wired connection 1"; : > "$WORK/booted"
mtick full 1000400
{ [ -f "$WORK/parked/Wired connection 1" ] && ! grep -q "connection up Wired connection 1" "$WORK/nm.all"; } && PASS "before the window ends Ethernet stays parked (no flapping)" || FAIL "park holds" "released early"
mtick full 1000600
grep -q "connection up Wired connection 1" "$WORK/nm.all" && [ ! -f "$WORK/parked/Wired connection 1" ] && PASS "window over: Ethernet unparked and brought up through the verified switch" || FAIL "return to Ethernet" "$(tr '\n' ';' < "$WORK/nm.all")"
[ -f "$WORK/state.switch" ] && PASS "the switch is recorded so the next tick can verify it" || FAIL "switch recorded" "no record"
printf 'Wired connection 1:end0\n' > "$WORK/active"; printf 'default dev end0 scope link\n' > "$WORK/route"
mtick none 1000800
grep -q "connection up $LTE" "$WORK/nm.all" && PASS "Ethernet came back but is not full: the modem is restored" || FAIL "modem restored" "$(tr '\n' ';' < "$WORK/nm.all")"
[ -f "$WORK/parked/Wired connection 1" ] && PASS "and the dead Ethernet is parked again, so it cannot hold the default route" || FAIL "eth re-parked" "not parked"
printf 'Wired connection 1:end0\n' > "$WORK/active"

echo "--- SW-2358-09 DSGW (real two-path failure 2026-12-17): eth has no internet, the built-in LTE candidate partly works -> stay on the modem ---"
reset_state; dsgw_env; rm -f "$WORK"/pv.*
printf 'Wired connection 1:end0\n' > "$WORK/active"; printf 'default dev end0 scope link\n' > "$WORK/route"
echo dead > "$WORK/pv.end0"; echo unclean > "$WORK/pv.ppp0"
for t in 1000120 1000240 1000360; do NM_DOWN_DROPS_ROUTE=1 MM_OUT="$WORK/mm-reg" NM_DEVICES="$WORK/dev-modem-ok" tick limited "$WORK/dsgw-profiles" $t; done
printf '%s:ttyUSB2\n' "$LTE" > "$WORK/active"; printf 'default dev ppp0 scope link\n' > "$WORK/route"; : > "$WORK/nm.all"
MM_OUT="$WORK/mm-reg" NM_DEVICES="$WORK/dev-modem-up" tick limited "$WORK/dsgw-profiles" 1000480
{ ! grep -q "connection up Wired connection 1" "$WORK/nm.all" && [ ! -e "$WORK/tried/$LTE" ]; } \
    && PASS "SW-2358-09 the modem candidate (1/3 probes) is kept over the dead Ethernet, not barred" || FAIL "SW-2358-09" "$(tr '\n' ';' < "$WORK/nm.all") tried=$(ls "$WORK/tried" 2>/dev/null)"
echo "--- SW-2358-10 must-not-flag: modem candidate dead -> Ethernet restored as before ---"
reset_state; rm -f "$WORK"/pv.*
printf 'Wired connection 1:end0\n' > "$WORK/active"; printf 'default dev end0 scope link\n' > "$WORK/route"
echo unclean > "$WORK/pv.end0"; echo dead > "$WORK/pv.ppp0"
for t in 1000120 1000240 1000360; do NM_DOWN_DROPS_ROUTE=1 MM_OUT="$WORK/mm-reg" NM_DEVICES="$WORK/dev-modem-ok" tick limited "$WORK/dsgw-profiles" $t; done
printf '%s:ttyUSB2\n' "$LTE" > "$WORK/active"; printf 'default dev ppp0 scope link\n' > "$WORK/route"; : > "$WORK/nm.all"
MM_OUT="$WORK/mm-reg" NM_DEVICES="$WORK/dev-modem-up" tick limited "$WORK/dsgw-profiles" 1000480
grep -q "connection up Wired connection 1" "$WORK/nm.all" && PASS "SW-2358-10 dead modem refused, Ethernet restored" || FAIL "SW-2358-10" "$(tr '\n' ';' < "$WORK/nm.all")"
rm -f "$WORK"/pv.*; printf 'Wired connection 1:end0\n' > "$WORK/active"; printf 'default dev end0 scope link\n' > "$WORK/route"

# DUT2 third run (2026-12-17): switch end0 -> LTE, LTE strikes, eth parked, cooldown over,
# "modem fallback in use - trying end0 again" -> back on the dead Ethernet, every cooldown.
dsgw_prep() {   # <eth probe verdict> ; switch eth -> LTE, LTE strikes, up to one tick before the park window ends
    reset_state; dsgw_env; rm -f "$WORK"/pv.* "$WORK/logger.out"; : > "$WORK/logger.out"
    printf 'Wired connection 1:end0\n' > "$WORK/active"; printf 'default dev end0 scope link\n' > "$WORK/route"
    echo "$1" > "$WORK/pv.end0"; echo unclean > "$WORK/pv.ppp0"
    for t in 1000120 1000240 1000360; do NM_DOWN_DROPS_ROUTE=1 PATH="$WORK:$PATH" MM_OUT="$WORK/mm-reg" NM_DEVICES="$WORK/dev-modem-ok" tick limited "$WORK/dsgw-profiles" $t; done
    printf '%s:ttyUSB2\n' "$LTE" > "$WORK/active"; printf 'default dev ppp0 scope link\n' > "$WORK/route"
    for t in 1000480 1000600 1000720 1000840; do PATH="$WORK:$PATH" MM_OUT="$WORK/mm-reg" NM_DEVICES="$WORK/dev-modem-up" tick limited "$WORK/dsgw-profiles" $t; done
    : > "$WORK/nm.all"
}
mtk() { PATH="$WORK:$PATH" MM_OUT="$WORK/mm-reg" NM_DEVICES="$WORK/dev-modem-up" tick "$1" "$WORK/dsgw-profiles" "$2"; }
dsgw_replay() { dsgw_prep "$1"; mtk limited 1001100; }   # park window (600 s) is over
setscore() { for _sf in "$WORK"/state.scores.d/*; do echo "end0 $1 $2 $3" > "$_sf"; done; }
echo "--- SW-2358-11 replay of the DUT2 loop: dead Ethernet is NOT tried again while the modem passes probes ---"
dsgw_replay dead
{ ! grep -q "connection up Wired connection 1" "$WORK/nm.all" && [ -f "$WORK/parked/Wired connection 1" ]; } \
    && PASS "SW-2358-11 cooldown over: Ethernet stays parked, the modem keeps the route" || FAIL "SW-2358-11" "$(tr '\n' ';' < "$WORK/nm.all")"
grep -q "daemon.warning Odoo #2358: staying on 'DSGW-210 LTE' (ppp0) - it passes 1/3 probes, 'Wired connection 1' (end0) scored only 0/3" "$WORK/logger.out" \
    && PASS "SW-2358-12 the keep-the-modem decision is logged at warning with both scores" || FAIL "SW-2358-12" "$(grep 2358 "$WORK/logger.out" | tail -3)"
echo "--- SW-2358-13 must-not-flag: the Ethernet last scored clean -> it is tried again as before ---"
dsgw_replay dead; for _sf in "$WORK"/state.scores.d/*; do echo "end0 3 3 1000360" > "$_sf"; done
echo 1000700 > "$WORK/parked/Wired connection 1"; : > "$WORK/nm.all"
PATH="$WORK:$PATH" MM_OUT="$WORK/mm-reg" NM_DEVICES="$WORK/dev-modem-up" tick limited "$WORK/dsgw-profiles" 1001200
grep -q "connection up Wired connection 1" "$WORK/nm.all" && PASS "SW-2358-13 Ethernet (3/3) vs modem (1/3): returned to Ethernet" || FAIL "SW-2358-13" "$(tr '\n' ';' < "$WORK/nm.all")"
echo "--- SW-2358-14 must-not-flag: no score for the Ethernet (e.g. after a reboot) -> tried again, skip logged ---"
dsgw_replay dead; rm -rf "$WORK/state.scores.d"; rm -f "$WORK/parked/Wired connection 1"; mkdir -p "$WORK/parked"; echo 1000700 > "$WORK/parked/Wired connection 1"
: > "$WORK/logger.out"; : > "$WORK/nm.all"
PATH="$WORK:$PATH" MM_OUT="$WORK/mm-reg" NM_DEVICES="$WORK/dev-modem-up" tick limited "$WORK/dsgw-profiles" 1001200
grep -q "connection up Wired connection 1" "$WORK/nm.all" && grep -q "daemon.warning Odoo #2358 comparison skipped: no last score for 'Wired connection 1'" "$WORK/logger.out" \
    && PASS "SW-2358-14 unknown score: old behaviour and a warning that says why" || FAIL "SW-2358-14" "$(tr '\n' ';' < "$WORK/nm.all") $(grep 2358 "$WORK/logger.out" | tail -2)"
rm -f "$WORK"/pv.*; printf 'Wired connection 1:end0\n' > "$WORK/active"; printf 'default dev end0 scope link\n' > "$WORK/route"

# ── DUT2 final review (2026-12-18): F1..F6 ──────────────────────────────────
echo "--- SW-2358-15 F1: a fresh probe inside the park-window decision must not clobber the loop variable ---"
dsgw_prep dead; setscore 3 3 1000360; rm -f "$WORK/paths/ppp0.ts" "$WORK/state.paths.d/ppp0.ts"; : > "$WORK/nm.all"
mtk limited 1001100
grep -q "connection up Wired connection 1" "$WORK/nm.all" && PASS "SW-2358-15 the Ethernet that scored 3/3 is brought back by its own name" || FAIL "SW-2358-15" "$(tr '\n' ';' < "$WORK/nm.all" | cut -c1-300)"
echo "--- SW-2358-16 F2: the tick that switches back must not run the strike path and park the modem ---"
dsgw_prep dead; setscore 3 3 1000360; echo 2 > "$WORK/state"; : > "$WORK/nm.all"
mtk limited 1001100
{ grep -q "connection up Wired connection 1" "$WORK/nm.all" && [ ! -f "$WORK/parked/$LTE" ]; } && PASS "SW-2358-16 switched back, the modem is NOT parked in the same tick" || FAIL "SW-2358-16" "parked=$(ls "$WORK/parked" 2>/dev/null) $(tr '\n' ';' < "$WORK/nm.all" | cut -c1-300)"
echo "--- SW-2358-17 F3: a working modem is not parked for an unscored spare (Ethernet with carrier, no score) ---"
reset_state; dsgw_env; rm -rf "$WORK/paths"; rm -f "$WORK"/pv.* ; : > "$WORK/logger.out"; echo unclean > "$WORK/pv.ppp0"
printf '%s:ttyUSB2\n' "$LTE" > "$WORK/active"; printf 'default dev ppp0 scope link\n' > "$WORK/route"; : > "$WORK/nm.all"
for t in 1000120 1000240 1000360; do mtk limited $t; done
{ [ ! -f "$WORK/parked/$LTE" ] && ! grep -q "connection down $LTE" "$WORK/nm.all" && grep -q "daemon.warning Odoo #2358: staying on '$LTE' (ppp0) - it passes 1/3 probes and 'Wired connection 1' has no usable score" "$WORK/logger.out"; } \
    && PASS "SW-2358-17 modem kept, decision logged with the reason" || FAIL "SW-2358-17" "parked=$(ls "$WORK/parked" 2>/dev/null) $(grep 2358 "$WORK/logger.out" | tail -2)"
echo "--- SW-2358-22 N1 must-flag: the stay for an unscored spare is bounded (a healthy Ethernet is not ignored for ever) ---"
reset_state; dsgw_env; rm -rf "$WORK/paths"; rm -f "$WORK"/pv.*; echo unclean > "$WORK/pv.ppp0"; : > "$WORK/logger.out"
printf '%s:ttyUSB2\n' "$LTE" > "$WORK/active"; printf 'default dev ppp0 scope link\n' > "$WORK/route"; : > "$WORK/nm.all"
for t in 1000120 1000240 1000360 1000480 1000600 1000720 1000840 1000960 1001080 1001200 1001320 1001440 1001560 1001680 1001800 1001920 1002040 1002160 1002280; do PATH="$WORK:$PATH" mtk limited $t; done
{ grep -q "connection up Wired connection 1" "$WORK/nm.all" && grep -q "stay limit reached, trying 'Wired connection 1'" "$WORK/logger.out"; } \
    && PASS "SW-2358-22 after 1800 s of stays the spare gets one verified switch, logged" || FAIL "SW-2358-22" "stays=$(grep -c 'staying on' "$WORK/logger.out") $(tr '\n' ';' < "$WORK/nm.all" | cut -c1-160)"
echo "--- SW-2358-18 must-not-flag: a DEAD modem is still left for the unscored spare ---"
reset_state; rm -rf "$WORK/paths"; rm -f "$WORK"/pv.*; echo dead > "$WORK/pv.ppp0"; : > "$WORK/nm.all"
for t in 1000120 1000240 1000360; do mtk limited $t; done
{ [ -f "$WORK/parked/$LTE" ] && grep -q "connection up Wired connection 1" "$WORK/nm.all"; } && PASS "SW-2358-18 dead modem (0/3) parked, Ethernet tried" || FAIL "SW-2358-18" "parked=$(ls "$WORK/parked" 2>/dev/null) $(tr '\n' ';' < "$WORK/nm.all" | cut -c1-200)"
echo "--- SW-2358-19 F4: at the park-window end the modem is probed fresh, not read from a 600 s old cache ---"
dsgw_prep dead; echo dead > "$WORK/pv.ppp0"; : > "$WORK/nm.all"
mtk limited 1001100
grep -q "connection up Wired connection 1" "$WORK/nm.all" && PASS "SW-2358-19 the modem died since the cache: fresh probe 0/3 is not better than 0/3, Ethernet tried" || FAIL "SW-2358-19" "$(tr '\n' ';' < "$WORK/nm.all" | cut -c1-200)"
echo "--- SW-2358-20 F5: a healed Ethernet is not kept waiting ---"
dsgw_prep dead; mtk limited 1001100; : > "$WORK/nm.all"
mtk limited 1001700
grep -q "connection up Wired connection 1" "$WORK/nm.all" && PASS "SW-2358-20a held once (stale-score cap 900 s, extension = one 600 s window), tried again at 1001700" || FAIL "SW-2358-20a" "$(tr '\n' ';' < "$WORK/nm.all" | cut -c1-200)"
dsgw_prep dead; : > "$WORK/nm.all"
mtk full 1001100
grep -q "connection up Wired connection 1" "$WORK/nm.all" && PASS "SW-2358-20b the modem is NM-full: the Ethernet gets its base window only" || FAIL "SW-2358-20b" "$(tr '\n' ';' < "$WORK/nm.all" | cut -c1-200)"
echo "--- SW-2358-21 F6: a 1-attempt cached score of the current rung is not compared with a 3-attempt stored score ---"
printf 'home-wifi\n' > "$WORK/scan-home"
swtest dead unclean; rm -f "$WORK/parked/home-wifi"; echo 2 > "$WORK/state"; : > "$WORK/nm.all"
mkdir -p "$WORK/paths"; printf '{"iface":"ppp0","verdict":"clean","ok":1,"of":1,"ms_median":9,"reason":"failover 1-attempt","at":1000600}\n' > "$WORK/paths/ppp0.json"; echo 1000600 > "$WORK/paths/ppp0.ts"
echo dead > "$WORK/pv.ppp0"
PATH="$WORK:$PATH" NM_SCAN="$WORK/scan-home" tick limited "$WORK/two-rungs" 1000600
grep -q "connection up home-wifi" "$WORK/nm.all" && PASS "SW-2358-21 like-for-like: fresh 3-attempt probe (0/3) is not better than 0/3, previous rung tried" || FAIL "SW-2358-21" "$(tr '\n' ';' < "$WORK/nm.all" | cut -c1-200)"
rm -f "$WORK"/pv.*; printf 'Wired connection 1:end0\n' > "$WORK/active"; printf 'default dev end0 scope link\n' > "$WORK/route"; rm -rf "$WORK/paths"

echo "--- DSGW: Ethernet back and full -> stays, nothing is switched back and forth ---"
reset_state; dsgw_env
printf '%s:ttyUSB2\n' "$LTE" > "$WORK/active"; printf 'default dev ppp0 scope link\n' > "$WORK/route"
mkdir -p "$WORK/parked"; echo 1000500 > "$WORK/parked/Wired connection 1"; : > "$WORK/booted"
mtick full 1000600
printf 'Wired connection 1:end0\n' > "$WORK/active"; printf 'default dev end0 scope link\n' > "$WORK/route"
mtick full 1000720
[ "$(parked_count)" = "0" ] && [ ! -f "$WORK/state.switch" ] && ! grep -q "connection up $LTE" "$WORK/nm.log" && PASS "verified full: switch record cleared, modem left alone" || FAIL "stay on Ethernet" "$(tr '\n' ';' < "$WORK/nm.log")"
[ "$(probed)" = "1" ] && PASS "the verifying tick asked NM for a FRESH verdict (the cache may still describe the modem)" || FAIL "fresh verdict after a switch" "probes=$(probed)"
mtick full 1000840
[ "$(probed)" = "0" ] && PASS "and the next healthy tick is free again (no probe)" || FAIL "healthy is free after verification" "probes=$(probed)"

echo "--- DSGW: status carries the modem state for ga_manager ---"
reset_state; dsgw_env
mtick full 1000120 "$WORK/dev-modem-ok"
if jq -e '.modem.present==true and .modem.registered==true and .modem.bearer_up==false and .modem.iface=="ppp0" and .modem.tech=="lte" and .modem.signal==64 and .modem.operator=="TestNet"' "$WORK/status.json" >/dev/null 2>&1
then PASS "present, registered, bearer down, interface, tech, signal, operator"; else FAIL "modem block" "$(cat "$WORK/status.json")"; fi
grep -q "000000000000000" "$WORK/status.json" && FAIL "no identifiers in the status" "IMEI leaked" || PASS "no IMEI / ICCID / number in the status file"
mtick full 1000240
jq -e '.modem.bearer_up==true and .modem.registered==true' "$WORK/status.json" >/dev/null 2>&1 && PASS "bearer up when NM says the modem device is connected" || FAIL "bearer_up" "$(cat "$WORK/status.json")"
MM_OUT="$WORK/mm-nosim" NM_DEVICES="$WORK/dev-no-sim" tick full "$WORK/dsgw-profiles" 1000360
jq -e '.modem.present==true and .modem.registered==false and .modem.state=="failed" and .modem.failed_reason=="sim-missing"' "$WORK/status.json" >/dev/null 2>&1 && PASS "SIM missing: present, not registered, reason carried" || FAIL "sim-missing block" "$(cat "$WORK/status.json")"
MM_OUT="$WORK/mm-none" NM_DEVICES="$WORK/dev-no-modem" tick full "$WORK/dsgw-profiles" 1000480
jq -e '.modem.present==false and .modem.registered==false and .modem.bearer_up==false' "$WORK/status.json" >/dev/null 2>&1 && PASS "no modem at all: present=false" || FAIL "absent modem block" "$(cat "$WORK/status.json")"
# 2026-12-13, DUT2 in Germany: ModemManager said "gsm" for a Cat-M1 link and the SIM
# roamed on every network. The real radio comes from the extended signal values.
cat > "$WORK/mm-roam" <<'MM'
modem.generic.state                      : connected
modem.generic.state-failed-reason        : --
modem.3gpp.operator-name                 : Vodafone.de
modem.3gpp.operator-code                 : 26202
modem.3gpp.registration-state            : roaming
modem.generic.access-technologies.value[1] : gsm
modem.generic.signal-quality.value       : 40
modem.signal.refresh.rate                : 30
modem.signal.lte.rsrq                    : -14.00
modem.signal.lte.rsrp                    : -113.00
MM
MM_OUT="$WORK/mm-roam" NM_DEVICES="$WORK/dev-modem-up" tick full "$WORK/dsgw-profiles" 1000600
jq -e '.modem.roaming==true and .modem.operator_code=="26202" and .modem.rat=="lte" and .modem.lte_rsrp==-113 and .modem.lte_rsrq==-14 and .modem.tech=="gsm"' "$WORK/status.json" >/dev/null 2>&1 \
  && PASS "roaming, network code and the real radio (lte from the signal values, ModemManager's 'gsm' kept as reported)" || FAIL "roaming/rat block" "$(cat "$WORK/status.json")"
! grep -q -- "--signal-setup" "$WORK/nm.log" && PASS "signal polling already on: not set up again" || FAIL "signal setup repeated" "$(grep -- --signal-setup "$WORK/nm.log")"
sed 's/^modem.signal.refresh.rate .*/modem.signal.refresh.rate                : 0/; /^modem.signal.lte/d; s/^modem.3gpp.registration-state .*/modem.3gpp.registration-state            : home/' "$WORK/mm-roam" > "$WORK/mm-home"
printf 'modem.signal.gsm.rssi                    : -71.00\n' >> "$WORK/mm-home"; : > "$WORK/nm.log"
rm -f "$WORK/state.sigsetup"   # a new boot: the once-per-boot record lives under /run
MM_OUT="$WORK/mm-home" NM_DEVICES="$WORK/dev-modem-up" tick full "$WORK/dsgw-profiles" 1000720
jq -e '.modem.roaming==false and .modem.rat=="gsm" and .modem.lte_rsrp==null' "$WORK/status.json" >/dev/null 2>&1 && PASS "home network on 2G: roaming false, rat gsm, no LTE values" || FAIL "home/gsm block" "$(cat "$WORK/status.json")"
grep -q -- "--signal-setup=60" "$WORK/nm.log" && PASS "signal polling off: switched on (a ModemManager setting, nothing written to the modem)" || FAIL "signal setup missing" "$(tr '\n' ';' < "$WORK/nm.log")"
: > "$WORK/nm.log"; MM_OUT="$WORK/mm-home" NM_DEVICES="$WORK/dev-modem-up" tick full "$WORK/dsgw-profiles" 1000840
! grep -q -- "--signal-setup" "$WORK/nm.log" && PASS "signal setup at most once per boot (no call, no warning on every tick)" || FAIL "signal setup repeated" "$(grep -- --signal-setup "$WORK/nm.log")"
# A malformed value from mmcli must never make the hand-built JSON invalid (review 2026-12-13).
sed 's/^modem.signal.lte.rsrp .*/modem.signal.lte.rsrp : -113 dBm/; s/^modem.signal.lte.rsrq .*/modem.signal.lte.rsrq : 0123/' "$WORK/mm-roam" > "$WORK/mm-bad"
MM_OUT="$WORK/mm-bad" NM_DEVICES="$WORK/dev-modem-up" tick full "$WORK/dsgw-profiles" 1000960
jq -e '.modem.lte_rsrp==null and .modem.lte_rsrq==null and .modem.roaming==true' "$WORK/status.json" >/dev/null 2>&1 \
  && PASS "malformed signal values become null, the status file stays valid JSON" || FAIL "malformed values" "$(cat "$WORK/status.json")"

echo "--- DSGW: the APN is configuration (file > board default > auto) ---"
reset_state; dsgw_env
printf 'apn.test.invalid\n' > "$WORK/apn-file"; : > "$WORK/apn-have"
GA_LTE_APN_FILE="$WORK/apn-file" NM_APN="$WORK/apn-have" mtick full 1000120 "$WORK/dev-modem-ok"
grep -q "connection modify $LTE gsm.apn apn.test.invalid gsm.auto-config no" "$WORK/nm.log" && PASS "APN from the boot-partition file is applied to the profile" || FAIL "apn from file" "$(tr '\n' ';' < "$WORK/nm.log")"
printf 'apn.test.invalid\n' > "$WORK/apn-have"
GA_LTE_APN_FILE="$WORK/apn-file" NM_APN="$WORK/apn-have" mtick full 1000240 "$WORK/dev-modem-ok"
! grep -q "connection modify" "$WORK/nm.log" && PASS "unchanged APN: no rewrite, no re-dial (idempotent)" || FAIL "apn idempotent" "$(tr '\n' ';' < "$WORK/nm.log")"
printf 'bad apn;rm -rf /\n' > "$WORK/apn-file"
GA_LTE_APN_FILE="$WORK/apn-file" NM_APN="$WORK/apn-have" mtick full 1000360 "$WORK/dev-modem-ok"
grep -q "gsm.auto-config yes" "$WORK/nm.log" && ! grep -q "rm -rf" "$WORK/nm.log" && PASS "an invalid file is ignored, never passed to nmcli; falls to auto" || FAIL "invalid apn ignored" "$(tr '\n' ';' < "$WORK/nm.log")"
rm -f "$WORK/apn-file"; : > "$WORK/apn-have"
GA_LTE_APN_DEFAULT=iot.board.invalid NM_APN="$WORK/apn-have" mtick full 1000480 "$WORK/dev-modem-ok"
grep -q "gsm.apn iot.board.invalid" "$WORK/nm.log" && PASS "no file: the board default (GA_LTE_APN_DEFAULT) is used" || FAIL "board default apn" "$(tr '\n' ';' < "$WORK/nm.log")"
printf '%s:ttyUSB2\n' "$LTE" > "$WORK/active"
printf 'apn.test.invalid\n' > "$WORK/apn-file"; : > "$WORK/apn-have"
GA_LTE_APN_FILE="$WORK/apn-file" NM_APN="$WORK/apn-have" mtick full 1000600
grep -q "connection up $LTE" "$WORK/nm.log" && PASS "a profile that is up is re-dialled so the new APN takes effect" || FAIL "re-dial on apn change" "$(tr '\n' ';' < "$WORK/nm.log")"
printf 'Wired connection 1:end0\n' > "$WORK/active"; dsgw_off

echo "--- iHost: a gsm profile is still a rung, nothing modem-related runs (must stay as it was) ---"
reset_state; dsgw_off
printf 'Wired connection 1:eth0\n' > "$WORK/active"; printf 'default dev eth0 scope link\n' > "$WORK/route"
printf '1\n' > "$WORK/sys/eth0/carrier"
# eth0 is the only path with a default route, its probe is dead too (D1+D3 hands over to the rung logic)
for t in 1000120 1000240 1000360; do PROBE_VERDICT=dead NM_DEVICES="$WORK/dev-no-modem" MM_OUT="$WORK/mm-reg" tick limited "$WORK/dsgw-profiles" $t; done
[ -f "$WORK/parked/Wired connection 1" ] && [ "$(parkfile 'Wired connection 1')" = "1001260" ] && grep -q "connection up $LTE" "$WORK/nm.all" \
    && PASS "iHost: the gsm profile is a spare as before, the park uses the normal 900 s cooldown" || FAIL "iHost unchanged" "parked=$(ls "$WORK/parked" 2>/dev/null) until=$(parkfile 'Wired connection 1')"
! grep -q "^mmcli" "$WORK/nm.all" && ! grep -qE "gsm.apn|DEVICE,TYPE,STATE" "$WORK/nm.all" && ! grep -q '"modem"' "$WORK/status.json" \
    && PASS "iHost: no mmcli, no APN write, no device query, no modem key in the status file" || FAIL "iHost inert" "$(grep -E 'mmcli|gsm.apn|DEVICE,TYPE' "$WORK/nm.all" | head -3) $(cat "$WORK/status.json")"
printf '0\n' > "$WORK/sys/eth0/carrier"
printf 'home-wifi:wlan0\n' > "$WORK/active"; printf 'default dev wlan0 scope link\n' > "$WORK/route"

echo "--- DSGW image wiring: board file, NM profile and ladder agree (reachability, not just logic) ---"
DSGW_OVL="$ROOT/buildroot-dsgw210/board/dusun/dsgw210/rootfs-overlay"
KEYF="$DSGW_OVL/usr/lib/NetworkManager/system-connections/dsgw210-lte.nmconnection"
BCONF="$DSGW_OVL/usr/share/ga-board.conf"
[ -r "$KEYF" ] && [ -r "$BCONF" ] || { FAIL "DSGW image files exist" "missing $KEYF or $BCONF"; }
KEY_ID=$(sed -n 's/^id=//p' "$KEYF" | head -1)
BC_PROFILE=$(env -u GA_LTE_PROFILE sh -c '. "$1"; echo "$GA_LTE_PROFILE"' _ "$BCONF")
[ -n "$KEY_ID" ] && [ "$KEY_ID" = "$BC_PROFILE" ] && PASS "GA_LTE_PROFILE in ga-board.conf is the id= of the shipped NM profile ('$KEY_ID')" || FAIL "profile name coupling" "keyfile id='$KEY_ID' board file='$BC_PROFILE'"
[ "$(env -u GA_BUILTIN_MODEM sh -c '. "$1"; echo "$GA_BUILTIN_MODEM"' _ "$BCONF")" = 1 ] && PASS "the DSGW board file turns the built-in modem on" || FAIL "GA_BUILTIN_MODEM set on the DSGW" "not 1"
! grep -qE '^apn=' "$KEYF" && grep -q '^auto-config=true' "$KEYF" && PASS "the shipped profile pins no APN and auto-configures from the SIM" || FAIL "no pinned APN in the image" "$(grep -nE '^apn=|^auto-config' "$KEYF")"
reset_state
printf 'Wired connection 1:end0\n' > "$WORK/active"; printf 'default dev end0 scope link\n' > "$WORK/route"
NM_IFACE=end0 NM_DEVICES="$WORK/dev-modem-ok" MM_OUT="$WORK/mm-reg" tick full "$WORK/dsgw-profiles" 1000120
# the real board file, no GA_BUILTIN_MODEM in the environment: the ladder must pick it up itself
: > "$WORK/nm.log"
env -u GA_BUILTIN_MODEM NM_LOG="$WORK/nm.log" NM_CACHED="$WORK/cached" NM_FORCED="$WORK/forced" NM_ACTIVE="$WORK/active" NM_PROFILES="$WORK/dsgw-profiles" \
    IP_ROUTE="$WORK/route" NM_SCAN="$WORK/scan-two" NM_IFACE=end0 NM_DEVICES="$WORK/dev-modem-ok" GA_MMCLI="$WORK/mmcli" MM_OUT="$WORK/mm-reg" \
    GA_BOARD_CONF="$BCONF" GA_LTE_APN_FILE="$WORK/no-apn-file" GA_LADDER_RESCAN_WAIT_S=0 GA_LADDER_TRIED_DIR="$WORK/tried" \
    GA_NMCLI="$WORK/nmcli" GA_IP="$WORK/ip" GA_LADDER_SYS_NET="$WORK/sys" GA_LADDER_STATE="$WORK/state" GA_LADDER_BOOT_MARK="$WORK/booted" \
    GA_LADDER_PARK_DIR="$WORK/parked" GA_LADDER_STATUS="$WORK/status.json" GA_SHARE_PUBLISH="$ROOT/buildroot-external/rootfs-overlay/usr/libexec/ga-share-publish" \
    GA_SHARE_STAGE_DIR="$WORK/stage" GA_LADDER_NOW=1000240 GA_LADDER_RECHECK=0 sh "$LADDER" >/dev/null 2>&1
jq -e '.modem.present==true' "$WORK/status.json" >/dev/null 2>&1 && PASS "run with the REAL DSGW board file only: the status carries the modem object" || FAIL "board file reaches the ladder" "$(cat "$WORK/status.json")"

echo "--- DSGW: SIM inserted after boot -> modem power-cycle (Odoo #2176) ---"
# Measured on DUT2 2026-11-18: BG96 SIM detection is off (QSIMDET 0,0), ModemManager
# keeps the modem failed/sim-missing until the modem is power-cycled.
reset_state; rm -f "$WORK/state.simmissing"; dsgw_env
export GA_MODEM_RESET_PORT="$WORK/at-port" GA_LADDER_SIM_GRACE_S=180 GA_LADDER_SIM_RESET_EVERY_S=1800 GA_LADDER_SIM_RESET_MAX=2
stick() { : > "$WORK/at-port"; MM_OUT="${2:-$WORK/mm-nosim}" NM_DEVICES="$WORK/dev-no-sim" tick full "$WORK/dsgw-profiles" "$1"; }
wrote() { grep -q 'AT+CFUN=1,1' "$WORK/at-port" 2>/dev/null; }
stick 2000000; ! wrote && [ -s "$WORK/state.simmissing" ] && PASS "sim-missing inside the grace period: no reset, first sighting recorded" || FAIL "grace" "$(cat "$WORK/at-port" "$WORK/state.simmissing" 2>&1)"
stick 2000200; wrote && PASS "sim-missing past the grace period: AT+CFUN=1,1 written to the reset port" || FAIL "reset after grace" "$(cat "$WORK/state.simmissing" 2>&1)"
stick 2000400; ! wrote && PASS "no second reset inside SIM_RESET_EVERY_S" || FAIL "rate limit" "reset repeated"
stick 2002100; wrote && PASS "second reset after SIM_RESET_EVERY_S" || FAIL "second reset" "$(cat "$WORK/state.simmissing" 2>&1)"
stick 2004000; ! wrote && grep -q giveup "$WORK/state.simmissing" && PASS "cap reached (SIM_RESET_MAX=2): no third reset, give-up recorded" || FAIL "cap" "$(cat "$WORK/state.simmissing" 2>&1)"
stick 2006000; ! wrote && PASS "after give-up: still no reset" || FAIL "give-up holds" "reset after give-up"
stick 2006100 "$WORK/mm-reg"; [ ! -e "$WORK/state.simmissing" ] && ! wrote && PASS "SIM read again (registered): record cleared, no reset" || FAIL "clear on recovery" "$(cat "$WORK/state.simmissing" 2>&1)"
unset GA_MODEM_RESET_PORT; rm -f "$WORK/state.simmissing"
stick 2010000; stick 2010200; ! wrote && PASS "no reset port configured: nothing written (logged instead)" || FAIL "no port" "wrote without a port"
export GA_MODEM_RESET_PORT="$WORK/at-port"; rm -f "$WORK/state.simmissing"; dsgw_off
stick 2020000; stick 2020200; ! wrote && [ ! -e "$WORK/state.simmissing" ] && PASS "iHost (no built-in modem): never resets" || FAIL "iHost inert" "$(cat "$WORK/at-port" 2>&1)"
unset GA_MODEM_RESET_PORT GA_LADDER_SIM_GRACE_S GA_LADDER_SIM_RESET_EVERY_S GA_LADDER_SIM_RESET_MAX
grep -q 'GA_MODEM_RESET_PORT:=/dev/lte-ppp' "$BCONF" && PASS "the DSGW board file names the reset port (/dev/lte-ppp = USB interface 03)" || FAIL "board reset port" "missing in $BCONF"


# ── D2 per-path probe (Odoo #2201): REPORT ONLY ─────────────────────────────
rm -rf "$WORK/paths" "$WORK/parked" "$WORK/state"*; : > "$WORK/probe.log"
printf 'default dev wlan0 scope link\n' > "$WORK/route"; printf 'home-wifi:wlan0\n' > "$WORK/active"
PROBE_VERDICT=dead run full full "$WORK/two-rungs" 1000000
if grep -q '"paths":\[{"iface":"wlan0","verdict":"dead"' "$WORK/status.json"; then PASS "D2: ga-uplink.json carries the per-path result (paths[])"; else FAIL "D2 paths in status" "$(cat "$WORK/status.json")"; fi
if [ "$(parked_count)" = 0 ] && ! grep -q "connection up\|connection down\|autoconnect no" "$WORK/nm.log"; then PASS "D2 is report-only: a dead path probe with NM 'full' parks and switches NOTHING"; else FAIL "D2 report-only" "$(cat "$WORK/nm.log")"; fi
[ "$(probed)" = 0 ] && PASS "D2 does not add an NM connectivity probe on a healthy device" || FAIL "D2 extra NM probe" "$(probed)"
: > "$WORK/probe.log"; run full full "$WORK/two-rungs" 1000300
[ ! -s "$WORK/probe.log" ] && PASS "D2: not due again 300 s later (every 600 s)" || FAIL "D2 cadence" "$(cat "$WORK/probe.log")"
run full full "$WORK/two-rungs" 1000600
grep -qx wlan0 "$WORK/probe.log" && PASS "D2: probed again after 600 s" || FAIL "D2 re-probe" "$(cat "$WORK/probe.log")"
# metered: the SIM dongle's Wi-Fi (connection named GA-<digits>) only every 1800 s
rm -rf "$WORK/paths"; : > "$WORK/probe.log"
NM_CONN=GA-4392 run full full "$WORK/two-rungs" 2000000
NM_CONN=GA-4392 run full full "$WORK/two-rungs" 2000600
NM_CONN=GA-4392 run full full "$WORK/two-rungs" 2001200
[ "$(grep -c . "$WORK/probe.log")" = 1 ] && PASS "D2: the SIM dongle path is probed once in 1200 s (not every 600 s)" || FAIL "D2 metered cadence" "$(grep -c . "$WORK/probe.log") probes"
NM_CONN=GA-4392 run full full "$WORK/two-rungs" 2001800
[ "$(grep -c . "$WORK/probe.log")" = 2 ] && PASS "D2: ...and again after 1800 s" || FAIL "D2 metered re-probe" "$(grep -c . "$WORK/probe.log") probes"
grep -q '"connection":"GA-4392"' "$WORK/status.json" && PASS "D2: each path names its connection" || FAIL "D2 connection name" "$(cat "$WORK/status.json")"
# Odoo #2385 F-F: the dongle profile the image REALLY creates is `openstick-auto` (ga-openstick-autoconnect), not GA-<digits>.
# The expectation is read from the live producer (working-method rules 7/51), never typed in here.
_cn=$(sed -n 's/^CONN_NAME="\(.*\)"$/\1/p' "$ROOT/buildroot-ihost/rootfs-overlay/usr/sbin/ga-openstick-autoconnect" | head -1)
if [ -z "$_cn" ]; then FAIL "F-F the dongle profile name could not be read from ga-openstick-autoconnect" "CONN_NAME= not found (the extraction must not skip)"; else
rm -rf "$WORK/paths"; : > "$WORK/probe.log"
NM_CONN="$_cn" run full full "$WORK/two-rungs" 2000000
NM_CONN="$_cn" run full full "$WORK/two-rungs" 2000600
NM_CONN="$_cn" run full full "$WORK/two-rungs" 2001200
[ "$(grep -c . "$WORK/probe.log")" = 1 ] && PASS "D2 F-F: the REAL dongle profile '$_cn' is probed once in 1200 s (metered cadence)" || FAIL "D2 F-F the real dongle profile is probed on the 600 s cadence" "$(grep -c . "$WORK/probe.log") probes"
fi
# must-not-flag: a customer Wi-Fi, the install Wi-Fi and a look-alike name keep the normal cadence (the metered test is by NAME). "DSGW-210 LTE"
# is pinned only to show F-F did not touch the modem rung; its own cadence is finding F-C (matrix/known-findings.txt) and may change with that fix.
for _nm in home-wifi GreenAutarky-Install "DSGW-210 LTE" "GA-Guest" openstick-auto-2; do
  rm -rf "$WORK/paths"; : > "$WORK/probe.log"
  NM_CONN="$_nm" run full full "$WORK/two-rungs" 2000000; NM_CONN="$_nm" run full full "$WORK/two-rungs" 2000600
  [ "$(grep -c . "$WORK/probe.log")" = 2 ] && PASS "D2 F-F must-not-flag: '$_nm' is not metered (probed every 600 s)" || FAIL "D2 F-F '$_nm' wrongly metered" "$(grep -c . "$WORK/probe.log") probes in 600 s"
done


# ── D1+D3 failover eth0 > Wi-Fi by path probe, route metric only (Odoo #2201) ─
echo "--- failover: Ethernet + dongle Wi-Fi both up (K181 layout) ---"
fo_reset() { rm -rf "$WORK/paths" "$WORK/parked" "$WORK"/state* "$WORK"/pv.* "$WORK/hist"; : > "$WORK/nm.all"
  printf 'default via 192.0.2.1 dev eth0 proto dhcp metric 100\ndefault via 192.0.2.65 dev wlan0 proto dhcp metric 600\n' > "$WORK/route"
  printf 'Wired connection 1:eth0\nGA-4392:wlan0\n' > "$WORK/active"; printf '1\n' > "$WORK/sys/eth0/carrier"
  printf 'Wired connection 1:802-3-ethernet:yes\nGA-4392:802-11-wireless:yes\n' > "$WORK/fo-profiles"; }
fotick() { tick full "$WORK/fo-profiles" "$1"; }
pv() { echo "$2" > "$WORK/pv.$1"; }
demoted() { grep -q "device modify eth0 ipv4.route-metric 20000" "$WORK/nm.all"; }
restored() { grep -q "device reapply eth0" "$WORK/nm.all"; }
nodown() { ! grep -q "connection down\|autoconnect no" "$WORK/nm.all"; }

fo_reset; pv eth0 clean; pv wlan0 clean
for t in 1000000 1000120 1000240 1000360 1000480 1000600; do fotick $t; done
! demoted && ! restored && nodown && PASS "FO-01 two healthy paths, 6 ticks: no switch, nothing down (green)" || FAIL "FO-01" "$(tr '\n' ';' < "$WORK/nm.all")"

fo_reset; pv eth0 dead; pv wlan0 clean; fotick 1000000
demoted && nodown && PASS "FO-02 eth0 link up + internet dead, Wi-Fi clean: eth0 DEMOTED by metric (2 strikes), never taken down" || FAIL "FO-02" "$(tr '\n' ';' < "$WORK/nm.all")"
grep -q '"last_switch":{"seq":[0-9]*,"from":"eth0","to":"wlan0"' "$WORK/status.json" && grep -q '"eth_demoted":true' "$WORK/status.json" \
  && PASS "FO-03 the switch is published (last_switch from/to/reason/probes, eth_demoted)" || FAIL "FO-03" "$(cat "$WORK/status.json")"

fo_reset; pv eth0 dead; pv wlan0 dead; fotick 1000000
! demoted && PASS "FO-04 eth0 dead and Wi-Fi dead too: stay on eth0 (never switch to a path that is not clean)" || FAIL "FO-04" "$(tr '\n' ';' < "$WORK/nm.all")"
fo_reset; pv eth0 unclean; pv wlan0 clean; fotick 1000000
demoted && PASS "FO-05 'unclean' (loss/slow/portal) counts like dead: switch to the clean path" || FAIL "FO-05" "$(tr '\n' ';' < "$WORK/nm.all")"

# Odoo #2385 F-D (regression against 1.6.1): Ethernet AND the Wi-Fi dead behind one router, the dongle healthy. The old
# "no clean alternative" branch of failover_tick said "decided" (return 0), so the rung logic - the only code that can bring the
# dongle up - never ran and the device stayed on the dead cable for ever.
fo_reset
printf 'Wired connection 1:802-3-ethernet:yes\nhome-wifi:802-11-wireless:yes\nopenstick-auto:802-11-wireless:yes\n' > "$WORK/fo3-profiles"
printf 'Wired connection 1:eth0\nhome-wifi:wlan0\n' > "$WORK/active"
pv eth0 dead; pv wlan0 dead
for t in 1000000 1000120 1000240; do tick limited "$WORK/fo3-profiles" $t; done
grep -q "connection up openstick-auto" "$WORK/nm.all" && ! demoted && PASS "FO-04b F-D: eth0 AND Wi-Fi dead, dongle spare: the rung logic runs and brings the dongle up (no metric demotion)" \
  || FAIL "FO-04b F-D (the device stays on the dead cable)" "$(tr '\n' ';' < "$WORK/nm.all")"
# must-not-flag: a clean alternative is still handled by the metric alone - no rung logic, nothing parked or taken down
fo_reset; pv eth0 dead; pv wlan0 clean; for t in 1000000 1000120 1000240; do fotick $t; done
demoted && nodown && [ "$(parked_count)" = 0 ] && PASS "FO-04c F-D must-not-flag: eth0 dead + clean Wi-Fi is still a pure metric demotion (nothing parked, nothing down)" || FAIL "FO-04c" "$(tr '\n' ';' < "$WORK/nm.all")"
printf 'Wired connection 1:eth0\nGA-4392:wlan0\n' > "$WORK/active"

# F-D, second route: Ethernet already DEMOTED (clean Wi-Fi), then the router behind both dies
fo_reset; pv eth0 dead; pv wlan0 clean; fotick 1000000
printf 'default via 192.0.2.65 dev wlan0 proto dhcp metric 600\ndefault via 192.0.2.1 dev eth0 proto dhcp metric 20000\n' > "$WORK/route"
printf 'Wired connection 1:802-3-ethernet:yes\nhome-wifi:802-11-wireless:yes\nopenstick-auto:802-11-wireless:yes\n' > "$WORK/fo3-profiles"
printf 'Wired connection 1:eth0\nhome-wifi:wlan0\n' > "$WORK/active"
pv wlan0 dead; printf '{"iface":"wlan0","verdict":"dead"}\n' > "$WORK/paths/wlan0.json"
for t in 1000120 1000240 1000360 1000480 1000600 1000720 1000840 1000960; do tick limited "$WORK/fo3-profiles" $t; done   # the dead cable is itself a candidate first: it is tried, fails verification, is barred
grep -q "connection up openstick-auto" "$WORK/nm.all" && PASS "FO-04g F-D demoted branch: eth0 demoted, then the Wi-Fi dies too: the dongle is brought up" || FAIL "FO-04g F-D (demoted branch stays for ever)" "$(grep -c . "$WORK/nm.all") nm lines"
printf 'Wired connection 1:eth0\nGA-4392:wlan0\n' > "$WORK/active"; rm -rf "$WORK/tried"

# must-not-flag for the demoted branch: the fallback IS clean (Ethernet dead, Wi-Fi fine) - no hand-over, the rung logic must not run
# (kills the mutant "the demoted branch always hands over": NM says limited, so a rung logic that ran would strike, park and switch)
fo_reset; pv eth0 dead; pv wlan0 clean; fotick 1000000
printf 'default via 192.0.2.65 dev wlan0 proto dhcp metric 600\ndefault via 192.0.2.1 dev eth0 proto dhcp metric 20000\n' > "$WORK/route"
printf 'Wired connection 1:802-3-ethernet:yes\nhome-wifi:802-11-wireless:yes\nopenstick-auto:802-11-wireless:yes\n' > "$WORK/fo3-profiles"
printf 'Wired connection 1:eth0\nhome-wifi:wlan0\n' > "$WORK/active"
for t in 1000120 1000240 1000360 1000480 1000600 1000720; do tick limited "$WORK/fo3-profiles" $t; done
nodown && [ "$(parked_count)" = 0 ] && ! grep -q "connection up" "$WORK/nm.all" && grep -q '"strikes":0' "$WORK/status.json" \
  && PASS "FO-04h F-D must-not-flag (demoted branch): eth0 demoted, Wi-Fi CLEAN: no hand-over in 6 ticks (nothing parked, down or brought up)" \
  || FAIL "FO-04h" "$(grep -v '^-t -f\|^-g' "$WORK/nm.all" | tr '\n' ';' | cut -c1-300)"
printf 'Wired connection 1:eth0\nGA-4392:wlan0\n' > "$WORK/active"; rm -rf "$WORK/tried"

# the fallback that carries the device is re-probed every 300 s - but a METERED SIM path keeps its 1800 s cadence (a dead cable that stays
# demoted for hours must not turn the dongle into a probe every 5 minutes; found by the matrix once F-D could reach this branch)
for _c in home-wifi openstick-auto; do
  fo_reset; pv eth0 dead; pv wlan0 clean; NM_CONN=$_c fotick 1000000; : > "$WORK/probe.log"
  printf 'default via 192.0.2.65 dev wlan0 proto dhcp metric 600\ndefault via 192.0.2.1 dev eth0 proto dhcp metric 20000\n' > "$WORK/route"
  for t in 1000300 1000600 1000900 1001200 1001500; do NM_CONN=$_c fotick $t; done
  _n=$(grep -c '^wlan0$' "$WORK/probe.log")
  if [ "$_c" = home-wifi ]; then [ "$_n" -ge 4 ] && PASS "FO-04d the demoted-Ethernet fallback '$_c' is re-probed every 300 s ($_n probes in 1500 s)" || FAIL "FO-04d" "$_n probes"
  else [ "$_n" = 0 ] && PASS "FO-04e F-F the metered dongle '$_c' carrying the device is NOT probed inside 1800 s (0 probes in 1500 s)" || FAIL "FO-04e metered fallback probed on the 300 s cadence" "$_n probes"
  fi
done
NM_CONN=openstick-auto fotick 1001800; [ "$(grep -c '^wlan0$' "$WORK/probe.log")" = 1 ] && PASS "FO-04f ...and once after 1800 s" || FAIL "FO-04f" "$(grep -c '^wlan0$' "$WORK/probe.log")"

echo "--- failover: return to eth0 with hysteresis, no ping-pong ---"
fo_reset; pv eth0 dead; pv wlan0 clean; fotick 1000000
printf 'default via 192.0.2.65 dev wlan0 proto dhcp metric 600\ndefault via 192.0.2.1 dev eth0 proto dhcp metric 20000\n' > "$WORK/route"
pv eth0 clean; fotick 1000120
! restored && PASS "FO-06 one clean eth0 probe: NOT yet back (hysteresis)" || FAIL "FO-06" "restored after 1 probe"
fotick 1000240
! restored && PASS "FO-07 two clean probes but only 240 s on the fallback (< 600 s dwell): NOT yet back" || FAIL "FO-07" "restored before dwell"
pv eth0 dead; fotick 1000360; pv eth0 clean; fotick 1000480; pv eth0 dead; fotick 1000600; pv eth0 clean; fotick 1000720
! restored && PASS "FO-08 flapping eth0 (clean/dead alternating) never returns: clean count resets on every miss" || FAIL "FO-08" "ping-pong"
fotick 1000840
restored && grep -q '"last_switch":{"seq":[0-9]*,"from":"wlan0","to":"eth0"' "$WORK/status.json" && PASS "FO-09 two clean in a row after >= 600 s: back to eth0 (device reapply), switch published" || FAIL "FO-09" "$(tr '\n' ';' < "$WORK/nm.all")"

fo_reset; pv eth0 dead; pv wlan0 clean; fotick 1000000
printf 'default via 192.0.2.65 dev wlan0 proto dhcp metric 600\ndefault via 192.0.2.1 dev eth0 proto dhcp metric 20000\n' > "$WORK/route"
pv wlan0 dead; printf '{"iface":"wlan0","verdict":"dead"}\n' > "$WORK/paths/wlan0.json"; pv eth0 clean; fotick 1000120
restored && PASS "FO-10 fallback goes bad while eth0 is clean again: back at once (never stay on the worse path)" || FAIL "FO-10" "$(tr '\n' ';' < "$WORK/nm.all")"

fo_reset; pv eth0 dead; pv wlan0 clean; fotick 1000000; printf '0\n' > "$WORK/sys/eth0/carrier"
printf 'default via 192.0.2.65 dev wlan0 proto dhcp metric 600\n' > "$WORK/route"; fotick 1000120
[ ! -f "$WORK/state.failover" ] && PASS "FO-11 cable pulled while demoted: the demotion is forgotten (NM ranks the rest)" || FAIL "FO-11" "demotion kept"
printf '1\n' > "$WORK/sys/eth0/carrier"

fo_reset; pv eth0 dead; pv wlan0 clean; GA_UPLINK_FAILOVER=0 fotick 1000000
! demoted && PASS "FO-12 GA_UPLINK_FAILOVER=0: no metric switch (kill switch)" || FAIL "FO-12" "demoted with failover off"

echo "--- one radio: customer Wi-Fi and dongle Wi-Fi share wlan0 (reconnect, never a metric change) ---"
fo_reset; printf '0\n' > "$WORK/sys/eth0/carrier"
printf 'default dev wlan0 scope link\n' > "$WORK/route"; printf 'home-wifi:wlan0\n' > "$WORK/active"; pv wlan0 dead
for t in 1000120 1000240 1000360; do tick limited "$WORK/two-rungs" $t; done
! grep -q "device modify" "$WORK/nm.all" && grep -q "connection up openstick-auto" "$WORK/nm.all" && [ -f "$WORK/parked/home-wifi" ] \
  && PASS "FO-13 one radio: customer Wi-Fi dead -> parked + reconnect to the dongle, no metric change" || FAIL "FO-13" "$(tr '\n' ';' < "$WORK/nm.all")"
grep -q '"switches":\[{"seq":1,"from":"home-wifi","to":"openstick-auto","reason":"reconnect:' "$WORK/status.json" \
  && PASS "SW-02 the one-radio reconnect is a recorded switch too (switches[], seq 1)" || FAIL "SW-02" "$(cat "$WORK/status.json")"
# NetworkManager moves the route on its own between two ticks (no switch by us)
fo_reset; printf '0\n' > "$WORK/sys/eth0/carrier"; printf 'default dev wlan0 scope link\n' > "$WORK/route"
printf 'openstick-auto:wlan0\n' > "$WORK/active"; pv wlan0 clean; tick full "$WORK/two-rungs" 1000000
printf 'home-wifi:wlan0\n' > "$WORK/active"; tick full "$WORK/two-rungs" 1000120
grep -q '"switches":\[{"seq":1,"from":"openstick-auto","to":"home-wifi","reason":"observed:' "$WORK/status.json" \
  && PASS "SW-04 a switch NetworkManager made between ticks is recorded as observed" || FAIL "SW-04" "$(cat "$WORK/status.json")"
tick full "$WORK/two-rungs" 1000240
[ "$(grep -c . "$WORK/hist/switches")" = 1 ] && PASS "SW-04b no change -> no new record" || FAIL "SW-04b" "$(cat "$WORK/hist/switches")"

echo "--- switch history (gm #433 reads switches[]) ---"
fo_reset; pv eth0 dead; pv wlan0 clean; fotick 1000000
printf 'default via 192.0.2.65 dev wlan0 proto dhcp metric 600\ndefault via 192.0.2.1 dev eth0 proto dhcp metric 20000\n' > "$WORK/route"
pv wlan0 dead; printf '{"iface":"wlan0","verdict":"dead"}\n' > "$WORK/paths/wlan0.json"; pv eth0 clean; fotick 1000120
n=$(grep -o '"seq":[0-9]*' "$WORK/hist/switches" | wc -l | tr -d ' ')
grep -q '"switches":\[{"seq":1,"from":"eth0","to":"wlan0".*{"seq":2,"from":"wlan0","to":"eth0"' "$WORK/status.json" && [ "$n" = 2 ] \
  && PASS "SW-01 A->B->A between two polls: BOTH switches in switches[] with growing seq (last_switch alone loses one)" || FAIL "SW-01" "$(cat "$WORK/status.json")"
grep -q '"last_switch":{"seq":2' "$WORK/status.json" && PASS "SW-01b last_switch kept for compatibility (= newest)" || FAIL "SW-01b" "$(cat "$WORK/status.json")"
fo_reset; t=1000000
for i in 1 2 3; do pv eth0 dead; pv wlan0 clean
  printf 'default via 192.0.2.1 dev eth0 proto dhcp metric 100\ndefault via 192.0.2.65 dev wlan0 proto dhcp metric 600\n' > "$WORK/route"; GA_UPLINK_SWITCH_KEEP=3 fotick $t; t=$((t+120))
  printf 'default via 192.0.2.65 dev wlan0 proto dhcp metric 600\ndefault via 192.0.2.1 dev eth0 proto dhcp metric 20000\n' > "$WORK/route"
  pv wlan0 dead; printf '{"iface":"wlan0","verdict":"dead"}\n' > "$WORK/paths/wlan0.json"; pv eth0 clean; GA_UPLINK_SWITCH_KEEP=3 fotick $t; t=$((t+120)); done
seqs=$(grep -o '"seq":[0-9]*' "$WORK/hist/switches" | cut -d: -f2 | tr '\n' ' ')
[ "$seqs" = "4 5 6 " ] && PASS "SW-03 history bounded (keep 3 of 6), seq never reused (4 5 6)" || FAIL "SW-03" "seqs=[$seqs]"

echo "--- DSGW: modem dropped by ModemManager (invalid) while the hardware is there -> MM restart ---"
cat > "$WORK/systemctl" <<'STUB'
#!/bin/sh
echo "systemctl $*" >> "$SC_LOG"
STUB
chmod +x "$WORK/systemctl"
reset_state; rm -f "$WORK/state.modemgone" "$WORK/sc.log"; dsgw_env; : > "$WORK/hw"
export GA_MODEM_HW="$WORK/hw" GA_SYSTEMCTL="$WORK/systemctl" SC_LOG="$WORK/sc.log" GA_LADDER_MODEM_GONE_GRACE_S=120 GA_LADDER_MODEM_GONE_EVERY_S=600 GA_LADDER_MODEM_GONE_MAX=2
gtick() { : > "$WORK/sc.log"; MM_OUT="${2:-$WORK/mm-none}" NM_DEVICES="$WORK/dev-no-modem" tick full "$WORK/dsgw-profiles" "$1"; }
rs() { grep -q 'restart ModemManager' "$WORK/sc.log" 2>/dev/null; }
gtick 3000000; ! rs && [ -s "$WORK/state.modemgone" ] && PASS "modem gone inside the grace period: no restart, first sighting recorded" || FAIL "gone grace" "$(cat "$WORK/sc.log" "$WORK/state.modemgone" 2>&1)"
gtick 3000130; rs && PASS "modem gone past the grace period: ModemManager restarted" || FAIL "gone restart" "$(cat "$WORK/state.modemgone" 2>&1)"
gtick 3000300; ! rs && PASS "no second restart inside MODEM_GONE_EVERY_S" || FAIL "gone rate limit" "restarted again"
gtick 3000800; rs && PASS "second restart after MODEM_GONE_EVERY_S" || FAIL "gone second" "$(cat "$WORK/state.modemgone" 2>&1)"
gtick 3001500; ! rs && grep -q giveup "$WORK/state.modemgone" && PASS "cap reached: no third restart, give-up recorded" || FAIL "gone cap" "$(cat "$WORK/state.modemgone" 2>&1)"
gtick 3001600 "$WORK/mm-reg"; [ ! -e "$WORK/state.modemgone" ] && ! rs && PASS "modem back in ModemManager: record cleared, no restart" || FAIL "gone clear" "$(cat "$WORK/state.modemgone" 2>&1)"
rm -f "$WORK/hw"; gtick 3002000; gtick 3002200; ! rs && [ ! -e "$WORK/state.modemgone" ] && PASS "no modem hardware at all: never restarts ModemManager" || FAIL "no hw inert" "$(cat "$WORK/sc.log" 2>&1)"
: > "$WORK/hw"; dsgw_off; gtick 3003000; gtick 3003200; ! rs && PASS "iHost (no built-in modem): never restarts ModemManager" || FAIL "iHost gone inert" "$(cat "$WORK/sc.log")"
unset GA_MODEM_HW GA_SYSTEMCTL SC_LOG GA_LADDER_MODEM_GONE_GRACE_S GA_LADDER_MODEM_GONE_EVERY_S GA_LADDER_MODEM_GONE_MAX

# ── RETURN to a recovered higher-ranked Wi-Fi (Odoo #2228 F5, rc2 gate 2026-12-08) ──
# K31 failed over to the dongle, the customer Wi-Fi recovered, and the ladder
# never looked again (NM keeps an active Wi-Fi association; the dongle was full).
echo ""
echo "--- RET: return from the dongle to the recovered Wi-Fi ---"
printf 'site-wifi:802-11-wireless:yes\nopenstick-auto:802-11-wireless:yes\n' > "$WORK/ret-rungs"
printf 'site-wifi:0\nopenstick-auto:-20\n' > "$WORK/ret-prio"
printf 'site-wifi\n' > "$WORK/scan-site"; printf 'other\n' > "$WORK/scan-nosite"
printf 'openstick-auto:wlan0\n' > "$WORK/active"
ret_reset() { rm -rf "$WORK/state"* "$WORK/parked" "$WORK/tried" "$WORK/hist" "$WORK/booted"; : > "$WORK/nm.all"; }
rtick() { NM_PRIO="$WORK/ret-prio" NM_SCAN="${RSCAN:-$WORK/scan-site}" run full full "$WORK/ret-rungs" "$1"; cat "$WORK/nm.log" >> "$WORK/nm.all"; }
ret_ups() { grep -c "connection up site-wifi" "$WORK/nm.all"; }
ret_reset
T=2000000
rtick $T; rtick $((T+120)); rtick $((T+240))
[ "$(ret_ups)" = 0 ] && PASS "RET-01 in range for 3 ticks but only 240 s on the dongle: not yet (dwell)" || FAIL "RET-01" "switched early"
rtick $((T+600))
[ "$(ret_ups)" = 1 ] && PASS "RET-02 stable 4 ticks + dwell 600 s: the ladder brings the customer Wi-Fi back up" || FAIL "RET-02 no return (the F5 defect)" "$(tr '\n' ';' < "$WORK/nm.all")"
grep -q "SWITCH seq=1 from=openstick-auto to=site-wifi reason=reconnect: return:" "$WORK/hist/switches" 2>/dev/null \
  || grep -q '"from":"openstick-auto","to":"site-wifi","reason":"reconnect: return:' "$WORK/hist/switches" \
  && PASS "RET-03 the return is a recorded switch with its reason" || FAIL "RET-03" "$(cat "$WORK/hist/switches" 2>&1)"

# no flapping on a Wi-Fi that comes and goes: the stability count restarts
ret_reset
for k in 0 1 2 3 4 5 6 7; do
  if [ $((k % 2)) = 0 ]; then RSCAN="$WORK/scan-site"; else RSCAN="$WORK/scan-nosite"; fi
  rtick $((T+k*400))
done; RSCAN=
[ "$(ret_ups)" = 0 ] && PASS "RET-04 a Wi-Fi that is up/down on alternate ticks is never returned to (no flapping)" || FAIL "RET-04" "switched on a flapping Wi-Fi"

# parked rung (cooldown running) is not a candidate
ret_reset; mkdir -p "$WORK/parked"; : > "$WORK/booted"; echo $((T+99999)) > "$WORK/parked/site-wifi"
for k in 0 1 2 3 4 5; do rtick $((T+k*200)); done
[ "$(ret_ups)" = 0 ] && PASS "RET-05 a parked Wi-Fi (cooldown not over) is not returned to" || FAIL "RET-05" "returned to a parked rung"

# already on the best rung: no rescan, no switch
ret_reset; printf 'site-wifi:wlan0\n' > "$WORK/active"
for k in 0 1 2 3 4 5; do rtick $((T+k*400)); done
[ "$(ret_ups)" = 0 ] && ! grep -q "wifi rescan" "$WORK/nm.all" && PASS "RET-06 on the highest-ranked Wi-Fi: nothing probed, nothing switched" || FAIL "RET-06" "acted on the best rung"
echo "--- SW-2358-08 must-not-flag: a RETURN switch (previous rung was NM-full) still falls back ---"
ret_reset; rm -f "$WORK"/pv.*; printf 'openstick-auto:wlan0\n' > "$WORK/active"; printf 'default dev wlan0 scope link\n' > "$WORK/route"
echo dead > "$WORK/pv.wlan0"
rtick 2000000; rtick 2000120; rtick 2000240; rtick 2000600     # return switch openstick-auto -> site-wifi
echo unclean > "$WORK/pv.wlan0"; : > "$WORK/nm.all"
printf 'site-wifi:wlan0\n' > "$WORK/active"
tick limited "$WORK/ret-rungs" 2000800
grep -q "connection up openstick-auto" "$WORK/nm.all" && PASS "SW-2358-08 after a return the limited candidate is judged as before: fell back" || FAIL "SW-2358-08" "$(tr '\n' ';' < "$WORK/nm.all")"
rm -f "$WORK"/pv.*; printf 'openstick-auto:wlan0\n' > "$WORK/active"

printf 'openstick-auto:wlan0\n' > "$WORK/active"

# a failed return is undone and not repeated inside the gap
ret_reset
for k in 0 1 2 3; do rtick $((T+k*200)); done      # return at T+600 (dwell 600)
[ "$(ret_ups)" = 1 ] || FAIL "RET-07 precondition" "no return attempt"
printf 'site-wifi:wlan0\n' > "$WORK/active"
NM_PRIO="$WORK/ret-prio" run limited limited "$WORK/ret-rungs" $((T+600+120)); cat "$WORK/nm.log" >> "$WORK/nm.all"
grep -q "connection up openstick-auto" "$WORK/nm.log" && PASS "RET-07 return target not full: previous rung restored" || FAIL "RET-07" "$(cat "$WORK/nm.log")"
printf 'openstick-auto:wlan0\n' > "$WORK/active"
for k in 1 2 3 4 5 6; do rtick $((T+720+k*200)); done  # still in range, still inside the 1800 s gap / tried cooldown
[ "$(ret_ups)" = 1 ] && PASS "RET-08 no second attempt inside the gap (a broken-but-in-range Wi-Fi cannot loop)" || FAIL "RET-08" "ups=$(ret_ups)"
rtick $((T+600+1900)); rtick $((T+600+2100)); rtick $((T+600+2300))
[ "$(ret_ups)" = 2 ] && PASS "RET-09 after the gap it tries again (bounded, not abandoned)" || FAIL "RET-09" "ups=$(ret_ups)"
GA_LADDER_RETURN=0 ret_reset
for k in 0 1 2 3 4; do GA_LADDER_RETURN=0 rtick $((T+k*400)); done
[ "$(ret_ups)" = 0 ] && PASS "RET-10 GA_LADDER_RETURN=0 switches it off" || FAIL "RET-10" "returned while disabled"
printf 'home-wifi:wlan0\n' > "$WORK/active"

echo "--- RET-ETH: return to Ethernet (ETH > Wi-Fi > dongle) ---"
printf 'wired:802-3-ethernet:yes\nsite-wifi:802-11-wireless:yes\nopenstick-auto:802-11-wireless:yes\n' > "$WORK/eth-rungs"
printf 'wired:0\nsite-wifi:0\nopenstick-auto:-20\n' > "$WORK/ret-prio"
etick() { NM_IFACE=eth0 NM_PRIO="$WORK/ret-prio" NM_SCAN="$WORK/scan-nosite" run full full "$WORK/eth-rungs" "$1"; cat "$WORK/nm.log" >> "$WORK/nm.all"; }
eth_ups() { grep -c "connection up wired" "$WORK/nm.all"; }
mkdir -p "$WORK/sys/eth0"
for from in openstick-auto site-wifi; do
  ret_reset; printf '%s:wlan0\n' "$from" > "$WORK/active"
  printf '1\n' > "$WORK/sys/eth0/carrier"; printf 'default dev wlan0 scope link\n' > "$WORK/route"
  # eth0 has carrier but NO default route yet, so failover_tick leaves it to the rungs
  for k in 0 1 2 3; do etick $((T+k*200)); done
  [ "$(eth_ups)" = 1 ] && PASS "RET-ETH $from -> Ethernet: carrier stable + dwell, ladder brings the cable back" || FAIL "RET-ETH $from -> ETH (no return)" "ups=$(eth_ups)"
done
ret_reset; printf 'openstick-auto:wlan0\n' > "$WORK/active"; printf '0\n' > "$WORK/sys/eth0/carrier"
for k in 0 1 2 3 4; do etick $((T+k*400)); done
[ "$(eth_ups)" = 0 ] && PASS "RET-ETH no carrier: never switches to Ethernet" || FAIL "RET-ETH no carrier" "switched"
ret_reset; printf '1\n' > "$WORK/sys/eth0/carrier"
printf 'wired:802-3-ethernet:no\nsite-wifi:802-11-wireless:yes\nopenstick-auto:802-11-wireless:yes\n' > "$WORK/eth-rungs"
for k in 0 1 2 3 4; do etick $((T+k*400)); done
[ "$(eth_ups)" = 0 ] && PASS "RET-ETH Ethernet disabled (autoconnect no, the default): never returned to" || FAIL "RET-ETH disabled" "switched to a disabled Ethernet"
ret_reset; for k in 0 1 2 3 4 5 6 7; do
  if [ $((k % 2)) = 0 ]; then printf '1\n' > "$WORK/sys/eth0/carrier"; else printf '0\n' > "$WORK/sys/eth0/carrier"; fi
  printf 'wired:802-3-ethernet:yes\nsite-wifi:802-11-wireless:yes\nopenstick-auto:802-11-wireless:yes\n' > "$WORK/eth-rungs"; etick $((T+k*400)); done
[ "$(eth_ups)" = 0 ] && PASS "RET-ETH a flapping cable is not returned to" || FAIL "RET-ETH flap" "switched"
printf '0\n' > "$WORK/sys/eth0/carrier"; printf 'home-wifi:wlan0\n' > "$WORK/active"

# Odoo #2385 F-E / F-G: the medium is part of the CANDIDATE test. return_check used to rank first and check only the winner:
# an Ethernet profile armed by the fm (autoconnect yes) with no cable, or an out-of-range customer Wi-Fi, won the ranking, failed its
# medium check, and shadowed a healed lower-ranked Wi-Fi for ever (the device stayed on the SIM dongle).
echo "--- RET-MEDIUM: an unusable top candidate must not shadow a usable lower one (F-E, F-G) ---"
printf 'wired:802-3-ethernet:yes\nsite-wifi:802-11-wireless:yes\nopenstick-auto:802-11-wireless:yes\n' > "$WORK/eth-rungs"
printf 'wired:0\nsite-wifi:0\nopenstick-auto:-20\n' > "$WORK/ret-prio"
ret_reset; printf 'openstick-auto:wlan0\n' > "$WORK/active"; printf '0\n' > "$WORK/sys/eth0/carrier"; printf 'default dev wlan0 scope link\n' > "$WORK/route"
for k in 0 1 2 3; do NM_IFACE=eth0 NM_PRIO="$WORK/ret-prio" NM_SCAN="$WORK/scan-site" run full full "$WORK/eth-rungs" $((T+k*200)); cat "$WORK/nm.log" >> "$WORK/nm.all"; done
[ "$(ret_ups)" = 1 ] && PASS "RET-MEDIUM-01 F-E: Ethernet armed but NO cable, healed Wi-Fi in range: the device returns to the Wi-Fi" || FAIL "RET-MEDIUM-01 F-E (stays on the dongle)" "$(tr '\n' ';' < "$WORK/nm.all")"
ret_reset; printf '1\n' > "$WORK/sys/eth0/carrier"
for k in 0 1 2 3; do NM_IFACE=eth0 NM_PRIO="$WORK/ret-prio" NM_SCAN="$WORK/scan-site" run full full "$WORK/eth-rungs" $((T+k*200)); cat "$WORK/nm.log" >> "$WORK/nm.all"; done
[ "$(eth_ups)" = 1 ] && [ "$(ret_ups)" = 0 ] && PASS "RET-MEDIUM-02 must-not-flag: Ethernet armed WITH a cable still wins over the Wi-Fi" || FAIL "RET-MEDIUM-02" "eth=$(eth_ups) wifi=$(ret_ups)"
ret_reset; printf '0\n' > "$WORK/sys/eth0/carrier"
for k in 0 1 2 3 4; do NM_IFACE=eth0 NM_PRIO="$WORK/ret-prio" NM_SCAN="$WORK/scan-nosite" run full full "$WORK/eth-rungs" $((T+k*400)); cat "$WORK/nm.log" >> "$WORK/nm.all"; done
[ "$(eth_ups)" = 0 ] && [ "$(ret_ups)" = 0 ] && PASS "RET-MEDIUM-03 must-not-flag: no cable and no Wi-Fi in range: nothing is switched to" || FAIL "RET-MEDIUM-03" "eth=$(eth_ups) wifi=$(ret_ups)"
# F-G: customer Wi-Fi (priority 10) out of range, install Wi-Fi (priority -10) in range and healthy, on the dongle (-20)
printf 'cust-wifi:802-11-wireless:yes\ninst-wifi:802-11-wireless:yes\nopenstick-auto:802-11-wireless:yes\n' > "$WORK/fg-rungs"
printf 'cust-wifi:10\ninst-wifi:-10\nopenstick-auto:-20\n' > "$WORK/fg-prio"; printf 'inst-wifi\n' > "$WORK/scan-inst"
ret_reset; printf 'openstick-auto:wlan0\n' > "$WORK/active"
for k in 0 1 2 3; do NM_PRIO="$WORK/fg-prio" NM_SCAN="$WORK/scan-inst" run full full "$WORK/fg-rungs" $((T+k*200)); cat "$WORK/nm.log" >> "$WORK/nm.all"; done
[ "$(grep -c 'connection up inst-wifi' "$WORK/nm.all")" = 1 ] && PASS "RET-MEDIUM-04 F-G: customer Wi-Fi out of range, install Wi-Fi in range: the lower one is returned to" || FAIL "RET-MEDIUM-04 F-G" "$(tr '\n' ';' < "$WORK/nm.all")"
[ "$(grep -c 'connection up cust-wifi' "$WORK/nm.all")" = 0 ] && PASS "RET-MEDIUM-05 must-not-flag: the out-of-range customer Wi-Fi is never brought up" || FAIL "RET-MEDIUM-05" "$(tr '\n' ';' < "$WORK/nm.all")"
# exactly ONE radio rescan per tick, however many Wi-Fi candidates outrank the active rung (kills "rescan per candidate" and "no rescan")
ret_reset; printf 'openstick-auto:wlan0\n' > "$WORK/active"; : > "$WORK/nm.log"
NM_PRIO="$WORK/fg-prio" NM_SCAN="$WORK/scan-inst" run full full "$WORK/fg-rungs" $((T+5000)); cat "$WORK/nm.log" >> "$WORK/nm.all"
[ "$(rescans)" = 1 ] && PASS "RET-MEDIUM-06 two Wi-Fi candidates outrank the dongle: exactly one rescan in the tick" || FAIL "RET-MEDIUM-06 rescans per tick" "$(rescans)"
ret_reset; printf 'site-wifi:wlan0\n' > "$WORK/active"; : > "$WORK/nm.log"
NM_PRIO="$WORK/ret-prio" NM_SCAN="$WORK/scan-site" run full full "$WORK/ret-rungs" $((T+5000))
[ "$(rescans)" = 0 ] && PASS "RET-MEDIUM-07 on the best Wi-Fi: no rescan at all" || FAIL "RET-MEDIUM-07" "$(rescans)"
printf 'home-wifi:wlan0\n' > "$WORK/active"; printf 'default dev wlan0 scope link\n' > "$WORK/route"

# ── RET-STATE: the device sequence (Odoo #2228, K10 2026-12-09) ─────────────────
# RET-01..10 start every case from a CLEAN state dir. On a device the return
# follows a real FAILOVER, and the failover leaves $STATE.switch behind; on an
# iHost (no built-in modem) nothing cleared it on a healthy tick, so return_check
# (guarded by "no switch record") never ran: K10 stayed 30 min on the dongle.
# This case drives the whole sequence statefully, through the real script.
echo ""
echo "--- RET-STATE: failover writes the switch record, then the return must still happen ---"
ret_reset
printf 'site-wifi:wlan0\n' > "$WORK/active"
S=3000000
# 1. customer Wi-Fi goes bad: 3 strikes -> parked, switched to the dongle
for k in 0 1 2; do NM_PRIO="$WORK/ret-prio" NM_SCAN="$WORK/scan-two" run limited limited "$WORK/ret-rungs" $((S+k*120)); cat "$WORK/nm.log" >> "$WORK/nm.all"; done
[ -f "$WORK/state.switch" ] && PASS "RET-STATE-01 precondition: the failover left its switch record" || FAIL "RET-STATE-01" "no switch record - scenario not reproduced: $(tr '\n' ';' < "$WORK/nm.all")"
# 2. the dongle carries (full); the Wi-Fi recovers and is in range; its park expires
printf 'openstick-auto:wlan0\n' > "$WORK/active"
for k in 0 1 2 3 4 5 6 7 8 9 10 11; do rtick $((S+300+k*120)); done   # S+300 .. S+1620
[ "$(ret_ups)" -ge 1 ] && PASS "RET-STATE-02 healthy dongle after a failover, Wi-Fi back in range: automatic return happens" || FAIL "RET-STATE-02 no return after a failover (the #2228 K10 defect)" "$(tr '\n' ';' < "$WORK/nm.all" | tail -c 600)"
ret_reset; printf 'site-wifi:wlan0\n' > "$WORK/active"
for k in 0 1 2; do NM_PRIO="$WORK/ret-prio" NM_SCAN="$WORK/scan-two" run limited limited "$WORK/ret-rungs" $((S+k*120)); done
printf 'openstick-auto:wlan0\n' > "$WORK/active"
for k in 0 1 2 3 4; do rtick $((S+300+k*120)); done   # only ~600 s since the switch
[ "$(ret_ups)" = 0 ] && PASS "RET-STATE-03 anti-flap kept: no return before the park cooldown / dwell, even with the record cleared" || FAIL "RET-STATE-03" "returned too early: $(tr '\n' ';' < "$WORK/nm.all")"
# a blip on a fresh switch must still be verified (record younger than SETTLE_S is kept)
ret_reset; printf 'site-wifi:wlan0\n' > "$WORK/active"
for k in 0 1 2; do NM_PRIO="$WORK/ret-prio" NM_SCAN="$WORK/scan-two" run limited limited "$WORK/ret-rungs" $((S+k*120)); done
printf 'openstick-auto:wlan0\n' > "$WORK/active"
NM_PRIO="$WORK/ret-prio" run full full "$WORK/ret-rungs" $((S+240+30))
[ -f "$WORK/state.switch" ] && PASS "RET-STATE-04 a full tick inside the settle window does not clear the switch record yet" || FAIL "RET-STATE-04" "record cleared before SETTLE_S"
printf 'site-wifi:wlan0\n' > "$WORK/active"


# ── PARK-PERSIST: the park record must survive a reboot (Odoo #2228, K0 2026-12-10) ──
# park() writes `autoconnect no` into NetworkManager's keyfile (persistent) and the record that
# undoes it used to live in /run. A reboot inside the cooldown lost the record: the customer
# Wi-Fi stayed off for good. These cases use a STATEFUL nmcli (profiles + autoconnect kept in a
# file, `modify` really changes it) and a real "reboot" = /run (state, booted, parked, tried)
# gone while the persistent dir (hist/) stays.
echo ""
echo "--- PARK-PERSIST: a reboot inside the cooldown must not leave the Wi-Fi off ---"
mkdir -p "$WORK/pp"
cat > "$WORK/nmcli-pp" <<'STUB'
#!/bin/sh
# stateful layer over the base stub: $PP_STATE = name|uuid|autoconnect|type
case "$*" in
  "-g connection.uuid connection show uuid "*)
      awk -F'|' -v u="$6" '$2==u {f=1; print $2} END{exit !f}' "$PP_STATE"; exit $? ;;
  "-g connection.uuid connection show "*)
      for _a in "$@"; do :; done
      awk -F'|' -v n="$_a" '$1==n {f=1; print $2} END{exit !f}' "$PP_STATE"; exit $? ;;
  "-g connection.autoconnect connection show "*)
      for _a in "$@"; do :; done
      awk -F'|' -v n="$_a" '$1==n {f=1; print $3} END{exit !f}' "$PP_STATE"; exit $? ;;
  "connection modify uuid "*" connection.autoconnect "*)
      [ -s "$PP_NMDOWN" ] && exit 8
      awk -F'|' -v OFS='|' -v u="$4" -v v="$6" '$2==u {$3=v; f=1} {print} END{exit !f}' "$PP_STATE" > "$PP_STATE.n" || { rm -f "$PP_STATE.n"; exit 10; }
      mv "$PP_STATE.n" "$PP_STATE"; exit 0 ;;
  "connection modify "*" connection.autoconnect "*)
      [ -s "$PP_NMDOWN" ] && exit 8
      _v=$(printf '%s' "$*" | awk '{print $NF}'); _n=${*#connection modify }; _n=${_n% connection.autoconnect *}
      awk -F'|' -v OFS='|' -v n="$_n" -v v="$_v" '$1==n {$3=v; f=1} {print} END{exit !f}' "$PP_STATE" > "$PP_STATE.n" || { rm -f "$PP_STATE.n"; exit 10; }
      mv "$PP_STATE.n" "$PP_STATE"; exit 0 ;;
esac
exec "$NM_BASE" "$@"
STUB
chmod +x "$WORK/nmcli-pp"
pp_state() { printf '%s\n' "$@" > "$WORK/pp/state"; : > "$WORK/pp/nmdown"; }
pp_ac() { awk -F'|' -v n="$1" '$1==n {print $3}' "$WORK/pp/state"; }
pp_run() {   # pp_run <cached> <forced> [now]  - profile list is derived from the state file
    if [ -s "$WORK/pp/nmdown" ]; then : > "$WORK/pp/list"; else awk -F'|' '{print $1 ":" $4 ":" $3}' "$WORK/pp/state" > "$WORK/pp/list"; fi
    PP_STATE="$WORK/pp/state" PP_NMDOWN="$WORK/pp/nmdown" NM_BASE="$WORK/nmcli" GA_NMCLI_OVERRIDE="$WORK/nmcli-pp" \
        run "$1" "$2" "$WORK/pp/list" "${3:-1000000}"
}
pp_reboot() { rm -rf "$WORK/state" "$WORK/parked" "$WORK/booted" "$WORK/tried"; }   # /run is gone, /mnt/data (hist) stays
pp_keys() { ls "$WORK/hist/parked" 2>/dev/null | grep -vc '\.tmp$' | tr -d ' '; }
pp_key() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'; }
pp_clean() { rm -rf "$WORK/state" "$WORK/parked" "$WORK/booted" "$WORK/tried" "$WORK/hist/parked"; }
export PP_STATE="$WORK/pp/state" PP_NMDOWN="$WORK/pp/nmdown" NM_BASE="$WORK/nmcli"
WIFI='home wifi'
PROF_W="$WIFI|uuid-w|yes|802-11-wireless"; PROF_S='openstick-auto|uuid-s|yes|802-11-wireless'
PROF_E='Wired connection 1|uuid-e|no|802-3-ethernet'
printf '%s:wlan0\n' "$WIFI" > "$WORK/active"
strike3() { pp_run limited limited 1000000; pp_run limited limited 1000000; pp_run limited limited 1000000; }

echo "--- PP-01 reboot during the cooldown: the Wi-Fi is switched back on, the record is gone"
pp_clean; pp_state "$PROF_W" "$PROF_S" "$PROF_E"; strike3
[ "$(pp_ac "$WIFI")" = no ] && [ "$(pp_keys)" = 1 ] && PASS "PP-01 precondition: parked (autoconnect no) and a persistent record exists" || FAIL "PP-01 precondition" "ac=$(pp_ac "$WIFI") records=$(pp_keys)"
pp_reboot; pp_run full full 1000100      # 100 s into a 900 s cooldown
[ "$(pp_ac "$WIFI")" = yes ] && PASS "PP-01 after the reboot the customer Wi-Fi has autoconnect yes again (profile name with a space)" || FAIL "PP-01 Wi-Fi stays off after a reboot (the #2228 K0 defect)" "autoconnect=$(pp_ac "$WIFI")"
[ "$(pp_keys)" = 0 ] && PASS "PP-01 the record is removed after the restore" || FAIL "PP-01 record removed" "records=$(pp_keys)"

echo "--- PP-02 counter: Ethernet that was switched off ON PURPOSE is never switched on"
[ "$(pp_ac 'Wired connection 1')" = no ] && PASS "PP-02 Ethernet default-off stays off through park + reboot + restore" || FAIL "PP-02 Ethernet switched on" "autoconnect=$(pp_ac 'Wired connection 1')"
pp_clean; pp_state "$PROF_W" "$PROF_S" "$PROF_E"; pp_reboot; pp_run full full 1000100
[ "$(pp_ac 'Wired connection 1')" = no ] && PASS "PP-02 a boot with no record at all leaves the off Ethernet off" || FAIL "PP-02b" "autoconnect=$(pp_ac 'Wired connection 1')"

echo "--- PP-03 counter: normal cooldown expiry (no reboot) still unparks, and drops the record"
pp_clean; pp_state "$PROF_W" "$PROF_S"; strike3
pp_run full full 1000300
[ "$(pp_ac "$WIFI")" = no ] && PASS "PP-03 still parked 300 s in" || FAIL "PP-03 held" "autoconnect=$(pp_ac "$WIFI")"
pp_run full full 1001000
[ "$(pp_ac "$WIFI")" = yes ] && [ "$(pp_keys)" = 0 ] && PASS "PP-03 cooldown expired: autoconnect yes and the persistent record is removed" || FAIL "PP-03 expiry" "ac=$(pp_ac "$WIFI") records=$(pp_keys)"

echo "--- PP-04 power loss between the two steps"
pp_clean; pp_state "$PROF_W" "$PROF_S"
mkdir -p "$WORK/hist/parked"; printf '%s\nuuid-w\n' "$WIFI" > "$WORK/hist/parked/$(pp_key "$WIFI")"   # record written, autoconnect not yet changed
pp_reboot; pp_run full full 1000100
[ "$(pp_ac "$WIFI")" = yes ] && [ "$(pp_keys)" = 0 ] && PASS "PP-04a record on disk, autoconnect still yes: restore is a harmless no-op, record removed" || FAIL "PP-04a" "ac=$(pp_ac "$WIFI") records=$(pp_keys)"
pp_clean; pp_state "$PROF_W" "$PROF_S"; strike3
pp_reboot; pp_run full full 1000100
[ "$(pp_ac "$WIFI")" = yes ] && PASS "PP-04b record + autoconnect no on disk (the other side of the gap): restored" || FAIL "PP-04b" "ac=$(pp_ac "$WIFI")"

echo "--- PP-05 /mnt/data not writable: autoconnect is NOT changed"
pp_clean; pp_state "$PROF_W" "$PROF_S"; : > "$WORK/notadir"
export GA_LADDER_PARK_KEEP_DIR="$WORK/notadir/parked"
strike3
unset GA_LADDER_PARK_KEEP_DIR
[ "$(pp_ac "$WIFI")" = yes ] && PASS "PP-05 no record possible -> the profile keeps autoconnect yes (nothing to lose in a reboot)" || FAIL "PP-05 autoconnect changed without a record" "autoconnect=$(pp_ac "$WIFI")"
grep -q 'connection down home wifi' "$WORK/nm.log" && PASS "PP-05 the rung is still taken down for the cooldown" || FAIL "PP-05 down" "$(tr '\n' ';' < "$WORK/nm.log")"
rm -f "$WORK/notadir"

echo "--- PP-06 profile deleted meanwhile"
pp_clean; pp_state "$PROF_W" "$PROF_S"; strike3
pp_reboot; pp_state "$PROF_S" "$PROF_E"     # the Wi-Fi profile is gone; the others unchanged
pp_run full full 1000100
[ "$(pp_keys)" = 0 ] && [ "$(pp_ac openstick-auto)" = yes ] && [ "$(pp_ac 'Wired connection 1')" = no ] \
    && PASS "PP-06 deleted profile: record dropped, no other profile touched" || FAIL "PP-06" "records=$(pp_keys) s=$(pp_ac openstick-auto) e=$(pp_ac 'Wired connection 1')"
echo "--- PP-07 profile renamed meanwhile (found by uuid)"
pp_clean; pp_state "$PROF_W" "$PROF_S"; strike3
pp_reboot; pp_state "new name|uuid-w|no|802-11-wireless" "$PROF_S"
pp_run full full 1000100
[ "$(pp_ac 'new name')" = yes ] && [ "$(pp_keys)" = 0 ] && PASS "PP-07 renamed profile is restored by uuid" || FAIL "PP-07" "ac=$(pp_ac 'new name') records=$(pp_keys)"
echo "--- PP-08 NetworkManager not answering at the first tick: record kept, retried"
pp_clean; pp_state "$PROF_W" "$PROF_S"; strike3
pp_reboot; echo down > "$WORK/pp/nmdown"; pp_run full full 1000100
[ "$(pp_keys)" = 1 ] && [ "$(pp_ac "$WIFI")" = no ] && PASS "PP-08 NM down: record kept, nothing guessed" || FAIL "PP-08" "records=$(pp_keys) ac=$(pp_ac "$WIFI")"
: > "$WORK/pp/nmdown"; pp_run full full 1000200
[ "$(pp_ac "$WIFI")" = yes ] && [ "$(pp_keys)" = 0 ] && PASS "PP-08 next tick with NM up: restored" || FAIL "PP-08 retry" "ac=$(pp_ac "$WIFI") records=$(pp_keys)"
echo "--- PP-09 special characters in the profile name"
SPEC='Café "Gast" #1 $x'
pp_clean; pp_state "$SPEC|uuid-c|yes|802-11-wireless" "$PROF_S"; printf '%s:wlan0\n' "$SPEC" > "$WORK/active"; strike3
pp_reboot; pp_run full full 1000100
[ "$(pp_ac "$SPEC")" = yes ] && [ "$(pp_keys)" = 0 ] && PASS "PP-09 quotes, UTF-8, # and \$ in the name survive the record" || FAIL "PP-09" "ac=$(pp_ac "$SPEC") records=$(pp_keys)"
echo "--- PP-10 must-not-flag: a Wi-Fi at autoconnect no WITHOUT a record is left alone (not told apart from a person's choice)"
pp_clean; pp_state "$WIFI|uuid-w|no|802-11-wireless" "$PROF_S"; printf '%s:wlan0\n' "$WIFI" > "$WORK/active"; pp_reboot; pp_run full full 1000100
[ "$(pp_ac "$WIFI")" = no ] && PASS "PP-10 no record, no guess" || FAIL "PP-10" "autoconnect=$(pp_ac "$WIFI")"
printf 'home-wifi:wlan0\n' > "$WORK/active"

fi   # GA_T_ONLY
# ── Odoo #2373: speed. The fast re-check and the carrier-loss trigger ─────────
echo "--- SPEED-01 fast re-check: the three strikes fall inside ONE run (60 s apart), not on three ticks 120 s apart ---"
reset_state
printf 'GA-5320\nGreenAutarky-Install\n' > "$WORK/scan-live"
GA_LADDER_RECHECK=1 NM_SCAN="$WORK/scan-live" NM_SCAN_AFTER="$WORK/scan-fresh" tick limited "$WORK/k31-now" 1000120
[ "$(parked_count)" = "1" ] && grep -q "connection up GreenAutarky-Install" "$WORK/nm.all" \
    && PASS "SPEED-01 one failing run is enough: the dead rung is parked and the spare is up" \
    || FAIL "SPEED-01 re-check inside one run" "parks=$(parked_count)"
reset_state
GA_LADDER_RECHECK=0 NM_SCAN="$WORK/scan-live" NM_SCAN_AFTER="$WORK/scan-fresh" tick limited "$WORK/k31-now" 1000120
[ "$(parked_count)" = "0" ] && PASS "SPEED-01 the old behaviour is one strike per tick (GA_LADDER_RECHECK=0)" || FAIL "SPEED-01 RECHECK=0" "parked on the first tick"
echo "--- SPEED-02 must-not-flag: a healthy tick never re-checks and never probes (a metered SIM stays unbilled) ---"
reset_state
GA_LADDER_RECHECK=1 tick full "$WORK/two-rungs" 1000120
[ "$(probed)" = "0" ] && [ "$(parked_count)" = "0" ] && PASS "SPEED-02 healthy: no probe, no park, no second pass" || FAIL "SPEED-02 healthy tick" "probes=$(probed) parks=$(parked_count)"
echo "--- SPEED-03 the NetworkManager dispatcher starts the ladder on a wired carrier loss, and only then ---"
DISP="${GA_DISPATCHER:-$ROOT/buildroot-external/rootfs-overlay/etc/NetworkManager/dispatcher.d/50-ga-uplink-ladder}"
cat > "$WORK/systemctl" <<'STUB'
#!/bin/sh
echo "$*" >> "$SC_LOG"
STUB
chmod +x "$WORK/systemctl"
dsp() {   # dsp <iface> <action> [carrier] [extra env...]  -> number of systemctl starts
    _if="$1"; _ac="$2"; _cr="${3:-0}"; shift 3 2>/dev/null || shift $#
    mkdir -p "$WORK/dsys/$_if"; if [ "$_cr" = missing ]; then rm -f "$WORK/dsys/$_if/carrier"; else printf '%s\n' "$_cr" > "$WORK/dsys/$_if/carrier"; fi
    : > "$WORK/sc.log"
    env SC_LOG="$WORK/sc.log" GA_SYSTEMCTL="$WORK/systemctl" GA_LADDER_SYS_NET="$WORK/dsys" GA_BOARD_CONF="$WORK/no-board.conf" \
        GA_LADDER_TRIGGER_STAMP="$WORK/trigger.stamp" GA_LADDER_TRIGGER_DELAY_S=0 "$@" sh "$DISP" "$_if" "$_ac" >/dev/null 2>&1
    grep -c "^start --no-block ga-uplink-ladder.service$" "$WORK/sc.log"
}
rm -f "$WORK/trigger.stamp"
[ "$(dsp eth0 down 0)" = 1 ] && PASS "SPEED-03a eth0 down with no carrier: one start of the ladder" || FAIL "SPEED-03a" "no start"
rm -f "$WORK/trigger.stamp"
[ "$(dsp eth0 down 1)" = 0 ] && PASS "SPEED-03b must-not-flag: eth0 down with the carrier still on (our own park) starts nothing" || FAIL "SPEED-03b" "started on our own park"
rm -f "$WORK/trigger.stamp"
[ "$(dsp eth0 up 0)" = 0 ] && PASS "SPEED-03c must-not-flag: an 'up' event starts nothing" || FAIL "SPEED-03c" "started on up"
rm -f "$WORK/trigger.stamp"
[ "$(dsp wlan0 down 0)" = 0 ] && PASS "SPEED-03d must-not-flag: a Wi-Fi interface going down is not a cable pull" || FAIL "SPEED-03d" "started for wlan0"
rm -f "$WORK/trigger.stamp"
[ "$(dsp eth0 down 0)" = 1 ] && [ "$(dsp eth0 down 0)" = 0 ] && PASS "SPEED-03e a second carrier loss within the debounce window starts nothing (a loose plug cannot hit the systemd start limit)" || FAIL "SPEED-03e debounce" "second start not suppressed"
printf 'GA_ETH_IFACE=end0\n' > "$WORK/dsgw-board.conf"
rm -f "$WORK/trigger.stamp"
[ "$(dsp end0 down 0 GA_BOARD_CONF="$WORK/dsgw-board.conf")" = 1 ] && PASS "SPEED-03f the board's wired interface (GA_ETH_IFACE=end0) is the one watched" || FAIL "SPEED-03f" "end0 ignored"
rm -f "$WORK/trigger.stamp"
[ "$(dsp eth0 down 0 GA_BOARD_CONF="$WORK/dsgw-board.conf")" = 0 ] && PASS "SPEED-03g must-not-flag: on that board eth0 is not the wired interface" || FAIL "SPEED-03g" "eth0 started on the DSGW"
printf 'GARBAGE\n' > "$WORK/trigger.stamp"
[ "$(dsp eth0 down 0)" = 1 ] && PASS "SPEED-03h a corrupt debounce stamp counts as no stamp: the ladder is started" || FAIL "SPEED-03h" "corrupt stamp stopped the start"
for _bad in 0089 99999999999999999999; do
    printf '%s\n' "$_bad" > "$WORK/trigger.stamp"
    [ "$(dsp eth0 down 0)" = 1 ] && PASS "SPEED-03j debounce stamp '$_bad' (bad octal / overflow): no abort, treated as old, the ladder is started" || FAIL "SPEED-03j '$_bad'" "no start"
done
rm -f "$WORK/trigger.stamp"
[ "$(dsp eth0 down missing)" = 0 ] && PASS "SPEED-03i must-not-flag: an UNREADABLE carrier is not a lost carrier" || FAIL "SPEED-03i" "started on an unreadable carrier"
reset_state

# ── Odoo #2373 review: the guards of the carrier logic, one check each (a mutant of each must go red) ──
echo "--- CARRIER: early release on a carrier return, its gap, the trial block; the shortcut and its conditions ---"
ETHN="Wired connection 1"
ETHK=$(printf '%s' "$ETHN" | od -An -v -tx1 | tr -d ' \n')
printf '%s:802-3-ethernet:yes\nhome-wifi:802-11-wireless:yes\nopenstick-auto:802-11-wireless:yes\n' "$ETHN" > "$WORK/cr-profiles"
printf 'home-wifi\nopenstick-auto\n' > "$WORK/cr-scan"
cr_reset() {   # a device on the Wi-Fi, the Ethernet parked + tried + scored 0/3, the cable was away on the last tick and is back now
    reset_state; rm -rf "$WORK/hist" "$WORK/state.carrier" "$WORK/state.carrier-rel" "$WORK/state.trial.d" "$WORK/state.block.d" "$WORK/state.scores.d"
    mkdir -p "$WORK/hist" "$WORK/parked" "$WORK/tried" "$WORK/state.scores.d" "$WORK/sys/eth0"
    : > "$WORK/booted"
    printf 'home-wifi:wlan0\n' > "$WORK/active"; printf 'default dev wlan0 scope link\n' > "$WORK/route"
    printf '1\n' > "$WORK/sys/eth0/carrier"; printf '0\n' > "$WORK/state.carrier"
    echo 9999999 > "$WORK/parked/$ETHN"; echo 9999999 > "$WORK/tried/$ETHN"; echo "eth0 0 3 999000" > "$WORK/state.scores.d/$ETHK"
}
cr_tick() { NM_SCAN="$WORK/cr-scan" tick limited "$WORK/cr-profiles" 1000000; }
cr_held() { [ -f "$WORK/parked/$ETHN" ] || [ -f "$WORK/tried/$ETHN" ] || [ -f "$WORK/state.scores.d/$ETHK" ]; }
cr_reset; cr_tick
[ ! -f "$WORK/parked/$ETHN" ] && PASS "CARRIER-01a carrier 0 -> 1: the park cooldown of the Ethernet profile is dropped" || FAIL "CARRIER-01a" "still parked"
[ ! -f "$WORK/tried/$ETHN" ] && PASS "CARRIER-01b ... the tried-bar is dropped" || FAIL "CARRIER-01b" "tried-bar kept"
[ ! -f "$WORK/state.scores.d/$ETHK" ] && PASS "CARRIER-01c ... the old probe score is dropped" || FAIL "CARRIER-01c" "score kept"
[ -f "$WORK/state.trial.d/$ETHK" ] && PASS "CARRIER-01d ... and the release is recorded as a pending trial" || FAIL "CARRIER-01d" "no trial record"
cr_reset; printf '1\n' > "$WORK/state.carrier"; cr_tick
cr_held && PASS "CARRIER-01e must-not-flag: carrier 1 -> 1 (no edge) releases nothing" || FAIL "CARRIER-01e" "released without an edge"
cr_reset; echo 999700 > "$WORK/state.carrier-rel"; cr_tick
cr_held && PASS "CARRIER-02a the 10 min gap: a second edge 300 s after the last release releases nothing" || FAIL "CARRIER-02a" "released inside the gap"
cr_reset; echo 999300 > "$WORK/state.carrier-rel"; cr_tick
cr_held && FAIL "CARRIER-02b after the gap (700 s) the edge releases" "still held" || PASS "CARRIER-02b after the gap (700 s) the edge releases"
cr_reset; mkdir -p "$WORK/state.block.d"; echo 1001000 > "$WORK/state.block.d/$ETHK"; cr_tick
cr_held && [ -f "$WORK/state.block.d/$ETHK" ] && PASS "CARRIER-03a a failed earlier trial blocks the early release (block until 1001000)" || FAIL "CARRIER-03a" "released despite the block"
cr_reset; mkdir -p "$WORK/state.block.d"; echo 999999 > "$WORK/state.block.d/$ETHK"; cr_tick
cr_held && FAIL "CARRIER-03b an expired block no longer blocks" "still held" || PASS "CARRIER-03b an expired block no longer blocks (and is removed: $( [ -f "$WORK/state.block.d/$ETHK" ] && echo kept || echo removed ))"
# the shortcut: a lost wired carrier with no default route left does not wait for the threshold
sc_reset() { reset_state; rm -rf "$WORK/hist" "$WORK/state.carrier"; mkdir -p "$WORK/hist" "$WORK/sys/eth0"; : > "$WORK/booted"; printf '%s\n' "$ETHN" > "$WORK/hist/active"; printf '0\n' > "$WORK/sys/eth0/carrier"; : > "$WORK/route"; : > "$WORK/active"; }
sc_strikes() { cat "$WORK/state" 2>/dev/null || echo none; }
sc_reset; NM_SCAN="$WORK/cr-scan" tick none "$WORK/cr-profiles" 1000000
grep -q "connection up" "$WORK/nm.all" && PASS "CARRIER-04a cable lost, no route, a spare in range: brought up on the FIRST check" || FAIL "CARRIER-04a" "strikes=$(sc_strikes)"
printf 'default dev wlan0 scope link\n' > "$WORK/route"; sc_reset; printf 'default dev wlan0 scope link\n' > "$WORK/route"; printf 'home-wifi:wlan0\n' > "$WORK/active"
NM_SCAN="$WORK/cr-scan" tick limited "$WORK/cr-profiles" 1000000
[ "$(sc_strikes)" = 1 ] && ! grep -q "connection up" "$WORK/nm.all" && PASS "CARRIER-04b must-not-flag: the cable is gone but a default route is left (limited): normal strike 1, nothing switched" || FAIL "CARRIER-04b" "strikes=$(sc_strikes)"
sc_reset; rm -f "$WORK/sys/eth0/carrier"; NM_SCAN="$WORK/cr-scan" tick none "$WORK/cr-profiles" 1000000
[ "$(sc_strikes)" = 1 ] && ! grep -q "connection up" "$WORK/nm.all" && PASS "CARRIER-04c must-not-flag: an UNREADABLE carrier is not 'lost': normal strike 1" || FAIL "CARRIER-04c" "strikes=$(sc_strikes)"
sc_reset; printf '%s:802-3-ethernet:yes\n' "$ETHN" > "$WORK/cr-only-eth"; NM_SCAN="$WORK/scan-none" tick none "$WORK/cr-only-eth" 1000000
[ "$(sc_strikes)" = 1 ] && PASS "CARRIER-04d the shortcut found no spare: the threshold does NOT stay behind (strikes back to 1, the normal confirmation applies when the cable returns)" || FAIL "CARRIER-04d" "strikes=$(sc_strikes)"
# the re-check is bounded by its own counter even when the strike counter cannot be kept (state not writable)
reset_state; rm -rf "$WORK/state"; mkdir "$WORK/state"; printf 'home-wifi:wlan0\n' > "$WORK/active"; printf 'default dev wlan0 scope link\n' > "$WORK/route"
GA_LADDER_RECHECK=1 NM_SCAN="$WORK/cr-scan" tick limited "$WORK/cr-profiles" 1000000
[ "$(probed)" = 3 ] && PASS "CARRIER-05 GA_LADDER_RECHECK_MAX bounds the passes (3) when the strike counter cannot be written" || FAIL "CARRIER-05" "forced checks: $(probed)"
rmdir "$WORK/state" 2>/dev/null; rm -rf "$WORK/state"
# a carrier loss in the TAIL of a run (here: during the `connection up` of an unrelated switch) is looked at once more in the same run
cat > "$WORK/nmcli-tail" <<'STUB'
#!/bin/sh
"$NMCLI_REAL" "$@"
case "$*" in *"connection up "*) printf '0\n' > "$TAIL_SYS"; : > "$IP_ROUTE" ;; esac
STUB
chmod +x "$WORK/nmcli-tail"
sc_reset; printf 'home-wifi:wlan0\n' > "$WORK/active"; printf 'default dev wlan0 scope link\n' > "$WORK/route"; printf '1\n' > "$WORK/sys/eth0/carrier"
GA_LADDER_RECHECK=1 GA_NMCLI_OVERRIDE="$WORK/nmcli-tail" NMCLI_REAL="$WORK/nmcli" TAIL_SYS="$WORK/sys/eth0/carrier" NM_SCAN="$WORK/cr-scan" tick limited "$WORK/cr-profiles" 1000000
[ "$(probed)" -ge 4 ] && PASS "CARRIER-06 a carrier loss in the tail of a run gets one more pass in the same run (forced checks: $(probed))" || FAIL "CARRIER-06" "forced checks: $(probed) (3 = no extra pass)"

# the early release only helps (and only runs) while the device is OFFLINE: with a working uplink nothing is released
cr_reset; NM_SCAN="$WORK/cr-scan" tick full "$WORK/cr-profiles" 1000000
cr_held && PASS "CARRIER-01f must-not-flag: carrier 0 -> 1 while the device is online (verdict full): nothing is released early" || FAIL "CARRIER-01f" "released while online"
# an unreadable carrier does not overwrite a recorded 0 (the next real 1 must still be an edge)
cr_reset; rm -f "$WORK/sys/eth0/carrier"; cr_tick
[ "$(cat "$WORK/state.carrier" 2>/dev/null)" = 0 ] && PASS "CARRIER-01g an unreadable carrier leaves the recorded 0 alone" || FAIL "CARRIER-01g" "record is now '$(cat "$WORK/state.carrier" 2>/dev/null)'"
# the shortcut also finds a profile that names no interface (the board's wired one is meant)
sc_reset; NM_IFACE_NONE=1 NM_SCAN="$WORK/cr-scan" tick none "$WORK/cr-profiles" 1000000
grep -q "connection up" "$WORK/nm.all" && PASS "CARRIER-04e a profile without interface-name: the board's wired interface carries the verdict (cable lost -> first check)" || FAIL "CARRIER-04e" "strikes=$(sc_strikes)"
sc_reset; printf '1\n' > "$WORK/sys/other-carrier-ok" 2>/dev/null; mkdir -p "$WORK/sys/enx9"; printf '1\n' > "$WORK/sys/enx9/carrier"; NM_IFACE=enx9 NM_SCAN="$WORK/cr-scan" tick none "$WORK/cr-profiles" 1000000
[ "$(sc_strikes)" = 1 ] && ! grep -q "connection up" "$WORK/nm.all" && PASS "CARRIER-04f must-not-flag: the profile names ANOTHER interface whose carrier is on: not lost" || FAIL "CARRIER-04f" "strikes=$(sc_strikes)"
# F2: the tail pass only when the cable was still IN at the start of the run (here it was out already, strikes at the threshold)
sc_reset; printf '3\n' > "$WORK/state"; GA_LADDER_RECHECK=1 NM_SCAN="$WORK/scan-none" tick none "$WORK/cr-only-eth" 1000000
[ "$(probed)" = 1 ] && PASS "CARRIER-06a no tail pass when the carrier was already gone at the start of the run (forced checks: $(probed))" || FAIL "CARRIER-06a" "forced checks: $(probed) (2 = a second pass every tick)"
# ... and not with the re-check off
sc_reset; printf 'home-wifi:wlan0\n' > "$WORK/active"; printf 'default dev wlan0 scope link\n' > "$WORK/route"; printf '1\n' > "$WORK/sys/eth0/carrier"
cat > "$WORK/nmcli-flip" <<'STUB'
#!/bin/sh
"$NMCLI_REAL" "$@"
case "$*" in *"networking connectivity check"*) printf '0\n' > "$TAIL_SYS"; : > "$IP_ROUTE" ;; esac
STUB
chmod +x "$WORK/nmcli-flip"
GA_LADDER_RECHECK=0 GA_NMCLI_OVERRIDE="$WORK/nmcli-flip" NMCLI_REAL="$WORK/nmcli" TAIL_SYS="$WORK/sys/eth0/carrier" NM_SCAN="$WORK/cr-scan" tick limited "$WORK/cr-profiles" 1000000
[ "$(probed)" = 1 ] && PASS "CARRIER-06b the tail pass is a re-check feature: with GA_LADDER_RECHECK=0 there is none (forced checks: $(probed))" || FAIL "CARRIER-06b" "forced checks: $(probed)"
# the wait is a REAL wait on a real clock (no pinned time): two waits of 1 s
sc_reset; printf 'home-wifi:wlan0\n' > "$WORK/active"; printf 'default dev wlan0 scope link\n' > "$WORK/route"; printf '1\n' > "$WORK/sys/eth0/carrier"
_t0=$(date +%s); RUN_NOW="" GA_LADDER_RECHECK=1 GA_LADDER_RECHECK_S=1 NM_SCAN="$WORK/cr-scan" tick limited "$WORK/cr-profiles" 1000000; _t1=$(date +%s)
[ $((_t1 - _t0)) -ge 2 ] && PASS "CARRIER-07 the re-check really waits on a real clock (2 x 1 s: $((_t1 - _t0)) s)" || FAIL "CARRIER-07" "took $((_t1 - _t0)) s, expected >= 2"
# ... and the clock moves with the wait: the park cooldown written after the waits counts from the NEW time (real clock here)
_pk=$(cat "$WORK/parked/home-wifi" 2>/dev/null || echo 0)
[ "$_pk" -ge $((_t0 + 2 + 900)) ] && PASS "CARRIER-07b a park written after two real 1 s waits counts from the clock after them" || FAIL "CARRIER-07b" "park until $_pk, started $_t0"
# the same on the pinned clock: two waits of 60 s move NOW by 120 s
sc_reset; printf 'home-wifi:wlan0\n' > "$WORK/active"; printf 'default dev wlan0 scope link\n' > "$WORK/route"; printf '1\n' > "$WORK/sys/eth0/carrier"
GA_LADDER_RECHECK=1 NM_SCAN="$WORK/cr-scan" tick limited "$WORK/cr-profiles" 1000000
[ "$(cat "$WORK/parked/home-wifi" 2>/dev/null || echo 0)" -ge 1001020 ] && PASS "CARRIER-07c pinned clock: the park after two 60 s waits runs until 1001020 (NOW moved by 120 s)" || FAIL "CARRIER-07c" "park until $(cat "$WORK/parked/home-wifi" 2>/dev/null)"

# --- the held-guard: empty directories hold nothing (an `ls` of several directories prints a header for each one that exists) ---
cr_empty() { reset_state; rm -rf "$WORK/hist" "$WORK/state.carrier" "$WORK/state.carrier-rel" "$WORK/state.trial.d" "$WORK/state.block.d" "$WORK/state.scores.d" "$WORK/state.unscoredstay"
    mkdir -p "$WORK/hist" "$WORK/parked" "$WORK/tried" "$WORK/state.scores.d" "$WORK/sys/eth0"; : > "$WORK/booted"
    printf 'home-wifi:wlan0\n' > "$WORK/active"; printf 'default dev wlan0 scope link\n' > "$WORK/route"; printf '1\n' > "$WORK/sys/eth0/carrier"; printf '0\n' > "$WORK/state.carrier"; }
cr_empty; NM_SCAN="$WORK/cr-scan" tick full "$WORK/cr-profiles" 1000000
[ "$(probed)" = 0 ] && PASS "CARRIER-01h empty directories, healthy device, cable returns: no probe at all" || FAIL "CARRIER-01h" "forced checks: $(probed)"
cr_empty; printf '1 x\n' > "$WORK/state.unscoredstay"; NM_SCAN="$WORK/cr-scan" tick limited "$WORK/cr-profiles" 1000000
{ [ ! -f "$WORK/state.carrier-rel" ] && [ -f "$WORK/state.unscoredstay" ]; } && PASS "CARRIER-01i offline, nothing held: no release, the 10 min gap is not armed, the unscored-stay record is kept" || FAIL "CARRIER-01i" "gap=$(cat "$WORK/state.carrier-rel" 2>/dev/null) unscored=$([ -f "$WORK/state.unscoredstay" ] && echo kept || echo deleted)"
cr_reset; cr_tick
[ "$(cat "$WORK/state.carrier-rel" 2>/dev/null)" = 1000000 ] && PASS "CARRIER-01j a real release arms the 10 min gap (time of the release)" || FAIL "CARRIER-01j" "gap record '$(cat "$WORK/state.carrier-rel" 2>/dev/null)'"
cr_reset; NM_SCAN="$WORK/cr-scan" run full limited "$WORK/cr-profiles" 1000000
cr_held && FAIL "CARRIER-01k the online test is a FORCED check: cached 'full' but forced 'limited' releases" "still held" || PASS "CARRIER-01k the online test is a FORCED check: cached 'full' but forced 'limited' releases"
# numbers read from files: "0089" (bad octal) and an overflow abort $(( )); they are absent / stripped, and the file is rewritten
for _bad in 0089 99999999999999999999 junk; do
    cr_reset; echo "$_bad" > "$WORK/state.carrier-rel"; cr_tick
    { ! cr_held && [ "$(cat "$WORK/state.carrier-rel" 2>/dev/null)" = 1000000 ]; } && PASS "CARRIER-08 gap record '$_bad': no abort, treated as old/absent, the file heals" || FAIL "CARRIER-08 '$_bad'" "held=$(cr_held && echo yes || echo no) rec=$(cat "$WORK/state.carrier-rel" 2>/dev/null)"
done
cr_reset; mkdir -p "$WORK/state.block.d"; echo 0089 > "$WORK/state.block.d/$ETHK"; cr_tick
cr_held && FAIL "CARRIER-08 block record '0089'" "released nothing" || PASS "CARRIER-08 block record '0089' (= 89, long past): no abort, the release goes ahead"
# a shortcut needs a WIRED profile
sc_reset; printf 'home-wifi\n' > "$WORK/hist/active"; NM_SCAN="$WORK/cr-scan" tick none "$WORK/cr-profiles" 1000000
[ "$(sc_strikes)" = 1 ] && ! grep -q "connection up" "$WORK/nm.all" && PASS "CARRIER-04g must-not-flag: the last active rung was a Wi-Fi profile: no shortcut, even with the wired carrier at 0" || FAIL "CARRIER-04g" "strikes=$(sc_strikes)"
# a failed trial is recorded where it fails: (a) the profile is parked again (rung logic; failover off so the strike path runs) ...
tr_reset() { reset_state; rm -rf "$WORK/hist" "$WORK/state.trial.d" "$WORK/state.block.d" "$WORK/state.scores.d"; mkdir -p "$WORK/hist" "$WORK/state.trial.d" "$WORK/sys/eth0"; : > "$WORK/booted"
    printf '%s:eth0\n' "$ETHN" > "$WORK/active"; printf 'default dev eth0 scope link\n' > "$WORK/route"; printf '1\n' > "$WORK/sys/eth0/carrier"; echo 999900 > "$WORK/state.trial.d/$ETHK"; }
tr_reset; printf '2\n' > "$WORK/state"; GA_UPLINK_FAILOVER=0 NM_SCAN="$WORK/cr-scan" tick limited "$WORK/cr-profiles" 1000000
[ -f "$WORK/state.block.d/$ETHK" ] && PASS "CARRIER-09a a trial that ends in a park of the profile (failover off, rung logic) blocks its early release" || FAIL "CARRIER-09a" "no block record"
# ... (b) the candidate of a verified switch is not full and is barred
tr_reset; echo "home-wifi|$ETHN|999800" > "$WORK/state.switch"; GA_UPLINK_FAILOVER=0 NM_SCAN="$WORK/cr-scan" tick limited "$WORK/cr-profiles" 1000000
[ -f "$WORK/state.block.d/$ETHK" ] && PASS "CARRIER-09b a trial that ends in a failed verification (fall-back to the previous rung) blocks its early release" || FAIL "CARRIER-09b" "no block record"
reset_state

echo ""
echo "Results: $pass passed, $fail failed"
exit "$fail"
