#!/usr/bin/env bash
# selftest.sh - Go module floors name each module once (Thomas 2026-12-16).
# NetBird's floor list is go-modfloor.mk + go-modfloor-netbird.mk; both named
# go.opentelemetry.io/otel (1.41.0 / 1.44.0), and `go get` refuses two versions of one module.
# scripts/go-modbump.sh now keeps the highest floor per module (hook_selftest MH-5); this gate
# keeps the floor FILES clean:
#   GF-01  a module appears at most once in one floor file
#   GF-02  an override file (go-modfloor-netbird.mk) may only RAISE a global floor - an equal
#          or lower override is dead or a silent downgrade
# Reads the LIVE files; zero floor lines FAILS. Must-flag cases are mutations of them.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
G="${G:-$ROOT/buildroot-external/go-modfloor.mk}"; N="${N:-$ROOT/buildroot-external/go-modfloor-netbird.mk}"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
fails=0; n=0
check() { # check <global> <override> -> first violated rule, or OK
  python3 -I - "$1" "$2" <<'PY'
import re, sys
def floors(p):
    out = []
    for l in open(p):
        m = re.match(r'^GA_GO_MODFLOOR\s*\+?=\s*([^\s@]+)@v(\d+(?:\.\d+)*)\s*$', l)
        if m: out.append((m.group(1), tuple(int(x) for x in m.group(2).split("."))))
    return out
g, o = floors(sys.argv[1]), floors(sys.argv[2])
if not g or not o: print("GF-00 no floor lines found"); sys.exit()
for name, fl in (("global", g), ("override", o)):
    seen = set()
    for mod, _ in fl:
        if mod in seen: print("GF-01 %s twice in the %s floor file" % (mod, name)); sys.exit()
        seen.add(mod)
gd = dict(g)
for mod, v in o:
    if mod in gd and v <= gd[mod]:
        print("GF-02 override %s %s does not raise the global %s" % (mod, ".".join(map(str, v)), ".".join(map(str, gd[mod])))); sys.exit()
print("OK")
PY
}
expect() { n=$((n+1)); local got; got="$(check "$2" "$3")"
  if [[ "$got" == "$1"* ]]; then echo "  ok    $4 ($got)"; else echo "  FAIL  $4: want $1, got '$got'"; fails=$((fails+1)); fi; }
mut() { sed -E "$2" "$1" > "$3"; cmp -s "$1" "$3" && { echo "  FAIL  mutation had no effect: $2"; fails=$((fails+1)); }; return 0; }
expect OK "$G" "$N" "must-pass: the live floor files"
{ cat "$G"; grep -m1 '^GA_GO_MODFLOOR' "$G"; } > "$W/g-dup"; expect GF-01 "$W/g-dup" "$N" "must-flag: a module twice in the global file"
{ cat "$N"; grep -m1 '^GA_GO_MODFLOOR' "$N"; } > "$W/n-dup"; expect GF-01 "$G" "$W/n-dup" "must-flag: a module twice in the override file"
mut "$N" 's#(go.opentelemetry.io/otel@v)1\.44\.0#\11.40.0#' "$W/n-low"; expect GF-02 "$G" "$W/n-low" "must-flag: override lowers otel below the global floor"
mut "$N" 's#(go.opentelemetry.io/otel@v)1\.44\.0#\11.41.0#' "$W/n-eq"; expect GF-02 "$G" "$W/n-eq" "must-flag: override equal to the global floor (dead line)"
: > "$W/empty"; expect GF-00 "$G" "$W/empty" "must-flag: no floor lines"
echo "go_modfloor_dupes: $n checks, $fails failed"
[[ "$fails" == 0 ]]
