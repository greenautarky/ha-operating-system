#!/bin/sh
# link_repair — the ladder's last rung, ga-recover and ga-watchdog-log together (Odoo #2112).
#
# The three LIVE scripts run minute by minute (ladder every 2 min) against one
# simulated device: NetworkManager, radio, cable, driver, clock, reboot. Only
# those seams are stubs. GA_REPO points it at another tree (red proof).
set -u
ROOT="${GA_REPO:-$(cd "$(dirname "$0")/../../.." && pwd)}"; OV="$ROOT/buildroot-external/rootfs-overlay/usr"
for f in sbin/ga-uplink-ladder libexec/ga-recover libexec/ga-watchdog-log libexec/ga-share-publish libexec/ga-services-conf.sh; do
    [ -f "$OV/$f" ] || { echo "FAIL: $f missing"; exit 1; }
done
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
W="$(mktemp -d -t link-repair-XXXXXX)" || exit 1
trap 'rm -rf "${W:?}"' EXIT
CASE=0; pass=0; fail=0
# ga-recover reads two paths that no environment variable may change (the bootloader guard of #1351 and
# the time-server marker). The test drives the live script with exactly those two literals pointed into the
# case directory (the same way the #1351 gates do); the guard literal must occur as ONE call, or this suite fails.
# the log helper runs with a no-op sync: only the sync of ga-recover itself may start an "install" in the tests
mkdir -p "$W/nosync"; printf '#!/bin/sh\nexit 0\n' > "$W/nosync/sync"; chmod +x "$W/nosync/sync"
printf '#!/bin/sh\nPATH="%s/nosync:$PATH" exec sh "%s/libexec/ga-watchdog-log" "$@"\n' "$W" "$OV" > "$W/wdlog"; chmod +x "$W/wdlog"
REC="$W/ga-recover"
sed -e 's#/usr/libexec/ga-bootloader-guard#$S/guard#g' -e 's#^CLOCK_SET=/run/systemd/timesync/synchronized#CLOCK_SET="$S/timesync"#' "$OV/libexec/ga-recover" > "$REC"; chmod +x "$REC"
[ "$(grep -c '/usr/libexec/ga-bootloader-guard active' "$OV/libexec/ga-recover")" = 1 ] && ! grep -q '/usr/libexec/ga-bootloader-guard' "$REC" \
    && [ "$(grep -c '^CLOCK_SET="\$S/timesync"' "$REC")" = 1 ] || { echo "FAIL: the two literals in ga-recover moved"; exit 1; }
chk() {
    if eval "$2"; then pass=$((pass+1)); echo "  PASS  $1"
    else fail=$((fail+1)); echo "  FAIL  $1 (events: $(tr '\n' ' ' < "$S/ev" | cut -c1-300))"; fi
}

# ---- the simulated device ---------------------------------------------------
B="$W/bin"; mkdir -p "$B"
stub() { printf '#!/bin/sh\n%s\n' "$2" > "$B/$1"; chmod +x "$B/$1"; }
stub ev 'echo "$(cat "$S/min"):$1" >> "$S/ev"'
# $S/prof: uuid|name|type|autoconnect|prio|timestamp|ssid
stub up 'l=$(awk -F"|" -v k="$1" "\$1==k||\$2==k{print;exit}" "$S/prof"); u=${l%%|*}; ev "up:$u"
case "$(echo "$l" | cut -d"|" -f3)" in
  *wireless) [ -f "$S/radio_ok" ] && grep -qxF -e "$(echo "$l" | cut -d"|" -f7)" "$S/scan" || exit 4; d=wlan0 ;;
  *) [ -f "$S/eth_ok" ] || exit 4; d=$ETHIF ;;
esac
echo "default dev $d scope link" > "$S/route"; echo "$u:$(echo "$l" | cut -d"|" -f2):$d" > "$S/active"; cat "$S/internet" > "$S/conn"; exit 0'
stub nmcli 'for _l; do :; done; P="$S/prof"
one() { awk -F"|" -v k="$_l" -v c="$1" "\$1==k||\$2==k{print \$c;exit}" "$P"; }
case "$*" in
  "-t -f CONNECTIVITY general status"|"networking connectivity check") cat "$S/conn" ;;
  "-t -f WIFI radio") cat "$S/radio" ;;
  *"-f NAME,DEVICE connection show --active") cut -d: -f2,3 "$S/active" ;;
  *"-f UUID,DEVICE connection show --active") cut -d: -f1,3 "$S/active" ;;
  *"-t -f NAME connection show --active") cut -d: -f2 "$S/active" ;;
  *"-f NAME,TYPE,AUTOCONNECT connection show") awk -F"|" "{print \$2\":\"\$3\":\"\$4}" "$P" ;;
  *"-t -f NAME connection show") cut -d"|" -f2 "$P" ;;
  "-t -f UUID,TYPE,AUTOCONNECT,AUTOCONNECT-PRIORITY,TIMESTAMP connection show") awk -F"|" "{print \$1\":\"\$3\":\"\$4\":\"\$5\":\"\$6}" "$P" ;;
  "-t -f UUID,TYPE,AUTOCONNECT connection show") awk -F"|" "{print \$1\":\"\$3\":\"\$4}" "$P" ;;
  "-t -f TYPE,AUTOCONNECT connection show") awk -F"|" "{print \$3\":\"\$4}" "$P" ;;
  *"-f connection.type connection show "*) echo "connection.type:$(one 3)" ;;
  *"-g connection.type connection show "*) one 3 ;;
  *"-g connection.uuid connection show "*) one 1 ;;
  *"-g connection.autoconnect connection show "*) one 4 ;;
  *"-f connection.interface-name connection show "*) echo "connection.interface-name:$ETHIF" ;;
  *"-f connection.autoconnect-priority connection show "*) echo "connection.autoconnect-priority:$(one 5)" ;;
  *"-g 802-11-wireless.ssid connection show "*) one 7 ;;
  *"-f 802-11-wireless.ssid connection show "*) echo "802-11-wireless.ssid:$(one 7)" ;;
  *"-f SSID device wifi list"*) cat "$S/scan" ;;
  *"-f BSSID device wifi list"*) sed "s/.*/AA/" "$S/scan" ;;
  *"connection up "*) up "$_l" || exit 4 ;;
  *"connection down "*) ev "down:$_l"; : > "$S/route"; : > "$S/active" ;;
  *"connection modify "*) ev modify
      case "$*" in *autoconnect*)
        k=$(echo "$*" | sed "s/.*modify //;s/^uuid //;s/ connection.autoconnect.*//")
        awk -F"|" -v OFS="|" -v k="$k" -v v="$_l" "\$1==k||\$2==k{\$4=v}{print}" "$P" > "$P.n" && mv "$P.n" "$P" ;;
      esac ;;
