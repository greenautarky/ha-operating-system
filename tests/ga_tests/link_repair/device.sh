# shellcheck shell=sh
# The simulated device of link_repair and uplink_fast_switch. Sourced, never run.
set -u
ROOT="${GA_REPO:-$(cd "$(dirname "$0")/../../.." && pwd)}"; OV="$ROOT/buildroot-external/rootfs-overlay/usr"
for f in sbin/ga-uplink-ladder libexec/ga-recover libexec/ga-watchdog-log libexec/ga-share-publish libexec/ga-services-conf.sh; do
    [ -f "$OV/$f" ] || { echo "FAIL: $f missing"; exit 1; }
done
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
W="$(mktemp -d -t link-repair-XXXXXX)" || exit 1
trap 'rm -rf "${W:?}"' EXIT
CASE=0; pass=0; fail=0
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
echo "default dev $d scope link" > "$S/route"; echo "$u:$(echo "$l" | cut -d"|" -f2):$d" > "$S/active"; if [ -f "$S/net.$u" ]; then cat "$S/net.$u"; else cat "$S/internet"; fi > "$S/conn"; exit 0'
stub nmcli 'for _l; do :; done; P="$S/prof"
one() { awk -F"|" -v k="$_l" -v c="$1" "\$1==k||\$2==k{print \$c;exit}" "$P"; }
case "$*" in
  "-t -f CONNECTIVITY general status") cat "$S/conn" ;;
  "networking connectivity check") [ ! -f "$S/truth" ] || cat "$S/truth" > "$S/conn"; cat "$S/conn" ;;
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
  *"-f GENERAL.CONNECTION device show "*) echo "GENERAL.CONNECTION:$(cut -d: -f2 "$S/active")" ;;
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
stub curl 'printf 000; exit 7'      # never the real network: no unrelated host answers
stub busctl 'echo "s \"idle\""'
stub lsmod 'cat "$S/mods"'
stub rmmod 'sed -i "/^$1 /d" "$S/mods"; ev "rmmod:$1"'
stub modprobe 'echo "$1 1 0" >> "$S/mods"; ev "RELOAD:$1"; [ ! -f "$S/reload_heals" ] || : > "$S/radio_ok"; exit 0'
stub date 'case "$*" in *%s*) cat "$S/clock" ;; *) echo 2027-01-15T08:00:00Z ;; esac'
stub path-probe 'for i; do printf "{\"iface\":\"%s\",\"verdict\":\"clean\",\"ok\":3,\"of\":3,\"ms_median\":1,\"reason\":\"stub\"}\n" "$i"; done'
for c in sleep sync logger netbird mmcli; do stub "$c" 'exit 0'; done

# A new device: offline iHost, "Home Net" in range, Ethernet NOT enabled although a cable is in.
# /run is a fresh directory per boot ($RUNDIR), $S/data survives a reboot.
boot() { BOOTS=$((BOOTS+1)); RUNDIR="$S/run$BOOTS"; mkdir "$RUNDIR"; U=240; }
new() {
    CASE=$((CASE+1)); S="$W/case$CASE"; ETHIF=eth0; export S ETHIF; BOOTS=0; m=0
    mkdir -p "$S/net/wlan0/device/driver" "$S/net/eth0" "$S/mod/rtw88_8723ds" "$S/mod/rtw88_8821cs" "$S/data" "$S/gm" "$S/share"; boot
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
    GA_UPLINK_ETH_IF="$ETHIF" GA_LADDER_NOW="$(cat "$S/clock")" GA_LADDER_UPTIME="$S/uptime" GA_RECOVER="$OV/libexec/ga-recover" \
    GA_RECOVER_KEEP="$S/data/ga-recover" GA_RECOVER_RUN="$RUNDIR/rec" GA_RECOVER_DATA="$S/data" GA_RECOVER_LAST_ACTION="$RUNDIR/last" \
    GA_RECOVER_SYS_NET="$S/net" GA_RECOVER_UPTIME="$S/uptime" GA_RECOVER_CONF="$S/none" GA_SERVICES_CONF_LIB="$OV/libexec/ga-services-conf.sh" \
    GA_GM_DATA_DIR="$S/gm" GA_WDLOG_BIN="$OV/libexec/ga-watchdog-log" GA_WDLOG_DIR="$S/data/wdlog" GA_WDLOG_SHARE="$S/share/w.json" \
      sh "$@" >> "$S/out" 2>&1
}
run() {   # MINUTES [minutes per tick: 2 as on the device, 10 for the day-long cases]
    _e=$((m + $1)); _st=${2:-2}
    while [ "$m" -lt "$_e" ]; do
        echo "$m" > "$S/min"; echo "$U.5 1" > "$S/uptime"; echo $((1800000000 + m*60)) > "$S/clock"
        live "$OV/sbin/ga-uplink-ladder"
        if [ -f "$S/rebooted" ]; then
            rm "$S/rebooted"; boot; : > "$S/route"; : > "$S/active"; echo none > "$S/conn"; [ ! -f "$S/reboot_heals" ] || : > "$S/radio_ok"
        fi
        m=$((m+_st)); U=$((U+_st*60))
    done
}
n() { grep -cE "$1" "$S/ev"; }
at() { grep -m1 -E "$1" "$S/ev" | cut -d: -f1; }
log() { jq -r '.entries[]|if .kind=="action" then "\(.seq) \(.watchdog) \(.action) \(.medium)" else "\(.seq) of \(.of) \(.result)" end' "$S/share/w.json" 2>/dev/null | paste -sd';' -; }

