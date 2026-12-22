#!/usr/bin/env bash
# Red / green proof of run-onboarding-gate.sh, with no device (rules 6, 45, 51).
# The runner's verdict is driven through REAL Playwright against three fixture projects:
#   green   one passing test                  -> onboarding-selftest=PASS
#   red     a broken spec (completed=false)   -> FAIL, rc != 0
#   norestore a passing walk that left no restore-verified.json -> FAIL
#   skipped the opt-in is missing             -> FAIL (a skip is not a pass)
#   splash  walk + verified restore, but the browser stays on the loading splash -> FAIL
#   dashboard the same with a rendered dashboard                                 -> PASS
# plus the refusals (no image sha, no --confirm-device-reset) and the invariant that a selftest
# line can never carry the real evidence key "onboarding=".
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN="$HERE/run-onboarding-gate.sh"
FIX="$HERE/fixtures/onboarding-runner"
SHA=$(printf 'a%.0s' $(seq 64))
[[ -x "$RUN" ]] || { echo "FAIL: $RUN not executable"; exit 1; }
[[ -e "$HERE/node_modules/.bin/playwright" || -d "$HERE/node_modules/@playwright" ]] || { echo "FAIL: no node_modules (npm ci) - refusing to report a pass"; exit 1; }
pass=0; fail=0
ok()  { echo "  PASS  $1"; pass=$((pass+1)); }
bad() { echo "  FAIL  $1"; fail=$((fail+1)); }
T="$(mktemp -d -p "${TMPDIR:-/mnt/data/tmp}" 2>/dev/null || mktemp -d)"; trap 'rm -rf "$T"' EXIT
run() { # run FIXTURE [env...] -> $T/out (stdout), rc
  local f="$1"; shift
  env GA_IMAGE_SHA256="$SHA" GA_ONBOARDING_SELFTEST_DIR="$FIX/$f" "$@" "$RUN" --confirm-device-reset --shots "$T/shots-$f" >"$T/out" 2>"$T/err"
}

run green; rc=$?; line="$(cat "$T/out")"
[[ $rc -eq 0 && "$line" == "onboarding-selftest=PASS "*"passed=1 skipped=0 failed=0"*"sha256=$SHA" ]] && ok "green fixture -> PASS line naming the image sha" || { bad "green: rc=$rc line=$line"; sed 's/^/        /' "$T/err" | tail -5; }
[[ "$line" != onboarding=* ]] && ok "a selftest line never carries the real evidence key" || bad "selftest line starts with onboarding="

run red; rc=$?; line="$(cat "$T/out")"
[[ $rc -ne 0 && "$line" == "onboarding-selftest=FAIL "*"failed=1"* && "$line" != *PASS* ]] && ok "broken spec -> FAIL, rc != 0, no PASS" || bad "red: rc=$rc line=$line"

run skipped; rc=$?; line="$(cat "$T/out")"
[[ $rc -ne 0 && "$line" == "onboarding-selftest=FAIL "*"skipped=1"* ]] && ok "skipped walk -> FAIL (a skip is not a pass)" || bad "skipped: rc=$rc line=$line"

run norestore; rc=$?; line="$(cat "$T/out")"
[[ $rc -ne 0 && "$line" == "onboarding-selftest=FAIL "*"passed=1 skipped=0 failed=0"*"restore=missing"* ]] && ok "passing walk WITHOUT a verified restore -> FAIL" || bad "norestore: rc=$rc line=$line"

run splash; rc=$?; line="$(cat "$T/out")"
[[ $rc -ne 0 && "$line" == "onboarding-selftest=FAIL "*"failed=1"*"restore=verified"* && "$line" != *PASS* ]] && ok "browser stuck on the loading splash -> FAIL" || bad "splash: rc=$rc line=$line"

run dashboard; rc=$?; line="$(cat "$T/out")"
[[ $rc -eq 0 && "$line" == "onboarding-selftest=PASS "*"passed=1 skipped=0 failed=0"*"restore=verified"* ]] && ok "rendered dashboard -> PASS" || { bad "dashboard: rc=$rc line=$line"; tail -5 "$T/err" | sed 's/^/        /'; }

env -u GA_IMAGE_SHA256 GA_ONBOARDING_SELFTEST_DIR="$FIX/green" "$RUN" --confirm-device-reset >/dev/null 2>&1; rc=$?
[[ $rc -eq 64 ]] && ok "no image sha -> refused (64)" || bad "no sha: rc=$rc"
env GA_IMAGE_SHA256="$SHA" GA_ONBOARDING_SELFTEST_DIR="$FIX/green" "$RUN" >/dev/null 2>&1; rc=$?
[[ $rc -eq 64 ]] && ok "no --confirm-device-reset -> refused (64)" || bad "no confirm: rc=$rc"
env -u E2E_SSH_ARGS -u PINRESET_SSH_ARGS -u GA_ONBOARDING_SELFTEST_DIR GA_IMAGE_SHA256="$SHA" "$RUN" --confirm-device-reset >"$T/out" 2>"$T/err"; rc=$?
[[ $rc -ne 0 && $rc -ne 127 ]] && grep -q 'E2E_SSH_ARGS or PINRESET_SSH_ARGS required' "$T/err" && ok "real path without ssh args -> refused for that reason, before touching anything" || bad "real path without ssh args: rc=$rc $(head -c 200 "$T/err")"

echo "onboarding runner selftest: $pass passed, $fail failed"
[[ $fail -eq 0 && $pass -ge 10 ]]
