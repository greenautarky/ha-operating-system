#!/usr/bin/env bash
# run-pin-reset-ui-gate.sh - K31 release gate step "resident password reset through the browser"
# (REQUIRED, Thomas 2026-12-16). Runs tests/pin-reset-ui.spec.ts on the K31 and prints ONE
# evidence line for the release evidence file:
#
#   resident_pin_reset_ui=PASS <date> PRUI-01..05 browser run=<screenshot dir> sha256=<image sha>
#   resident_pin_reset_ui=FAIL <date> ...      (any failure, skip, zero tests run: never PASS)
#
# release-gate.sh (ga_gate_auto_check) refuses a release without a PASS line naming the image.
#
# Usage: GA_IMAGE_SHA256=<64 hex> tests/e2e/run-pin-reset-ui-gate.sh --device-ip <ip> [--shots DIR]
# Env:   PINRESET_BROWSER_HOST (required on a mesh-IP bench, see the spec), PINRESET_SSH_ARGS (ssh options + target, pinned known_hosts; see the spec header),
#        GA_FM_URL (via run-with-device-secrets.sh: admin credential), DEVICE_IP/DEVICE_URL.
# DESTRUCTIVE on a disposable resident only (RESET_UI_DESTRUCTIVE=1 is set here). Canary only.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SHOTS="" ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in --shots) SHOTS="$2"; shift 2 ;; *) ARGS+=("$1"); shift ;; esac
done
ISHA="${GA_IMAGE_SHA256:-}"
[[ "$ISHA" =~ ^[0-9a-f]{64}$ ]] || { echo "ERROR: GA_IMAGE_SHA256 (64 lowercase hex, the image under gate) is required" >&2; exit 64; }
: "${PINRESET_SSH_ARGS:?PINRESET_SSH_ARGS required (ssh options + target)}"
SHOTS="${SHOTS:-$HERE/test-results/pin-reset-ui}"
export PINRESET_SHOTS="$SHOTS" RESET_UI_DESTRUCTIVE=1
mkdir -p "$HERE/test-results"
JSON="$HERE/test-results/prui-$$.json"
PLAYWRIGHT_JSON_OUTPUT_NAME="$JSON" "$HERE/run-with-device-secrets.sh" "${ARGS[@]}" -- \
  tests/pin-reset-ui.spec.ts --project=desktop --retries=0 --reporter=list,json >&2
rc=$?
# PASS only when exactly one test ran and it passed: a skip or zero tests is NOT a pass.
read -r exp skp unx < <(jq -r '[.stats.expected, .stats.skipped, (.stats.unexpected + .stats.flaky)] | @tsv' "$JSON" 2>/dev/null || echo "0 0 1")
rm -f "$JSON"
d="$(date +%F)"
if [[ $rc -eq 0 && "${exp:-0}" -eq 1 && "${skp:-0}" -eq 0 && "${unx:-1}" -eq 0 ]]; then v=PASS
else v="FAIL"; fi
echo "resident_pin_reset_ui=$v $d PRUI-01..05 browser (passed=${exp:-0} skipped=${skp:-0} failed=${unx:-?}) run=$SHOTS sha256=$ISHA"
[[ "$v" == PASS ]]
