#!/bin/sh
# Hardware driver integration tests - runs ON the device (iHost, DSGW-210)
# Verifies that all critical hardware drivers probe successfully.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"

suite_start "Hardware"

. "$SCRIPT_DIR/board_expect.sh"
hw_board_expect "${HW_FORCE_ARCH:-$(uname -m)}"; _hw_known=$?
run_test "HW-00" "board expectations known ($(uname -m))" "[ $_hw_known -eq 0 ]"

# The board, from the image itself (the same source ga-rauc-install uses). Tests whose
# expectation differs per board branch on it; an unknown board FAILS those tests rather
# than passing them on another board's assumption (HW-09 and HW-10b passed on a DSGW-210
# for the wrong reason until 2026-12-15: it has a /dev/ttyS4 placeholder and an mmcblk1).
HW_BOARD="${HW_FORCE_BOARD:-$(sed -n 's/^VARIANT_ID=//p' /etc/os-release 2>/dev/null | tr -d '\"')}"
DSGW_ZIGBEE=/dev/serial/by-path/platform-ff5c0000.usb-usb-0:1.3:1.0-port0

# --- WiFi (RTL8723DS via SDIO) ---

run_test "HW-01" "WiFi interface wlan0 present" \
  "ip link show wlan0 >/dev/null 2>&1"

# HW-02 asserts the DURABLE fact; HW-02b asserts the volatile one and skips with
# a reason when the device can no longer see it. wifi_probe.sh carries the why,
# the K31 measurement behind the split, and the log-selection defect it fixes.
. "$SCRIPT_DIR/wifi_probe.sh"

run_test "HW-02" "${HW_WIFI_MOD:-WiFi} driver loaded" \
  "[ -n \"$HW_WIFI_MOD\" ] && [ -d /sys/module/$HW_WIFI_MOD ]"

_hw_verdict=$(wifi_kernel_log | wifi_probe_verdict)
if [ "$_hw_verdict" = uncovered ]; then
  skip_test "HW-02b" "No eFuse dump failures during the WiFi probe" \
    "no kernel log still reaches back to the probe (uptime $(cut -d. -f1 /proc/uptime 2>/dev/null)s) — HW-02 above answers whether the driver is loaded"
else
  run_test "HW-02b" "No eFuse dump failures during the WiFi probe" \
    "[ \"$_hw_verdict\" = clean ]"
fi

# RTL8723DS produces benign SDIO warnings during probe — filter those out
warn_test "HW-03" "No unexpected SDIO/MMC errors in dmesg" \
  "! dmesg | grep -i 'mmc1' | grep -vi 'rtw\|rtl\|wlan\|wifi\|8723' | grep -qi 'error\|failed\|timeout'"

if ip link show wlan0 >/dev/null 2>&1; then
  run_test_show "HW-04" "WiFi can scan networks" \
    "nmcli dev wifi list 2>/dev/null | head -3 || echo 'scan returned no results'"
else
  skip_test "HW-04" "WiFi scan" "wlan0 not present"
fi

# --- Ethernet ---

run_test "HW-05" "Ethernet interface ${HW_ETH:-?} present" \
  "[ -n \"$HW_ETH\" ] && ip link show $HW_ETH >/dev/null 2>&1"

run_test_show "HW-06" "Ethernet link state" \
  "cat /sys/class/net/${HW_ETH:-none}/operstate 2>/dev/null"

# --- USB ---

run_test "HW-07" "USB subsystem functional" \
  "ls /sys/bus/usb/devices/ >/dev/null 2>&1"

if command -v lsusb >/dev/null 2>&1; then
  run_test_show "HW-08" "USB devices enumerated" \
    "lsusb 2>/dev/null | head -5"
else
  run_test_show "HW-08" "USB devices enumerated" \
    "ls /sys/bus/usb/devices/*/product 2>/dev/null | while read f; do echo \"\$(cat \$f)\"; done | head -5"
