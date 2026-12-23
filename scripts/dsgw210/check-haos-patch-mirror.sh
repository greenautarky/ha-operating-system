#!/bin/bash
# The DSGW-210 board lists buildroot-dsgw210/patches-haos/ as its global patch
# dir instead of HAOS's own patches/ dir, for one reason: the GA container floor
# (buildroot-external/container-floor.mk) builds docker-engine 29.10.2, and
# HAOS 18.3's bridge-subnet patch for 29.7.2 does not apply to it (buildroot
# applies patches with no fuzz). The iHost board already carries that patch
# rebased onto 29.9.3, verified on 29.10.2 (buildroot-ihost/patches-haos/docker-engine/); this board
# points at the same directory so there is one copy to maintain. Every other
# HAOS patch dir is mirrored as a symlink. U-Boot is 2026.04 here, the version
# HAOS's own uboot patch is written for, so uboot/ is a plain symlink (the
# iHost stays on 2024.01 and carries a rebase).
#
# linux/ is the one real dir besides docker-engine's: Buildroot reads a package's
# patches from <dir>/<pkg>/<version>/ INSTEAD of <dir>/<pkg>/ when that version
# directory exists, and HAOS 18.4 ships its kernel patches for 6.18.58
# (patches/linux/6.18.58/) plus the same set flat in patches/linux/. This
# board's kernel is another 6.18.y, so a symlink to HAOS's dir falls back to the
# flat set, and the flat 0002 (vlan, HW tag insertion) does not apply to a
# kernel that already has the fix (6.18.71 does; detected as "reversed" by
# patch --dry-run, 2026-12-23): the build would stop. linux/<kernel version>/
# therefore carries the HAOS patches that still apply: 0001 (ipv6 reachability
# test option) only. The 6.18.58-only 0003 (btusb quirk for a USB Bluetooth id)
# is in 6.18.71 as well. A kernel bump to another 6.18.y fails here until the
# directory is renamed and the three HAOS patches are judged again.
#
# This check keeps the mirror honest on every configure (fails, never skips):
#   * every package dir HAOS has must be mirrored (a new upstream patch dir
#     would otherwise silently not reach this board's build);
#   * every symlink must resolve into haos/buildroot-external/patches, except
#     docker-engine, which must resolve to the iHost board's real dir;
#   * that real dir must still be the one rebased patch
#     (scripts/ihost/check-haos-patch-mirror.sh holds it against HAOS's);
#   * linux/ must be a real dir holding exactly one directory named like the
#     kernel in dsgw210_defconfig, holding exactly HAOS's 0001, byte-identical
#     (sha256 pinned below), and HAOS's linux/ listing must be the one judged;
#   * nothing in the mirror may be a package dir HAOS no longer has.
set -euo pipefail
shopt -s nullglob
REPO=$(cd "$(dirname "$0")/../.." && pwd)
UP="$REPO/haos/buildroot-external/patches"
MIR="$REPO/buildroot-dsgw210/patches-haos"
IHOST_DE="$REPO/buildroot-ihost/patches-haos/docker-engine"
# sha256 of HAOS 18.4's linux/0001 (ipv6 reachability-test option) that
# patches-haos/linux/<kernel version>/0001 is a copy of. PINNED: change it only
# after re-checking the patch against the board's kernel.
LINUX_UP_PATCH=0001-ipv6-add-option-to-explicitly-enable-reachability-te.patch
LINUX_UP_SHA=86923d0c4c70d8ec91766058c8a455a110710cf5aab59353e07543d402eea4ee
fail() { echo "check-dsgw210-haos-patch-mirror: FAIL: $*" >&2; exit 1; }
[ -d "$UP" ] || fail "$UP missing"
[ -d "$MIR" ] || fail "$MIR missing"
[ -d "$IHOST_DE" ] && [ ! -L "$IHOST_DE" ] || fail "$IHOST_DE must be a real dir (the rebased docker-engine patch)"
[ "$(ls "$IHOST_DE" | wc -l)" = 1 ] || fail "$IHOST_DE must hold exactly one patch"
n=0
for d in "$UP"/*/; do
    p=$(basename "$d"); n=$((n+1))
    if [ "$p" = linux ]; then
        KV=$(sed -nE 's/^BR2_LINUX_KERNEL_CUSTOM_VERSION_VALUE="([0-9.]+)"/\1/p' "$REPO/buildroot-dsgw210/configs/dsgw210_defconfig" | head -1)
        [ -n "$KV" ] || fail "no kernel version in dsgw210_defconfig"
        # The tarball hash is not enforced by this Buildroot (BR2_DOWNLOAD_FORCE_CHECK_HASHES is off): a hash
        # file of another kernel version is silently ignored and the tarball is used unchecked. So the pins
        # that name the kernel must agree with the defconfig here (measured 2026-12-23, real `make linux-patch`).
        PINS="$REPO/buildroot-dsgw210/board/dusun/dsgw210/patches"
        grep -qE "^sha256  [0-9a-f]{64}  linux-$KV\.tar\.xz\$" "$PINS/linux/linux.hash" \
            || fail "$PINS/linux/linux.hash has no sha256 line for linux-$KV.tar.xz (the kernel tarball would be used unchecked)"
        grep -qE "^sha256  [0-9a-f]{64}  linux-$KV\.tar\.xz\$" "$PINS/linux-headers/$KV/linux-headers.hash" 2>/dev/null \
            || fail "$PINS/linux-headers/$KV/linux-headers.hash missing or without a sha256 line for linux-$KV.tar.xz"
        grep -qF "patches/linux-headers/$KV/linux-headers.hash" "$REPO/buildroot-dsgw210/external.mk" \
            || fail "buildroot-dsgw210/external.mk does not point LINUX_HEADERS_HASH_FILES at linux-headers/$KV/"
        [ -d "$MIR/linux" ] && [ ! -L "$MIR/linux" ] || fail "linux/ must be a real dir in $MIR (kernel $KV is not the kernel HAOS patches are written for)"
        up=$(cd "$UP/linux" && ls | tr '\n' ' ')
        [ "$up" = "$LINUX_UP_PATCH 0002-vlan-restore-HW-VLAN-tag-insertion-with-reorder_hdr-.patch 6.18.58 " ] \
            || fail "HAOS patches/linux changed (now: $up); re-check which of its patches kernel $KV still needs"
        [ "$(sha256sum "$UP/linux/$LINUX_UP_PATCH" | cut -d' ' -f1)" = "$LINUX_UP_SHA" ] \
            || fail "HAOS patches/linux/$LINUX_UP_PATCH changed upstream; re-check it against kernel $KV, then update LINUX_UP_SHA"
        [ "$(ls "$MIR/linux")" = "$KV" ] && [ -d "$MIR/linux/$KV" ] \
            || fail "$MIR/linux must hold exactly one directory named after the kernel version ($KV): Buildroot would not find it otherwise and drop the patch"
        [ "$(ls "$MIR/linux/$KV")" = "$LINUX_UP_PATCH" ] && [ -f "$MIR/linux/$KV/$LINUX_UP_PATCH" ] && [ ! -L "$MIR/linux/$KV/$LINUX_UP_PATCH" ] \
            || fail "$MIR/linux/$KV must hold exactly $LINUX_UP_PATCH as a regular file"
        cmp -s "$MIR/linux/$KV/$LINUX_UP_PATCH" "$UP/linux/$LINUX_UP_PATCH" \
            || fail "$MIR/linux/$KV/$LINUX_UP_PATCH is not byte-identical to HAOS's"
        continue
    fi
    [ -L "$MIR/$p" ] || fail "HAOS patch dir '$p' is not mirrored in $MIR"
    if [ "$p" = docker-engine ]; then
        [ "$(readlink -f "$MIR/$p")" = "$(readlink -f "$IHOST_DE")" ] \
            || fail "$MIR/docker-engine must resolve to $IHOST_DE (the shared rebase, verified on 29.9.3 and 29.10.2), not to HAOS's 29.7.2 patch"
        continue
    fi
    [ "$(readlink -f "$MIR/$p")" = "$(readlink -f "$d")" ] || fail "$MIR/$p does not point at $d"
done
for m in "$MIR"/*; do
    [ -e "$UP/$(basename "$m")" ] || fail "$m mirrors a HAOS patch dir that no longer exists"
done
[ "$n" -gt 0 ] || fail "found zero HAOS patch dirs"
echo "check-dsgw210-haos-patch-mirror: OK ($n HAOS patch dirs mirrored, docker-engine = the shared rebase, verified on 29.10.2, linux = the per-version copy for kernel ${KV:-?})"
