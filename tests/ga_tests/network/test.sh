#!/bin/sh
# Network configuration test suite - runs ON the device
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"
# Journal checks over "the last 5 min" wait until boot noise has left the window
# (Odoo #1222). Without the lib (serial runner) they judge at once, as before.
if [ -f "$SCRIPT_DIR/../lib/boot_settle.sh" ]; then
  . "$SCRIPT_DIR/../lib/boot_settle.sh"
else
  echo "  NOTE  lib/boot_settle.sh not shipped: journal checks do not wait for boot to settle"
  settled_run_test() { run_test "$@"; }
fi
. "$SCRIPT_DIR/../lib/board_pins.sh"
bp_load "$(ga_board)" || true   # unknown board: no pins, the checks that need one are red
. "$SCRIPT_DIR/checks.sh"
# Effective NM config = main file + conf.d, last definition wins (see checks.sh).
_NM_FILES="/etc/NetworkManager/NetworkManager.conf /etc/NetworkManager/conf.d/*.conf /run/NetworkManager/conf.d/*.conf"

suite_start "Network"

run_test "NET-01" "Static DNS entries for GA services" \
  "grep -q 'greenautarky' /etc/hosts 2>/dev/null"

run_test_show "NET-01b" "DNS entries" \
  "grep greenautarky /etc/hosts 2>/dev/null"

# Verify telemetry endpoints work by checking output loaded + no persistent errors
# (Both services run silently on success — no "wrote batch" messages at info level)

# Tier-1 (error logs) and tier-2 (metrics) shippers are consent-gated by design:
# telegraf has ConditionPathExists=/mnt/data/.ga-consent-metrics, fluent-bit
# (tier-1) has ConditionPathExists=/mnt/data/.ga-consent-error_logs. Without the
# marker the unit is inactive on purpose and its env file does not exist. Tests
# that assert on them must SKIP with the reason, not FAIL — on a fresh device
# without consent they were 12 structural reds (2026-09-02, K31 rc19).
_consent_metrics()    { [ -f /mnt/data/.ga-consent-metrics ]; }
_consent_error_logs() { [ -f /mnt/data/.ga-consent-error_logs ]; }
if _consent_metrics; then
run_test "NET-02" "Telegraf InfluxDB output loaded and no write errors" \
  "journalctl -u telegraf -b 0 --no-pager -q 2>/dev/null | grep -q 'Loaded outputs.*influxdb' && ! journalctl -u telegraf --no-pager -q --since '5 min ago' 2>/dev/null | grep -qi 'failed to write\|connection refused\|timeout'"
else
  skip_test "NET-02" "Telegraf InfluxDB output (tier-2 metrics consent not given)"
fi

if _consent_error_logs; then
settled_run_test "NET-03" "Fluent-Bit Loki output configured and delivering" \
  "journalctl -u fluent-bit -b 0 --no-pager -q 2>/dev/null | grep -q 'loki.greenautarky.com' && ! journalctl -u fluent-bit --no-pager -q --since '5 min ago' 2>/dev/null | grep -qi 'no upstream connections\|connection refused'"
else
  skip_test "NET-03" "Fluent-Bit (tier-1) Loki output (tier-1 error-log consent not given; tier-0 is covered by NET-03b)"
fi

# tier-0 is always on and is what a fresh device actually ships through
settled_run_test "NET-03b" "Fluent-Bit tier-0 active and delivering (no recent Loki errors)" \
  "systemctl is-active fluent-bit-tier0 >/dev/null 2>&1 && ! journalctl -u fluent-bit-tier0 --no-pager -q --since '5 min ago' 2>/dev/null | grep -qiE 'no upstream|broken connection|HTTP status=[45]'"

if _consent_metrics && _consent_error_logs; then
settled_run_test "NET-04" "Telemetry services active with no recent errors" \
  "systemctl is-active telegraf >/dev/null 2>&1 && systemctl is-active fluent-bit >/dev/null 2>&1 && ! journalctl -u telegraf -u fluent-bit --no-pager -q --since '5 min ago' 2>/dev/null | grep -qi 'error.*output\|failed to flush\|connection refused'"
else
  skip_test "NET-04" "telegraf + fluent-bit active (consent-gated tiers not enabled on this device)"
fi

