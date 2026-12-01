#!/bin/sh
# Crash detection test suite - runs ON the device
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"

suite_start "Crash Detection"

run_test "CRASH-01a" "ga-crash-marker service enabled" \
  "systemctl is-enabled ga-crash-marker"

run_test "CRASH-01b" "ga-boot-check service enabled" \
  "systemctl is-enabled ga-boot-check"

run_test "CRASH-02" "Crash marker file exists (active boot)" \
  "test -f /mnt/data/.ga_unclean_shutdown"

# The journal is PERSISTENT again (2026-11-30; it was RAM-only from BOSv1.5.2 to
# BOSv1.6.1, Odoo #1256): on the data partition, hard-capped, `journalctl -b -1`
# works, and ga-journal-persist-check warns loudly if it fell back to RAM.
# Everything is judged by OUTCOME (which files journald has open, which device
# they are on), never by grepping one config file: on HAOS 18.x the value comes
# from a drop-in and a later-sorting board drop-in can set it back.
_jd_open() { # journal files journald holds open, matching ERE $1
  p=$(pidof systemd-journald) || return 1
  [ -n "$p" ] && ls -l /proc/$p/fd 2>/dev/null | grep -qE "$1"
}
# effective [Journal] KEY as journald reads it: main file, then drop-ins sorted by
# file name (same name: /etc beats /run beats /usr/local/lib beats /usr/lib), last wins
_jd_eff() {
  _names=$(ls /usr/lib/systemd/journald.conf.d /usr/local/lib/systemd/journald.conf.d /run/systemd/journald.conf.d /etc/systemd/journald.conf.d 2>/dev/null | grep '\.conf$' | LC_ALL=C sort -u)
  _files=/etc/systemd/journald.conf
  for _n in $_names; do
    for _d in /etc /run /usr/local/lib /usr/lib; do
      if [ -f "$_d/systemd/journald.conf.d/$_n" ]; then _files="$_files $_d/systemd/journald.conf.d/$_n"; break; fi
    done
  done
  cat $_files 2>/dev/null | sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" | tail -1 | tr -d '[:space:]'
}
_jd_mb() { case "$1" in *[Gg]) echo $(( ${1%[Gg]} * 1024 )) ;; *[Mm]) echo "${1%[Mm]}" ;; *) echo "" ;; esac; }
_jd_cap_ok() {
  _m=$(_jd_mb "$(_jd_eff SystemMaxUse)"); _k=$(_jd_mb "$(_jd_eff SystemKeepFree)")
  [ -n "$_m" ] && [ "$_m" -le 64 ] && [ -n "$_k" ] && [ "$_k" -ge 64 ]
}
_jd_usage_ok() { # journalctl's own disk usage (MB, rounded up) within the cap plus one file of slack
  _u=$(journalctl --disk-usage 2>/dev/null | sed -n 's/.* \([0-9.]*\)\([MG]\) in the file system.*/\1 \2/p')
  [ -n "$_u" ] || return 1
  awk -v u="$_u" 'BEGIN{split(u,a," "); mb=(a[2]=="G")?a[1]*1024:a[1]; exit !(mb<=72)}'
}
_jd_on_data() { # the journal file journald writes lives on the same device as /mnt/data
  f=$(ls -1 /var/log/journal/*/system.journal 2>/dev/null | head -1)
  [ -n "$f" ] && [ "$(stat -c %d "$f")" = "$(stat -c %d /mnt/data)" ] && [ "$(stat -c %d /var/log/journal)" = "$(stat -c %d /mnt/data)" ]
}
_jd_persistent() { _jd_open '(/var/log/journal|/mnt/data/logs)/.*\.journal' && ! _jd_open '/run/log/journal/.*\.journal'; }

run_test "JD-01" "Journal is persistent (journald writes under /var/log/journal, not /run/log/journal)" \
  "_jd_persistent"

run_test "JD-05" "Journal location is the data partition (same device as /mnt/data)" \
  "_jd_on_data"

run_test "JD-06" "Journal size cap is effective (SystemMaxUse<=64M, SystemKeepFree>=64M, disk usage within the cap)" \
  "_jd_cap_ok && _jd_usage_ok"

run_test_show "JD-06i" "journald's own report of its max use" \
  "journalctl -u systemd-journald -b 0 --no-pager -q 2>/dev/null | grep -E 'System Journal.*max' | tail -1; journalctl --disk-usage"

# JD-07: a previous boot is in the journal. With one boot only there is nothing to
# find: on a persistent journal that is the first boot after a flash (SKIP, run
# again after the next reboot); on a volatile one it is the defect (FAIL).
_jd_boots=$(journalctl --list-boots 2>/dev/null | grep -c '^ *-\{0,1\}[0-9]')   # rows only: the header line is not a boot
if [ "$_jd_boots" -ge 2 ]; then
  run_test "JD-07" "Previous boot is in the journal (journalctl -b -1 has entries)" \
    "journalctl -b -1 --no-pager -q 2>/dev/null | head -1 | grep -q ."
elif _jd_persistent; then
  skip_test "JD-07" "Previous boot is in the journal" "only one boot recorded: first boot after flash, rerun after the next reboot"
else
  run_test "JD-07" "Previous boot is in the journal (journalctl -b -1 has entries)" "false"
fi

run_test "JD-08" "ga-journal-persist-check ran this boot and did not warn (journal is not a RAM fallback)" \
  "systemctl is-enabled ga-journal-persist-check.service && [ \"\$(systemctl show -p Result --value ga-journal-persist-check.service)\" = success ] && ! journalctl -u ga-journal-persist-check -b 0 -p warning --no-pager -q 2>/dev/null | grep -q ."

run_test "JD-02" "Journal dump unit enabled" \
  "systemctl is-enabled ga-journal-dump-shutdown.service && systemctl is-active ga-journal-dump-shutdown.service"

run_test "JD-03" "Manual dump is written, readable and under 2 MiB" \
  "/usr/libexec/ga-journal-dump jd-test >/dev/null 2>&1; f=\$(ls -1 /mnt/data/journal-dump/dump-*-jd-test.log.gz | tail -1); [ -n \"\$f\" ] && [ \$(zcat \"\$f\" | wc -c) -gt 0 ] && [ \$(zcat \"\$f\" | wc -c) -le 2097152 ]; rc=\$?; rm -f /mnt/data/journal-dump/dump-*-jd-test.log.gz; exit \$rc"

run_test "JD-04" "At most 5 dumps kept" \
  "[ \$(ls -1 /mnt/data/journal-dump/dump-*.log.gz 2>/dev/null | wc -l) -le 5 ]"

_boot_id=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d - | head -c 8)
if ls /mnt/data/journal-dump/dump-*.log.gz 2>/dev/null | grep -qv -- "-${_boot_id}-"; then
  run_test "CRASH-06" "Previous boot evidence readable (dump from an earlier boot)" \
    "f=\$(ls -1 /mnt/data/journal-dump/dump-*.log.gz | grep -v -- '-${_boot_id}-' | tail -1); zcat \"\$f\" | head -1 | grep -q ."
else
  skip_test "CRASH-06" "Previous boot evidence readable (no dump from an earlier boot yet: first boot after flash, or no clean shutdown since)"
fi

run_test "CRASH-08" "Crash log under 100KB limit" \
  "[ ! -f /mnt/data/crash_history.log ] || [ \$(stat -c%s /mnt/data/crash_history.log 2>/dev/null || echo 0) -lt 102400 ]"

run_test "CRASH-09" "Boot-check runs before crash-marker" \
  "systemctl show -p After ga-crash-marker.service 2>/dev/null | grep -q ga-boot-check"

run_test_show "CRASH-RES" "Boot check result this boot" \
  "journalctl -u ga-boot-check -b 0 --no-pager -q 2>/dev/null | tail -1"

skip_test "CRASH-03" "Clean shutdown removes marker" "requires reboot"
skip_test "CRASH-04" "Kernel panic detection" "host-side: run with crash_panic suite"
skip_test "CRASH-05" "Power loss detection" "requires physical action"

suite_end
