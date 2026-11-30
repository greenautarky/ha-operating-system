#!/usr/bin/env bash
# journald_volatile/selftest.sh - the journal is PERSISTENT on the data partition,
# hard-capped, a loud check watches the fallback, AND the failure trail that
# covers a lost journal is wired to all three triggers and bounded.
# (The directory keeps its name from the era when the journal was RAM-only,
# Odoo #1256 option C; reversed 2026-11-30 after a field outage that could not be
# reconstructed. Renaming would break the CI reference for no gain.)
#
# WHY
#   Persistent journald is a size/wear trade: it must stay bounded, it must be
#   on the DATA partition (/etc and /usr are a read-only image), and when it
#   silently falls back to RAM (disk full) the reboot erases the evidence again,
#   so the fallback must be loud. Each half rots on its own: a board drop-in can
#   flip Storage= back or lift the cap, a unit can lose its enable link.
#
# WHAT IT CHECKS (check_tree, run over fixtures AND the live tree of EVERY board)
#   The tree is the MERGED view of a board's rootfs overlays, in the order its
#   defconfig's BR2_ROOTFS_OVERLAY lists them (HAOS 18.x: upstream HAOS, the GA
#   layer, the board tree). journald settings are read as journald reads them:
#   main file, then every journald.conf.d drop-in sorted by file name, last
#   assignment wins (scripts/lib/journald-effective.sh). A board drop-in that
#   sorts after the GA one and sets Storage= back is a STORAGE failure.
#   STORAGE      the effective Storage= is persistent
#   SYSTEMMAX    the effective SystemMaxUse is set and <= 64M (data partition)
#   KEEPFREE     the effective SystemKeepFree is set and >= 64M
#   PCHECK       usr/libexec/ga-journal-persist-check is executable, logs its
#                failure at warning level (<4>), and its unit is enabled in
#                multi-user.target.wants
#   SCRIPT       usr/libexec/ga-journal-dump exists and is executable
#   BOUND        MAX_BYTES <= 2 MiB and the output is cut by head -c "$MAX_BYTES"
#   KEEP         KEEP in 1..10 and rotation compares against it
#   UNIT_STOP    the shutdown unit runs the script as ExecStop, ordered After the
#                data mount (so ExecStop runs while it is still mounted)
#   UNIT_ENABLED the unit is linked into sysinit.target.wants
#   HOOK_RAUC    ga-rauc-install calls the script BEFORE `rauc install`
#   HOOK_BOOT    ga-boot-check calls the script
#   FB_PATH      no fluent-bit config pins a systemd input to /run/log/journal
#                (that is the RAM journal: after the flush it is empty)
#
# BEHAVIOUR (live script, fake journalctl, dash)
#   - output stays <= the bound although the fake journal is ~10x larger,
#     each priority class (boot/RAUC, kernel, PID 1, warnings) is present
#   - 8 dumps leave exactly KEEP files, same boot+reason replaces itself
#   - RED: a mutant with the caps/guard removed breaches the bound
#
# Fixtures: must-fail/<name>/ trees each break exactly one check and must be
# flagged with exactly that tag; must-pass/<name>/ must be clean. A fixture's
# tree is overlay/, followed by overlay-board/ when present (a board tree that
# overwrites or adds to the GA layer).
# The component fluent-bit-tier0.conf (ga-telemetry-config at the version.yaml
# pin) is fetched like the cursor-sync gate does; TIER0_OVERLAY_CONF=<file>
# overrides offline.
#
# Exit 0 = green, 1 = a verdict failed, 2 = could not check (never green).
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
HERE="$ROOT/tests/gates/journald_volatile"
# shellcheck source=../../../scripts/lib/tree-paths.sh
. "$ROOT/scripts/lib/tree-paths.sh"
# shellcheck source=../../../scripts/lib/journald-effective.sh
. "$ROOT/scripts/lib/journald-effective.sh"
GA_REPO_ROOT="$ROOT"
OVL="$ROOT/$GA_LAYER_DIR/rootfs-overlay"
die2() { echo "ERROR (could not check): $*" >&2; exit 2; }
pass=0 fail=0
ok()  { pass=$((pass + 1)); echo "  ok    $1"; }
bad() { fail=$((fail + 1)); echo "  FAIL  $1"; }

W="$(mktemp -d "${TMPDIR:-/tmp}/jd-gate.XXXXXX")"
trap 'rm -rf "$W"' EXIT

