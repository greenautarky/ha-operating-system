#!/bin/bash
# legal_info -- the LIVE scripts/lib/legal-info.sh decides: rc/final bakes fail on a failed or thin
# legal-info, dev bakes warn loudly. Plus reachability: ga_build.sh sources the lib, calls the verdict
# inside archive_legal_info and stops the bake when it fails. Fail closed if anything is not found.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"; LIB="$ROOT/scripts/lib/legal-info.sh"; GB="$ROOT/scripts/ga_build.sh"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT; pass=0; fail=0
ok() { echo "  ok    $1"; pass=$((pass+1)); }; bad() { echo "  FAIL  $1"; fail=$((fail+1)); }
[ -f "$LIB" ] || { echo "FAIL: $LIB not found"; exit 1; }
# shellcheck source=../../../scripts/lib/legal-info.sh
. "$LIB"; declare -F ga_legal_info_verdict >/dev/null || { echo "FAIL: ga_legal_info_verdict not defined by the live lib"; exit 1; }
man() { { echo '"PACKAGE","VERSION","LICENSE"'; for i in $(seq 1 "$1"); do echo "\"p$i\",\"1\",\"MIT\""; done; } > "$W/m$1.csv"; echo "$W/m$1.csv"; }
GOOD=$(man 113); THIN=$(man 2)   # 113 = DSGW legal-info 2026-12-01; 2 = the archive shipped from 2026-11-12 on
v() { ga_legal_info_verdict "$1" "$2" "$3" > "$W/out" 2>&1; echo $?; }
must() { local want="$1" name="$2"; shift 2; local got; got=$(v "$@"); [ "$got" = "$want" ] && ok "$name (rc=$got)" || { bad "$name: rc=$got want $want: $(head -2 "$W/out" | tr '\n' ' ')"; }; }
echo "--- must-fail (the bake stops)"
must 1 "rc bake, make legal-info failed (the dev19 GPL-2.0 hash case)" BOSv1.6.2-rc1 2 "$W/none.csv"
must 1 "final bake, make legal-info failed" BOSv1.6.2 2 "$W/none.csv"
must 1 "rc bake, legal-info 'succeeded' with 2 packages (the 2026-11-12 archive)" BOSv1.6.1-rc5 0 "$THIN"
must 1 "final bake, no manifest at all" BOSv1.6.1 0 "$W/none.csv"
must 1 "unrecognised label fails closed" weird-label 2 "$W/none.csv"
must 1 "a '-dev' suffix that is not -devN is not a dev bake" BOSv1.6.2-development 2 "$W/none.csv"
echo "--- must-pass"
must 0 "rc bake with a complete legal-info" BOSv1.6.2-rc1 0 "$GOOD"
must 0 "final bake with a complete legal-info" BOSv1.6.1 0 "$GOOD"
must 0 "dev bake, legal-info failed: continues" BOSv1.6.2-dev19 2 "$W/none.csv"
grep -q '^WARNING: legal-info: make legal-info failed' "$W/out" && grep -q 'rc or final bake of this tree WILL FAIL' "$W/out" && ok "the dev warning is loud and names the consequence" || bad "dev warning text: $(cat "$W/out")"
v BOSv1.6.2-rc1 2 "$W/none.csv" >/dev/null; grep -q '^ERROR: legal-info' "$W/out" && ok "an rc failure prints ERROR" || bad "rc failure text"
echo "--- reachability (live ga_build.sh)"
grep -q '^\. "\${SCRIPT_DIR}/lib/legal-info.sh"$' "$GB" && ok "ga_build.sh sources the lib" || bad "lib not sourced"
n=$(awk '/^archive_legal_info\(\) \{/,/^}/' "$GB" | grep -c 'ga_legal_info_verdict "\$GA_RELEASE" "\$_lrc" "\$legal_dir/manifest.csv" || return 1')
[ "$n" = 1 ] && ok "archive_legal_info returns 1 on a fatal verdict" || bad "verdict call in archive_legal_info: $n"
# the call stays a bare line (tests/gates/evidence_order parses it); set -e must be on there, so return 1 stops the bake
cl=$(grep -n '^archive_legal_info$' "$GB" | cut -d: -f1)
if [ -n "$cl" ] && head -n "$cl" "$GB" | grep -qE '^set -[a-z]*e' && ! head -n "$cl" "$GB" | awk '/^set -[a-z]*e/{on=1} /^set \+e/{on=0} END{exit on}'; then ok "the bake exits when archive_legal_info fails (set -e active at line $cl)"; else bad "archive_legal_info call (line ${cl:-none}) is not under set -e"; fi
! awk '/^archive_legal_info\(\) \{/,/^}/' "$GB" | grep -q 'WARN: legal-info generation failed, skipping' && ok "the old silent WARN-and-skip is gone" || bad "old WARN still there"
echo "legal_info selftest: $pass ok, $fail failed"; [ "$pass" -ge 15 ] && [ "$fail" = 0 ]