esac; exit 0'
stub ip 'for _d; do :; done
case "$*" in
  "link set "*) ev "link:$3-$4" ;;
  "-6 "*) cat "$S/route6" ;;
  *"default dev "*) grep " dev $_d " "$S/route" ;;
  *route*) cat "$S/route" ;;
esac; exit 0'
stub systemctl 'case "$1" in reboot) ev REBOOT; : > "$S/rebooted" ;; is-active) cat "$S/ota" ;; esac; exit 0'
stub busctl 'echo "s \"idle\""'
stub lsmod 'cat "$S/mods"'
stub rmmod '[ ! -f "$S/rmmod_fails" ] || exit 1; [ -z "${SLOW:-}" ] || /bin/sleep "$SLOW"; rm -f "$S/net/wlan0/device/driver/module"; sed -i "/^$1 /d" "$S/mods"; ev "rmmod:$1"'
stub modprobe 'if [ -f "$S/modprobe_fails" ] && [ "$(cat "$S/modprobe_fails")" -gt 0 ]; then echo $(( $(cat "$S/modprobe_fails") - 1 )) > "$S/modprobe_fails"; ev "modprobe-failed:$1"; exit 1; fi
echo "$1 1 0" >> "$S/mods"; ev "RELOAD:$1"; [ ! -d "$S/mod/$1" ] || ln -sfn "$S/mod/$1" "$S/net/wlan0/device/driver/module"; [ ! -f "$S/reload_heals" ] || : > "$S/radio_ok"; exit 0'
stub date 'case "$*" in *%s*) cat "$S/clock" ;; *) echo 2027-01-15T08:00:00Z ;; esac'
stub path-probe 'for i; do printf "{\"iface\":\"%s\",\"verdict\":\"clean\",\"ok\":3,\"of\":3,\"ms_median\":1,\"reason\":\"stub\"}\n" "$i"; done'
for c in sleep logger netbird mmcli; do stub "$c" 'exit 0'; done
stub docker 'exit 1'
stub sync '[ -z "${SLOW:-}" ] || /bin/sleep "$SLOW"; [ ! -f "$S/ota_on_sync" ] || echo activating > "$S/ota"; [ ! -f "$S/sync_fails" ]'

# A new device: offline iHost, "Home Net" in range, Ethernet NOT enabled although a cable is in.
# /run is a fresh directory per boot ($RUNDIR), $S/data survives a reboot.
boot() { BOOTS=$((BOOTS+1)); RUNDIR="$S/run$BOOTS"; mkdir "$RUNDIR"; U=240; }
new() {
    CASE=$((CASE+1)); S="$W/case$CASE"; ETHIF=eth0; export S ETHIF; BOOTS=0; m=0
    mkdir -p "$S/net/wlan0/device/driver" "$S/net/eth0" "$S/mod/rtw88_8723ds" "$S/mod/rtw88_8821cs" "$S/data" "$S/gm" "$S/share"; boot
    : > "$S/timesync"   # a device that has been online in this boot has a clock a time server set
    chip rtw88_8723ds; for f in ev route route6 active; do : > "$S/$f"; done
    echo none > "$S/conn"; echo full > "$S/internet"; echo enabled > "$S/radio"; echo inactive > "$S/ota"; echo 1 > "$S/net/eth0/carrier"
    printf 'u-home|home|802-11-wireless|yes|0|100|Home Net\nu-eth|Wired connection 1|802-3-ethernet|no|0|0|\n' > "$S/prof"
    printf 'Neighbour\nHome Net\n' > "$S/scan"
}
chip() { ln -sfn "$S/mod/$1" "$S/net/wlan0/device/driver/module"; printf '%s 1 0\nrtw88_core 1 1\n' "$1" > "$S/mods"; }
eth_enabled() { sed -i '/^u-eth/s/|no|/|yes|/' "$S/prof"; }
live() {   # run a live script with every path inside $S
    PATH="$B:$PATH" GA_LADDER_RESCAN_WAIT_S=0 GA_LADDER_TRIED_DIR="$RUNDIR/tried" GA_LADDER_SYS_NET="$S/net" GA_BOARD_CONF="$S/board.conf" \
    GA_LTE_APN_FILE="$S/none" GA_LADDER_STATE="$RUNDIR/state" GA_LADDER_BOOT_MARK="$RUNDIR/booted" GA_LADDER_PARK_DIR="$RUNDIR/parked" \
    GA_LADDER_STATUS="$S/share/u.json" GA_SHARE_PUBLISH="$OV/libexec/ga-share-publish" GA_SHARE_STAGE_DIR="$S/data/stage" \
    GA_UPLINK_PATH_PROBE="$B/path-probe" GA_UPLINK_PATHS_DIR="$RUNDIR/paths" GA_UPLINK_HIST_DIR="$S/data/ga-uplink.d" GA_UPLINK_STRIKE_GAP_S=0 \
    GA_UPLINK_ETH_IF="$ETHIF" GA_LADDER_NOW="$(cat "$S/clock")" GA_LADDER_UPTIME="$S/uptime" GA_RECOVER="${RECOVER_BIN:-$REC}" SLOW="${SLOW:-}" GA_RECOVER_MOD_S="${MOD_S:-20}" GA_RECOVER_SLEEP="${RSLEEP:-/bin/sleep}" GA_SUPERVISOR_DIR="$S/sup" \
    GA_RECOVER_KEEP="$S/data/ga-recover" GA_RECOVER_RUN="$RUNDIR/rec" GA_RECOVER_DATA="$S/data" GA_RECOVER_LAST_ACTION="$RUNDIR/last" \
    GA_RECOVER_SYS_NET="$S/net" GA_RECOVER_UPTIME="$S/uptime" GA_RECOVER_CONF="$S/none" GA_SERVICES_CONF_LIB="$OV/libexec/ga-services-conf.sh" \
    GA_GM_DATA_DIR="${GMDIR-$S/gm}" GA_DATA_ROOT_LIB="$OV/libexec/ga-data-root.sh" GA_WDLOG_BIN="$W/wdlog" GA_WDLOG_DIR="$S/data/wdlog" GA_WDLOG_SHARE="$S/share/w.json" \
      sh "$@" >> "$S/out" 2>&1
}
run() {   # MINUTES [minutes per tick: 2 as on the device, 10 for the day-long cases]
    _e=$((m + $1)); _st=${2:-2}
    while [ "$m" -lt "$_e" ]; do
        echo "$m" > "$S/min"; echo "$U.5 1" > "$S/uptime"; echo $((1800000000 + m*60)) > "$S/clock"
        if [ -f "$S/flap_min" ] && [ "$m" -ge "$(cat "$S/flap_min")" ] && [ -f "$S/radio_ok" ]; then   # a radio that hangs again after a boot
            rm "$S/radio_ok" "$S/flap_min"; : > "$S/route"; : > "$S/active"; echo none > "$S/conn"; fi
        [ ! -s "$S/route" ] || : > "$S/timesync"   # online: the time server sets the clock within seconds
        live "$OV/sbin/ga-uplink-ladder"
        if [ -f "$S/rebooted" ]; then
            rm -f "$S/rebooted" "$S/timesync"; boot; : > "$S/route"; : > "$S/active"; echo none > "$S/conn"; [ ! -f "$S/reboot_heals" ] || : > "$S/radio_ok"
            [ ! -f "$S/reboot_flaps" ] || { : > "$S/radio_ok"; echo $((m + _st + 60)) > "$S/flap_min"; }
        fi
        m=$((m+_st)); U=$((U+_st*60))
    done
}
runs() {   # SECONDS STEP_S: ticks every STEP_S seconds (timer, carrier trigger, re-checks); the event stamp is in seconds
    _e=$(($1)); _t=0
    while [ "$_t" -lt "$_e" ]; do
        echo "$_t" > "$S/min"; echo "$((U + _t)).5 1" > "$S/uptime"; echo $((1800000000 + _t)) > "$S/clock"
        [ ! -s "$S/route" ] || : > "$S/timesync"
        live "$OV/sbin/ga-uplink-ladder"
        _t=$((_t + $2))
    done
}
n() { grep -cE "$1" "$S/ev"; }
at() { grep -m1 -E "$1" "$S/ev" | cut -d: -f1; }
log() { jq -r '.entries[]|if .kind=="action" then "\(.seq) \(.watchdog) \(.action) \(.medium)" else "\(.seq) of \(.of) \(.result)" end' "$S/share/w.json" 2>/dev/null | paste -sd';' -; }

