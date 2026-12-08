#!/bin/sh
# ota_delta/selftest.sh - the LIVE ga-delta-apply (ADR-0056 prototype) on file
# "slots": a good patch is accepted; every way to get a wrong slot is refused
# with its own exit code; mutants of the live script each turn exactly their
# case red. Needs xdelta3. Exit 0 green, 1 a verdict failed, 2 could not check.
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
LIVE="$ROOT/buildroot-external/ota/delta/ga-delta-apply"
command -v xdelta3 >/dev/null || { echo "ERROR (could not check): xdelta3 not installed"; exit 2; }
[ -x "$LIVE" ] || { echo "ERROR (could not check): $LIVE"; exit 2; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); echo "  ok    $1"; }
bad() { fail=$((fail+1)); echo "  FAIL  $1"; }

# a 6 MiB "release" and its successor: one region changed, one inserted; the
# base slot is larger than its image (leftover bytes of an older release)
head -c 6291456 /dev/urandom > "$W/from.img"
{ head -c 2000000 "$W/from.img"; head -c 300000 /dev/urandom; tail -c +2000001 "$W/from.img" | head -c 3000000; head -c 150000 /dev/urandom; tail -c +5000001 "$W/from.img"; } > "$W/to.img"
FS=$(stat -c%s "$W/from.img"); TS=$(stat -c%s "$W/to.img")
FSHA=$(sha256sum "$W/from.img" | cut -d' ' -f1); TSHA=$(sha256sum "$W/to.img" | cut -d' ' -f1)
xdelta3 -9 -B 16777216 -e -s "$W/from.img" "$W/to.img" "$W/good.xd3" || { echo "ERROR: encode"; exit 2; }
cp "$W/good.xd3" "$W/flip.xd3"; printf '\377' | dd of="$W/flip.xd3" bs=1 seek=$(( $(stat -c%s "$W/flip.xd3") / 2 )) conv=notrunc 2>/dev/null
head -c $(( $(stat -c%s "$W/good.xd3") - 100 )) "$W/good.xd3" > "$W/short.xd3"
printf '#!/bin/sh\n# decodes, then damages the result and still says 0\nxdelta3 "$@" || exit $?\neval t=\\${$#}; printf X | dd of="$t" bs=1 seek=4096 conv=notrunc 2>/dev/null; exit 0\n' > "$W/liar"; chmod +x "$W/liar"

slot() { { cat "$W/from.img"; head -c 1048576 /dev/urandom; } > "$W/base.slot"; head -c 8388608 /dev/urandom > "$W/target.slot"; }
run() { # run SCRIPT PATCH [extra args] -> rc in $RC, output in $W/out
    _s=$1; _p=$2; shift 2
    sh "$_s" --base "$W/base.slot" --base-size "$FS" --base-sha "$FSHA" --patch "$_p" \
        --target "$W/target.slot" --target-size "$TS" --target-sha "$TSHA" "$@" > "$W/out" 2>&1
    RC=$?
}
target_ok() { [ "$(head -c "$TS" "$W/target.slot" | sha256sum | cut -d' ' -f1)" = "$TSHA" ]; }
case_() { # case_ NAME WANT_RC SCRIPT PATCH [setup] [args]
    _n=$1; _w=$2; _s=$3; _p=$4; _setup=${5:-:}; shift 4; [ $# -gt 0 ] && shift
    slot; eval "$_setup"; before=$(sha256sum "$W/target.slot" | cut -d' ' -f1)
    run "$_s" "$_p" "$@"
    if [ "$RC" = "$_w" ]; then
        if [ "$_w" = 0 ] && ! target_ok; then echo "BAD"; return 1; fi
        if [ "$_w" = 10 ] && [ "$(sha256sum "$W/target.slot" | cut -d' ' -f1)" != "$before" ]; then echo "WROTE"; return 1; fi
        echo "OK"; return 0
    fi
    echo "RC=$RC"; return 1
}
check() { # check NAME WANT SCRIPT PATCH [setup] [args]
    r=$(case_ "$@"); [ "$r" = OK ] && ok "$1 (rc $2)" || bad "$1: want rc $2, got $r ($(tail -1 "$W/out"))"
}
echo "ga-delta-apply (live):"
check "good patch, base slot with leftover bytes -> accepted, target = image" 0 "$LIVE" "$W/good.xd3"
check "base differs by one byte -> refused, NOTHING written" 10 "$LIVE" "$W/good.xd3" 'printf Z | dd of="$W/base.slot" bs=1 seek=3000000 conv=notrunc 2>/dev/null'
check "one byte of the patch flipped -> refused" 11 "$LIVE" "$W/flip.xd3"
check "truncated patch -> refused" 11 "$LIVE" "$W/short.xd3"
check "decoder says 0 but the result is wrong -> refused by the read-back" 12 "$LIVE" "$W/good.xd3" ':' --decoder "$W/liar"
r=$(sh "$LIVE" --base x 2>&1; echo "rc=$?"); case "$r" in *rc=2) ok "missing arguments -> usage error (rc 2)" ;; *) bad "missing arguments: $r" ;; esac

echo "mutants (each must turn exactly its case red):"
mut() { # mut NAME OLD NEW CASE_NAME WANT PATCH [setup] [args]
    _m=$1; _o=$2; _nw=$3; shift 3
    python3 -I - "$LIVE" "$W/m.sh" "$_o" "$_nw" <<'PY' || { bad "$_m: mutation target not found"; return; }
import sys
s=open(sys.argv[1]).read(); o,n=sys.argv[3],sys.argv[4]
if s.count(o)!=1: sys.exit(1)
open(sys.argv[2],"w").write(s.replace(o,n))
PY
    _c=$1; _w=$2; _p=$3; _setup=${4:-:}; shift 3; [ $# -gt 0 ] && shift
    r=$(case_ "$_c" "$_w" "$W/m.sh" "$_p" "$_setup" "$@")
    [ "$r" != OK ] && ok "$_m: red on '$_c' ($r)" || bad "$_m: mutant still passes '$_c'"
    # the mutant must break ONLY its case (not applicable when its case is the good one)
    [ "$_c" = "good patch" ] && return
    r=$(case_ good 0 "$W/m.sh" "$W/good.xd3"); [ "$r" = OK ] && ok "$_m: the good case stays green" || bad "$_m: broke the good case ($r)"
}
mut "no base check" 'if [ "$have" != "$BASE_SHA" ]; then' 'if false; then' "base differs" 10 "$W/good.xd3" 'printf Z | dd of="$W/base.slot" bs=1 seek=3000000 conv=notrunc 2>/dev/null'
mut "no read-back" 'if [ "$got" != "$TARGET_SHA" ]; then' 'if false; then' "lying decoder" 12 "$W/good.xd3" ':' --decoder "$W/liar"
mut "partition size instead of image size" 'have=$(sha_of "$BASE" "$BASE_SIZE")' 'have=$(sha256sum < "$BASE" | cut -d" " -f1)' "good patch" 0 "$W/good.xd3"

echo "--- ota_delta selftest: $pass passed, $fail failed ---"
[ "$fail" = 0 ] && [ "$pass" -ge 11 ]
