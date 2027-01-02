#!/bin/sh
# Self-test for lib/boot_settle.sh and its use by TEL-10 / NET-03 / NET-03b / NET-04
# (Odoo #1222). Host-side, no device. Run from repo root:
#   sh tests/ga_tests/lib/boot_settle_selftest.sh
# Drives the LIVE helper functions through their seams, and reads the LIVE suite
# files (no re-declared copy). Both directions:
#   must RUN   a settled device (uptime >= threshold); a young device that
#              becomes settled while we wait
#   must SKIP  a young device whose wait bound is hit; an unreadable uptime
#   suites     the four tests go through settled_run_test and still carry the
#              pinned 5-min assertions (nothing weakened)
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
pass=0; fail=0
ok()  { echo "  PASS  $1"; pass=$((pass+1)); }
bad() { echo "  FAIL  $1"; fail=$((fail+1)); }

. "$HERE/test_helpers.sh"
. "$HERE/boot_settle.sh"
export GA_SETTLE_SECS=660 GA_SETTLE_INTERVAL=10

# fake run_test / skip_test record what happened
RAN=""; SKIPPED=""; SKIP_WHY=""
run_test()  { RAN="$RAN $1"; }
skip_test() { SKIPPED="$SKIPPED $1"; SKIP_WHY="$3"; }
reset() { RAN=""; SKIPPED=""; SKIP_WHY=""; }

# 1. settled device -> runs, no wait
reset; GA_UPTIME_CMD='echo 3000' GA_SETTLE_WAIT=0 settled_run_test X1 d true
[ "$RAN" = " X1" ] && [ -z "$SKIPPED" ] && ok "settled device runs the test" || bad "settled device: ran='$RAN' skipped='$SKIPPED'"

# 2. young device, bound 0 -> SKIP with a reason that names uptime and the threshold
reset; GA_UPTIME_CMD='echo 120' GA_SETTLE_WAIT=0 settled_run_test X2 d true
case "$SKIP_WHY" in *"120"*"660"*) _w=1 ;; *) _w=0 ;; esac
[ -z "$RAN" ] && [ "$SKIPPED" = " X2" ] && [ "$_w" = 1 ] && ok "young device skips with stated reason" || bad "young device: ran='$RAN' skipped='$SKIPPED' why='$SKIP_WHY'"

# 3. young device that settles while we wait -> runs (uptime advances 10 s per fake sleep)
UPF=$(mktemp); echo 600 > "$UPF"
reset
GA_UPTIME_CMD="cat $UPF" GA_SETTLE_SLEEP_CMD="sh -c 'echo \$((\$(cat $UPF) + 30)) > $UPF' #" GA_SETTLE_WAIT=300 settled_run_test X3 d true
[ "$RAN" = " X3" ] && [ -z "$SKIPPED" ] && ok "young device that settles during the wait runs" || bad "settling device: ran='$RAN' skipped='$SKIPPED' up=$(cat "$UPF")"
rm -f "$UPF"

# 4. unreadable uptime -> fail closed (skip, never run)
reset; GA_UPTIME_CMD='echo' GA_SETTLE_WAIT=0 settled_run_test X4 d true
[ -z "$RAN" ] && [ "$SKIPPED" = " X4" ] && ok "unreadable uptime skips (fail closed)" || bad "unreadable uptime: ran='$RAN' skipped='$SKIPPED'"

# 4b. unreadable uptime returns at once: no sleep, whatever the bound
SL=$(mktemp)
reset; GA_UPTIME_CMD='echo' GA_SETTLE_WAIT=300 GA_SETTLE_SLEEP_CMD="echo slept >> $SL; exit 0 #" settled_run_test X4b d true 2>/dev/null
[ "$SKIPPED" = " X4b" ] && [ ! -s "$SL" ] && ok "unreadable uptime does not wait" || bad "unreadable uptime waited $(wc -l < "$SL") times"
case "$SKIP_WHY" in *unreadable*) ok "…and the reason says unreadable" ;; *) bad "reason: $SKIP_WHY" ;; esac

# 4c. values that are no numbers (or a 0 interval) fall back to the defaults and
# the wait still ends: 720 s bound, 10 s steps = 72 fake sleeps
for v in "abc 10" "720 0" "720 xx" " 00"; do
  : > "$SL"
  out=$(GA_UPTIME_CMD='echo 1' GA_SETTLE_WAIT="${v% *}" GA_SETTLE_INTERVAL="${v#* }" \
        GA_SETTLE_SLEEP_CMD="echo s >> $SL; exit 0 #" \
        timeout 20 sh -c '. "$0"; ga_wait_boot_settled; echo "rc=$?"' "$HERE/boot_settle.sh" 2>&1)
  n=$(wc -l < "$SL" | tr -d ' ')
  case "$out" in *"Illegal number"*) n="error" ;; esac
  case "$out" in *rc=1*) [ "$n" = 72 ] && ok "WAIT/INTERVAL '$v' -> defaults, ends after 72 polls" || bad "WAIT/INTERVAL '$v': $n polls" ;; *) bad "WAIT/INTERVAL '$v' did not end: $n polls" ;; esac
