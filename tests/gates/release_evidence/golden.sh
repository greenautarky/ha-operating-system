#!/usr/bin/env bash
# golden.sh - print the iHost gate transcript: ga_release_gate_check (the LIVE lib, sourced)
# for every committed fixture x a set of labels, with its exact stdout and rc.
# selftest.sh compares this output with golden-ihost.txt, which was recorded on the code
# BEFORE the board parameter (Odoo #2176 B2) existed: a change to the iHost path of the
# gate shows up as a diff here. Re-record only on a deliberate iHost gate change:
#   tests/gates/release_evidence/golden.sh > tests/gates/release_evidence/golden-ihost.txt
# BOARD (env, optional): passed as the 4th argument when set, so the board-aware gate can
# be shown to reproduce the board-less transcript for BOARD=ihost.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
# shellcheck source=../../../scripts/lib/release-gate.sh
. "$ROOT/scripts/lib/release-gate.sh"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
cd "$W" || exit 2
mkdir mf mp
cp "$HERE"/must-fail/*.gate.txt mf/; cp "$HERE"/must-pass/*.gate.txt mp/
IMG=bos_ihost-18.4.1.6_dev_20261117100010.img.xz
printf 'ga-release-gate-fixture-image-v1' > "$IMG"
n=0
for f in mf/*.gate.txt mp/*.gate.txt missing.gate.txt; do
  for rel in BOSv1.6.0-rc1 BOSv1.6.1-rc2 BOSv1.6.2 BOSv1.6.3-rc1 BOSv1.5.3 ""; do
    for variant in asis relabel; do
      ev="$f"
      if [ "$variant" = relabel ]; then
        [ -f "$f" ] && [ -n "$rel" ] || continue
        ev="${f%.gate.txt}.relabel.txt"; sed "s/^release=.*/release=$rel/" "$f" > "$ev"
      fi
      if [ -n "${BOARD:-}" ]; then out="$(ga_release_gate_check "$ev" "$rel" "$IMG" "$BOARD")"; rc=$?
      else out="$(ga_release_gate_check "$ev" "$rel" "$IMG")"; rc=$?; fi
      out="${out//"$ROOT"/<ROOT>}"
      printf '### %s %s %s rc=%s\n%s\n' "$f" "${rel:-<none>}" "$variant" "$rc" "$out"
      n=$((n + 1))
    done
  done
done
echo "### cases=$n"
[ "$n" -gt 100 ] || { echo "golden: only $n cases (zero-coverage guard)" >&2; exit 2; }