# 0 = retry forever in NetworkManager. Shipped that way until rc20; on a
# link-less eth0 it drove the Supervisor into a D-Bus loop (Odoo #753). The
# effective value is the main file plus conf.d, last one wins.
_nm_confs="/etc/NetworkManager/NetworkManager.conf /etc/NetworkManager/conf.d/*.conf /run/NetworkManager/conf.d/*.conf"
# shellcheck disable=SC2086
_nm_retries="$(cat $_nm_confs 2>/dev/null | grep -E '^autoconnect-retries-default=' | tail -1 | cut -d= -f2)"
# A [connection] property default overrides [main] autoconnect-retries-default
# (NM uses the global default only when the property is -1). rc20 shipped
# connection.autoconnect-retries=0 below a bounded [main] default — the fix was
# inert and this test was green (2026-09-03). Any active 0 anywhere is a fail.
# shellcheck disable=SC2086
_nm_conn_zero="$(cat $_nm_confs 2>/dev/null | grep -cE '^connection\.autoconnect-retries=0')"
run_test "NET-04b" "NetworkManager autoconnect retries are bounded (default: ${_nm_retries:-unset}, [connection] overrides to 0: ${_nm_conn_zero})" \
  "[ -n '${_nm_retries}' ] && [ '${_nm_retries}' != '0' ] && [ '${_nm_retries}' != '-1' ] && [ '${_nm_conn_zero}' = '0' ]"

# Outcome, not config: a retry storm shows as activation failures per minute
# (818/60 s on K31 rc20 with retries=forever; 0 with the bounded default).
_nm_fails_60s="$(journalctl -u NetworkManager --since -60s --no-pager -q 2>/dev/null | grep -c 'Activation: failed')"
run_test "NET-04c" "No NetworkManager activation storm (failures in the last 60 s: ${_nm_fails_60s})" \
  "[ '${_nm_fails_60s}' -lt 10 ]"

run_test "NET-05" "Default gateway detected" \
  "ip route | grep -q '^default'"

# ping binary may be broken on minimal HAOS (BusyBox stub returns 1 always)
if ping -c 1 -W 2 127.0.0.1 >/dev/null 2>&1; then
  run_test "NET-06" "Internet connectivity (ping 1.1.1.1)" \
    "ping -c 1 -W 5 1.1.1.1 >/dev/null 2>&1"
else
  # Fallback: check gateway in ARP table (proves L2/L3 works)
  run_test "NET-06" "Network connectivity (gateway in ARP table)" \
    "GW=\$(ip route | grep '^default' | awk '{print \$3}'); grep -q \"\$GW\" /proc/net/arp 2>/dev/null"
fi

run_test_show "NET-GW" "Default gateway" \
  "ip route | grep '^default' | head -1 | awk '{print \$3}'"

# --- NM connectivity check ---

# NET-07: NM connectivity check configured
run_test "NET-07" "NM connectivity check configured" \
  "nm_effective uri \$(ls \$_NM_FILES 2>/dev/null) | grep -q '^https://checkonline.greenautarky.com/'"

# NET-08: NM reports online
NM_STATE=$(nmcli -t -f CONNECTIVITY general 2>/dev/null || echo "unknown")
run_test_show "NET-08" "NM connectivity state is 'full' (got: $NM_STATE)" \
  "[ '$NM_STATE' = 'full' ]"

# NET-09: GA connectivity endpoint reachable
run_test "NET-09" "checkonline.greenautarky.com reachable" \
  "curl -sf --connect-timeout 5 https://checkonline.greenautarky.com/online.txt 2>/dev/null | grep -q 'NetworkManager is online'"

# --- Ethernet disable state tests ---

# NET-13: Management script always available
run_test "NET-13" "ga-manage-ethernet script available" \
  "test -x /usr/sbin/ga-manage-ethernet"

# BEGIN eth-off (run by tests/gates/device_board_pins/selftest.sh -- keep the markers)
_GAENV="${GA_NET_GAENV:-/mnt/data/ga-env.conf}"
if [ -f "$_GAENV" ] && grep -q '^GA_ETHERNET_DISABLED=true' "$_GAENV" 2>/dev/null; then
  # Ethernet is disabled — verify the state is correct
  run_test "NET-10" "Ethernet disabled flag set" "true"

  _msg=$(nmcli -t -f DEVICE,STATE device status 2>/dev/null | bp_eth_off); _rc=$?
  show_verdict "NET-11" "${BP_ETH:-wired interface} is down when disabled" "$_rc" "$_msg"

  run_test "NET-12" "WiFi active when Ethernet disabled" \
    "nmcli -t -f DEVICE,STATE device status 2>/dev/null | grep -q '^wlan0:connected'"
