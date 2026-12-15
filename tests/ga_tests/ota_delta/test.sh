#!/bin/bash
# ota_delta — the OS delta bundle (ADR-0056): generator + the device-side hook.
#
# REAL parts: rauc (bundle + info + signature check against a throw-away CA),
# unsquashfs, xdelta3, the real generator and the real hook. The "devices" are
# regular files; the RAUC environment variables are set the way rauc 1.13 sets
# them for a slot hook (update_handler.c run_slot_hook_extra_env). Not stubbed:
# anything under test. A real `rauc install` needs the rauc service and a
# bootloader and is the K49 plan (docs: K49 delta test plan), not this suite.
#
#   OTD-01  generator: a signed bundle that verifies; the signed manifest holds
#           from/to size+sha256; rootfs+kernel are patches; boot/spl full; the
#           full bundle is copied with a basename sidecar; delta << full
#   OTD-02  hook: delta applies, target slot byte-exact (both classes)
#   OTD-03  hook: partition larger than the image - the hash covers the manifest
#           size, junk behind it does not matter
#   OTD-04  hook: wrong source (one byte) refused, base_mismatch, target untouched
#   OTD-05  hook: corrupted patch (flip / truncation) refused, target magic zeroed,
#           reason decode_failed or target_mismatch
#   OTD-06  hook: memory cap holds - a cap below the decoder's need refuses
#           (decode_failed), a sufficient cap applies
#   OTD-07  hook: running slot unknown / equal to the target -> base_unknown
#   OTD-08  hook: manifest without the delta keys -> manifest_invalid
#   OTD-09  hook: install-check / boot / spl go to hook-full unchanged; rootfs and
#           kernel slot-install never do
#   OTD-12  hook: the read-back must come from the medium - a page cache that
#           cannot be dropped refuses (no_cache_drop), before the write if known
#   OTD-14  hook: install-check refuses a wrong base (rootfs or kernel), a missing
#           decoder or cache drop, a corrupted patch or a too small memory cap
#           (dry run of the decode), a decoder of the wrong architecture or not the
#           signed one, before anything is written; a good base passes
#   OTD-13  nothing in this repo builds deltas for publishing until the hook
#           refuses a wrong base in install-check (slots still untouched)
#   OTD-10  generator: refuses a decoder that is not an ARM binary; refuses an
#           input that does not verify against the keyring
#   OTD-11  armv7 (qemu-user, Debian armhf xdelta3, like Phase A): apply is
#           byte-exact; peak RSS reported (needs GA_OTD_ARM_ROOT, else SKIPPED
#           loudly and counted)
#   OTD-14  generator: the decoder's architecture is the BOARD's, from a pinned
#           table keyed on the RAUC compatible: dsgw210 + aarch64 builds, dsgw210
#           + armv7 is refused, ihost + aarch64 is refused (iHost unchanged),
#           an unlisted board is refused; a decoder with the board's machine but
#           the wrong ELF class, big-endian, or a program interpreter (dynamic)
#           is refused
#   OTD-15  aarch64 (qemu-user, the static decoder of build-xdelta3.sh aarch64):
#           apply is byte-exact; corrupted patch refused; peak RSS reported
#           (needs GA_OTD_AARCH64_STATIC, else SKIPPED loudly and counted;
#           GA_OTD_REQUIRE_AARCH64 makes the skip a failure)
#   OTD-16  generator: only the PINNED decoder (decoder-pins.tsv) is signed; decoder_arch +
#           decoder_sha256 are in the signed [meta.ga-delta]; the self-check runs the
#           SHIPPED decoder (emulator) and a decoder that decodes wrong is never signed
#   OTD-17  the generator's xdelta3 window equals the hook's (pinned together)
#   OTD-R*  red proofs: each guard is mutated out of a COPY of the hook and the
#           named case must go red (and only that case)
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
GEN="$ROOT/scripts/ota-delta/make-delta-bundle.sh"
HOOK_SRC="${GA_OTD_HOOK:-$ROOT/scripts/ota-delta/rauc-hook-delta}"
export GA_RAUC="${GA_RAUC:-rauc}"
pass=0; fail=0; skip=0; FAILED=""
PASS() { echo "  PASS  $1"; pass=$((pass+1)); }
FAIL() { echo "  FAIL  $1${2:+ ($2)}"; fail=$((fail+1)); FAILED="$FAILED ${1%% *}"; }
SKIP() { echo "  SKIP  $1"; skip=$((skip+1)); }
ok() { if eval "$2"; then PASS "$1"; else FAIL "$1" "${3:-}"; fi; }
for t in "$GA_RAUC" xdelta3 unsquashfs mksquashfs openssl sha256sum python3; do
  command -v "$t" >/dev/null 2>&1 || { echo "FATAL: $t missing - this suite must not pass without running" >&2; exit 1; }
done
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ota-delta-XXXXXX")"; [ -d "$WORK" ] || { echo "FATAL: no work dir" >&2; exit 1; }; trap 'rm -rf "$WORK"' EXIT
sha() { sha256sum "$1" | awk '{ print $1 }'; }
shn() { head -c "$2" "$1" | sha256sum | awk '{ print $1 }'; }   # sha over <n> bytes

# ── throw-away CA + signer, a second CA nobody trusts ───────────────────────
mkca() {  # <dir> <cn>
  mkdir -p "$1"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$2" -keyout "$1/ca.key" -out "$1/ca.pem" >/dev/null 2>&1
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$2-signer" -keyout "$1/key.pem" -out "$1/c.csr" >/dev/null 2>&1
  printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature\n' > "$1/ext"
  openssl x509 -req -in "$1/c.csr" -CA "$1/ca.pem" -CAkey "$1/ca.key" -CAcreateserial -days 2 -extfile "$1/ext" -out "$1/cert.pem" >/dev/null 2>&1
}
mkca "$WORK/ca" good; mkca "$WORK/evil" evil
[ -s "$WORK/ca/cert.pem" ] || { echo "FATAL: cannot make the test CA" >&2; exit 1; }

# ── synthetic images: random base, a few changed blocks, a grown tail ───────
MIB=1048576
python3 -I - "$WORK/img" <<'PY'
import os, sys, random
d = sys.argv[1]; os.makedirs(d)
r = random.Random(56)
def blob(n): return bytes(r.getrandbits(8) for _ in range(n))
def mut(b, extra):
    b = bytearray(b)
    for off in (4096, 1 * 1024 * 1024 + 77, len(b) - 9000):
        b[off:off + 3000] = blob(3000)
    return bytes(b) + blob(extra)
# compressible-ish, like erofs: repeat a 64 KiB random pattern with local noise
def base(n):
    p = blob(65536); out = bytearray()
    while len(out) < n: out += p
    for _ in range(300):
        o = r.randrange(n - 64); out[o:o + 32] = blob(32)
    return bytes(out[:n])
for cls, n in (("rootfs", 6 * 1024 * 1024), ("kernel", 1024 * 1024)):
    a = base(n); b = mut(a, 100_000 if cls == "rootfs" else 5000)
    open(f"{d}/{cls}.N", "wb").write(a); open(f"{d}/{cls}.N1", "wb").write(b)
