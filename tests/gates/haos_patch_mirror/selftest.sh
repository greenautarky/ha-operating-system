#!/usr/bin/env bash
# Self-test for scripts/ihost/check-haos-patch-mirror.sh (a copy of the LIVE
# script runs inside a throwaway repo, so it resolves REPO there). The real
# upstream docker-engine patch is taken from haos/ (fails if haos/ is absent).
#   must-pass: the mirror as the iHost board has it (docker-engine and uboot
#              real dirs with one patch each, linux/ a real dir holding one
#              directory named like the kernel in the defconfig with HAOS's
#              0001, the rest symlinks)
#   must-fail: docker-engine back to a symlink (the 29.7.2 patch would meet
#              docker-engine 29.8.2), upstream docker patch changed, two
#              patches in the replacement dir, replacement patch is a symlink,
#              an upstream patch dir that is not mirrored, uboot replaced by a
#              symlink; linux/ back to a symlink (the flat HAOS 0002 would meet a
#              kernel that already has it), linux/<version> not named like the
#              defconfig kernel (Buildroot would not find it and silently drop
#              the patch), an extra patch there, a copy that differs from
#              HAOS's, HAOS's linux/0001 changed, HAOS's linux/ listing changed
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
live="$repo/scripts/ihost/check-haos-patch-mirror.sh"
up="$repo/haos/buildroot-external/patches"
LP=0001-ipv6-add-option-to-explicitly-enable-reachability-te.patch
LV=0002-vlan-restore-HW-VLAN-tag-insertion-with-reorder_hdr-.patch
KV=6.12.123
[ -x "$live" ] || { echo "FAIL: $live not executable"; exit 1; }
[ -d "$up/docker-engine" ] || { echo "FAIL: haos/ not checked out ($up/docker-engine missing)"; exit 1; }
[ -f "$up/linux/$LP" ] || { echo "FAIL: haos/ has no patches/linux/$LP"; exit 1; }
DP=0001-bridge-protect-bridge-subnet-from-direct-external-ac.patch
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
bad=0 n=0
mk() { # mk <name> : fixture repo $tmp/<name> mirroring the iHost layout
  local r="$tmp/$1" p
  mkdir -p "$r/scripts/ihost" "$r/buildroot-ihost/configs" "$r/haos/buildroot-external/patches/linux/6.18.58" "$r/buildroot-ihost/patches-haos/linux/$KV" "$r/haos/buildroot-external/patches/docker-engine" "$r/haos/buildroot-external/patches/uboot" \
           "$r/haos/buildroot-external/patches/systemd" "$r/buildroot-ihost/patches-haos/docker-engine" "$r/buildroot-ihost/patches-haos/uboot"
  cp "$live" "$r/scripts/ihost/"
  echo "BR2_LINUX_KERNEL_CUSTOM_VERSION_VALUE=\"$KV\"" > "$r/buildroot-ihost/configs/ga_ihost_full_defconfig"
  mkdir -p "$r/buildroot-ihost/board/sonoff/ihost/patches/linux" "$r/buildroot-ihost/board/sonoff/ihost/patches/linux-headers"
  echo "sha256  $(printf '%064d' 1)  linux-$KV.tar.xz" > "$r/buildroot-ihost/board/sonoff/ihost/patches/linux/linux.hash"
  echo "sha256  $(printf '%064d' 1)  linux-$KV.tar.xz" > "$r/buildroot-ihost/board/sonoff/ihost/patches/linux-headers/linux-headers.hash"
  cp "$up/linux/$LP" "$r/haos/buildroot-external/patches/linux/$LP"; cp "$up/linux/$LP" "$r/buildroot-ihost/patches-haos/linux/$KV/$LP"
  echo x > "$r/haos/buildroot-external/patches/linux/$LV"
  cp "$up/docker-engine/$DP" "$r/haos/buildroot-external/patches/docker-engine/"
  echo x > "$r/haos/buildroot-external/patches/uboot/0001-CMD-read-string-from-fileinto-env.patch"
  echo x > "$r/haos/buildroot-external/patches/systemd/0001-x.patch"
  echo rebased > "$r/buildroot-ihost/patches-haos/docker-engine/$DP"
  echo x > "$r/buildroot-ihost/patches-haos/uboot/0001-CMD-read-string-from-fileinto-env.patch"
  ln -s ../../haos/buildroot-external/patches/systemd "$r/buildroot-ihost/patches-haos/systemd"
}
case_() { # label want-rc substring repo
  local out rc; n=$((n+1))
  out="$("$tmp/$4/scripts/ihost/check-haos-patch-mirror.sh" 2>&1)"; rc=$?
  if [ "$rc" = "$2" ] && grep -qF -- "$3" <<<"$out"; then echo "  ok    $1 (rc=$rc)"
  else echo "  FAIL  $1 rc=$rc want $2 '$3' :: $out"; bad=1; fi
}
mk good;        case_ "must-pass/ihost-mirror" 0 "check-haos-patch-mirror: OK" good
mk sym;         rm -r "$tmp/sym/buildroot-ihost/patches-haos/docker-engine"; ln -s ../../haos/buildroot-external/patches/docker-engine "$tmp/sym/buildroot-ihost/patches-haos/docker-engine"
case_ "must-fail/docker-engine-symlink" 1 "docker-engine/ must be a real dir" sym
mk upchg;       echo changed >> "$tmp/upchg/haos/buildroot-external/patches/docker-engine/$DP"
case_ "must-fail/upstream-docker-patch-changed" 1 "changed upstream" upchg
mk two;         echo y > "$tmp/two/buildroot-ihost/patches-haos/docker-engine/0002-extra.patch"
case_ "must-fail/two-patches-in-replacement" 1 "exactly the rebased" two
mk lnk;         rm "$tmp/lnk/buildroot-ihost/patches-haos/docker-engine/$DP"; ln -s "$tmp/lnk/haos/buildroot-external/patches/docker-engine/$DP" "$tmp/lnk/buildroot-ihost/patches-haos/docker-engine/$DP"
case_ "must-fail/replacement-patch-is-symlink" 1 "regular file" lnk
mk newdir;      mkdir "$tmp/newdir/haos/buildroot-external/patches/rauc"
case_ "must-fail/upstream-dir-not-mirrored" 1 "'rauc' is not mirrored" newdir
mk ub;          rm -r "$tmp/ub/buildroot-ihost/patches-haos/uboot"; ln -s ../../haos/buildroot-external/patches/uboot "$tmp/ub/buildroot-ihost/patches-haos/uboot"
case_ "must-fail/uboot-symlink" 1 "uboot/ must be a real dir" ub
mk lsym;        rm -r "$tmp/lsym/buildroot-ihost/patches-haos/linux"; ln -s ../../haos/buildroot-external/patches/linux "$tmp/lsym/buildroot-ihost/patches-haos/linux"
case_ "must-fail/linux-symlink" 1 "linux/ must be a real dir" lsym
mk lver;        sed -i 's/6.12.123/6.12.99/' "$tmp/lver/buildroot-ihost/configs/ga_ihost_full_defconfig"
case_ "must-fail/linux-dir-not-named-like-the-kernel" 1 "named after the kernel version (6.12.99)" lver
mk lx;          echo y > "$tmp/lx/buildroot-ihost/patches-haos/linux/$KV/0002-extra.patch"
case_ "must-fail/linux-extra-patch" 1 "must hold exactly $LP" lx
mk ldiff;       echo changed >> "$tmp/ldiff/buildroot-ihost/patches-haos/linux/$KV/$LP"
case_ "must-fail/linux-copy-differs-from-haos" 1 "not byte-identical" ldiff
mk lup;         echo changed >> "$tmp/lup/haos/buildroot-external/patches/linux/$LP"
case_ "must-fail/haos-linux-0001-changed" 1 "changed upstream" lup
mk llist;       echo z > "$tmp/llist/haos/buildroot-external/patches/linux/0003-new.patch"
case_ "must-fail/haos-linux-listing-changed" 1 "HAOS patches/linux changed" llist
mk h1;   rm "$tmp/h1/buildroot-ihost/board/sonoff/ihost/patches/linux/linux.hash"
case_ "must-fail/linux-hash-missing" 1 "linux.hash is missing" h1
mk h2;   rm "$tmp/h2/buildroot-ihost/board/sonoff/ihost/patches/linux-headers/linux-headers.hash"
case_ "must-fail/linux-headers-hash-missing" 1 "linux-headers.hash is missing" h2
mk h3;   sed -i "s/linux-$KV/linux-6.12.115/" "$tmp/h3/buildroot-ihost/board/sonoff/ihost/patches/linux/linux.hash"
case_ "must-fail/linux-hash-stale-version" 1 "no sha256 line for linux-$KV.tar.xz" h3
mk h4;   sed -i "s/linux-$KV/linux-6.12.115/" "$tmp/h4/buildroot-ihost/board/sonoff/ihost/patches/linux-headers/linux-headers.hash"
case_ "must-fail/linux-headers-hash-stale-version" 1 "no sha256 line for linux-$KV.tar.xz" h4
mk h5;   echo "sha256  $(printf '%064d' 2)  linux-6.12.115.tar.xz" >> "$tmp/h5/buildroot-ihost/board/sonoff/ihost/patches/linux/linux.hash"
case_ "must-fail/linux-hash-two-tarball-lines" 1 "exactly one tarball line" h5
mk h6;   mkdir "$tmp/h6/buildroot-ihost/board/sonoff/ihost/patches/linux/$KV"
case_ "must-fail/gA-patch-version-dir-would-hide-flat-files" 1 "would hide the flat GA patches" h6
[ "$n" -ge 19 ] || { echo "FAIL: only $n cases ran"; exit 1; }
echo "$n cases ran"; exit "$bad"