# size_mb <value like 64M|1G|512K> -> MB (integer, rounded up); empty on garbage
size_mb() {
  case "$1" in
    *[Gg]) echo $(( ${1%[Gg]} * 1024 )) ;;
    *[Mm]) echo "${1%[Mm]}" ;;
    *[Kk]) echo 1 ;;
    *[!0-9]*|"") echo "" ;;
    *) echo $(( $1 / 1048576 + 1 )) ;;
  esac
}

# check_tree <roots, ':'-separated, overlay order> <fluent-conf>... -> one TAG per failed check
check_tree() {
  local -a R; IFS=: read -r -a R <<<"$1"; shift
  local sc unit st rm n max keep l_h l_r rin bc pc
  f_() { ov_file "$1" "${R[@]}" || echo "/nonexistent/$1"; }
  sc="$(f_ usr/libexec/ga-journal-dump)"
  unit="$(f_ usr/lib/systemd/system/ga-journal-dump-shutdown.service)"
  rin="$(f_ usr/sbin/ga-rauc-install)"
  bc="$(f_ usr/libexec/ga-boot-check)"

  st="$(jd_effective Storage "${R[@]}" | tr 'A-Z' 'a-z')"
  [ "$st" = persistent ] || echo STORAGE
  rm="$(jd_effective SystemMaxUse "${R[@]}")"
  n="$(size_mb "$rm")"
  { [ -n "$n" ] && [ "$n" -le 64 ]; } || echo SYSTEMMAX
  rm="$(jd_effective SystemKeepFree "${R[@]}")"
  n="$(size_mb "$rm")"
  { [ -n "$n" ] && [ "$n" -ge 64 ]; } || echo KEEPFREE
  pc="$(f_ usr/libexec/ga-journal-persist-check)"
  { [ -x "$pc" ] && grep -qE '^[^#]*echo "<4>' "$pc" \
    && grep -qE '^ExecStart=.*ga-journal-persist-check' "$(f_ usr/lib/systemd/system/ga-journal-persist-check.service)" 2>/dev/null \
    && [ -L "$(f_ etc/systemd/system/multi-user.target.wants/ga-journal-persist-check.service)" ]; } || echo PCHECK

  if [ ! -x "$sc" ]; then echo SCRIPT; echo BOUND; echo KEEP
  else
    max="$(sed -n 's/^MAX_BYTES=\([0-9]*\)$/\1/p' "$sc" | head -1)"
    { [ -n "$max" ] && [ "$max" -le 2097152 ] && grep -qE '^[^#]*head -c "\$MAX_BYTES"' "$sc"; } || echo BOUND
    keep="$(sed -n 's/^KEEP=\([0-9]*\)$/\1/p' "$sc" | head -1)"
    { [ -n "$keep" ] && [ "$keep" -ge 1 ] && [ "$keep" -le 10 ] && grep -qE '^[^#]*-gt "\$KEEP"' "$sc"; } || echo KEEP
  fi

  { grep -qE '^ExecStop=.*ga-journal-dump' "$unit" 2>/dev/null \
    && grep -E '^After=' "$unit" | grep -q 'mnt-data.mount'; } || echo UNIT_STOP
  [ -L "$(f_ etc/systemd/system/sysinit.target.wants/ga-journal-dump-shutdown.service)" ] || echo UNIT_ENABLED

  l_h="$(grep -nE '^[^#]*ga-journal-dump|^[^#]*JOURNAL_DUMP_BIN" ' "$rin" 2>/dev/null | head -1 | cut -d: -f1)"
  l_r="$(grep -nE '^[^#]*rauc install "' "$rin" 2>/dev/null | head -1 | cut -d: -f1)"
  { [ -n "$l_h" ] && [ -n "$l_r" ] && [ "$l_h" -lt "$l_r" ]; } || echo HOOK_RAUC
  grep -qE '^[^#]*ga-journal-dump' "$bc" 2>/dev/null || echo HOOK_BOOT

  if [ "$#" -gt 0 ] && grep -hE '^[[:space:]]*Path[[:space:]]+.*/run/log/journal' "$@" 2>/dev/null | grep -q .; then echo FB_PATH; fi
}

fx_roots() { if [ -d "$1/overlay-board" ]; then echo "$1/overlay:$1/overlay-board"; else echo "$1/overlay"; fi; }

