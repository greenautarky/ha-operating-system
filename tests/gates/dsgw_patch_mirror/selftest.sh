#!/usr/bin/env bash
# Self-test for scripts/dsgw210/check-haos-patch-mirror.sh: a copy of the LIVE
# script runs inside throwaway fixture repos, so it resolves REPO there.
#   must-pass: the mirror as the DSGW-210 board has it (docker-engine ->
#              the iHost board's rebased dir, every other HAOS dir a symlink)
#   must-fail: docker-engine pointing at HAOS's 29.7.2 patch (it would meet
#              docker-engine 29.8.2), an upstream patch dir that is not
#              mirrored, a mirror entry HAOS no longer has, a mirror symlink
#              pointing elsewhere, a mirror entry that is a real dir, the
#              iHost rebase dir missing or holding two patches, an empty
#              upstream patch set (zero dirs inspected); linux/ back to a
#              symlink (the flat HAOS 0002 would meet a kernel that already
#              has it), linux/<version> not named like the defconfig kernel
#              (Buildroot would not find it and silently drop the patch), an
#              extra patch there, a copy that differs from HAOS's, HAOS's
#              linux/0001 changed, HAOS's linux/ listing changed
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
live="$repo/scripts/dsgw210/check-haos-patch-mirror.sh"
up="$repo/haos/buildroot-external/patches"
LP=0001-ipv6-add-option-to-explicitly-enable-reachability-te.patch
LV=0002-vlan-restore-HW-VLAN-tag-insertion-with-reorder_hdr-.patch
KV=6.18.71
[ -f "$up/linux/$LP" ] || { echo "FAIL: haos/ not checked out ($up/linux/$LP missing)"; exit 1; }
[ -x "$live" ] || { echo "FAIL: $live not executable"; exit 1; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
bad=0 n=0
mk() { # mk <name> : fixture repo $tmp/<name>
  local r="$tmp/$1" p
  mkdir -p "$r/scripts/dsgw210" "$r/buildroot-dsgw210/patches-haos" "$r/buildroot-ihost/patches-haos/docker-engine"
  for p in docker-engine uboot systemd; do mkdir -p "$r/haos/buildroot-external/patches/$p"; echo x > "$r/haos/buildroot-external/patches/$p/0001-x.patch"; done
  mkdir -p "$r/haos/buildroot-external/patches/linux/6.18.58" "$r/buildroot-dsgw210/patches-haos/linux/$KV" "$r/buildroot-dsgw210/configs"
  cp "$up/linux/$LP" "$r/haos/buildroot-external/patches/linux/$LP"; cp "$up/linux/$LP" "$r/buildroot-dsgw210/patches-haos/linux/$KV/$LP"
  echo x > "$r/haos/buildroot-external/patches/linux/$LV"
  echo "BR2_LINUX_KERNEL_CUSTOM_VERSION_VALUE=\"$KV\"" > "$r/buildroot-dsgw210/configs/dsgw210_defconfig"
  mkdir -p "$r/buildroot-dsgw210/board/dusun/dsgw210/patches/linux" "$r/buildroot-dsgw210/board/dusun/dsgw210/patches/linux-headers/$KV"
  echo "sha256  $(printf '%064d' 1)  linux-$KV.tar.xz" > "$r/buildroot-dsgw210/board/dusun/dsgw210/patches/linux/linux.hash"
  echo "sha256  $(printf '%064d' 1)  linux-$KV.tar.xz" > "$r/buildroot-dsgw210/board/dusun/dsgw210/patches/linux-headers/$KV/linux-headers.hash"
  echo "LINUX_HEADERS_HASH_FILES = \$(X)/board/dusun/dsgw210/patches/linux-headers/$KV/linux-headers.hash" > "$r/buildroot-dsgw210/external.mk"
  cp "$live" "$r/scripts/dsgw210/"
  echo rebased > "$r/buildroot-ihost/patches-haos/docker-engine/0001-rebased.patch"
  ln -s ../../buildroot-ihost/patches-haos/docker-engine "$r/buildroot-dsgw210/patches-haos/docker-engine"
  ln -s ../../haos/buildroot-external/patches/uboot "$r/buildroot-dsgw210/patches-haos/uboot"
  ln -s ../../haos/buildroot-external/patches/systemd "$r/buildroot-dsgw210/patches-haos/systemd"
}
case_() { # label want-rc substring repo
  local out rc; n=$((n+1))
  out="$("$tmp/$4/scripts/dsgw210/check-haos-patch-mirror.sh" 2>&1)"; rc=$?
  if [ "$rc" = "$2" ] && grep -qF -- "$3" <<<"$out"; then echo "  ok    $1 (rc=$rc)"
  else echo "  FAIL  $1 rc=$rc want $2 '$3' :: $out"; bad=1; fi
}
M=check-dsgw210-haos-patch-mirror
mk good;   case_ "must-pass/dsgw-mirror" 0 "$M: OK" good
mk de;     rm "$tmp/de/buildroot-dsgw210/patches-haos/docker-engine"; ln -s ../../haos/buildroot-external/patches/docker-engine "$tmp/de/buildroot-dsgw210/patches-haos/docker-engine"
case_ "must-fail/docker-engine-points-at-haos-29.7.2" 1 "must resolve to" de
mk nm;     mkdir "$tmp/nm/haos/buildroot-external/patches/rauc"
case_ "must-fail/upstream-dir-not-mirrored" 1 "'rauc' is not mirrored" nm
mk stale;  ln -s ../../haos/buildroot-external/patches/gone "$tmp/stale/buildroot-dsgw210/patches-haos/gone"
case_ "must-fail/stale-mirror-entry" 1 "no longer exists" stale
mk wrong;  rm "$tmp/wrong/buildroot-dsgw210/patches-haos/systemd"; ln -s ../../haos/buildroot-external/patches/uboot "$tmp/wrong/buildroot-dsgw210/patches-haos/systemd"
case_ "must-fail/symlink-points-elsewhere" 1 "does not point at" wrong
mk real;   rm "$tmp/real/buildroot-dsgw210/patches-haos/uboot"; mkdir "$tmp/real/buildroot-dsgw210/patches-haos/uboot"
case_ "must-fail/mirror-entry-is-a-real-dir" 1 "is not mirrored" real
mk noih;   rm -r "$tmp/noih/buildroot-ihost/patches-haos/docker-engine"
case_ "must-fail/ihost-rebase-dir-missing" 1 "must be a real dir" noih
mk two;    echo y > "$tmp/two/buildroot-ihost/patches-haos/docker-engine/0002-extra.patch"
case_ "must-fail/ihost-rebase-dir-has-two-patches" 1 "exactly one patch" two
mk zero;   rm -r "$tmp/zero/haos/buildroot-external/patches"/*; rm -rf "$tmp/zero/buildroot-dsgw210/patches-haos"/*
case_ "must-fail/zero-upstream-dirs" 1 "found zero HAOS patch dirs" zero
mk lsym;   rm -r "$tmp/lsym/buildroot-dsgw210/patches-haos/linux"; ln -s ../../haos/buildroot-external/patches/linux "$tmp/lsym/buildroot-dsgw210/patches-haos/linux"
case_ "must-fail/linux-symlink" 1 "linux/ must be a real dir" lsym
mk lver;   sed -i "s/$KV/6.18.99/" "$tmp/lver/buildroot-dsgw210/configs/dsgw210_defconfig"
case_ "must-fail/linux-dir-not-named-like-the-kernel" 1 "named after the kernel version (6.18.99)" lver
mk lx;     echo y > "$tmp/lx/buildroot-dsgw210/patches-haos/linux/$KV/0002-extra.patch"
case_ "must-fail/linux-extra-patch" 1 "must hold exactly $LP" lx
mk ldiff;  echo changed >> "$tmp/ldiff/buildroot-dsgw210/patches-haos/linux/$KV/$LP"
case_ "must-fail/linux-copy-differs-from-haos" 1 "not byte-identical" ldiff
mk lup;    echo changed >> "$tmp/lup/haos/buildroot-external/patches/linux/$LP"
case_ "must-fail/haos-linux-0001-changed" 1 "changed upstream" lup
mk llist;  echo z > "$tmp/llist/haos/buildroot-external/patches/linux/0003-new.patch"
case_ "must-fail/haos-linux-listing-changed" 1 "HAOS patches/linux changed" llist
mk hold;   sed -i "s/linux-$KV/linux-6.18.54/" "$tmp/hold/buildroot-dsgw210/board/dusun/dsgw210/patches/linux/linux.hash"
case_ "must-fail/linux-hash-names-another-kernel" 1 "no sha256 line for linux-$KV.tar.xz" hold
mk hhd;    mv "$tmp/hhd/buildroot-dsgw210/board/dusun/dsgw210/patches/linux-headers/$KV" "$tmp/hhd/buildroot-dsgw210/board/dusun/dsgw210/patches/linux-headers/6.18.54"
case_ "must-fail/linux-headers-hash-dir-of-another-kernel" 1 "linux-headers.hash missing or without" hhd
mk hmk;    sed -i "s/$KV/6.18.54/" "$tmp/hmk/buildroot-dsgw210/external.mk"
case_ "must-fail/external-mk-points-at-another-kernel" 1 "does not point LINUX_HEADERS_HASH_FILES" hmk
[ "$n" -ge 18 ] || { echo "FAIL: only $n cases ran"; exit 1; }
echo "$n cases ran"; exit "$bad"
