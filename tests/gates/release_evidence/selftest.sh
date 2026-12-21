#!/usr/bin/env bash
# Self-test for the BOS release gate (N65, Odoo #2137).
#
# Drives the LIVE gate: scripts/lib/release-gate.sh (sourced, never copied) and
# scripts/create-release.sh itself (end to end, fake image). If the gate code
# cannot be found in either, that is a FAILURE, not a skip (rule 51c).
#
#   must-fail/*.gate.txt  every one must be refused, with the reason named in
#                         its first line (`# EXPECT: <substring>`) so a DIFFERENT
#                         check catching it does not count
#   must-pass/*.gate.txt  complete evidence must release
#   plus: missing evidence file, no --release, override rules, and the archive
#   must not exist after a refusal.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
LIB="$ROOT/scripts/lib/release-gate.sh"
CR="$ROOT/scripts/create-release.sh"
PASS=0; FAIL=0
ok()  { echo "  ok    $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL  $1"; FAIL=$((FAIL + 1)); }

# --- the live gate must be findable and wired (never skip) ------------------
[[ -f "$LIB" ]] || { echo "FAIL: $LIB missing - the release gate does not exist" >&2; exit 1; }
[[ -f "$CR" ]] || { echo "FAIL: $CR missing" >&2; exit 1; }
grep -q '^ga_release_gate_check()' "$LIB" || { echo "FAIL: ga_release_gate_check() not defined in $LIB" >&2; exit 1; }
grep -q 'ga_release_gate_check "' "$CR" || { echo "FAIL: create-release.sh never calls ga_release_gate_check - the gate is not wired" >&2; exit 1; }
grep -q 'lib/release-gate.sh' "$CR" || { echo "FAIL: create-release.sh does not source release-gate.sh" >&2; exit 1; }
# shellcheck source=../../../scripts/lib/release-gate.sh
. "$LIB"

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
IMGNAME=bos_ihost-18.4.1.6_dev_20261117100010.img.xz
IMG="$T/$IMGNAME"
printf 'ga-release-gate-fixture-image-v1' > "$IMG"
# Pinned constant (rule 7): the fixtures carry this hash; it must be the hash of the image.
PINNED=f4e21e3cde67d089a1612eab4d930e000d87afd8ba6132e992de9c49a59fe297
[[ "$(sha256sum "$IMG" | cut -d' ' -f1)" == "$PINNED" ]] || { echo "FAIL: fixture image hash drifted from the pinned constant" >&2; exit 1; }
REL=BOSv1.6.1-rc2

# The line guard (release_line in version.yaml) is held by tests/gates/release_line.
# Version-switch cases below use labels of OTHER lines (1.7.0, 2.0.0): point the guard
# at a throwaway declaration that matches the label, so only the switch logic is tested.
LIVE_LINE_FILE="$GA_RELEASE_LINE_FILE_DEFAULT"
line_for() { printf 'release_line: "%s"\n' "$(printf '%s' "$1" | sed -E 's/^BOSv([0-9]+)\.([0-9]+)\..*/\1.\2/')" > "$T/line.yaml"; GA_RELEASE_LINE_FILE_DEFAULT="$T/line.yaml"; }