open(f"{d}/boot.N1", "wb").write(blob(300_000))
PY
# the target's own hook: records what it is asked, and exits 0
cat > "$WORK/hook-target" <<'EOF'
#!/bin/sh
echo "$1 class=${RAUC_SLOT_CLASS:-}" >> "${GA_OTD_LOG:-/dev/null}"
exit 0
EOF
mkfull() {  # <N|N1> <release> <outfile> [compatible, default haos-ihost]
  b="$WORK/full-$1"; rm -rf "$b"; mkdir -p "$b"
  cp "$WORK/img/rootfs.$1" "$b/rootfs.img"; cp "$WORK/img/kernel.$1" "$b/kernel.img"
  cp "$WORK/img/boot.N1" "$b/boot.vfat"; cp "$WORK/hook-target" "$b/hook"
  cat > "$b/manifest.raucm" <<EOM
[update]
compatible=${4:-haos-ihost}
version=18.4.1.$([ "$1" = N ] && echo 5 || echo 6)

[meta.ga]
release=$2

[bundle]
format=verity

[hooks]
filename=hook
hooks=install-check;

[image.boot]
filename=boot.vfat
hooks=install;

[image.kernel]
filename=kernel.img

[image.rootfs]
filename=rootfs.img
EOM
  "$GA_RAUC" bundle --cert "$WORK/ca/cert.pem" --key "$WORK/ca/key.pem" --keyring "$WORK/ca/ca.pem" "$b" "$3" >"$WORK/mkfull.log" 2>&1
}
mkdir -p "$WORK/in"
mkfull N BOSv1.6.3 "$WORK/in/haos_ihost-18.4.1.5.raucb"
mkfull N1 BOSv1.6.4 "$WORK/in/haos_ihost-18.4.1.6.raucb"
[ -s "$WORK/in/haos_ihost-18.4.1.6.raucb" ] || { echo "FATAL: cannot build the input bundles with rauc"; cat "$WORK/mkfull.log"; exit 1; }

# a stand-in decoder that is an ARM ELF header (the generator checks the
# machine; the host tests run the hook with the host's xdelta3 instead)
printf '\177ELF\001\001\001\000\000\000\000\000\000\000\000\000\002\000\050\000' > "$WORK/arm-fake"; chmod +x "$WORK/arm-fake"
head -c 32 /dev/zero >> "$WORK/arm-fake"     # to the full 52-byte ELF32 header, no program headers
# the same for aarch64: ELFCLASS64, e_machine 0xb7 (EM_AARCH64)
printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\267\000' > "$WORK/arm64-fake"; chmod +x "$WORK/arm64-fake"
head -c 44 /dev/zero >> "$WORK/arm64-fake"   # to the full 64-byte ELF64 header, no program headers
# Stand-in stubs cannot run: the generator's self-check runs "the shipped decoder" through
# the board's emulator, so the stub runs use an "emulator" that ignores the stub and runs the
# host xdelta3, and a test pin file naming the stubs. OTD-11/OTD-15 use the REAL pin file
# (scripts/ota-delta/decoder-pins.tsv), the real static decoders and qemu-user.
printf '#!/bin/sh\nshift\nexec xdelta3 "$@"\n' > "$WORK/emu-host"; chmod +x "$WORK/emu-host"
mkpins() { printf 'armv7\t%s\naarch64\t%s\n' "$(sha "$1")" "$(sha "$2")" > "$WORK/pins"; }
mkpins "$WORK/arm-fake" "$WORK/arm64-fake"
export GA_DELTA_DECODER_PINS="$WORK/pins" GA_DELTA_EMU_armv7="$WORK/emu-host" GA_DELTA_EMU_aarch64="$WORK/emu-host"
REAL_PINS="$ROOT/scripts/ota-delta/decoder-pins.tsv"

echo "== generator"
OUT="$WORK/out"
"$GEN" --from "$WORK/in/haos_ihost-18.4.1.5.raucb" --to "$WORK/in/haos_ihost-18.4.1.6.raucb" \
  --decoder "$WORK/arm-fake" --key "$WORK/ca/key.pem" --cert "$WORK/ca/cert.pem" --keyring "$WORK/ca/ca.pem" \
  --out "$OUT" > "$WORK/gen.log" 2>&1; GRC=$?
DB="$OUT/haos_ihost-18.4.1.6.delta-from-BOSv1.6.3.raucb"
ok "OTD-01 generator ran" "[ $GRC = 0 ] && [ -s '$DB' ]" "rc=$GRC $(tail -n 2 "$WORK/gen.log" | tr '\n' ' ')"
ok "OTD-01 delta bundle verifies against the keyring" "'$GA_RAUC' info --keyring '$WORK/ca/ca.pem' '$DB' >/dev/null 2>&1"
ok "OTD-01 delta bundle does NOT verify against another CA" "! '$GA_RAUC' info --keyring '$WORK/evil/ca.pem' '$DB' >/dev/null 2>&1"
mkdir -p "$WORK/x"; unsquashfs -no-progress -f -d "$WORK/x" "$DB" >/dev/null 2>&1
M="$WORK/x/manifest.raucm"
ok "OTD-01 manifest: rootfs+kernel are patches with the install hook" "grep -q 'filename=rootfs.xdelta3' '$M' && grep -q 'filename=kernel.xdelta3' '$M' && [ \$(grep -c 'hooks=install;' '$M') = 3 ]" "$(grep -n 'filename\|hooks' "$M" | tr '\n' ' ')"
ok "OTD-01 manifest: pinned from/to hashes (rootfs)" "grep -q '^rootfs_from_sha256=$(sha "$WORK/img/rootfs.N")' '$M' && grep -q '^rootfs_to_sha256=$(sha "$WORK/img/rootfs.N1")' '$M' && grep -q '^rootfs_from_size=$(stat -c %s "$WORK/img/rootfs.N")' '$M'"
ok "OTD-01 manifest: the bundle hook runs install-check (#2285 B1)" "awk '/^\\[hooks\\]/{h=1;next} /^\\[/{h=0} h && /^hooks=/' '$M' | grep -q install-check"
ok "OTD-01 manifest: release is the target's, from_release the source's" "grep -q '^release=BOSv1.6.4' '$M' && grep -q '^from_release=BOSv1.6.3' '$M'"
ok "OTD-01 boot carried in full, hook-full is the target's hook, decoder shipped" "cmp -s '$WORK/x/boot.vfat' '$WORK/img/boot.N1' && cmp -s '$WORK/x/hook-full' '$WORK/hook-target' && [ -x '$WORK/x/xdelta3' ]"
ok "OTD-01 full bundle copied, basename sidecar" "cmp -s '$OUT/haos_ihost-18.4.1.6.raucb' '$WORK/in/haos_ihost-18.4.1.6.raucb' && [ \"\$(awk '{print \$2}' '$OUT/haos_ihost-18.4.1.6.raucb.sha256')\" = haos_ihost-18.4.1.6.raucb ] && [ \"\$(awk '{print \$2}' '$DB.sha256')\" = '$(basename "$DB")' ]"
ok "OTD-01 delta is smaller than the full bundle" "[ \$(stat -c %s '$DB') -lt \$(( \$(stat -c %s '$OUT/haos_ihost-18.4.1.6.raucb') / 3 )) ]" "delta $(stat -c %s "$DB") full $(stat -c %s "$OUT/haos_ihost-18.4.1.6.raucb")"

