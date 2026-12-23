#!/usr/bin/env bash
# check-uboot-reproducible.sh — build U-Boot twice and require byte-identical output.
#
# The builder half of the bootloader check (Odoo #1277, ADR-0047): the RAUC hook skips
# the bootloader write only when spl.img equals the disk, which needs two builds of an
# unchanged bootloader to be byte-identical. The static half (the pin is wired and
# constant) is tests/gates/uboot_reproducible; this one needs the toolchain, so it runs
# on the build host, not in CI. Run it when anything U-Boot-related changes (version,
# patch, config fragment, rkbin/ATF blob, toolchain) and before a release cut.
#
#   scripts/check-uboot-reproducible.sh <ihost|dsgw210> <work-dir> [--control]
#
# <work-dir> is YOUR OWN directory on the build host (never a shared tree, never /tmp):
# the Buildroot output tree is created there and reused, so only the first run builds the
# toolchain. Heavy: run with nice/ionice and never beside a running bake. Builds `uboot`
# only, twice, with `uboot-dirclean` in between and a pause so that an unpinned build
# WOULD differ (the timestamps have a one-second resolution).
#   --control   build with the pin switched off (GA_UBOOT_SOURCE_DATE_EPOCH empty): the
#               check must then FAIL. Proof that the comparison can go red.
# Exit 0 = identical (or, with --control, different as expected); 1 = the verdict is wrong;
# 2 = could not build / compare.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BOARD="${1:-}"; WORK="${2:-}"; CONTROL=0; [[ "${3:-}" == "--control" ]] && CONTROL=1
case "$BOARD" in
  ihost)   BD=buildroot-ihost;   DEF=ga_ihost_full_defconfig ;;
  dsgw210) BD=buildroot-dsgw210; DEF=dsgw210_defconfig ;;
  *) echo "usage: $0 <ihost|dsgw210> <work-dir> [--control]" >&2; exit 2 ;;
esac
[[ -n "$WORK" && "$WORK" != /tmp* && "$WORK" != "$REPO" ]] || { echo "FATAL: give your own work dir (not /tmp, not the repo)" >&2; exit 2; }
[[ -e "$REPO/haos/buildroot/Makefile" ]] || { echo "FATAL: haos/buildroot is not checked out (git submodule update --init --recursive haos)" >&2; exit 2; }
if pgrep -f 'ga_build.sh|ga-bake' > /dev/null; then echo "FATAL: a bake is running - not building beside it" >&2; exit 2; fi
bash "$REPO/scripts/apply-haos-patches.sh" > /dev/null || { echo "FATAL: haos patches do not apply" >&2; exit 2; }

export FORCE_UNSAFE_CONFIGURE=1 BR2_DL_DIR="${BR2_DL_DIR:-$WORK/dl}"
O="$WORK/out-$BOARD"; mkdir -p "$WORK/res" "$BR2_DL_DIR"
EXT="$REPO/haos/buildroot-external:$REPO/$BD:$REPO/buildroot-external"
M=(nice -n 19 ionice -c3 make -C "$REPO/haos/buildroot" "O=$O" "BR2_EXTERNAL=$EXT")
OPT=(); [[ $CONTROL -eq 1 ]] && OPT=(GA_UBOOT_SOURCE_DATE_EPOCH=)
[[ -f "$O/.config" ]] || "${M[@]}" "$DEF" > "$WORK/res/$BOARD.defconfig.log" 2>&1 || { echo "FATAL: defconfig failed" >&2; exit 2; }

# U-Boot copies bl31/ram_init from images/ before it builds: `make uboot` alone does not install them
"${M[@]}" -j"${JOBS:-4}" rockchip-blobs arm-trusted-firmware rockchip-rkbin > "$WORK/res/$BOARD.deps.log" 2>&1 || true
build() {  # <n>
  "${M[@]}" "${OPT[@]}" uboot-dirclean > /dev/null 2>&1
  "${M[@]}" "${OPT[@]}" -j"${JOBS:-4}" uboot > "$WORK/res/$BOARD.build$1.log" 2>&1 || { echo "FATAL: U-Boot build $1 failed (see $WORK/res/$BOARD.build$1.log)" >&2; exit 2; }
  cp -f "$O/images/u-boot-rockchip.bin" "$WORK/res/$BOARD.$1.bin" || { echo "FATAL: no u-boot-rockchip.bin" >&2; exit 2; }
  echo "build $1 at $(date -u +%FT%TZ): $(sha256sum "$WORK/res/$BOARD.$1.bin" | cut -c1-16)  $(strings -a "$WORK/res/$BOARD.$1.bin" | awk '/^U-Boot 20/{print; exit}')"
}
build 1; sleep 65; build 2
A="$WORK/res/$BOARD.1.bin"; B="$WORK/res/$BOARD.2.bin"
n="$(cmp -l "$A" "$B" | wc -l)"
echo "$BOARD: $(stat -c %s "$A") bytes, $n differing byte(s) between the two builds"
if [[ $n -gt 0 ]]; then cmp -l "$A" "$B" | awk '{printf "  offset 0x%x: %s vs %s (octal)\n",$1-1,$2,$3}' | head -80; fi
if [[ $CONTROL -eq 1 ]]; then
  [[ $n -gt 0 ]] && { echo "control OK: without the pin the builds differ, so the check can go red"; exit 0; }
  echo "CONTROL FAILED: two UNPINNED builds were identical - the check proves nothing" >&2; exit 1
fi
[[ $n -eq 0 ]] && { echo "PASS: two builds are byte-identical"; exit 0; }
echo "FAIL: U-Boot is not reproducible - the RAUC hook would rewrite the bootloader on every OTA" >&2; exit 1
