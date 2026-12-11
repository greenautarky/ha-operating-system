#!/bin/sh
# wifi_watchdog_offline — ga-wifi-watchdog mode D: no uplink + stuck radio (Odoo #2112).
#
# Drives the LIVE script tick by tick with a movable uptime and clock. Only the
# seams are stubbed: nmcli, ip, systemctl, busctl, module tools, dmesg, journalctl.
# Must act : stuck radio -> driver reload after 15 min -> reboot 10 min later.
# Must NOT : router off, Wi-Fi off, no profile, any uplink, OS install running,
#            unwritable ledger, more than 1 reboot/24 h or 3 in a row.
# GA_WD points it at another script (red proof). GA_T_BUSYBOX=1 puts the BusyBox
# applets (the device's userland) behind the stubs.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
WD="${GA_WD:-$ROOT/buildroot-external/rootfs-overlay/usr/sbin/ga-wifi-watchdog}"
[ -f "$WD" ] || { echo "FAIL: $WD missing"; exit 1; }
W="$(mktemp -d -t wifi-wd-offline-XXXXXX)"; trap 'chmod -R u+rwx "$W"; rm -rf "$W"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); echo "  PASS  $1"; }
no() { fail=$((fail+1)); echo "  FAIL  $1 ($2)"; }

B="$W/bin"; mkdir -p "$B"
stub() { printf '#!/bin/sh\n%s\n' "$2" > "$B/$1"; chmod +x "$B/$1"; }
stub ip 'case "$*" in "route show default"|route) cat "$S/route" ;; "-6 route show default") cat "$S/route6" ;; esac'
stub nmcli 'case "$*" in
  "-w 20 device connect wlan0") echo connect >> "$S/conn" ;;
  "-t -f WIFI radio") cat "$S/radio" ;;
  "-t -f UUID,TYPE connection show") cat "$S/profiles" ;;
  *"802-11-wireless.mode connection show u-ap") echo ap ;;
  *"802-11-wireless.mode connection show "*) echo infrastructure ;;
  *"802-11-wireless.ssid connection show "*) for a; do :; done; cat "$S/ssid.$a" ;;
  *"-f SSID device wifi list"*) [ -f "$S/listfail" ] && exit 1; cat "$S/scan" ;;
  *"-f BSSID device wifi list"*) sed "s/.*/AA/" "$S/scan" ;;
esac; exit 0'
stub systemctl 'case "$1" in reboot) echo reboot >> "$S/acts" ;; is-active) cat "$S/ota" ;; list-jobs) cat "$S/jobs" ;; esac; exit 0'
stub busctl 'cat "$S/rauc"'
stub modprobe 'echo reload >> "$S/acts"; [ -f "$S/heals" ] && echo "default via 1.1.1.1 dev wlan0" > "$S/route"; exit 0'
stub iw 'echo "Connected to x"'
stub date 'cat "$S/clock"'
for c in lsmod rmmod dmesg journalctl sync sleep; do stub "$c" 'exit 0'; done

APP=""
if [ "${GA_T_BUSYBOX:-0}" = 1 ]; then
    command -v busybox >/dev/null || { echo "FAIL: busybox missing"; exit 1; }
    mkdir "$W/app"; for c in cat cut grep sed tr timeout dirname awk rm; do ln -s "$(command -v busybox)" "$W/app/$c"; done
    APP="$W/app:"
fi

new() {   # a device whose Wi-Fi "Home Net" is in range, but nothing is connected
    rm -rf "$W/s"; S="$W/s"; export S; mkdir -p "$S/sdio" "$S/net/wlan0" "$S/run" "$S/data"
    : > "$S/route"; : > "$S/route6"; : > "$S/acts"; : > "$S/jobs"; : > "$S/conn"
    echo enabled > "$S/radio"; echo inactive > "$S/ota"; echo 's "idle"' > "$S/rauc"
    printf 'u-home:802-11-wireless\nu-eth:802-3-ethernet\n' > "$S/profiles"; echo 'Home Net' > "$S/ssid.u-home"
    printf 'Neighbour\nHome Net\n' > "$S/scan"; U=300; C=1800000000
}
tick() {
    echo "$U.00 1.00" > "$S/uptime"; echo "$C" > "$S/clock"
    PATH="$B:$APP$PATH" GA_WIFIWD_SDIO_DEV="$S/sdio" GA_WIFIWD_SYS_NET="$S/net" GA_WIFIWD_UPTIME="$S/uptime" \
      GA_WIFIWD_RUN="$S/run" GA_WIFIWD_DATA="$S/data" GA_WIFIWD_SCAN_WAIT_S=0 sh "$WD" >> "$S/out" 2>&1 || echo "rc=$?" >> "$S/rcs"
    U=$((U+180)); C=$((C+180))
}
mins() { _k=$(( $1 / 3 )); while [ "$_k" -gt 0 ]; do tick; _k=$((_k-1)); done; }
boot() { rm -rf "$S/run"; mkdir "$S/run"; U=300; }      # /run is empty after a reboot, /mnt/data is not
acts() { tr '\n' ' ' < "$S/acts" | sed 's/ $//'; }
want() { if [ "$(acts)" = "$2" ] && [ ! -s "$S/rcs" ]; then ok "$1"; else no "$1" "want '$2', got '$(acts)' $(cat "$S/rcs" 2>/dev/null | head -1)"; fi; }