# ── the device: files as slots ──────────────────────────────────────────────
CASEN=0
newdev() {  # sets D (dir) with src slots, target slots, system.conf, cmdline
  CASEN=$((CASEN+1)); D="$WORK/dev$CASEN"; rm -rf "$D"; mkdir -p "$D"
  for c in rootfs kernel; do
    { cat "$WORK/img/$c.N"; head -c 300000 /dev/urandom; } > "$D/$c.A"        # running slot, bigger than the image
    head -c "$(( $(stat -c %s "$WORK/img/$c.N1") + 400000 ))" /dev/urandom > "$D/$c.B"   # target: old junk
  done
  cat > "$D/system.conf" <<EOC
[system]
compatible=haos-ihost
[slot.kernel.0]
device=$D/kernel.A
type=raw
bootname=A
[slot.rootfs.0]
device=$D/rootfs.A
type=raw
parent=kernel.0
[slot.kernel.1]
device=$D/kernel.B
type=raw
bootname=B
[slot.rootfs.1]
device=$D/rootfs.B
type=raw
parent=kernel.1
EOC
  echo "console=ttyS2 root=/dev/x rauc.slot=A quiet" > "$D/cmdline"; : > "$D/drop_caches"
  cp -a "$WORK/x" "$D/bundle"
  # the hook tests decode with the HOST xdelta3: the bundle names that decoder (the generator signs the pinned one)
  grep -v '^decoder_sha256=\|^decoder_arch=' "$D/bundle/manifest.raucm" > "$D/m"
  printf 'decoder_sha256=%s\n' "$(sha256sum "$(readlink -f "$(command -v xdelta3)")" | cut -d' ' -f1)" >> "$D/m"; mv "$D/m" "$D/bundle/manifest.raucm"
}
setsha() { sed -i "s/^decoder_sha256=.*/decoder_sha256=$1/" "$D/bundle/manifest.raucm"; }
# the host decoder's e_machine: the tests decode with the host xdelta3
HOSTMACH="$(od -An -tx1 -j18 -N2 "$(readlink -f "$(command -v xdelta3)")" | tr -d ' \n')"
# checkhook <hook> [extra env...] — as rauc runs the bundle's install-check
checkhook() {
  _h="$1"; shift
  env -i PATH="$PATH" GA_DELTA_REASON_FILE="$D/reason" GA_DELTA_SYSTEM_CONF="$D/system.conf" GA_DELTA_CMDLINE="$D/cmdline" GA_DELTA_DROP_CACHES="$D/drop_caches" \
    GA_DELTA_DECODER="${DEC:-$(command -v xdelta3)}" GA_OTD_LOG="$D/hooklog" TMPDIR="$D" RAUC_SYSTEM_COMPATIBLE=haos-ihost \
    GA_DELTA_WANT_MACHINE="$HOSTMACH" "$@" /bin/sh "$_h" install-check > "$D/out" 2>&1
  echo $? > "$D/rc"
}
# runhook <hook> <class> [extra env...] — as rauc runs a slot hook
runhook() {
  _h="$1"; _c="$2"; shift 2
  env -i PATH="$PATH" GA_DELTA_REASON_FILE="$D/reason" GA_DELTA_SYSTEM_CONF="$D/system.conf" GA_DELTA_CMDLINE="$D/cmdline" GA_DELTA_DROP_CACHES="$D/drop_caches" \
    GA_DELTA_DECODER="${DEC:-$(command -v xdelta3)}" GA_OTD_LOG="$D/hooklog" TMPDIR="$D" \
    RAUC_SLOT_CLASS="$_c" RAUC_SLOT_DEVICE="$D/$_c.B" RAUC_IMAGE_NAME="$D/bundle/$_c.xdelta3" RAUC_SYSTEM_COMPATIBLE=haos-ihost \
    "$@" /bin/sh "$_h" slot-install > "$D/out" 2>&1
  echo $? > "$D/rc"
}
rc() { cat "$D/rc"; }; reason() { cat "$D/reason" 2>/dev/null; }
tgt_ok() { [ "$(shn "$D/$1.B" "$(stat -c %s "$WORK/img/$1.N1")")" = "$(sha "$WORK/img/$1.N1")" ]; }
corrupt() { python3 -I -c 'import sys
p=sys.argv[1]; b=bytearray(open(p,"rb").read()); b[len(b)//2]^=0xFF; open(p,"wb").write(b)' "$1"; }
HOOK="$WORK/hook-under-test"; cp "$HOOK_SRC" "$HOOK"

# the cases as a function of the hook, so the red proofs can reuse them
run_cases() {  # <hook> <prefix>
  H="$1"; P="$2"
  newdev; runhook "$H" rootfs; runhook "$H" kernel
  ok "$P-02 rootfs+kernel delta applies byte-exact" "[ \$(rc) = 0 ] && tgt_ok rootfs && tgt_ok kernel && [ -z \"\$(reason)\" ]" "rc=$(rc) $(tail -n 2 "$D/out" | tr '\n' ' ')"
  newdev; { head -c "$(stat -c %s "$WORK/img/rootfs.N")" "$D/rootfs.A"; head -c 123456 /dev/urandom; } > "$D/rootfs.A2"; mv "$D/rootfs.A2" "$D/rootfs.A"
  runhook "$H" rootfs
  ok "$P-03 hash covers the manifest size, not the partition" "[ \$(rc) = 0 ] && tgt_ok rootfs" "rc=$(rc)"
  newdev; printf '\377' | dd of="$D/rootfs.A" bs=1 seek=1000000 conv=notrunc 2>/dev/null; cp "$D/rootfs.B" "$D/before"
  runhook "$H" rootfs
  ok "$P-04 wrong source refused: exit 12, base_mismatch, target untouched" "[ \$(rc) = 12 ] && [ \"\$(reason)\" = base_mismatch ] && cmp -s '$D/before' '$D/rootfs.B'" "rc=$(rc) reason=$(reason)"
  ok "$P-04 the refusal is the last stderr line" "tail -n 1 '$D/out' | grep -q 'GA delta refused (base_mismatch)'"
  newdev; corrupt "$D/bundle/rootfs.xdelta3"
  runhook "$H" rootfs
  ok "$P-05 corrupted patch refused (decode_failed|target_mismatch)" "[ \$(rc) = 12 ] && case \"\$(reason)\" in decode_failed|target_mismatch) true;; *) false;; esac" "rc=$(rc) reason=$(reason)"
  ok "$P-05 half-written slot not left looking valid (first 4 KiB zero)" "[ \"\$(head -c 4096 '$D/rootfs.B' | tr -d '\\000' | wc -c)\" = 0 ]"
  newdev; head -c 60000 "$D/bundle/rootfs.xdelta3" > "$D/t"; mv "$D/t" "$D/bundle/rootfs.xdelta3"
  runhook "$H" rootfs
  ok "$P-05 truncated patch refused" "[ \$(rc) = 12 ] && [ -n \"\$(reason)\" ]" "rc=$(rc) reason=$(reason)"
  newdev; runhook "$H" rootfs GA_DELTA_MEM_KB=20000
  ok "$P-06 a cap below the decoder's need refuses (decode_failed)" "[ \$(rc) = 12 ] && [ \"\$(reason)\" = decode_failed ]" "rc=$(rc) reason=$(reason)"
  newdev; runhook "$H" rootfs GA_DELTA_MEM_KB=262144
  ok "$P-06 the default cap is enough" "[ \$(rc) = 0 ] && tgt_ok rootfs" "rc=$(rc) reason=$(reason)"
  newdev; echo "console=ttyS2 quiet" > "$D/cmdline"; runhook "$H" rootfs
  ok "$P-07 no rauc.slot= -> base_unknown" "[ \$(rc) = 12 ] && [ \"\$(reason)\" = base_unknown ]" "rc=$(rc) reason=$(reason)"
  newdev; echo "rauc.slot=B" > "$D/cmdline"; runhook "$H" rootfs
  ok "$P-07 running slot would be the target -> base_unknown" "[ \$(rc) = 12 ] && [ \"\$(reason)\" = base_unknown ]" "rc=$(rc) reason=$(reason)"
  newdev; grep -v '^rootfs_to_sha256' "$D/bundle/manifest.raucm" > "$D/m"; mv "$D/m" "$D/bundle/manifest.raucm"; runhook "$H" rootfs
  ok "$P-08 manifest without the target hash -> manifest_invalid" "[ \$(rc) = 12 ] && [ \"\$(reason)\" = manifest_invalid ]" "rc=$(rc) reason=$(reason)"
  newdev; runhook "$H" rootfs
  ok "$P-12 the page cache is dropped before the read-back" "[ \$(rc) = 0 ] && [ \"\$(cat '$D/drop_caches')\" = 3 ]" "rc=$(rc) drop=$(cat "$D/drop_caches")"
  newdev; cp "$D/rootfs.B" "$D/before"; runhook "$H" rootfs GA_DELTA_DROP_CACHES="$D/nodir/drop_caches"
  ok "$P-12a cache cannot be dropped: refused (no_cache_drop) with the target untouched" "[ \$(rc) = 12 ] && [ \"\$(reason)\" = no_cache_drop ] && cmp -s '$D/before' '$D/rootfs.B'" "rc=$(rc) reason=$(reason)"
  newdev; runhook "$H" rootfs GA_DELTA_DROP_CACHES=/dev/full
  ok "$P-12b dropping the cache FAILS after the write: refused, target not left looking valid" "[ \$(rc) = 12 ] && [ \"\$(reason)\" = no_cache_drop ] && [ \"\$(head -c 4096 '$D/rootfs.B' | tr -d '\\000' | wc -c)\" = 0 ]" "rc=$(rc) reason=$(reason)"
  # 14: install-check refuses what it can know before any write (#2285 B1)
  newdev; cp "$H" "$D/bundle/hook"; : > "$D/hooklog"; cp "$D/rootfs.B" "$D/before.r"; cp "$D/kernel.B" "$D/before.k"
  checkhook "$D/bundle/hook"
  ok "$P-14 install-check with the right bases: exit 0, reaches the target's own install-check" "[ \$(rc) = 0 ] && grep -q '^install-check' '$D/hooklog' && [ -z \"\$(reason)\" ]" "rc=$(rc) $(tail -n 2 "$D/out" | tr '\n' ' ')"
  newdev; cp "$H" "$D/bundle/hook"; : > "$D/hooklog"; cp "$D/rootfs.B" "$D/before.r"; cp "$D/kernel.B" "$D/before.k"
  printf '\377' | dd of="$D/rootfs.A" bs=1 seek=1000000 conv=notrunc 2>/dev/null
  checkhook "$D/bundle/hook"
  ok "$P-14a install-check, wrong rootfs base: refused (>= 10 = rauc rejects), base_mismatch, nothing written" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = base_mismatch ] && cmp -s '$D/before.r' '$D/rootfs.B' && cmp -s '$D/before.k' '$D/kernel.B' && ! grep -q . '$D/hooklog' && tail -n 1 '$D/out' | grep -q 'GA delta refused (base_mismatch)'" "rc=$(rc) reason=$(reason) $(tail -n 1 "$D/out")"
  newdev; cp "$H" "$D/bundle/hook"; cp "$D/rootfs.B" "$D/before.r"; cp "$D/kernel.B" "$D/before.k"; : > "$D/hooklog"; printf '\377' | dd of="$D/kernel.A" bs=1 seek=1000 conv=notrunc 2>/dev/null
  checkhook "$D/bundle/hook"
  ok "$P-14b install-check, wrong KERNEL base: refused as well (both classes are checked)" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = base_mismatch ] && cmp -s '$D/before.r' '$D/rootfs.B' && cmp -s '$D/before.k' '$D/kernel.B' && ! grep -q . '$D/hooklog'" "rc=$(rc) reason=$(reason)"
  # a PATH with the shell tools but no xdelta3 - like the device, whose rootfs has none
  newdev; cp "$H" "$D/bundle/hook"; cp "$D/rootfs.B" "$D/before.r"; cp "$D/kernel.B" "$D/before.k"; : > "$D/hooklog"; mkdir -p "$D/nox"
  for t in sh awk sha256sum head tr sed grep dirname mkdir rm cat dd mktemp; do ln -sf "$(command -v $t)" "$D/nox/$t"; done
  checkhook "$D/bundle/hook" GA_DELTA_DECODER="$D/bundle/none" PATH="$D/nox"
  ok "$P-14c install-check without a decoder: refused (no_decoder)" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = no_decoder ] && cmp -s '$D/before.r' '$D/rootfs.B' && cmp -s '$D/before.k' '$D/kernel.B' && ! grep -q . '$D/hooklog'" "rc=$(rc) reason=$(reason)"
  newdev; cp "$H" "$D/bundle/hook"; cp "$D/rootfs.B" "$D/before.r"; cp "$D/kernel.B" "$D/before.k"; : > "$D/hooklog"; checkhook "$D/bundle/hook" GA_DELTA_DROP_CACHES="$D/nodir/x"
  ok "$P-14d install-check, page cache cannot be dropped: refused (no_cache_drop)" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = no_cache_drop ] && cmp -s '$D/before.r' '$D/rootfs.B' && cmp -s '$D/before.k' '$D/kernel.B' && ! grep -q . '$D/hooklog'" "rc=$(rc) reason=$(reason)"
  newdev; cp "$H" "$D/bundle/hook"; cp "$D/rootfs.B" "$D/before.r"; cp "$D/kernel.B" "$D/before.k"; : > "$D/hooklog"; corrupt "$D/bundle/rootfs.xdelta3"; checkhook "$D/bundle/hook"
  ok "$P-14e install-check, corrupted patch: refused by the dry run (decode_failed|target_mismatch), nothing written" "[ \$(rc) -ge 10 ] && case \"\$(reason)\" in decode_failed|target_mismatch) true;; *) false;; esac && cmp -s '$D/before.r' '$D/rootfs.B' && cmp -s '$D/before.k' '$D/kernel.B' && ! grep -q . '$D/hooklog'" "rc=$(rc) reason=$(reason)"
  newdev; cp "$H" "$D/bundle/hook"; cp "$D/rootfs.B" "$D/before.r"; cp "$D/kernel.B" "$D/before.k"; : > "$D/hooklog"; checkhook "$D/bundle/hook" GA_DELTA_MEM_KB=20000
  ok "$P-14f install-check, memory cap below the decoder's need: refused by the dry run (decode_failed), nothing written" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = decode_failed ] && cmp -s '$D/before.r' '$D/rootfs.B' && cmp -s '$D/before.k' '$D/kernel.B' && ! grep -q . '$D/hooklog'" "rc=$(rc) reason=$(reason)"
  newdev; cp "$H" "$D/bundle/hook"; cp "$D/rootfs.B" "$D/before.r"; cp "$D/kernel.B" "$D/before.k"; : > "$D/hooklog"
  sed -i "s/^kernel_to_sha256=.*/kernel_to_sha256=$(printf 'x' | sha256sum | cut -d' ' -f1)/" "$D/bundle/manifest.raucm"
  checkhook "$D/bundle/hook"
  ok "$P-14i install-check, the decode works but does not give the signed target: refused (target_mismatch), nothing written" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = target_mismatch ] && cmp -s '$D/before.r' '$D/rootfs.B' && cmp -s '$D/before.k' '$D/kernel.B' && ! grep -q . '$D/hooklog'" "rc=$(rc) reason=$(reason)"
  newdev; cp "$H" "$D/bundle/hook"; rm "$D/bundle/manifest.raucm"; checkhook "$D/bundle/hook"
  ok "$P-14g install-check without a manifest: refused (manifest_invalid)" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = manifest_invalid ]" "rc=$(rc) reason=$(reason)"
  newdev; cp "$H" "$D/bundle/hook"; echo stale > "$D/reason"; checkhook "$D/bundle/hook"
  ok "$P-14h a passed install-check removes a stale reason code" "[ \$(rc) = 0 ] && [ ! -e '$D/reason' ]" "rc=$(rc)"
  newdev; cp "$H" "$D/bundle/hook"; cp "$D/rootfs.B" "$D/before.r"; cp "$D/kernel.B" "$D/before.k"; : > "$D/hooklog"; checkhook "$D/bundle/hook" GA_DELTA_WANT_MACHINE=b700
  ok "$P-14j install-check, decoder of another architecture: refused (decoder_arch), nothing written" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = decoder_arch ] && cmp -s '$D/before.r' '$D/rootfs.B' && cmp -s '$D/before.k' '$D/kernel.B' && ! grep -q . '$D/hooklog'" "rc=$(rc) reason=$(reason)"
  # an unknown board AND a decoder too short to have an ELF header: both sides of the compare are
  # empty, so only the unknown-board refusal catches it
  newdev; cp "$H" "$D/bundle/hook"; printf '#!/bin/sh\n' > "$D/tiny"; chmod +x "$D/tiny"
  checkhook "$D/bundle/hook" GA_DELTA_WANT_MACHINE= RAUC_SYSTEM_COMPATIBLE=haos-other GA_DELTA_DECODER="$D/tiny"
  ok "$P-14k install-check on a board with no known decoder architecture (and a decoder without an ELF header): refused (decoder_arch)" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = decoder_arch ]" "rc=$(rc) reason=$(reason)"
  newdev; cp "$H" "$D/bundle/hook"; setsha "$(printf x | sha256sum | cut -d' ' -f1)"; checkhook "$D/bundle/hook"
  ok "$P-14l install-check, decoder differs from the signed decoder_sha256: refused (decoder_hash)" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = decoder_hash ]" "rc=$(rc) reason=$(reason)"
  newdev; cp "$H" "$D/bundle/hook"; checkhook "$D/bundle/hook"
  ok "$P-14m install-check, decoder matches the signed decoder_sha256: passes" "[ \$(rc) = 0 ]" "rc=$(rc) reason=$(reason) $(tail -n 1 "$D/out")"
  newdev; cp "$H" "$D/bundle/hook"; printf 'decoder_arch=aarch64\n' >> "$D/bundle/manifest.raucm"; checkhook "$D/bundle/hook" GA_DELTA_WANT_MACHINE= RAUC_SYSTEM_COMPATIBLE=haos-ihost GA_DELTA_DECODER="$WORK/arm-fake"
  ok "$P-14n install-check on an iHost, the signed manifest names decoder_arch aarch64: refused (decoder_arch)" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = decoder_arch ] && grep -q \"names decoder_arch 'aarch64'\" '$D/out'" "rc=$(rc) reason=$(reason) $(tail -n 1 "$D/out")"
  newdev; cp "$H" "$D/bundle/hook"; setsha ""; checkhook "$D/bundle/hook"
  ok "$P-14o install-check, decoder_sha256 present but empty: refused (manifest_invalid), not skipped" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = manifest_invalid ]" "rc=$(rc) reason=$(reason)"
  newdev; cp "$H" "$D/bundle/hook"; checkhook "$D/bundle/hook" GA_DELTA_WANT_MACHINE= RAUC_SYSTEM_COMPATIBLE=haos-dsgw210 GA_DELTA_DECODER="$WORK/arm-fake"
  ok "$P-14p the real board table: an armv7 decoder on a DSGW-210 (haos-dsgw210) is refused (decoder_arch)" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = decoder_arch ] && grep -q 'needs b700' '$D/out'" "rc=$(rc) reason=$(reason) $(tail -n 1 "$D/out")"
  printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\267\000' > "$WORK/arm64-hdr"; chmod +x "$WORK/arm64-hdr"
  newdev; cp "$H" "$D/bundle/hook"; checkhook "$D/bundle/hook" GA_DELTA_WANT_MACHINE= RAUC_SYSTEM_COMPATIBLE=haos-dsgw210 GA_DELTA_DECODER="$WORK/arm64-hdr"
  ok "$P-14q the real board table: an aarch64 decoder on a DSGW-210 passes the architecture check" "! grep -q 'decoder_arch' '$D/reason' 2>/dev/null && ! grep -q 'e_machine' '$D/out'" "rc=$(rc) reason=$(reason) $(tail -n 1 "$D/out")"
  newdev; cp "$H" "$D/bundle/hook"; grep -v '^decoder_sha256=' "$D/bundle/manifest.raucm" > "$D/m"; mv "$D/m" "$D/bundle/manifest.raucm"; checkhook "$D/bundle/hook"
  ok "$P-14r install-check, the signed manifest has no decoder_sha256: refused (manifest_invalid)" "[ \$(rc) -ge 10 ] && [ \"\$(reason)\" = manifest_invalid ] && grep -q 'no decoder_sha256' '$D/out'" "rc=$(rc) reason=$(reason)"
  # 09: the bundle's own `hook` file is the hook under test; hook-full is the target's recorder
  newdev; : > "$D/hooklog"; cp "$H" "$D/bundle/hook"
  env -i PATH="$PATH" GA_OTD_LOG="$D/hooklog" GA_DELTA_REASON_FILE="$D/reason" RAUC_SLOT_CLASS=boot /bin/sh "$D/bundle/hook" slot-install >/dev/null 2>&1
  checkhook "$D/bundle/hook" >/dev/null 2>&1
  ok "$P-09 install-check and boot slot-install reach hook-full" "grep -q '^slot-install class=boot' '$D/hooklog' && grep -q '^install-check' '$D/hooklog'"
  : > "$D/hooklog"; runhook "$D/bundle/hook" rootfs; runhook "$D/bundle/hook" kernel
  ok "$P-09 rootfs and kernel slot-install do NOT reach hook-full" "! grep -q 'class=rootfs\|class=kernel' '$D/hooklog' && [ \$(rc) = 0 ]" "log: $(tr '\n' ' ' < "$D/hooklog")"
}
echo "== hook (real)"
run_cases "$HOOK" OTD

