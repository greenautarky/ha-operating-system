#!/bin/bash
# telegraf_share_stage/selftest.sh - telegraf reads the add-on metric drop files from a root-only
# staging copy, never from the shared folder, and the unit has a memory ceiling.
#   (a) static, on the LIVE files: telegraf.conf's file input points at /run/ga-telegraf-share, no
#       active path into the shared folder; telegraf.service stages in an ExecStartPre and sets
#       MemoryMax; the timer is installed and enabled by telegraf.mk
#   (b) the REAL ga-telegraf-share-stage is driven (dash, and busybox ash when present) on fixtures:
#       must-flag : symlink to a root-only file, symlinked source dir, FIFO, oversize file, a directory
#                   named *.influx, a hostile file name, more files than the cap
#       must-pass : a normal .influx file arrives (mode 600, in a 700 dir); removal of the source removes the copy
# GA_TGSTAGE_REPO points it at another tree (red proof). A missing script or too few checks = FAIL.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="${GA_TGSTAGE_REPO:-$(cd "$HERE/../../.." && pwd)}"
PK="$ROOT/buildroot-external/package/telegraf"
STAGE="$PK/ga-telegraf-share-stage"
W="$(mktemp -d "${TMPDIR:-/tmp}/tgstage-XXXXXX")"; trap 'rm -rf "$W"' EXIT
ran=0; bad=0
ok() { ran=$((ran+1)); echo "  ok    $1"; }
no() { ran=$((ran+1)); bad=$((bad+1)); echo "  FAIL  $1"; }
chk() { if eval "$2"; then ok "$1"; else no "$1"; fi; }

echo "== (a) static, live files"
files=$(grep -E '^[[:space:]]*files[[:space:]]*=' "$PK/telegraf.conf" 2>/dev/null)
chk "telegraf.conf has exactly one active files = (found: $(printf '%s\n' "$files" | grep -c .))" '[ "$(printf "%s\n" "$files" | grep -c .)" = 1 ]'
chk "file input reads the root-only staging dir" 'printf "%s\n" "$files" | grep -q "\"/run/ga-telegraf-share/\*\.influx\""'
chk "no active line of telegraf.conf or telegraf-debug.conf reads the shared folder" \
  '! grep -hE "^[[:space:]]*[^#[:space:]].*share/telegraf" "$PK/telegraf.conf" "$PK/telegraf-debug.conf"'
chk "telegraf.service stages before start (ExecStartPre)" 'grep -qx "ExecStartPre=/usr/libexec/ga-telegraf-share-stage" "$PK/telegraf.service"'
chk "telegraf.service has a MemoryMax" 'grep -qE "^MemoryMax=[0-9]+[MG]$" "$PK/telegraf.service"'
chk "timer unit and service exist" '[ -f "$PK/ga-telegraf-stage.timer" ] && grep -qx "ExecStart=/usr/libexec/ga-telegraf-share-stage" "$PK/ga-telegraf-stage.service"'
chk "telegraf.mk installs script, units and enables the timer" \
  'grep -q "ga-telegraf-share-stage" "$PK/telegraf.mk" && grep -q "ga-telegraf-stage.timer" "$PK/telegraf.mk" && grep -q "timers.target.wants/ga-telegraf-stage.timer" "$PK/telegraf.mk"'