echo "== gate function: must-fail fixtures (each refused for its OWN reason)"
n=0
for f in "$HERE"/must-fail/*.gate.txt; do
  [[ -f "$f" ]] || continue
  n=$((n + 1))
  want="$(sed -n 's/^# EXPECT: //p' "$f" | head -n 1)"
  out="$(ga_release_gate_check "$f" "$REL" "$IMG")"; rc=$?
  if [[ -z "$want" ]]; then bad "$(basename "$f"): fixture has no '# EXPECT:' line"
  elif [[ $rc -ne 0 && "$out" == *"$want"* ]]; then ok "$(basename "$f") -> refused: $want"
  else bad "$(basename "$f"): rc=$rc, wanted refusal containing '$want', got: $out"; fi
done
[[ $n -ge 10 ]] || bad "only $n must-fail fixtures found (zero-coverage guard)"

out="$(ga_release_gate_check "$T/does-not-exist.gate.txt" "$REL" "$IMG")"; rc=$?
[[ $rc -ne 0 && "$out" == *"no evidence file"* ]] && ok "missing evidence file -> refused" || bad "missing evidence file: rc=$rc $out"
: > "$T/empty.gate.txt"
out="$(ga_release_gate_check "$T/empty.gate.txt" "$REL" "$IMG")"; rc=$?
[[ $rc -ne 0 ]] && ok "empty evidence file -> refused" || bad "empty evidence file passed"

echo "== gate function: must-pass fixtures"
n=0
for f in "$HERE"/must-pass/*.gate.txt; do
  [[ -f "$f" ]] || continue
  n=$((n + 1))
  out="$(ga_release_gate_check "$f" "$REL" "$IMG")"; rc=$?
  [[ $rc -eq 0 ]] && ok "$(basename "$f") -> released" || bad "$(basename "$f") refused: $out"
done
[[ $n -ge 2 ]] || bad "only $n must-pass fixtures found (zero-coverage guard)"

echo "== option B (Odoo #1981): vccio5 fields, driven by the LIVE field list"
# Pinned constant (rule 7): the list the gate must require. The gate's own list is
# read from the sourced lib (never re-declared here); a change to either side fails.
[[ "$GA_GATE_VCCIO5_FIELDS" == "vccio5_fresh_sd vccio5_ota_keeps_1v8" ]] \
  && ok "live field list is exactly the pinned pair" || bad "live field list is '${GA_GATE_VCCIO5_FIELDS:-<unset>}'"
COMPLETE="$HERE/must-pass/complete-rc2.gate.txt"
nk=0
for k in ${GA_GATE_VCCIO5_FIELDS:-}; do
  nk=$((nk + 1))
  grep -q "^$k=" "$COMPLETE" || { bad "must-pass fixture lacks live key $k"; continue; }
  # each mutation must be refused AND name this very key (not another check)
  for mut in missing fail bare-pass pending empty dup; do
    case "$mut" in
      missing)   sed "/^$k=/d" "$COMPLETE" > "$T/m.gate.txt" ;;
      fail)      sed "s/^$k=.*/$k=FAIL 2026-11-17 see log/" "$COMPLETE" > "$T/m.gate.txt" ;;
      bare-pass) sed "s/^$k=.*/$k=PASS/" "$COMPLETE" > "$T/m.gate.txt" ;;
      pending)   sed "s/^$k=.*/$k=PENDING/" "$COMPLETE" > "$T/m.gate.txt" ;;
      empty)     sed "s/^$k=.*/$k=/" "$COMPLETE" > "$T/m.gate.txt" ;;
      dup)       sed "/^$k=/p" "$COMPLETE" > "$T/m.gate.txt" ;;
    esac
    out="$(ga_release_gate_check "$T/m.gate.txt" "$REL" "$IMG")"; rc=$?
    [[ $rc -ne 0 && "$out" == *"$k"* ]] && ok "$k $mut -> refused, names $k" || bad "$k $mut: rc=$rc out=$out"
  done
done
[[ $nk -ge 2 ]] || bad "only $nk live vccio5 keys inspected (zero-coverage guard)"
# Scope: not required below 1.6.1, nor for a non-iHost image; required from 1.6.1 incl. rc.
strip() { sed '/^vccio5_/d' "$COMPLETE"; }
strip | sed 's/^release=.*/release=BOSv1.6.0/' > "$T/old.gate.txt"
out="$(ga_release_gate_check "$T/old.gate.txt" BOSv1.6.0 "$IMG")"; rc=$?
[[ $rc -eq 0 ]] && ok "BOSv1.6.0 without vccio5 fields -> released (not required below 1.6.1)" || bad "BOSv1.6.0 refused: $out"
IMGD="$T/bos_dsgw210-18.4.1.6_dev_20261117100010.img.xz"; cp "$IMG" "$IMGD"
strip | sed "s/^image=.*/image=$(basename "$IMGD")/" > "$T/dsgw.gate.txt"
out="$(ga_release_gate_check "$T/dsgw.gate.txt" "$REL" "$IMGD")"; rc=$?
[[ $rc -ne 0 && "$out" == *"is not an iHost image"* ]] && ok "non-iHost image, board-less -> refused (was released before B2: fail-open)" || bad "dsgw image board-less: rc=$rc $out"
for r in BOSv1.6.1 BOSv1.6.2-rc1 BOSv1.7.0 BOSv2.0.0; do
  line_for "$r"
  strip | sed "s/^release=.*/release=$r/" > "$T/v.gate.txt"
  out="$(ga_release_gate_check "$T/v.gate.txt" "$r" "$IMG")"; rc=$?
  [[ $rc -ne 0 && "$out" == *"vccio5_fresh_sd is missing"* ]] && ok "$r iHost without vccio5 fields -> refused" || bad "$r: rc=$rc $out"