echo "== generator refusals"
"$GEN" --from "$WORK/in/haos_ihost-18.4.1.5.raucb" --to "$WORK/in/haos_ihost-18.4.1.6.raucb" --decoder "$(command -v xdelta3)" \
  --key "$WORK/ca/key.pem" --cert "$WORK/ca/cert.pem" --keyring "$WORK/ca/ca.pem" --out "$WORK/out2" > "$WORK/g2.log" 2>&1; g2=$?
ok "OTD-10 a host (x86) decoder is refused" "[ $g2 != 0 ] && grep -q 'not an ARM' '$WORK/g2.log' && [ ! -e '$WORK/out2' ]" "rc=$g2"
"$GEN" --from "$WORK/in/haos_ihost-18.4.1.5.raucb" --to "$WORK/in/haos_ihost-18.4.1.6.raucb" --decoder "$WORK/arm-fake" \
  --key "$WORK/ca/key.pem" --cert "$WORK/ca/cert.pem" --keyring "$WORK/evil/ca.pem" --out "$WORK/out3" > "$WORK/g3.log" 2>&1; g3=$?
ok "OTD-10 inputs that do not verify against the keyring are refused" "[ $g3 != 0 ] && grep -q 'does not verify' '$WORK/g3.log'" "rc=$g3"

