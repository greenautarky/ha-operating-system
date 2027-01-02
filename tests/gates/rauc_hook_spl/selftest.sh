#!/usr/bin/env bash
# =============================================================================
# selftest.sh — the RAUC hook writes the bootloader only when it differs
#               (Odoo #1277, ADR-0047)
# =============================================================================
# install_spl() used to dd spl.img onto the boot disk on EVERY OS OTA. There is one
# bootloader (no A/B, a RAUC rollback does not restore it), so each rewrite was a
# power-cut window with nothing behind it. The hook now compares the exact ranges
# it would write with spl.img, reading the media (not the page cache), and writes
# only on a difference, then reads back and verifies (3 attempts, exit 14), with an
# "unverified" marker on the data partition around the write.
#
# Drives the LIVE hook as the build ships it (scripts/apply-haos-patches.sh --cat),
# as `sh hook slot-install` with RAUC_SLOT_CLASS=spl, against file-backed GPT, MBR
# and hybrid disks (and loop devices when sudo works). WRITES ARE WATCHED, not the
# result: every dd the hook runs goes through a shim that logs it, the file's mtime
# (loop device: the kernel's written-sector counter) must not move in the "equal"
# cases, and the ORDER of write, sync, drop_caches and read-back is read from one log.
# Two profiles: dash + GNU tools, and busybox ash + busybox applets (the image's shell
# and tools; skipped only if busybox is missing AND GA_GATE_REQUIRE_BUSYBOX is unset).
#
# The production hook has NO test seams (nothing an inherited environment variable could
# redirect). The test runs a copy that differs in exactly two literals, both asserted
# to occur in the live hook: the marker path and the `echo 3 > /proc/sys/vm/drop_caches`
# statement; the disk comes from `findfs` / `lsblk` shell functions (the hook builds
# /dev/<lsblk output>, and `/dev/../abs/path` is the file).
#
#   must-skip   equal; bytes outside the written ranges differ (GPT table, MBR
#               signature + partition table); direct read refused but drop_caches works
#   must-write  one byte differs at the first / middle / last position of every
#               range; a new spl.img; image sizes that are no multiple of 32768; a disk
#               shorter than the region; an unreadable disk; no uncached read at all
#   must-fail   write error (3 attempts, exit 14, last stderr line = the reason, also when
#               no uncached read exists); a write silently lost; a write that corrupts a byte
#   recover     transient write error; power cut = partial write, hook killed, then a
#               second OTA repairs it
#   marker      set BEFORE the first write, removed after a verified write and after an
#               equal read, kept after exit 14 and after an unverifiable write; an
#               unwritable marker is announced and does not block the write
#   order       write (conv=notrunc,fsync) -> sync -> drop_caches -> direct 32 KiB reads;
#               the O_DIRECT probe opens the disk with the write block size
#   untouched   everything outside the written ranges is byte-identical afterwards
#   mutations   of the LIVE hook (always write, cannot-compare = equal, verification
#               off, no retry, exit code 0, wrong start / length / MBR range, no fsync,
#               no sync, no drop_caches, cached read-back, probe always true / false,
#               dd error ignored, marker never set / never removed / removed on failure)
# Needs: bash, sh (dash), python3, sfdisk, jq, GNU dd/cmp; sgdisk (hybrid case); sudo
# for the loop-device section (GA_GATE_REQUIRE_LOOP=1 makes its absence a failure).
# The scratch dir must support O_DIRECT (a disk filesystem; GA_GATE_TMP=<dir>).
# The GNU profile uses GNU dd (gnudd where `dd` is uutils, Ubuntu 26.04). uutils dd 0.10 hands O_DIRECT
# a buffer that is not 512-byte aligned; the kernel answers EINVAL where the disk below the filesystem
# asks for that alignment (dm, loop; dma_alignment=511) and accepts it elsewhere, so the same image
# passed or failed by the runner's root device.
# What only a device can show (O_DIRECT on the real eMMC/SD, the flush reaching the
# media, a real power cut) is listed in docs/RAUC-SLOTS.md; no unit test claims it.
# -----------------------------------------------------------------------------
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
FX="$HERE/fx.py"
fx() { python3 -I "$FX" "$@"; }
[[ $EUID -ne 0 ]] || { echo "FATAL: run as a normal user (the loop section uses sudo itself)"; exit 1; }
for t in python3 sfdisk jq dd cmp sgdisk; do command -v "$t" > /dev/null || { echo "FATAL: $t is missing"; exit 1; }; done
REAL_DD=""
for c in "$(command -v dd)" "$(command -v gnudd || true)"; do
  [[ -n "$c" ]] || continue
  v="$("$c" --version 2> /dev/null)"
  [[ "$v" == *"dd (coreutils)"* ]] && { REAL_DD="$c"; break; }
done
[[ -n "$REAL_DD" ]] || { echo "FATAL: no GNU dd (neither 'dd' nor 'gnudd' is GNU coreutils) - the GNU profile would test another tool"; exit 1; }
REAL_SYNC="$(command -v sync)"
BB="$(command -v busybox || true)"

# The scratch dir must support O_DIRECT, otherwise every case would test the fallback.
# GA_GATE_TMP is used as given (and must support it). Without it the first candidate that
# does is taken: on some GitHub runners /tmp is a tmpfs (no O_DIRECT), RUNNER_TEMP is on disk.
odirect_ok() { # DIR -> 0 when a file in DIR can be read with O_DIRECT
  local d; d="$(mktemp -d -p "$1" odirect-probe.XXXXXX 2> /dev/null)" || return 1
  head -c 4096 /dev/zero > "$d/probe"
  ODIRECT_ERR="$("$REAL_DD" if="$d/probe" iflag=direct bs=512 count=1 of=/dev/null 2>&1)"; local rc=$?
  rm -rf "$d"; return "$rc"
}
if [[ -n "${GA_GATE_TMP:-}" ]]; then
  TMPBASE="$GA_GATE_TMP"
  odirect_ok "$TMPBASE" || { echo "FATAL: GA_GATE_TMP=$TMPBASE does not support O_DIRECT (tmpfs?) - use a directory on a disk filesystem"; exit 1; }
