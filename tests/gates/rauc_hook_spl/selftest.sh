#!/usr/bin/env bash
# =============================================================================
# selftest.sh — the RAUC hook writes the bootloader only when it differs
#               (Odoo #1277, ADR-0047)
# =============================================================================
# install_spl() used to dd spl.img onto the boot disk on EVERY OS OTA. There is one
# bootloader (no A/B, a RAUC rollback does not restore it), so each rewrite was a
# power-cut window with nothing behind it. The hook now compares the exact ranges
# it would write with spl.img, reading the media (not the page cache), and writes
# only on a difference, then reads back and verifies (3 attempts, exit 14).
#
# Drives the LIVE hook as the build ships it (scripts/apply-haos-patches.sh --cat),
# as `sh hook slot-install` with RAUC_SLOT_CLASS=spl, against file-backed GPT, MBR
# and hybrid disks (and loop devices when sudo works). WRITES ARE WATCHED, not the
# result: every dd the hook runs is logged by a shim that sits in front of dd, and the
# file's mtime (loop device: the kernel's written-sector counter) must not move in
# the "equal" cases. Two profiles: dash + GNU tools, and busybox ash + busybox
# applets (the image's shell and tools; skipped only if busybox is missing AND
# GA_GATE_REQUIRE_BUSYBOX is unset).
#
#   must-skip   equal; bytes outside the written ranges differ (GPT table, MBR
#               signature + partition table); direct read refused but drop_caches works
#   must-write  one byte differs at the first / middle / last position of every
#               range; a new spl.img; a disk shorter than the region; an unreadable
#               disk; no uncached read at all (never skipped, loud)
#   must-fail   write error (3 attempts, exit 14, last stderr line = the reason);
#               a write that is silently lost; a write that corrupts a byte
#   recover     transient write error; power cut = partial write, hook killed, then a
#               second OTA repairs it
#   untouched   everything outside the written ranges is byte-identical afterwards
#   mutations   of the LIVE hook (always write, cannot-compare = equal, verification
#               off, no retry, exit code 0, wrong start / length / MBR range, ...)
# Needs: bash, sh (dash), python3, sfdisk, jq, GNU dd/cmp; sgdisk (hybrid case); sudo
# for the loop-device section (GA_GATE_REQUIRE_LOOP=1 makes its absence a failure).
# The scratch dir must support O_DIRECT (a disk filesystem; GA_GATE_TMP=<dir>).
# -----------------------------------------------------------------------------
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
FX="$HERE/fx.py"
fx() { python3 -I "$FX" "$@"; }
[[ $EUID -ne 0 ]] || { echo "FATAL: run as a normal user (the loop section uses sudo itself)"; exit 1; }
for t in python3 sfdisk jq dd cmp sgdisk; do command -v "$t" > /dev/null || { echo "FATAL: $t is missing"; exit 1; }; done
REAL_DD="$(command -v dd)"
BB="$(command -v busybox || true)"

TMPBASE="${GA_GATE_TMP:-${TMPDIR:-/tmp}}"
T="$(mktemp -d -p "$TMPBASE" rauc-hook-spl.XXXXXX)"
LOOPS=()
cleanup() {
  local l
  for l in "${LOOPS[@]:-}"; do [[ -n "$l" ]] && sudo -n losetup -d "$l" 2> /dev/null; done
  rm -rf "$T"
}
trap cleanup EXIT

# the hook under test: the LIVE patched one, or RAUC_HOOK_OVERRIDE (for the red proof)
if [[ -n "${RAUC_HOOK_OVERRIDE:-}" ]]; then
  cp "$RAUC_HOOK_OVERRIDE" "$T/hook" || exit 1
else
  bash "$ROOT/scripts/apply-haos-patches.sh" --cat buildroot-external/ota/rauc-hook > "$T/hook" 2> "$T/cat.err" \
    || { echo "FATAL: cannot extract the patched rauc-hook: $(tail -2 "$T/cat.err")"; exit 1; }
  grep -q 'ga_spl_cmp()' "$T/hook" || { echo "FATAL: the patched rauc-hook has no ga_spl_cmp - the gate would be blind"; exit 1; }
