#!/bin/sh
# world.sh - a small stateful NetworkManager WORLD for the uplink handover tests.
#
# The subject under test is the REAL /usr/sbin/ga-uplink-ladder, run tick after
# tick against this world with a simulated clock (GA_LADDER_NOW). The older
# tests/ga_tests/uplink_ladder suite answers one tick from canned strings; the
# handovers (failover, return, reboot in the middle) are SEQUENCES, and a canned
# stub cannot show that the device really ends up on a rung that works. This
# world has consequences: bringing a profile up drops the previous association on
# the one radio, a wrong password fails the join, a network without internet
# joins but is not `full`, and NM probes only every GA_SIM_NM_INTERVAL_S (the
# real value of 50-ga.conf: 600 s) - which is what makes the real failover slow.
#
# Everything stateful lives under $W. Only the seam to the network is faked
# (nmcli, ip, logger, netbird, systemctl, the per-path probe).
#
# Sourced by test.sh and selftest.sh.   Needs: sh, jq, coreutils.

: "${GA_SIM_TICK_S:=130}"           # 120 s timer + 15 s accuracy window, minus nothing: measured spacing was 96-154 s
: "${GA_SIM_NM_INTERVAL_S:=600}"    # [connectivity] interval in 50-ga.conf (read LIVE by test.sh, not assumed)

LADDER="${GA_HANDOVER_LADDER:-$ROOT/buildroot-external/rootfs-overlay/usr/sbin/ga-uplink-ladder}"
PUBLISH_BIN="$ROOT/buildroot-external/rootfs-overlay/usr/libexec/ga-share-publish"

# ---- the fake binaries -------------------------------------------------------
world_build_stubs() {   # world_build_stubs <dir>
    _d="$1"; mkdir -p "$_d"
    cat > "$_d/nmcli" <<'STUB'
#!/bin/sh
# stateful fake nmcli. state: $W/profiles  name|type|prio|autoconnect|ssid
. "$W/lib.sh"
echo "$*" >> "$W/nm.all"
args="$*"
case "$args" in
  *"-f CONNECTIVITY general status")        cat "$W/cached" ;;
  "networking connectivity check")          nm_force_probe ;;
  *"-f NAME,DEVICE connection show --active") nm_active_list ;;
  *"-t -f NAME connection show --active")   nm_active_list | cut -d: -f1 ;;
  *"-t -f NAME connection show")            cut -d'|' -f1 "$W/profiles" ;;
  *"-f NAME,TYPE,AUTOCONNECT connection show") awk -F'|' '{print $1":"$2":"$4}' "$W/profiles" ;;
  *"-f connection.type connection show "*)  for _a; do :; done; echo "connection.type:$(prof_field "$_a" 2)" ;;
  *"-f connection.interface-name connection show "*) for _a; do :; done
        [ "$(prof_field "$_a" 2)" = 802-3-ethernet ] && echo "connection.interface-name:eth0" || echo "connection.interface-name:wlan0" ;;
  *"-f 802-11-wireless.ssid connection show "*) for _a; do :; done; echo "802-11-wireless.ssid:$(prof_field "$_a" 5)" ;;
  *"-f connection.autoconnect-priority connection show "*) for _a; do :; done; echo "connection.autoconnect-priority:$(prof_field "$_a" 3)" ;;
  *"-f SSID device wifi list")              cat "$W/scan" ;;
  "device wifi rescan")                     cp "$W/air" "$W/scan" ;;
  *"-f GENERAL.CONNECTION device show "*)   for _a; do :; done
        if [ "$_a" = eth0 ]; then echo "GENERAL.CONNECTION:$(cat "$W/eth_active" 2>/dev/null)"; else echo "GENERAL.CONNECTION:$(cat "$W/active" 2>/dev/null)"; fi ;;
  *"-t -f DEVICE,TYPE,STATE device")        : ;;
  *"connection modify "*)
        n="$3"; [ "$2" = modify ] && n="$3"
        case "$args" in
          *"connection.autoconnect yes"*) prof_set "$n" 4 yes; nm_autoconnect_if_idle ;;
          *"connection.autoconnect no"*)  prof_set "$n" 4 no ;;
        esac ;;
  *"connection down "*)  for _a; do :; done; nm_down "$_a" ;;
  *"connection up "*)    for _a; do :; done; nm_up "$_a" ;;
  *"device modify eth0 ipv4.route-metric"*) echo 1 > "$W/eth_demoted" ;;
  *"device reapply eth0")                  rm -f "$W/eth_demoted" ;;
  *) : ;;