else
  # what is under DIR: filesystem type and the logical sector size of its block device
  # (a 512-byte O_DIRECT read is refused on a disk with 4096-byte logical sectors)
  fs_info() {
    local src fst ss
    read -r src fst < <(findmnt -no SOURCE,FSTYPE -T "$1" 2> /dev/null)
    src="${src%%\[*}"   # a bind mount shows as /dev/X[/subdir]
    ss="$(lsblk -ndo LOG-SEC "$src" 2> /dev/null | tr -d ' ')"
    echo "fs ${fst:-?} on ${src:-?}, logical sector ${ss:-n/a}"
  }
  TMPBASE=""
  for c in "${TMPDIR:-/tmp}" "${RUNNER_TEMP:-}" "${HOME:-}/.cache" /var/tmp; do
    [[ -n "$c" && -d "$c" ]] || continue
    if odirect_ok "$c"; then TMPBASE="$c"; break; fi
    echo "  note  $c does not support a 512-byte O_DIRECT read ($(fs_info "$c"); dd: $(head -n 1 <<< "$ODIRECT_ERR")) - trying the next scratch dir"
  done
  if [[ -z "$TMPBASE" ]]; then
    # No candidate: build one. The hook writes with oflag=direct bs=512, so the scratch dir needs
    # 512-byte logical sectors; a bigger probe would only move the failure into the cases.
    # A file-backed loop device with 512-byte sectors, ext4, owned by this user; removed on exit.
    MKFS="$(command -v mkfs.ext4 || ls /usr/sbin/mkfs.ext4 /sbin/mkfs.ext4 2> /dev/null | head -n 1)"
    if ! sudo -n true 2> /dev/null || [[ -z "$MKFS" ]]; then
      echo "FATAL: no scratch dir supports O_DIRECT (TMPDIR, RUNNER_TEMP, ~/.cache, /var/tmp) - set GA_GATE_TMP to a directory on a disk filesystem"; exit 1
    fi
    SCRATCH_BASE="$(mktemp -d -p "${RUNNER_TEMP:-${TMPDIR:-/tmp}}" rauc-spl-scratch.XXXXXX)" || { echo "FATAL: cannot create a dir for the scratch image"; exit 1; }
    truncate -s 1G "$SCRATCH_BASE/img" \
      && SCRATCH_DEV="$(sudo -n losetup -f --show --sector-size 512 "$SCRATCH_BASE/img")" \
      && sudo -n "$MKFS" -q -F "$SCRATCH_DEV" \
      && mkdir "$SCRATCH_BASE/mnt" && sudo -n mount "$SCRATCH_DEV" "$SCRATCH_BASE/mnt" \
      && sudo -n chown "$(id -u):$(id -g)" "$SCRATCH_BASE/mnt" && odirect_ok "$SCRATCH_BASE/mnt" \
      || { echo "FATAL: no scratch dir supports O_DIRECT and building a 512-byte-sector loop filesystem failed (dev=${SCRATCH_DEV:-none})"
           mountpoint -q "$SCRATCH_BASE/mnt" 2> /dev/null && sudo -n umount "$SCRATCH_BASE/mnt"
           [[ -n "${SCRATCH_DEV:-}" ]] && sudo -n losetup -d "$SCRATCH_DEV"; rm -rf "$SCRATCH_BASE"; exit 1; }
    TMPBASE="$SCRATCH_BASE/mnt"
  fi
fi
echo "  GNU dd: $REAL_DD"
echo "  scratch dir: $TMPBASE${SCRATCH_DEV:+ (built: loop $SCRATCH_DEV, 512-byte sectors, ext4)}"
T="$(mktemp -d -p "$TMPBASE" rauc-hook-spl.XXXXXX)"
LOOPS=()
cleanup() {
  local l
  for l in "${LOOPS[@]:-}"; do [[ -n "$l" ]] && sudo -n losetup -d "$l" 2> /dev/null; done
  chmod -R u+w "$T" 2> /dev/null
  rm -rf "$T"
  if [[ -n "${SCRATCH_DEV:-}" ]]; then
    sudo -n umount "$SCRATCH_BASE/mnt" 2> /dev/null; sudo -n losetup -d "$SCRATCH_DEV" 2> /dev/null; rm -rf "$SCRATCH_BASE"
  fi
}
trap cleanup EXIT

# the hook under test: the LIVE patched one, or RAUC_HOOK_OVERRIDE (for the red proof)
if [[ -n "${RAUC_HOOK_OVERRIDE:-}" ]]; then
  cp "$RAUC_HOOK_OVERRIDE" "$T/hook.live" || exit 1
else
  bash "$ROOT/scripts/apply-haos-patches.sh" --cat buildroot-external/ota/rauc-hook > "$T/hook.live" 2> "$T/cat.err" \
    || { echo "FATAL: cannot extract the patched rauc-hook: $(tail -2 "$T/cat.err")"; exit 1; }
  grep -q 'ga_spl_cmp()' "$T/hook.live" || { echo "FATAL: the patched rauc-hook has no ga_spl_cmp - the gate would be blind"; exit 1; }
fi
grep -q 'install_spl()' "$T/hook.live" || { echo "FATAL: the rauc-hook has no install_spl"; exit 1; }

# variant <live-hook> <out>: the two literals replaced; fails when a literal is missing
variant() {
  python3 -I - "$1" "$2" <<'PY'
import sys
s = open(sys.argv[1]).read()
m = "/mnt/data/ga-bootloader-unverified"
d = "echo 3 > /proc/sys/vm/drop_caches"
# the production hook must carry both literals, and no environment seam
if s.count(m) < 1 or s.count(d) < 1:
    sys.exit("literal missing")
if "GA_SPL_" in s.replace("GA_SPL_RD", ""):
    sys.exit("an environment seam is back in the hook")
s = s.replace(m, "${GA_T_MARKER}").replace(d, "ga_t_drop")
open(sys.argv[2], "w").write(s)
PY
}
variant "$T/hook.live" "$T/hook" || { echo "FATAL: cannot derive the test copy of the hook (literal missing or an environment seam in the production hook)"; exit 1; }

# O_DIRECT must work in the scratch dir itself (checked again: the dir chosen above)
odirect_ok "$T" || { echo "FATAL: $T does not support O_DIRECT (tmpfs?) - set GA_GATE_TMP to a directory on a disk filesystem"; exit 1; }