fi
grep -q 'install_spl()' "$T/hook" || { echo "FATAL: the rauc-hook has no install_spl"; exit 1; }

# O_DIRECT must work in the scratch dir, otherwise every case would test the fallback
head -c 4096 /dev/zero > "$T/probe"
"$REAL_DD" if="$T/probe" iflag=direct bs=512 count=1 of=/dev/null 2> /dev/null \
  || { echo "FATAL: $TMPBASE does not support O_DIRECT (tmpfs?) - set GA_GATE_TMP to a directory on a disk filesystem"; exit 1; }

# --- shims ------------------------------------------------------------------
# dd: logs every call, then behaves per GA_T_MODE (a write = of=$GA_SPL_DEVICE_ROOT)
mkdir -p "$T/shim" "$T/bb"
cat > "$T/shim/dd" <<'EOS'
#!/bin/sh
echo "dd $*" >> "$GA_T_LOG"
w=0; r=0
case " $* " in *" of=$GA_SPL_DEVICE_ROOT "*) case " $* " in *" count=0 "*) ;; *) w=1 ;; esac ;; esac
case " $* " in *" if=$GA_SPL_DEVICE_ROOT "*) r=1 ;; esac
case "$GA_T_MODE" in
  fail-write)  [ $w = 1 ] && { echo "dd: simulated write error" >&2; exit 1; } ;;
  fail-once)   if [ $w = 1 ] && [ ! -e "$GA_T_STATE" ]; then : > "$GA_T_STATE"; echo "dd: simulated write error" >&2; exit 1; fi ;;
  lose-write)  [ $w = 1 ] && exit 0 ;;
  corrupt)     if [ $w = 1 ]; then $GA_T_DD "$@" || exit $?
                 printf '\377' | $GA_T_DD of="$GA_SPL_DEVICE_ROOT" bs=1 seek="$GA_T_CORRUPT_AT" conv=notrunc 2>/dev/null
                 exit 0; fi ;;
  partial)     if [ $w = 1 ]; then $GA_T_DD "$@" count="$GA_T_PARTIAL" ; kill -9 "$PPID"; exit 137; fi ;;
  read-fail)   [ $r = 1 ] && { echo "dd: simulated read error" >&2; exit 1; } ;;
  no-direct)   case " $* " in *" iflag=direct "*) [ $r = 1 ] && { echo "dd: iflag=direct: Invalid argument" >&2; exit 1; } ;; esac ;;
esac
exec $GA_T_DD "$@"
EOS
chmod +x "$T/shim/dd"
if [[ -n "$BB" ]]; then
  for a in dd cmp wc tr sync sh; do ln -sf "$BB" "$T/bb/$a"; done
fi

pass=0; fail=0; skipped=0; NOTRUN=0
ok()  { pass=$((pass+1)); echo "  ok    $*"; }
bad() { fail=$((fail+1)); echo "  FAIL  $*"; }

