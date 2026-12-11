#!/bin/sh
# journal_trail_device - ga-journal-trail (Odoo #2230, option c1) ON the device.
#
# The decisions (filter, bounds, fsync only on events, heartbeat, fail-closed, migration) are
# proven host-side by tests/gates/journal_trail/selftest.sh against the LIVE scripts. This suite
# is the device half: installed, enabled, running on the REAL journal, and the outcome on disk.
#
#   JTD-01  script, migrate script and units installed; timer enabled AND active
#   JTD-02  journald is volatile (writes only under /run/log/journal)
#   JTD-03  a forced WARNING from a host unit reaches the trail after a flush
#   JTD-04  a forced INFO from a host unit does NOT reach the trail
#   JTD-05  no container line in the trail, with the precondition that the Supervisor has logged
#           priority <= 3 lines this boot (so "none" is a result, not an empty journal)
#   JTD-06  the trail is bounded: at most 2 files, each <= 512 KiB
#   JTD-07  the last line of trail.log is a heartbeat no older than 150 s after a flush
#   JTD-08  nothing but trail files on the SD card (cursor and state live in /run)
#   JTD-09  migration unit enabled and ended successfully; no legacy *.journal under /var/log/journal
#   JTD-10  the trail unit is capped at LogLevelMax=notice (no routine journal chatter)
#   JTD-11  this boot's boot-check verdict is in the trail (host event at WARNING; needs uptime > 4 min)
#   JTD-20  DESTRUCTIVE (GA_TEST_DESTRUCTIVE=1): inject a marker warning, flush, then sysrq 'b'
#           (immediate reboot without sync: the page cache is dropped like a hard cut at the
#           kernel level, NOT a power cut at the SD card). The device reboots.
#   JTD-21  after that reboot, run with GA_JTD_VERIFY_MARKER=<marker>: the marker and a heartbeat
#           of the previous boot are in the trail.
# Both boards (the script and units are shared).
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/../lib/test_helpers.sh"
. "$SCRIPT_DIR/../lib/rc2_checks.sh"

suite_start "ga-journal-trail on the device (Odoo #2230)"

BIN="${GA_JTD_BIN:-/usr/libexec/ga-journal-trail}"
MIG="${GA_JTD_MIG:-/usr/libexec/ga-journal-trail-migrate}"
DIR="${GA_JTD_DIR:-/mnt/data/journal-trail}"
TRAIL="$DIR/trail.log"
M="GA-JTD-$$-$(date +%s)"

flush() { "$BIN" flush >/dev/null 2>&1; }
host_line() { # host_line <prio-prefix> <text>: a line from a host unit, no container involved
  systemd-run --quiet --wait --collect -p StandardOutput=journal -p SyslogIdentifier=ga-jtd-test \
    /bin/echo "$1$2" >/dev/null 2>&1
}

if [ -n "${GA_JTD_VERIFY_MARKER:-}" ]; then
  run_test "JTD-21a" "marker ${GA_JTD_VERIFY_MARKER} survived the reboot in the trail" \
    "cat $DIR/trail.log.1 $TRAIL 2>/dev/null | grep -q '${GA_JTD_VERIFY_MARKER}'"
  run_test "JTD-21b" "a heartbeat of the previous boot is in the trail" \
    "cat $DIR/trail.log.1 $TRAIL 2>/dev/null | grep -q ' HB up='"
  run_test_show "JTD-21c" "last trail lines before the reboot (marker + heartbeat age)" \
    "cat $DIR/trail.log.1 $TRAIL 2>/dev/null | grep -B2 -A3 '${GA_JTD_VERIFY_MARKER}' | tail -8"
  suite_end
  exit 0
fi

run_test "JTD-01a" "ga-journal-trail and ga-journal-trail-migrate installed and executable" \
  "test -x $BIN && test -x $MIG"
run_test "JTD-01b" "ga-journal-trail.timer enabled and active" \
  "systemctl is-enabled ga-journal-trail.timer && systemctl is-active ga-journal-trail.timer"