# --- shim -------------------------------------------------------------------
# dd: logs every call, then behaves per GA_T_MODE (a write = of=$GA_T_DISK without count=0,
# the O_DIRECT probe = of=$GA_T_DISK with count=0)
mkdir -p "$T/shim"
cat > "$T/shim/dd" <<'EOS'
#!/bin/sh
echo "dd $*" >> "$GA_T_LOG"
w=0; r=0; p=0
case " $* " in *" of=$GA_T_DISK "*) case " $* " in *" count=0 "*) p=1 ;; *) w=1 ;; esac ;; esac
case " $* " in *" if=$GA_T_DISK "*) r=1 ;; esac
[ $w = 1 ] && [ -e "$GA_T_MARKER" ] && echo "marker-present-at-write" >> "$GA_T_LOG"
for GA_T_M in $GA_T_MODE; do case "$GA_T_M" in
  fail-write)  [ $w = 1 ] && { echo "dd: simulated write error" >&2; exit 1; } ;;
  fail-once)   if [ $w = 1 ] && [ ! -e "$GA_T_STATE" ]; then : > "$GA_T_STATE"; echo "dd: simulated write error" >&2; exit 1; fi ;;
  lose-write)  [ $w = 1 ] && exit 0 ;;
  corrupt)     if [ $w = 1 ]; then $GA_T_DD "$@" || exit $?
                 printf '\377' | $GA_T_DD of="$GA_T_DISK" bs=1 seek="$GA_T_CORRUPT_AT" conv=notrunc 2>/dev/null
                 exit 0; fi ;;
  partial)     if [ $w = 1 ]; then $GA_T_DD "$@" count="$GA_T_PARTIAL" ; kill -9 "$PPID"; exit 137; fi ;;
  read-fail)   [ $r = 1 ] && { echo "dd: simulated read error" >&2; exit 1; } ;;
  no-direct)   case " $* " in *" iflag=direct "*) [ $r = 1 ] && { echo "dd: iflag=direct: Invalid argument" >&2; exit 1; } ;; esac ;;
  no-odirect)  [ $p = 1 ] && { echo "dd: failed to open: Invalid argument" >&2; exit 1; } ;;
esac; done
# the real dd runs as a child so that its exit status is in the log (the line after the call): a refused
# O_DIRECT read ("Invalid argument") shows as a non-zero status, a read that was never tried as no line
$GA_T_DD "$@"; rc=$?
echo "dd-status rc=$rc" >> "$GA_T_LOG"
exit $rc
EOS
chmod +x "$T/shim/dd"
# the shell side of every run: functions stand in for the commands a device has and a test host
# does not (findfs, lsblk), log sync, and replace the drop_caches write; dd goes through the shim
cat > "$T/wrap.sh" <<'EOS'
dd() { "$GA_T_SHIM" "$@"; }
sync() { echo "sync" >> "$GA_T_LOG"; "$GA_T_REALSYNC"; }
findfs() { echo /dev/null; }
lsblk() { echo "$GA_T_DISKREL"; }
cmp() { [ -z "$GA_T_CMP2" ] || return 2; command cmp "$@"; }
ga_t_drop() { [ -z "$GA_T_DROPFAIL" ] || return 1; echo "drop_caches" >> "$GA_T_LOG"; }
set -- slot-install
. "$GA_T_HOOK"
EOS

pass=0; fail=0; skipped=0; NOTRUN=0
ok()  { pass=$((pass+1)); echo "  ok    $*"; }
# GA_FF is set only in a mutation child: the first red expectation proves the mutant caught and ends that run
# (fail-fast); the line names the expectation, so "caught by the intended check" can be read, not assumed
bad() { fail=$((fail+1)); echo "  FAIL  $*"; [[ -z "${GA_FF:-}" ]] || { echo "ok mutation ${MUT_LABEL[$GA_FF_I]}: caught by: $(tr "\n" " " <<<"$*" | cut -c1-150)" >&4; exit 0; }; }

# --- fixtures ---------------------------------------------------------------
SZ=2097152        # spl.img stand-in (the real one is 16 MiB; the full size runs in the loop section)
mkdisk() {  # <gpt|mbr|hybrid> <disk> <img> : 64 MiB disk, random "other slot" data from 16 MiB, hook region = img
  local kind="$1" d="$2" img="$3" isz
  isz="$(stat -c %s "$img")"
  rm -f "$d"; truncate -s 64M "$d"
  "$REAL_DD" if=/dev/urandom of="$d" bs=1M seek=16 count=47 conv=notrunc 2> /dev/null
  case "$kind" in
    gpt|hybrid)
      printf 'label: gpt\nfirst-lba: 34\nstart=32768, size=65536, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name=hassos-boot\nstart=98304, size=20480, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name=hassos-kernel0\n' | sfdisk -q "$d" > /dev/null 2>&1 || return 1
      [[ "$kind" = hybrid ]] && { sgdisk -h 1:2 "$d" > /dev/null 2>&1 || return 1; }
      fx put "$d" "$img" 32768 ;;
    mbr)
      printf 'label: dos\nlabel-id: 0x5a5a1234\nstart=32768, size=65536, type=c\nstart=98304, size=20480, type=83\n' | sfdisk -q "$d" > /dev/null 2>&1 || return 1
      fx put "$d" "$img" 0 440
      fx put "$d" "$img" 512 ;;
  esac
  [[ $isz -gt 0 ]]
}
label_of() { sfdisk -lqJ "$1" 2> /dev/null | jq -r '.partitiontable.label'; }
MARK="$T/marker"

