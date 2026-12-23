#!/usr/bin/env bash
# selftest.sh - every board image carries the KiBu branding (hostname + console greeting).
# The DSGW-210 defconfig kept the upstream HAOS defaults ("homeassistant" / "Welcome to
# Home Assistant") while the iHost had KiBu: nothing compared the boards (found 2026-12-14
# on DUT2's console). Reads the LIVE defconfigs; the expected values are pinned here,
# never taken from one board to check the other.
#   BR-01  BR2_TARGET_GENERIC_HOSTNAME="KiBu"
#   BR-02  BR2_TARGET_GENERIC_ISSUE="Welcome to KiBu, powered by Home Assistant"
#   BR-03  each key exactly once
# Zero defconfigs found FAILS (a moved tree must not turn this green). Must-flag cases are
# mutations of a live defconfig.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
WANT_HOST='KiBu'
WANT_ISSUE='Welcome to KiBu, powered by Home Assistant'
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fails=0; n=0
check() { # check <defconfig> -> first violated rule, or OK
  local f="$1" h i
  [[ "$(grep -c '^BR2_TARGET_GENERIC_HOSTNAME=' "$f")" == 1 && "$(grep -c '^BR2_TARGET_GENERIC_ISSUE=' "$f")" == 1 ]] || { echo "BR-03 key missing or duplicated"; return; }
  h="$(sed -n 's/^BR2_TARGET_GENERIC_HOSTNAME="\(.*\)"$/\1/p' "$f")"
  i="$(sed -n 's/^BR2_TARGET_GENERIC_ISSUE="\(.*\)"$/\1/p' "$f")"
  [[ "$h" == "$WANT_HOST" ]] || { echo "BR-01 hostname '$h'"; return; }
  [[ "$i" == "$WANT_ISSUE" ]] || { echo "BR-02 issue '$i'"; return; }
  echo OK
}
expect() { n=$((n+1)); local got; got="$(check "$2")"
  if [[ "$got" == "$1"* ]]; then echo "  ok    $3 ($got)"; else echo "  FAIL  $3: want $1, got '$got'"; fails=$((fails+1)); fi; }
# OUR boards only: top-level buildroot-<board>/configs/. The haos submodule's own
# upstream boards (haos/buildroot-external/configs: odroid, ova, ...) are not ours and keep
# "homeassistant" - CI checks the submodule out, a local tree often does not (2026-12-15).
shopt -s nullglob
CONFIGS=( "$ROOT"/buildroot-*/configs/*_defconfig )
shopt -u nullglob
[[ "${#CONFIGS[@]}" -ge 2 ]] || { echo "FATAL: found ${#CONFIGS[@]} board defconfigs (expected iHost + DSGW-210 at least)"; exit 1; }
for f in "${CONFIGS[@]}"; do expect OK "$f" "must-pass: ${f#"$ROOT"/}"; done
REF=""; for f in "${CONFIGS[@]}"; do [[ "$(check "$f")" == OK ]] && { REF="$f"; break; }; done
[[ -n "$REF" ]] || { echo "FATAL: no defconfig passes - nothing to mutate"; exit 1; }
sed -E 's/^(BR2_TARGET_GENERIC_HOSTNAME=).*/\1"homeassistant"/' "$REF" > "$W/a"; expect BR-01 "$W/a" "must-flag: upstream hostname"
sed -E 's/^(BR2_TARGET_GENERIC_ISSUE=).*/\1"Welcome to Home Assistant"/' "$REF" > "$W/b"; expect BR-02 "$W/b" "must-flag: upstream greeting"
grep -v '^BR2_TARGET_GENERIC_ISSUE=' "$REF" > "$W/c"; expect BR-03 "$W/c" "must-flag: greeting not set (Buildroot default)"
{ cat "$REF"; echo 'BR2_TARGET_GENERIC_HOSTNAME="homeassistant"'; } > "$W/d"; expect BR-03 "$W/d" "must-flag: a later duplicate overrides"
for m in a b c d; do cmp -s "$REF" "$W/$m" && { echo "  FAIL  mutation $m had no effect"; fails=$((fails+1)); }; done
echo "board_branding: $n checks on ${#CONFIGS[@]} defconfigs, $fails failed"
[[ "$fails" == 0 ]]