# ---- cases --------------------------------------------------------------------
rec() {   # ARGS of ga-recover; the call is made at second 1000 of a boot, clock 1800000000 (+ CLOCK_ADD)
    echo 0 > "$S/min"; echo "1000.5 1" > "$S/uptime"; echo $((1800000000 + ${CLOCK_ADD:-0})) > "$S/clock"; : > "$S/out"
    live "$REC" "$@"; RC=$?
}
recd() { echo $((1800000000 + ${CLOCK_ADD:-0})) > "$S/clock"; echo "1000.5 1" > "$S/uptime"; live "$REC" recovered t; }   # the uplink is healthy again

# Each "==" section below is a function. The sections are independent (every case starts with new(),
# its own directory and boot dirs), so they run in parallel groups; output and counts are printed in
# section order afterwards, exactly as a serial run prints them (LR_SERIAL=1 runs them one by one).
sec1() {
echo "== Wi-Fi"
new; : > "$S/reload_heals"; run 120
chk "LR-01 hung driver: one reload after 15 min, online, no reboot" '[ "$(n RELOAD)" = 1 ] && [ "$(at RELOAD)" -ge 15 ] && [ "$(at RELOAD)" -le 26 ] && [ "$(n REBOOT)" = 0 ] && [ -s "$S/route" ]'
chk "LR-12 the action is in the journal at warning" 'grep -q "^<4>ga-recover: uplink-ladder: wifi-driver" "$S/out"'
chk "LR-02 logged: what was done and that it helped" '[ "$(log)" = "1 uplink-ladder wifi-driver wifi;2 of 1 ok" ]'
new; : > "$S/reboot_heals"; run 120
chk "LR-03 the reload does not help: one reboot, then online" '[ "$(n RELOAD)" = 1 ] && [ "$(n REBOOT)" = 1 ] && [ -s "$S/route" ]'
chk "LR-04 the reboot is logged before it happens, its result after it" '[ "$(log)" = "1 uplink-ladder wifi-driver wifi;2 of 1 failed;3 uplink-ladder reboot device;4 of 3 ok" ]'
new; : > "$S/reload_heals"; run 26; rm "$S/reload_heals" "$S/radio_ok"; : > "$S/route"; : > "$S/active"; echo none > "$S/conn"; run 44
chk "LR-13 stuck again soon after a repair: the reload waits its 30 min, and no reboot without it" '[ "$(n RELOAD)" = 2 ] && [ "$(n REBOOT)" = 1 ] && [ "$(grep -E "RELOAD|REBOOT" "$S/ev" | cut -d: -f2 | tr "\n" " ")" = "RELOAD RELOAD REBOOT " ]'
chk "LR-14 ... and waiting is said once, not on every tick" '[ "$(grep -c "wifi-driver held" "$S/out")" = 1 ]'
new; : > "$S/radio_ok"; run 60
chk "LR-05 the ladder can connect by itself: no repair" '[ "$(n "RELOAD|REBOOT|link:")" = 0 ] && [ -s "$S/route" ]'
new; run 10080 10
chk "LR-06 no uplink for 7 days, stuck radio: ONE reboot (after it no time server has set the clock, so no second), reloads go on" '[ "$(n REBOOT)" = 1 ] && [ "$(n RELOAD)" -ge 8 ]'
new; echo Neighbour > "$S/scan"; run 1440 10
chk "LR-07 router off for a day: nothing" '[ "$(n "RELOAD|REBOOT|link:")" = 0 ]'
new; : > "$S/scan"; run 60
chk "LR-08 the radio hears nothing: reload at once, but no reboot before 12 h of silence" '[ "$(n RELOAD)" -ge 1 ] && [ "$(n REBOOT)" = 0 ]'
run 780
chk "LR-08b ... after 12 h of silence one reboot" '[ "$(n REBOOT)" = 1 ]'
new; echo disabled > "$S/radio"; run 120
chk "LR-09 Wi-Fi switched off: nothing" '[ "$(n "RELOAD|REBOOT")" = 0 ]'
new; chip rtw88_8821cs; : > "$S/reload_heals"; run 60
chk "LR-10 DSGW-210: its own driver is reloaded" '[ "$(n "RELOAD:rtw88_8821cs$")" = 1 ] && [ "$(n RELOAD)" = 1 ]'
new; : > "$S/reload_heals"; : > "$S/prof"; i=0
while [ $i -lt 43 ]; do echo "u-old$i|Supervisor wlan0|802-11-wireless|yes|0|$i|Old Net $i" >> "$S/prof"; i=$((i+1)); done
echo "u-right|Supervisor wlan0|802-11-wireless|yes|0|999|Home Net" >> "$S/prof"; run 60
chk "LR-11 43 leftover profiles with one name: the right uuid is connected" 'grep -q "^u-right:" "$S/active"'
}

