#!/usr/bin/env bash
# make-delta-bundle.sh — build a SIGNED RAUC delta bundle from two archived,
# shipped full bundles (ADR-0056).
#
#   make-delta-bundle.sh --from <N.raucb> --to <N+1.raucb> --decoder <static xdelta3> \
#       --key <key.pem> --cert <cert.pem> --keyring <keyring.pem> --out <dir>
#
# Output in <dir>:
#   <to-name>.delta-from-<N release>.raucb (+ .sha256)  the delta bundle
#   <to-name>.raucb (+ .sha256)                         the FULL bundle, copied
#                                                       unchanged: the fallback
#   <to-name>.delta-from-<N release>.json               sizes + hashes (report)
#
# The delta bundle: same compatible/version/[meta.ga] as the target, `rootfs`
# and `kernel` replaced by xdelta3 patches against the images of bundle N
# (installed through the `install` slot hook, see rauc-hook-delta), `boot` and
# `spl` carried in full, the target's own hook shipped as `hook-full`, the
# decoder shipped as `xdelta3`, and a [meta.ga-delta] section in the SIGNED
# manifest with from/to size + sha256 per image.
#
# The generator checks its own work before it signs: both inputs verify against
# the keyring, each patch is decoded on the host with the same window the
# device uses, and the result must equal the target image byte for byte.
#
# Needs: rauc, unsquashfs, xdelta3, sha256sum, awk. GA_RAUC overrides the rauc
# binary. Window and level are pinned (ADR-0056: 16 MiB window = ~53 MB RAM on
# the device; the device decodes with the same -B).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../lib/sha-sidecar.sh disable=SC1091
. "$HERE/../lib/sha-sidecar.sh"
RAUC="${GA_RAUC:-rauc}"
WINDOW=16777216
DELTA_FORMAT=1

die() { echo "make-delta-bundle: $*" >&2; exit 1; }
FROM="" TO="" DECODER="" KEY="" CERT="" KEYRING="" OUT="" INTERMEDIATE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --from) FROM="$2"; shift 2 ;;       --to) TO="$2"; shift 2 ;;
    --decoder) DECODER="$2"; shift 2 ;; --key) KEY="$2"; shift 2 ;;
    --cert) CERT="$2"; shift 2 ;;       --keyring) KEYRING="$2"; shift 2 ;;
    --intermediate) INTERMEDIATE="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
for v in FROM TO DECODER KEY CERT KEYRING OUT; do [ -n "${!v}" ] || die "--$(echo "$v" | tr '[:upper:]' '[:lower:]') is required"; done
for f in "$FROM" "$TO" "$DECODER" "$KEY" "$CERT" "$KEYRING"; do [ -f "$f" ] || die "no such file: $f"; done
for t in unsquashfs xdelta3 sha256sum awk "$RAUC"; do command -v "$t" >/dev/null 2>&1 || die "$t not found"; done

# The decoder must be an executable for the BOARD the bundle is for (a host
# binary would pass every host test and fail on the device): ELF, and the
# e_machine at offset 18 that the board's RAUC compatible pins below.
[ "$(head -c 4 "$DECODER" | od -An -c | tr -d ' ')" = '177ELF' ] || die "decoder is not an ELF file: $DECODER"

# decoder_machine <compatible> — "<e_machine as od prints it> <EI_CLASS> <arch> <name>" for the
# board, or failure. A pinned table, never derived from the decoder or the
# bundle (an audit must not take its expectation from what it audits); a board
# that is not listed gets no delta. Build the decoder with build-xdelta3.sh.
decoder_machine() {
  case "$1" in
    haos-ihost)   echo "2800 1 armv7 ARM (EM_ARM, armv7)" ;;
    haos-dsgw210) echo "b700 2 aarch64 ARM64 (EM_AARCH64, aarch64)" ;;
    *) return 1 ;;
  esac
}

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
sha() { sha256sum "$1" | awk '{ print $1 }'; }
size() { stat -c %s "$1"; }
mf_get() {  # <manifest> <group> <key>
  awk -v g="[$2]" -v k="$3" '/^\[/ { on = ($0 == g); next } on { i = index($0, "="); if (i && substr($0, 1, i - 1) == k) { print substr($0, i + 1); exit } }' "$1" | tr -d '\r'
}

