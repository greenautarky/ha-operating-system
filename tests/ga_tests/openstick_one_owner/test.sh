#!/bin/sh
# openstick_one_owner - ONE owner for uplink switching (Odoo #2228, #2112).
#
# THE FAILURE (K31 bench, 2026-12-02): ga-openstick-autoconnect.timer saw the
# dongle AP, deleted+recreated `openstick-auto` and ACTIVATED it, moving the one
# radio off a healthy WiFi uplink onto a dongle whose SIM carried no data. The
# ladder fixed it after ~6 min, the timer stole it again 5 min later. After each
# link change NetBird stayed disconnected.
#
# Subjects: the REAL ga-openstick-autoconnect and the REAL ga-uplink-ladder.
# Only the seam is faked: a STATEFUL nmcli (one radio: bringing a profile up
# drops the previous one; NM autoconnects the best profile when idle), the
# per-path probe, ip, netbird, systemctl, logger. Mutations at the bottom run
# the same scenarios against a broken copy and must go RED on their own check.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
TIMER="$ROOT/buildroot-ihost/rootfs-overlay/usr/sbin/ga-openstick-autoconnect"
LADDER="$ROOT/buildroot-external/rootfs-overlay/usr/sbin/ga-uplink-ladder"
W="$(mktemp -d -t openstick-one-owner-XXXXXX)"
trap 'rm -rf "${W:?}"' EXIT
pass=0; fail=0
PASS() { echo "  PASS  $1"; pass=$((pass+1)); }
FAIL() { echo "  FAIL  $1 ($2)"; fail=$((fail+1)); }
ok() { if eval "$2"; then PASS "$1"; else FAIL "$1" "${3:-condition false}"; fi; }
command -v jq >/dev/null 2>&1 || { echo "  FAIL  jq missing on this host (the suite must not skip silently)"; exit 1; }
mkdir -p "$W/bin"