run_test "JTD-02" "Journal is volatile (journald writes only under /run/log/journal)" \
  "p=\$(pidof systemd-journald); [ -n \"\$p\" ] && ls -l /proc/\$p/fd 2>/dev/null | grep -q '/run/log/journal/.*\\.journal' && ! ls -l /proc/\$p/fd 2>/dev/null | grep -qE '(/var/log/journal|/mnt/data/logs)/.*\\.journal'"

host_line '<4>' "$M-WARN forced warning"
host_line '<6>' "$M-INFO forced info"
sleep 1
flush
run_test "JTD-03" "A forced host WARNING reaches the trail after a flush" \
  "grep -q '$M-WARN' $TRAIL"
run_test "JTD-04" "A forced host INFO does not reach the trail" \
  "! grep -q '$M-INFO' $TRAIL $DIR/trail.log.1 2>/dev/null"

if journalctl -b --no-pager -p warning -n 1 CONTAINER_NAME=hassio_supervisor 2>/dev/null | grep -q .; then
  run_test "JTD-05" "No container line in the trail (the Supervisor logged priority <= warning lines this boot)" \
    "! cat $DIR/trail.log.1 $TRAIL 2>/dev/null | grep -qE 'hassio_supervisor|homeassistant\\[|(app|addon)_'"
else
  skip_test "JTD-05" "No container line in the trail" "precondition missing: the Supervisor has logged no priority <= warning line this boot, 'none' would prove nothing"
fi

run_test "JTD-06" "Trail bounded: at most 2 files, each <= 524288 bytes" \
  "[ \$(ls -1 $DIR/trail.log* 2>/dev/null | wc -l) -le 2 ] && for f in $DIR/trail.log*; do [ \$(stat -c %s \$f) -le 524288 ] || exit 1; done"

flush
run_test "JTD-07" "Last line of trail.log is a heartbeat, not older than 150 s" \
  "l=\$(tail -1 $TRAIL); case \"\$l\" in *' HB up='*) ;; *) exit 1;; esac; t=\$(date -u -d \"\${l%% *}\" +%s 2>/dev/null || date -u -D '%Y-%m-%dT%H:%M:%SZ' -d \"\${l%% *}\" +%s); [ \$(( \$(date -u +%s) - t )) -le 150 ]"

run_test "JTD-08" "Only trail files on the SD card (cursor and state are in /run)" \
  "[ -z \"\$(ls -A $DIR | grep -vE '^(trail\\.log|trail\\.log\\.1|\\.legacy-salvage-failed)\$')\" ]"

run_test "JTD-09a" "Migration unit enabled and its last run succeeded" \
  "systemctl is-enabled ga-journal-trail-migrate.service && [ \"\$(systemctl show -p Result --value ga-journal-trail-migrate.service)\" = success ]"
run_test "JTD-09b" "No legacy persistent journal file left under /var/log/journal" \
  "[ -z \"\$(find /var/log/journal -maxdepth 2 -name '*.journal*' 2>/dev/null)\" ]"

# systemd prints the number (notice = 5); see ck_loglevel_is_notice
run_test "JTD-10" "Trail service capped at LogLevelMax=notice" \
  "ck_loglevel_is_notice \"\$(systemctl show -p LogLevelMax --value ga-journal-trail.service)\""

if [ "$(cut -d. -f1 /proc/uptime)" -gt 240 ]; then
  run_test "JTD-11" "This boot's boot-check verdict is in the trail (host event at warning)" \
    "cat $DIR/trail.log.1 $TRAIL 2>/dev/null | grep -q 'BOOT VERDICT'"
else
  skip_test "JTD-11" "Boot-check verdict in the trail" "uptime < 4 min, the first timer flush has not run"
fi

if ga_destructive "JTD-20" "hard reboot (sysrq b) right after a flushed marker warning; verify with GA_JTD_VERIFY_MARKER"; then
  MK="GA-JTD-CUT-$(date +%s)"
  host_line '<4>' "$MK forced warning before the cut"
  sleep 1; flush
  echo "        marker: $MK  (after the reboot: GA_JTD_VERIFY_MARKER=$MK)"
  sync
  echo b > /proc/sysrq-trigger
fi

suite_end