extract() {  # <bundle> <dir> — after the signature check against the keyring
  "$RAUC" info --keyring "$KEYRING" "$1" >/dev/null 2>&1 || die "rauc info refuses $1 (signature does not verify against $KEYRING)"
  mkdir -p "$2"; unsquashfs -no-progress -f -d "$2" "$1" >/dev/null || die "cannot unpack $1"
  [ -f "$2/manifest.raucm" ] || die "$1 has no manifest.raucm"
}
extract "$FROM" "$WORK/from"
extract "$TO" "$WORK/to"
FM="$WORK/from/manifest.raucm"; TM="$WORK/to/manifest.raucm"

[ "$(mf_get "$FM" update compatible)" = "$(mf_get "$TM" update compatible)" ] || die "the two bundles differ in compatible"
COMPAT="$(mf_get "$TM" update compatible)"
WANT="$(decoder_machine "$COMPAT")" || die "no decoder architecture pinned for compatible '$COMPAT' - no delta for this board"
WANT_MACHINE="${WANT%% *}"; WANT="${WANT#* }"; WANT_CLASS="${WANT%% *}"; WANT="${WANT#* }"
WANT_ARCH="${WANT%% *}"; WANT_NAME="${WANT#* }"
GOT="$(od -An -tx1 -j18 -N2 "$DECODER" | tr -d ' ')"
[ "$GOT" = "$WANT_MACHINE" ] || die "decoder is not an $WANT_NAME binary for $COMPAT (e_machine $GOT): $DECODER"
# le <file> <offset> <bytes> - an unsigned little-endian integer (both boards are LE)
le() { od -An -tu1 -j"$2" -N"$3" "$1" | awk '{ for (i = 1; i <= NF; i++) b[n++] = $i } END { v = 0; for (i = n - 1; i >= 0; i--) v = v * 256 + b[i]; print v }'; }
[ "$(le "$DECODER" 4 1)" = "$WANT_CLASS" ] || die "decoder has the wrong ELF class for $COMPAT (EI_CLASS $(le "$DECODER" 4 1), want $WANT_CLASS): $DECODER"
[ "$(le "$DECODER" 5 1)" = 1 ] || die "decoder is not little-endian (EI_DATA $(le "$DECODER" 5 1)): $DECODER"
# no program interpreter: the device has no loader/libs for it (a dynamic Debian
# xdelta3 has the right machine and would only fail on the device, after RAUC
# marked the target slot bad). Walk the program headers for PT_INTERP (3).
DSIZE="$(size "$DECODER")"
[ "$DSIZE" -ge $(( WANT_CLASS == 2 ? 64 : 52 )) ] || die "decoder ELF header is truncated ($DSIZE bytes): $DECODER"
if [ "$WANT_CLASS" = 2 ]; then PHOFF="$(le "$DECODER" 32 8)"; PHENT="$(le "$DECODER" 54 2)"; PHNUM="$(le "$DECODER" 56 2)"
else PHOFF="$(le "$DECODER" 28 4)"; PHENT="$(le "$DECODER" 42 2)"; PHNUM="$(le "$DECODER" 44 2)"; fi
[ "$PHNUM" -le 64 ] || die "decoder has $PHNUM program headers - refused: $DECODER"
[ "$PHNUM" = 0 ] || [ $(( PHOFF + PHNUM * PHENT )) -le "$DSIZE" ] || die "decoder program headers lie outside the file - refused: $DECODER"
i=0; while [ "$i" -lt "$PHNUM" ]; do
  [ "$(le "$DECODER" $((PHOFF + i * PHENT)) 4)" != 3 ] || die "decoder is dynamically linked (has a program interpreter); ship a static build (build-xdelta3.sh): $DECODER"
  i=$((i + 1))
done
FROM_REL="$(mf_get "$FM" meta.ga release)"; TO_REL="$(mf_get "$TM" meta.ga release)"
[ -n "$FROM_REL" ] && [ -n "$TO_REL" ] || die "both bundles must carry [meta.ga] release"
[ "$FROM_REL" != "$TO_REL" ] || die "from and to are the same release ($FROM_REL)"
grep <<<"$FROM_REL" -Eq '^BOSv[0-9]+\.[0-9]+\.[0-9]+(-(rc|dev)[0-9]+)?$' || die "malformed release '$FROM_REL'"