# --- fixtures --------------------------------------------------------------
echo "fixtures:"
nf=0 np=0
for d in "$HERE"/must-fail/*/; do
  [ -d "$d" ] || continue; nf=$((nf + 1)); name="$(basename "$d")"
  want="$(cat "$d/EXPECT" 2>/dev/null)"
  [ -n "$want" ] || die2 "must-fail/$name has no EXPECT file"
  got="$(check_tree "$(fx_roots "$d")" "$d"/fluent/*.conf | sort | tr '\n' ' ' | sed 's/ $//')"
  if [ "$got" = "$want" ]; then ok "must-fail $name flagged exactly: $got"
  else bad "must-fail $name: expected '$want', got '${got:-nothing}'"; fi
done
for d in "$HERE"/must-pass/*/; do
  [ -d "$d" ] || continue; np=$((np + 1)); name="$(basename "$d")"
  got="$(check_tree "$(fx_roots "$d")" "$d"/fluent/*.conf | tr '\n' ' ')"
  if [ -z "$got" ]; then ok "must-pass $name clean"; else bad "must-pass $name flagged: $got"; fi
done
[ "$nf" -ge 6 ] && [ "$np" -ge 1 ] || die2 "fixture dirs incomplete (must-fail=$nf must-pass=$np)"

# --- live tree -------------------------------------------------------------
echo "live:"
TC_VER="$(sed -n 's/^[[:space:]]*ga-telemetry-config:[[:space:]]*"\([^"]*\)".*/\1/p' "$ROOT/version.yaml")"
[ -n "$TC_VER" ] || die2 "no ga-telemetry-config pin in version.yaml"
if [ -n "${TIER0_OVERLAY_CONF:-}" ]; then
  cp "$TIER0_OVERLAY_CONF" "$W/fluent-bit-tier0.conf" || die2 "cannot read $TIER0_OVERLAY_CONF"
else
  curl -fsS --retry 3 --max-time 30 -o "$W/fluent-bit-tier0.conf" \
    "https://raw.githubusercontent.com/greenautarky/ga-telemetry-config/v${TC_VER}/src/ga-telemetry-config/etc/fluent-bit/fluent-bit-tier0.conf" \
    || die2 "cannot fetch fluent-bit-tier0.conf at v$TC_VER"
fi
nb=0
for b in $GA_BOARDS; do
  mapfile -t roots < <(ga_overlay_roots "$b")
  [ "${#roots[@]}" -ge 2 ] || die2 "board $b: cannot resolve the rootfs overlays from its defconfig (haos/ submodule checked out?)"
  jd_files "${roots[@]}" >/dev/null || die2 "board $b: no main journald.conf in its overlays (${roots[*]})"
  fb=()
  for r in "${roots[@]}"; do
    [ -d "$r/etc/fluent-bit" ] && mapfile -t -O "${#fb[@]}" fb < <(find "$r/etc/fluent-bit" -name '*.conf' -type f | sort)
  done
  mapfile -t -O "${#fb[@]}" fb < <(find "$ROOT/$GA_LAYER_DIR/package/fluent-bit-config" -name '*.conf' -type f 2>/dev/null | sort)
  fb+=("$W/fluent-bit-tier0.conf")
  nsys="$(cat "${fb[@]}" | grep -ciE '^[[:space:]]*Name[[:space:]]+systemd[[:space:]]*$')"
  [ "$nsys" -ge 3 ] || die2 "board $b: the live scan saw only $nsys systemd inputs - layout changed"
  live="$(check_tree "$(IFS=:; echo "${roots[*]}")" "${fb[@]}" | tr '\n' ' ')"
  nd="$(jd_files "${roots[@]}" | wc -l)"
  if [ -z "$live" ]; then ok "live tree $b clean (${#roots[@]} overlays, $nd journald files, $nsys systemd inputs)"
  else bad "live tree $b fails: $live (effective Storage=$(jd_effective Storage "${roots[@]}") SystemMaxUse=$(jd_effective SystemMaxUse "${roots[@]}"))"; fi
  nb=$((nb + 1))
done
[ "$nb" -ge 2 ] || die2 "only $nb boards checked (GA_BOARDS=$GA_BOARDS)"

# --- behaviour: the real script over a fake, oversized journal -------------
echo "behaviour:"
SC="$OVL/usr/libexec/ga-journal-dump"
[ -x "$SC" ] || die2 "no $SC"
FAKE="$W/journalctl"
cat > "$FAKE" <<'FEOF'
#!/bin/sh
# fake journalctl: ~3 MB per call, system marker at the END (the dump keeps the newest lines)
case "$*" in *--disk-usage*) echo "Archived and active journals take 1.0M in the file system."; exit 0 ;; esac
tag=WARN; fill="filler warning line"
case " $* " in
  *" -k "*) tag=KERN; fill="kernel: mmc0: I/O error filler" ;;
  *" -u "*) tag=BOOT ;;
  *_PID=1*) tag=PID1 ;;
