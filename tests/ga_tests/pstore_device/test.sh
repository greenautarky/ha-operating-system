#!/bin/sh
# pstore_device - kernel crash/hang evidence on the device (Odoo #2101). READ-ONLY.
#
# The decisions of the collector (archive vs drain, loud failures) are proven host-side by
# tests/gates/pstore_ramoops/selftest.sh against the LIVE script. This suite asks the running
# kernel and the running boot: is the region there, is the driver built in, will a hang end in
# a panic, did the collector run. The destructive half (force a panic, read the record after
# the reboot) is the host-side `crash_panic` suite of run_device_tests.sh, BENCH devices only.
#
#   PSD-01  ramoops registered as the pstore backend, built in (no module needed), region
#           inside the pinned window [0x10000000, 0x38000000), 1 MiB
#   PSD-02  /sys/fs/pstore is mounted
#   PSD-03  iHost only: /dev/pmsg0 exists (PSTORE_PMSG=y; ga-storage-watchdog writes there)
#   PSD-04  kernel.hung_task_panic=1, hung_task_timeout_secs in 120..600, softlockup_panic=1,
#           panic in 1..30, panic_on_oops=0
#   PSD-05  systemd-pstore is told to leave the records alone (Storage=none, Unlink=no)
#   PSD-06  ga-pstore-collect ran this boot (unit result success) and its status file parses;
#           a state "failed" is a FAIL (a crash record that could not be archived)
#   PSD-07  nothing is left in /sys/fs/pstore once the collector has run
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"
. "$SCRIPT_DIR/../lib/rc2_checks.sh"

suite_start "pstore / ramoops crash evidence (Odoo #2101)"

STATUS="${GA_PSD_STATUS:-/run/ga-pstore.json}"
IS_IHOST=0; grep -qi 'sonoff' /proc/device-tree/model 2>/dev/null && IS_IHOST=1

# PSD-01
# The region is read from sysfs, which does not age: dmesg (a 128 KiB ring) loses the boot-time line as
# soon as anything floods the kernel log, and the volatile journal drops it after about half a day of
# uptime. The log line is only the fallback.
LINE="$(ck_ramoops_line)"
_rc=1
if ck_ramoops_window_ok "$LINE" \
   && [ ! -d /sys/module/ramoops/holders ] && ! lsmod 2>/dev/null | grep -q '^ramoops '; then _rc=0; fi
show_verdict "PSD-01" "ramoops registered, built in, 1 MiB inside the pinned window" "$_rc" "${LINE:-ramoops is not the registered pstore backend (sysfs) and there is no 'ramoops: using' line in the kernel log}"

# PSD-02
if mount 2>/dev/null | grep -q ' /sys/fs/pstore '; then _rc=0; else _rc=1; fi
show_verdict "PSD-02" "/sys/fs/pstore is mounted" "$_rc" ""

# PSD-03
if [ "$IS_IHOST" = 1 ]; then
  if [ -c /dev/pmsg0 ]; then _rc=0; else _rc=1; fi
  show_verdict "PSD-03" "/dev/pmsg0 exists (PSTORE_PMSG)" "$_rc" ""
else
  skip_test "PSD-03" "/dev/pmsg0" "iHost only (the DSGW-210 region has no pmsg zone)"
fi

# PSD-04
HP="$(cat /proc/sys/kernel/hung_task_panic 2>/dev/null)"; HT="$(cat /proc/sys/kernel/hung_task_timeout_secs 2>/dev/null)"
SP="$(cat /proc/sys/kernel/softlockup_panic 2>/dev/null)"; PT="$(cat /proc/sys/kernel/panic 2>/dev/null)"; PO="$(cat /proc/sys/kernel/panic_on_oops 2>/dev/null)"
_rc=1
case "$HT$PT" in *[!0-9]*|"") ;; *)
  if [ "$HP" = 1 ] && [ "$HT" -ge 120 ] && [ "$HT" -le 600 ] && [ "$SP" = 1 ] && [ "$PT" -ge 1 ] && [ "$PT" -le 30 ] && [ "$PO" = 0 ]; then _rc=0; fi ;;
esac
show_verdict "PSD-04" "hung-task + soft-lockup panic armed, panic reboots, oops does not" "$_rc" "hung_task_panic=$HP timeout=$HT softlockup_panic=$SP panic=$PT panic_on_oops=$PO"

# PSD-05
CF="$(ls /usr/lib/systemd/pstore.conf.d/*.conf /etc/systemd/pstore.conf.d/*.conf /etc/systemd/pstore.conf 2>/dev/null)"
ST="$(cat $CF 2>/dev/null | sed -n 's/^[[:space:]]*Storage[[:space:]]*=[[:space:]]*//p' | tail -1 | tr -d '[:space:]')"
UN="$(cat $CF 2>/dev/null | sed -n 's/^[[:space:]]*Unlink[[:space:]]*=[[:space:]]*//p' | tail -1 | tr -d '[:space:]')"
if [ "$ST" = none ] && [ "$UN" = no ]; then _rc=0; else _rc=1; fi
show_verdict "PSD-05" "systemd-pstore leaves the records to ga-pstore-collect" "$_rc" "Storage=$ST Unlink=$UN"

# PSD-06 / 07
RES="$(systemctl show -p Result --value ga-pstore-collect.service 2>/dev/null)"
STATE="$(jq -r '.state // empty' "$STATUS" 2>/dev/null)"
if [ "$RES" = success ] && [ -n "$STATE" ] && [ "$STATE" != failed ]; then _rc=0; else _rc=1; fi
show_verdict "PSD-06" "ga-pstore-collect ran this boot; no failed archive" "$_rc" "result=${RES:-none} state=${STATE:-none} $(jq -c '{reason,records,archive}' "$STATUS" 2>/dev/null)"
if [ -z "$(ls -A /sys/fs/pstore 2>/dev/null)" ]; then _rc=0; else _rc=1; fi
show_verdict "PSD-07" "/sys/fs/pstore is empty after the collector" "$_rc" "$(ls /sys/fs/pstore 2>/dev/null | tr '\n' ' ')"

suite_end
