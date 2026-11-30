#!/usr/bin/env bash
# selftest.sh — prove zigbee_new_models can go BOTH red and green, without a device.
# Drives the LIVE test.sh over fixture trees (base/ is the finished device; every
# other directory holds only the files that differ). IEEEs in the fixtures are
# synthetic. must-pass is not padding: the good device is asserted green as hard
# as the broken ones are asserted red.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUITE="$HERE/test.sh"; FX="$HERE/fixtures"
command -v jq >/dev/null || { echo "FATAL: jq missing"; exit 1; }
[[ -x "$SUITE" ]] || { echo "FATAL: $SUITE missing or not executable"; exit 1; }
[[ -d "$FX/base" ]] || { echo "FATAL: fixtures/base missing"; exit 1; }
TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT
fails=0; ran=0
NOW="$(date -u -d 2026-12-01T10:30:00Z +%s)"
# pick <fixture> <file> -> the fixture's own file, else base's
pick() { if [[ -e "$FX/$1/$2" ]]; then echo "$FX/$1/$2"; else echo "$FX/base/$2"; fi; }
run() {
  local fx="$1" ha="$FX/base/ha"
  [[ -d "$FX/$fx" ]] || { echo "FATAL: fixture $fx missing"; exit 1; }
  mkdir -p "$TMPD/$fx/ha/zigbee2mqtt" "$TMPD/$fx/ha/.storage"
  cp "$(pick "$fx" ha/zigbee2mqtt/database.db)" "$TMPD/$fx/ha/zigbee2mqtt/database.db"
  cp "$(pick "$fx" ha/.storage/core.device_registry)" "$TMPD/$fx/ha/.storage/core.device_registry"
  PATH="$TMPD/nodocker:$PATH" TMPDIR="$TMPD/$fx" GA_ZNM_HA_DIR="$TMPD/$fx/ha" \
    GA_ZNM_SHARE="$(pick "$fx" share.json)" GA_ZNM_STATES="$(pick "$fx" states.json)" \
    GA_ZNM_HEALTH="$(pick "$fx" health.json)" GA_ZNM_NOW="$NOW" sh "$SUITE" 2>&1
}
mkdir -p "$TMPD/nodocker"; printf '#!/bin/sh\nexit 1\n' > "$TMPD/nodocker/docker"; chmod +x "$TMPD/nodocker/docker"
expect() { # fixture id verdict
  local out v; out="$(run "$1")"
  v="$(printf '%s\n' "$out" | sed 's/\x1b\[[0-9;]*m//g' | awk -v id="$2:" '$2==id {print $1; exit}')"
  ran=$((ran+1))
  if [[ "$v" == "$3" ]]; then echo "ok   $1 $2 -> $3"; else echo "FAIL $1 $2: wanted $3, got '${v:-absent}'"; fails=$((fails+1)); fi
}
expect base ZNM-01 PASS;  expect base ZNM-02 PASS;  expect base ZNM-03 PASS
expect must-fail-not-in-rooms ZNM-01 FAIL
expect must-fail-valve-silent ZNM-02 FAIL
expect must-fail-climate-unavailable ZNM-02 FAIL
expect must-fail-sensor-stale ZNM-03 FAIL
expect must-skip-none-paired ZNM-01 SKIP; expect must-skip-none-paired ZNM-02 SKIP; expect must-skip-none-paired ZNM-03 SKIP
expect must-skip-unplaced ZNM-01 SKIP
# a failure in one test must not turn the others red (isolation)
expect must-fail-not-in-rooms ZNM-02 PASS
expect must-fail-sensor-stale ZNM-01 PASS
(( ran >= 12 )) || { echo "FAIL: only $ran checks ran"; exit 1; }
echo "$ran checks, $fails failed"; exit $(( fails > 0 ))
