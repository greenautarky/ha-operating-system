#!/usr/bin/env bash
# The boot-totals block of the LIVE device suite tests/ga_tests/boot_timing/test.sh (BOOT-03, BOOT-03b),
# run in busybox ash with a stub exporter and a stub systemctl: when it passes, when it fails, and that
# it skips only while the manager says the boot has not finished.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
SUITE="$ROOT/tests/ga_tests/boot_timing/test.sh"
command -v busybox >/dev/null || { echo "FAIL: busybox (the device shell) not available"; exit 1; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
block="$(sed -n '/^# Boot totals:/,/^run_test "BOOT-04a"/{/BOOT-04a/!p}' "$SUITE")"
grep -q 'BOOT-03b' <<<"$block" || { echo "FAIL: cannot extract the boot-totals block from $SUITE"; exit 1; }
printf '%s\n' "$block" | sed "s|/usr/libexec/ga-boot-timing|$W/ga-boot-timing|g" > "$W/block.sh"
ran=0; fails=0
# case <name> <exporter fields> <manager answer: a number, or "fail"> <wanted verdicts>
t() {
  printf '#!/bin/sh\necho "boot_timing,boot_id=x %s"\n' "$2" > "$W/ga-boot-timing"; chmod +x "$W/ga-boot-timing"
  if [ "$3" = fail ]; then printf '#!/bin/sh\nexit 1\n' > "$W/systemctl"
  else printf '#!/bin/sh\necho "FinishTimestampMonotonic=%s"\n' "$3" > "$W/systemctl"; fi
  chmod +x "$W/systemctl"
  # shellcheck disable=SC2016 # the snippet is data for the inner shell
  got="$(PATH="$W:$PATH" busybox ash -c '
    run_test() { if (eval "$3") >/dev/null 2>&1; then echo "$1=PASS"; else echo "$1=FAIL"; fi; }
    skip_test() { case "$3" in *"boot not finished"*) echo "$1=SKIP" ;; *) echo "$1=SKIP-without-reason" ;; esac; }
    . "$0"' "$W/block.sh" | tr '\n' ' ')"
  ran=$((ran+1))
  if [ "$got" = "$4 " ]; then echo "  ok    $1"; else echo "  FAIL  $1: got '$got', want '$4'"; fails=$((fails+1)); fi
}
full='kernel=2.345,userspace=81.111,total=83.456'
t "finished boot, all three fields"           "$full"         83456789 "BOOT-03=PASS BOOT-03b=PASS"
t "finished boot, totals missing"             "multi_user=5"  83456789 "BOOT-03=FAIL BOOT-03b=FAIL"
t "finished boot, total missing"              "kernel=2.3,userspace=81.1" 83456789 "BOOT-03=PASS BOOT-03b=FAIL"
t "boot not finished: only kernel, skips"     "kernel=2.345"  0        "BOOT-03=PASS BOOT-03b=SKIP"
t "boot not finished, kernel missing too"     "multi_user=5"  0        "BOOT-03=FAIL BOOT-03b=SKIP"
t "manager cannot be asked: no skip"          "multi_user=5"  fail     "BOOT-03=FAIL BOOT-03b=FAIL"
echo "boot_timing_suite selftest: $ran checks, $fails failed"
[ "$ran" -ge 6 ] || { echo "FATAL: only $ran checks ran"; exit 2; }
[ "$fails" = 0 ]