esac
i=0
while [ $i -lt 40000 ]; do echo "Jan 01 00:00:00 host x: $fill $i xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"; i=$((i+1)); done
echo "Jan 01 00:00:00 host x: MARK-$tag error fatal"
FEOF
chmod +x "$FAKE"

mkdir -p "$W/psarch/1700000000"
echo "MARK-PSTORE archived panic record" > "$W/psarch/1700000000/dmesg.txt"
run_dump() { # run_dump <script> <dir> <boot> <reason> <ts>
  GA_JD_DIR="$2" GA_JD_JOURNALCTL="$FAKE" GA_JD_PSTORE="$W/nopstore" GA_JD_PSTORE_ARCHIVE="$W/psarch" GA_JD_BOOT_ID="$3" GA_JD_TS="$5" \
    GA_JD_MIN_FREE_KB=1 sh "$1" "$4" >/dev/null 2>&1
}
D1="$W/d1"
run_dump "$SC" "$D1" aaaaaaaa-0000 shutdown 20260101T000001
f="$(ls "$D1"/dump-*.log.gz 2>/dev/null | head -1)"
[ -n "$f" ] || { bad "no dump written by the live script"; f=/dev/null; }
size="$(zcat "$f" 2>/dev/null | wc -c)"
fake_total=$(( 3 * 4 * 1024 * 1024 ))
if [ "$size" -gt 0 ] && [ "$size" -le 2097152 ]; then ok "dump $size bytes <= 2097152 (input was ~$((fake_total/1048576)) MB)"
else bad "dump size $size outside (0, 2097152]"; fi
for m in MARK-BOOT MARK-KERN MARK-PID1 MARK-WARN MARK-PSTORE; do
  if [ "$(zcat "$f" 2>/dev/null | grep -c "$m")" -ge 1 ]; then ok "priority class present: $m"; else bad "priority class missing: $m"; fi
done
for i in 1 2 3 4 5 6 7 8; do run_dump "$SC" "$D1" "bbbb000$i" shutdown "2026010${i}T000000"; done
run_dump "$SC" "$D1" bbbb0008 shutdown 20260109T000000   # same boot+reason: replaces
cnt="$(ls "$D1"/dump-*.log.gz | wc -l)"
keep="$(sed -n 's/^KEEP=\([0-9]*\)$/\1/p' "$SC" | head -1)"
if [ "$cnt" = "$keep" ]; then ok "rotation: $cnt files after 10 runs (KEEP=$keep)"; else bad "rotation: $cnt files, expected $keep"; fi
same="$(ls "$D1"/dump-*-bbbb0008-shutdown.log.gz | wc -l)"
[ "$same" = 1 ] && ok "same boot+reason replaces its earlier dump" || bad "same boot+reason left $same files"
newest="$(ls -1 "$D1"/dump-*.log.gz | tail -1)"
case "$newest" in *20260109T000000*) ok "newest dump survives rotation" ;; *) bad "newest dump missing after rotation: $newest" ;; esac

# Pipe-inexact `tail -c` (uutils/Rust coreutils, the CI runner's default; Odoo #1597): the
# shim overshoots by 1/4 (measured on uutils: up to ~13 %; the margin makes it deterministic) when reading a pipe, as measured on uutils. Before the fix the
# sections summed past MAX_BYTES and head -c cut off the NEWEST ones (WARN, PSTORE).
# Deterministic here instead of depending on the runner's read chunking.
mkdir -p "$W/shim"
REALTAIL="$(command -v tail)"
cat > "$W/shim/tail" <<SEOF
#!/bin/sh
if [ "\$1" = -c ] && [ "\$#" -eq 2 ]; then
  cat > "$W/shim/.in.\$\$"
  "$REALTAIL" -c \$(( \$2 + \$2 / 4 )) "$W/shim/.in.\$\$"; rm -f "$W/shim/.in.\$\$"