done
GA_RELEASE_LINE_FILE_DEFAULT="$LIVE_LINE_FILE"

echo "== weekly sprint (KB #381): auto_gate / bundle_sha256 / soak_k7, driven by the LIVE field list"
# Pinned constants (rule 7), never read back from the lib they guard.
[[ "${GA_GATE_AUTO_FIELDS:-}" == "auto_gate bundle_sha256 soak_k7 resident_pin_reset_ui onboarding" ]] \
  && ok "live auto field list is exactly the pinned five" || bad "live auto field list is '${GA_GATE_AUTO_FIELDS:-<unset>}'"
[[ "${GA_GATE_AUTO_FROM:-}" == "1.6.2" ]] && ok "switch point is pinned BOSv1.6.2" || bad "switch point is '${GA_GATE_AUTO_FROM:-<unset>}'"
AUTO="$HERE/auto/complete-162.gate.txt"; AREL=BOSv1.6.2-rc1
out="$(ga_release_gate_check "$AUTO" "$AREL" "$IMG")"; rc=$?
[[ $rc -eq 0 ]] && ok "complete BOSv1.6.2-rc1 evidence -> released" || bad "complete 1.6.2 evidence refused: $out"
OTHER=0000000000000000000000000000000000000000000000000000000000000000
na=0
for k in ${GA_GATE_AUTO_FIELDS:-}; do
  na=$((na + 1))
  grep -q "^$k=" "$AUTO" || { bad "auto fixture lacks live key $k"; continue; }
  for mut in missing fail bare-pass pending empty dup other-sha no-sha; do
    case "$mut" in
      missing)   sed "/^$k=/d" "$AUTO" ;;
      fail)      sed "s/^$k=PASS/$k=FAIL/" "$AUTO" ;;
      bare-pass) sed "s/^$k=.*/$k=PASS/" "$AUTO" ;;
      pending)   sed "s/^$k=.*/$k=PENDING/" "$AUTO" ;;
      empty)     sed "s/^$k=.*/$k=/" "$AUTO" ;;
      dup)       sed "/^$k=/p" "$AUTO" ;;
      other-sha) sed -E "/^$k=/s/[0-9a-f]{64}/$OTHER/g" "$AUTO" ;;
      no-sha)    sed -E "/^$k=/s/ (bundle_)?sha256=[0-9a-f]{64}//; /^bundle_sha256=/!b; /^$k=/s/=.*/=not-a-sha/" "$AUTO" ;;
    esac > "$T/a.gate.txt"
    # fail/bare-pass of bundle_sha256 are not meaningful mutations of a hash value
    if [[ "$k" == bundle_sha256 && "$mut" == fail ]]; then continue; fi
    out="$(ga_release_gate_check "$T/a.gate.txt" "$AREL" "$IMG")"; rc=$?
    # the refusal must name THIS key (a different check catching it proves nothing about this one)
    [[ $rc -ne 0 && "$out" == *"$k"* ]] && ok "$k $mut -> refused, names $k" || bad "$k $mut: rc=$rc out=$out"
  done
