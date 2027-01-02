#!/usr/bin/env bash
# selftest.sh — ADR-17 (radiator_data written) over fixture devices, both ways.
#
# Runs the LIVE test.sh with docker/curl shims (fixtures/shim/). Only ADR-17 is
# judged: the other checks of this suite need a real device and are red in here.
# The one skip it has ("no valve paired") must never cover the defect ADR-17 was
# written for: a paired valve whose room never reached the add-on (Odoo #2325).
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUITE="${SUITE_OVERRIDE:-$HERE/test.sh}"
FIXTURES="$HERE/fixtures"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fails=0; ran=0
[[ -f "$SUITE" ]] || { echo "FATAL: $SUITE missing"; exit 1; }
for tool in jq sed grep awk; do command -v "$tool" >/dev/null || { echo "FATAL: $tool missing"; exit 1; }; done

# expect <fixture> <PASS|FAIL|SKIP> <substring the output must say>
expect() {
  local fx="$1" want="$2" say="$3" out got
  [[ -d "$FIXTURES/$fx" ]] || { echo "FATAL: fixture $fx missing"; exit 1; }
  out="$(PATH="$FIXTURES/shim:$PATH" GA_ADR_FIXTURE="$FIXTURES/$fx" GA_ADR_FIXTURE_BASE="$FIXTURES/base" \
         GA_ADR_HA_DIR="$FIXTURES/$fx/ha" GA_ADR_ADDON_DATA="$FIXTURES/base/addons-data" \
         sh "$SUITE" 2>&1 | sed 's/\x1b\[[0-9;]*m//g')"
  got="$(awk '$2=="ADR-17:" {print $1; exit}' <<<"$out")"; ran=$((ran + 1))
  if [[ "$got" == "$want" ]] && grep -qF -- "$say" <<<"$out"; then
    echo "  ok    $fx/ADR-17 → $got ($say)"
  else
    echo "  FAIL  $fx/ADR-17 → ${got:-absent} (expected $want saying: $say)"
    grep -A3 'ADR-17' <<<"$out" | sed 's/^/          | /'; fails=$((fails + 1))
  fi
}

echo "== a valve is paired: the row decides =="
expect base PASS "newest row: 2026-10-05T11:59:00Z"
expect must-fail-valve-no-row FAIL "no row in gd_data.radiator_data within 10m"
echo "== no valve paired: nothing to write =="
expect must-skip-no-valve SKIP "no valve paired"
echo "== no valve, but the credential is refused or missing: still red =="
expect must-fail-no-valve-refused FAIL "influx refused"
expect must-fail-no-valve-no-answer FAIL "no response from"
echo "== cannot tell whether a valve is paired: no skip =="
expect must-fail-db-missing FAIL "no row in gd_data.radiator_data within 10m"
expect must-fail-valve-only-in-registry FAIL "no row in gd_data.radiator_data within 10m"

echo
[[ "$ran" -ge 7 ]] || { echo "FAIL: only $ran checks ran"; exit 1; }
[[ "$fails" -eq 0 ]] || { echo "addons_running selftest: $fails/$ran FAILED"; exit 1; }
echo "addons_running selftest: $ran/$ran as expected"
