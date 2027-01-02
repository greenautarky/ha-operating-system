#!/usr/bin/env bash
# telegraf_version/selftest.sh -- TEL-VER-01 (build) and TEL-VER-02 (device) can
# go red and green (Odoo #1219). Both are cut from the LIVE test files; if a
# block cannot be found the selftest fails.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
MK="$ROOT/buildroot-external/package/telegraf/telegraf.mk"
BLOCK="$(sed -n '/^# TEL-VER-01:/,/^# end TEL-VER-01$/p' "$ROOT/tests/ga_tests/run_build_tests.sh")"
DEV="$(sed -n '/^run_test "TEL-VER-02"/,/Telegraf \[0-9\]/p' "$ROOT/tests/ga_tests/telemetry/test.sh")"
[[ "$BLOCK" == *"# end TEL-VER-01"* ]] || { echo "FAIL: TEL-VER-01 block not found in run_build_tests.sh"; exit 1; }
[[ "$DEV" == *"--version"* ]] || { echo "FAIL: TEL-VER-02 not found in telemetry/test.sh"; exit 1; }
W="$(mktemp -d "${TMPDIR:-/var/tmp}/tg-ver.XXXXXX")" || exit 1
trap 'rm -rf "$W"' EXIT
pass=0 fail=0

build_case() {  # <name> <want: PASS|SKIP|FAIL> <needle> <binary: yes|no> <sed expression for the .mk | ->
  local d="$W/$1" out
  mkdir -p "$d/buildroot-external/package/telegraf" "$d/target/usr/bin"
  [[ "$4" == yes ]] && : > "$d/target/usr/bin/telegraf"
  [[ "$5" == - ]] || sed "$5" "$MK" > "$d/buildroot-external/package/telegraf/telegraf.mk"
  out="$(_RBT_ROOT="$d" TARGET="$d/target" bash -c '
    _pass() { echo "PASS $*"; }; _fail() { echo "FAIL $*"; }; _skip() { echo "SKIP $*"; }
    eval "$1"' _ "$BLOCK" 2>&1)"
  if [[ "$out" == "$2 "*"$3"* && "$out" != *$'\n'* ]]; then
    pass=$((pass + 1)); echo "  ok    $1: $out"
  else
    fail=$((fail + 1)); echo "  FAIL  $1: want $2 ($3), got: $out"
  fi
}
build_case live-mk         SKIP "is set in telegraf.mk"        yes 's/^$/&/'
build_case no-stamp        FAIL "does not stamp"               yes '/^TELEGRAF_LDFLAGS/d'
build_case literal-version FAIL "does not stamp"               yes '/^TELEGRAF_LDFLAGS/s/\$(TELEGRAF_VERSION)/1.0.0/'
build_case commented-stamp FAIL "does not stamp"               yes 's/^TELEGRAF_LDFLAGS/# &/'
build_case no-pin          FAIL "no TELEGRAF_VERSION"          yes '/^TELEGRAF_VERSION[[:space:]]*=/d'
build_case no-mk           FAIL "telegraf.mk not found"        yes -
build_case no-binary       SKIP "no telegraf binary"           no  's/^$/&/'

dev_case() {  # <name> <want rc: 0|1> <what the binary prints>
  local d="$W/dev-$1" rc
  mkdir -p "$d"
  printf '#!/bin/sh\necho "%s"\n' "$3" > "$d/telegraf"; chmod +x "$d/telegraf"
  sh -c 'run_test() { eval "$3"; }; eval "$1"' _ "${DEV//\/usr\/bin\/telegraf/$d/telegraf}"; rc=$?
  if [[ "$rc" == "$2" ]]; then pass=$((pass + 1)); echo "  ok    TEL-VER-02 $1 (rc=$rc)"
  else fail=$((fail + 1)); echo "  FAIL  TEL-VER-02 $1: rc=$rc, want $2"; fi
}
dev_case stamped   0 "Telegraf 1.38.0"
dev_case unstamped 1 "Telegraf unknown"
dev_case silent    1 ""

echo "telegraf_version selftest: $pass passed, $fail failed"
[[ "$fail" -eq 0 && "$pass" -gt 0 ]]
