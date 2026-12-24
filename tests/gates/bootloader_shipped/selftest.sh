#!/usr/bin/env bash
# =============================================================================
# selftest.sh — the FINISHED bundle and image carry the pinned bootloader (Odoo #1277, ADR-0047)
# =============================================================================
# check-bootloader-hash.sh looks at u-boot-rockchip.bin after the Buildroot build; this gate proves
# scripts/check-bootloader-shipped.sh, which looks at what SHIPS: the bundle manifest's [image.spl]
# sha256, spl.img inside the bundle and bytes [32 KiB, 16 MiB) of every disk image, against ONE pinned
# sha256 of spl.img per board (<board dir>/spl-img.sha256).
#   must-pass   good bundle + .img.xz, good bundle + raw .img, two images at once
#   must-fail   wrong constant; one flipped byte in the image (first, middle, last byte of the range);
#               manifest sha lying; spl.img in the bundle differs from its manifest; image shorter than 16 MiB
#   exit 2      missing bundle, missing image, missing constant file, empty / malformed constant, a bundle
#               without spl.img or without [image.spl], no unsquashfs (a missing input is never a pass)
#   live        both boards have a constant; ga_build.sh runs the check after the images are named, in
#               every mode (one linear flow), and stops the bake when it fails
#   mutations   of the live script (compares nothing, ignores the image, exit 2 -> 0, wrong offset)
# Needs: mksquashfs, unsquashfs, xz (CI installs squashfs-tools before the gates).
# -----------------------------------------------------------------------------
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
CHK="$ROOT/scripts/check-bootloader-shipped.sh"
for t in mksquashfs unsquashfs xz python3; do command -v "$t" > /dev/null || { echo "FATAL: $t is missing"; exit 1; }; done
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok(){ pass=$((pass+1)); echo "  ok    $*"; }
bad(){ fail=$((fail+1)); echo "  FAIL  $*"; }

python3 -I - "$T" <<'PYX'
import hashlib, os, random, sys
t = sys.argv[1]
r = random.Random(7)
spl = bytearray(16 * 1024 * 1024)
blob = r.randbytes(1536 * 1024)
spl[32768:32768 + len(blob)] = blob
open(t + "/spl.img", "wb").write(spl)
open(t + "/sha", "w").write(hashlib.sha256(spl).hexdigest())
img = bytearray(r.randbytes(20 * 1024 * 1024))     # a disk image: tables, spl at 32 KiB, partitions after 16 MiB
img[32768:16 * 1024 * 1024] = spl[32768:]
open(t + "/disk.img", "wb").write(img)
PYX
SHA="$(cat "$T/sha")"
mkbundle() {  # <out> <manifest sha|-> <spl file|-> ; a squashfs with manifest.raucm (+ spl.img)
  local out="$1" ms="$2" sp="$3" d; d="$(mktemp -d -p "$T")"
  { printf '[update]\ncompatible=x\n\n[image.rootfs]\nfilename=rootfs.img\nsha256=%s\n\n' "$(printf 'r' | sha256sum | cut -d' ' -f1)"
    [[ "$ms" == - ]] || printf '[image.spl]\nfilename=spl.img\nsha256=%s\n\n' "$ms"; } > "$d/manifest.raucm"
  [[ "$sp" == - ]] || cp "$sp" "$d/spl.img"
  mksquashfs "$d" "$out" -quiet -noappend > /dev/null 2>&1 || { echo "FATAL: mksquashfs"; exit 1; }
}
mkbundle "$T/good.raucb" "$SHA" "$T/spl.img"
xz -k -c "$T/disk.img" > "$T/good.img.xz"
printf '%s  spl.img\n' "$SHA" > "$T/exp"
run() { "$CHK" --expected "$1" --bundle "$2" --image "$3" "${@:4}" 2>&1; }

echo "== check-bootloader-shipped.sh"
out="$(run "$T/exp" "$T/good.raucb" "$T/good.img.xz")"; rc=$?
[[ $rc -eq 0 && "$out" == *"carry spl.img"* ]] && ok "good bundle + .img.xz -> exit 0" || bad "good xz: rc=$rc $out"
out="$(run "$T/exp" "$T/good.raucb" "$T/disk.img")"; rc=$?
[[ $rc -eq 0 ]] && ok "good bundle + raw .img -> exit 0" || bad "good raw: rc=$rc $out"
out="$(run "$T/exp" "$T/good.raucb" "$T/disk.img" --image "$T/good.img.xz")"; rc=$?
[[ $rc -eq 0 && "$out" == *"2 disk image"* ]] && ok "two images at once -> exit 0" || bad "two images: rc=$rc $out"
printf '%064d  spl.img\n' 1 > "$T/wrong"
out="$(run "$T/wrong" "$T/good.raucb" "$T/good.img.xz")"; rc=$?
[[ $rc -eq 1 && "$out" == *"manifest"* ]] && ok "wrong constant -> exit 1" || bad "wrong constant: rc=$rc $out"
for off in 32768 8000000 16777215; do
  python3 -I - "$T" "$off" <<'PYX'
