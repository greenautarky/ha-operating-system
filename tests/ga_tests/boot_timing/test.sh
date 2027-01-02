#!/bin/sh
# Boot timing test suite - runs ON the device
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"

suite_start "Boot Timing"

run_test "BOOT-01" "Boot timing script exists and executable" \
  "test -x /usr/libexec/ga-boot-timing"

run_test "BOOT-02" "Script produces InfluxDB line protocol" \
  "/usr/libexec/ga-boot-timing 2>/dev/null | grep -q '^boot_timing'"

# Boot totals: ga-boot-timing reads them from the systemd manager (the image has
# no systemd-analyze). Userspace and total exist only once the boot has finished,
# which the manager says with a non-zero finish timestamp. Only that answer
# skips; a manager that cannot be asked runs the test.
run_test "BOOT-03" "Kernel time present in output" \
  "/usr/libexec/ga-boot-timing 2>/dev/null | grep -qE '[ ,]kernel=[0-9]'"

BOOT_FINISH=$(systemctl show -p FinishTimestampMonotonic 2>/dev/null | cut -d= -f2)
if [ "$BOOT_FINISH" = "0" ]; then
  skip_test "BOOT-03b" "Userspace and total time present" "boot not finished: FinishTimestampMonotonic=0"
else
  run_test "BOOT-03b" "Userspace and total time present" \
    "OUT=\$(/usr/libexec/ga-boot-timing 2>/dev/null); echo \"\$OUT\" | grep -qE '[ ,]userspace=[0-9]' && echo \"\$OUT\" | grep -qE '[ ,]total=[0-9]'"
fi

run_test "BOOT-04a" "network_online milestone present" \
  "/usr/libexec/ga-boot-timing 2>/dev/null | grep -q 'network_online='"

run_test "BOOT-04b" "docker milestone present" \
  "/usr/libexec/ga-boot-timing 2>/dev/null | grep -q 'docker='"

run_test "BOOT-04c" "multi_user milestone present" \
  "/usr/libexec/ga-boot-timing 2>/dev/null | grep -q 'multi_user='"

run_test "BOOT-05" "Service times are plausible (0 < t < 600s)" \
  "OUT=\$(/usr/libexec/ga-boot-timing 2>/dev/null); for f in crash_marker network_online docker multi_user; do V=\$(echo \"\$OUT\" | grep -oE \"\${f}=[0-9.]+\" | cut -d= -f2 | cut -d. -f1); [ -n \"\$V\" ] && [ \"\$V\" -gt 0 ] && [ \"\$V\" -lt 600 ] || return 1; done"

run_test "BOOT-06" "Telegraf exec input configured" \
  "grep -q 'ga-boot-timing' /etc/telegraf/telegraf.conf 2>/dev/null"


# Tier-1 (error logs) and tier-2 (metrics) shippers are consent-gated by design:
# telegraf has ConditionPathExists=/mnt/data/.ga-consent-metrics, fluent-bit
# (tier-1) has ConditionPathExists=/mnt/data/.ga-consent-error_logs. Without the
# marker the unit is inactive on purpose and its env file does not exist. Tests
# that assert on them must SKIP with the reason, not FAIL — on a fresh device
# without consent they were 12 structural reds (2026-09-02, K31 rc19).
_consent_metrics()    { [ -f /mnt/data/.ga-consent-metrics ]; }
_consent_error_logs() { [ -f /mnt/data/.ga-consent-error_logs ]; }
if _consent_metrics; then
  run_test "BOOT-07" "Telegraf exec input loaded (collects boot_timing)" \
    "journalctl -u telegraf -b 0 --no-pager -q 2>/dev/null | grep -q 'Loaded inputs.*exec'"
else
  skip_test "BOOT-07" "Telegraf exec input (tier-2 metrics consent not given — telegraf inactive by design)"
fi

run_test "BOOT-10" "Script handles errors gracefully (exit 0)" \
  "/usr/libexec/ga-boot-timing >/dev/null 2>&1"

run_test_show "BOOT-OUT" "Boot timing output" \
  "/usr/libexec/ga-boot-timing 2>/dev/null"

skip_test "BOOT-08" "Boot ID unique per boot" "requires 2+ reboots"
skip_test "BOOT-09" "Timing consistent after reboot" "requires reboot"

suite_end