echo "== decoder architecture per board (OTD-14)"
mkfull N BOSv1.6.3 "$WORK/in/haos_dsgw210-18.4.1.5.raucb" haos-dsgw210
mkfull N1 BOSv1.6.4 "$WORK/in/haos_dsgw210-18.4.1.6.raucb" haos-dsgw210
mkfull N BOSv1.6.3 "$WORK/in/haos_other-18.4.1.5.raucb" haos-otherboard
mkfull N1 BOSv1.6.4 "$WORK/in/haos_other-18.4.1.6.raucb" haos-otherboard
gen() {  # <board file prefix> <decoder> <out> <log>
  "$GEN" --from "$WORK/in/$1-18.4.1.5.raucb" --to "$WORK/in/$1-18.4.1.6.raucb" --decoder "$2" \
    --key "$WORK/ca/key.pem" --cert "$WORK/ca/cert.pem" --keyring "$WORK/ca/ca.pem" --out "$3" > "$4" 2>&1
}
gen haos_dsgw210 "$WORK/arm64-fake" "$WORK/o14a" "$WORK/g14a.log"; g=$?
DB14="$WORK/o14a/haos_dsgw210-18.4.1.6.delta-from-BOSv1.6.3.raucb"
ok "OTD-14 dsgw210 + aarch64 decoder: a delta bundle that verifies" "[ $g = 0 ] && '$GA_RAUC' info --keyring '$WORK/ca/ca.pem' '$DB14' >/dev/null 2>&1" "rc=$g $(tail -n 2 "$WORK/g14a.log" | tr '\n' ' ')"
rm -rf "$WORK/x14"; unsquashfs -no-progress -f -d "$WORK/x14" "$DB14" >/dev/null 2>&1
ok "OTD-14 dsgw210: the shipped decoder is the aarch64 one, byte for byte" "cmp -s '$WORK/x14/xdelta3' '$WORK/arm64-fake'"
gen haos_dsgw210 "$WORK/arm-fake" "$WORK/o14b" "$WORK/g14b.log"; g=$?
ok "OTD-14 dsgw210 + armv7 decoder refused, nothing written" "[ $g != 0 ] && grep -q 'not an ARM64 (EM_AARCH64, aarch64) binary for haos-dsgw210' '$WORK/g14b.log' && [ ! -e '$WORK/o14b' ]" "rc=$g $(tail -n 1 "$WORK/g14b.log")"
gen haos_ihost "$WORK/arm64-fake" "$WORK/o14c" "$WORK/g14c.log"; g=$?
ok "OTD-14 ihost + aarch64 decoder refused, nothing written (iHost unchanged)" "[ $g != 0 ] && grep -q 'not an ARM (EM_ARM, armv7) binary for haos-ihost' '$WORK/g14c.log' && [ ! -e '$WORK/o14c' ]" "rc=$g $(tail -n 1 "$WORK/g14c.log")"
# stubs with the dsgw210 machine (0xb7) but a defect each: class 32, big-endian,
# and an ELF64 with one program header of type PT_INTERP (a dynamic binary)
python3 -I - "$WORK" <<'PYSTUB'
import struct, sys
w = sys.argv[1]
def ehdr64(ident_class=2, data=1, phoff=0, phnum=0):
    ident = b"\x7fELF" + bytes([ident_class, data, 1]) + bytes(9)
    return ident + struct.pack("<HHIQQQIHHHHHH", 2, 0xb7, 1, 0, phoff, 0, 0, 64, 56, phnum, 0, 0, 0)
