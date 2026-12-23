#!/usr/bin/env bash
# selftest.sh - every file of the iHost rootfs overlay is accounted for on the DSGW-210.
# The DSGW image was ported carefully where values came from ga-board.conf, but everything
# that lived only under buildroot-ihost/ was silently missing (Bluetooth consent gate,
# 30 s watchdog, Wi-Fi recovery - gap analysis 2026-12-14, Odoo #2176). This gate makes a
# NEW iHost-only file a decision: a row in ihost_only.tsv saying what the DSGW has instead.
#   OP-01  every iHost overlay file has a DSGW file at the same path, or exactly one row
#   OP-02  no row for a file that is not (or no longer) iHost-only - the table stays true
#   OP-03  kind is counterpart=<path> | ihost-only | gap, with a reason; a counterpart exists
# Zero iHost overlay files FAILS. Rows of kind "gap" are listed on every run (loud).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
IH="${IH:-$ROOT/buildroot-ihost/rootfs-overlay}"
DS="${DS:-$ROOT/buildroot-dsgw210/board/dusun/dsgw210/rootfs-overlay}"
TSV="${TSV:-$(dirname "${BASH_SOURCE[0]}")/ihost_only.tsv}"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fails=0; n=0
check() { # check <ihost overlay> <dsgw overlay> <tsv> -> first violated rule, or OK
  python3 -I - "$1" "$2" "$3" <<'PY'
import os, sys
ih, ds, tsv = sys.argv[1:4]
def files(root):
    out = set()
    for d, _, fs in os.walk(root):
        for f in fs: out.add(os.path.relpath(os.path.join(d, f), root))
    return out
I, D = files(ih), files(ds)
if not I: print("OP-00 no iHost overlay files"); sys.exit()
rows = {}
for ln in open(tsv):
    if not ln.strip() or ln.startswith("#"): continue
    p = ln.rstrip("\n").split("\t")
    if len(p) != 3 or not p[2].strip(): print("OP-03 malformed row: %r" % ln.strip()); sys.exit()
    if p[0] in rows: print("OP-01 two rows for %s" % p[0]); sys.exit()
    rows[p[0]] = (p[1], p[2])
for f in sorted(I - D):
    if f not in rows: print("OP-01 iHost-only file without a row: %s" % f); sys.exit()
for f, (kind, _) in sorted(rows.items()):
    if f not in I or f in D: print("OP-02 stale row (not an iHost-only file): %s" % f); sys.exit()
    if kind.startswith("counterpart="):
        if kind[len("counterpart="):] not in D: print("OP-03 counterpart missing on the DSGW: %s" % kind); sys.exit()
    elif kind not in ("ihost-only", "gap"): print("OP-03 bad kind %r for %s" % (kind, f)); sys.exit()
print("OK")
PY
}
expect() { n=$((n+1)); local got; got="$(check "$2" "$3" "$4")"
  if [[ "$got" == "$1"* ]]; then echo "  ok    $5 ($got)"; else echo "  FAIL  $5: want $1, got '$got'"; fails=$((fails+1)); fi; }
expect OK "$IH" "$DS" "$TSV" "must-pass: the live overlays and the reviewed table"
mkdir -p "$W/ih"; cp -a "$IH/." "$W/ih/"; mkdir -p "$W/ih/usr/sbin"; : > "$W/ih/usr/sbin/ga-new-ihost-thing"
expect OP-01 "$W/ih" "$DS" "$TSV" "must-flag: a new iHost-only file without a row"
{ cat "$TSV"; printf 'usr/sbin/gone\tihost-only\tremoved long ago\n'; } > "$W/t1"
expect OP-02 "$IH" "$DS" "$W/t1" "must-flag: a stale row"
sed -E 's#^(etc/systemd/journald.conf.d/ihost.conf\t)counterpart=[^\t]*#\1counterpart=etc/nowhere.conf#' "$TSV" > "$W/t2"
expect OP-03 "$IH" "$DS" "$W/t2" "must-flag: a counterpart that does not exist"
sed -E 's#^(data/tee\t)ihost-only\t.*#\1ihost-only\t #' "$TSV" > "$W/t3"
expect OP-03 "$IH" "$DS" "$W/t3" "must-flag: a row without a reason"
for m in t2 t3; do cmp -s "$TSV" "$W/$m" && { echo "  FAIL  mutation $m had no effect"; fails=$((fails+1)); }; done
mkdir -p "$W/empty"; expect OP-00 "$W/empty" "$DS" "$TSV" "must-flag: no iHost overlay found"
echo "gaps (iHost has it, the DSGW does not yet - decide or port):"
grep -P '^[^#][^\t]*\tgap\t' "$TSV" | cut -f1,3 | sed 's/^/    /'
echo "board_overlay_parity: $n checks, $fails failed"
[[ "$fails" == 0 ]]