echo "== (b) the real stager"
[ -f "$STAGE" ] || { no "ga-telegraf-share-stage not found in $PK"; echo "$ran checks, $bad failed"; exit 1; }
SHELLS="dash"; command -v busybox >/dev/null 2>&1 && SHELLS="$SHELLS busybox"
command -v dash >/dev/null 2>&1 || SHELLS="${SHELLS#dash }"
echo "secret-root-only" > "$W/root-only.txt"
for sh in $SHELLS; do
  case "$sh" in busybox) run=(busybox ash) ;; *) run=("$sh") ;; esac
  S="$W/$sh/src"; D="$W/$sh/dst"; rm -rf "$W/$sh"; mkdir -p "$S"
  stage() { GA_TG_SRC="$S" GA_TG_DST="$D" GA_TG_MAX_FILES="${MF:-16}" timeout 10 "${run[@]}" "$STAGE" > "$W/out" 2> "$W/err"; RC=$?; }
  echo "-- $sh: must-pass"
  printf 'network_signal,uplink=wifi active_signal_dbm=-60i\n' > "$S/ga-network.influx"; printf 'heating v=1i\n' > "$S/ga-heating.influx"
  stage
  chk "$sh: exits 0" '[ "$RC" = 0 ]'
  chk "$sh: normal .influx files arrive with their content" 'grep -q active_signal_dbm "$D/ga-network.influx" && grep -q "^heating" "$D/ga-heating.influx"'
  chk "$sh: staging dir 700, file 600" '[ "$(stat -c %a "$D")" = 700 ] && [ "$(stat -c %a "$D/ga-network.influx")" = 600 ]'
  echo "-- $sh: must-flag"
  ln -s "$W/root-only.txt" "$S/evil-link.influx"; mkfifo "$S/evil-fifo.influx"
  head -c 70000 /dev/zero | tr '\0' x > "$S/evil-big.influx"; mkdir "$S/evil-dir.influx"
  printf 'x\n' > "$S/we ird.influx"; ln -s "$S/ga-heating.influx" "$S/evil-self.influx"
  stage
  chk "$sh: with hostile entries present it still exits 0 and does not hang" '[ "$RC" = 0 ]'
  chk "$sh: symlink to a root-only file is not copied" '[ ! -e "$D/evil-link.influx" ] && ! grep -rq secret-root-only "$D"'
  chk "$sh: FIFO is not copied" '[ ! -e "$D/evil-fifo.influx" ]'
  chk "$sh: oversize file is not copied" '[ ! -e "$D/evil-big.influx" ]'
  chk "$sh: directory and odd name are not copied" '[ ! -e "$D/evil-dir.influx" ] && [ ! -e "$D/we ird.influx" ]'
  chk "$sh: symlink to a regular file in the same dir is not copied" '[ ! -e "$D/evil-self.influx" ]'
  chk "$sh: good files survive next to the hostile ones" 'grep -q active_signal_dbm "$D/ga-network.influx"'
  chk "$sh: refusals are loud (warning priority)" 'grep -c "^<4>.*refused" "$W/err" | grep -qE "^[5-9]|^[1-9][0-9]"'
  rm -rf "$S/ga-heating.influx" "$S"/evil-* "$S/we ird.influx"
  stage
  chk "$sh: a removed source removes its staged copy" '[ ! -e "$D/ga-heating.influx" ] && [ -e "$D/ga-network.influx" ]'
  rm -f "$D/ga-network.influx"; mkdir -p "$W/$sh/real"; cp "$S/ga-network.influx" "$W/$sh/real/"; rm -rf "$S"; ln -s "$W/$sh/real" "$S"
  stage
  chk "$sh: source dir that is itself a symlink: nothing staged" '[ -z "$(ls "$D" 2>/dev/null)" ]'
  rm -f "$S"; mkdir -p "$S"; for i in 1 2 3 4; do echo "m v=${i}i" > "$S/f$i.influx"; done
  MF=2 stage
  chk "$sh: file-count cap: at most 2 staged" '[ "$(ls "$D" | grep -c influx)" = 2 ]'
  rm -rf "$D"; ln -s "$W/root-only.txt" "$D"; MF=16 stage
  chk "$sh: a symlink planted as the staging dir is replaced by a real 700 dir" '[ -d "$D" ] && [ ! -L "$D" ] && [ "$(stat -c %a "$D")" = 700 ] && [ "$(cat "$W/root-only.txt")" = secret-root-only ]'
done
[ "$ran" -ge 30 ] || { echo "FAIL: only $ran checks ran"; exit 1; }
echo "$ran checks, $bad failed"; exit $((bad > 0))