# padded to a full 64-byte header: with only its own guard removed (OTD-R), nothing else
# may stop the stub - a short stub would trip the truncation guard and prove nothing
open(w + "/arm64-class32", "wb").write((b"\x7fELF" + bytes([1, 1, 1]) + bytes(9) + struct.pack("<HH", 2, 0xb7)).ljust(64, b"\0"))
open(w + "/arm64-bigendian", "wb").write((b"\x7fELF" + bytes([2, 2, 1]) + bytes(9) + struct.pack("<HH", 2, 0xb7)).ljust(64, b"\0"))
open(w + "/arm64-dynamic", "wb").write(ehdr64(phoff=64, phnum=2) + struct.pack("<IIQQQQQQ", 1, 5, 0, 0, 0, 0, 0, 0) + struct.pack("<IIQQQQQQ", 3, 4, 0, 0, 0, 0, 0, 0))
open(w + "/arm64-static", "wb").write(ehdr64(phoff=64, phnum=1) + struct.pack("<IIQQQQQQ", 1, 5, 0, 0, 0, 0, 0, 0))
PYSTUB
chmod +x "$WORK"/arm64-class32 "$WORK"/arm64-bigendian "$WORK"/arm64-dynamic "$WORK"/arm64-static
head -c 40 "$WORK/arm64-static" > "$WORK/arm64-truncated"; chmod +x "$WORK/arm64-truncated"
for v in class32:'wrong ELF class' bigendian:'not little-endian' dynamic:'dynamically linked' truncated:'header is truncated'; do
  n="${v%%:*}"; m="${v#*:}"
  gen haos_dsgw210 "$WORK/arm64-$n" "$WORK/o14-$n" "$WORK/g14-$n.log"; g=$?
  ok "OTD-14 dsgw210 + aarch64 decoder that is $n: refused ($m), nothing written" "[ $g != 0 ] && grep -q '$m' '$WORK/g14-$n.log' && [ ! -e '$WORK/o14-$n' ]" "rc=$g $(tail -n 1 "$WORK/g14-$n.log")"
done
mkpins "$WORK/arm-fake" "$WORK/arm64-static"
gen haos_dsgw210 "$WORK/arm64-static" "$WORK/o14-static" "$WORK/g14-static.log"; g=$?
mkpins "$WORK/arm-fake" "$WORK/arm64-fake"
ok "OTD-14 must not flag: the same ELF64 with only a PT_LOAD header builds" "[ $g = 0 ]" "rc=$g $(tail -n 1 "$WORK/g14-static.log")"
gen haos_other "$WORK/arm-fake" "$WORK/o14d" "$WORK/g14d.log"; g=$?
ok "OTD-14 a board without a pinned decoder architecture is refused" "[ $g != 0 ] && grep -q \"no decoder architecture pinned for compatible 'haos-otherboard'\" '$WORK/g14d.log' && [ ! -e '$WORK/o14d' ]" "rc=$g $(tail -n 1 "$WORK/g14d.log")"

echo "== pinned decoder, shipped-decoder self-check (OTD-16), window pin (OTD-17)"
M14="$WORK/x14/manifest.raucm"
ok "OTD-16 the signed manifest names the decoder: decoder_arch=aarch64, decoder_sha256 of the shipped file" "grep -qx 'decoder_arch=aarch64' '$M14' && grep -qx 'decoder_sha256=$(sha "$WORK/arm64-fake")' '$M14'" "$(grep decoder_ "$M14" 2>&1 | tr '\n' ' ')"
gen haos_dsgw210 "$WORK/arm64-static" "$WORK/o16a" "$WORK/g16a.log"; g=$?
ok "OTD-16 a valid aarch64 ELF that is not the pinned decoder is refused, nothing written" "[ $g != 0 ] && grep -q 'is not the pinned aarch64 decoder' '$WORK/g16a.log' && [ ! -e '$WORK/o16a' ]" "rc=$g $(tail -n 1 "$WORK/g16a.log")"
printf '#!/bin/sh\nshift\nxdelta3 "$@" | tr "\\000" "\\001"\n' > "$WORK/emu-bad"; chmod +x "$WORK/emu-bad"
GA_DELTA_EMU_aarch64="$WORK/emu-bad" gen haos_dsgw210 "$WORK/arm64-fake" "$WORK/o16b" "$WORK/g16b.log"; g=$?
ok "OTD-16 a shipped decoder that decodes wrong is never signed (self-check)" "[ $g != 0 ] && grep -q 'self-check: decoded' '$WORK/g16b.log' && [ ! -e '$WORK/o16b/haos_dsgw210-18.4.1.6.delta-from-BOSv1.6.3.raucb' ]" "rc=$g $(tail -n 1 "$WORK/g16b.log")"
GA_DELTA_EMU_aarch64="$WORK/no-such-emulator" gen haos_dsgw210 "$WORK/arm64-fake" "$WORK/o16c" "$WORK/g16c.log"; g=$?
ok "OTD-16 no emulator for the shipped decoder: refused, never falls back to the host xdelta3" "[ $g != 0 ] && grep -q 'cannot run the shipped aarch64 decoder' '$WORK/g16c.log'" "rc=$g $(tail -n 1 "$WORK/g16c.log")"
ok "OTD-16 the test overrides are loud (pins file + emulator)" "grep -q 'WARNING: GA_DELTA_DECODER_PINS=' '$WORK/g16c.log' && grep -q 'WARNING: GA_DELTA_EMU_aarch64=' '$WORK/g16c.log'" "$(grep -c WARNING "$WORK/g16c.log") warnings"
GW="$(sed -n 's/^WINDOW=\([0-9]*\)$/\1/p' "$GEN")"; HW="$(sed -n 's/^WINDOW="\${GA_DELTA_WINDOW:-\([0-9]*\)}".*/\1/p' "$HOOK_SRC")"
ok "OTD-17 generator window ($GW) = hook window ($HW)" "[ -n '$GW' ] && [ '$GW' = '$HW' ]"