import sys
t, off = sys.argv[1], int(sys.argv[2])
b = bytearray(open(t + "/disk.img", "rb").read()); b[off] ^= 0xFF
open(t + "/flip.img", "wb").write(b)
PYX
  xz -k -c "$T/flip.img" > "$T/flip.img.xz"
  out="$(run "$T/exp" "$T/good.raucb" "$T/flip.img.xz")"; rc=$?
  [[ $rc -eq 1 && "$out" == *"does not carry spl.img"* ]] && ok "one flipped image byte at $off (xz) -> exit 1" || bad "flip $off: rc=$rc $out"
  out="$(run "$T/exp" "$T/good.raucb" "$T/flip.img")"; rc=$?
  [[ $rc -eq 1 ]] && ok "one flipped image byte at $off (raw) -> exit 1" || bad "flip $off raw: rc=$rc"
done
python3 -I - "$T" <<'PYX'
import sys
t = sys.argv[1]
b = bytearray(open(t + "/disk.img", "rb").read()); b[16 * 1024 * 1024] ^= 0xFF; b[100] ^= 0xFF   # outside the range
open(t + "/outside.img", "wb").write(b)
PYX
out="$(run "$T/exp" "$T/good.raucb" "$T/outside.img")"; rc=$?
[[ $rc -eq 0 ]] && ok "bytes outside [32 KiB, 16 MiB) differ -> still exit 0 (not part of the claim)" || bad "outside bytes: rc=$rc $out"
mkbundle "$T/liar.raucb" "$(printf x | sha256sum | cut -d' ' -f1)" "$T/spl.img"
out="$(run "$T/exp" "$T/liar.raucb" "$T/good.img.xz")"; rc=$?
[[ $rc -eq 1 ]] && ok "manifest sha is not the pinned one -> exit 1" || bad "liar manifest: rc=$rc"
python3 -I - "$T" <<'PYX'
import sys
t = sys.argv[1]
b = bytearray(open(t + "/spl.img", "rb").read()); b[40000] ^= 1
open(t + "/spl-bad.img", "wb").write(b)
PYX
mkbundle "$T/swap.raucb" "$SHA" "$T/spl-bad.img"
out="$(run "$T/exp" "$T/swap.raucb" "$T/good.img.xz")"; rc=$?
[[ $rc -eq 1 && "$out" == *"inside"* ]] && ok "spl.img in the bundle differs from the manifest/pin -> exit 1" || bad "swapped spl: rc=$rc $out"
head -c 10000000 "$T/disk.img" > "$T/short.img"
out="$(run "$T/exp" "$T/good.raucb" "$T/short.img")"; rc=$?
[[ $rc -eq 2 ]] && ok "image shorter than 16 MiB -> exit 2" || bad "short image: rc=$rc"

echo "== missing input is never a pass (exit 2)"
chk2() { local label="$1"; shift; "$CHK" "$@" > "$T/o" 2>&1; local r=$?; [[ $r -eq 2 ]] && ok "$label -> exit 2" || bad "$label: rc=$r $(head -c 200 "$T/o")"; }
chk2 "missing bundle" --expected "$T/exp" --bundle "$T/nope.raucb" --image "$T/good.img.xz"
chk2 "missing image" --expected "$T/exp" --bundle "$T/good.raucb" --image "$T/nope.img.xz"
chk2 "missing constant file" --expected "$T/nope" --bundle "$T/good.raucb" --image "$T/good.img.xz"
: > "$T/empty"; chk2 "empty constant file" --expected "$T/empty" --bundle "$T/good.raucb" --image "$T/good.img.xz"
printf 'zz  spl.img\n' > "$T/junk"; chk2 "malformed constant" --expected "$T/junk" --bundle "$T/good.raucb" --image "$T/good.img.xz"
mkbundle "$T/nospl.raucb" "$SHA" -; chk2 "bundle without spl.img" --expected "$T/exp" --bundle "$T/nospl.raucb" --image "$T/good.img.xz"
mkbundle "$T/nosec.raucb" - "$T/spl.img"; chk2 "bundle manifest without [image.spl]" --expected "$T/exp" --bundle "$T/nosec.raucb" --image "$T/good.img.xz"
head -c 5000 /dev/urandom > "$T/notasquash"; chk2 "bundle that is not a squashfs" --expected "$T/exp" --bundle "$T/notasquash" --image "$T/good.img.xz"
chk2 "no image argument" --expected "$T/exp" --bundle "$T/good.raucb"
chk2 "unsquashfs not found" --expected "$T/exp" --bundle "$T/good.raucb" --image "$T/good.img.xz" --unsquashfs "$T/no-such-unsquashfs"

