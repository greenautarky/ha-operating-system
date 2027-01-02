#!/usr/bin/env bash
# =============================================================================
# selftest.sh — a red device run must make the runner exit non-zero.
# =============================================================================
# tests/run_device_tests.sh ran the suites with
#     ssh … "sh /tmp/ga_tests/run_all.sh …" || true
# so the runner exited 0 whatever the device said. Measured on a canary pass:
# 3 failures, RC=0. Every caller that reads the exit code (a CI step, a bake
# gate, `tests/test-all.sh`, a person's `&& echo OK`) saw green.
#
# Two layers, both driven LIVE (no copy of either script):
#   DRX-01..06  the REAL runner, with a stub `ssh` on PATH whose remote
#               run_all.sh exits a chosen code. Nothing in the runner is mocked.
#   DRX-07..09  the REAL run_all.sh, on fixture suites in a temp tree. Its exit
#               code is a SUM of failures and a process status is 8 bits:
#               256 failures exited 0.
#
# must-fail (runner/run_all must go non-zero): remote 1, remote 3 (code kept),
# remote 2 (zero tests ran), 255 (ssh lost mid-run), 256 failures in one suite,
# 200+56 failures across two. must-pass: remote 0 -> runner 0; all-green
# fixture suites -> run_all 0. Cleanup and lock release must still happen on a
# red run — exiting early would strand the suites and the lock on the device.
#
# Needs bash + sh. No device. Exits 1 on any failure, 2 if fewer checks ran
# than expected.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
RUNNER="$ROOT/tests/run_device_tests.sh"
RUN_ALL="$ROOT/tests/ga_tests/run_all.sh"

RED=$'\033[0;31m'; GRN=$'\033[0;32m'; NC=$'\033[0m'
fails=0; ran=0
check() {   # check <id> <description> <condition…>
  local id="$1" desc="$2"; shift 2
  ran=$((ran + 1))
  if "$@"; then printf '  %sok%s    %s  %s\n' "$GRN" "$NC" "$id" "$desc"
  else printf '  %sFAIL%s  %s  %s\n' "$RED" "$NC" "$id" "$desc"; fails=$((fails + 1)); fi
}

for f in "$RUNNER" "$RUN_ALL"; do
  [[ -f "$f" ]] || { echo "FATAL: $f missing — refusing to report a result"; exit 2; }
done

W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/dev"

# The target is 198.51.100.9 — RFC 5737 TEST-NET-2, documentation only. This
# repository is public; a fixture address must be obviously nowhere.
#
# stub ssh — the last argument is the remote command, as the runner always
# calls it. run_all.sh exits $FAKE_RUN_RC; file operations are EVALUATED with
# the device's /mnt/data and /run remapped into $FAKE_DEV, so the real lock, the
# real directory preparation, the real unpacking and the real cleanup run against
# real directories. FAKE_TAR_FAIL=1 = the copy breaks off; FAKE_INTERRUPT=1 = the
# run is cut off while run_all.sh keeps running on the device; FAKE_CLEANUP_LOST=1 =
# the cleanup call gets no answer.
# `mountpoint` answers for the fake device: FAKE_NO_DATA=1 = /mnt/data missing.
cat > "$W/bin/ssh" <<'STUB'
#!/bin/sh
last=""
for a in "$@"; do last="$a"; done
printf '%s\n' "$last" >> "$SSH_LOG"
case "$last" in
  *os-release*)  printf 'NAME="GA OS"\nVARIANT="iHost"\nGA_BUILD=1\n'; exit 0 ;;
  *run_all.sh*)  # what the directory looked like WHILE the suites ran
                 d=$(printf '%s' "$last" | sed "s#^.* sh \(/[^ ]*\)/run_all.sh.*#\1#; s#/mnt/data#$FAKE_DEV/mnt/data#")
                 [ -f "$d/.ga-test-run" ] && stat -c %a "$d" > "$FAKE_DEV/mode_during_run"
                 if [ "${FAKE_INTERRUPT:-0}" = 1 ]; then
                   echo 'sleep 60' > "$d/run_all.sh"
                   sh "$d/run_all.sh" </dev/null >/dev/null 2>&1 &
                   echo $! > "$FAKE_DEV/orphan.pid"; sleep 1; exit 130
                 fi
                 echo "RAN_SUITES rc=$FAKE_RUN_RC"; exit "$FAKE_RUN_RC" ;;
  *"tar xf"*)    [ "${FAKE_TAR_FAIL:-0}" = 1 ] && { cat >/dev/null; exit 1; } ;;   # else: unpacked for real, below
  *-xf*)         cat >/dev/null; exit 0 ;;                # the handover runner's tar
  *'&& rm -rf $d; fi')  [ "${FAKE_CLEANUP_LOST:-0}" = 1 ] && exit 255 ;;   # the link drops before the cleanup
  *uplink_handover_device/test.sh*) exit 0 ;;             # never run the device test here
  *"docker ps"*) exit 0 ;;