done
[[ $na -ge 5 ]] || bad "only $na live auto keys inspected (zero-coverage guard)"
# A changed bundle_sha256 (soak line untouched) means the soak was for another bundle.
sed -E "s/^bundle_sha256=.*/bundle_sha256=$OTHER/" "$AUTO" > "$T/a.gate.txt"
out="$(ga_release_gate_check "$T/a.gate.txt" "$AREL" "$IMG")"; rc=$?
[[ $rc -ne 0 && "$out" == *"soak_k7 does not name bundle_sha256=$OTHER"* ]] && ok "soak for another bundle -> refused" || bad "soak/bundle mismatch: rc=$rc $out"
# onboarding (rule 69): from BOSv1.6.2 the hand-typed line of the old gate is no longer evidence; it must be
# the browser walk's line naming THIS image. (Names the key, so a different check cannot be what refuses it.)
sed -E 's/^onboarding=.*/onboarding=PASS 2026-11-17 ~12:45 testbewohner1116/' "$AUTO" > "$T/a.gate.txt"
out="$(ga_release_gate_check "$T/a.gate.txt" "$AREL" "$IMG")"; rc=$?
[[ $rc -ne 0 && "$out" == *"onboarding does not name sha256="* ]] && ok "1.6.2 hand-typed onboarding (no image sha) -> refused" || bad "hand-typed onboarding on 1.6.2: rc=$rc $out"
sed -E 's/^onboarding=PASS/onboarding=FAIL/' "$AUTO" > "$T/a.gate.txt"
out="$(ga_release_gate_check "$T/a.gate.txt" "$AREL" "$IMG")"; rc=$?
[[ $rc -ne 0 && "$out" == *"onboarding is 'FAIL"* ]] && ok "1.6.2 onboarding=FAIL from the runner -> refused" || bad "onboarding FAIL on 1.6.2: rc=$rc $out"
# Scope: below 1.6.2 not required; non-iHost not required; 1.6.2 rc/final and later required.
# onboarding is also a generic key: below the switch point it is the hand-typed line, so its value is replaced instead of the line being dropped.
astrip() { sed -E '/^(auto_gate|bundle_sha256|soak_k7|resident_pin_reset_ui)=/d; s/^onboarding=.*/onboarding=PASS 2026-11-17 ~12:45 testbewohner1116/' "$AUTO"; }
for r in BOSv1.6.1 BOSv1.6.1-rc5; do
  line_for "$r"
  astrip | sed "s/^release=.*/release=$r/" > "$T/s.gate.txt"
  out="$(ga_release_gate_check "$T/s.gate.txt" "$r" "$IMG")"; rc=$?
  [[ $rc -eq 0 ]] && ok "$r without auto fields -> released (before the switch point)" || bad "$r refused: $out"
done
astrip | sed "s/^image=.*/image=$(basename "$IMGD")/" > "$T/s.gate.txt"
out="$(ga_release_gate_check "$T/s.gate.txt" "$AREL" "$IMGD")"; rc=$?
[[ $rc -ne 0 && "$out" == *"is not an iHost image"* ]] && ok "non-iHost $AREL, board-less -> refused (was released before B2: fail-open)" || bad "dsgw 1.6.2 board-less: rc=$rc $out"
for r in BOSv1.6.2-rc1 BOSv1.6.2 BOSv1.6.10 BOSv1.7.0 BOSv2.0.0; do
  line_for "$r"
  astrip | sed "s/^release=.*/release=$r/" > "$T/s.gate.txt"
  out="$(ga_release_gate_check "$T/s.gate.txt" "$r" "$IMG")"; rc=$?
  [[ $rc -ne 0 && "$out" == *"auto_gate is missing"* && "$out" == *"soak_k7 is missing"* ]] && ok "$r iHost without auto fields -> refused" || bad "$r: rc=$rc $out"
done
GA_RELEASE_LINE_FILE_DEFAULT="$LIVE_LINE_FILE"

echo "== ga_gate_auto_check as the release train calls it (staged bundle sha given)"
grep -q '^ga_gate_auto_check()' "$LIB" || bad "ga_gate_auto_check() not defined in the live lib (the train sources it)"
ISHA=$(sed -n 's/^image_sha256=//p' "$AUTO"); BSHA=$(sed -n 's/^bundle_sha256=//p' "$AUTO")
out="$(ga_gate_auto_check "$AUTO" "$ISHA" "$BSHA")"; rc=$?
[[ $rc -eq 0 ]] && ok "train: staged bundle == evidence bundle -> pass" || bad "train same bundle refused: $out"
out="$(ga_gate_auto_check "$AUTO" "$ISHA" "$OTHER")"; rc=$?
[[ $rc -ne 0 && "$out" == *"bundle_sha256 mismatch"* ]] && ok "train: another staged bundle -> refused (bundle_sha256 mismatch)" || bad "train other bundle: rc=$rc $out"
out="$(ga_gate_auto_check "$AUTO" "" "$BSHA")"; rc=$?
[[ $rc -ne 0 && "$out" == *"auto_gate does not name"* ]] && ok "train: no image sha in evidence -> refused" || bad "train no image sha: rc=$rc $out"