# image filenames per class, from each manifest (never assumed)
img_file() { mf_get "$1" "image.$2" filename; }
for c in rootfs kernel; do
  ff="$(img_file "$FM" $c)"; tf="$(img_file "$TM" $c)"
  [ -n "$ff" ] && [ -n "$tf" ] || die "class $c missing in a manifest"
  [ -f "$WORK/from/$ff" ] && [ -f "$WORK/to/$tf" ] || die "image file for $c missing in a bundle"
done
# the install hook cannot be combined with pre/post-install hooks (rauc manifest rule).
# A manifest that cannot be read is a stop, never "no hooks" (could not look != no hit).
kernel_hooks() {  # <manifest> -> prints the kernel image's hooks; rc 2 if the manifest is unreadable
  [ -r "$1" ] || return 2
  mf_get "$1" image.kernel hooks
}
_khooks="$(kernel_hooks "$TM")" || die "cannot read the hooks of the target kernel image from $TM"
if grep -q 'post-install\|pre-install' <<<"$_khooks"; then
  die "the target kernel image has a pre/post-install hook (tryboot boards): not supported by the delta install hook"
fi

D="$WORK/delta"; mkdir -p "$D"
REPORT="$WORK/report.kv"; : > "$REPORT"
# Only a PINNED decoder is signed (review of #1295): the sha256 of the shipped file must
# be the one decoder-pins.tsv names for this arch. The ELF checks above catch the wrong
# kind of file; this catches a different file of the right kind.
PINS="${GA_DELTA_DECODER_PINS:-$HERE/decoder-pins.tsv}"
# Test overrides are LOUD (rule: a fallback must be loud): a signing run with either one
# set does not sign against the repo's pins / does not run the shipped decoder the normal way.
[ -z "${GA_DELTA_DECODER_PINS:-}" ] || echo "make-delta-bundle: WARNING: GA_DELTA_DECODER_PINS=$GA_DELTA_DECODER_PINS overrides decoder-pins.tsv - not for a release" >&2
for _v in GA_DELTA_EMU_armv7 GA_DELTA_EMU_aarch64; do
  [ -z "${!_v:-}" ] || echo "make-delta-bundle: WARNING: $_v=${!_v} overrides the qemu-user emulator for the self-check - not for a release" >&2
done
[ -f "$PINS" ] || die "no decoder pin file: $PINS"
DEC_SHA="$(sha "$DECODER")"
PIN_SHA="$(awk -F'\t' -v a="$WANT_ARCH" '!/^#/ && $1 == a { print $2; exit }' "$PINS")"
[ -n "$PIN_SHA" ] || die "no pinned $WANT_ARCH decoder in $PINS"
[ "$DEC_SHA" = "$PIN_SHA" ] || die "decoder is not the pinned $WANT_ARCH decoder (sha256 $DEC_SHA, pinned $PIN_SHA): $DECODER"
# The self-check below runs THE SHIPPED decoder, under the board's emulator (qemu-user),
# not the host xdelta3: a decoder that encodes fine on the host but decodes wrong on the
# device must never be signed. GA_DELTA_EMU_<arch>=native runs it directly (arm hosts).
case "$WANT_ARCH" in armv7) EMU="${GA_DELTA_EMU_armv7:-qemu-arm-static}" ;; aarch64) EMU="${GA_DELTA_EMU_aarch64:-qemu-aarch64-static}" ;; esac
if [ "$EMU" = native ]; then RUN_DEC=("$DECODER"); else
  command -v "$EMU" >/dev/null 2>&1 || die "$EMU not found - cannot run the shipped $WANT_ARCH decoder for the self-check"
  RUN_DEC=("$EMU" "$DECODER"); fi

META="[meta.ga-delta]
format=$DELTA_FORMAT
from_release=$FROM_REL
decoder_arch=$WANT_ARCH
decoder_sha256=$DEC_SHA"
for c in rootfs kernel; do
  src="$WORK/from/$(img_file "$FM" $c)"; dst="$WORK/to/$(img_file "$TM" $c)"
  patch="$D/$c.xdelta3"
  xdelta3 -9 -B "$WINDOW" -e -s "$src" "$dst" "$patch" || die "xdelta3 encode failed for $c"
  # check with THE SHIPPED decoder and the device's decode parameters: byte-exact or no bundle
  "${RUN_DEC[@]}" -d -c -B "$WINDOW" -s "$src" "$patch" > "$WORK/check.$c" || die "the shipped $WANT_ARCH decoder failed to decode $c"
  [ "$(sha "$WORK/check.$c")" = "$(sha "$dst")" ] || die "self-check: decoded $c differs from the target image"
  rm -f "$WORK/check.$c"
  META="$META