esac
exit 0
STUB
    cat > "$_d/ip" <<'STUB'
#!/bin/sh
. "$W/lib.sh"
d=""; while [ $# -gt 0 ]; do [ "$1" = dev ] && d="$2"; shift; done
r=$(default_dev)
if [ -n "$d" ]; then
    # per-device query: eth0 has a default route while it is up (demoted or not)
    if [ "$d" = eth0 ] && [ -s "$W/eth_active" ]; then echo "default dev eth0 scope link"; fi
    if [ "$d" = wlan0 ] && [ -s "$W/active" ]; then echo "default dev wlan0 scope link"; fi
else
    # winner first, then every other interface that still has a default route (a demoted eth0 sorts last)
    [ -n "$r" ] && echo "default dev $r scope link"
    if [ "$r" != eth0 ] && [ -s "$W/eth_active" ]; then echo "default dev eth0 scope link metric 20000"; fi
    if [ "$r" != wlan0 ] && [ -s "$W/active" ]; then echo "default dev wlan0 scope link metric 600"; fi
fi
exit 0
STUB
    cat > "$_d/logger" <<'STUB'
#!/bin/sh
# logger -t TAG -p daemon.PRIO MSG  ->  "<simulated epoch> <prio> <tag> <msg>"
tag=""; pr=""; while [ $# -gt 1 ]; do case "$1" in -t) tag="$2"; shift 2 ;; -p) pr="$2"; shift 2 ;; *) shift ;; esac; done
printf '%s %s %s %s\n' "$(cat "$W/now")" "${pr#daemon.}" "$tag" "$1" >> "$W/journal"
STUB
    cat > "$_d/path-probe" <<'STUB'
#!/bin/sh
. "$W/lib.sh"
for i; do
  v=$(path_verdict "$i")
  printf '{"iface":"%s","verdict":"%s","ok":0,"of":3,"ms_median":null,"reason":"sim"}\n' "$i" "$v"
done
STUB
    cat > "$_d/netbird" <<'STUB'
#!/bin/sh
# only what the ladder calls: status --json, down, up
. "$W/lib.sh"
case "$*" in
  *"status --json") nb_status ;;
  *" down") echo down >> "$W/nb.calls"; nb_heal down ;;
  *" up")   echo up   >> "$W/nb.calls"; nb_heal up ;;
esac
exit 0
STUB
    cat > "$_d/systemctl" <<'STUB'
#!/bin/sh
echo "systemctl $*" >> "$W/nb.calls"; . "$W/lib.sh"; nb_heal restart; exit 0
STUB
    # the ladder's in-run wait (the fast re-check, Odoo #2373): the world's clock moves, and a scripted change of the network happens
    # during that wait. $W/sleep.script has one line per wait, "<net> <state>" or "-" (nothing), consumed in order.
    cat > "$_d/sleep" <<'STUB'
#!/bin/sh
echo $(( $(cat "$W/now") + ${1:-0} )) > "$W/now"
[ -s "$W/sleep.script" ] || exit 0
l=$(sed -n 1p "$W/sleep.script"); sed -i 1d "$W/sleep.script"
case "$l" in ""|"-") ;; *) set -- $l; echo "$2" > "$W/net.$1" ;; esac
exit 0
STUB
    chmod +x "$_d"/nmcli "$_d"/ip "$_d"/logger "$_d"/path-probe "$_d"/netbird "$_d"/systemctl "$_d"/sleep
}