echo "== create-release.sh end to end (live script, fake image)"
BUILD="$T/build"; mkdir -p "$BUILD/images"
cp "$IMG" "$BUILD/images/$IMGNAME"
run_cr() { # run_cr OUTDIR ARGS... ; stdout+stderr in $T/cr.out, rc returned
  local out="$1"; shift
  bash "$CR" --build-dir "$BUILD" --output-dir "$out" "$@" >"$T/cr.out" 2>&1
}
EV="$T/ev"; mkdir -p "$EV"

run_cr "$T/o1" --release "$REL" --evidence-dir "$EV"; rc=$?
if [[ $rc -ne 0 && ! -e "$T/o1" ]] && grep -q 'release gate REFUSES' "$T/cr.out" && grep -q 'no evidence file' "$T/cr.out"; then
  ok "no evidence -> create-release refuses, nothing staged"
else bad "no evidence: rc=$rc, output dir exists=$([[ -e $T/o1 ]] && echo yes || echo no)"; sed 's/^/        /' "$T/cr.out"; fi

run_cr "$T/o2" --evidence-dir "$EV"; rc=$?
[[ $rc -ne 0 && ! -e "$T/o2" ]] && grep -q -- '--release LABEL is required' "$T/cr.out" \
  && ok "no --release -> refused" || bad "no --release: rc=$rc"

cp "$HERE/must-fail/unsigned-ahmad.gate.txt" "$EV/$REL.gate.txt"
run_cr "$T/o3" --release "$REL" --evidence-dir "$EV"; rc=$?
[[ $rc -ne 0 && ! -e "$T/o3" ]] && grep -q "signoff_ahmad is 'PENDING'" "$T/cr.out" \
  && ok "unsigned Ahmad -> create-release refuses and names it" || { bad "unsigned ahmad: rc=$rc"; sed 's/^/        /' "$T/cr.out"; }

# A short / empty override reason is not an override.
run_cr "$T/o4" --release "$REL" --evidence-dir "$EV" --override-gate "x"; rc=$?
[[ $rc -ne 0 && ! -e "$T/o4" ]] && ok "override with a one-letter reason -> refused" || bad "short override accepted: rc=$rc"
run_cr "$T/o4b" --release "$REL" --evidence-dir "$EV" --override-gate ""; rc=$?
[[ $rc -ne 0 && ! -e "$T/o4b" ]] && ok "override with an empty reason -> refused" || bad "empty override accepted: rc=$rc"

run_cr "$T/o5" --release "$REL" --evidence-dir "$EV" --override-gate "Ramin and Ahmad signed by phone, relayed 2026-11-17"; rc=$?
if [[ $rc -eq 0 && -f "$T/o5/${IMGNAME%.img.xz}_release.tar.gz" ]] && grep -q '^gate_override=.*Ramin and Ahmad signed by phone' "$EV/$REL.gate.txt" \
   && grep -q 'RELEASE GATE OVERRIDDEN' "$T/cr.out"; then
  ok "override with a written reason -> released, loud, reason stored in the evidence"
else bad "override with reason: rc=$rc"; sed 's/^/        /' "$T/cr.out"; fi

cp "$HERE/must-fail/sha-mismatch.gate.txt" "$EV/$REL.gate.txt"
run_cr "$T/o6" --release "$REL" --evidence-dir "$EV"; rc=$?
[[ $rc -ne 0 && ! -e "$T/o6" ]] && grep -q 'image_sha256 mismatch' "$T/cr.out" \
  && ok "evidence for another sha256 -> refused" || bad "sha mismatch: rc=$rc"

cp "$HERE/must-fail/run-stopped-at-step-10.gate.txt" "$EV/$REL.gate.txt"
run_cr "$T/o7" --release "$REL" --evidence-dir "$EV"; rc=$?
[[ $rc -ne 0 && ! -e "$T/o7" ]] && ok "run stopped at step 10 (the 2026-11-13 case) -> refused" || bad "step-10 case: rc=$rc"