sec2() {
echo "== Ethernet"
new; echo Neighbour > "$S/scan"; : > "$S/eth_ok"; run 1440 10
chk "LR-20 Ethernet NOT enabled, cable in, a day offline: never touched" '[ "$(n "link:|up:u-eth")" = 0 ] && grep -q "^u-eth|.*|no|" "$S/prof"'
chk "LR-24 ... and the ladder does not even ask for it" '! grep -q eth-relink "$S/out"'
new; echo Neighbour > "$S/scan"; : > "$S/out"; echo 0 > "$S/min"; echo "300.5 1" > "$S/uptime"; echo 1800000000 > "$S/clock"; live "$REC" act uplink-ladder eth-relink "test" u-eth
chk "LR-25 ga-recover itself refuses Ethernet that is not enabled" '[ "$(n "link:|up:")" = 0 ] && grep -q "held: Ethernet is not enabled" "$S/out"'
new; eth_enabled; echo Neighbour > "$S/scan"; run 60
chk "LR-21 Ethernet enabled and cable in: link down, then up; no reboot" '[ "$(n link:eth0-down)" = 1 ] && [ "$(grep link: "$S/ev" | tail -n 1 | cut -d: -f3)" = eth0-up ] && [ "$(n REBOOT)" = 0 ]'
new; eth_enabled; echo Neighbour > "$S/scan"; echo 0 > "$S/net/eth0/carrier"; run 120
chk "LR-22 no cable: nothing, and the ladder does not even ask ga-recover" '[ "$(n "link:|RELOAD|REBOOT")" = 0 ] && ! grep -q eth-relink "$S/out"'
new; ETHIF=end0; mv "$S/net/eth0" "$S/net/end0"; echo 'GA_ETH_IFACE=end0' > "$S/board.conf"; eth_enabled; echo Neighbour > "$S/scan"; run 60
chk "LR-23 DSGW-210: the port is end0" '[ "$(n link:end0-down)" = 1 ] && [ "$(n link:eth0)" = 0 ]'
}

sec3() {
echo "== connected, but no internet"
new; : > "$S/radio_ok"; echo limited > "$S/internet"; run 24
chk "LR-30 short outage behind the router: nothing" '[ "$(n "RELOAD|REBOOT|link:")" = 0 ] && [ -z "$(log)" ]'
a=$(n up:u-home); run 336
chk "LR-31 after 30 min one soft reconnect, only one in 6 h" '[ $(( $(n up:u-home) - a )) = 1 ] && [ "$(log)" = "1 uplink-ladder reconnect wifi" ]'
run 1080 10
chk "LR-32 for a day: every 6 h, never a reload or a reboot" '[ $(( $(n up:u-home) - a )) = 4 ] && [ "$(n "RELOAD|REBOOT|link:")" = 0 ]'
}

sec4() {
echo "== limits and side effects"
new; echo activating > "$S/ota"; run 120
chk "LR-40 OS install running: nothing" '[ "$(n "RELOAD|REBOOT")" = 0 ]'
new; echo GA_RECOVER_REBOOT=0 > "$S/data/ga-services.conf"; run 120
chk "LR-41 reboot off in the config: reload yes, reboot no" '[ "$(n RELOAD)" = 1 ] && [ "$(n REBOOT)" = 0 ]'
new; : > "$S/gm/ga-no-auto-reboot"; run 120
chk "LR-42 reboot off by the fleet-manager's marker" '[ "$(n RELOAD)" = 1 ] && [ "$(n REBOOT)" = 0 ]'
new; : > "$S/data/wdlog"; : > "$S/reload_heals"; run 60
chk "LR-43 the log cannot be written: the repair still happens" '[ "$(n RELOAD)" = 1 ] && [ -s "$S/route" ]'
new; mkdir "$S/data/.ga-wifi-recover-reboots"; run 120
chk "LR-44 the reboot record cannot be written: no reboot" '[ "$(n RELOAD)" = 1 ] && [ "$(n REBOOT)" = 0 ]'
new; : > "$S/radio_ok"; echo limited > "$S/internet"; echo "u-stick|GA-1234|802-11-wireless|yes|-10|50|GA-1234" >> "$S/prof"; echo GA-1234 >> "$S/scan"; run 6   # the ladder parks home at minute 4 (#1344: it returns at 6, so stop before)
cp -r "$S/data/ga-uplink.d/parked" "$S/before"; live "$REC" act uplink-ladder wifi-driver "test" u-stick
chk "LR-45 a parked profile: the driver reload leaves its record untouched" '[ -n "$(ls "$S/before")" ] && [ "$(n RELOAD)" = 1 ] && diff -r "$S/before" "$S/data/ga-uplink.d/parked"'
boot; run 2
chk "LR-46 ... and after a reboot the parked profile may connect again" 'grep -q "^u-home|home|802-11-wireless|yes|" "$S/prof"'
new; : > "$S/radio_ok"; echo "default dev wlan0 scope link" > "$S/route"; echo u-home:home:wlan0 > "$S/active"; echo full > "$S/conn"; run 1440 10
chk "LR-47 a healthy day: no action, no log entry" '[ "$(n "RELOAD|REBOOT|link:|up:|modify")" = 0 ] && [ ! -e "$S/data/wdlog" ]'
}