fi

# --- USB host port: CLOSED by default (ADR-0029 D3/D6) ---
# HW-08a used to assert "USB host port enabled (for RNDIS stick support)".
# That claim is now false by design: the host DATA path is closed unless a
# device is declared (usbcore.authorized_default=0 + an allowlist). A status
# claim that misstates what ships is a bug (N19), so the assertion is REPLACED,
# not kept beside the new one.
# Holds on a device updated over the air as well as on a fresh flash: the flag
# is appended by boot.scr after the device's own cmdline.txt (which the RAUC
# boot hook restores on every update). Run it on an OTA-updated canary too.
run_test "HW-08a" "USB host controller NOT authorized by default (host data path closed)" \
  "for f in /sys/bus/usb/devices/usb*/authorized_default; do [ -e \"\$f\" ] && [ \"\$(cat \"\$f\" 2>/dev/null)\" != \"0\" ] && exit 1; done; ls /sys/bus/usb/devices/usb*/authorized_default >/dev/null 2>&1"

# The kernel keeps the LAST usbcore.authorized_default on its command line, so
# that is the one asserted — a 0 followed by a 1 is an open port.
run_test "HW-08a3" "kernel command line closes the USB host port (last usbcore.authorized_default is 0)" \
  "[ \"\$(tr ' ' '\\n' < /proc/cmdline | sed -n 's/^usbcore\.authorized_default=//p' | tail -1)\" = 0 ]"

run_test "HW-08a2" "USB authorize helper + empty-by-default allowlist shipped" \
  "test -x /usr/libexec/ga-usb-authorize && test -f /usr/share/ga-usb-allowlist && ! grep -qviE '^[[:space:]]*(#|\$)' /usr/share/ga-usb-allowlist"

run_test "HW-08b" "USB gadget (serial console) functional" \
  "dmesg | grep -q 'Gadget Serial\|g_serial\|dwc3.*peripheral' || [ -c /dev/ttyGS0 ]"

# HW-08e (Odoo #1723): the iHost's built-in g_serial gadget carries an
# iSerialNumber equal to the SoC serial, so a flasher station can identify the
# device from the USB descriptor. U-Boot appends g_serial.iSerialNumber=${serial#}
# (uboot-boot.ush); the kernel exposes the same value as DT /serial-number.
# Applies where g_serial is built in (iHost); other boards use configfs gadgets.
if [ -d /sys/module/g_serial ]; then
  run_test "HW-08e" "USB gadget iSerialNumber (g_serial) == DT serial-number (16 lowercase hex)" \
    "dt=\$(tr -d '\\0' < /sys/firmware/devicetree/base/serial-number); echo \"\$dt\" | grep -qE '^[0-9a-f]{16}\$' && [ \"\$(tr ' ' '\\n' < /proc/cmdline | sed -n 's/^g_serial\\.iSerialNumber=//p' | tail -1)\" = \"\$dt\" ]"
else
  skip_test "HW-08e" "USB gadget iSerialNumber (g_serial not built in on this board)"
fi

# HW-08d: USB RNDIS device detected (if plugged in)
if lsusb 2>/dev/null | grep -qi 'RNDIS\|CDC.*Ethernet\|modem\|4G\|LTE'; then
  run_test "HW-08d" "USB RNDIS/modem device detected" "true"
else
  skip_test "HW-08d" "USB RNDIS device detected (no USB modem plugged in)"
fi

# --- Zigbee (internal EFR32 on UART4 = /dev/ttyS4; ttyS3 is the LED MCU) ---

case "$HW_BOARD" in
  ihost)   run_test "HW-09" "Zigbee serial device present (internal UART)" \
             "[ -c /dev/ttyS4 ]" ;;
  dsgw210) run_test "HW-09" "Zigbee serial device present (CH340 on hub port 1.3, by-path)" \
             "[ -c \"\$(readlink -f $DSGW_ZIGBEE)\" ] && [ \"\$(readlink -f $DSGW_ZIGBEE)\" != $DSGW_ZIGBEE ]" ;;
  *)       run_test "HW-09" "Zigbee serial device present (unknown board '$HW_BOARD')" "false" ;;