# option B end to end: complete evidence minus ONE vccio5 field -> create-release refuses.
for k in ${GA_GATE_VCCIO5_FIELDS:-}; do
  sed "/^$k=/d" "$HERE/must-pass/complete-rc2.gate.txt" > "$EV/$REL.gate.txt"
  run_cr "$T/ob-$k" --release "$REL" --evidence-dir "$EV"; rc=$?
  [[ $rc -ne 0 && ! -e "$T/ob-$k" ]] && grep -q "$k is missing" "$T/cr.out" \
    && ok "evidence without $k -> create-release refuses and names it" || { bad "no $k: rc=$rc"; sed 's/^/        /' "$T/cr.out"; }
done

cp "$HERE/must-pass/complete-rc2.gate.txt" "$EV/$REL.gate.txt"
run_cr "$T/o8" --release "$REL" --evidence-dir "$EV"; rc=$?
if [[ $rc -eq 0 && -f "$T/o8/${IMGNAME%.img.xz}_release.tar.gz" ]] && grep -q 'gate evidence complete' "$T/cr.out"; then
  ok "complete evidence -> create-release releases"
else bad "complete evidence: rc=$rc"; sed 's/^/        /' "$T/cr.out"; fi

# Evidence for rc2 must not release a different label.
run_cr "$T/o9" --release BOSv1.6.1-rc3 --evidence-dir "$EV"; rc=$?
[[ $rc -ne 0 && ! -e "$T/o9" ]] && ok "rc2 evidence does not release rc3" || bad "rc3 released on rc2 evidence: rc=$rc"

# --- --board (Odoo #2176 B3): the board picks the image, never "newest of any board" ---
echo "== create-release.sh --board (mixed images directory, live script)"
MIX="$T/mix"; mkdir -p "$MIX/images"
cp "$IMG" "$MIX/images/$IMGNAME"                                   # iHost 18.4.1.6, older
DIMG=bos_dsgw210-18.4.1.9_prod_20261218100000.img.xz              # DSGW, newer version AND timestamp
printf 'ga-release-gate-fixture-dsgw-v1' > "$MIX/images/$DIMG"
printf 'gaos_release_dsgw210: BOSv1.6.3-rc1  # fixture marker\n' > "$T/ver.yaml"
run_mix() { local out="$1"; shift; GA_VERSION_YAML="$T/ver.yaml" bash "$CR" --build-dir "$MIX" --output-dir "$out" --evidence-dir "$EV" "$@" >"$T/cr.out" 2>&1; }
picked() { sed -nE 's/^Release gate: [^ ]+ \/ ([^ ]+) <-.*/\1/p' "$T/cr.out" | head -n 1; }
run_mix "$T/b1" --release BOSv1.6.3-rc1
[[ "$(picked)" == "$IMGNAME" ]] && ok "default board ihost: mixed dir -> the iHost image, not the newer DSGW one" \
  || { bad "default board picked '$(picked)'"; sed 's/^/        /' "$T/cr.out"; }
run_mix "$T/b2" --board ihost --release BOSv1.6.3-rc1
[[ "$(picked)" == "$IMGNAME" ]] && ok "--board ihost: mixed dir -> the iHost image" || bad "--board ihost picked '$(picked)'"
run_mix "$T/b3" --board dsgw210 --release BOSv1.6.3-rc1
[[ "$(picked)" == "$DIMG" ]] && ok "--board dsgw210: mixed dir -> the DSGW image" || { bad "--board dsgw210 picked '$(picked)'"; sed 's/^/        /' "$T/cr.out"; }
run_mix "$T/b4" --board dsgw210 --release BOSv1.6.3-rc2; rc=$?
[[ $rc -ne 0 && ! -e "$T/b4" ]] && grep -q 'is not the dsgw210 marker' "$T/cr.out" \
  && ok "--board dsgw210 with a label that is not the DSGW marker -> refused" || { bad "dsgw wrong label: rc=$rc"; sed 's/^/        /' "$T/cr.out"; }
run_mix "$T/b5" --board tinker --release BOSv1.6.3-rc1; rc=$?
[[ $rc -ne 0 && ! -e "$T/b5" ]] && grep -q -- '--board must be ihost or dsgw210' "$T/cr.out" \
  && ok "unknown board -> refused" || bad "unknown board: rc=$rc"