esac
mountpoint() { [ "${FAKE_NO_DATA:-0}" != 1 ]; }
eval "$(printf '%s' "$last" | sed "s#/tmp/ga_tests[.]lock#$FAKE_DEV/tmp/ga_tests.lock#g; s#/mnt/data#$FAKE_DEV/mnt/data#g; s#/run/ga_tests#$FAKE_DEV/run/ga_tests#g")"
STUB
chmod +x "$W/bin/ssh"

D="$W/dev/mnt/data/tmp/ga_tests_run"   # the default working directory on the fake device
LOCK="$W/dev/run/ga_tests.lock"
fresh_dev() { rm -rf "${W:?}/dev"; mkdir -p "$W/dev/mnt/data" "$W/dev/run" "$W/dev/tmp"; }
runner() {   # runner <remote-rc> -> $RC, $OUT, $LOG   (KEEP_DEV=1: keep the device)
  LOG="$W/ssh.$1.log"; : > "$LOG"
  [[ "${KEEP_DEV:-0}" == 1 ]] || fresh_dev
  OUT=$(FAKE_RUN_RC="$1" SSH_LOG="$LOG" FAKE_DEV="$W/dev" PATH="$W/bin:$PATH" \
        GA_TEST_RUN_OWNER="selftest@host" \
        bash "$RUNNER" --ssh root@198.51.100.9 --no-preflight 2>&1) && RC=0 || RC=$?
}
cleanup_after_run() {   # the directory existed while the suites ran and is gone now
  [[ -f "$W/dev/mode_during_run" && ! -e "$D" ]]
}

echo "=== runner: MUST-FAIL (a red device run is a red runner) ==="
runner 1
check DRX-01a "remote run_all.sh exits 1 -> runner exits non-zero" [ "$RC" -ne 0 ]
check DRX-01b "…and the suites really ran (not an early refusal)" grep -q run_all.sh "$LOG"
check DRX-01c "…the suites are still cleaned off the device after the red run" cleanup_after_run
check DRX-01d "…and the run lock is still released" [ ! -d "$LOCK" ]
check DRX-01e "…and the output says the run FAILED, with the code" \
  grep -q "run_all.sh exited 1" <<<"$OUT"
runner 3
check DRX-02 "remote exits 3 (three failures) -> runner exits 3, code kept" [ "$RC" -eq 3 ]
runner 2
check DRX-03 "remote exits 2 (zero tests ran) -> runner non-zero" [ "$RC" -ne 0 ]
runner 255
check DRX-04 "ssh lost mid-run (255) -> runner non-zero, never a pass" [ "$RC" -ne 0 ]

echo "=== runner: MUST-PASS (a green run stays green) ==="
runner 0
check DRX-05a "remote run_all.sh exits 0 -> runner exits 0" [ "$RC" -eq 0 ]
check DRX-05b "…and cleaned up" cleanup_after_run
check DRX-06 "…and released its lock" [ ! -d "$LOCK" ]

echo "=== runner: the working directory on the device ==="
runner 0
check DRX-10 "the directory is closed to others (0700) while the suites run" \
  grep -qx 700 "$W/dev/mode_during_run"