else
  skip_test "NET-10" "Ethernet disabled flag set" "not reached: Ethernet is not disabled by flag"
  skip_test "NET-11" "${BP_ETH:-wired interface} is down when disabled" "not reached: Ethernet is not disabled by flag"
  skip_test "NET-12" "WiFi active when Ethernet disabled" "not reached: Ethernet is not disabled by flag"
fi
# END eth-off

# --- Supervisor DNS (GA entries in CoreDNS, written by Supervisor fork) ---

# NET-14: CoreDNS hosts file has GA entries (written by Supervisor _init_hosts)
DNS_HOSTS_14="/mnt/data/supervisor/dns/hosts"
run_test "NET-14" "CoreDNS hosts file has GA entries (Supervisor-managed)" \
  "test -f $DNS_HOSTS_14 && grep -q 'greenautarky' $DNS_HOSTS_14 2>/dev/null"

# NET-15: CoreDNS hosts has GA entries
DNS_HOSTS="/mnt/data/supervisor/dns/hosts"
if [ -f "$DNS_HOSTS" ]; then
  run_test "NET-15a" "CoreDNS hosts has ota.greenautarky.com" \
    "grep -q 'ota.greenautarky.com' $DNS_HOSTS"

  run_test "NET-15b" "CoreDNS hosts has influx.greenautarky.com" \
    "grep -q 'influx.greenautarky.com' $DNS_HOSTS"

  run_test "NET-15c" "CoreDNS hosts has loki.greenautarky.com" \
    "grep -q 'loki.greenautarky.com' $DNS_HOSTS"
else
  run_test "NET-15a" "CoreDNS hosts file exists" "false"
  run_test "NET-15b" "CoreDNS hosts has influx" "false"
  run_test "NET-15c" "CoreDNS hosts has loki" "false"
fi

# NET-16: Supervisor can resolve GA services
run_test "NET-16a" "Supervisor resolves ota.greenautarky.com" \
  "docker exec hassio_supervisor sh -c 'getent hosts ota.greenautarky.com' >/dev/null 2>&1"

# Split, because the old single check conflated two different failures and
# reported the wrong one. It asserted that /index.txt contains "OTA" and called
# a miss "endpoint unreachable" — so a served-but-empty manifest and a dead
# network looked identical. Measured on K31 2026-07-30: the endpoint answered
# HTTP 404 in 0.33 s over the public IP AND over the mesh IP, i.e. DNS, routing
# and TLS all worked, and the test still said unreachable.
#
# A 404 proves reachability. Same lesson as the fleet-manager /healthz probe,
# where a 404 is the normal response and still evidences a live service.
run_test "NET-16b" "OTA endpoint reachable from device (any HTTP response)" \
  "CODE=\$(curl -sk -o /dev/null -w '%{http_code}' --connect-timeout 10 -m 20 https://ota.greenautarky.com/ 2>/dev/null); \
   [ -n \"\$CODE\" ] && [ \"\$CODE\" != '000' ]"

# NET-16c asserts what the OTA path actually depends on: a bundle is fetchable
# with STRICT TLS.
#
# I first wrote this as "/index.txt contains OTA", inheriting that from the old
# NET-16b. Then I checked, and nothing in this repo, ga_manager or
# ga-fleet-manager reads index.txt — it exists only on a decommissioned host and
# 404s on the current one. So it was a test with no consumer, asserting a legacy
# artifact.
#
# What OTA genuinely needs is what ga-rauc-install does: fetch
# /releases/<version>/haos_ihost-<version>.raucb with `curl --fail` and NO -k.
# The TLS strictness is the load-bearing part — measured 2026-07-30, the
# decommissioned host still serves that path but its certificate expired
# 2026-06-30, so a lenient probe reports success (HTTP 200 with -k) where the
# real installer fails (exit 60, ssl_verify=10). A check that is more forgiving
# than the code it guards is worse than none.
#
# -I so this stays a HEAD request: the bundle is ~240 MB and the point is
# reachability + trust, not a download.
_OTA_VER="$(sed -n 's/^VERSION_ID=//p' /etc/os-release 2>/dev/null | tr -d '"')"
_OTA_LABEL="$(head -1 /etc/ga-release 2>/dev/null)"
# The prod slot is staged by push-ota.sh for FINAL releases only (rc builds go to
# releases/<ver>/<label>/, dev builds are never staged), so a 404 on a dev/rc
# image is expected, not a defect. Final or unknown label stays strict.
if [ -z "$_OTA_VER" ]; then
  skip_test "NET-16c" "OTA bundle fetch" "cannot read VERSION_ID from /etc/os-release"
