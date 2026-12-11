#!/bin/sh
# On-device: the dongle timer must not take wlan0 off a working uplink, and the
# profile order must be ETH > customer/install WiFi > dongle (Odoo #2228).
# NON-DESTRUCTIVE: it runs the timer service once and compares the active
# connection before and after. It never brings anything up or down.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"
. "$SCRIPT_DIR/../lib/rc2_checks.sh"
suite_start "uplink one owner (device)"

CONN=openstick-auto
cur() { nmcli -t -f NAME,DEVICE connection show --active 2>/dev/null | awk -F: '$2=="wlan0"{print $1; exit}'; }
prio() { nmcli -g connection.autoconnect-priority connection show "$1" 2>/dev/null; }

run_test "OWN-01" "the timer script contains no 'connection up' (it only creates/refreshes the profile)" \
  "! grep -v '^[[:space:]]*#' /usr/sbin/ga-openstick-autoconnect | grep -q 'connection up'"
run_test "OWN-02" "the ladder carries the NetBird nudge after a switch" \
  "grep -q 'mesh_after_switch' /usr/sbin/ga-uplink-ladder"
run_test "OWN-03" "ga-uplink-ladder timer is active (the one switch owner)" \
  "systemctl is-active ga-uplink-ladder.timer >/dev/null 2>&1"

if nmcli -t -f NAME connection show 2>/dev/null | grep -qx "$CONN"; then
  P=$(prio "$CONN")
  run_test "OWN-04" "dongle priority ($P) is below the install WiFi and any customer WiFi" \
    "[ '$P' -lt \"\$(prio GreenAutarky-Install)\" ] 2>/dev/null"
  run_test "OWN-05" "dongle route metric is 500" \
    "[ \"\$(nmcli -g ipv4.route-metric connection show $CONN)\" = 500 ]"
else
  skip_test "OWN-04" "dongle priority order" "no $CONN profile on this device (no stick seen yet)"
  skip_test "OWN-05" "dongle route metric" "no $CONN profile on this device"
fi

BEFORE=$(cur)
T0=$(date +%s)
if [ -n "$BEFORE" ] && [ "$BEFORE" != "$CONN" ] && [ "$(nmcli -t -f CONNECTIVITY general status)" = full ]; then
  rm -f /mnt/data/.ga-openstick-cooldown
  systemctl start ga-openstick-autoconnect.service >/dev/null 2>&1
  AFTER=$(cur)
  run_test "OWN-06" "running the timer service keeps wlan0 on '$BEFORE' (got '$AFTER')" "[ '$AFTER' = '$BEFORE' ]"
  run_test "OWN-07" "internet still full after the timer run" \
    "[ \"\$(nmcli networking connectivity check)\" = full ]"
  # "Deactivated successfully." (systemd, every service run) contains "activated": ck_unit_log_activation
  # matches an activation, not that. NetworkManager's own journal is read too: it names every activation.
  run_test "OWN-08" "the timer never activated $CONN since the test started" \
    "! journalctl -u ga-openstick-autoconnect --since @$T0 2>/dev/null | ck_unit_log_activation && ! journalctl -u NetworkManager --since @$T0 2>/dev/null | ck_nm_activated '$CONN'"
else
  skip_test "OWN-06" "timer keeps a healthy uplink" "wlan0 not on a full non-dongle uplink (now: '${BEFORE:-none}')"
  skip_test "OWN-07" "internet after timer" "see OWN-06"
  skip_test "OWN-08" "timer never activated" "see OWN-06"
fi
suite_end