# --- fixtures ---------------------------------------------------------------
SZ=2097152        # spl.img stand-in (the real one is 16 MiB; the full size runs in the loop section)
mkdisk() {  # <gpt|mbr|hybrid> <disk> <img> : 64 MiB disk, random "other slot" data from 16 MiB, hook region = img
  local kind="$1" d="$2" img="$3"
  rm -f "$d"; truncate -s 64M "$d"
  "$REAL_DD" if=/dev/urandom of="$d" bs=1M seek=16 count=47 conv=notrunc 2> /dev/null
  case "$kind" in
    gpt|hybrid)
      printf 'label: gpt\nfirst-lba: 34\nstart=32768, size=65536, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name=hassos-boot\nstart=98304, size=20480, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name=hassos-kernel0\n' | sfdisk -q "$d" > /dev/null 2>&1 || return 1
      [[ "$kind" = hybrid ]] && { sgdisk -h 1:2 "$d" > /dev/null 2>&1 || return 1; }
      "$REAL_DD" if="$img" of="$d" bs=512 seek=64 skip=64 count=$(( SZ / 512 - 64 )) conv=notrunc 2> /dev/null ;;
    mbr)
      printf 'label: dos\nlabel-id: 0x5a5a1234\nstart=32768, size=65536, type=c\nstart=98304, size=20480, type=83\n' | sfdisk -q "$d" > /dev/null 2>&1 || return 1
      "$REAL_DD" if="$img" of="$d" bs=1 count=440 conv=notrunc 2> /dev/null
      "$REAL_DD" if="$img" of="$d" bs=512 seek=1 skip=1 count=$(( SZ / 512 - 1 )) conv=notrunc 2> /dev/null ;;
  esac
}
label_of() { sfdisk -lqJ "$1" 2> /dev/null | jq -r '.partitiontable.label'; }

# run <profile> <disk> <img> [mode] [extra env...] -> RC OUT LOGW (write calls) LOGR
#   profile gnu: sh=dash, GNU tools; bb: busybox ash, busybox applets
run() {
  local prof="$1" d="$2" img="$3" mode="${4:-none}"; shift 4 2> /dev/null || shift $#
  # bb: Debian's busybox ash runs applets without a PATH lookup (the image's ash does not:
  # CONFIG_FEATURE_PREFER_APPLETS is off), so the dd shim goes in as a shell function
  local shell="sh $T/hook slot-install" ppath="$T/shim:$PATH" dd="$REAL_DD"
  if [[ "$prof" = bb ]]; then
    shell="$BB sh -c 'dd() { \"\$GA_T_SHIM\" \"\$@\"; }; set -- slot-install; . \"\$GA_T_HOOK\"'"
    ppath="$T/bb:$PATH"; dd="$BB dd"
  fi
  : > "$T/dd.log"; rm -f "$T/once"
  M0="$(fx mtime "$d")"
  OUT="$(env PATH="$ppath" RAUC_SLOT_CLASS=spl RAUC_IMAGE_NAME="$img" GA_SPL_DEVICE_ROOT="$d" \
         GA_SPL_DROP_CACHES="$T/dropcaches" GA_T_LOG="$T/dd.log" GA_T_MODE="$mode" GA_T_DD="$dd" \
         GA_T_STATE="$T/once" GA_T_PARTIAL=2000 GA_T_CORRUPT_AT=$(( 1024 * 1024 + 7 )) "$@" \
         GA_T_SHIM="$T/shim/dd" GA_T_HOOK="$T/hook" bash -c "$shell" 2>&1)"; RC=$?
  M1="$(fx mtime "$d")"
  LOGW="$(grep " of=$d " "$T/dd.log" | grep -vc " count=0\( \|$\)" || true)"
  LASTLINE="$(tail -n 1 <<< "$OUT")"
}
: > "$T/dropcaches"

# expectations -------------------------------------------------------------------
want_skip() {  # <label>: rc 0, no dd wrote the disk, mtime unchanged, announced
  if [[ $RC -eq 0 && $LOGW -eq 0 && "$M0" = "$M1" && "$OUT" == *"identical to spl.img"*"not written"* ]]; then ok "$1"
  else bad "$1 (rc=$RC writes=$LOGW mtime-moved=$([[ "$M0" = "$M1" ]] && echo no || echo YES) out: ${OUT: -200})"; fi
}
want_written() {  # <label> <disk> <img> <label-kind> <outside-sum>: rc 0, written, verified, bytes equal, rest untouched
  local sum; sum="$(fx cut "$2" "$4" "$3")"
  if [[ $RC -eq 0 && $LOGW -ge 1 && "$(fx region "$2" "$4" "$3")" = equal && "$OUT" == *"verified"* && "$sum" = "$5" ]]; then ok "$1"
  else bad "$1 (rc=$RC writes=$LOGW region=$(fx region "$2" "$4" "$3") outside-untouched=$([[ "$sum" = "$5" ]] && echo yes || echo NO) out: ${OUT: -220})"; fi
}
want_failed() {  # <label> <writes>: rc 14, the reason is the LAST stderr line and says do not reboot
  if [[ $RC -eq 14 && $LOGW -eq $2 && "$LASTLINE" == *"NOT verified"*"do NOT reboot"* ]]; then ok "$1"
  else bad "$1 (rc=$RC writes=$LOGW want $2; last line: ${LASTLINE:0:200})"; fi
}

