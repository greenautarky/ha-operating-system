#!/bin/sh
# Self-test for lib/app_ready.sh and its wiring in run_all.sh. Host-side, no device.
#   sh tests/ga_tests/lib/app_ready_selftest.sh
# Drives the LIVE functions through the GA_APP_* seams with scripted answers:
#   must PASS  apps that start answering after a delay (the shape this fixes)
#   must FAIL  an app that never answers within the bound; a bound that is honoured
#   must PASS  nothing to wait for (no containers) - and must not block
#   must FAIL  a `docker ps` / `docker exec` that hangs (fake docker on PATH)
# plus the wiring: run_all.sh sources the helper, calls it before the suites and,
# on failure, runs them anyway and counts one failure. Red proof: the helper's wait loop removed makes cases 1 and 2 fail.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
[ -f "$HERE/app_ready.sh" ] || { echo "FAIL: $HERE/app_ready.sh not found"; exit 1; }
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
. "$HERE/app_ready.sh"
n=0; bad=0
check() { n=$((n+1)); if [ "$2" = "$3" ]; then echo "  PASS  $1"; else echo "  FAIL  $1 (got [$3] want [$2])"; bad=$((bad+1)); fi; }

PS_ALL="printf 'homeassistant\napp_abc_ga_influxdbv1\napp_abc_ga_manager\n'"
# counter-file backed command: answers 000 for the first N calls, then the real code
slow() { # <name> <fails> <code>
  echo 0 > "$WORK/$1"
  echo "c=\$(cat $WORK/$1); echo \$((c+1)) > $WORK/$1; if [ \$c -lt $2 ]; then echo 000; else echo $3; fi"
}
export GA_PREFLIGHT_INTERVAL=1 GA_PREFLIGHT_TIMEOUT=10
export GA_APP_PS_CMD="$PS_ALL"

# 1. container Up but apps answer only after a delay -> wait, then pass
GA_APP_CORE_CMD=$(slow core1 2 401); GA_APP_INFLUX_CMD=$(slow inf1 1 204); export GA_APP_CORE_CMD GA_APP_INFLUX_CMD
out=$(ga_wait_apps_ready); rc=$?
check "late-starting apps: rc 0" 0 "$rc"
check "late-starting apps: core was polled until it answered" 3 "$(cat $WORK/core1)"
check "late-starting apps: said which apps" 1 "$(echo "$out" | grep -c 'answering \[core influx\]')"

# 2. one app never answers -> bounded, rc 1, names it
GA_PREFLIGHT_TIMEOUT=3
GA_APP_CORE_CMD="echo 401"; GA_APP_INFLUX_CMD="echo 000"; export GA_APP_CORE_CMD GA_APP_INFLUX_CMD
t0=$(date +%s); out=$(ga_wait_apps_ready); rc=$?; el=$(( $(date +%s) - t0 ))
check "dead influx: rc 1" 1 "$rc"
check "dead influx: names influx only" 1 "$(echo "$out" | grep -c 'not answering after 3 s: influx$')"
[ "$el" -le 8 ] && b=bounded || b="unbounded(${el}s)"; check "dead influx: bounded by the timeout" bounded "$b"

# 3. a 5xx from Core is not an answer
GA_APP_CORE_CMD="echo 503"; GA_APP_INFLUX_CMD="echo 204"; export GA_APP_CORE_CMD GA_APP_INFLUX_CMD
out=$(ga_wait_apps_ready); rc=$?
check "Core 503 is not an answer: rc 1" 1 "$rc"

# 4. only present containers are waited for
GA_APP_PS_CMD="printf 'homeassistant\n'"; GA_APP_CORE_CMD="echo 401"; GA_APP_INFLUX_CMD="echo 000"; export GA_APP_PS_CMD GA_APP_CORE_CMD GA_APP_INFLUX_CMD
out=$(ga_wait_apps_ready); rc=$?
check "no influx container: not waited for, rc 0" 0 "$rc"
GA_APP_PS_CMD="printf 'something_else\n'"; export GA_APP_PS_CMD
out=$(ga_wait_apps_ready); rc=$?
check "no relevant container: rc 0 and says so" "0 1" "$rc $(echo "$out" | grep -c 'nothing to wait for')"

# 4b. BOSv1.5.x names the containers addon_*
GA_APP_PS_CMD="printf 'homeassistant\naddon_abc_ga_influxdbv1\n'"; GA_APP_CORE_CMD="echo 401"; export GA_APP_PS_CMD GA_APP_CORE_CMD
GA_PREFLIGHT_TIMEOUT=1
out=$(ga_wait_apps_ready); rc=$?
check "BOSv1.5.x name: a dead influx is still seen" "1 1" "$rc $(echo "$out" | grep -c 'not answering after 1 s: influx$')"

# 4c. the real `docker` calls, against a fake docker that can hang
mkdir -p "$WORK/bin"
cat > "$WORK/bin/docker" <<'EOS'
#!/bin/sh
case "$1" in
  ps)   [ "${FAKE_HANG:-}" = ps ] && exec sleep 20; printf 'app_abc_ga_influxdbv1\n' ;;
  exec) [ "${FAKE_HANG:-}" = exec ] && exec sleep 20; echo 204 ;;
