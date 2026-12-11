#!/bin/sh
# ga-wifi-watchdog mode D and ga-uplink-ladder on the same device (Odoo #2112, #2228).
#
# Both LIVE scripts run against ONE stub NetworkManager on their real cadence
# (ladder 2 min, watchdog 3 min), minute by minute, in both orders within a
# minute. Proves who acts when; it cannot prove what two processes do to each
# other inside the same second (there is no lock between them).
# GA_WD points it at another watchdog (red proof).
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"; OV="$ROOT/buildroot-external/rootfs-overlay/usr"
WD="${GA_WD:-$OV/sbin/ga-wifi-watchdog}"; LADDER="$OV/sbin/ga-uplink-ladder"
for f in "$WD" "$LADDER"; do [ -f "$f" ] || { echo "FAIL: $f missing"; exit 1; }; done
W="$(mktemp -d -t wifi-wd-ladder-XXXXXX)"; trap 'rm -rf "$W"' EXIT
pass=0; fail=0
chk() { if eval "$2"; then pass=$((pass+1)); echo "  PASS  $1"; else fail=$((fail+1)); echo "  FAIL  $1 (events: $(tr '\n' ' ' < "$S/ev"))"; fi; }

B="$W/bin"; mkdir -p "$B"
stub() { printf '#!/bin/sh\n%s\n' "$2" > "$B/$1"; chmod +x "$B/$1"; }
stub ev 'echo "$(cat "$S/min"):$1" >> "$S/ev"'
# The radio: "home" connects on request only while $S/radio_ok exists.
stub up 'ev "$2-up:$1"; case "$1" in home) [ -f "$S/radio_ok" ] || exit 4 ;; esac
echo "default dev wlan0 scope link" > "$S/route"; echo "$1:wlan0" > "$S/active"; [ "$1" = stick ] && echo full > "$S/conn"; [ "$1" = home ] && cat "$S/home_verdict" > "$S/conn"; exit 0'
stub nmcli 'for _l; do :; done
case "$*" in
  "-t -f CONNECTIVITY general status"|"networking connectivity check") cat "$S/conn" ;;
  *"-f NAME,DEVICE connection show --active") cat "$S/active" ;;
  *"-t -f NAME connection show --active") cut -d: -f1 "$S/active" ;;
  *"-f NAME,TYPE,AUTOCONNECT connection show") sed "s/$/:802-11-wireless:yes/" "$S/profiles" ;;
  *"-t -f NAME connection show") cat "$S/profiles" ;;
  "-t -f UUID,TYPE connection show") sed "s/$/:802-11-wireless/" "$S/profiles" ;;
  *"-f connection.type connection show "*) echo "connection.type:802-11-wireless" ;;
  *"-f connection.autoconnect-priority connection show "*) echo "connection.autoconnect-priority:0" ;;
  *"-g 802-11-wireless.mode connection show "*) echo infrastructure ;;
  *"-g 802-11-wireless.ssid connection show "*) echo "$_l" ;;
  *"-f 802-11-wireless.ssid connection show "*) echo "802-11-wireless.ssid:$_l" ;;
  *"-f SSID device wifi list"*) cat "$S/scan" ;;
  *"-f BSSID device wifi list"*) sed "s/.*/AA/" "$S/scan" ;;
  "-t -f WIFI radio") echo enabled ;;
  *"connection up "*) up "$_l" ladder ;;
  "-w 20 device connect wlan0") up home wd ;;
  *"connection down "*) ev "ladder-down:$_l"; : > "$S/route"; : > "$S/active" ;;
  *"connection modify "*) ev "modify" ;;
esac'
stub ip 'case "$*" in "-6 "*) ;; *"dev eth0"*) ;; *route*) cat "$S/route" ;; esac; exit 0'
stub systemctl 'case "$1" in reboot) ev wd-reboot ;; is-active) echo inactive ;; esac; exit 0'
stub modprobe 'ev wd-reload; [ -f "$S/reload_heals" ] && : > "$S/radio_ok"; exit 0'
stub date 'cat "$S/clock"'
stub iw 'echo "Connected to x"'
stub path-probe 'for i; do printf "{\"iface\":\"%s\",\"verdict\":\"clean\",\"ok\":3,\"of\":3,\"ms_median\":1,\"reason\":\"stub\"}\n" "$i"; done'
for c in lsmod rmmod dmesg journalctl sync sleep busctl logger netbird mmcli; do stub "$c" 'exit 0'; done