echo "== must act"
new; mins 15;                                   want "WDO-01 nothing in the first 15 min (the ladder's turn)" ""
mins 3;                                         want "WDO-02 then one driver reload" "reload"
mins 9;                                         want "WDO-03 no reboot while the reload settles" "reload"
mins 6;                                         want "WDO-04 reboot when the reload did not help" "reload reboot"
[ "$(grep -c . "$S/data/.ga-wifi-recover-reboots")" = 1 ] && ok "WDO-05 the reboot is in the ledger shared with ga-mesh-watchdog" || no "WDO-05" "shared ledger"
new; : > "$S/scan"; mins 33;                    want "WDO-06 deaf radio (empty scan): reload, reboot" "reload reboot"
new; rm -rf "$S/net/wlan0"; mins 33;            want "WDO-07 wlan0 gone: reload, reboot" "reload reboot"
new; mins 18; echo 'default via 1.1.1.1 dev wlan0' > "$S/route"; mins 60
                                                want "WDO-08 the reload helped: no reboot" "reload"
[ ! -f "$S/run/ga-wifi-watchdog.offline_since" ] && ok "WDO-09 outage state cleared" || no "WDO-09" "state left"

new; mins 18; [ "$(grep -c connect "$S/conn")" = 1 ] && ok "WDO-10 the reload is followed by one explicit connect (a blocked profile survives the reload)" || no "WDO-10" "$(cat "$S/conn")"
new; : > "$S/heals"; mins 18; [ "$(acts)" = reload ] && [ ! -s "$S/conn" ] && ok "WDO-11 no connect when the reload already brought the uplink back" || no "WDO-11" "$(acts) / $(cat "$S/conn")"

echo "== must NOT act"
new; printf 'Neighbour\n\n' > "$S/scan"; mins 720; want "WDO-20 router off for 12 h: no reload, no reboot" ""
new; printf 'Home Net 5G\nXHome Net\n' > "$S/scan"; mins 60; want "WDO-21 a similar SSID is not ours" ""
new; printf '\n\n' > "$S/scan"; mins 60;        want "WDO-22 only hidden networks: the radio hears, so it is not deaf" ""
new; echo disabled > "$S/radio"; mins 60;       want "WDO-23 Wi-Fi switched off" ""
new; echo 'u-eth:802-3-ethernet' > "$S/profiles"; mins 60; want "WDO-24 no Wi-Fi configured" ""
new; printf 'u-ap:802-11-wireless\n' > "$S/profiles"; echo 'Home Net' > "$S/ssid.u-ap"; mins 60; want "WDO-25 only an access-point profile" ""
new; echo 'default via 1.1.1.1 dev eth0' > "$S/route"; mins 60; want "WDO-26 Ethernet carries the uplink" ""
new; echo 'default via fe80::1 dev eth0' > "$S/route6"; mins 60; want "WDO-27 IPv6-only uplink" ""
new; : > "$S/listfail"; mins 60;                want "WDO-28 a failing nmcli is not a deaf radio" ""
new; rm -rf "$S/sdio"; mins 60;                 want "WDO-29 not an iHost Wi-Fi chip" ""

echo "== reboot limits"
new; echo activating > "$S/ota"; mins 60;       want "WDO-40 OS install running: no reboot" "reload"
new; echo 's "installing"' > "$S/rauc"; mins 60; want "WDO-41 RAUC writing a slot: no reboot" "reload"
new; echo '1 reboot.target start waiting' > "$S/jobs"; mins 60; want "WDO-42 a reboot is already queued" "reload"
new; mins 33; boot; mins 1200;                  want "WDO-43 second outage boot within 24 h: reloads every 6 h, no reboot" "reload reboot reload reload reload reload"
new; n=0; while [ $n -lt 6 ]; do mins 33; boot; C=$((C+90000)); n=$((n+1)); done
[ "$(grep -c reboot "$S/acts")" = 3 ] && ok "WDO-44 never more than 3 reboots in a row (6 days offline)" || no "WDO-44" "$(acts)"
new; mins 33; boot; echo 'default via 1.1.1.1 dev wlan0' > "$S/route"; mins 6; : > "$S/route"; mins 60
[ "$(grep -c reboot "$S/acts")" = 1 ] && ok "WDO-45 a flapping link does not buy a second reboot the same day" || no "WDO-45" "$(acts)"
new; mins 33; boot; echo 'default via 1.1.1.1 dev wlan0' > "$S/route"; C=$((C+90000)); mins 6
[ ! -f "$S/data/.ga-wifi-offline-reboots" ] && ok "WDO-46 a day with an uplink clears the count" || no "WDO-46" "ledger left"
new; mins 33; boot; C=$((C-500000)); mins 60
[ "$(grep -c reboot "$S/acts")" = 1 ] && ok "WDO-47 a clock that jumped back never loosens the limit" || no "WDO-47" "$(acts)"
new; mkdir "$S/data/.ga-wifi-offline-reboots"; mins 60
[ "$(grep -c reboot "$S/acts")" = 0 ] && ok "WDO-48 ledger not writable: no reboot (no boot loop)" || no "WDO-48" "$(acts)"

echo "$((pass+fail)) checks, $fail failed"
[ $((pass+fail)) -eq 30 ] || { echo "FAIL: expected 30 checks"; exit 1; }
[ "$fail" = 0 ]
