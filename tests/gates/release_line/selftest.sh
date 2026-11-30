#!/usr/bin/env bash
# Self-test for the release LINE guard: a release label must belong to the line this
# branch declares in version.yaml (`release_line`). A foreign label would skip the other
# line's gate fields (e.g. a 1.6.x cut from the 1.5 line misses vccio5_*, auto_gate,
# bundle_sha256, soak_k7).
#
# Drives the LIVE version.yaml, scripts/lib/release-gate.sh and scripts/create-release.sh
# (never copies). If the declaration cannot be found, that is a FAILURE, not a skip.
#   must-fail.labels  labels of OTHER lines: refused, and create-release.sh refuses
#                     them even with --override-gate, before the evidence gate
#   must-pass.labels  labels of THIS line incl. -rcN / -devN / final: accepted
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
LIB="$ROOT/scripts/lib/release-gate.sh"; CR="$ROOT/scripts/create-release.sh"; VY="$ROOT/version.yaml"
# Pinned constant (rule 7), never read back from what it guards. Changing a branch's
# line is a deliberate act and must touch this file too.
PINNED_LINE="1.5"
PASS=0; FAIL=0
ok()  { echo "  ok    $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL  $1"; FAIL=$((FAIL + 1)); }

[[ -f "$LIB" && -f "$CR" && -f "$VY" ]] || { echo "FAIL: release-gate.sh / create-release.sh / version.yaml missing" >&2; exit 1; }
grep -q '^ga_release_line_check()' "$LIB" || { echo "FAIL: ga_release_line_check() not defined in $LIB" >&2; exit 1; }
grep -q 'ga_release_line_check "' "$CR" || { echo "FAIL: create-release.sh never calls ga_release_line_check - the guard is not wired" >&2; exit 1; }
# shellcheck source=../../../scripts/lib/release-gate.sh
. "$LIB"

echo "== live declaration"
decl="$(ga_release_line_declared "$VY")" || { echo "FAIL: version.yaml declares no single valid release_line" >&2; exit 1; }
[[ "$decl" == "$PINNED_LINE" ]] && ok "version.yaml declares release_line $decl (pinned $PINNED_LINE)" || bad "version.yaml declares '$decl', pinned $PINNED_LINE"
marker="$(sed -nE 's/^gaos_release:[[:space:]]*"?BOSv([0-9]+\.[0-9]+)\.[0-9]+.*/\1/p' "$VY" | head -n1)"
[[ "$marker" == "$PINNED_LINE" ]] && ok "gaos_release marker is on line $marker" || bad "gaos_release marker is on line '$marker', not $PINNED_LINE"

echo "== undeclared / ambiguous declaration -> refused (fail closed)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
: > "$T/none.yaml"
printf 'release_line: "1.5"\nrelease_line: "1.6"\n' > "$T/two.yaml"
printf 'release_line: "banana"\n' > "$T/bad.yaml"
for f in none two bad; do
  out="$(ga_release_line_check "BOSv$PINNED_LINE.0" "$T/$f.yaml")"; rc=$?
  [[ $rc -ne 0 && "$out" == *"cannot read the release line"* ]] && ok "$f.yaml -> refused" || bad "$f.yaml: rc=$rc $out"
done
out="$(ga_release_line_check "BOSv$PINNED_LINE.0" "$T/missing.yaml")"; rc=$?
[[ $rc -ne 0 ]] && ok "missing file -> refused" || bad "missing file accepted"

echo "== must-fail labels (other lines) against the LIVE declaration"
n=0
while IFS= read -r l; do
  [[ -z "$l" ]] && continue; n=$((n + 1))
  out="$(ga_release_line_check "$l" "$VY")"; rc=$?
  [[ $rc -ne 0 && "$out" == *"release line mismatch"* ]] && ok "$l refused" || bad "$l: rc=$rc $out"
done < "$HERE/must-fail.labels"
[[ $n -ge 4 ]] || bad "only $n must-fail labels (zero-coverage guard)"
for l in "" "BOSv1.5" "v1.5.1" "BOSv1.5.1-rc1;x" "BOSv1.5.1/../x"; do
  out="$(ga_release_line_check "$l" "$VY")"; rc=$?
  [[ $rc -ne 0 ]] && ok "malformed '$l' refused" || bad "malformed '$l' accepted"
done

echo "== must-pass labels (this line)"
n=0
while IFS= read -r l; do
  [[ -z "$l" ]] && continue; n=$((n + 1))
  out="$(ga_release_line_check "$l" "$VY")"; rc=$?
  [[ $rc -eq 0 ]] && ok "$l accepted" || bad "$l refused: $out"
done < "$HERE/must-pass.labels"
[[ $n -ge 3 ]] || bad "only $n must-pass labels (zero-coverage guard)"

echo "== create-release.sh end to end (fake image, empty evidence dir)"
mkdir -p "$T/b/images"; printf 'x' > "$T/b/images/bos_ihost-1.0_dev_20260101000000.img.xz"
run_cr() { (cd "$T" && "$CR" --build-dir "$T/b" --output-dir "$T/o" --evidence-dir "$T/ev" "$@" 2>&1); }
while IFS= read -r l; do
  [[ -z "$l" || "$l" == *-dev* ]] && continue
  out="$(run_cr --release "$l")"; rc=$?
  [[ $rc -ne 0 && "$out" == *"release line mismatch"* && "$out" != *"Release gate:"* ]] && ok "$l -> create-release refuses before the gate" || bad "$l: rc=$rc $out"
  out="$(run_cr --release "$l" --override-gate "fixture override reason long enough")"; rc=$?
  [[ $rc -ne 0 && "$out" == *"release line mismatch"* && ! -e "$T/ev/$l.gate.txt" ]] && ok "$l -> --override-gate does not bypass the line guard" || bad "$l override: rc=$rc $out"
done < "$HERE/must-fail.labels"
while IFS= read -r l; do
  [[ -z "$l" || "$l" == *-dev* ]] && continue
  out="$(run_cr --release "$l")"; rc=$?
  [[ "$out" == *"Release gate: $l"* && "$out" != *"release line mismatch"* ]] && ok "$l -> passes the line guard, reaches the evidence gate" || bad "$l: rc=$rc $out"
done < "$HERE/must-pass.labels"

echo
echo "release line guard selftest: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