check DRX-11 "no command sent to the device names /tmp, except the transition lock" \
  bash -c '! sed "s#/tmp/ga_tests[.]lock##g" "$1" | grep -E "(^|[ =\x27])/tmp(/|\b)"' _ "$LOG"
check DRX-12 "nor do the other host runners that stage suites on a device" \
  bash -c '! grep -nE "^[^#]*(:/tmp/|(rm -rf|mkdir -p|tar -C|sh) /tmp/)" "$@"' _ \
  "$ROOT/tests/run_ota_test.sh" "$ROOT/tests/ga_tests/uplink_handover/run.sh"

# an EMPTY directory that no run made is foreign too
fresh_dev; mkdir -p "$D"
KEEP_DEV=1 runner 0
check DRX-20 "an empty directory without marker -> refused, and still there" \
  bash -c '[ "$1" -ne 0 ] && [ -d "$2" ] && ! grep -q run_all.sh "$3"' _ "$RC" "$D" "$LOG"

# a symlink is refused even when what it points to carries a marker
fresh_dev; mkdir -p "$W/dev/mnt/data/tmp" "$W/dev/mnt/data/other"
echo "old:1:1" > "$W/dev/mnt/data/other/.ga-test-run"; ln -s "$W/dev/mnt/data/other" "$D"
KEEP_DEV=1 runner 0
check DRX-21 "a symlink -> refused, link and target untouched, no suite ran" \
  bash -c '[ "$1" -ne 0 ] && [ -L "$2" ] && [ -f "$3/.ga-test-run" ] && ! grep -q run_all.sh "$4"' \
  _ "$RC" "$D" "$W/dev/mnt/data/other" "$LOG"

# the copy breaks off: only the exit trap is left to clean up
FAKE_TAR_FAIL=1 runner 0
check DRX-22a "a failing copy -> runner non-zero and no suite ran" \
  bash -c '[ "$1" -ne 0 ] && grep -q "tar xf" "$2" && ! grep -q "run_all.sh" "$2"' _ "$RC" "$LOG"
check DRX-22b "…the half-made directory and the locks are gone" \
  bash -c '[ ! -e "$1" ] && [ ! -e "$2" ] && [ ! -e "$3" ]' _ "$D" "$LOCK" "$W/dev/tmp/ga_tests.lock"

# the run is cut off while the suites go on running on the device
FAKE_INTERRUPT=1 runner 0
check DRX-23a "suites not finished -> their directory is not deleted" \
  bash -c '[ "$1" -ne 0 ] && [ -f "$2/run_all.sh" ]' _ "$RC" "$D"
check DRX-23b "…the locks stay, and the output says why" \
  bash -c '[ -d "$1" ] && [ -d "$2" ] && grep -q "have not finished on the device" <<<"$3"' \
  _ "$LOCK" "$W/dev/tmp/ga_tests.lock" "$OUT"

# the next run gets past the lock (forced, stale, or a runner without one): the suites keep their files
rm -rf "$LOCK" "$W/dev/tmp/ga_tests.lock"
KEEP_DEV=1 runner 0
check DRX-26 "a new run finds suites executing from the directory -> refused, nothing deleted" \
  bash -c '[ "$1" -ne 0 ] && grep -q "are executing from" <<<"$2" && grep -qx "sleep 60" "$3/run_all.sh" && ! grep -q "tar xf" "$4"' \
  _ "$RC" "$OUT" "$D" "$LOG"
kill_orphan() { [[ -s "$W/dev/orphan.pid" ]] && kill "$(cat "$W/dev/orphan.pid")" 2>/dev/null; }
kill_orphan

# …and the cleanup call gets no answer: whether the suites have ended is unknown
FAKE_INTERRUPT=1 FAKE_CLEANUP_LOST=1 runner 0
check DRX-27 "no answer to the cleanup -> the locks stay, and the output says why" \
  bash -c '[ "$1" -ne 0 ] && [ -d "$2" ] && [ -d "$3" ] && grep -q "no answer from the device" <<<"$4"' \
  _ "$RC" "$LOCK" "$W/dev/tmp/ga_tests.lock" "$OUT"
