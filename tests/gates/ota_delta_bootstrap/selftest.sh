#!/usr/bin/env bash
# Self-test: scripts/ota-delta/stage-bootstrap-slot.sh builds a 1.6.2 -> 1.6.3 DELTA BOOTSTRAP slot
# locally (Odoo #2176). REAL: rauc (signed verity bundles against a throw-away CA), unsquashfs,
# xdelta3, the real generator make-delta-bundle.sh and the real in-bundle hook. Stand-ins: the static
# ARM decoder is an ELF header + host xdelta3 behind the generator's documented GA_DELTA_* test
# overrides (as tests/ga_tests/ota_delta does; the real armv7 decoder runs in OTD-11).
# Expectations are pinned constants. Override STAGE=<script> for red proofs.
#   BS-01 layout + contents      BS-02 names are read from the bundles, never typed
#   BS-03 refusals               BS-04 no network command in the script (live text)
#   BS-05 the staged file under the full name is a delta that a device on the base accepts and any other base refuses (install-check, nothing written)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
STAGE="${STAGE:-$ROOT/scripts/ota-delta/stage-bootstrap-slot.sh}"
GEN="$ROOT/scripts/ota-delta/make-delta-bundle.sh"
for t in rauc xdelta3 unsquashfs mksquashfs openssl sha256sum python3; do command -v "$t" >/dev/null || { echo "FATAL: $t missing - nothing proven" >&2; exit 2; }; done
[[ -f "$STAGE" && -f "$GEN" ]] || { echo "FATAL: $STAGE or $GEN missing" >&2; exit 2; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
pass=0 fail=0
ok() { if eval "$2"; then pass=$((pass+1)); echo "  ok    $1"; else fail=$((fail+1)); echo "  FAIL  $1   [$2]"; fi; }
sha() { sha256sum "$1" | awk '{print $1}'; }

mkca() { mkdir -p "$1"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$2" -keyout "$1/ca.key" -out "$1/ca.pem" >/dev/null 2>&1
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$2-signer" -keyout "$1/key.pem" -out "$1/c.csr" >/dev/null 2>&1
  printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature\n' > "$1/ext"
  openssl x509 -req -in "$1/c.csr" -CA "$1/ca.pem" -CAkey "$1/ca.key" -CAcreateserial -days 2 -extfile "$1/ext" -out "$1/cert.pem" >/dev/null 2>&1; }
mkca "$W/ca" good; mkca "$W/evil" evil
python3 -I - "$W/img" <<'PY'
import os, sys, random
d = sys.argv[1]; os.makedirs(d); r = random.Random(7)
blob = lambda n: bytes(r.getrandbits(8) for _ in range(n))
def base(n):
    p = blob(65536); out = bytearray()
    while len(out) < n: out += p
    for _ in range(200):
        o = r.randrange(n - 64); out[o:o + 32] = blob(32)
    return bytes(out[:n])
def mut(b, extra):
    b = bytearray(b)
    for off in (4096, 1048576 + 77, len(b) - 9000): b[off:off + 3000] = blob(3000)
    return bytes(b) + blob(extra)
for cls, n in (("rootfs", 6 * 1048576), ("kernel", 1048576)):
    a = base(n); open(f"{d}/{cls}.OLD", "wb").write(a); open(f"{d}/{cls}.NEW", "wb").write(mut(a, 100000))
open(f"{d}/boot.NEW", "wb").write(blob(300000)); open(f"{d}/boot.OLD", "wb").write(blob(300000))
PY
printf '#!/bin/sh\nexit 0\n' > "$W/hook-target"
mkfull() {  # <OLD|NEW> <release> <version> <compatible> <outfile>
  local b="$W/full-$1-$4"; rm -rf "$b"; mkdir -p "$b"
  cp "$W/img/rootfs.$1" "$b/rootfs.img"; cp "$W/img/kernel.$1" "$b/kernel.img"; cp "$W/img/boot.$1" "$b/boot.vfat"; cp "$W/hook-target" "$b/hook"
  printf '[update]\ncompatible=%s\nversion=%s\n\n[meta.ga]\nrelease=%s\n\n[bundle]\nformat=verity\n\n[hooks]\nfilename=hook\nhooks=install-check;\n\n[image.boot]\nfilename=boot.vfat\nhooks=install;\n\n[image.kernel]\nfilename=kernel.img\n\n[image.rootfs]\nfilename=rootfs.img\n' "$4" "$3" "$2" > "$b/manifest.raucm"
  rauc bundle --cert "$W/ca/cert.pem" --key "$W/ca/key.pem" --keyring "$W/ca/ca.pem" "$b" "$5" >"$W/rb.log" 2>&1 || { cat "$W/rb.log"; echo "FATAL: rauc bundle failed" >&2; exit 2; }; }
mkdir -p "$W/in"
FROMB="$W/in/from.raucb"; TOB="$W/in/to.raucb"
mkfull OLD BOSv1.6.2 18.0.1 haos-ihost "$FROMB"; mkfull NEW BOSv1.6.3-rc4 18.0.2 haos-ihost "$TOB"
mkfull NEW BOSv1.6.3-rc4 18.0.2 haos-dsgw210 "$W/in/to-dsgw.raucb"
printf '\177ELF\001\001\001\000\000\000\000\000\000\000\000\000\002\000\050\000' > "$W/dec"; head -c 32 /dev/zero >> "$W/dec"; chmod +x "$W/dec"
printf 'armv7\t%s\naarch64\t%s\n' "$(sha "$W/dec")" "$(printf x | sha256sum | awk '{print $1}')" > "$W/pins"
printf '#!/bin/sh\nshift\nexec xdelta3 "$@"\n' > "$W/emu"; chmod +x "$W/emu"
export GA_DELTA_DECODER_PINS="$W/pins" GA_DELTA_EMU_armv7="$W/emu" GA_DELTA_EMU_aarch64="$W/emu"
cp "$W/dec" "$W/dec2"; printf 'padding' >> "$W/dec2"
COMMON=(--decoder "$W/dec" --key "$W/ca/key.pem" --cert "$W/ca/cert.pem" --keyring "$W/ca/ca.pem")
run() { bash "$STAGE" "${COMMON[@]}" "$@" > "$W/out" 2>&1; echo $? > "$W/rc"; }
rc() { cat "$W/rc"; }

echo "== BS-01 layout + contents"
O1="$W/o1"; run --from "$FROMB" --to "$TOB" --out-root "$O1" --key-class test
S="$O1/releases/18.0.2/BOSv1.6.3-rc4"; FN="haos_ihost-18.0.2.raucb"
ok "BS-01 exit 0" '[[ "$(rc)" == 0 ]]'
ok "BS-01 slot path = releases/<version of the TARGET>/<release of the TARGET>/haos_<board>-<version>.raucb" '[[ -f "$S/$FN" ]]'
ok "BS-01 the file under the full name verifies against the keyring and IS a delta (has [meta.ga-delta])" 'rauc info --keyring "$W/ca/ca.pem" "$S/$FN" >/dev/null 2>&1 && unsquashfs -cat "$S/$FN" manifest.raucm | grep -q "^\[meta.ga-delta\]"'
ok "BS-01 ...and does NOT verify against another CA" '! rauc info --keyring "$W/evil/ca.pem" "$S/$FN" >/dev/null 2>&1'
ok "BS-01 the delta is much smaller than the full bundle" '(( $(stat -c %s "$S/$FN") * 3 < $(stat -c %s "$TOB") ))'
ok "BS-01 sidecar = '<sha256>  <full name>' of the delta file" '[[ "$(cat "$S/$FN.sha256")" == "$(sha "$S/$FN")  $FN" ]]'
ok "BS-01 _full/ holds the REAL full bundle, byte-identical, with its own sidecar" 'cmp -s "$S/_full/$FN" "$TOB" && [[ "$(cat "$S/_full/$FN.sha256")" == "$(sha "$TOB")  $FN" ]]'
ok "BS-01 meta.json: payload, base, hashes, key class (pinned fields)" 'python3 -I -c "
import json,sys
m=json.load(open(sys.argv[1]))
assert m[\"payload\"]==\"delta-bootstrap\" and m[\"delta_from_release\"]==\"BOSv1.6.2\" and m[\"ga_release\"]==\"BOSv1.6.3-rc4\"
assert m[\"board\"]==\"ihost\" and m[\"haos_version\"]==\"18.0.2\" and m[\"key_class\"]==\"test\" and m[\"bundle\"]==\"haos_ihost-18.0.2.raucb\"
assert m[\"base_rootfs_sha256\"]==sys.argv[2] and m[\"full_sha256\"]==sys.argv[3] and m[\"sha256\"]==sys.argv[4]
" "$S/$FN.meta.json" "$(sha "$W/img/rootfs.OLD")" "$(sha "$TOB")" "$(sha "$S/$FN")"'
ok "BS-01 TEST-KEY-DO-NOT-PUBLISH and BOOTSTRAP-SLOT.txt are written; no other files" '[[ -f "$S/TEST-KEY-DO-NOT-PUBLISH" && -f "$S/BOOTSTRAP-SLOT.txt" ]] && [[ "$(cd "$S" && find . -type f | LC_ALL=C sort | tr "\n" " ")" == "./BOOTSTRAP-SLOT.txt ./TEST-KEY-DO-NOT-PUBLISH ./_full/$FN ./_full/$FN.sha256 ./$FN ./$FN.meta.json ./$FN.sha256 " ]]'

echo "== BS-02 names come from the bundles"
ok "BS-02 the label is the target's [meta.ga] release, the version the target's [update] version" '[[ -d "$O1/releases/18.0.2/BOSv1.6.3-rc4" && ! -d "$O1/releases/18.0.1" ]]'
run --from "$FROMB" --to "$TOB" --out-root "$W/o2" --key-class test --os-version 18.0.9
ok "BS-02 a typed --os-version that disagrees with the bundle is refused, nothing staged" '[[ "$(rc)" != 0 ]] && grep -q "the target bundle says 18.0.2" "$W/out" && [[ -z "$(find "$W/o2" -type f 2>/dev/null)" ]]'

echo "== BS-03 refusals (each: non-zero, nothing staged)"
refuse() {  # <id> <grep> <out-root> args...
  local id="$1" g="$2" o="$3"; shift 3; run "$@" --out-root "$o"
  ok "$id" '[[ "$(rc)" != 0 ]] && grep -q -- "$g" "$W/out" && [[ -z "$(find "$o" -type f 2>/dev/null)" ]]'
}
refuse "BS-03a no --key-class" "key-class is required" "$W/r1" --from "$FROMB" --to "$TOB"
refuse "BS-03b --key-class release without the go for exactly this pair" "GA_BOOTSTRAP_GO=go:BOSv1.6.2:BOSv1.6.3-rc4" "$W/r2" --from "$FROMB" --to "$TOB" --key-class release
GA_BOOTSTRAP_GO="go:BOSv1.6.2:BOSv1.6.3-rc9" refuse "BS-03c a go for ANOTHER pair does not open it" "GA_BOOTSTRAP_GO=go:BOSv1.6.2:BOSv1.6.3-rc4" "$W/r3" --from "$FROMB" --to "$TOB" --key-class release
run --from "$FROMB" --to "$TOB" --out-root "ga-newhost:/srv/ota" --key-class test
ok "BS-03d' ga-newhost:/srv/ota refused" '[[ "$(rc)" != 0 ]] && grep -q "remote spec" "$W/out"'
OTA_SERVER_PATH="$W/fakeota/releases" run --from "$FROMB" --to "$TOB" --out-root "$W/fakeota/releases/x" --key-class test
ok "BS-03e out-root inside OTA_SERVER_PATH refused" '[[ "$(rc)" != 0 ]] && grep -q "inside the OTA store" "$W/out"'
refuse "BS-03f from == to" "same release" "$W/r5" --from "$TOB" --to "$TOB" --key-class test
refuse "BS-03g different boards" "different boards" "$W/r6" --from "$FROMB" --to "$W/in/to-dsgw.raucb" --key-class test
run --from "$FROMB" --to "$TOB" --out-root "$O1" --key-class test
ok "BS-03h an existing non-empty slot is never overwritten" '[[ "$(rc)" != 0 ]] && grep -q "not empty" "$W/out" && cmp -s "$S/_full/$FN" "$TOB"'
bash "$STAGE" --decoder "$W/dec" --key "$W/evil/key.pem" --cert "$W/evil/cert.pem" --keyring "$W/evil/ca.pem" --from "$FROMB" --to "$TOB" --out-root "$W/r7" --key-class test > "$W/out" 2>&1; echo $? > "$W/rc"
ok "BS-03i inputs that do not verify against the keyring: refused" '[[ "$(rc)" != 0 ]] && grep -q "does not verify" "$W/out" && [[ -z "$(find "$W/r7" -type f 2>/dev/null)" ]]'
refuse "BS-03j a decoder that is not the pinned one: the generator refuses, nothing staged" "not the pinned" "$W/r8" --from "$FROMB" --to "$TOB" --key-class test \
  --decoder "$W/dec2"
GA_DELTA_DECODER_PINS= run --from "$FROMB" --to "$TOB" --out-root "$W/r9" --key-class test
ok "BS-03k a broken pin file: nothing staged" '[[ "$(rc)" != 0 ]] && [[ -z "$(find "$W/r9" -type f 2>/dev/null)" ]]'

echo "== BS-04 no network command in the script"
ok "BS-04 the live script text (comments stripped) has no ssh/scp/rsync/curl/wget/sftp/nc/ftp command" '! grep -v "^[[:space:]]*#" "$STAGE" | grep -E "(^|[^A-Za-z_-])(ssh|scp|rsync|curl|wget|sftp|ftp|nc|ncat)([[:space:]]|$)" >/dev/null'

echo "== BS-05 what the staged file does on a device (the shipped hook, install-check)"
X="$W/x"; mkdir -p "$X"; unsquashfs -no-progress -f -d "$X" "$S/$FN" >/dev/null 2>&1
dev() { local d="$W/dev$1"; rm -rf "$d"; mkdir -p "$d"
  { cat "$W/img/rootfs.$2"; head -c 300000 /dev/urandom; } > "$d/rootfs.A"; { cat "$W/img/kernel.$2"; head -c 300000 /dev/urandom; } > "$d/kernel.A"
  head -c 7000000 /dev/urandom > "$d/rootfs.B"; head -c 1400000 /dev/urandom > "$d/kernel.B"
  printf '[slot.kernel.0]\ndevice=%s/kernel.A\ntype=raw\nbootname=A\n[slot.rootfs.0]\ndevice=%s/rootfs.A\ntype=raw\nparent=kernel.0\n[slot.kernel.1]\ndevice=%s/kernel.B\ntype=raw\nbootname=B\n[slot.rootfs.1]\ndevice=%s/rootfs.B\ntype=raw\nparent=kernel.1\n' "$d" "$d" "$d" "$d" > "$d/system.conf"
  echo "rauc.slot=A" > "$d/cmdline"; : > "$d/drop"; cp -a "$X" "$d/bundle"
  grep -v '^decoder_sha256=\|^decoder_arch=' "$d/bundle/manifest.raucm" > "$d/m"; echo "decoder_sha256=$(sha256sum "$(readlink -f "$(command -v xdelta3)")" | cut -d' ' -f1)" >> "$d/m"; mv "$d/m" "$d/bundle/manifest.raucm"
  echo "$d"; }
chk() { local d="$1"; env -i PATH="$PATH" GA_DELTA_REASON_FILE="$d/reason" GA_DELTA_SYSTEM_CONF="$d/system.conf" GA_DELTA_CMDLINE="$d/cmdline" GA_DELTA_DROP_CACHES="$d/drop" \
    GA_DELTA_DECODER="$(command -v xdelta3)" TMPDIR="$d" RAUC_SYSTEM_COMPATIBLE=haos-ihost GA_DELTA_WANT_MACHINE="$(od -An -tx1 -j18 -N2 "$(readlink -f "$(command -v xdelta3)")" | tr -d ' \n')" \
    /bin/sh "$d/bundle/hook" install-check > "$d/out" 2>&1; echo $? > "$d/rc"; }
D1="$(dev 1 OLD)"; cp "$D1/rootfs.B" "$D1/before"; chk "$D1"
ok "BS-05a a device running exactly the base image accepts the staged delta in install-check" '[[ "$(cat "$D1/rc")" == 0 ]]'
D2="$(dev 2 NEW)"; cp "$D2/rootfs.B" "$D2/before"; cp "$D2/kernel.B" "$D2/kbefore"; chk "$D2"
ok "BS-05b a device on ANOTHER base is refused in install-check (base_mismatch) with both target slots untouched" '[[ "$(cat "$D2/rc")" -ge 10 ]] && [[ "$(cat "$D2/reason")" == base_mismatch ]] && cmp -s "$D2/before" "$D2/rootfs.B" && cmp -s "$D2/kbefore" "$D2/kernel.B"'

echo; echo "$pass ok, $fail failed"
(( pass + fail == 25 )) || { echo "ERROR: expected 25 checks, ran $((pass+fail))" >&2; exit 2; }
(( fail == 0 ))