sec5() {
echo "== reboot limits under a bad clock, a bad record, a held guard (Odoo #2112 review)"
new; rm "$S/timesync"; run 120
chk "LR-50 no RTC, the clock not set by a time server: reload yes, reboot no, said once" '[ "$(n RELOAD)" = 1 ] && [ "$(n REBOOT)" = 0 ] && [ "$(grep -c "^<4>ga-recover: .*held: the clock is not set" "$S/out")" = 1 ] && [ ! -e "$S/data/.ga-wifi-recover-reboots" ]'
new; L="$S/data/.ga-wifi-recover-reboots"; echo garbage > "$L"; rec act t reboot why
chk "LR-51 a reboot record with a garbage line: no reboot" '[ $RC = 3 ] && grep -q "record is damaged" "$S/out" && [ "$(n REBOOT)" = 0 ]'
new; L="$S/data/.ga-wifi-recover-reboots"; : > "$L"; rec act t reboot why
chk "LR-52 an EMPTY reboot record: no reboot" '[ $RC = 3 ] && grep -q "record is damaged" "$S/out" && [ "$(n REBOOT)" = 0 ]'
new; L="$S/data/.ga-wifi-recover-reboots"; echo $((1800000000 + 864000)) > "$L"; rec act t reboot why
chk "LR-53 a reboot record dated 10 days ahead: no reboot" '[ $RC = 3 ] && grep -q "dated in the future" "$S/out" && [ "$(n REBOOT)" = 0 ]'
recd
chk "LR-54 ... once the uplink is healthy it is re-dated to now, so it ages out" '[ "$(cat "$L")" = 1800000000 ]'
rec act t reboot why
chk "LR-55 ... and it then counts as one reboot within 24 h" '[ $RC = 3 ] && grep -q "within 24 h" "$S/out"'
CLOCK_ADD=90000; rec act t reboot why; CLOCK_ADD=0
chk "LR-56 ... a day later one reboot is allowed" '[ $RC = 0 ] && [ "$(n REBOOT)" = 1 ] && [ "$(wc -l < "$L")" = 2 ]'
new; L="$S/data/.ga-wifi-recover-reboots"; ln -s /dev/full "$L"; rec act t reboot why
chk "LR-57 the reboot record is on a full disk (/dev/full): no reboot" '[ $RC = 3 ] && [ "$(n REBOOT)" = 0 ]'
new; L="$S/data/.ga-wifi-recover-reboots"; printf '1700000000\n1700000100\n1700000200\n' > "$L"; CLOCK_ADD=0 recd
chk "LR-58 three old reboots, healthy: the record is forgotten after 3 days" '[ ! -e "$L" ]'
new; L="$S/data/.ga-wifi-recover-reboots"; printf '1799990000\n1799990100\n1799990200\n' > "$L"; recd
chk "LR-59 three reboots 3 h ago, healthy: the record stays (no reset before 3 days)" '[ "$(wc -l < "$L")" = 3 ]'
new; L="$S/data/.ga-wifi-recover-reboots"; printf '1700000000\n1700000100\n1700000200\n' > "$L"; rm "$S/timesync"; recd
chk "LR-60 ... but not judged by a clock no time server has set" '[ "$(wc -l < "$L")" = 3 ]'
new; L="$S/data/.ga-wifi-recover-reboots"; echo garbage > "$L"; recd
chk "LR-61 a damaged record is dropped when the uplink is healthy again" '[ ! -e "$L" ]'
}

sec6() {
echo "== bootloader guard (#1351) and the last look before the reboot"
new; printf '#!/bin/sh\necho "a bootloader write is not verified in this boot"; exit 0\n' > "$S/guard"; chmod +x "$S/guard"; : > "$S/reboot_heals"; run 120
chk "LR-62 guard active: reload yes, never a reboot, no record, no log entry for it" '[ "$(n RELOAD)" = 1 ] && [ "$(n REBOOT)" = 0 ] && grep -q "not verified" "$S/out" && [ ! -e "$S/data/.ga-wifi-recover-reboots" ] && ! log | grep -q " reboot device"'
new; : > "$S/reboot_heals"; run 120
chk "LR-63 NO guard file on this system (before #1351): the reboot works as before" '[ "$(n REBOOT)" = 1 ] && [ ! -e "$S/guard" ]'
new; printf '#!/bin/sh\nexit 1\n' > "$S/guard"; chmod +x "$S/guard"; : > "$S/reboot_heals"; run 120
chk "LR-64 guard says no (exit 1): reboot" '[ "$(n REBOOT)" = 1 ]'
new; printf '#!/bin/sh\nexit 2\n' > "$S/guard"; chmod +x "$S/guard"; run 120
chk "LR-65 guard present but answers with an error: no reboot" '[ "$(n REBOOT)" = 0 ] && grep -q "did not answer" "$S/out"'
new; printf '#!/bin/sh\nn=$(cat "$S/guard.n" 2>/dev/null || echo 0); echo $((n+1)) > "$S/guard.n"\n[ "$n" -ge 1 ] && { echo "bootloader write not verified"; exit 0; }; exit 1\n' > "$S/guard"; chmod +x "$S/guard"; rec act t reboot why
chk "LR-66 the guard turns active between the first look and the reboot: no reboot, no record left, log entry closed as failed" '[ $RC = 3 ] && [ "$(n REBOOT)" = 0 ] && [ ! -e "$S/data/.ga-wifi-recover-reboots" ] && [ "$(log)" = "1 t reboot device;2 of 1 failed" ]'
new; : > "$S/ota_on_sync"; rec act t reboot why
chk "LR-67 an OS install starts while the reboot record is synced: no reboot, no record left" '[ $RC = 3 ] && [ "$(n REBOOT)" = 0 ] && [ ! -e "$S/data/.ga-wifi-recover-reboots" ] && grep -q "install" "$S/out"'
new; : > "$S/sync_fails"; rec act t reboot why
chk "LR-68 the record cannot be synced to disk: no reboot" '[ $RC = 3 ] && [ "$(n REBOOT)" = 0 ] && [ ! -e "$S/data/.ga-wifi-recover-reboots" ]'
}