done

# 4d. one progress line for the whole wait, live even though run_all buffers a
# suite's output: it must arrive BEFORE what the suite printed before waiting
T=$(mktemp -d); mkdir -p "$T/lib" "$T/fake"
cp "$HERE/../run_all.sh" "$T/"; cp "$HERE/test_helpers.sh" "$HERE/ha_port.sh" "$HERE/boot_settle.sh" "$T/lib/"
cat > "$T/fake/test.sh" <<'EOS'
. "$(dirname "$0")/../lib/boot_settle.sh"
echo SUITE-START
ga_wait_boot_settled
echo '{"suite":"fake","pass":1,"fail":0,"skip":0}'
EOS
out=$(GA_PREFLIGHT=0 GA_UPTIME_CMD='echo 1' GA_SETTLE_WAIT=30 GA_SETTLE_SLEEP_CMD='true #' sh "$T/run_all.sh" fake 2>&1)
a=$(echo "$out" | grep -n 'waiting up to 30 s for boot to settle' | cut -d: -f1)
b=$(echo "$out" | grep -n '^SUITE-START' | cut -d: -f1)
[ "$(echo "$a" | wc -w)" = 1 ] && [ -n "$b" ] && [ "$a" -lt "$b" ] && ok "one progress line, shown while the suite still runs" || bad "progress line at [$a], suite output at [$b]"
rm -rf "$T" "$SL"

# 5. the wait never hides a real failure: once settled, a broken condition is a
# FAIL (real run_test), also when the device was young at the start; and a
# suite shipped without the lib judges at once.
UPF=$(mktemp); echo 600 > "$UPF"
out=$(. "$HERE/test_helpers.sh"
  GA_UPTIME_CMD="cat $UPF" GA_SETTLE_SLEEP_CMD="echo 900 > $UPF #" GA_SETTLE_WAIT=300 settled_run_test X5 d false)
case "$out" in *FAIL*X5*) ok "broken condition still FAILs after the wait" ;; *) bad "broken condition after wait: $out" ;; esac
rm -f "$UPF"
for s in network telemetry; do
  out=$(. "$HERE/test_helpers.sh"; SCRIPT_DIR=/nonexistent/x; unset -f settled_run_test
    eval "$(sed -n '/^if \[ -f "\$SCRIPT_DIR\/..\/lib\/boot_settle.sh" \]; then$/,/^fi$/p' "$HERE/../$s/test.sh")"
    settled_run_test X6 d false)
  case "$out" in *NOTE*FAIL*X6*) ok "$s without the lib: says so and judges (FAIL stays FAIL)" ;; *) bad "$s without the lib: $out" ;; esac
done

# 6. live suites: the four ids go through settled_run_test ...
for pair in "telemetry/test.sh:TEL-10" "network/test.sh:NET-03" "network/test.sh:NET-03b" "network/test.sh:NET-04"; do
  f="$HERE/../${pair%%:*}"; id="${pair##*:}"
  if grep -q "^settled_run_test \"$id\" " "$f"; then ok "$id uses settled_run_test"; else bad "$id does not use settled_run_test ($f)"; fi
done
# ... and still assert the pinned 5-min window and the same error patterns
grep -A1 '^settled_run_test "TEL-10"' "$HERE/../telemetry/test.sh" | grep -q "since '5 min ago'.*error.\*output.*connection refused" \
  && ok "TEL-10 assertion unchanged" || bad "TEL-10 assertion changed"
grep -A1 '^settled_run_test "NET-03"' "$HERE/../network/test.sh" | grep -q "since '5 min ago'.*no upstream connections.*connection refused" \
  && ok "NET-03 assertion unchanged" || bad "NET-03 assertion changed"
grep -A1 '^settled_run_test "NET-03b"' "$HERE/../network/test.sh" | grep -q "since '5 min ago'.*no upstream|broken connection|HTTP status=\[45\]" \
  && ok "NET-03b assertion unchanged" || bad "NET-03b assertion changed"
grep -A1 '^settled_run_test "NET-04"' "$HERE/../network/test.sh" | grep -q "since '5 min ago'.*failed to flush.*connection refused" \
  && ok "NET-04 assertion unchanged" || bad "NET-04 assertion changed"

echo "boot_settle selftest: $pass passed, $fail failed"
[ "$fail" -eq 0 ] && [ "$pass" -ge 22 ]
