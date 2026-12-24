#!/usr/bin/env bash
# check-bootloader-shipped.sh — the FINISHED artifacts carry the bootloader the repo pins (Odoo #1277, ADR-0047).
#
#   scripts/check-bootloader-shipped.sh --expected <board dir>/spl-img.sha256 --bundle <x.raucb>
#                                       --image <x.img[.xz]> [--image ...] [--unsquashfs BIN] [--work DIR]
#
# check-bootloader-hash.sh looks at u-boot-rockchip.bin right after the Buildroot build; this looks at what
# is SHIPPED, after the bundle and the image exist (ga_build.sh, every mode, after "Rename images"):
#   1. the bundle manifest's [image.spl] sha256            == the pinned sha256 of spl.img
#   2. spl.img inside the bundle                           == the pinned sha256
#   3. every disk image, bytes [32 KiB, 16 MiB)            == spl.img of the bundle from byte 32 KiB on
# Anything that cannot be read is a FAILURE (exit 2), never a pass: a missing bundle, image, constant or
# tool, a manifest without [image.spl], an image shorter than 16 MiB. Exit 1 = a mismatch.
set -uo pipefail
EXP=""; BUNDLE=""; IMGS=(); UNSQ="${UNSQUASHFS:-}"; WORKD=""
while (($#)); do
  case "$1" in
    --expected) EXP="${2:-}"; shift 2 ;;
    --bundle) BUNDLE="${2:-}"; shift 2 ;;
    --image) IMGS+=("${2:-}"); shift 2 ;;
    --unsquashfs) UNSQ="${2:-}"; shift 2 ;;
    --work) WORKD="${2:-}"; shift 2 ;;
    *) echo "check-bootloader-shipped: unknown argument $1" >&2; exit 2 ;;
  esac
done
die() { echo "check-bootloader-shipped: $*" >&2; exit 2; }
[[ -n "$EXP" && -n "$BUNDLE" && ${#IMGS[@]} -gt 0 ]] || die "usage: $0 --expected FILE --bundle FILE --image FILE [--image FILE]..."
[[ -f "$EXP" ]] || die "the pinned sha256 file $EXP does not exist - not a pass"
want="$(sed -n 's/^\([0-9a-f]\{64\}\)[[:space:]].*/\1/p' "$EXP" | head -n 1)"
[[ -n "$want" ]] || die "$EXP holds no sha256 line (64 hex, two spaces, name) - not a pass"
[[ -f "$BUNDLE" ]] || die "the bundle $BUNDLE does not exist - not a pass"
for i in "${IMGS[@]}"; do [[ -f "$i" ]] || die "the image $i does not exist - not a pass"; done
[[ -n "$UNSQ" ]] || UNSQ="$(command -v unsquashfs || true)"
[[ -n "$UNSQ" && -x "$UNSQ" ]] || die "unsquashfs not found - the bundle cannot be read, not a pass"
command -v xz > /dev/null || die "xz not found - not a pass"
if [[ -n "$WORKD" ]]; then rm -rf "$WORKD"; mkdir -p "$WORKD" || die "cannot create $WORKD"; T="$WORKD"; else T="$(mktemp -d)"; fi
trap 'rm -rf "$T"' EXIT

mf="$("$UNSQ" -cat "$BUNDLE" manifest.raucm 2> /dev/null)" || die "cannot read manifest.raucm from $BUNDLE - not a pass"
msha="$(sed -n '/^\[image\.spl\]/,/^$/s/^sha256=//p' <<<"$mf" | head -n 1 | tr -d '\r')"
[[ -n "$msha" ]] || die "the manifest of $BUNDLE has no [image.spl] sha256 - not a pass"
if [[ "$msha" != "$want" ]]; then
  echo "ERROR: the bundle manifest's [image.spl] sha256 is ${msha} but the repo pins ${want} ($EXP): the bundle does not carry the pinned bootloader." >&2
  exit 1
fi
"$UNSQ" -n -d "$T/x" "$BUNDLE" spl.img > /dev/null 2>&1 || die "cannot extract spl.img from $BUNDLE - not a pass"
[[ -f "$T/x/spl.img" ]] || die "spl.img is not in $BUNDLE - not a pass"
got="$(sha256sum < "$T/x/spl.img" | cut -d' ' -f1)"
if [[ "$got" != "$want" ]]; then
  echo "ERROR: spl.img inside $BUNDLE has sha256 ${got} but the repo pins ${want} ($EXP)." >&2
  exit 1
fi
rc=0
for i in "${IMGS[@]}"; do
  case "$i" in
    *.xz) xz -dc < "$i" 2> /dev/null | head -c 16777216 > "$T/head" || true ;;
    *) head -c 16777216 "$i" > "$T/head" || die "cannot read $i" ;;
  esac
  [[ "$(stat -c %s "$T/head")" -eq 16777216 ]] || die "the image $i is shorter than 16 MiB or cannot be decompressed - not a pass"
  if ! cmp -s -i 32768 "$T/head" "$T/x/spl.img" 32768; then
    echo "ERROR: the disk image $i does not carry spl.img at 32 KiB (bytes [32 KiB, 16 MiB) differ from the bundle's spl.img)." >&2
    rc=1
  fi
done
[[ $rc -eq 0 ]] || exit 1
echo "check-bootloader-shipped: bundle manifest, spl.img in the bundle and ${#IMGS[@]} disk image(s) carry spl.img ${want:0:16}... (the repo pin, $EXP)"