esac

# Zigbee dongle firmware version (from Z2M coordinator info)
if command -v docker >/dev/null 2>&1; then
  Z2M_CONTAINER=$(docker ps --format '{{.Names}}' 2>/dev/null | grep "ga_zigbee2mqtt" | head -1)
  if [ -n "$Z2M_CONTAINER" ]; then
    # Z2M config is at /config/zigbee2mqtt/configuration.yaml inside the container
    Z2M_CFG="/config/zigbee2mqtt/configuration.yaml"
    run_test_show "HW-09b" "Z2M coordinator detected" \
      "docker exec $Z2M_CONTAINER cat $Z2M_CFG 2>/dev/null | grep -q 'serial'"

    Z2M_PORT=$(docker exec "$Z2M_CONTAINER" cat $Z2M_CFG 2>/dev/null | grep 'port:' | head -1 | awk '{print $2}' || true)
    run_test_show "HW-09c" "Z2M serial port configured (${Z2M_PORT:-?})" \
      "[ -n \"$Z2M_PORT\" ]"
  else
    skip_test "HW-09b" "Z2M coordinator detected" "zigbee2mqtt not running"
    skip_test "HW-09c" "Z2M serial port configured" "zigbee2mqtt not running"
  fi
else
  skip_test "HW-09b" "Z2M coordinator detected" "docker not found"
  skip_test "HW-09c" "Z2M serial port configured" "docker not found"
fi

# --- eMMC ---

run_test "HW-10" "eMMC block device present" \
  "ls /dev/mmcblk* >/dev/null 2>&1"

ROOT_DEV=$(mount | grep 'on / ' | awk '{print $1}')
case "$HW_BOARD" in
  ihost)
    # Verify root filesystem is on SD card, not eMMC (eMMC should be erased)
    run_test_show "HW-10b" "Root filesystem on SD card (not eMMC)" \
      "echo \"$ROOT_DEV\" | grep -qv 'mmcblk0' || mount | grep 'on / ' | grep -q '/dev/sd\|/dev/vd\|loop'" ;;
  dsgw210)
    # The DSGW-210 boots from its soldered eMMC: the root disk must report media type MMC
    # (measured on DUT2 2026-12-15: /dev/mmcblk1p4, type MMC).
    _rd=$(echo "$ROOT_DEV" | sed -n 's|^/dev/\(mmcblk[0-9]*\)p[0-9]*$|\1|p')
    run_test_show "HW-10b" "Root filesystem on the eMMC (${ROOT_DEV}, type $(cat /sys/block/${_rd:-none}/device/type 2>/dev/null))" \
      "[ -n \"$_rd\" ] && [ \"\$(cat /sys/block/$_rd/device/type 2>/dev/null)\" = MMC ]" ;;
  *)
    run_test_show "HW-10b" "Root filesystem medium (unknown board '$HW_BOARD')" "false" ;;
esac

# Check eMMC first sector is zeroed (erased during provisioning; iHost only - the
# DSGW-210 boots from its eMMC)
if [ "$HW_BOARD" = dsgw210 ]; then
  skip_test "HW-10c" "eMMC first sector is zeroed" "dsgw210 boots from its eMMC (not erased by design)"
elif [ -b /dev/mmcblk0 ]; then
  # Count non-zero bytes in first 512 bytes (wc -c includes trailing newline, so ≤1 = all zeros)
  NONZERO=$(dd if=/dev/mmcblk0 bs=512 count=1 2>/dev/null | od -A n -t x1 | tr -d ' \n' | sed 's/00//g' | wc -c)
  run_test_show "HW-10c" "eMMC first sector is zeroed (non-zero bytes: ${NONZERO})" \
    "[ \"$NONZERO\" -le 1 ]"