cases() {  # <profile> -> 0 when every expectation holds (used by the mutations, too)
  local P="$1" f0=$fail kind d img sum lab n
  img="$T/spl.img"; fx mkimg "$img" $SZ 11; fx mkimg "$T/spl2.img" $SZ 12
  d="$T/disk-$P"
  # ---------------- GPT (the iHost: GPT; the DSGW-210: hybrid, sfdisk reports gpt) ----------------
  mkdisk gpt "$d" "$img" || { bad "fixture: GPT disk"; return 1; }
  [[ "$(label_of "$d")" = gpt ]] || { bad "fixture: sfdisk does not call the disk gpt"; return 1; }
  sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img"; want_skip "[$P] GPT equal -> not written (no dd of the disk, mtime unchanged)"
  # the comparison reads the media itself: every read of the disk in the log is an O_DIRECT read
  # (a page-cache read cannot be told apart from the media on a file or a stacked device, so the
  # flag on the dd call is the observable)
  n="$(grep -c " if=$d " "$T/dd.log" || true)"; lab="$(grep " if=$d " "$T/dd.log" | grep -vc "iflag=direct" || true)"
  [[ "$n" -ge 2 && "$lab" -eq 0 ]] && ok "[$P] every read of the disk is iflag=direct ($n reads)" || bad "[$P] reads of the disk: $n, without iflag=direct: $lab"
  [[ "$(fx cut "$d" gpt "$img")" = "$sum" ]] && ok "[$P] GPT equal -> disk untouched" || bad "[$P] GPT equal changed the disk"
  # bytes the hook never writes may differ: the GPT header (LBA 1) and table (LBA 2..33)
  fx flip "$d" 512; fx flip "$d" 1500; fx flip "$d" 16384
  sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img"; want_skip "[$P] GPT table bytes differ from spl.img's zeros -> still equal, not written"
  for n in "32768:first byte of the region" "$(( SZ / 2 )):middle" "$(( SZ - 1 )):last byte of spl.img" "32769:second byte" "$(( SZ - 2 )):second last byte"; do
    mkdisk gpt "$d" "$img"; fx flip "$d" "${n%%:*}"; sum="$(fx cut "$d" gpt "$img")"
    run "$P" "$d" "$img"; want_written "[$P] GPT differs at ${n#*:} -> written and verified, rest untouched" "$d" "$img" gpt "$sum"
  done
  mkdisk gpt "$d" "$img"; sum="$(fx cut "$d" gpt "$T/spl2.img")"
  run "$P" "$d" "$T/spl2.img"; want_written "[$P] GPT new spl.img (every byte differs) -> written and verified" "$d" "$T/spl2.img" gpt "$sum"
  # the bytes after the image end (the other slots) are never part of the comparison
  mkdisk gpt "$d" "$img"; fx flip "$d" $(( SZ )); fx flip "$d" $(( 20 * 1024 * 1024 ))
  run "$P" "$d" "$img"; want_skip "[$P] GPT bytes past the end of spl.img differ -> equal, not written"
  # short disk: the region is not all there
  mkdisk gpt "$d" "$img"; truncate -s $(( 1024 * 1024 )) "$d"; sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img"
  [[ $LOGW -ge 1 && "$OUT" != *"not written"* ]] && ok "[$P] GPT disk shorter than the region -> NOT skipped, written" || bad "[$P] short disk: writes=$LOGW out: ${OUT: -160}"
  # unreadable disk: the comparison cannot be done -> written, and the missing proof is loud
  mkdisk gpt "$d" "$img"; sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img" read-fail
  [[ $LOGW -ge 1 && "$OUT" == *"cannot be compared"* && "$OUT" == *"UNVERIFIED"* ]] && ok "[$P] GPT disk unreadable -> written (never skipped), cannot-compare and UNVERIFIED announced" \
    || bad "[$P] unreadable: rc=$RC writes=$LOGW out: ${OUT: -200}"
  # no iflag=direct but drop_caches works: equal -> skipped, differs -> written and verified
  mkdisk gpt "$d" "$img"
  run "$P" "$d" "$img" no-direct; want_skip "[$P] GPT no direct read, drop_caches ok: equal -> not written"
  fx flip "$d" $(( SZ - 1 )); sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img" no-direct; want_written "[$P] GPT no direct read, drop_caches ok: differs -> written and verified" "$d" "$img" gpt "$sum"
  # no uncached read at all: cannot compare, so an equal disk is written anyway, loudly
  mkdisk gpt "$d" "$img"
  run "$P" "$d" "$img" no-direct GA_SPL_DROP_CACHES=/nonexistent/drop_caches
  [[ $RC -eq 0 && $LOGW -ge 1 && "$OUT" == *"cannot be compared"* && "$OUT" == *"UNVERIFIED"* ]] && ok "[$P] GPT no uncached read at all -> equal disk written anyway (never skipped), UNVERIFIED announced" \
    || bad "[$P] no uncached read: rc=$RC writes=$LOGW out: ${OUT: -200}"
  # write failures
  mkdisk gpt "$d" "$img"; fx flip "$d" $(( SZ / 2 )); sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img" fail-write; want_failed "[$P] GPT write error every time -> 3 attempts, exit 14, loud last line" 3
  [[ "$(fx region "$d" gpt "$img")" = differ ]] && ok "[$P] GPT write error -> nothing was written" || bad "[$P] write error changed the disk?"
  mkdisk gpt "$d" "$img"; fx flip "$d" $(( SZ / 2 ))
  run "$P" "$d" "$img" lose-write; want_failed "[$P] GPT write silently lost (dd exit 0) -> read-back catches it, 3 attempts, exit 14" 3
  mkdisk gpt "$d" "$img"; fx flip "$d" $(( SZ / 2 ))
  run "$P" "$d" "$img" corrupt; want_failed "[$P] GPT write corrupts a byte -> read-back catches it, 3 attempts, exit 14" 3
  mkdisk gpt "$d" "$img"; fx flip "$d" $(( SZ / 2 )); sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img" fail-once
  if [[ $RC -eq 0 && $LOGW -eq 2 ]]; then want_written "[$P] GPT transient write error -> second attempt succeeds, verified" "$d" "$img" gpt "$sum"; else bad "[$P] transient error: rc=$RC writes=$LOGW out: ${OUT: -160}"; fi
  # power cut: partial write, the hook process dies; the next OTA repairs
  mkdisk gpt "$d" "$img"; fx flip "$d" 40000; fx flip "$d" $(( SZ - 1 )); sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img" partial
  [[ $RC -ne 0 && "$(fx region "$d" gpt "$img")" = differ ]] && ok "[$P] power cut: partial write, hook killed (rc=$RC), disk left half-written" || bad "[$P] power cut simulation: rc=$RC region=$(fx region "$d" gpt "$img")"
  run "$P" "$d" "$img"; want_written "[$P] second OTA after the power cut -> detects the difference, repairs, verified" "$d" "$img" gpt "$sum"
  run "$P" "$d" "$img"; want_skip "[$P] third OTA -> equal again, not written"
  # sfdisk cannot read the disk: errexit still aborts, nothing is written, no fall-through to the MBR branch
  run "$P" "$T/does-not-exist" "$img" 2> /dev/null || true
  [[ $RC -ne 0 && $LOGW -eq 0 ]] && ok "[$P] unreadable partition table -> hook aborts (rc=$RC), nothing written" || bad "[$P] missing disk: rc=$RC writes=$LOGW"
  # ---------------- hybrid (DSGW-210 layout): sfdisk says gpt -> GPT ranges, MBR sector untouched ----------------
  mkdisk hybrid "$d" "$img" || { bad "fixture: hybrid disk"; return 1; }
  lab="$(label_of "$d")"
  [[ "$lab" = gpt ]] && ok "[$P] hybrid disk: sfdisk reports label gpt (the hook takes the GPT branch)" || bad "[$P] hybrid disk: sfdisk reports '$lab'"
  sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img"; want_skip "[$P] hybrid equal -> not written"
  fx flip "$d" 32768; sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img"; want_written "[$P] hybrid differs -> written; MBR sector, GPT and other slots untouched" "$d" "$img" gpt "$sum"
  # ---------------- MBR: 440 bytes of boot code + sector 1 ... end ----------------
  # Only with the image's dd: the hook writes the 440 bytes with `bs=1 oflag=direct`, which GNU dd
  # refuses (EINVAL, pre-existing in upstream; busybox dd, the image's, accepts it).
  if [[ "$P" != bb ]]; then NOTRUN=$((NOTRUN+1)); echo "  NOT RUN  [$P] MBR cases (need busybox dd: GNU dd refuses oflag=direct bs=1)"; [[ $fail -eq $f0 ]]; return; fi
  mkdisk mbr "$d" "$img" || { bad "fixture: MBR disk"; return 1; }
  [[ "$(label_of "$d")" = dos ]] || { bad "fixture: sfdisk does not call the disk dos"; return 1; }
  run "$P" "$d" "$img"; want_skip "[$P] MBR equal -> not written"
  fx flip "$d" 440; fx flip "$d" 445
  run "$P" "$d" "$img"; want_skip "[$P] MBR disk signature (440..443) and bytes 444/445 are not written -> equal, not written"
  for n in "0:byte 0" "439:last byte of the boot code" "512:first byte after sector 0" "$(( SZ / 2 )):middle" "$(( SZ - 1 )):last byte"; do
    mkdisk mbr "$d" "$img"; fx flip "$d" "${n%%:*}"; sum="$(fx cut "$d" mbr "$img")"
    run "$P" "$d" "$img"; want_written "[$P] MBR differs at ${n#*:} -> written and verified, signature/table/other slots untouched" "$d" "$img" mbr "$sum"
  done
  [[ $fail -eq $f0 ]]
}