${c}_from_size=$(size "$src")
${c}_from_sha256=$(sha "$src")
${c}_to_size=$(size "$dst")
${c}_to_sha256=$(sha "$dst")"
  echo "$c patch $(size "$patch") bytes (target $(size "$dst"))" | tee -a "$REPORT" >&2
done

# the target's other payload files: boot, spl, the target's own hook
cp "$WORK/to/$(mf_get "$TM" hooks filename)" "$D/hook-full"
cp "$HERE/rauc-hook-delta" "$D/hook"
cp "$DECODER" "$D/xdelta3"; chmod 0755 "$D/xdelta3" "$D/hook"
for g in $(awk '/^\[image\./ { g = $0; gsub(/[][]/, "", g); sub(/^image\./, "", g); print g }' "$TM"); do
  case "$g" in rootfs|kernel) continue ;; esac
  f="$(img_file "$TM" "$g")"; cp "$WORK/to/$f" "$D/$f"
done

# manifest: the target's, with rootfs/kernel swapped for the patches. The
# build-time keys rauc regenerates (sha256, size, verity-*) are dropped.
awk '
  /^\[/ { hk = ($0 == "[hooks]"); cls = ""; if ($0 == "[image.rootfs]") cls = "rootfs"; else if ($0 == "[image.kernel]") cls = "kernel"; print; next }
  /^(sha256|size|verity-hash|verity-salt|verity-size)=/ { next }
  cls != "" && /^filename=/ { print "filename=" cls ".xdelta3"; print "hooks=install;"; next }
  cls != "" && /^hooks=/ { next }
  # the bundle hook must run install-check: the delta hook checks the running
  # slots there, before RAUC touches a slot or the boot files (#2285 B1)
  hk && /^hooks=/ { if ($0 !~ /install-check/) { sub(/;?$/, ";install-check;") } print; next }
  { print }
' "$TM" > "$D/manifest.raucm"
printf '\n%s\n' "$META" >> "$D/manifest.raucm"

TO_NAME="$(basename "$TO" .raucb)"
DNAME="$TO_NAME.delta-from-$FROM_REL.raucb"
mkdir -p "$OUT"; rm -f "$OUT/$DNAME" "$OUT/$DNAME.sha256"
BUNDLE_ARGS=(--cert "$CERT" --key "$KEY" --keyring "$KEYRING")
[ -z "$INTERMEDIATE" ] || BUNDLE_ARGS+=(--intermediate "$INTERMEDIATE")
"$RAUC" bundle "${BUNDLE_ARGS[@]}" "$D" "$OUT/$DNAME" >&2 || die "rauc bundle failed"
# the signed result must verify and carry what the device will read
"$RAUC" info --keyring "$KEYRING" "$OUT/$DNAME" >/dev/null || die "the delta bundle does not verify"
extract "$OUT/$DNAME" "$WORK/verify"
grep <<<"$(mf_get "$WORK/verify/manifest.raucm" hooks hooks)" -q 'install-check' || die "the signed manifest does not run the install-check hook"
[ "$(mf_get "$WORK/verify/manifest.raucm" meta.ga-delta rootfs_to_sha256)" = "$(sha "$WORK/to/$(img_file "$TM" rootfs)")" ] || die "the signed manifest does not carry the target hash"
ga_write_sha_sidecar "$OUT/$DNAME"

# the full bundle: the fallback, unchanged
if [ "$(readlink -f "$TO")" != "$(readlink -f "$OUT/$TO_NAME.raucb")" ]; then cp -f "$TO" "$OUT/$TO_NAME.raucb"; fi
ga_write_sha_sidecar "$OUT/$TO_NAME.raucb"

{ printf '{"from_release":"%s","to_release":"%s","delta_bytes":%s,"full_bytes":%s,"delta_sha256":"%s"}\n' \
    "$FROM_REL" "$TO_REL" "$(size "$OUT/$DNAME")" "$(size "$OUT/$TO_NAME.raucb")" "$(sha "$OUT/$DNAME")"; } > "$OUT/${DNAME%.raucb}.json"
echo "make-delta-bundle: $OUT/$DNAME ($(size "$OUT/$DNAME") bytes, full $(size "$OUT/$TO_NAME.raucb"))" >&2