sec7() {
echo "== the per-device switch can be read, or there is no reboot"
new; mkdir -p "$S/sup/apps/data/99f1cad4_ga_manager"; GMDIR=; rec act t reboot why; unset GMDIR
chk "LR-70 add-on data directory resolved, no marker: reboot" '[ $RC = 0 ] && [ "$(n REBOOT)" = 1 ]'
new; mkdir -p "$S/sup/apps/data/99f1cad4_ga_manager"; : > "$S/sup/apps/data/99f1cad4_ga_manager/ga-no-auto-reboot"; GMDIR=; rec act t reboot why; unset GMDIR
chk "LR-71 ... the marker in the real slug directory: no reboot" '[ $RC = 3 ] && [ "$(n REBOOT)" = 0 ] && grep -q "switched off" "$S/out"'
new; GMDIR=; rec act t reboot why; unset GMDIR
chk "LR-72 add-on data directory NOT found (Supervisor not running): the switch cannot be read, so no reboot" '[ $RC = 3 ] && [ "$(n REBOOT)" = 0 ] && grep -q "cannot read the per-device reboot switch" "$S/out"'
}

sec8() {
echo "== two callers at once"
new; : > "$S/reload_heals"; ( SLOW=3 live "$REC" act wifi-watchdog wifi-driver first u-home ) & sleep 1; rec act uplink-ladder wifi-driver second u-home; wait
chk "LR-73 a second caller while one repair runs: held, one reload only" '[ $RC = 3 ] && grep -q "another recovery is running" "$S/out" && [ "$(n RELOAD)" = 1 ]'
new; ( SLOW=3 live "$REC" act wifi-watchdog reboot first ) & sleep 1; rec act uplink-ladder reboot second; wait
chk "LR-74 two reboot requests at once: one reboot, one record" '[ "$(n REBOOT)" = 1 ] && [ "$(wc -l < "$S/data/.ga-wifi-recover-reboots")" = 1 ]'
new; : > "$S/reload_heals"; run 16; echo 16 > "$S/min"; echo "$U.5 1" > "$S/uptime"; echo $((1800000000 + 16*60)) > "$S/clock"; ( SLOW=3 live "$OV/sbin/ga-uplink-ladder" ) & sleep 1; live "$OV/sbin/ga-uplink-ladder"; wait
chk "LR-75 a second ladder run (carrier trigger) while the first one repairs: one reload, the second does not count" '[ "$(n RELOAD)" = 1 ] && [ "$(n REBOOT)" = 0 ]'
}

sec9() {
echo "== where nothing is to be repaired"
new; : > "$S/prof"; printf 'u-eth|Wired connection 1|802-3-ethernet|no|0|0|\n' > "$S/prof"; rm "$S/timesync"; run 300
chk "LR-80 customer onboarding / factory, no Wi-Fi profile yet and no network: nothing" '[ "$(n "RELOAD|REBOOT|link:|up:")" = 0 ] && [ -z "$(log)" ]'
new; : > "$S/prof"; rm "$S/timesync"; run 300
chk "LR-81 no profile at all: nothing" '[ "$(n "RELOAD|REBOOT|link:|up:")" = 0 ]'
new; echo "default dev eth0 scope link" > "$S/route"; echo u-eth:Wired:eth0 > "$S/active"; echo full > "$S/conn"; eth_enabled; run 120
chk "LR-82 working Ethernet, dead Wi-Fi: nothing is touched" '[ "$(n "RELOAD|REBOOT|link:|up:|modify|down:")" = 0 ] && [ ! -e "$S/data/wdlog" ]'
new; echo 'GA_BUILTIN_MODEM=1' > "$S/board.conf"; printf 'u-gsm|modem|gsm|yes|-20|50|\n' > "$S/prof"; echo "default dev wwan0 scope link" > "$S/route"; echo u-gsm:modem:wwan0 > "$S/active"; echo limited > "$S/conn"; echo limited > "$S/internet"; run 600
chk "LR-83 DSGW-210 on LTE with no internet for 10 h: the modem gets no soft reconnect from the last rung" '[ "$(n "RELOAD|REBOOT|link:|up:|down:")" = 0 ] && [ -z "$(log)" ]'
new; i=0; while [ $i -lt 3 ]; do echo Neighbour > "$S/scan"; run 480 10; printf 'Neighbour\nHome Net\n' > "$S/scan"; : > "$S/radio_ok"; run 960 10; rm "$S/radio_ok"; : > "$S/route"; : > "$S/active"; echo none > "$S/conn"; i=$((i+1)); done
chk "LR-84 router off every night (others are heard): nothing for 3 nights" '[ "$(n "RELOAD|REBOOT|link:")" = 0 ]'
new; i=0; while [ $i -lt 3 ]; do : > "$S/scan"; run 480 10; printf 'Neighbour\nHome Net\n' > "$S/scan"; : > "$S/radio_ok"; run 960 10; rm "$S/radio_ok"; : > "$S/route"; : > "$S/active"; echo none > "$S/conn"; i=$((i+1)); done
chk "LR-85 router off 8 h every night in a house where the radio hears nothing: no reboot in 3 nights" '[ "$(n REBOOT)" = 0 ]'
new; i=0; while [ $i -lt 7 ]; do rm -f "$S/radio_ok"; boot; rm -f "$S/timesync"; : > "$S/route"; : > "$S/active"; echo none > "$S/conn"; run 4 2; : > "$S/radio_ok"; run 1020 6; i=$((i+1)); done
chk "LR-86 power cut every evening for a week, router back in 4 min: nothing, no record" '[ "$(n "RELOAD|REBOOT|link:")" = 0 ] && [ ! -e "$S/data/.ga-wifi-recover-reboots" ]'
}