# --- loop devices (real block device: O_DIRECT, kernel write counters, ENOSPC) ----------------
LOOP_RUN=0
loop_cases() {
  local P="$1" d="$T/loopdisk" img="$T/spl16.img" dev w0 w1 sum
  fx mkimg "$img" 16777216 21
  SZ_SAVE=$SZ; SZ=16777216
  mkdisk gpt "$d" "$img" || { bad "fixture: 16 MiB GPT loop disk"; SZ=$SZ_SAVE; return; }
  dev="$(sudo -n losetup -f --show "$d")" || { bad "losetup failed"; SZ=$SZ_SAVE; return; }
  LOOPS+=("$dev"); sudo -n chmod 666 "$dev"
  local st="/sys/block/${dev#/dev/}/stat"
  wsect() { awk '{print $7}' "$st"; }
  lrun() {  # <mode> [env]: the hook as root on the loop device
    local mode="$1"; shift
    : > "$T/dd.log"; rm -f "$T/once"; w0="$(wsect)"
    OUT="$(sudo -n env PATH="$T/shim:$PATH" RAUC_SLOT_CLASS=spl RAUC_IMAGE_NAME="$img" GA_SPL_DEVICE_ROOT="$dev" \
           GA_SPL_DROP_CACHES="$T/dropcaches" GA_T_LOG="$T/dd.log" GA_T_MODE="$mode" GA_T_DD="$REAL_DD" GA_T_STATE="$T/once" "$@" \
           sh "$T/hook" slot-install 2>&1)"; RC=$?
    w1="$(wsect)"; LOGW="$(grep " of=$dev " "$T/dd.log" | grep -vc " count=0\( \|$\)" || true)"; LASTLINE="$(tail -n 1 <<< "$OUT")"
  }
  lrun none
  [[ $RC -eq 0 && "$w0" = "$w1" && $LOGW -eq 0 && "$OUT" == *"identical"* ]] \
    && ok "[loop $dev] full-size equal -> kernel wrote 0 sectors to the device (counter $w0 -> $w1), no dd of it" \
    || bad "[loop] equal: rc=$RC sectors $w0 -> $w1 writes=$LOGW out: ${OUT: -160}"
  fx flip "$d" $(( 16777216 - 1 )); sync; sudo -n blockdev --flushbufs "$dev" 2> /dev/null || true
  lrun none
  [[ $RC -eq 0 && $(( w1 - w0 )) -ge 32704 && "$(fx region "$d" gpt "$img")" = equal && "$OUT" == *"verified"* ]] \
    && ok "[loop] full-size last byte differs -> $(( w1 - w0 )) sectors written, verified" || bad "[loop] last byte: rc=$RC sectors $(( w1 - w0 )) out: ${OUT: -160}"
  # short device: an 8 MiB device cannot take the 16 MiB region -> the write fails, loudly
  local ds="$T/loopshort" devs
  rm -f "$ds"; truncate -s 8M "$ds"
  printf 'label: gpt\nfirst-lba: 34\nstart=2048, size=4096, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name=hassos-boot\n' | sfdisk -q "$ds" > /dev/null 2>&1
  devs="$(sudo -n losetup -f --show "$ds")" && { LOOPS+=("$devs"); sudo -n chmod 666 "$devs"; }
  : > "$T/dd.log"
  OUT="$(sudo -n env PATH="$T/shim:$PATH" RAUC_SLOT_CLASS=spl RAUC_IMAGE_NAME="$img" GA_SPL_DEVICE_ROOT="$devs" \
         GA_SPL_DROP_CACHES="$T/dropcaches" GA_T_LOG="$T/dd.log" GA_T_MODE=none GA_T_DD="$REAL_DD" sh "$T/hook" slot-install 2>&1)"; RC=$?
  LASTLINE="$(tail -n 1 <<< "$OUT")"; LOGW="$(grep " of=$devs " "$T/dd.log" | grep -vc " count=0\( \|$\)" || true)"
  [[ $RC -eq 14 && $LOGW -eq 3 && "$LASTLINE" == *"NOT verified"* && "$OUT" != *"not written"* ]] \
    && ok "[loop] device shorter than the region -> not skipped, 3 write attempts fail (ENOSPC), exit 14, loud" \
    || bad "[loop] short device: rc=$RC writes=$LOGW out: ${OUT: -220}"
  SZ=$SZ_SAVE; LOOP_RUN=1
}