else exec "$REALTAIL" "\$@"; fi
SEOF
chmod +x "$W/shim/tail"
D3="$W/d3"
PATH="$W/shim:$PATH" run_dump "$SC" "$D3" dddddddd-0000 shutdown 20260101T000001
f3="$(ls "$D3"/dump-*.log.gz 2>/dev/null | head -1)"
if [ -n "$f3" ]; then
  s3="$(zcat "$f3" | wc -c)"
  [ "$s3" -le 2097152 ] && ok "pipe-inexact tail: dump $s3 bytes <= bound" || bad "pipe-inexact tail: $s3 bytes"
  for m in MARK-BOOT MARK-KERN MARK-PID1 MARK-WARN MARK-PSTORE; do
    [ "$(zcat "$f3" | grep -c "$m")" -ge 1 ] && ok "pipe-inexact tail: $m present" || bad "pipe-inexact tail: $m missing (newest sections cut off)"
  done
else bad "pipe-inexact tail: no dump written"; fi

# RED: remove the per-section caps and the global guard -> the bound must break
MUT="$W/ga-journal-dump.mutant"
sed -e 's/tail -c "\$2"/cat/' -e 's/head -c "\$MAX_BYTES"/cat/' "$SC" > "$MUT"
cmp -s "$SC" "$MUT" && die2 "mutant is identical to the live script - the sed no longer matches the caps"
D2="$W/d2"
run_dump "$MUT" "$D2" cccccccc-0000 shutdown 20260101T000001
msize="$(zcat "$D2"/dump-*.log.gz 2>/dev/null | wc -c)"
if [ "$msize" -gt 2097152 ]; then ok "RED mutant (caps removed) breaches the bound: $msize bytes"
else bad "RED mutant did not breach the bound ($msize bytes) - the size check cannot fail"; fi

# --- behaviour: ga-journal-persist-check (the loud fallback) -------------------
echo "persist-check:"
PC="$OVL/usr/libexec/ga-journal-persist-check"
[ -x "$PC" ] || die2 "no $PC"
PW="$W/pc"; mkdir -p "$PW/data/j" "$PW/proc/42/fd" "$PW/proc/43/fd"
ln -s "$PW/data/j/abc/system.journal" "$PW/proc/42/fd/3"
pc_run() { # pc_run <script> <pid> <min_free_kb>
  GA_JP_DATA="$PW/data" GA_JP_JOURNAL="$PW/data/j" GA_JP_PROC="$PW/proc" GA_JP_PIDS="$2" GA_JP_MIN_FREE_KB="$3" sh "$1" 2>&1
}
out="$(pc_run "$PC" 42 1)"
case "$out" in "<6>"*) ok "journal open on the data partition: info line, no warning" ;; *) bad "healthy case did not report ok: $out" ;; esac
out="$(pc_run "$PC" 43 1)"
case "$out" in "<4>WARNING: JOURNAL NOT PERSISTENT"*) ok "journald running from RAM: warning-level line" ;; *) bad "RAM fallback not loud: $out" ;; esac
out="$(pc_run "$PC" 42 999999999999)"
case "$out" in "<4>WARNING: JOURNAL NOT PERSISTENT"*) ok "data partition below KeepFree: warning-level line" ;; *) bad "low free space not loud: $out" ;; esac
pc_run "$PC" 43 1 >/dev/null; [ $? -eq 0 ] && ok "check never fails the boot (exit 0 on fallback)" || bad "check exited non-zero on fallback"
# RED: a mutant that logs the fallback at info level must be caught
sed 's/echo "<4>WARNING/echo "<6>WARNING/' "$PC" > "$W/pc.mutant"
cmp -s "$PC" "$W/pc.mutant" && die2 "persist-check mutant identical - the sed no longer matches"
out="$(pc_run "$W/pc.mutant" 43 1)"
case "$out" in "<4>"*) bad "RED mutant (info-level fallback) still looks loud" ;; *) ok "RED mutant (fallback at info level) is not loud: caught" ;; esac

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ] && { echo "PASS: journal is persistent + capped + loud fallback, failure trail wired to shutdown / rauc install / boot check and bounded"; exit 0; }
exit 1