# run <profile> <disk> <img> [mode] [extra env...] -> RC OUT LOGW (writes of the disk) LASTLINE
#   profile gnu: sh=dash, GNU tools; bb: busybox ash, busybox applets
run() {
  local prof="$1" d="$2" img="$3" mode="${4:-none}"; shift 4 2> /dev/null || shift $#
  local sh="sh" ppath="$PATH" dd="$REAL_DD"
  if [[ "$prof" = bb ]]; then sh="$BB sh"; ppath="$T/bb:$PATH"; dd="$BB dd"; fi
  DISKP="/dev/..$d"
  : > "$T/dd.log"; rm -f "$T/once"
  M0="$(fx mtime "$d" 2> /dev/null)"
  OUT="$(env PATH="$ppath" RAUC_SLOT_CLASS=spl RAUC_IMAGE_NAME="$img" GA_T_DISK="$DISKP" GA_T_DISKREL="..$d" \
         GA_T_LOG="$T/dd.log" GA_T_MODE="$mode" GA_T_DD="$dd" GA_T_STATE="$T/once" GA_T_PARTIAL=2000 \
         GA_T_CORRUPT_AT=$(( 1024 * 1024 + 7 )) GA_T_MARKER="$MARK" GA_T_DROPFAIL="" GA_T_CMP2="" GA_T_REALSYNC="$REAL_SYNC" \
         GA_T_SHIM="$T/shim/dd" GA_T_HOOK="$T/hook" "$@" $sh -c "$(cat "$T/wrap.sh")" 2>&1)"; RC=$?
  M1="$(fx mtime "$d" 2> /dev/null)"
  LOGW="$(grep " of=$DISKP " "$T/dd.log" | grep -vc " count=0\( \|$\)" || true)"
  LASTLINE="$(tail -n 1 <<< "$OUT")"
}
mkdir -p "$T/bb"
if [[ -n "$BB" ]]; then for a in dd cmp wc tr sync sh; do ln -sf "$BB" "$T/bb/$a"; done; fi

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
log_line() { grep -n "$1" "$T/dd.log" | head -n "${2:-1}" | tail -n 1 | cut -d: -f1; }  # first (or Nth) match's line number
no_marker() { [[ ! -e "$MARK" && ! -e "$MARK.new" ]]; }
marker_ok() { local since; since="$(sed -n 's/^since=//p' "$MARK")"; [[ -f "$MARK" && "$(sed -n 's/^boot_id=//p' "$MARK")" = "$(cat /proc/sys/kernel/random/boot_id)" && "$since" =~ ^[0-9]+$ && "$since" -gt 1700000000 && "$since" -le $(( $(date +%s) + 5 )) ]]; }