sec10() {
echo "== a radio that is not fixable by the driver"
new; rm -rf "$S/net/wlan0" "$S/mod"/*; : > "$S/mods"; run 60
chk "LR-90 no Wi-Fi driver module found: the reload fails (logged as failed), then the reboot" '[ "$(n RELOAD)" = 0 ] && [ "$(n REBOOT)" = 1 ] && log | grep -q "wifi-driver wifi;2 of 1 failed"'
new; : > "$S/rmmod_fails"; run 60
chk "LR-91 the module cannot be unloaded: reload failed, then the reboot" '[ "$(n RELOAD)" = 0 ] && [ "$(n REBOOT)" = 1 ] && log | grep -q "2 of 1 failed"'
}

sec11() {
echo "== repeated failure, counted"
new; : > "$S/reboot_flaps"; run 8640 10
chk "LR-92 the radio hangs again an hour after every reboot, for 6 days: three reboots, 24 h apart at least, then no more" '[ "$(n REBOOT)" = 3 ] && [ "$(grep REBOOT "$S/ev" | cut -d: -f1 | awk "NR>1 && \$1-p<1440 {bad=1} {p=\$1} END{exit bad}"; echo $?)" = 0 ]'
}

sec12() {
echo "== the 15 and 10 minute limits against a faster ladder (carrier trigger, re-checks)"
new; : > "$S/reload_heals"; rm "$S/reload_heals"; runs 2400 30
chk "LR-95 a run every 30 s: the reload comes at 15 min, not earlier; the reboot 10 min after the reload, not earlier" '[ "$(at RELOAD)" -ge 900 ] && [ "$(at RELOAD)" -le 960 ] && [ "$(n RELOAD)" = 1 ] && [ "$(at REBOOT)" -ge $(( $(at RELOAD) + 600 )) ] && [ "$(at REBOOT)" -le $(( $(at RELOAD) + 660 )) ]'
new; runs 1700 10
chk "LR-96 a run every 10 s (carrier flaps): still one reload and one reboot" '[ "$(n RELOAD)" = 1 ] && [ "$(n REBOOT)" = 1 ]'
new; printf '#!/bin/sh\necho "$*" >> "$S/rec.calls"; exit 3\n' > "$W/held-recover"; chmod +x "$W/held-recover"; RECOVER_BIN="$W/held-recover"; run 40; unset RECOVER_BIN
chk "LR-97 a repair that ga-recover holds (exit 3) does not count: the reload is asked again each tick and the reboot is never asked" '[ "$(grep -c wifi-driver "$S/rec.calls")" -ge 5 ] && ! grep -q reboot "$S/rec.calls"'
new; printf '#!/bin/sh\necho "$*" >> "$S/rec.calls"; exit 1\n' > "$W/failed-recover"; chmod +x "$W/failed-recover"; RECOVER_BIN="$W/failed-recover"; run 40; unset RECOVER_BIN
chk "LR-98 a repair that was tried and failed (exit 1) counts: the reboot is asked 10 min later" '[ "$(grep -c wifi-driver "$S/rec.calls")" = 1 ] && grep -q reboot "$S/rec.calls"'
}

sec13() {
echo "== review round 2026-12-24: reboot only after a hard attempt, hung modules, held reboots in the log"
new; : > "$S/radio_ok"; echo limited > "$S/internet"; run 36; rm "$S/radio_ok"; : > "$S/route"; : > "$S/active"; echo none > "$S/conn"; run 60
chk "LR-100 a soft reconnect, the radio dies later: the driver reload comes first, the reboot 10 min after IT (not after the reconnect)" '[ "$(n "up:u-home")" -ge 2 ] && [ "$(n RELOAD)" -ge 1 ] && [ "$(n REBOOT)" = 1 ] && [ "$(at RELOAD)" -lt "$(at REBOOT)" ] && [ $(( $(at REBOOT) - $(at RELOAD) )) -ge 10 ]'
new; rm "$S/timesync"; run 120; ls "$S/data/wdlog" >/dev/null 2>&1
chk "LR-101 a reboot held because the clock is not set: ONE log entry for the whole episode, closed as failed, not a reboot" '[ "$(jq "[.entries[]|select(.action==\"reboot-held\")]|length" "$S/share/w.json")" = 1 ] && [ "$(jq "[.entries[]|select(.action==\"reboot\")]|length" "$S/share/w.json")" = 0 ] && jq -e "[.entries[]|select(.kind==\"result\" and .result==\"failed\" and (.detail|test(\"held\")))]|length >= 1" "$S/share/w.json" >/dev/null'
recd
new; GMDIR=; rec act t reboot why; rec act t reboot why; unset GMDIR
chk "LR-102 the switch cannot be read: one log entry, not two for the same episode" '[ "$(jq "[.entries[]|select(.action==\"reboot-held\")]|length" "$S/share/w.json")" = 1 ]'
recd; GMDIR=; rec act t reboot why; unset GMDIR
chk "LR-103 ... and a new episode after the uplink was healthy in between: a second entry" '[ "$(jq "[.entries[]|select(.action==\"reboot-held\")]|length" "$S/share/w.json")" = 2 ]'
new; : > "$S/gm/ga-no-auto-reboot"; rec act t reboot why
chk "LR-104 switched off on purpose: held, but NOT written to the log (it is not a fault)" '[ $RC = 3 ] && [ ! -e "$S/share/w.json" ]'
new; : > "$S/reload_heals"; SLOW=30; MOD_S=2; export SLOW MOD_S; _t0=$(/bin/date +%s); rec act t wifi-driver why u-home; _t1=$(/bin/date +%s); unset SLOW MOD_S
chk "LR-105 an unload that hangs: ga-recover gives up after its bound (2 s here), exit 1, and goes on" '[ $RC = 1 ] && [ $((_t1 - _t0)) -lt 12 ] && grep -q "could not unload" "$S/out"'
chk "LR-106 ... and the child that survives does not hold the recovery lock" '[ -e "$RUNDIR/rec/lock" ] && flock -n "$RUNDIR/rec/lock" true'
new; : > "$S/reload_heals"; echo 1 > "$S/modprobe_fails"; rec act t wifi-driver why u-home
chk "LR-107 modprobe fails once: tried again at once, the module is back" '[ $RC = 0 ] && [ "$(n modprobe-failed)" = 1 ] && [ "$(n RELOAD)" = 1 ]'
new; : > "$S/reload_heals"; echo 2 > "$S/modprobe_fails"; rec act t wifi-driver why u-home; r1=$RC
echo "9000.5 1" > "$S/uptime"; : > "$S/out"; live "$REC" act t wifi-driver why u-home; r2=$?
chk "LR-108 unloaded, then both loads failed (the interface is gone, lsmod is empty): the next attempt knows the module name and loads it" '[ $r1 = 1 ] && [ $r2 = 0 ] && [ "$(n RELOAD)" = 1 ] && [ "$(n "RELOAD:rtw88_8723ds")" = 1 ]'
new; L="$S/data/.ga-wifi-recover-reboots"; printf '1799744400\n' > "$L"; recd
chk "LR-109 a reboot 2 days 23 h ago: the record stays (the 3 days are not over)" '[ -e "$L" ]'
new; L="$S/data/.ga-wifi-recover-reboots"; printf '1799737200\n' > "$L"; recd
chk "LR-110 a reboot 3 days 1 h ago and healthy: the record is forgotten" '[ ! -e "$L" ]'
}

sec14() {
echo "== delta review 2026-12-24: stale hard mark, held-log marker, module name"
new; : > "$S/reload_heals"; echo limited > "$S/internet"; run 36; rm "$S/radio_ok" "$S/reload_heals"; : > "$S/route"; : > "$S/active"; echo none > "$S/conn"; run 80
chk "LR-111 a reload restored the link but the verdict stayed limited; the radio dies later: a SECOND reload first, the reboot 10 min after that one" '[ "$(grep -E "RELOAD|REBOOT" "$S/ev" | head -n 3 | cut -d: -f2 | tr "\n" " ")" = "RELOAD RELOAD REBOOT " ] && [ $(( $(at REBOOT) - $(grep RELOAD "$S/ev" | sed -n 2p | cut -d: -f1) )) -ge 10 ]'
new; : > "$S/reload_heals"; run 36; rm "$S/radio_ok" "$S/reload_heals"; : > "$S/route"; : > "$S/active"; echo none > "$S/conn"; run 80
chk "LR-112 the same with a healthy (full) verdict after the reload" '[ "$(grep -E "RELOAD|REBOOT" "$S/ev" | head -n 3 | cut -d: -f2 | tr "\n" " ")" = "RELOAD RELOAD REBOOT " ]'
new; mkdir -p "$RUNDIR/rec"; echo uplink-ladder:clock > "$RUNDIR/rec/x"; echo clock > "$RUNDIR/rec/heldlog.uplink-ladder"; : > "$S/radio_ok"; run 6
chk "LR-113 a held-reboot marker with no pending entry and no record: the healthy tick still ends the episode" '[ ! -e "$RUNDIR/rec/heldlog.uplink-ladder" ]'
new; mkdir -p "$RUNDIR/rec"; rm "$S/net/wlan0/device/driver/module"; printf "evil;x y\n" > "$RUNDIR/rec/wifi-module"; : > "$S/mods"; rec act t wifi-driver why u-home
chk "LR-114 a saved module name that is not a module name is not used" '[ $RC = 1 ] && [ "$(n "RELOAD|rmmod")" = 0 ] && grep -q "no Wi-Fi driver module found" "$S/out"'
new; mkdir -p "$RUNDIR/rec"; echo rtw88_8821cs > "$RUNDIR/rec/wifi-module"; : > "$S/reload_heals"; rec act t wifi-driver why u-home
chk "LR-115 the module behind the interface (sysfs) wins over a saved name" '[ "$(n "RELOAD:rtw88_8723ds")" = 1 ] && [ "$(n "RELOAD:rtw88_8821cs")" = 0 ]'
}

# ---- run --------------------------------------------------------------------------------------------
# Groups balanced by the measured section times (GitHub runner, 2026-12-27: Wi-Fi 7.3 min, where nothing is
# to be repaired 7.3 min, repeated failure 3.7 min, the rest under 2 min each; 26.5 min serially). The two
# sections whose cases race two callers against each other (sleep 1 against a 3 s repair) or bound a
# hung unload by wall time run ALONE afterwards, so a loaded runner cannot make them flaky.
LR_SECTIONS=14
LR_GROUPS="1|9|11 12 4|2 3 5 6 7 10 14"
LR_ALONE="8 13"
# shellcheck disable=SC2046  # the group lists are split on purpose
_all="$(printf '%s\n' $(echo "$LR_GROUPS" | tr '|' ' ') $LR_ALONE | sort -n | tr '\n' ' ')"
[ "$_all" = "$(seq 1 "$LR_SECTIONS" | tr '\n' ' ')" ] || { echo "FAIL: groups do not hold every section exactly once ($_all)"; exit 1; }
run_sec() { ( pass=0; fail=0; CASE=$(($1 * 1000)); "sec$1" > "$W/out.$1" 2>&1; echo "$pass $fail" > "$W/cnt.$1" ); }
if [ -n "${LR_SERIAL:-}" ]; then
    for _n in $(seq 1 "$LR_SECTIONS"); do run_sec "$_n"; done
else
    _IFS=$IFS; IFS='|'; set -- $LR_GROUPS; IFS=$_IFS
    for _g in "$@"; do ( for _n in $_g; do run_sec "$_n"; done ) & done
    wait
    for _n in $LR_ALONE; do run_sec "$_n"; done
fi
# A section that dies (killed, `exit`, an unset variable under set -u) writes no count: it is a FAIL by
# name, and the number of finished sections is pinned on top of the number of checks.
_done=0
for _n in $(seq 1 "$LR_SECTIONS"); do
    cat "$W/out.$_n" 2>/dev/null
    if [ -s "$W/cnt.$_n" ]; then read -r _p _f < "$W/cnt.$_n"; pass=$((pass + _p)); fail=$((fail + _f)); _done=$((_done + 1))
    else echo "FAIL: section $_n did not finish"; fail=$((fail + 1)); fi
done
[ "$_done" -eq "$LR_SECTIONS" ] || { echo "FAIL: $_done of $LR_SECTIONS sections finished"; exit 1; }
echo "$((pass+fail)) checks, $fail failed"
[ $((pass+fail)) -eq 87 ] || { echo "FAIL: expected 87 checks"; exit 1; }
[ "$fail" = 0 ]