esac
EOS
chmod +x "$WORK/bin/docker"
unset GA_APP_PS_CMD GA_APP_CORE_CMD GA_APP_INFLUX_CMD
hung() { # <ps|exec|none> -> output, rc and seconds in $out $rc $el
  t0=$(date +%s)
  out=$(FAKE_HANG=$1 GA_APP_CMD_TIMEOUT=1 GA_PREFLIGHT_TIMEOUT=2 PATH="$WORK/bin:$PATH" sh -c '. "$0"; ga_wait_apps_ready' "$HERE/app_ready.sh"); rc=$?
  el=$(( $(date +%s) - t0 ))
  [ "$el" -le 12 ] && b=bounded || b="unbounded(${el}s)"
}
hung none
check "fake docker, nothing hangs: rc 0" 0 "$rc"
hung exec
check "hanging docker exec: cut off, rc 1, bounded" "1 bounded" "$rc $b"
hung ps
check "hanging docker ps: rc 1, bounded, not 'nothing to wait for'" "1 bounded 1" "$rc $b $(echo "$out" | grep -c 'FAILED - docker ps did not answer')"
check "hanging docker ps: one progress line" 1 "$(echo "$out" | grep -c 'waiting up to 2 s for docker ps')"
export GA_PREFLIGHT_TIMEOUT=10

# 4d. one progress line while waiting, however many polls
GA_APP_PS_CMD="$PS_ALL"; GA_APP_CORE_CMD=$(slow core2 3 401); GA_APP_INFLUX_CMD="echo 204"; export GA_APP_PS_CMD GA_APP_CORE_CMD GA_APP_INFLUX_CMD
out=$(ga_wait_apps_ready)
check "waiting is announced exactly once" 1 "$(echo "$out" | grep -c 'preflight: waiting up to 10 s for: core$')"

# 5. wiring in the runner
RUN="$HERE/../run_all.sh"
check "run_all.sh sources lib/app_ready.sh only when present" 1 "$(grep -c '^\[ -f "\$SCRIPT_DIR/lib/app_ready.sh" \] && \. ' "$RUN")"
check "run_all.sh calls ga_wait_apps_ready" 1 "$(grep -c 'ga_wait_apps_ready' "$RUN" | sed 's/^[2-9]/1/')"
a=$(grep -n 'ga_wait_apps_ready' "$RUN" | head -1 | cut -d: -f1); b=$(grep -n '^for suite in \$SUITES' "$RUN" | head -1 | cut -d: -f1)
[ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] && o=before || o=wrong
check "preflight runs before the suites" before "$o"

# 6. the LIVE run_all.sh, in a temp tree with one fixture suite: a dead app
# runs the suite anyway and counts one failure; the opt-out does not wait; without
# the lib (serial runner) it says so and still runs it, instead of ending the shell.
TREE="$WORK/tree"; mkdir -p "$TREE/lib" "$TREE/fake"
cp "$RUN" "$TREE/"; cp "$HERE/app_ready.sh" "$HERE/test_helpers.sh" "$HERE/ha_port.sh" "$TREE/lib/"
cat > "$TREE/fake/test.sh" <<'EOS'
echo SUITE-RAN
echo '{"suite":"fake","pass":1,"fail":0,"skip":0}'
EOS
export GA_PREFLIGHT_TIMEOUT=1 GA_APP_PS_CMD="$PS_ALL" GA_APP_CORE_CMD="echo 000" GA_APP_INFLUX_CMD="echo 204"
out=$(sh "$TREE/run_all.sh" fake 2>&1); rc=$?
check "dead Core: the suite runs, exit 1" "1 1" "$rc $(echo "$out" | grep -c '^SUITE-RAN')"
check "dead Core: PREFLIGHT row and one failure in the total" "1 1" \
  "$(echo "$out" | grep -cE '^  PREFLIGHT +0 +1 +0 +FAIL') $(echo "$out" | grep -c 'Result: 1 FAILURES (2 tests)')"
printf '%s\n' 'echo "{\"suite\":\"none\",\"pass\":0,\"fail\":0,\"skip\":1}"' > "$TREE/fake/empty.sh"
mkdir -p "$TREE/empty"; mv "$TREE/fake/empty.sh" "$TREE/empty/test.sh"
out=$(sh "$TREE/run_all.sh" empty 2>&1); rc=$?
check "dead Core and no test executed: still says NO TESTS RAN" "1 1" "$([ "$rc" -ne 0 ] && echo 1) $(echo "$out" | grep -c 'NO TESTS RAN')"
out=$(GA_PREFLIGHT=0 sh "$TREE/run_all.sh" fake 2>&1); rc=$?
check "GA_PREFLIGHT=0: the suite runs" "0 1" "$rc $(echo "$out" | grep -c '^SUITE-RAN')"
rm "$TREE/lib/app_ready.sh"
out=$(sh "$TREE/run_all.sh" fake 2>&1); rc=$?
check "lib not shipped: warns and runs the suite" "0 1 1" "$rc $(echo "$out" | grep -c '^SUITE-RAN') $(echo "$out" | grep -c 'apps are NOT waited for')"

[ "$n" -ge 23 ] || { echo "FAIL: only $n checks ran"; exit 1; }
echo "$((n-bad))/$n passed"
[ "$bad" -eq 0 ]