cases() {  # <profile> -> 0 when every expectation holds (used by the mutations, too)
  local P="$1" f0=$fail d img sum lab n lw lsync ldrop lread nrd nbad wcalls
  img="$T/spl.img"; fx mkimg "$img" $SZ 11; fx mkimg "$T/spl2.img" $SZ 12
  d="$T/disk-$P"
  # ---------------- GPT (the iHost: GPT; the DSGW-210: hybrid, sfdisk reports gpt) ----------------
  mkdisk gpt "$d" "$img" || { bad "fixture: GPT disk"; return 1; }
  [[ "$(label_of "$d")" = gpt ]] || { bad "fixture: sfdisk does not call the disk gpt"; return 1; }
  rm -f "$MARK"
  run "$P" "$d" "$img"; want_skip "[$P] GPT equal -> not written (no dd of the disk, mtime unchanged)"
  # the comparison reads the media with whole 32 KiB blocks, every read O_DIRECT
  nrd="$(grep -c " if=$DISKP " "$T/dd.log" || true)"
  nbad="$(grep " if=$DISKP " "$T/dd.log" | grep -vc "iflag=direct bs=32768" || true)"
  [[ "$nrd" -ge 2 && "$nbad" -eq 0 ]] && ok "[$P] every read of the disk is 'iflag=direct bs=32768' ($nrd reads)" || bad "[$P] reads of the disk: $nrd, not direct/32768: $nbad"
  grep -q " of=$DISKP oflag=direct conv=notrunc bs=32768 count=0" "$T/dd.log" && ok "[$P] the O_DIRECT probe opens the DISK with the write block size (bs=32768, count=0)" || bad "[$P] probe line missing: $(grep 'count=0' "$T/dd.log" | head -2)"
  no_marker && ok "[$P] equal, no marker: none is created" || bad "[$P] equal created a marker"
  [[ "$(fx cut "$d" gpt "$img")" = "$(fx cut "$d" gpt "$img")" ]]
  # bytes the hook never writes may differ: the GPT header (LBA 1) and table (LBA 2..33)
  fx flip "$d" 512; fx flip "$d" 1500; fx flip "$d" 16384
  run "$P" "$d" "$img"; want_skip "[$P] GPT table bytes differ from spl.img's zeros -> still equal, not written"
  for n in "32768:first byte of the region" "$(( SZ / 2 )):middle" "$(( SZ - 1 )):last byte of spl.img" "32769:second byte" "$(( SZ - 2 )):second last byte"; do
    mkdisk gpt "$d" "$img"; fx flip "$d" "${n%%:*}"; sum="$(fx cut "$d" gpt "$img")"
    rm -f "$MARK"
    run "$P" "$d" "$img"; want_written "[$P] GPT differs at ${n#*:} -> written and verified, rest untouched" "$d" "$img" gpt "$sum"
  done
  # the write call: conv=notrunc,fsync, oflag=direct (probe ok), marker set BEFORE it, then sync -> drop_caches -> direct reads
  mkdisk gpt "$d" "$img"; fx flip "$d" $(( SZ / 2 )); rm -f "$MARK"
  run "$P" "$d" "$img"
  lw="$(grep -n " of=$DISKP " "$T/dd.log" | grep -v " count=0" | tail -n 1 | cut -d: -f1)"
  wcalls="$(grep " of=$DISKP " "$T/dd.log" | grep -v " count=0")"
  grep -q "conv=notrunc,fsync" <<<"$wcalls" && ok "[$P] the write is 'conv=notrunc,fsync'" || bad "[$P] the write call has no fsync: $(grep ' of=' "$T/dd.log" | tail -1)"
  grep -q "oflag=direct" <<<"$wcalls" && ok "[$P] the probe passed -> the write is oflag=direct" || bad "[$P] write without oflag=direct although the probe passed"
  grep -q "marker-present-at-write" "$T/dd.log" && ok "[$P] the marker exists BEFORE the first write" || bad "[$P] no marker at the first write"
  lsync="$(awk -v l="${lw:-0}" 'NR>l && /^sync$/ {print NR; exit}' "$T/dd.log")"
  ldrop="$(awk -v l="${lw:-0}" 'NR>l && /^drop_caches$/ {print NR; exit}' "$T/dd.log")"
  lread="$(awk -v l="${lw:-0}" 'NR>l && / if=.*iflag=direct bs=32768/ {print NR; exit}' "$T/dd.log")"
  [[ -n "$lsync" && -n "$ldrop" && -n "$lread" && "$lsync" -lt "$ldrop" && "$ldrop" -lt "$lread" ]] \
    && ok "[$P] after the write: sync -> drop_caches -> direct read-back (log lines $lw < $lsync < $ldrop < $lread)" \
    || bad "[$P] order after the write: write=$lw sync=$lsync drop=$ldrop read=$lread"
  nbad="$(awk -v l="${lw:-0}" 'NR>l && / if=/ && !/iflag=direct/' "$T/dd.log" | wc -l)"
  [[ "$nbad" -eq 0 ]] && ok "[$P] the read-back is direct only (no cached read after the write)" || bad "[$P] $nbad cached read(s) after the write"
  no_marker && ok "[$P] verified write -> the marker is removed" || bad "[$P] marker left after a verified write"
  # probe refused: written without oflag=direct, still verified
  mkdisk gpt "$d" "$img"; fx flip "$d" $(( SZ / 2 )); sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img" no-odirect
  wcalls="$(grep " of=$DISKP " "$T/dd.log" | grep -v " count=0")"
  if grep -q "oflag=direct" <<<"$wcalls"; then bad "[$P] probe refused but the write is oflag=direct"; else want_written "[$P] O_DIRECT probe refused -> buffered write (no oflag=direct), still verified" "$d" "$img" gpt "$sum"; fi
  mkdisk gpt "$d" "$img"; sum="$(fx cut "$d" gpt "$T/spl2.img")"; rm -f "$MARK"
  run "$P" "$d" "$T/spl2.img"; want_written "[$P] GPT new spl.img (every byte differs) -> written and verified" "$d" "$T/spl2.img" gpt "$sum"
  # the bytes after the image end (the other slots) are never part of the comparison
  mkdisk gpt "$d" "$img"; fx flip "$d" $(( SZ )); fx flip "$d" $(( 20 * 1024 * 1024 ))
  run "$P" "$d" "$img"; want_skip "[$P] GPT bytes past the end of spl.img differ -> equal, not written"
  # image sizes that are no multiple of 32768 / 512: whole-block reads, no false skip, no unaligned read
  for n in $(( SZ - 300 )) $(( 32768 * 5 + 1 )) 40000; do
    head -c "$n" "$img" > "$T/odd.img"; mkdisk gpt "$d" "$T/odd.img"
    run "$P" "$d" "$T/odd.img"; want_skip "[$P] odd image size $n, equal -> not written"
    nbad="$(grep " if=$DISKP " "$T/dd.log" | grep -vc "bs=32768" || true)"
    [[ "$nbad" -eq 0 ]] && ok "[$P] odd image size $n: every read uses bs=32768" || bad "[$P] odd size $n: $nbad read(s) not bs=32768"
    fx flip "$d" $(( n - 1 )); sum="$(fx cut "$d" gpt "$T/odd.img")"
    run "$P" "$d" "$T/odd.img"; want_written "[$P] odd image size $n, last byte differs -> written and verified" "$d" "$T/odd.img" gpt "$sum"
  done
  # an image that holds nothing beyond sector 64: not comparable, never a skip
  head -c 32768 "$img" > "$T/tiny.img"; mkdisk gpt "$d" "$T/tiny.img" 2> /dev/null
  run "$P" "$d" "$T/tiny.img"
  [[ "$OUT" != *"identical"* ]] && ok "[$P] an image with no bootloader range is never reported as identical" || bad "[$P] tiny image reported identical: ${OUT: -120}"
  # short disk: the region is not all there
  mkdisk gpt "$d" "$img"; truncate -s $(( 1024 * 1024 )) "$d"; sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img"
  [[ $LOGW -ge 1 && "$OUT" != *"not written"* ]] && ok "[$P] GPT disk shorter than the region -> NOT skipped, written" || bad "[$P] short disk: writes=$LOGW out: ${OUT: -160}"
  # unreadable disk: the comparison cannot be done -> written, and the missing proof is loud; marker stays
  mkdisk gpt "$d" "$img"; sum="$(fx cut "$d" gpt "$img")"; rm -f "$MARK"
  run "$P" "$d" "$img" read-fail
  [[ $LOGW -ge 1 && "$OUT" == *"cannot be compared"* && "$OUT" == *"UNVERIFIED"* ]] && ok "[$P] GPT disk unreadable -> written (never skipped), cannot-compare and UNVERIFIED announced" \
    || bad "[$P] unreadable: rc=$RC writes=$LOGW out: ${OUT: -200}"
  marker_ok && ok "[$P] unverified write -> the marker stays (names this boot)" || bad "[$P] no marker after an unverified write"
  rm -f "$MARK"
  # no iflag=direct but drop_caches works: equal -> skipped, differs -> written and verified
  mkdisk gpt "$d" "$img"
  run "$P" "$d" "$img" no-direct; want_skip "[$P] GPT no direct read, drop_caches ok: equal -> not written"
  fx flip "$d" $(( SZ - 1 )); sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img" no-direct; want_written "[$P] GPT no direct read, drop_caches ok: differs -> written and verified" "$d" "$img" gpt "$sum"
  # no uncached read at all: cannot compare, so an equal disk is written anyway, loudly
  mkdisk gpt "$d" "$img"
  run "$P" "$d" "$img" no-direct GA_T_DROPFAIL=1
  [[ $RC -eq 0 && $LOGW -ge 1 && "$OUT" == *"cannot be compared"* && "$OUT" == *"UNVERIFIED"* ]] && ok "[$P] GPT no uncached read at all -> equal disk written anyway (never skipped), UNVERIFIED announced" \
    || bad "[$P] no uncached read: rc=$RC writes=$LOGW out: ${OUT: -200}"
  # cmp itself in trouble (exit 2: an image file that cannot be opened is the real-world cause): never "equal"
  mkdisk gpt "$d" "$img"; rm -f "$MARK"
  run "$P" "$d" "$img" none GA_T_CMP2=1
  [[ "$OUT" != *"identical"* && $RC -eq 14 && $LOGW -ge 1 ]] && ok "[$P] cmp exits 2 (cannot read the image) on an EQUAL disk -> never 'identical': written, never verified, exit 14" || bad "[$P] cmp trouble: rc=$RC writes=$LOGW out: ${OUT: -200}"
  # ... and a failing write is still a failure then (the dd error is not ignored)
  mkdisk gpt "$d" "$img"
  run "$P" "$d" "$img" "no-direct fail-write" GA_T_DROPFAIL=1
  [[ $RC -eq 14 ]] && ok "[$P] no uncached read AND a failing write -> exit 14 (a dd error is never ignored)" || bad "[$P] fail-write without uncached read: rc=$RC out: ${OUT: -160}"
  rm -f "$MARK"
  # write failures
  mkdisk gpt "$d" "$img"; fx flip "$d" $(( SZ / 2 )); sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img" fail-write; want_failed "[$P] GPT write error every time -> 3 attempts, exit 14, loud last line" 3
  [[ "$(fx region "$d" gpt "$img")" = differ ]] && ok "[$P] GPT write error -> nothing was written" || bad "[$P] write error changed the disk?"
  marker_ok && ok "[$P] exit 14 -> the marker is KEPT (names this boot)" || bad "[$P] no marker after exit 14"
  rm -f "$MARK"
  mkdisk gpt "$d" "$img"; fx flip "$d" $(( SZ / 2 ))
  run "$P" "$d" "$img" lose-write; want_failed "[$P] GPT write silently lost (dd exit 0) -> read-back catches it, 3 attempts, exit 14" 3
  marker_ok && ok "[$P] lost write -> exit 14 keeps the marker" || bad "[$P] no marker after the lost write"
  rm -f "$MARK"
  mkdisk gpt "$d" "$img"; fx flip "$d" $(( SZ / 2 ))
  run "$P" "$d" "$img" corrupt; want_failed "[$P] GPT write corrupts a byte -> read-back catches it, 3 attempts, exit 14" 3
  rm -f "$MARK"
  mkdisk gpt "$d" "$img"; fx flip "$d" $(( SZ / 2 )); sum="$(fx cut "$d" gpt "$img")"
  run "$P" "$d" "$img" fail-once
  if [[ $RC -eq 0 && $LOGW -eq 2 ]]; then want_written "[$P] GPT transient write error -> second attempt succeeds, verified" "$d" "$img" gpt "$sum"; else bad "[$P] transient error: rc=$RC writes=$LOGW out: ${OUT: -160}"; fi
  no_marker && ok "[$P] recovered on attempt 2 -> the marker is removed" || bad "[$P] marker left after the recovery"
  # power cut: partial write, the hook process dies, the marker is left; the next OTA repairs and clears it
  mkdisk gpt "$d" "$img"; fx flip "$d" 40000; fx flip "$d" $(( SZ - 1 )); sum="$(fx cut "$d" gpt "$img")"; rm -f "$MARK"
  run "$P" "$d" "$img" partial
  [[ $RC -ne 0 && "$(fx region "$d" gpt "$img")" = differ ]] && ok "[$P] power cut: partial write, hook killed (rc=$RC), disk left half-written" || bad "[$P] power cut simulation: rc=$RC region=$(fx region "$d" gpt "$img")"
  marker_ok && ok "[$P] power cut: the marker is on the disk (set before the write)" || bad "[$P] no marker after the power cut"
  run "$P" "$d" "$img"; want_written "[$P] second OTA after the power cut -> detects the difference, repairs, verified" "$d" "$img" gpt "$sum"
  no_marker && ok "[$P] the repair removes the marker" || bad "[$P] marker left after the repair"
  run "$P" "$d" "$img"; want_skip "[$P] third OTA -> equal again, not written"
  # a stale marker (an earlier boot) next to an equal disk: cleared by the read that proves it
  printf 'boot_id=00000000-0000-0000-0000-000000000000\nsince=1\n' > "$MARK"
  run "$P" "$d" "$img"; want_skip "[$P] stale marker + equal disk -> not written"
  no_marker && ok "[$P] an equal read clears the marker" || bad "[$P] stale marker survived an equal read"
  # marker not writable: the update goes on, and it is said
  mkdisk gpt "$d" "$img"; fx flip "$d" 40000; sum="$(fx cut "$d" gpt "$img")"
  mkdir -p "$T/rodir"; chmod 555 "$T/rodir"
  run "$P" "$d" "$img" none GA_T_MARKER="$T/rodir/marker"
  chmod 755 "$T/rodir"
  if [[ $RC -eq 0 && "$OUT" == *"cannot write the marker"* ]]; then want_written "[$P] marker not writable -> announced, the update goes on, written and verified" "$d" "$img" gpt "$sum"; else bad "[$P] unwritable marker: rc=$RC out: ${OUT: -200}"; fi
  # sfdisk cannot read the disk: errexit still aborts, nothing is written, no fall-through to the MBR branch
  run "$P" "$T/does-not-exist" "$img" 2> /dev/null || true
  [[ $RC -ne 0 && $LOGW -eq 0 ]] && ok "[$P] unreadable partition table -> hook aborts (rc=$RC), nothing written" || bad "[$P] missing disk: rc=$RC writes=$LOGW"
  # ---------------- hybrid (DSGW-210 layout): sfdisk says gpt -> GPT ranges, MBR sector untouched ----------------
  mkdisk hybrid "$d" "$img" || { bad "fixture: hybrid disk"; return 1; }
  lab="$(label_of "$d")"
  [[ "$lab" = gpt ]] && ok "[$P] hybrid disk: sfdisk reports label gpt (the hook takes the GPT branch)" || bad "[$P] hybrid disk: sfdisk reports '$lab'"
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
loop_cases() {
  local P="$1" d="$T/loopdisk" img="$T/spl16.img" dev w0 w1 sum sh="sh" ppath="$PATH" dd="$REAL_DD" ds devs
  if [[ "$P" = bb ]]; then sh="$BB sh"; ppath="$T/bb:$PATH"; dd="$BB dd"; fi
  fx mkimg "$img" 16777216 21
  SZ_SAVE=$SZ; SZ=16777216
  mkdisk gpt "$d" "$img" || { bad "fixture: 16 MiB GPT loop disk"; SZ=$SZ_SAVE; return; }
  dev="$(sudo -n losetup -f --show "$d")" || { bad "losetup failed"; SZ=$SZ_SAVE; return; }
  LOOPS+=("$dev"); sudo -n chmod 666 "$dev"
  local st="/sys/block/${dev#/dev/}/stat"
  wsect() { awk '{print $7}' "$st"; }
  lrun() {  # <device> <mode>: the hook as root on the loop device (findfs/lsblk are functions; dd is the shim)
    local ld="$1" mode="$2"
    : > "$T/dd.log"; rm -f "$T/once" "$MARK"; w0="$(wsect)"
    OUT="$(sudo -n env PATH="$ppath" RAUC_SLOT_CLASS=spl RAUC_IMAGE_NAME="$img" GA_T_DISK="$ld" GA_T_DISKREL="${ld#/dev/}" \
           GA_T_LOG="$T/dd.log" GA_T_MODE="$mode" GA_T_DD="$dd" GA_T_STATE="$T/once" GA_T_MARKER="$MARK" GA_T_DROPFAIL="" GA_T_CMP2="" \
           GA_T_REALSYNC="$REAL_SYNC" GA_T_SHIM="$T/shim/dd" GA_T_HOOK="$T/hook" $sh -c "$(cat "$T/wrap.sh")" 2>&1)"; RC=$?
    w1="$(wsect)"; LOGW="$(grep " of=$ld " "$T/dd.log" | grep -vc " count=0\( \|$\)" || true)"; LASTLINE="$(tail -n 1 <<< "$OUT")"
  }
  lrun "$dev" none
  [[ $RC -eq 0 && "$w0" = "$w1" && $LOGW -eq 0 && "$OUT" == *"identical"* ]] \
    && ok "[loop $P $dev] full-size equal -> kernel wrote 0 sectors to the device (counter $w0 -> $w1), no dd of it" \
    || bad "[loop $P] equal: rc=$RC sectors $w0 -> $w1 writes=$LOGW out: ${OUT: -160}"
  fx flip "$d" $(( 16777216 - 1 )); sync; sudo -n blockdev --flushbufs "$dev" 2> /dev/null || true
  lrun "$dev" none
  [[ $RC -eq 0 && $(( w1 - w0 )) -ge 32704 && "$(fx region "$d" gpt "$img")" = equal && "$OUT" == *"verified"* ]] \
    && ok "[loop $P] full-size last byte differs -> $(( w1 - w0 )) sectors written, verified (the image's own busybox tools: $([[ "$P" = bb ]] && echo yes || echo no))" \
    || bad "[loop $P] last byte: rc=$RC sectors $(( w1 - w0 )) out: ${OUT: -160}"
  # odd range on a real block device: the reads are whole 32 KiB blocks, so O_DIRECT is accepted
  head -c $(( 16777216 - 4097 )) "$img" > "$T/odd16.img"
  local img0="$img"; img="$T/odd16.img"
  lrun "$dev" none
  nbad="$(grep " if=$dev " "$T/dd.log" | grep -vc "bs=32768" || true)"
  ndir="$(grep " if=$dev " "$T/dd.log" | grep -c "iflag=direct" || true)"
  dst="$(awk -v d=" if=$dev " 'index($0, d) && /iflag=direct/ { getline nx; sub(/^dd-status /, "", nx); printf "%s ", nx }' "$T/dd.log")"
  echo "  NOTE  [loop $P] reads of the loop device with iflag=direct: $ndir; their dd exit statuses: ${dst:-none}"
  [[ $RC -eq 0 && "$nbad" -eq 0 ]] && ok "[loop $P] odd image size on a block device: every read is a whole 32 KiB block (bs=32768, $ndir of them iflag=direct), rc=0" || bad "[loop $P] odd size: rc=$RC reads not bs=32768: $nbad; reads: $(grep " if=$dev " "$T/dd.log" | cut -c1-120 | head -4 | tr '\n' '|')"
  [[ "$ndir" -ge 2 ]] || echo "  NOTE  [loop $P] this host's loop device refused iflag=direct reads (fell back to drop_caches); the direct flag is asserted on the file-backed disks"
  img="$img0"
  # short device: an 8 MiB device cannot take the 16 MiB region -> the write fails, loudly
  ds="$T/loopshort"
  rm -f "$ds"; truncate -s 8M "$ds"
  printf 'label: gpt\nfirst-lba: 34\nstart=2048, size=4096, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name=hassos-boot\n' | sfdisk -q "$ds" > /dev/null 2>&1
  devs="$(sudo -n losetup -f --show "$ds")" && { LOOPS+=("$devs"); sudo -n chmod 666 "$devs"; }
  lrun "$devs" none
  [[ $RC -eq 14 && $LOGW -eq 3 && "$LASTLINE" == *"NOT verified"* && "$OUT" != *"not written"* ]] \
    && ok "[loop $P] device shorter than the region -> not skipped, 3 write attempts fail (ENOSPC), exit 14, loud" \
    || bad "[loop $P] short device: rc=$RC writes=$LOGW out: ${OUT: -220}"
  marker_ok && ok "[loop $P] ... and the marker is kept" || bad "[loop $P] no marker after the failed write"
  rm -f "$MARK"
  SZ=$SZ_SAVE
}

if [[ -z "${GA_GATE_MUTATION:-}" ]]; then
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
  [[ -n "$BB" ]] && loop_cases bb
elif [[ -n "${GA_GATE_REQUIRE_LOOP:-}" ]]; then
  bad "no sudo/losetup and GA_GATE_REQUIRE_LOOP is set"
else
  skipped=$((skipped+1)); echo "  NOT RUN  loop-device section (needs passwordless sudo + losetup)"
fi
fi

# --- mutations of the live hook -------------------------------------------------
# One table; each mutation runs in its own process (own scratch dir), four at a time.
MUT_LABEL=(); MUT_FROM=(); MUT_TO=()
defmut() { MUT_LABEL+=("$1"); MUT_FROM+=("$2"); MUT_TO+=("$3"); }
defmut always-write '    if [ "${_is_state}" -eq 0 ]; then
        echo "GA SPL: the bootloader on' '    if false; then
        echo "GA SPL: the bootloader on'
defmut cannot-compare-equal '            *) _ss_rc=2 ;;' '            *) ;;'
defmut no-uncached-is-equal '    ga_spl_uncached "$1" || return 2' '    ga_spl_uncached "$1" || return 0'
defmut verify-always-ok '            if [ "${_is_state}" -eq 0 ]; then
                echo "GA SPL: bootloader written and read back' '            if true; then
                echo "GA SPL: bootloader written and read back'
defmut no-retry 'while [ "${_is_try}" -le 3 ]' 'while [ "${_is_try}" -le 1 ]'
defmut exit-code-0 '    exit 14' '    exit 0'
defmut start-wrong 'echo "32768 $(( _sr_sz - 32768 ))"' 'echo "65536 $(( _sr_sz - 65536 ))"'
defmut end-short 'echo "32768 $(( _sr_sz - 32768 ))"' 'echo "32768 $(( _sr_sz - 32769 ))"'
defmut mbr-boot-code-short 'echo "0 440"' 'echo "0 439"'
defmut mbr-sector1-skipped 'echo "512 $(( _sr_sz - 512 ))"' 'echo "512 $(( 1024 ))"'
defmut first-range-only '            1) return 1 ;;' '            1) return 0 ;;'
defmut cmp-trouble-is-equal '$(( $3 - _sc_a0 )) "$3"; then' '$(( $3 - _sc_a0 )) "$3" || [ "$?" -eq 2 ]; then'
defmut marker-since-zero '"$(date +%s)" \
        > /mnt/data' '0 \
        > /mnt/data'
defmut probe-writes 'oflag=direct conv=notrunc bs=32768 count=0 2> /dev/null; then' 'oflag=direct conv=notrunc bs=32768 2> /dev/null; then'
defmut cmp-length-unbounded 'cmp -s -n "$4" - "$2"' 'cmp -s - "$2"'
defmut cache-read 'dd if="$1" iflag=direct bs=32768 count=1 of=/dev/null 2> /dev/null; then
        GA_SPL_RD="iflag=direct"' 'dd if="$1" bs=32768 count=1 of=/dev/null 2> /dev/null; then
        GA_SPL_RD=""'
defmut no-fsync 'conv=notrunc,fsync ${FLAGS} bs=512 seek=64 skip=64' 'conv=notrunc ${FLAGS} bs=512 seek=64 skip=64'
defmut no-sync-before-verify '            ga_spl_flush
' ''
defmut no-sync-in-flush '    sync
    { echo 3 > /proc/sys/vm/drop_caches; } 2> /dev/null || true' '    { echo 3 > /proc/sys/vm/drop_caches; } 2> /dev/null || true'
defmut no-drop-in-flush '    sync
    { echo 3 > /proc/sys/vm/drop_caches; } 2> /dev/null || true' '    sync'
defmut probe-always-true 'if dd if=/dev/null of="${DEVICE_ROOT}" oflag=direct conv=notrunc bs=32768 count=0 2> /dev/null; then' 'if true; then'
defmut probe-always-false 'if dd if=/dev/null of="${DEVICE_ROOT}" oflag=direct conv=notrunc bs=32768 count=0 2> /dev/null; then' 'if false; then'
defmut probe-small-block 'oflag=direct conv=notrunc bs=32768 count=0' 'oflag=direct conv=notrunc bs=512 count=0'
defmut read-small-block 'dd if="$1" ${GA_SPL_RD} bs=32768 skip=$(( _sc_a0 / 32768 )) count=$(( _sc_n / 32768 ))' 'dd if="$1" ${GA_SPL_RD} bs=512 skip=$(( _sc_a0 / 512 )) count=$(( _sc_n / 512 ))'
defmut dd-error-ignored 'bs=512 seek=64 skip=64 || _is_w=1' 'bs=512 seek=64 skip=64 || true'
defmut marker-never-set '    ga_spl_marker_set
    _is_try=1' '    _is_try=1'
defmut marker-not-cleared '                echo "GA SPL: bootloader written and read back from the media - verified (attempt ${_is_try})"
                ga_spl_marker_clear' '                echo "GA SPL: bootloader written and read back from the media - verified (attempt ${_is_try})"'
defmut marker-cleared-on-14 '    exit 14' '    ga_spl_marker_clear
    exit 14'
defmut marker-error-blocks 'the reboot guard is NOT armed for this write (the update goes on)" >&2' 'the reboot guard is NOT armed for this write (the update goes on)" >&2; exit 15'
defmut equal-keeps-marker '        ga_spl_marker_clear
        return 0
    elif' '        return 0
    elif'

run_one_mutation() {  # <index>: apply it to the live hook, run the cases, print one verdict line
  local i="$1" fs ps r
  python3 -I - "$T/hook.live" "$T/hook.m" "${MUT_FROM[$i]}" "${MUT_TO[$i]}" <<'PY' || { echo "FAIL mutation ${MUT_LABEL[$i]}: pattern not found (dead mutation)"; return; }
import sys
s = open(sys.argv[1]).read(); a, b = sys.argv[3], sys.argv[4]
if s.count(a) < 1: sys.exit(1)
open(sys.argv[2], "w").write(s.replace(a, b, 1))
PY
  variant "$T/hook.m" "$T/hook" || { echo "FAIL mutation ${MUT_LABEL[$i]}: the test copy could not be derived"; return; }
  fs=$fail; ps=$pass; GA_FF=1; GA_FF_I=$i; exec 4>&1
  cases "$MUTP" > /dev/null 2>&1; r=$((fail - fs))
  fail=$fs; pass=$ps
  if [[ $r -gt 0 ]]; then echo "ok mutation ${MUT_LABEL[$i]}: caught ($r expectation(s) went red)"; else echo "FAIL mutation ${MUT_LABEL[$i]} was NOT caught"; fi
}
MUTP=gnu; [[ -n "$BB" ]] && MUTP=bb
if [[ -n "${GA_GATE_MUTATION:-}" ]]; then
  run_one_mutation "$GA_GATE_MUTATION"
  exit 0
fi
if [[ -z "${RAUC_HOOK_OVERRIDE:-}" && -z "${GA_GATE_NO_MUTATIONS:-}" ]]; then
  echo "== mutations of the live hook (each must turn the cases red; ${#MUT_LABEL[@]} of them, ${GA_GATE_JOBS:-4} at a time)"
  mkdir -p "$T/mres"
  running=0
  for i in "${!MUT_LABEL[@]}"; do
    ( GA_GATE_MUTATION="$i" GA_GATE_TMP="$TMPBASE" bash "${BASH_SOURCE[0]}" > "$T/mres/$i" 2>&1 ) &
    running=$((running+1))
    if [[ $running -ge ${GA_GATE_JOBS:-4} ]]; then wait -n; running=$((running-1)); fi
  done
  wait
  for i in "${!MUT_LABEL[@]}"; do
    line="$(tail -n 1 "$T/mres/$i")"
    case "$line" in
      ok*) pass=$((pass+1)); echo "  ok    ${line#ok }" ;;
      *) fail=$((fail+1)); echo "  FAIL  [mutation ${MUT_LABEL[$i]}] $(head -c 300 "$T/mres/$i" | tr '\n' ' ')" ;;
    esac
  done
fi

echo "rauc_hook_spl: $pass passed, $fail failed, $((skipped + NOTRUN)) not run"
[[ $fail -eq 0 ]]