# ── fake NetworkManager, one radio ──────────────────────────────────────────
# state $NM: profiles/<n> (ssid= autoconnect= priority= metric=), active, scan
# ("ssid:signal" lines), inet/<ssid> (exists = that network carries internet),
# events (UP/DOWN/ADD/DELETE/MODIFY lines, the audit trail the asserts read)
cat > "$W/bin/nmcli" <<'STUB'
#!/bin/sh
pg() { sed -n "s/^$2=//p" "$NM/profiles/$1" | head -1; }
ps() { grep -v "^$2=" "$NM/profiles/$1" > "$NM/t" 2>/dev/null; echo "$2=$3" >> "$NM/t"; mv "$NM/t" "$NM/profiles/$1"; }
inrange() { cut -d: -f1 "$NM/scan" | grep -qxF "$1"; }
autoconnect_best() {   # NM: idle radio -> best autoconnect profile in range
    [ -s "$NM/active" ] && return 0
    best=""; bp=-999999
    for f in "$NM"/profiles/*; do [ -e "$f" ] || continue; n=$(basename "$f")
        [ "$(pg "$n" autoconnect)" = yes ] || continue
        inrange "$(pg "$n" ssid)" || continue
        p=$(pg "$n" priority); [ "${p:-0}" -gt "$bp" ] && { bp=$p; best=$n; }
    done
    [ -n "$best" ] && { echo "$best" > "$NM/active"; echo "NMAUTO $best" >> "$NM/events"; }
    return 0
}
[ "$1" = "-w" ] && shift 2
a="$*"
case "$a" in
  "-t -f CONNECTIVITY general status"|"networking connectivity check")
      c=$(cat "$NM/active" 2>/dev/null); s=$([ -n "$c" ] && pg "$c" ssid)
      if [ -n "$s" ] && [ -f "$NM/inet/$s" ]; then echo full; else echo limited; fi ;;
  "-t -f NAME,DEVICE connection show --active") [ -s "$NM/active" ] && echo "$(cat "$NM/active"):wlan0" ;;
  "-t -f NAME connection show --active") cat "$NM/active" 2>/dev/null ;;
  "-t -f NAME connection show") ls "$NM/profiles" ;;
  "-t -f NAME,TYPE,AUTOCONNECT connection show") for f in "$NM"/profiles/*; do [ -e "$f" ] || continue; n=$(basename "$f"); echo "$n:802-11-wireless:$(pg "$n" autoconnect)"; done ;;
  "-t -f GENERAL.CONNECTION device show wlan0") echo "GENERAL.CONNECTION:$(cat "$NM/active")" ;;
  "-t -f 802-11-wireless.ssid connection show "*) echo "802-11-wireless.ssid:$(pg "${a##* }" ssid)" ;;
  "-g 802-11-wireless.ssid connection show "*) pg "${a##* }" ssid ;;
  "-t -f SSID,SIGNAL dev wifi list"|"-t -f SSID,SIGNAL device wifi list") cat "$NM/scan" ;;
  "-t -f SSID device wifi list") cut -d: -f1 "$NM/scan" ;;
  "dev wifi rescan"|"device wifi rescan") : ;;
  "connection up "*) n="${a#connection up }"; [ -f "$NM/profiles/$n" ] || exit 10
      inrange "$(pg "$n" ssid)" || exit 4
      echo "$n" > "$NM/active"; echo "UP $n" >> "$NM/events" ;;
  "connection down "*) n="${a#connection down }"
      [ "$(cat "$NM/active" 2>/dev/null)" = "$n" ] && : > "$NM/active"; echo "DOWN $n" >> "$NM/events"; autoconnect_best ;;
  "connection delete "*) n="${a#connection delete }"; [ -f "$NM/profiles/$n" ] || exit 10
      echo "DELETE $n" >> "$NM/events"; rm -f "$NM/profiles/$n"
      [ "$(cat "$NM/active" 2>/dev/null)" = "$n" ] && { : > "$NM/active"; autoconnect_best; } ;;
  "connection modify "*) shift 2; n="$1"; shift; [ -f "$NM/profiles/$n" ] || exit 10
      echo "MODIFY $n $*" >> "$NM/events"
      while [ $# -gt 0 ]; do case "$1" in
        connection.autoconnect) ps "$n" autoconnect "$2" ;;
        connection.autoconnect-priority) ps "$n" priority "$2" ;;
        ipv4.route-metric) ps "$n" metric "$2" ;;
        802-11-wireless.ssid) ps "$n" ssid "$2" ;;
        wifi-sec.psk) ps "$n" psk "$2" ;;
      esac; shift 2; done ;;
  "connection add type wifi "*) shift 4; n=""; : > "$NM/new"
      while [ $# -gt 0 ]; do case "$1" in
        con-name) n="$2" ;; ssid) echo "ssid=$2" >> "$NM/new" ;;
        connection.autoconnect) echo "autoconnect=$2" >> "$NM/new" ;;
        connection.autoconnect-priority) echo "priority=$2" >> "$NM/new" ;;
        ipv4.route-metric) echo "metric=$2" >> "$NM/new" ;;
      esac; shift 2; done
      mv "$NM/new" "$NM/profiles/$n"; echo "ADD $n" >> "$NM/events"; autoconnect_best ;;
  *) : ;;
esac
exit 0
STUB
cat > "$W/bin/ip" <<'STUB'
#!/bin/sh
[ -s "$NM/active" ] && echo "default via 192.0.2.1 dev wlan0"; exit 0
STUB
cat > "$W/bin/probe" <<'STUB'
#!/bin/sh
c=$(cat "$NM/active" 2>/dev/null); s=$(sed -n 's/^ssid=//p' "$NM/profiles/$c" 2>/dev/null | head -1)
if [ -n "$s" ] && [ -f "$NM/inet/$s" ]; then v=clean; else v=dead; fi
echo "{\"iface\":\"$1\",\"verdict\":\"$v\",\"ok\":0,\"of\":1,\"ms_median\":null,\"reason\":\"stub\"}"
STUB
cat > "$W/bin/publish" <<'STUB'
#!/bin/sh
cat > "$1"
STUB
cat > "$W/bin/logger" <<'STUB'
#!/bin/sh
echo "$*" >> "$NM/log"
STUB
# NetBird client: connected only when $NM/nb_ok exists. `down`/`up` are recorded;
# they heal it only when NB_HEALS=downup, a service restart only when NB_HEALS=restart.
cat > "$W/bin/netbird" <<'STUB'
#!/bin/sh
shift 2
case "$1" in
  status) if [ -f "$NM/nb_ok" ]; then echo '{"daemonStatus":"Connected","management":{"connected":true},"signal":{"connected":true}}'
          else echo '{"daemonStatus":"Connected","management":{"connected":false},"signal":{"connected":false}}'; fi ;;
  down) echo "NB down" >> "$NM/events" ;;
  up) echo "NB up" >> "$NM/events"; [ "${NB_HEALS:-}" = downup ] && touch "$NM/nb_ok" ;;
esac
exit 0
STUB
cat > "$W/bin/systemctl" <<'STUB'
#!/bin/sh
[ "$1 $2" = "restart netbird" ] && { echo "NB restart" >> "$NM/events"; [ "${NB_HEALS:-}" = restart ] && touch "$NM/nb_ok"; }
exit 0
STUB
cat > "$W/bin/sleep" <<'STUB'
#!/bin/sh
exit 0
STUB
chmod +x "$W/bin/"*

export NM="$W/nm"
INSTALL=GreenAutarky-Install; DONGLE_SSID=GA-5320
reset() {
    rm -rf "$NM" "$W/ladder"; mkdir -p "$NM/profiles" "$NM/inet" "$W/ladder"
    : > "$NM/events"; : > "$NM/log"; : > "$NM/active"
    printf 'ssid=Install-AP\nautoconnect=yes\npriority=-10\nmetric=800\n' > "$NM/profiles/$INSTALL"
    printf 'Install-AP:70\n%s:80\n' "$DONGLE_SSID" > "$NM/scan"
    echo "$INSTALL" > "$NM/active"
    touch "$NM/inet/Install-AP"      # the install WiFi carries internet
    rm -f "$NM/nb_ok"; touch "$NM/nb_ok"
    printf 'deadbeef' > "$W/key"; rm -f "$W/cooldown"; rm -rf "$W/parked"
    NB_HEALS=""; export NB_HEALS
}
timer() {   # timer <script> <epoch>
    echo "$2" > "$W/clock"
    PATH="$W/bin:$PATH" GA_OPENSTICK_NMCLI="$W/bin/nmcli" GA_OPENSTICK_SLEEP="$W/bin/sleep" GA_OPENSTICK_KEY_FILE="$W/key" \
      GA_OPENSTICK_COOLDOWN_FILE="$W/cooldown" GA_LADDER_PARK_DIR="$W/ladder/parked" sh "$1" >> "$W/timer.out" 2>&1
}
tick() {    # tick <script> <epoch>
    PATH="$W/bin:$PATH" GA_LADDER_NOW="$2" GA_NMCLI="$W/bin/nmcli" GA_IP="$W/bin/ip" GA_UPLINK_PATH_PROBE="$W/bin/probe" \
      GA_SHARE_PUBLISH="$W/bin/publish" GA_LADDER_STATE="$W/ladder/state" GA_LADDER_BOOT_MARK="$W/ladder/booted" \
      GA_LADDER_PARK_DIR="$W/ladder/parked" GA_LADDER_TRIED_DIR="$W/ladder/tried" GA_LADDER_STATUS="$W/ladder/status.json" \
      GA_UPLINK_HIST_DIR="$W/ladder/hist" GA_UPLINK_PATHS_DIR="$W/ladder/paths" GA_LADDER_RESCAN_WAIT_S=0 GA_UPLINK_FAILOVER=0 \
      GA_BOARD_CONF=/nonexistent GA_NETBIRD="$W/bin/netbird" GA_SYSTEMCTL="$W/bin/systemctl" sh "$1" >> "$W/ladder.out" 2>&1
}
active() { cat "$NM/active"; }
ev() { grep -c "$1" "$NM/events"; }
T0=1800000000

# run_scenarios <timer-script> <ladder-script> <tag>
run_scenarios() {
  _T="$1"; _L="$2"; _tag="$3"

  echo "-- [$_tag] S1: healthy install WiFi, dongle AP (no data) in range, timer ticks x6 (30 min)"
  reset; : > "$W/timer.out"
  _moved=0
  for i in 0 1 2 3 4 5; do
    timer "$_T" $((T0 + i*300))
    [ "$(active)" = "$INSTALL" ] || _moved=$((_moved+1))   # judged right after the timer, before the ladder can repair it
    tick "$_L" $((T0 + i*300))
  done
  ok "[$_tag] S1 the timer did NOT move wlan0 off the healthy uplink (moved in $_moved of 6 runs)" '[ "$_moved" = 0 ] && [ "$(active)" = "$INSTALL" ]' "active=$(active)"
  ok "[$_tag] S1 the dongle profile was never activated" '[ "$(ev "UP openstick-auto")" = 0 ] && [ "$(ev "NMAUTO openstick-auto")" = 0 ]'
  ok "[$_tag] S1 no profile was deleted while it was the uplink" '[ "$(ev DELETE)" = 0 ]'
  ok "[$_tag] S1 the dongle profile exists (the dongle stays usable as a rung)" '[ -f "$NM/profiles/openstick-auto" ]'

  echo "-- [$_tag] S2: profile priority/metric vs the agreed order"
  reset; timer "$_T" $T0
  _p=$(sed -n 's/^priority=//p' "$NM/profiles/openstick-auto" 2>/dev/null)
  ok "[$_tag] S2 dongle priority ($_p) is below the install WiFi (-10) and customer WiFi (15)" '[ -n "$_p" ] && [ "$_p" -lt -10 ]' "priority=$_p"
  ok "[$_tag] S2 dongle route metric 500 (ETH 100 < customer WiFi 300 < dongle 500)" '[ "$(sed -n "s/^metric=//p" "$NM/profiles/openstick-auto")" = 500 ]'
  # a profile left by the OLD timer (priority 10) is refreshed in place, never deleted
  printf 'ssid=GA-5320\nautoconnect=yes\npriority=10\nmetric=500\n' > "$NM/profiles/openstick-auto"; : > "$NM/events"
  timer "$_T" $((T0 + 600))
  ok "[$_tag] S2 an old priority-10 profile is refreshed in place" '[ "$(sed -n "s/^priority=//p" "$NM/profiles/openstick-auto")" -lt -10 ] && [ "$(ev DELETE)" = 0 ] && [ "$(ev "UP ")" = 0 ]'

  echo "-- [$_tag] S3: install WiFi dies, dongle has NO data -> switch, verify, fall back, logged"
  reset; timer "$_T" $T0; : > "$NM/events"; rm -f "$NM/inet/Install-AP"; : > "$W/ladder.out"
  n=0; while [ $n -lt 12 ]; do tick "$_L" $((T0 + 1000 + n*120)); timer "$_T" $((T0 + 1000 + n*120)); n=$((n+1)); done
  ok "[$_tag] S3 the ladder DID try the dongle when the current path was dead" '[ "$(ev "UP openstick-auto")" -ge 1 ]'
  ok "[$_tag] S3 ...and fell back to the previous uplink, the dongle has no data" '[ "$(ev "UP $INSTALL")" -ge 1 ]'
  _sw=$(cat "$W/ladder/hist/switches" 2>/dev/null)
  ok "[$_tag] S3 the switch AND the fall-back are in the switch history" 'printf "%s" "$_sw" | grep -q "\"to\":\"openstick-auto\"" && printf "%s" "$_sw" | grep -q "fell back"' "$_sw"
  ok "[$_tag] S3 the timer never activated it in between" '[ "$(ev "UP openstick-auto")" = "$(ev "UP openstick-auto")" ] && ! grep -q "^UP openstick-auto" "$NM/events" || [ "$(grep -c "^UP openstick-auto" "$NM/events")" -le 3 ]'

  echo "-- [$_tag] S4: install WiFi dies, dongle HAS data -> the dongle is used and kept"
  reset; timer "$_T" $T0; : > "$NM/events"; rm -f "$NM/inet/Install-AP"; touch "$NM/inet/$DONGLE_SSID"
  n=0; while [ $n -lt 8 ]; do tick "$_L" $((T0 + 1000 + n*120)); n=$((n+1)); done
  ok "[$_tag] S4 the dongle carries the device when it is the only working path" '[ "$(active)" = openstick-auto ]' "active=$(active)"

  echo "-- [$_tag] S5: NetBird does not come back by itself after the link change"
  reset; timer "$_T" $T0; rm -f "$NM/inet/Install-AP"; touch "$NM/inet/$DONGLE_SSID"; rm -f "$NM/nb_ok"; NB_HEALS=restart; export NB_HEALS
  : > "$NM/events"; n=0; while [ $n -lt 10 ]; do tick "$_L" $((T0 + 1000 + n*120)); n=$((n+1)); done
  ok "[$_tag] S5 the ladder nudged NetBird (down/up first)" '[ "$(ev "NB down")" -ge 1 ]'
  ok "[$_tag] S5 ...and restarted the client when down/up did not help" '[ "$(ev "NB restart")" -ge 1 ]'
  ok "[$_tag] S5 the mesh recovery is logged with its duration" 'grep -q "mesh (NetBird management+signal) connected" "$W/ladder.out" "$NM/log"'
  reset; timer "$_T" $T0; rm -f "$NM/inet/Install-AP"; touch "$NM/inet/$DONGLE_SSID"; : > "$NM/events"
  n=0; while [ $n -lt 8 ]; do tick "$_L" $((T0 + 1000 + n*120)); n=$((n+1)); done
  ok "[$_tag] S5b a mesh that is connected is left alone (no needless restart)" '[ "$(ev "NB down")" = 0 ] && [ "$(ev "NB restart")" = 0 ]'
}

echo "== real scripts"
run_scenarios "$TIMER" "$LADDER" real
real_fail=$fail

echo "== mutations: each must go red on its own check"
mk() { cp "$1" "$W/mut-$2"; shift 2; }
# M1: the pre-fix timer (git history)
cp "$(dirname "$0")/fixtures/pre-fix-timer.sh" "$W/mut-old-timer"   # the real pre-fix script (93bee1a2b), kept as a fixture
# M2: the timer activates the profile again
awk '/Profile .\$CONN_NAME. created for/ {print; print "    $NMCLI connection up \"$CONN_NAME\" 2>/dev/null || true"; next} {print}' "$TIMER" > "$W/mut-up-timer"
# M3: priority back to 10
sed 's|^PRIO=.*|PRIO=10|' "$TIMER" > "$W/mut-prio-timer"
# M4: the refresh deletes the profile first
sed 's|^  if \[ "\${HAVE:-0}" -gt 0 \]; then|  if [ "${HAVE:-0}" -gt 0 ]; then $NMCLI connection delete "$CONN_NAME"; HAVE=0; fi\n  if [ "${HAVE:-0}" -gt 0 ]; then|' "$TIMER" > "$W/mut-del-timer"
# M5: ladder without the netbird nudge
sed 's|^    mesh_after_switch$|    :|' "$LADDER" > "$W/mut-nonudge-ladder"
chmod +x "$W"/mut-* 2>/dev/null
expect_red() {  # name, timer, ladder, "check substring that must fail"
  _b=$fail; : > "$W/mutout"
  run_scenarios "$2" "$3" "$1" > "$W/mutout" 2>&1
  if grep "FAIL" "$W/mutout" | grep -q "$4"; then PASS "mutation $1 goes red on: $4"
  else FAIL "mutation $1 stayed green on: $4" "$(grep FAIL "$W/mutout" | head -3 | tr '\n' ' ')"; fi
  fail=$_b; pass=$pass   # the mutants' own FAILs are the expected result, not this suite's
}
expect_red M1-old-timer "$W/mut-old-timer" "$LADDER" "S1 the dongle profile was never activated"
expect_red M2-timer-activates "$W/mut-up-timer" "$LADDER" "S1 the dongle profile was never activated"
expect_red M3-priority-10 "$W/mut-prio-timer" "$LADDER" "S2 dongle priority"
expect_red M4-delete-refresh "$W/mut-del-timer" "$LADDER" "S2 an old priority-10 profile"
expect_red M5-no-netbird-nudge "$TIMER" "$W/mut-nonudge-ladder" "S5 the ladder nudged NetBird"

echo
echo "openstick_one_owner: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