# --- run ----------------------------------------------------------------------
echo "== live patched hook, profile gnu (sh = $(readlink -f "$(command -v sh)"), GNU tools)"
cases gnu
if [[ -n "$BB" ]]; then
  echo "== live patched hook, profile bb (busybox ash + busybox applets: $("$BB" 2>&1 | head -1))"
  cases bb
elif [[ -n "${GA_GATE_REQUIRE_BUSYBOX:-}" ]]; then
  bad "busybox is missing and GA_GATE_REQUIRE_BUSYBOX is set"
else
  skipped=$((skipped+1)); echo "  NOT RUN  busybox profile (no busybox on this host)"
fi
echo "== loop devices"
if sudo -n true 2> /dev/null && sudo -n losetup -f > /dev/null 2>&1; then
  loop_cases gnu
elif [[ -n "${GA_GATE_REQUIRE_LOOP:-}" ]]; then
  bad "no sudo/losetup and GA_GATE_REQUIRE_LOOP is set"
else
  skipped=$((skipped+1)); echo "  NOT RUN  loop-device section (needs passwordless sudo + losetup)"
fi

# --- mutations of the live hook -------------------------------------------------
if [[ -z "${RAUC_HOOK_OVERRIDE:-}" && -z "${GA_GATE_NO_MUTATIONS:-}" ]]; then
  echo "== mutations of the live hook (each must turn the cases red)"
  cp "$T/hook" "$T/hook.live"
  MUTP=gnu; [[ -n "$BB" ]] && MUTP=bb
  mut() {  # <label> <from> <to> [loop]
    python3 -I - "$T/hook.live" "$T/hook" "$2" "$3" <<'PY' || { bad "mutation $1: pattern not found (dead mutation)"; return; }
import sys
s = open(sys.argv[1]).read(); a, b = sys.argv[3], sys.argv[4]
if s.count(a) < 1: sys.exit(1)
open(sys.argv[2], "w").write(s.replace(a, b, 1))
PY
    local fs=$fail ps=$pass r
    if [[ "${4:-}" = loop ]]; then
      if [[ $LOOP_RUN -eq 1 ]]; then loop_cases gnu > /dev/null 2>&1; r=$((fail - fs)); else r=-1; fi
    else
      cases "$MUTP" > /dev/null 2>&1; r=$((fail - fs))
    fi
    fail=$fs; pass=$ps
    if [[ $r -gt 0 ]]; then ok "mutation $1: caught"; elif [[ $r -lt 0 ]]; then skipped=$((skipped+1)); echo "  NOT RUN  mutation $1 (needs the loop section)"; else bad "mutation $1 was NOT caught"; fi
  }
  mut always-write          '    if [ "${_is_state}" -eq 0 ]; then
        echo "GA SPL: the bootloader on' '    if false; then
        echo "GA SPL: the bootloader on'
  mut cannot-compare-equal  '            *) _ss_rc=2 ;;' '            *) ;;'
  mut no-uncached-is-equal  '    ga_spl_uncached "$1" || return 2' '    ga_spl_uncached "$1" || return 0'
  mut verify-always-ok      '            if [ "${_is_state}" -eq 0 ]; then
                echo "GA SPL: bootloader written and read back' '            if true; then
                echo "GA SPL: bootloader written and read back'
  mut no-retry              'while [ "${_is_try}" -le 3 ]' 'while [ "${_is_try}" -le 1 ]'
  mut exit-code-0           '    exit 14' '    exit 0'
  mut start-wrong           'echo "32768 $(( _sr_sz - 32768 ))"' 'echo "65536 $(( _sr_sz - 65536 ))"'
  mut end-short             'echo "32768 $(( _sr_sz - 32768 ))"' 'echo "32768 $(( _sr_sz - 32769 ))"'
  mut mbr-boot-code-short   'echo "0 440"' 'echo "0 439"'
  mut mbr-sector1-skipped   'echo "512 $(( _sr_sz - 512 ))"' 'echo "512 $(( 1024 ))"'
  mut first-range-only      '            1) return 1 ;;' '            1) return 0 ;;'
  mut cmp-length-unbounded  'cmp -s -n "$4" - "$2"' 'cmp -s - "$2"'
  mut cache-read            'dd if="$1" iflag=direct bs=512 count=1 of=/dev/null 2> /dev/null; then
        GA_SPL_RD="iflag=direct"' 'dd if="$1" bs=512 count=1 of=/dev/null 2> /dev/null; then
        GA_SPL_RD=""'
  cp "$T/hook.live" "$T/hook"
fi

echo "rauc_hook_spl: $pass passed, $fail failed, $((skipped + NOTRUN)) not run"
[[ $fail -eq 0 ]]