kill_orphan

# the detached handover run stages the same way (its own directory)
fresh_dev; : > "$W/ssh.handover.log"
HRC=0; SSH_LOG="$W/ssh.handover.log" FAKE_DEV="$W/dev" FAKE_RUN_RC=0 PATH="$W/bin:$PATH" GA_HANDOVER_RUN=1 \
  sh "$ROOT/tests/ga_tests/uplink_handover/run.sh" run root@198.51.100.9 >/dev/null 2>&1 || HRC=$?
check DRX-19 "the handover runner stages below /mnt/data and runs from there" \
  bash -c '[ "$1" -eq 0 ] && [ -f "$2/.ga-test-run" ] && grep -q "sh /mnt/data/tmp/ga_tests_handover/ga_tests/uplink_handover_device/test.sh" "$3"' \
  _ "$HRC" "$W/dev/mnt/data/tmp/ga_tests_handover" "$W/ssh.handover.log"

# …and it refuses a directory it did not make, before copying anything into it
H="$W/dev/mnt/data/tmp/ga_tests_handover"
fresh_dev; mkdir -p "$H"; echo keep > "$H/precious"; : > "$W/ssh.handover.log"
HRC=0; SSH_LOG="$W/ssh.handover.log" FAKE_DEV="$W/dev" FAKE_RUN_RC=0 PATH="$W/bin:$PATH" GA_HANDOVER_RUN=1 \
  sh "$ROOT/tests/ga_tests/uplink_handover/run.sh" run root@198.51.100.9 >/dev/null 2>&1 || HRC=$?
check DRX-25 "handover runner, foreign directory -> refused, nothing copied, nothing run" \
  bash -c '[ "$1" -ne 0 ] && [ -f "$2/precious" ] && ! grep -qE "xf -|uplink_handover_device/test.sh" "$3"' \
  _ "$HRC" "$H" "$W/ssh.handover.log"

# the OTA runner too: it stops before the install phase
O="$W/dev/mnt/data/tmp/ga_tests_ota"
fresh_dev; mkdir -p "$O"; echo keep > "$O/precious"; : > "$W/ssh.ota.log"; : > "$W/bundle.raucb"; : > "$W/key"
printf '#!/bin/sh\nexit 0\n' > "$W/bin/scp"; chmod +x "$W/bin/scp"
ORC=0; OOUT=$(SSH_LOG="$W/ssh.ota.log" FAKE_DEV="$W/dev" FAKE_RUN_RC=0 PATH="$W/bin:$PATH" SSH_KEY="$W/key" \
  bash "$ROOT/tests/run_ota_test.sh" --device-ip 198.51.100.9 --raucb "$W/bundle.raucb" --timeout 1 2>&1) || ORC=$?
check DRX-28 "OTA runner, foreign directory -> refused, nothing copied, no install" \
  bash -c '[ "$1" -eq 4 ] && [ -f "$2/precious" ] && grep -q "was not created by a test run" <<<"$4" && ! grep -qE "tar xf|ota_update/test.sh" "$3"' \
  _ "$ORC" "$O" "$W/ssh.ota.log" "$OOUT"

# a leftover of a run that was killed carries the marker and is replaced
fresh_dev; mkdir -p "$D"; echo "old:1:1" > "$D/.ga-test-run"; echo stale > "$D/stale.sh"
KEEP_DEV=1 runner 0
check DRX-13 "a marked leftover of a dead run is replaced, then cleaned up" \
  bash -c '[ "$1" -eq 0 ] && [ ! -e "$2" ]' _ "$RC" "$D"

# a directory this runner did not make is not its to delete
fresh_dev; mkdir -p "$D"; echo keep > "$D/precious"
KEEP_DEV=1 runner 0
check DRX-14a "a foreign directory (no marker) -> runner non-zero, says why" \
  bash -c '[ "$1" -ne 0 ] && grep -q "was not created by a test run" <<<"$2"' _ "$RC" "$OUT"
