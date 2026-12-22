#!/usr/bin/env bash
# run-onboarding-gate.sh - release gate step "customer onboarding walked through the browser"
# (REQUIRED). Runs tests/onboarding-walk.spec.ts on the bench device and prints ONE evidence line
# for the release evidence file:
#
#   onboarding=PASS <date> ONBW-01..07 browser walk (passed=1 skipped=0 failed=0) restore=verified run=<dir> sha256=<image sha>
#   onboarding=FAIL <date> ...      (any failure, skip, zero tests, or a restore that was not verified: never PASS)
#
# release-gate.sh (ga_gate_auto_check) refuses a release (>= BOSv1.6.2) without a PASS line naming the image.
#
# DESTRUCTIVE: the spec takes a FULL backup, resets the onboarding, walks it, creates one account, and
# restores the backup. It never runs without --confirm-device-reset (and the spec itself needs
# ONBOARDING_WALK=1 + RESET_ONBOARDING=1, which this script sets only after that flag). BENCH DEVICE ONLY.
#
# Usage: GA_IMAGE_SHA256=<64 hex> tests/e2e/run-onboarding-gate.sh --confirm-device-reset --device-ip <ip> [--shots DIR] [run-with-device-secrets.sh options]
# Env:   E2E_SSH_ARGS or PINRESET_SSH_ARGS (ssh options + target, pinned known_hosts, no secrets),
#        ONBOARDING_BROWSER_HOST or PINRESET_BROWSER_HOST (required on a mesh-IP bench, see the spec),
#        GA_FM_URL (via run-with-device-secrets.sh: PIN + admin credential), RELEASE (file names), WALK_EXPECT_STEPS, WALK_EXPECT_TIERS.
#
# GA_ONBOARDING_SELFTEST_DIR (selftest only, tests/e2e/test_onboarding_runner.sh): runs the Playwright project in
# that directory instead of the device walk, with no device and no secrets. The evidence key then is
# "onboarding-selftest", never "onboarding": a selftest line can not be pasted into release evidence.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SHOTS="" ARGS=() CONFIRM=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --shots) SHOTS="$2"; shift 2 ;;
    --confirm-device-reset) CONFIRM=1; shift ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
ISHA="${GA_IMAGE_SHA256:-}"
[[ "$ISHA" =~ ^[0-9a-f]{64}$ ]] || { echo "ERROR: GA_IMAGE_SHA256 (64 lowercase hex, the image under gate) is required" >&2; exit 64; }
[[ $CONFIRM -eq 1 ]] || { echo "ERROR: this resets the onboarding of the device and restores a backup afterwards; pass --confirm-device-reset (bench device only)" >&2; exit 64; }
SELF="${GA_ONBOARDING_SELFTEST_DIR:-}"
KEY=onboarding
if [[ -z "$SELF" ]]; then
  export E2E_SSH_ARGS="${E2E_SSH_ARGS:-${PINRESET_SSH_ARGS:-}}"
  : "${E2E_SSH_ARGS:?E2E_SSH_ARGS or PINRESET_SSH_ARGS required (ssh options + target)}"
  # The page sequence and the stored default consent of the BOSv1.6.2 line, as measured on a real device
  # (2026-12-22, build 7): welcome, PIN, privacy, account, telemetry consent; defaults tier1=true tier2=false.
  # A build that shows another page or stores another default FAILS until this is changed deliberately.
  # Override with the new value for another line; set the variable EMPTY to switch the pin off.
  export WALK_EXPECT_STEPS="${WALK_EXPECT_STEPS-ga-setup-welcome,ga-setup-pin,ga-setup-gdpr,ga-setup-create-user,ga-setup-analytics}"
  export WALK_EXPECT_TIERS="${WALK_EXPECT_TIERS-tier1=true,tier2=false}"
else
  KEY=onboarding-selftest
fi
SHOTS="${SHOTS:-$HERE/test-results/onboarding-walk}"
mkdir -p "$HERE/test-results" "$SHOTS"
rm -f "$SHOTS/restore-verified.json"
JSON="$HERE/test-results/onboarding-$$.json"
export SCREENSHOT_DIR="$SHOTS" RELEASE="${RELEASE:-gate}" ONBOARDING_WALK=1 RESET_ONBOARDING=1
if [[ -n "$SELF" ]]; then
  ( cd "$SELF" && PLAYWRIGHT_JSON_OUTPUT_NAME="$JSON" npx playwright test --retries=0 --reporter=list,json >&2 )
else
  PLAYWRIGHT_JSON_OUTPUT_NAME="$JSON" "$HERE/run-with-device-secrets.sh" "${ARGS[@]}" -- \
    tests/onboarding-walk.spec.ts --project=desktop --retries=0 --reporter=list,json >&2
fi
rc=$?
# PASS only when exactly one test ran and passed, none was skipped or failed, and the restore was verified
# (the spec writes restore-verified.json only after it compared the device with its pre-walk state).
read -r exp skp unx < <(jq -r '[.stats.expected, .stats.skipped, (.stats.unexpected + .stats.flaky)] | @tsv' "$JSON" 2>/dev/null || echo "0 0 1")
rm -f "$JSON"
restore=missing
[[ -s "$SHOTS/restore-verified.json" ]] && restore=verified
d="$(date +%F)"
if [[ $rc -eq 0 && "${exp:-0}" -eq 1 && "${skp:-0}" -eq 0 && "${unx:-1}" -eq 0 && "$restore" == verified ]]; then v=PASS
else v=FAIL; fi
echo "$KEY=$v $d ONBW-01..07 browser walk (passed=${exp:-0} skipped=${skp:-0} failed=${unx:-?}) restore=$restore run=$SHOTS sha256=$ISHA"
[[ "$v" == PASS ]]