else
  skip_test "HW-10c" "eMMC first sector is zeroed" "mmcblk0 not found"
fi

run_test_show "HW-11" "Root filesystem type" \
  "mount | grep 'on / ' | awk '{print \$5}'"

# --- Kernel health ---

# 0, or exactly 512 with the one known boot WARN (rockchip_pm_domain_probe / clk_bulk_put); taint.sh.
. "$SCRIPT_DIR/taint.sh"
_hw_taint=$(cat /proc/sys/kernel/tainted 2>/dev/null)
_hw_taint_msg=$(wifi_kernel_log | hw_taint_verdict "$_hw_taint"); _hw_taint_rc=$?
if [ "$_hw_taint_rc" -ne 0 ] && [ -n "$HW_OOT" ]; then
  _hw_taint_msg=$(hw_taint_oot_verdict "$_hw_taint" "$HW_OOT"); _hw_taint_rc=$?
fi
show_verdict "HW-12" "Kernel not tainted (or only the board's known cause)" "$_hw_taint_rc" "$_hw_taint_msg"

run_test "HW-13" "No critical driver errors in dmesg" \
  "! dmesg | grep -iE 'probe.*failed|driver.*error|firmware.*failed' | grep -v 'rtw_8723ds' | grep -qi 'fail\|error'"

# --- Watchdog ---

run_test "HW-15" "Watchdog device present" \
  "ls /dev/watchdog* >/dev/null 2>&1"

# --- Install WiFi fallback ---

run_test "HW-16" "GreenAutarky-Install WiFi connection configured" \
  "nmcli -t -f NAME connection show 2>/dev/null | grep -q 'GreenAutarky-Install'"

run_test "HW-16b" "Install WiFi has low priority (Ethernet wins)" \
  "nmcli -t -f connection.autoconnect-priority connection show GreenAutarky-Install 2>/dev/null | grep -q '\-10'"

run_test "HW-16c" "Install WiFi autoconnect enabled" \
  "nmcli -t -f connection.autoconnect connection show GreenAutarky-Install 2>/dev/null | grep -qi 'yes'"

# --- Critical binaries & libraries ---

# GA-specific binaries
run_test "HW-17a" "openssl binary available" \
  "command -v openssl >/dev/null 2>&1"

if command -v openssl >/dev/null 2>&1; then
  run_test "HW-17b" "openssl dgst works (HMAC-SHA256)" \
    "echo -n test | openssl dgst -sha256 -hmac testkey 2>/dev/null | grep -qE '[0-9a-f]{64}'"
else
  run_test "HW-17b" "openssl dgst works" "false"
fi

run_test "HW-17c" "netbird binary available" \
  "command -v netbird >/dev/null 2>&1"

run_test "HW-17d" "os-agent binary available" \
  "command -v os-agent >/dev/null 2>&1"

# System binaries (critical for operations)
for bin in nmcli rauc dockerd jq curl ip sha256sum; do
  run_test "HW-18-$bin" "$bin available" \
    "command -v $bin >/dev/null 2>&1"
done

# Functional checks
run_test "HW-19a" "rauc status works" \
  "rauc status >/dev/null 2>&1"

run_test "HW-19b" "nmcli works" \
  "nmcli general >/dev/null 2>&1"

run_test "HW-19c" "Docker daemon running" \
  "docker info >/dev/null 2>&1"

run_test "HW-19d" "jq works" \
  "echo '{}' | jq . >/dev/null 2>&1"

# --- Summary dmesg scan ---

DMESG_ERRS=$(dmesg | grep -ciE 'error|fail' 2>/dev/null || echo 0)
run_test_show "HW-SUM" "Total dmesg error/fail mentions" \
  "echo \"\$DMESG_ERRS lines (review with: dmesg | grep -iE error.fail)\""

suite_end