GA_VERSION_YAML="$T/ver.yaml" bash "$CR" --build-dir "$BUILD" --output-dir "$T/b6" --evidence-dir "$EV" --board dsgw210 --release BOSv1.6.3-rc1 >"$T/cr.out" 2>&1; rc=$?
[[ $rc -ne 0 && ! -e "$T/b6" ]] && grep -q 'No bos_dsgw210-' "$T/cr.out" \
  && ok "--board dsgw210 with only an iHost image -> refused, the iHost image is not used" || { bad "dsgw no image: rc=$rc"; sed 's/^/        /' "$T/cr.out"; }
printf 'release_line: "1.6"\n' > "$T/nomarker.yaml"
GA_VERSION_YAML="$T/nomarker.yaml" bash "$CR" --build-dir "$MIX" --output-dir "$T/b7" --evidence-dir "$EV" --board dsgw210 --release BOSv1.6.3-rc1 >"$T/cr.out" 2>&1; rc=$?
[[ $rc -ne 0 && ! -e "$T/b7" ]] && grep -q 'has no gaos_release_dsgw210 marker' "$T/cr.out" \
  && ok "--board dsgw210 and no DSGW marker -> refused" || bad "no marker: rc=$rc"

# --- DSGW-210 gate (Odoo #2176 B2): its own keys, bound to its own image ---------------
echo "== gate function, board dsgw210: must-fail fixtures (each refused for its OWN reason)"
DIMGF="$T/dsgwimg/bos_dsgw210-18.4.1.9_prod_20261218100000.img.xz"; mkdir -p "$T/dsgwimg"
printf 'ga-release-gate-fixture-dsgw-v1' > "$DIMGF"
DPINNED=6a7cac96431a3187a9867855c823dece496045bef509d6bacb506d84c9ece9c3
[[ "$(sha256sum "$DIMGF" | cut -d' ' -f1)" == "$DPINNED" ]] || { echo "FAIL: DSGW fixture image hash drifted from the pinned constant" >&2; exit 1; }
DREL=BOSv1.6.3-rc1
n=0
for f in "$HERE"/dsgw/must-fail/*.gate.txt; do
  [[ -f "$f" ]] || continue; n=$((n + 1))
  want="$(sed -n 's/^# EXPECT: //p' "$f" | head -n 1)"
  out="$(ga_release_gate_check "$f" "$DREL" "$DIMGF" dsgw210)"; rc=$?
  if [[ -z "$want" ]]; then bad "dsgw/$(basename "$f"): fixture has no '# EXPECT:' line"
  elif [[ $rc -ne 0 && "$out" == *"$want"* ]]; then ok "dsgw/$(basename "$f") -> refused: $want"
  else bad "dsgw/$(basename "$f"): rc=$rc, wanted refusal containing '$want', got: $out"; fi
done
[[ $n -ge 10 ]] || bad "only $n DSGW must-fail fixtures found (zero-coverage guard)"
n=0
for f in "$HERE"/dsgw/must-pass/*.gate.txt; do
  [[ -f "$f" ]] || continue; n=$((n + 1))
  out="$(ga_release_gate_check "$f" "$DREL" "$DIMGF" dsgw210)"; rc=$?
  [[ $rc -eq 0 ]] && ok "dsgw/$(basename "$f") -> passes" || bad "dsgw/$(basename "$f") refused: $out"
done
[[ $n -ge 1 ]] || bad "no DSGW must-pass fixture (zero-coverage guard)"
DOK="$HERE/dsgw/must-pass/complete-dsgw-rc1.gate.txt"
out="$(ga_release_gate_check "$DOK" "$DREL" "$DIMGF")"; rc=$?
[[ $rc -ne 0 && "$out" == *"is not an iHost image"* ]] && ok "DSGW image WITHOUT the board -> refused (board-less = iHost only)" || bad "dsgw image board-less: rc=$rc $out"
cat "$HERE/must-pass/complete-rc2.gate.txt" > "$T/dk31.txt"; sed -i "s/^image=.*/image=$(basename "$DIMGF")/; s/^image_sha256=.*/image_sha256=$DPINNED/; s/^release=.*/release=$DREL/" "$T/dk31.txt"
out="$(ga_release_gate_check "$T/dk31.txt" "$DREL" "$DIMGF")"; rc=$?
[[ $rc -ne 0 && "$out" == *"is not an iHost image"* ]] && ok "DSGW image + complete K31 evidence, board-less -> refused (review finding 1)" || bad "dsgw k31 board-less: rc=$rc $out"
out="$(ga_release_gate_check "$DOK" "$DREL" "$DIMGF" ihost)"; rc=$?
[[ $rc -ne 0 && "$out" == *"is not an iHost image"* ]] && ok "board ihost with a DSGW image -> refused" || bad "ihost board dsgw image: rc=$rc $out"
out="$(ga_release_gate_check "$HERE/must-pass/complete-rc2.gate.txt" "$REL" "$IMG" dsgw210)"; rc=$?
[[ $rc -ne 0 && "$out" == *"is not a DSGW-210 image"* ]] && ok "board dsgw210 with an iHost image -> refused" || bad "dsgw board ihost image: rc=$rc $out"
out="$(ga_release_gate_check "$DOK" "$DREL" "$DIMGF" tinker)"; rc=$?
[[ $rc -ne 0 && "$out" == *"unknown board 'tinker'"* ]] && ok "unknown board -> refused" || bad "unknown board: rc=$rc $out"
out="$(ga_release_gate_check "$HERE/must-pass/complete-rc2.gate.txt" "$REL" "$IMG" ihost)"; rc=$?
[[ $rc -eq 0 ]] && ok "board ihost: complete iHost evidence still passes" || bad "ihost board complete refused: $out"