# ---- the world's own functions (sourced by every stub) ------------------------
world_build_lib() {
    cat > "$W/lib.sh" <<'LIB'
prof_field() { awk -F'|' -v n="$1" -v f="$2" '$1==n {print $f; exit}' "$W/profiles"; }
prof_set()   { awk -F'|' -v n="$1" -v f="$2" -v v="$3" 'BEGIN{OFS="|"} $1==n {$f=v} {print}' "$W/profiles" > "$W/profiles.t" && mv "$W/profiles.t" "$W/profiles"; }
in_air()     { grep -qxF -- "$1" "$W/air"; }
net_of()     { cat "$W/net.$1" 2>/dev/null || echo none; }          # verdict a network gives: full|limited|portal|none
pw_bad()     { grep -qxF -- "$1" "$W/badpw" 2>/dev/null; }
joinable()   {   # profile -> 0 when it can associate right now
    _t=$(prof_field "$1" 2); [ -n "$_t" ] || return 1
    if [ "$_t" = 802-3-ethernet ]; then [ "$(cat "$W/eth_carrier")" = 1 ]; return; fi
    in_air "$(prof_field "$1" 5)" && ! pw_bad "$1"
}
verdict_of_conn() {   # profile -> what NM's probe would say through it
    _t=$(prof_field "$1" 2)
    if [ "$_t" = 802-3-ethernet ]; then cat "$W/eth_net" 2>/dev/null || echo none; else net_of "$(prof_field "$1" 5)"; fi
}
default_conn() {   # name of the connection carrying the default route
    if [ -s "$W/eth_active" ] && [ ! -f "$W/eth_demoted" ]; then cat "$W/eth_active"; return; fi
    if [ -s "$W/active" ]; then cat "$W/active"; return; fi
    if [ -s "$W/eth_active" ]; then cat "$W/eth_active"; fi
}
default_dev() {
    if [ -s "$W/eth_active" ] && [ ! -f "$W/eth_demoted" ]; then echo eth0; return; fi
    if [ -s "$W/active" ]; then echo wlan0; return; fi
    if [ -s "$W/eth_active" ]; then echo eth0; fi
}
path_verdict() {   # per-path probe: clean only when the path's network is full
    if [ -f "$W/probe.$1" ]; then cat "$W/probe.$1"; return; fi
    if [ "$1" = eth0 ]; then _c=$(cat "$W/eth_active" 2>/dev/null); else _c=$(cat "$W/active" 2>/dev/null); fi
    [ -n "$_c" ] || { echo no_route; return; }
    case "$(verdict_of_conn "$_c")" in full) echo clean ;; limited|portal) echo unclean ;; *) echo dead ;; esac
}
nm_active_list() {
    [ -s "$W/active" ] && echo "$(cat "$W/active"):wlan0"
    [ -s "$W/eth_active" ] && echo "$(cat "$W/eth_active"):eth0"
    return 0
}
nm_force_probe() {
    _c=$(default_conn)
    if [ -n "$_c" ]; then _v=$(verdict_of_conn "$_c"); else _v=none; fi
    echo "$_v" > "$W/cached"; echo "$_v"
    echo $(( $(cat "$W/now") + GA_SIM_NM_INTERVAL_S )) > "$W/nm_next"
}
nm_activated() {   # NM re-probes soon after a connection change
    echo $(( $(cat "$W/now") + 10 )) > "$W/nm_next"
}
nm_autoconnect() {   # pick what NM would bring up by itself (ethernet device and wifi radio separately)
    if [ ! -s "$W/eth_active" ] && [ "$(cat "$W/eth_carrier")" = 1 ]; then
        _e=$(awk -F'|' '$2=="802-3-ethernet" && $4=="yes" {print $1; exit}' "$W/profiles")
        if [ -n "$_e" ]; then echo "$_e" > "$W/eth_active"; nm_activated; fi
    fi
    if [ ! -s "$W/active" ]; then
        _best=""; _bp=""
        while IFS='|' read -r _n _t _p _a _s; do
            [ "$_t" = 802-11-wireless ] && [ "$_a" = yes ] && joinable "$_n" || continue
            [ -f "$W/noauto.$_n" ] && continue
            if [ -z "$_best" ] || [ "$_p" -gt "$_bp" ]; then _best="$_n"; _bp="$_p"; fi
        done < "$W/profiles"
        if [ -n "$_best" ]; then echo "$_best" > "$W/active"; nm_activated; fi
    fi
}
nm_autoconnect_if_idle() { nm_autoconnect; }
nm_down() {
    [ "$(cat "$W/active" 2>/dev/null)" = "$1" ] && : > "$W/active"
    [ "$(cat "$W/eth_active" 2>/dev/null)" = "$1" ] && : > "$W/eth_active"
    nm_autoconnect
    return 0
}
nm_up() {   # one radio: bringing a wifi profile up drops the previous association first
    _t=$(prof_field "$1" 2); [ -n "$_t" ] || return 10
    if [ "$_t" = 802-3-ethernet ]; then
        joinable "$1" && { echo "$1" > "$W/eth_active"; nm_activated; return 0; }; return 4
    fi
    : > "$W/active"
    if joinable "$1"; then echo "$1" > "$W/active"; nm_activated; return 0; fi
    nm_autoconnect
    return 4
}
nb_status() {
    _m=$(cat "$W/nb_mgmt" 2>/dev/null || echo true); _s=$(cat "$W/nb_signal" 2>/dev/null || echo true)
    _r=$(cat "$W/nb_relays" 2>/dev/null || echo 3);  _p=$(cat "$W/nb_peers" 2>/dev/null || echo 2)
    printf '{"management":{"connected":%s},"signal":{"connected":%s},"relays":{"total":3,"available":%s},"peers":{"total":3,"connected":%s}}\n' "$_m" "$_s" "$_r" "$_p"
}
nb_heal() {   # what a down/up or restart repairs, per the world's setting: none | downup | restart
    _h=$(cat "$W/nb_heals" 2>/dev/null || echo downup)
    case "$_h:$1" in downup:up|downup:restart|restart:restart) echo true > "$W/nb_mgmt"; echo true > "$W/nb_signal" ;; esac
}
LIB
}