echo "== armv7 (qemu-user)"
if command -v qemu-arm-static >/dev/null 2>&1 && { [ -x "${GA_OTD_ARM_STATIC:-/nonexistent}" ] || [ -x "${GA_OTD_ARM_ROOT:-/nonexistent}/usr/bin/xdelta3" ]; }; then
  # the static decoder the bundle ships (build-xdelta3-armv7.sh), else a Debian armhf root (Phase A)
  if [ -x "${GA_OTD_ARM_STATIC:-/nonexistent}" ]; then
    printf '#!/bin/sh\nexec qemu-arm-static "%s" "$@"\n' "$GA_OTD_ARM_STATIC" > "$WORK/arm-xdelta3"
  else
    printf '#!/bin/sh\nexec qemu-arm-static -L "%s" "%s/usr/bin/xdelta3" "$@"\n' "$GA_OTD_ARM_ROOT" "$GA_OTD_ARM_ROOT" > "$WORK/arm-xdelta3"
  fi
  chmod +x "$WORK/arm-xdelta3"
  newdev; DEC="$WORK/arm-xdelta3" runhook "$HOOK" rootfs GA_DELTA_MEM_KB=unlimited
  ok "OTD-11 armv7 decoder applies the generator's patch byte-exact (rootfs)" "[ \$(rc) = 0 ] && tgt_ok rootfs" "rc=$(rc) $(tail -n 3 "$D/out" | tr '\n' ' ')"
  DEC="$WORK/arm-xdelta3" runhook "$HOOK" kernel GA_DELTA_MEM_KB=unlimited
  ok "OTD-11 armv7 decoder applies (kernel)" "[ \$(rc) = 0 ] && tgt_ok kernel"
  newdev; corrupt "$D/bundle/rootfs.xdelta3"
  DEC="$WORK/arm-xdelta3" runhook "$HOOK" rootfs GA_DELTA_MEM_KB=unlimited
  ok "OTD-11 armv7: corrupted patch refused" "[ \$(rc) = 12 ] && [ -n \"\$(reason)\" ]"
  RSS="$(python3 -I -c 'import subprocess,resource,sys