new() {   # offline device, home Wi-Fi in range
    S="$W/s"; export S; rm -rf "$S"; mkdir -p "$S/sdio" "$S/net/wlan0" "$S/run" "$S/data" "$S/l"
    : > "$S/ev"; : > "$S/route"; : > "$S/active"; echo none > "$S/conn"; echo full > "$S/home_verdict"
    echo home > "$S/profiles"; printf 'home\nNeighbour\n' > "$S/scan"; m=0
}
wd() { echo "$((300 + m*60)).0 1" > "$S/uptime"; PATH="$B:$PATH" GA_WIFIWD_SDIO_DEV="$S/sdio" GA_WIFIWD_SYS_NET="$S/net" GA_WIFIWD_UPTIME="$S/uptime" \
    GA_WIFIWD_RUN="$S/run" GA_WIFIWD_DATA="$S/data" GA_WIFIWD_SCAN_WAIT_S=0 sh "$WD" >> "$S/wd.out" 2>&1; }
ladder() { PATH="$B:$PATH" GA_LADDER_RESCAN_WAIT_S=0 GA_LADDER_TRIED_DIR="$S/l/tried" GA_LADDER_SYS_NET="$S/net" GA_BOARD_CONF="$S/none" \
    GA_LTE_APN_FILE="$S/none" GA_LADDER_STATE="$S/l/state" GA_LADDER_BOOT_MARK="$S/l/booted" GA_LADDER_PARK_DIR="$S/l/parked" \
    GA_LADDER_STATUS="$S/l/status.json" GA_SHARE_PUBLISH="$OV/libexec/ga-share-publish" GA_SHARE_STAGE_DIR="$S/l/stage" GA_UPLINK_PATH_PROBE="$B/path-probe" \
    GA_UPLINK_PATHS_DIR="$S/l/paths" GA_UPLINK_HIST_DIR="$S/l/hist" GA_UPLINK_STRIKE_GAP_S=0 GA_LADDER_NOW="$(cat "$S/clock")" sh "$LADDER" >> "$S/ladder.out" 2>&1; }
run() { _e=$((m + $1)); while [ "$m" -lt "$_e" ]; do echo "$m" > "$S/min"; echo $((1800000000 + m*60)) > "$S/clock"
    if [ "$ORDER" = ladder-first ]; then [ $((m%2)) = 0 ] && ladder; [ $((m%3)) = 0 ] && wd
    else [ $((m%3)) = 0 ] && wd; [ $((m%2)) = 0 ] && ladder; fi; m=$((m+1)); done; }
n() { grep -c "$1" "$S/ev"; }
at() { grep -m1 "$1" "$S/ev" | cut -d: -f1; }

for ORDER in ladder-first watchdog-first; do
echo "== $ORDER"
new; : > "$S/radio_ok"; run 60
chk "WDL-01 [$ORDER] blocked profile: the ladder reconnects before mode D is due, mode D never acts" '[ "$(n ladder-up:home)" = 1 ] && [ "$(at ladder-up:home)" -lt 15 ] && [ "$(n wd-)" = 0 ]'
new; : > "$S/reload_heals"; run 60
chk "WDL-02 [$ORDER] hung driver: the ladder fails first, one reload, then online without a reboot" '[ "$(at ladder-up:home)" -lt "$(at wd-reload)" ] && [ "$(n wd-reload)" = 1 ] && [ "$(n wd-reboot)" = 0 ] && grep -q default "$S/route"'
new; run 60
chk "WDL-03 [$ORDER] nothing helps: one reload, one reboot" '[ "$(n wd-reload)" = 1 ] && [ "$(n wd-reboot)" = 1 ]'
chk "WDL-04 [$ORDER] the ladder keeps trying after the reload" '[ "$(sed "1,/wd-reload/d" "$S/ev" | grep -c ladder-up:home)" -ge 1 ]'
chk "WDL-05 [$ORDER] no profile is changed and nothing is parked" '[ "$(n modify)" = 0 ] && [ -z "$(ls "$S/l/parked" "$S/l/hist/parked" 2>/dev/null | grep -v :)" ]'
new; : > "$S/radio_ok"; echo limited > "$S/home_verdict"; echo limited > "$S/conn"; printf 'home\nstick\n' | tee "$S/scan" > "$S/profiles"
echo "default dev wlan0 scope link" > "$S/route"; echo home:wlan0 > "$S/active"; run 60
chk "WDL-06 [$ORDER] the ladder leaves a dead Wi-Fi for the stick: mode D stays out of it" '[ "$(n ladder-up:stick)" -ge 1 ] && [ "$(n wd-)" = 0 ]'
done
echo "$((pass+fail)) checks, $fail failed"; [ $((pass+fail)) -eq 12 ] || { echo "FAIL: expected 12 checks"; exit 1; }; [ "$fail" = 0 ]