echo "== the live constants and the build wiring"
for b in buildroot-ihost/board/sonoff/ihost buildroot-dsgw210/board/dusun/dsgw210; do
  f="$ROOT/$b/spl-img.sha256"
  [[ -f "$f" && "$(sed -n 's/^\([0-9a-f]\{64\}\)  spl\.img$/\1/p' "$f" | wc -l)" -eq 1 ]] && ok "$b/spl-img.sha256 holds one sha256 line" || bad "$b/spl-img.sha256 missing or malformed"
done
GB="$ROOT/scripts/ga_build.sh"
lren="$(grep -n 'log_build_step "Rename images"' "$GB" | head -1 | cut -d: -f1)"
lchk="$(grep -n 'check-bootloader-shipped.sh' "$GB" | head -1 | cut -d: -f1)"
lprov="$(grep -n 'log_build_step "Create provisioning image"' "$GB" | head -1 | cut -d: -f1)"
[[ -n "$lren" && -n "$lchk" && "$lren" -lt "$lchk" ]] && ok "ga_build.sh: Rename images (line $lren) < shipped-bootloader check ($lchk), a linear flow that every mode runs" || bad "wiring: rename=$lren check=$lchk"
[[ -n "$lprov" && "$(grep -c 'check-bootloader-shipped.sh' "$GB")" -ge 2 ]] && ok "the provisioning image is checked too (when it is made)" || bad "provisioning image not checked"
grep -q 'PIPESTATUS\[0\]}" -eq 0 \]\] || { echo "ERROR: the shipped bootloader check failed' "$GB" && ok "ga_build.sh stops the bake when the check fails" || bad "ga_build.sh ignores the check's exit code"

echo "== mutations of the live script"
mut() {  # <label> <sed> <scenario: wrongconst|flip|missing>
  sed -E "$2" "$CHK" > "$T/chk.m"; chmod +x "$T/chk.m"
  if cmp -s "$CHK" "$T/chk.m"; then bad "mutation $1: dead"; return; fi
  local r
  case "$3" in
    wrongconst) "$T/chk.m" --expected "$T/wrong" --bundle "$T/good.raucb" --image "$T/good.img.xz" > /dev/null 2>&1; r=$?; [[ $r -eq 1 ]] && bad "mutation $1 NOT caught" || ok "mutation $1: caught (rc $r)" ;;
    flip) "$T/chk.m" --expected "$T/exp" --bundle "$T/good.raucb" --image "$T/flip.img" > /dev/null 2>&1; r=$?; [[ $r -eq 1 ]] && bad "mutation $1 NOT caught" || ok "mutation $1: caught (rc $r)" ;;
    liar) "$T/chk.m" --expected "$T/exp" --bundle "$T/liar.raucb" --image "$T/good.img.xz" > /dev/null 2>&1; r=$?; [[ $r -eq 1 ]] && bad "mutation $1 NOT caught" || ok "mutation $1: caught (rc $r)" ;;
    good) "$T/chk.m" --expected "$T/exp" --bundle "$T/good.raucb" --image "$T/good.img.xz" > /dev/null 2>&1; r=$?; [[ $r -eq 0 ]] && bad "mutation $1 NOT caught" || ok "mutation $1: caught (rc $r, a good set is refused)" ;;
    missing) "$T/chk.m" --expected "$T/exp" --bundle "$T/nope.raucb" --image "$T/good.img.xz" > /dev/null 2>&1; r=$?; [[ $r -eq 2 ]] && bad "mutation $1 NOT caught" || ok "mutation $1: caught (rc $r)" ;;
  esac
}
mut manifest-not-compared 's/if \[\[ "\$msha" != "\$want" \]\]; then/if false; then/' liar
mut image-ignored 's/if ! cmp -s -i 32768 "\$T\/head" "\$T\/x\/spl.img" 32768; then/if false; then/' flip
mut wrong-offset 's/cmp -s -i 32768 "\$T\/head" "\$T\/x\/spl.img" 32768/cmp -s -i 0 "$T\/head" "$T\/x\/spl.img" 0/' good
mut exit-2-becomes-0 's/^die\(\) \{ echo "check-bootloader-shipped: \$\*" >&2; exit 2; \}/die() { echo "$*" >\&2; exit 0; }/' missing
echo "bootloader_shipped: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