subprocess.run([sys.argv[1],"-d","-c","-B","16777216","-s",sys.argv[2],sys.argv[3]],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
print(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)' "$WORK/arm-xdelta3" "$WORK/img/rootfs.N" "$WORK/x/rootfs.xdelta3")"
  ok "OTD-11 armv7 peak RSS of the apply (qemu-user incl. emulator) ${RSS} kB is below 64 MiB" "[ '${RSS:-999999}' -lt 65536 ]"
  if [ -x "${GA_OTD_ARM_STATIC:-/nonexistent}" ]; then
    GA_DELTA_DECODER_PINS="$REAL_PINS" GA_DELTA_EMU_armv7=qemu-arm-static gen haos_ihost "$GA_OTD_ARM_STATIC" "$WORK/o11" "$WORK/g11.log"; g=$?
    ok "OTD-11 the built armv7 decoder IS the pinned one (decoder-pins.tsv)" "grep -qP '^armv7\t$(sha "$GA_OTD_ARM_STATIC")\$' '$REAL_PINS'" "built $(sha "$GA_OTD_ARM_STATIC")"
    ok "OTD-11 must not flag: the real static armv7 decoder passes the generator for ihost" "[ $g = 0 ]" "rc=$g $(tail -n 1 "$WORK/g11.log")"
  fi
else
  SKIP "OTD-11 armv7 under qemu: set GA_OTD_ARM_ROOT to a Debian armhf root with usr/bin/xdelta3 (+ qemu-arm-static), or GA_OTD_ARM_STATIC=<static armv7 xdelta3>"
  [ -z "${GA_OTD_REQUIRE_ARM:-}" ] || { echo "FATAL: GA_OTD_REQUIRE_ARM set but no armv7 root" >&2; fail=$((fail+1)); }
fi

echo "== aarch64 (qemu-user, OTD-15)"
if command -v qemu-aarch64-static >/dev/null 2>&1 && [ -x "${GA_OTD_AARCH64_STATIC:-/nonexistent}" ]; then
  printf '#!/bin/sh\nexec qemu-aarch64-static "%s" "$@"\n' "$GA_OTD_AARCH64_STATIC" > "$WORK/arm64-xdelta3"; chmod +x "$WORK/arm64-xdelta3"
  newdev; DEC="$WORK/arm64-xdelta3" runhook "$HOOK" rootfs GA_DELTA_MEM_KB=unlimited
  ok "OTD-15 aarch64 decoder applies the generator's patch byte-exact (rootfs)" "[ \$(rc) = 0 ] && tgt_ok rootfs" "rc=$(rc) $(tail -n 3 "$D/out" | tr '\n' ' ')"
  DEC="$WORK/arm64-xdelta3" runhook "$HOOK" kernel GA_DELTA_MEM_KB=unlimited
  ok "OTD-15 aarch64 decoder applies (kernel)" "[ \$(rc) = 0 ] && tgt_ok kernel"
  newdev; corrupt "$D/bundle/rootfs.xdelta3"
  DEC="$WORK/arm64-xdelta3" runhook "$HOOK" rootfs GA_DELTA_MEM_KB=unlimited
  ok "OTD-15 aarch64: corrupted patch refused" "[ \$(rc) = 12 ] && [ -n \"\$(reason)\" ]"
  RSS64="$(python3 -I -c 'import subprocess,resource,sys
subprocess.run([sys.argv[1],"-d","-c","-B","16777216","-s",sys.argv[2],sys.argv[3]],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
print(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)' "$WORK/arm64-xdelta3" "$WORK/img/rootfs.N" "$WORK/x/rootfs.xdelta3")"
  ok "OTD-15 aarch64 peak RSS of the apply (qemu-user incl. emulator) ${RSS64} kB is below 64 MiB" "[ '${RSS64:-999999}' -lt 65536 ]"
  ok "OTD-15 the built aarch64 decoder IS the pinned one (decoder-pins.tsv)" "grep -qP '^aarch64\t$(sha "$GA_OTD_AARCH64_STATIC")\$' '$REAL_PINS'" "built $(sha "$GA_OTD_AARCH64_STATIC")"
  GA_DELTA_DECODER_PINS="$REAL_PINS" GA_DELTA_EMU_aarch64=qemu-aarch64-static gen haos_dsgw210 "$GA_OTD_AARCH64_STATIC" "$WORK/o15" "$WORK/g15.log"; g=$?
  ok "OTD-15 must not flag: the real static aarch64 decoder passes the generator for dsgw210 (real pins, shipped decoder decodes under qemu)" "[ $g = 0 ]" "rc=$g $(tail -n 1 "$WORK/g15.log")"
else
  SKIP "OTD-15 aarch64 under qemu: set GA_OTD_AARCH64_STATIC=<static aarch64 xdelta3 from build-xdelta3.sh aarch64> (+ qemu-aarch64-static)"
  [ -z "${GA_OTD_REQUIRE_AARCH64:-}" ] || { echo "FATAL: GA_OTD_REQUIRE_AARCH64 set but no aarch64 decoder/emulator" >&2; fail=$((fail+1)); }
fi

# ── condition before the first published delta (review B1) ───────────────────
# RAUC marks the target bad and rewrites the shared boot files BEFORE the slot
# hook runs, so a delta refused there costs the device its second slot for the
# whole full download. Until the hook refuses a wrong base in install-check -
# before anything is touched - no workflow or script may build delta bundles.
# (Seen here: this repo. A publisher in another repo is not.)
echo "== condition before the first published delta"
early_refusal() {  # <hook> — true when a wrong base is refused in install-check
  newdev; printf '\377' | dd of="$D/rootfs.A" bs=1 seek=1000000 conv=notrunc 2>/dev/null; cp "$1" "$D/bundle/hook"
  env -i PATH="$PATH" GA_DELTA_REASON_FILE="$D/reason" GA_DELTA_SYSTEM_CONF="$D/system.conf" GA_DELTA_CMDLINE="$D/cmdline" \
    GA_DELTA_DROP_CACHES="$D/drop_caches" GA_DELTA_DECODER="$(command -v xdelta3)" GA_OTD_LOG="$D/hooklog" TMPDIR="$D" \
    RAUC_SYSTEM_COMPATIBLE=haos-ihost /bin/sh "$D/bundle/hook" install-check > "$D/out" 2>&1 && return 1
  [ "$(reason)" = base_mismatch ]
}
publish_ok() {  # <hook> <tree> — false when <tree> builds deltas with a hook that refuses too late
  early_refusal "$1" && return 0
  [ -d "$2/.github/workflows" ] || { echo "no workflows in $2" >&2; return 1; }
  [ -z "$(callers "$2")" ]
}
callers() { grep -rl 'make-delta-bundle' "$1/.github/workflows" "$1/scripts" 2>/dev/null | grep -v '/scripts/ota-delta/'; }
ok "OTD-13 no workflow or script builds deltas while the base is only checked after the slot was marked bad" "publish_ok '$HOOK' '$ROOT'" "callers: $(callers "$ROOT" | tr '\n' ' ')"
mkdir -p "$WORK/pub/.github/workflows" "$WORK/pub/scripts"
echo '      - run: scripts/ota-delta/make-delta-bundle.sh --from a --to b' > "$WORK/pub/.github/workflows/release.yml"
printf '#!/bin/sh\necho base_mismatch > "$GA_DELTA_REASON_FILE"\nexit 12\n' > "$WORK/hook-early"
early_refusal "$HOOK" && EARLY=1 || EARLY=0
ok "OTD-13a must flag: a publishing workflow with a hook that does not refuse early" "! publish_ok '$WORK/hook-target' '$WORK/pub'"
ok "OTD-13b must not flag: the same workflow once install-check refuses a wrong base" "publish_ok '$WORK/hook-early' '$WORK/pub'"
echo "  INFO  the hook refuses a wrong base in install-check: $([ "$EARLY" = 1 ] && echo yes || echo 'not yet')"

# ── red proofs: remove ONE guard from a copy of the hook; THAT case must fail ─
echo "== red proofs: generator ELF guards (mutants of a copy of the live generator)"
# Each guard is deleted from a copy; the stub it exists for (pinned, so only this guard
# stands in the way) must then get past it. A mutation that changes nothing FAILS.
for v in "class32:wrong ELF class" "bigendian:is not little-endian" "dynamic:dynamically linked" "truncated:header is truncated"; do
  n="${v%%:*}"; m="${v#*:}"
  sed "/$m/d" "$GEN" > "$WORK/gen-mut"; chmod +x "$WORK/gen-mut"
  if cmp -s "$GEN" "$WORK/gen-mut"; then FAIL "OTD-R generator guard '$m' not found in the live generator"; continue; fi
  mkdir -p "$WORK/mutbin/ota-delta"; cp "$WORK/gen-mut" "$WORK/mutbin/ota-delta/make-delta-bundle.sh"; cp "$ROOT/scripts/ota-delta/rauc-hook-delta" "$WORK/mutbin/ota-delta/"; mkdir -p "$WORK/mutbin/lib"; cp "$ROOT/scripts/lib/sha-sidecar.sh" "$WORK/mutbin/lib/"
  mkpins "$WORK/arm-fake" "$WORK/arm64-$n"
  "$WORK/mutbin/ota-delta/make-delta-bundle.sh" --from "$WORK/in/haos_dsgw210-18.4.1.5.raucb" --to "$WORK/in/haos_dsgw210-18.4.1.6.raucb" --decoder "$WORK/arm64-$n" \
    --key "$WORK/ca/key.pem" --cert "$WORK/ca/cert.pem" --keyring "$WORK/ca/ca.pem" --out "$WORK/oR-$n" > "$WORK/gR-$n.log" 2>&1
  gr=$?
  # past the guard means: no longer refused for that reason AND the run got further - a
  # signed bundle (truncated: the next read fails on the short file, so the reason must change)
  if [ "$n" = truncated ]; then
    ok "OTD-R without the '$m' guard the $n stub is no longer refused for that reason" "! grep -q '$m' '$WORK/gR-$n.log'" "$(tail -n 1 "$WORK/gR-$n.log")"
  else
    ok "OTD-R without the '$m' guard the $n stub gets past it (a bundle is signed)" "[ $gr = 0 ] && ! grep -q '$m' '$WORK/gR-$n.log' && [ -s '$WORK/oR-$n/haos_dsgw210-18.4.1.6.delta-from-BOSv1.6.3.raucb' ]" "rc=$gr $(tail -n 1 "$WORK/gR-$n.log")"
  fi
done
mkpins "$WORK/arm-fake" "$WORK/arm64-fake"

echo "== red proofs (mutants)"
mutant() {  # <name> <expected case id> <old> <new>
  m="$WORK/mut-$1"
  python3 -I -c 'import sys
s=open(sys.argv[1]).read()
assert sys.argv[2] in s, "mutation target not found"
open(sys.argv[4],"w").write(s.replace(sys.argv[2],sys.argv[3],1))' "$HOOK_SRC" "$3" "$4" "$m" || { FAIL "OTD-R $1: mutation target not found in the hook"; return; }
  b_pass=$pass; b_fail=$fail; b_failed="$FAILED"; FAILED=""
  run_cases "$m" "MUT" >/dev/null
  got="$FAILED"; pass=$b_pass; fail=$b_fail; FAILED="$b_failed"
  if printf '%s' "$got" | tr ' ' '\n' | grep -qx "$2"; then PASS "OTD-R $1: removing the guard turns $2 red (all red: ${got# })"; else FAIL "OTD-R $1: guard removed but $2 stayed green" "failed: ${got:-none}"; fi
}
mutant base-check   MUT-04 '[ "$have" = "$from_sha" ] ||' 'true ||'
mutant target-check MUT-05 '[ "$got" != "$to_sha" ]' 'false'
mutant memcap       MUT-06 'ulimit -v "$MEM_KB"
      "$DECODER"' 'true
      "$DECODER"'
mutant running-slot MUT-07 '[ "$src" != "${dev:-}" ] ||' 'true ||'
mutant cache-pre    MUT-12a '[ -w "$DROP_CACHES" ] ||' 'true ||'
mutant cache-post   MUT-12b '{ echo 3 > "$DROP_CACHES"; } 2>/dev/null || cache_rc=1' '{ echo 3 > "$DROP_CACHES"; } 2>/dev/null'
mutant early-check  MUT-14a '    install-check)
        install_check ;;' '    install-check)
        : ;;'
mutant kernel-early MUT-14b '    for c in rootfs kernel; do
        RAUC_SLOT_CLASS="$c"' '    for c in rootfs; do
        RAUC_SLOT_CLASS="$c"'
mutant dry-run     MUT-14i '[ "$got" = "$to_sha" ] || refuse target_mismatch "dry run' 'true || refuse target_mismatch "dry run'
mutant decoder-arch MUT-14j '[ "$got" = "$want" ] || refuse decoder_arch' 'true || refuse decoder_arch'
mutant decoder-sha  MUT-14l '[ "$have_sha" = "$want_sha" ] || refuse decoder_hash' 'true || refuse decoder_hash'
mutant unknown-board MUT-14k '[ -n "$want" ] || refuse decoder_arch' 'true || refuse decoder_arch'
mutant signed-arch MUT-14n '[ -z "$arch" ] || [ "$want_arch" = "$arch" ] || refuse' 'true || refuse'
mutant empty-sha  MUT-14o 'is_sha "$want_sha" || refuse manifest_invalid' 'true || refuse manifest_invalid'
mutant sha-required MUT-14r 'mf_has decoder_sha256 || refuse' 'true || refuse'
mutant dispatch     MUT-09 'rootfs|kernel) delta_install; exit 0 ;;' 'rootfs) delta_install; exit 0 ;;'

echo
echo "ota_delta: $pass passed, $fail failed, $skip skipped"
[ "$fail" = 0 ]
