#!/bin/bash
# The iHost stays on U-Boot 2024.01, but HAOS 18.x rebased its global U-Boot
# patch (fileenv) onto 2026.04 and it no longer applies. Buildroot applies
# every global patch dir per package with no way to exclude one, so the iHost
# defconfig does NOT list $(BR2_EXTERNAL_HAOS_PATH)/patches. It lists
# buildroot-ihost/patches-haos/ instead: one symlink per HAOS package dir, and
# a real uboot/ dir holding the 2024.01 rebase of the same patch (carried from
# ha-operating-system 43cdc2283, where it builds the fielded iHost).
#
# docker-engine/ is a second real dir: the GA container floor
# (buildroot-external/container-floor.mk) builds docker-engine 29.10.2, and
# HAOS 18.3's bridge-subnet patch for 29.7.2 did not apply there. HAOS 18.4
# ships docker-engine 29.8.2 itself and rebased the patch to it, so the dir now
# holds a byte-identical copy of HAOS 18.4's patch (verified to apply with no
# fuzz, 2026-11-06). Follow-up: make the dir a symlink again and drop this
# special case (here, the dsgw210 check and both gate self-tests).
#
# linux/ is a third real dir: Buildroot reads a package's patches from
# <dir>/<pkg>/<version>/ INSTEAD of <dir>/<pkg>/ when that version directory
# exists, and HAOS 18.4 ships its kernel patches for 6.18.58
# (patches/linux/6.18.58/) plus the same set flat in patches/linux/. The iHost
# kernel is 6.12.y, so Buildroot falls back to the flat dir, and the flat 0002
# (vlan, HW tag insertion) no longer applies from 6.12.117 on: the same fix is
# upstream there (stable commit 04858d29d3f0), so the build would stop on a
# reversed patch. linux/<kernel version>/ therefore carries the HAOS patches
# that still apply: 0001 (ipv6 reachability test option) only. 0002 (vlan) is
# in the kernel (detected as "reversed" by patch --dry-run on 6.12.123,
# 2026-12-23); the 6.18.58-only 0003 (btusb quirk) is not for this kernel.
#
# This check keeps the mirror honest on every configure (fails, never skips):
#   * every package dir HAOS has must be mirrored (a new upstream patch dir
#     would otherwise silently not reach the iHost build);
#   * every symlink must resolve into haos/buildroot-external/patches;
#   * HAOS's uboot/ and docker-engine/ dirs must still hold exactly the one
#     patch we replace (docker-engine: byte-identical to the one we rebased,
#     sha256 pinned below), so an upstream change forces a re-check;
#   * the replacement dirs are real dirs holding exactly one patch (linux/:
#     one directory named like the kernel in the defconfig, holding the one
#     HAOS patch, byte-identical to upstream's).
set -euo pipefail
REPO=$(cd "$(dirname "$0")/../.." && pwd)
UP="$REPO/haos/buildroot-external/patches"
MIR="$REPO/buildroot-ihost/patches-haos"
# sha256 of HAOS 18.4's linux/0001 (ipv6 reachability-test option) that
# buildroot-ihost/patches-haos/linux/<kernel version>/0001 is a copy of.
LINUX_UP_PATCH=0001-ipv6-add-option-to-explicitly-enable-reachability-te.patch
LINUX_UP_SHA=86923d0c4c70d8ec91766058c8a455a110710cf5aab59353e07543d402eea4ee
# sha256 of HAOS 18.4's docker-engine/0001 (bridge-subnet protection, for
# docker-engine 29.8.2) that buildroot-ihost/patches-haos/docker-engine/0001
# is a copy of. PINNED: change it only after re-checking the rebase.
DOCKER_UP_PATCH=0001-bridge-protect-bridge-subnet-from-direct-external-ac.patch
DOCKER_UP_SHA=af9d953fa1c228a7a40208c5932fe2677ebdfb00d2013b0032fb090735617a6b
fail() { echo "check-haos-patch-mirror: FAIL: $*" >&2; exit 1; }
[ -d "$UP" ] || fail "$UP missing"
n=0
for d in "$UP"/*/; do
    p=$(basename "$d"); n=$((n+1))
    if [ "$p" = uboot ]; then
        [ -d "$MIR/uboot" ] && [ ! -L "$MIR/uboot" ] || fail "uboot/ must be a real dir in $MIR"
        up=$(cd "$UP/uboot" && ls)
        [ "$up" = "0001-CMD-read-string-from-fileinto-env.patch" ] \
            || fail "HAOS patches/uboot changed (now: $(echo $up)); re-check what the iHost 2024.01 replacement must carry"
        continue
    fi
    if [ "$p" = docker-engine ]; then
        [ -d "$MIR/docker-engine" ] && [ ! -L "$MIR/docker-engine" ] || fail "docker-engine/ must be a real dir in $MIR"
        up=$(cd "$UP/docker-engine" && ls)
        [ "$up" = "$DOCKER_UP_PATCH" ] \
            || fail "HAOS patches/docker-engine changed (now: $(echo $up)); re-check what the 29.8.2 replacement must carry"
        [ "$(sha256sum "$UP/docker-engine/$DOCKER_UP_PATCH" | cut -d' ' -f1)" = "$DOCKER_UP_SHA" ] \
            || fail "HAOS patches/docker-engine/$DOCKER_UP_PATCH changed upstream; re-check the 29.8.2 rebase, then update DOCKER_UP_SHA"
        [ "$(ls "$MIR/docker-engine" | wc -l)" = 1 ] && [ -f "$MIR/docker-engine/$DOCKER_UP_PATCH" ] && [ ! -L "$MIR/docker-engine/$DOCKER_UP_PATCH" ] \
            || fail "$MIR/docker-engine must hold exactly the rebased $DOCKER_UP_PATCH as a regular file"
        continue
    fi
    if [ "$p" = linux ]; then
        KV=$(sed -nE 's/^BR2_LINUX_KERNEL_CUSTOM_VERSION_VALUE="([0-9.]+)"/\1/p' "$REPO/buildroot-ihost/configs/ga_ihost_full_defconfig" | head -1)
        [ -n "$KV" ] || fail "no kernel version in ga_ihost_full_defconfig"
        [ -d "$MIR/linux" ] && [ ! -L "$MIR/linux" ] || fail "linux/ must be a real dir in $MIR (kernel $KV is not the kernel HAOS patches are written for)"
        up=$(cd "$UP/linux" && ls | tr '\n' ' ')
        [ "$up" = "$LINUX_UP_PATCH 0002-vlan-restore-HW-VLAN-tag-insertion-with-reorder_hdr-.patch 6.18.58 " ] \
            || fail "HAOS patches/linux changed (now: $up); re-check which of its patches the iHost kernel $KV still needs"
        [ "$(sha256sum "$UP/linux/$LINUX_UP_PATCH" | cut -d' ' -f1)" = "$LINUX_UP_SHA" ] \
            || fail "HAOS patches/linux/$LINUX_UP_PATCH changed upstream; re-check it against kernel $KV, then update LINUX_UP_SHA"
        [ "$(ls "$MIR/linux")" = "$KV" ] && [ -d "$MIR/linux/$KV" ] \
            || fail "$MIR/linux must hold exactly one directory named after the kernel version ($KV): Buildroot would not find it otherwise and drop the patch"
        [ "$(ls "$MIR/linux/$KV")" = "$LINUX_UP_PATCH" ] && [ -f "$MIR/linux/$KV/$LINUX_UP_PATCH" ] && [ ! -L "$MIR/linux/$KV/$LINUX_UP_PATCH" ] \
            || fail "$MIR/linux/$KV must hold exactly $LINUX_UP_PATCH as a regular file"
        cmp -s "$MIR/linux/$KV/$LINUX_UP_PATCH" "$UP/linux/$LINUX_UP_PATCH" \
            || fail "$MIR/linux/$KV/$LINUX_UP_PATCH is not byte-identical to HAOS's"
        # Buildroot does not check a kernel tarball that has no hash entry and says nothing (measured
        # 2026-12-23): a hash file of another kernel version is silently ignored. So the two flat hash files
        # must carry a sha256 line for exactly the kernel of the defconfig.
        PINS="$REPO/buildroot-ihost/board/sonoff/ihost/patches"
        for hf in "$PINS/linux/linux.hash" "$PINS/linux-headers/linux-headers.hash"; do
            [ -f "$hf" ] || fail "$hf is missing (the kernel tarball would be used unchecked)"
            grep -qE "^sha256  [0-9a-f]{64}  linux-$KV\.tar\.xz\$" "$hf" \
                || fail "$hf has no sha256 line for linux-$KV.tar.xz (the kernel tarball would be used unchecked)"
            [ "$(grep -cE '^sha256  [0-9a-f]{64}  linux-[0-9.]+\.tar\.xz$' "$hf")" = 1 ] \
                || fail "$hf must hold exactly one tarball line, the one of kernel $KV"
        done
        [ -z "$(find "$PINS/linux" "$PINS/linux-headers" -mindepth 1 -type d)" ] \
            || fail "a <version>/ directory under $PINS/linux or linux-headers would hide the flat GA patches and hash files"
        continue
    fi
    [ -L "$MIR/$p" ] || fail "HAOS patch dir '$p' is not mirrored in $MIR"
    [ "$(readlink -f "$MIR/$p")" = "$(readlink -f "$d")" ] || fail "$MIR/$p does not point at $d"
done
for m in "$MIR"/*; do
    [ -e "$UP/$(basename "$m")" ] || fail "$m mirrors a HAOS patch dir that no longer exists"
done
[ "$n" -gt 0 ] || fail "found zero HAOS patch dirs"
echo "check-haos-patch-mirror: OK ($n HAOS patch dirs, uboot replaced by the 2024.01 rebase, docker-engine by the shared rebase, verified on 29.10.2, linux by the per-version copy for kernel ${KV:-?})"