check DRX-14b "…its content is untouched and no suite ran" \
  bash -c '[ -f "$1/precious" ] && ! grep -q run_all.sh "$2"' _ "$D" "$LOG"
check DRX-14c "…and the run lock is released" [ ! -d "$LOCK" ]

FAKE_NO_DATA=1 runner 0
check DRX-15a "no /mnt/data on the device -> runner non-zero, says so" \
  bash -c '[ "$1" -ne 0 ] && grep -q "/mnt/data is not mounted" <<<"$2"' _ "$RC" "$OUT"
check DRX-15b "…nothing created, no fallback, no suite run" \
  bash -c '[ ! -e "$1" ] && ! grep -qE "tar xf|run_all.sh" "$2"' _ "$D" "$LOG"

GA_TEST_REMOTE_DIR=/mnt/data/other/suites runner 0
check DRX-16 "GA_TEST_REMOTE_DIR moves the directory" \
  grep -q "sh /mnt/data/other/suites/run_all.sh" "$LOG"
for bad in / /mnt relative/dir '/mnt/data/a b' '/mnt/data/../x' '/mnt/data/x;reboot'; do
  GA_TEST_REMOTE_DIR="$bad" runner 0
  check DRX-17 "GA_TEST_REMOTE_DIR='$bad' is refused before any device command" \
    bash -c '[ "$1" -ne 0 ] && [ ! -s "$2" ]' _ "$RC" "$LOG"
done

# the cleanup removes only the directory of THIS run
. "$ROOT/tests/lib/remote_dir.sh"
fresh_dev; mkdir -p "$D"; echo "someone:else:1" > "$D/.ga-test-run"
sh -c "$(ga_remote_cleanup_cmd "$D" "me:1:1")" || true
check DRX-18 "cleanup leaves a directory marked by another run" [ -f "$D/.ga-test-run" ]

# as sshd runs it (the whole command is one shell's argument): the "is something
# not finished here" test must not see the cleanup itself
fresh_dev; mkdir -p "$D"; echo "me:1:1" > "$D/.ga-test-run"
sh -c "$(ga_remote_cleanup_cmd "$D" "me:1:1")" >/dev/null || true
check DRX-24 "cleanup removes its own idle directory" [ ! -e "$D" ]

# --- run_all.sh: the exit code is 8 bits, the failure count is not -----------
T="$W/tree"
mkdir -p "$T/lib"
cp "$RUN_ALL" "$T/run_all.sh"
cp "$ROOT/tests/ga_tests/lib/"*.sh "$T/lib/"
suite() {   # suite <name> <pass> <fail> — exits with its fail count, as suites do
  mkdir -p "$T/$1"
  printf '#!/bin/sh\necho "{\\"suite\\":\\"%s\\",\\"pass\\":%s,\\"fail\\":%s,\\"skip\\":0}"\nexit %s\n' \
    "$1" "$2" "$3" "$3" > "$T/$1/test.sh"
}
suite fx_green 5 0
suite fx_256 1 256
suite fx_200 1 200
suite fx_56 1 56
run_all() { GA_HA_PORT=80 sh "$T/run_all.sh" "$@" >"$W/run_all.out" 2>&1 && RA=0 || RA=$?; }

echo "=== run_all.sh: MUST-FAIL ==="
run_all fx_256
check DRX-07 "one suite with 256 failures (its own exit wrapped to 0) -> non-zero" [ "$RA" -ne 0 ]
run_all fx_200 fx_56
check DRX-08 "200 + 56 failures across two suites (sum 256) -> non-zero" [ "$RA" -ne 0 ]
echo "=== run_all.sh: MUST-PASS ==="
run_all fx_green
check DRX-09 "all fixture suites green -> exit 0" [ "$RA" -eq 0 ]

echo ""
echo "$ran checks, $fails failed"
EXPECTED=43
[[ "$ran" -ge "$EXPECTED" ]] || { echo "FATAL: only $ran of $EXPECTED checks ran"; exit 2; }
[[ "$fails" -eq 0 ]] || exit 1
echo "device runner exit selftest: all green"
