#!/bin/sh
# board_expect.sh - what the hardware suite expects per board (pinned constants, never read from the
# device's own board file). Keyed on the CPU arch, as versions_running is.
#   hw_board_expect <uname -m>   sets HW_WIFI_MOD HW_ETH HW_OOT; rc 1 = unknown board
# HW_OOT: the one out-of-tree module the board's image loads (TAINT_OOT = 4096).
hw_board_expect() {
  HW_WIFI_MOD=; HW_ETH=; HW_OOT=
  case "$1" in
    armv7l)  HW_WIFI_MOD=rtw88_8723ds; HW_ETH=eth0 ;;
    aarch64) HW_WIFI_MOD=rtw88_8821cs; HW_ETH=end0; HW_OOT=ga_wlan_platdata ;;
    *) return 1 ;;
  esac
}

# hw_taint_oot_verdict <tainted> <expected module> [sysfs module dir]
# rc 0 = exactly 4096 and the expected module is the ONLY one flagged O (its taint is exactly "O").
# rc 1 = anything else. Message on stdout.
hw_taint_oot_verdict() {
  _d="${3:-/sys/module}"
  [ -n "$2" ] && [ "$1" = 4096 ] || { echo "tainted $1: not the single out-of-tree taint of this board"; return 1; }
  _l=""
  for _m in "$_d"/*/taint; do
    [ -r "$_m" ] || continue
    _v=$(cat "$_m" 2>/dev/null); [ -n "$_v" ] || continue
    _n=${_m%/taint}; _l="$_l ${_n##*/}:$_v"
  done
  [ "$_l" = " $2:O" ] && { echo "tainted 4096 = only $2 (out-of-tree, shipped by this board's image)"; return 0; }
  echo "tainted 4096 but the flagged modules are:${_l:- none} (expected only $2:O)"; return 1
}

# --- per-board decisions of HW-09 / HW-10b (pure functions, driven by selftest.sh) ---

# hw_board_id [os-release] [uname -m] - the board from VARIANT_ID (the same source
# ga-rauc-install uses). An image without VARIANT_ID on armv7l can only be an iHost (the one
# armv7 board), so it falls back to "ihost" like ga-rauc-install; any other arch without
# VARIANT_ID is unknown (empty) and the tests that need the board FAIL.
hw_board_id() {
  _b=$(sed -n 's/^VARIANT_ID=//p' "${1:-/etc/os-release}" 2>/dev/null | head -n 1 | tr -d "\"' ")
  [ -n "$_b" ] && { echo "$_b"; return 0; }
  [ "${2:-$(uname -m)}" = armv7l ] && echo ihost
  return 0
}

# hw_dsgw_zigbee_ok <by-path link> - rc 0 when the DSGW-210 Zigbee CH340 name resolves to a
# character device (a dangling or missing link, or a link to a non-device, is rc 1).
hw_dsgw_zigbee_ok() {
  _t=$(readlink -f "$1" 2>/dev/null) || return 1
  [ -n "$_t" ] && [ "$_t" != "$1" ] && [ -c "$_t" ]
}

# hw_dsgw_root_ok <root device> [sysfs block dir] - rc 0 when the root filesystem sits on a
# partition of an mmcblk disk whose media type is MMC (the soldered eMMC), not SD.
hw_dsgw_root_ok() {
  _d=$(echo "$1" | sed -n 's|^/dev/\(mmcblk[0-9]*\)p[0-9]*$|\1|p')
  [ -n "$_d" ] && [ "$(cat "${2:-/sys/block}/$_d/device/type" 2>/dev/null)" = MMC ]
}