# ---- driving it ---------------------------------------------------------------
world_init() {   # world_init <workdir>   -> a device on Wi-Fi A with B and the dongle D as spares
    W="$1"; export W
    rm -rf "${W:?}"; mkdir -p "$W/stubs" "$W/hist" "$W/sys/eth0" "$W/sys/wlan0"
    world_build_lib; world_build_stubs "$W/stubs"
    echo 1000000 > "$W/now"
    # name|type|autoconnect-priority|autoconnect|ssid   (priorities as on the K10: install -10, dongle -20)
    printf 'wifiA|802-11-wireless|-10|yes|NetA\nwifiB|802-11-wireless|-15|yes|NetB\ndongle|802-11-wireless|-20|yes|GA-0000\n' > "$W/profiles"
    printf 'NetA\nNetB\nGA-0000\n' > "$W/air"; cp "$W/air" "$W/scan"
    echo full > "$W/net.NetA"; echo full > "$W/net.NetB"; echo full > "$W/net.GA-0000"
    echo 0 > "$W/eth_carrier"; echo none > "$W/eth_net"; printf '0\n' > "$W/sys/eth0/carrier"
    : > "$W/active"; : > "$W/eth_active"; : > "$W/journal"; : > "$W/nm.all"; : > "$W/badpw"; : > "$W/nb.calls"
    echo wifiA > "$W/active"; echo full > "$W/cached"
    echo $(( 1000000 + GA_SIM_NM_INTERVAL_S )) > "$W/nm_next"
    ( . "$W/lib.sh"; echo ) >/dev/null
    SIM_BOOT_ID=1
}

world_env() {   # the environment the ladder runs with (every path moved into $W)
    GA_NMCLI="$W/stubs/nmcli" GA_IP="$W/stubs/ip" PATH="$W/stubs:$PATH" W="$W" \
    GA_NETBIRD="$W/stubs/netbird" GA_SYSTEMCTL="$W/stubs/systemctl" GA_JQ="${GA_JQ:-jq}" \
    GA_UPLINK_PATH_PROBE="$W/stubs/path-probe" GA_UPLINK_PATHS_DIR="$W/run/paths" \
    GA_LADDER_STATE="$W/run/state" GA_LADDER_BOOT_MARK="$W/run/booted" GA_LADDER_PARK_DIR="$W/run/parked" \
    GA_LADDER_TRIED_DIR="$W/run/tried" GA_LADDER_STATUS="$W/status.json" GA_SHARE_PUBLISH="$PUBLISH_BIN" \
    GA_SHARE_STAGE_DIR="$W/stage" GA_UPLINK_HIST_DIR="$W/hist" GA_LADDER_SYS_NET="$W/sys" \
    GA_BOARD_CONF="$W/no-board.conf" GA_LADDER_RESCAN_WAIT_S=0 GA_UPLINK_STRIKE_GAP_S=0 \
    GA_LADDER_SLEEP="$W/stubs/sleep" GA_LADDER_NOW="$(cat "$W/now")" "$@"
}

sim_nm_step() {   # NM's own periodic probe, at its own interval
    . "$W/lib.sh"
    _n=$(cat "$W/now")
    if [ "$_n" -ge "$(cat "$W/nm_next")" ]; then nm_force_probe >/dev/null; fi
}

sim_tick() {   # one timer period: time passes, NM does its thing, the ladder runs once
    mkdir -p "$W/run"
    echo $(( $(cat "$W/now") + GA_SIM_TICK_S )) > "$W/now"
    sim_nm_step
    env -i HOME=/tmp PATH="$W/stubs:/usr/bin:/bin" $(world_env_pairs) ${GA_SIM_EXTRA:-} sh "${GA_HANDOVER_LADDER_RUN:-$LADDER}" >/dev/null 2>&1
    SIM_TICKS=$(( ${SIM_TICKS:-0} + 1 ))
}
world_env_pairs() {   # world_env as KEY=VALUE words (no spaces in any value: the workdir is a mktemp path)
    world_env env | grep -E '^(GA_|PATH=|W=)' | grep -v '^PATH=' | tr '\n' ' '
    printf 'W=%s ' "$W"
    [ -z "${SIM_KEEP_VOLATILE:-}" ] || printf 'GA_LADDER_PARK_KEEP_DIR=%s/run/keep ' "$W"
}
sim_ticks() { _i=0; while [ "$_i" -lt "$1" ]; do sim_tick; _i=$((_i+1)); done; }
sim_now() { cat "$W/now"; }