elif ! ota_prod_slot_required "$_OTA_LABEL"; then
  skip_test "NET-16c" "OTA prod-slot bundle fetch" "pre-release build ($_OTA_LABEL): prod slot is staged for final releases only"
elif _np=$(ota_not_promoted_reason "$_OTA_LABEL" \
    "$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 10 -m 20 "https://ota.greenautarky.com/releases/${_OTA_VER}/PROMOTED.json" 2>/dev/null)"); then
  # A final is promoted only after its gate (KB #381); strict TLS (no -k) on this probe
  # too, so a broken certificate is a non-answer and NET-16c below runs and fails.
  skip_test "NET-16c" "OTA prod-slot bundle fetch" "$_np"
else
  run_test "NET-16c" "OTA bundle for $_OTA_VER fetchable with STRICT TLS (as ga-rauc-install does)" \
    "curl -sf -I --connect-timeout 10 -m 25 -o /dev/null \
       https://ota.greenautarky.com/releases/${_OTA_VER}/haos_ihost-${_OTA_VER}.raucb"
fi


# NET-20: MAC randomization is OFF (ADR-0029 D6 — stable device identity).
# The control is `wifi.cloned-mac-address=permanent` in NetworkManager.conf's
# [connection-wifi-defaults]; the observable is that wlan0's ACTIVE MAC equals
# its PERMANENT hardware MAC. `nmcli -f GENERAL.HWADDR,GENERAL.PERM-HWADDR` on
# the device reports both; they must match. Config is NOT changed by this
# package — only asserted (the shipped conf already sets it).
if command -v nmcli >/dev/null 2>&1 && nmcli -t -f DEVICE device 2>/dev/null | grep -qx wlan0; then
  _hw="$(nmcli -t -f GENERAL.HWADDR device show wlan0 2>/dev/null | sed 's/^GENERAL.HWADDR://' | tr 'a-f' 'A-F' | tr -d '\\')"
  _perm="$(nmcli -t -f GENERAL.PERM-HWADDR device show wlan0 2>/dev/null | sed 's/^GENERAL.PERM-HWADDR://' | tr 'a-f' 'A-F' | tr -d '\\')"
  if [ -n "$_perm" ] && [ "$_perm" != "00:00:00:00:00:00" ]; then
    run_test "NET-20" "wlan0 active MAC == permanent MAC (no randomization; hw=$_hw perm=$_perm)" \
      "[ -n '$_hw' ] && [ '$_hw' = '$_perm' ]"
  else
    skip_test "NET-20" "wlan0 MAC randomization off (permanent MAC not reported by this driver)"
  fi
  run_test "NET-21" "NetworkManager default pins the permanent MAC for wifi" \
    "[ \"\$(nm_effective wifi.cloned-mac-address \$(ls \$_NM_FILES 2>/dev/null))\" = permanent ]"
  run_test "NET-22" "scan-time MAC randomization disabled" \
    "[ \"\$(nm_effective wifi.scan-rand-mac-address \$(ls \$_NM_FILES 2>/dev/null))\" = no ]"
else
  skip_test "NET-20" "wlan0 MAC == permanent (no wlan0 / no nmcli)"
  skip_test "NET-21" "NetworkManager pins permanent MAC (no nmcli host run)"
  skip_test "NET-22" "scan-time MAC randomization off (no nmcli host run)"
fi

# --- uplink ladder (NET-23..25) ---------------------------------------------
# The staircase that keeps the device on a rung that carries internet. NET-25
# reads the ladder's own verdict rather than "is the timer running": a timer
# that runs and decides nothing looks identical to a healthy device.
run_test "NET-23" "uplink ladder installed" \
  "test -x /usr/sbin/ga-uplink-ladder"
run_test "NET-24" "uplink ladder scheduled" \
  "systemctl is-active ga-uplink-ladder.timer"
UPLINK_STATUS=/mnt/data/supervisor/share/ga-uplink.json
if [ -f "$UPLINK_STATUS" ]; then
  run_test "NET-25" "uplink ladder published a rung and a verdict" \
    "grep -q '\"rung\"' $UPLINK_STATUS && grep -q '\"verdict\"' $UPLINK_STATUS"
else
  skip_test "NET-25" "uplink status file" "ladder has not run yet (first 2 min after boot)"
fi

suite_end