echo "== create-release.sh --board dsgw210 end to end (live script, fake DSGW image)"
cp "$DOK" "$EV/$DREL.gate.txt"; echo '{"bomFormat":"CycloneDX"}' > "$MIX/images/sbom-cyclonedx.json"   # a _prod_ image needs its SBOM (#772)
GA_VERSION_YAML="$T/ver.yaml" bash "$CR" --build-dir "$MIX" --output-dir "$T/d1" --evidence-dir "$EV" --board dsgw210 --release "$DREL" >"$T/cr.out" 2>&1; rc=$?
if [[ $rc -eq 0 && -f "$T/d1/bos_dsgw210-18.4.1.9_prod_20261218100000_release.tar.gz" ]] && grep -q 'gate evidence complete' "$T/cr.out"; then
  ok "complete DSGW evidence -> create-release --board dsgw210 releases the DSGW image"
else bad "dsgw e2e: rc=$rc"; sed 's/^/        /' "$T/cr.out"; fi
cp "$HERE/dsgw/must-fail/k31-keys-only.gate.txt" "$EV/$DREL.gate.txt"
GA_VERSION_YAML="$T/ver.yaml" bash "$CR" --build-dir "$MIX" --output-dir "$T/d2" --evidence-dir "$EV" --board dsgw210 --release "$DREL" >"$T/cr.out" 2>&1; rc=$?
[[ $rc -ne 0 && ! -e "$T/d2" ]] && grep -q 'dsgw_fresh_flash is missing' "$T/cr.out" \
  && ok "K31 keys only -> create-release --board dsgw210 refuses and names the DSGW key" || { bad "dsgw k31-only e2e: rc=$rc"; sed 's/^/        /' "$T/cr.out"; }
rm -f "$EV/$DREL.gate.txt"

# --- iHost golden transcript (Odoo #2176 B2): the board-aware gate must reproduce, byte for
# byte, what the gate printed for every iHost fixture x label BEFORE the board existed.
echo "== iHost golden transcript (golden-ihost.txt, recorded on the pre-board gate)"
for b in "" ihost; do
  if BOARD="$b" bash "$HERE/golden.sh" > "$T/golden.out" 2>"$T/golden.err" && cmp -s "$T/golden.out" "$HERE/golden-ihost.txt"; then
    ok "gate transcript identical to golden-ihost.txt (board '${b:-<none>}', $(tail -n 1 "$T/golden.out"))"
  else bad "gate transcript differs from golden-ihost.txt (board '${b:-<none>}')"; diff "$HERE/golden-ihost.txt" "$T/golden.out" | head -n 20 | sed 's/^/        /'; sed 's/^/        /' "$T/golden.err"; fi
done

echo
echo "release-evidence gate selftest: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