sim_reboot() {   # /run is gone, NM re-autoconnects by what is persisted (autoconnect flags, NOT the parked dir)
    rm -rf "$W/run" "$W/stage"; : > "$W/active"; : > "$W/eth_active"; rm -f "$W/eth_demoted"
    SIM_BOOT_ID=$((SIM_BOOT_ID + 1))
    echo $(( $(cat "$W/now") + 60 )) > "$W/now"      # a boot takes about a minute
    . "$W/lib.sh"; cp "$W/air" "$W/scan"
    # NM autoconnects honouring autoconnect=no (a parked rung stays down until the ladder's first tick unparks it)
    nm_autoconnect; echo $(( $(cat "$W/now") + 10 )) > "$W/nm_next"; nm_force_probe >/dev/null
}

# ---- world events the scenarios use ------------------------------------------
w_sleep_script() { printf '%s\n' "$@" > "$W/sleep.script"; }   # w_sleep_script "-" "NetA full": what happens during the 1st, 2nd ... in-run wait
w_net()    { echo "$2" > "$W/net.$1"; }                       # w_net NetA limited
w_air()    {   # w_air NetA 0|1 - the AP vanishes / appears; an associated radio loses it at once
    . "$W/lib.sh"
    if [ "$2" = 1 ]; then grep -qxF -- "$1" "$W/air" || echo "$1" >> "$W/air"
    else grep -vxF -- "$1" "$W/air" > "$W/air.t"; mv "$W/air.t" "$W/air"
         a=$(cat "$W/active" 2>/dev/null)
         if [ -n "$a" ] && [ "$(prof_field "$a" 5)" = "$1" ]; then : > "$W/active"; nm_autoconnect; fi
    fi
    [ -n "${SIM_STALE_SCAN:-}" ] || cp "$W/air" "$W/scan"
}
w_badpw()  { if [ "$2" = 1 ]; then echo "$1" >> "$W/badpw"; else grep -vxF -- "$1" "$W/badpw" > "$W/badpw.t"; mv "$W/badpw.t" "$W/badpw"; fi; }
w_eth()    { echo "$1" > "$W/eth_carrier"; echo "$1" > "$W/sys/eth0/carrier"; . "$W/lib.sh"; [ "$1" = 1 ] && nm_autoconnect || { : > "$W/eth_active"; rm -f "$W/eth_demoted"; }; }
w_eth_net(){ echo "$1" > "$W/eth_net"; }
w_add_eth(){ printf 'ethP|802-3-ethernet|-999|yes|\n' >> "$W/profiles"; }
w_nb()     { echo "$2" > "$W/nb_$1"; }                        # w_nb relays 0 | mgmt false | heals none

# ---- observations -------------------------------------------------------------
o_conn()   { ( . "$W/lib.sh"; default_conn ); }               # what carries the default route
verdict_of_conn_w() { ( . "$W/lib.sh"; verdict_of_conn "$1" ); }
o_switches() { grep -c ' SWITCH seq=' "$W/journal" 2>/dev/null || true; }
o_parked() { ls "$W/run/parked" 2>/dev/null | tr '\n' ' '; }
o_journal_has() { grep -q -- "$1" "$W/journal"; }
o_autoconnect() { ( . "$W/lib.sh"; prof_field "$1" 4 ); }

# sim_until <cmd> <max_seconds>: tick until <cmd> is true. Sets ELAPSED (simulated
# seconds since the call) and returns 0 when it held within the limit. 1 = limit hit.
sim_until() {
    _t0=$(sim_now); ELAPSED=0
    while :; do
        # A condition that became true only AFTER the limit is a failure. The check used to be at tick resolution (one tick late at
        # most); the ladder's in-run re-check moves the clock by up to 2 min inside one tick, so the overshoot must be refused here.
        if eval "$1"; then ELAPSED=$(( $(sim_now) - _t0 )); [ "$ELAPSED" -le "$2" ] && return 0; return 1; fi
        [ $(( $(sim_now) - _t0 )) -ge "$2" ] && { ELAPSED=$(( $(sim_now) - _t0 )); return 1; }
        sim_tick
    done
}
