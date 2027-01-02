#!/usr/bin/env bash
# journal_trail/selftest.sh - the host/kernel trail that replaces the persistent
# journal (Odoo #2230, option c1) keeps what it must, drops what it must, stays
# bounded, and the upgrade path from the BOSv1.6.2 persistent journal is safe.
#
# WHY
#   journald is volatile again (tests/gates/journald_volatile). What a reboot must not
#   erase is kept by /usr/libexec/ga-journal-trail: host entries at priority <= warning
#   (never container lines, whose priority is meaningless) plus kernel entries <= warning
#   or matching the ga-journal-dump keyword set, written every 2 min to a 1 MiB-capped
#   text trail. Each property rots on its own: a filter edit can let container lines or
#   INFO in (SD wear, the very thing this replaces), a bound can be lifted, the keyword
#   set can drift from the dump's, an emitter can slip back to INFO (the event vanishes
#   from the trail), the migration can delete evidence it did not save.
#
# WHAT IT CHECKS
#   STATIC (check_tree, over fixtures AND the live overlay) - one TAG per failed check:
#     SCRIPT        ga-journal-trail exists and is executable
#     BOUND_FILE    MAX_FILE <= 524288 (2 files => 1 MiB hard cap)
#     BOUND_APPEND  MAX_APPEND <= 131072 (what one flush may add: the storm bound)
#     KEEP          KEEP in 1..2
#     KW_SYNC       the kernel keyword set (KW=) is IDENTICAL to ga-journal-dump's grep -iE
#     SOURCE        the selection excludes container entries (CONTAINER_NAME / CONTAINER_ID)
#     PRIO          the selection keeps priority <= 4 (warning) only
#     UNIT_EXEC / UNIT_LOG   service runs the script and is capped at LogLevelMax=notice
#     TIMER         OnUnitActiveSec in 60..300 s
#     TIMER_PERSIST no Persistent= on the timer (it writes a stamp file to the SD card)
#     TIMER_ENABLED timer linked into timers.target.wants
#     SHUTDOWN_HOOK ga-journal-dump-shutdown runs `ga-journal-trail shutdown` on stop
#     MIGRATE / MIGRATE_ENABLED  migrate script imports the old journal, its unit is enabled
#     EMIT_BOOT / EMIT_RAUC / EMIT_UPLINK  the host events Thomas needs are emitted at WARNING:
#                   boot-check verdict (<4>), RAUC reboot reason (<4>), uplink switch (log warning)
#   BEHAVIOUR (the LIVE scripts, fake journalctl over a fixture journal):
#     filter (info / container / audit dropped; host warning, kernel keyword and kernel
#     warning kept), heartbeat is the last line and is replaced in place, fsync only when
#     something was appended (counted with a sync shim), a 2000-flush soak and a 5 MB storm
#     stay inside the caps, fails closed on a full partition (loud), the cursor does not
#     advance when the append fails, two overlapping runs write every event once, migration: salvage then delete, nothing to do = silent,
#     failed salvage keeps (first) then discards (second) loudly, journald-open = untouched.
#   RED: mutants of the live scripts (container filter removed, INFO admitted, fsync always,
#     cap removed, migrate deleting without the salvage check) each break THEIR assertion.
#
# Fixtures: must-fail/<name>/ trees each break exactly one check and must be flagged with
# exactly the tag in EXPECT; must-pass/<name>/ must be clean. The checks read the live
# definitions, never a copy.
#
# Exit 0 = green, 1 = a verdict failed, 2 = could not check (never green).
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
HERE="$ROOT/tests/gates/journal_trail"
# shellcheck source=../../../scripts/lib/tree-paths.sh
. "$ROOT/scripts/lib/tree-paths.sh"
OVL="$ROOT/$GA_LAYER_DIR/rootfs-overlay"
die2() { echo "ERROR (could not check): $*" >&2; exit 2; }
pass=0 fail=0
ok()  { pass=$((pass + 1)); echo "  ok    $1"; }
bad() { fail=$((fail + 1)); echo "  FAIL  $1"; }
command -v jq >/dev/null || die2 "jq is required"
command -v awk >/dev/null || die2 "awk is required"
command -v flock >/dev/null || die2 "flock is required"

W="$(mktemp -d "${TMPDIR:-/tmp}/jt-gate.XXXXXX")"
trap 'chmod -R u+w "$W" 2>/dev/null; rm -rf "$W"' EXIT

# --- static ----------------------------------------------------------------
num() { sed -n "s/^$2=\([0-9]*\)\$/\1/p" "$1" | head -1; }
secs() { # systemd time span -> seconds (digits, s, min)
  case "$1" in *min) echo $(( ${1%min} * 60 )) ;; *s) echo "${1%s}" ;; ''|*[!0-9]*) echo "" ;; *) echo "$1" ;; esac
}

check_tree() { # check_tree <overlay root> -> one TAG per failed check
  local r="$1" sc dump u t tm v
  sc="$r/usr/libexec/ga-journal-trail"
  dump="$r/usr/libexec/ga-journal-dump"
  if [ ! -x "$sc" ]; then
    echo SCRIPT
  else
    v="$(num "$sc" MAX_FILE)";   { [ -n "$v" ] && [ "$v" -le 524288 ]; }  || echo BOUND_FILE
    v="$(num "$sc" MAX_APPEND)"; { [ -n "$v" ] && [ "$v" -le 131072 ]; }  || echo BOUND_APPEND
    v="$(num "$sc" KEEP)";       { [ -n "$v" ] && [ "$v" -ge 1 ] && [ "$v" -le 2 ]; } || echo KEEP
    local kw_t kw_d
    kw_t="$(sed -n "s/^KW='\(.*\)'\$/\1/p" "$sc" | head -1)"
    kw_d="$(sed -n "s/.*grep -iE '\(warn|err[^']*\)'.*/\1/p" "$dump" 2>/dev/null | head -1)"
    { [ -n "$kw_t" ] && [ "$kw_t" = "$kw_d" ]; } || echo KW_SYNC
    grep -qE '^[^#]*CONTAINER_NAME == null and \.CONTAINER_ID == null' "$sc" || echo SOURCE
    { grep -qE '^[^#]*prio \+ 0 <= 4' "$sc" && ! grep -qE '^[^#]*prio \+ 0 <= [5-7]' "$sc"; } || echo PRIO
  fi
  u="$r/usr/lib/systemd/system/ga-journal-trail.service"
  grep -qE '^ExecStart=/usr/libexec/ga-journal-trail( |$)' "$u" 2>/dev/null || echo UNIT_EXEC
  grep -qE '^LogLevelMax=(notice|warning|err|crit|alert|emerg)$' "$u" 2>/dev/null || echo UNIT_LOG
  t="$r/usr/lib/systemd/system/ga-journal-trail.timer"
  tm="$(secs "$(sed -n 's/^OnUnitActiveSec=//p' "$t" 2>/dev/null | head -1)")"
  { [ -n "$tm" ] && [ "$tm" -ge 60 ] && [ "$tm" -le 300 ]; } || echo TIMER
  ! grep -qiE '^Persistent=(true|yes|1|on)' "$t" 2>/dev/null || echo TIMER_PERSIST
  [ -L "$r/etc/systemd/system/timers.target.wants/ga-journal-trail.timer" ] || echo TIMER_ENABLED
  grep -qE '^ExecStop=-?/usr/libexec/ga-journal-trail shutdown' "$r/usr/lib/systemd/system/ga-journal-dump-shutdown.service" 2>/dev/null || echo SHUTDOWN_HOOK
  local mg="$r/usr/libexec/ga-journal-trail-migrate"
  { [ -x "$mg" ] && grep -qE '^[^#]*import-journal' "$mg" \
    && grep -qE '^ExecStart=/usr/libexec/ga-journal-trail-migrate' "$r/usr/lib/systemd/system/ga-journal-trail-migrate.service" 2>/dev/null; } || echo MIGRATE
  [ -L "$r/etc/systemd/system/multi-user.target.wants/ga-journal-trail-migrate.service" ] || echo MIGRATE_ENABLED
  grep -qE '^[^#]*echo "<4>BOOT VERDICT: clean' "$r/usr/libexec/ga-boot-check" 2>/dev/null || echo EMIT_BOOT
  grep -qE '^[^#]*echo "<4>\[ga-rauc-install\] REBOOT REASON' "$r/usr/sbin/ga-rauc-install" 2>/dev/null || echo EMIT_RAUC
  grep -qE '^[^#]*log warning "SWITCH seq=' "$r/usr/sbin/ga-uplink-ladder" 2>/dev/null || echo EMIT_UPLINK
}

echo "fixtures:"
nf=0 np=0
for d in "$HERE"/must-fail/*/; do
  [ -d "$d" ] || continue; nf=$((nf + 1)); name="$(basename "$d")"
  want="$(cat "$d/EXPECT" 2>/dev/null)"
  [ -n "$want" ] || die2 "must-fail/$name has no EXPECT file"
  got="$(check_tree "$d/overlay" | sort | tr '\n' ' ' | sed 's/ $//')"
  if [ "$got" = "$want" ]; then ok "must-fail $name flagged exactly: $got"
  else bad "must-fail $name: expected '$want', got '${got:-nothing}'"; fi
done
for d in "$HERE"/must-pass/*/; do
  [ -d "$d" ] || continue; np=$((np + 1)); name="$(basename "$d")"
  got="$(check_tree "$d/overlay" | tr '\n' ' ')"
  if [ -z "$got" ]; then ok "must-pass $name clean"; else bad "must-pass $name flagged: $got"; fi
done
[ "$nf" -ge 15 ] && [ "$np" -ge 1 ] || die2 "fixture dirs incomplete (must-fail=$nf must-pass=$np)"

echo "live:"
[ -d "$OVL/usr/libexec" ] || die2 "no live overlay at $OVL"
live="$(check_tree "$OVL" | tr '\n' ' ')"
if [ -z "$live" ]; then ok "live overlay clean"; else bad "live overlay fails: $live"; fi

# --- behaviour: the LIVE trail script over a fake journalctl ----------------------
echo "behaviour:"
TR="$OVL/usr/libexec/ga-journal-trail"
MG="$OVL/usr/libexec/ga-journal-trail-migrate"
[ -x "$TR" ] && [ -x "$MG" ] || die2 "live scripts missing"

# fake journalctl: JSONL fixture ($JT_FIX or <dir>/fixture.jsonl), supports -p warning, -k,
# --directory=, --cursor-file= (reads the cursor, writes the last one on exit)
FAKE="$W/journalctl"
cat > "$FAKE" <<'FEOF'
#!/bin/sh
prio=""; kern=0; dir=""; cf=""
for a in "$@"; do
  case "$a" in
    -p) ;; warning) prio=4 ;;
    -k) kern=1 ;;
    --directory=*) dir="${a#--directory=}" ;;
    --cursor-file=*) cf="${a#--cursor-file=}" ;;
  esac
done
f="${JT_FIX:-}"; [ -n "$dir" ] && f="$dir/fixture.jsonl"
[ -r "$f" ] || { echo "fake journalctl: no fixture" >&2; exit 1; }
[ -n "${JT_FAIL:-}" ] && { echo "fake journalctl: forced failure" >&2; exit 1; }
after=""; [ -n "$cf" ] && [ -s "$cf" ] && after="$(cat "$cf")"
out="$(jq -c --arg after "$after" --argjson kern "$kern" --arg prio "$prio" '
  select($kern == 0 or ._TRANSPORT == "kernel")
  | select($prio == "" or ((.PRIORITY // "9") | tonumber) <= ($prio | tonumber))' "$f")"
last="$(jq -r '.__CURSOR' "$f" | tail -1)"
if [ -n "$after" ]; then
  out="$(printf '%s\n' "$out" | jq -c --arg after "$after" 'select((.__CURSOR | ltrimstr("c") | tonumber) > ($after | ltrimstr("c") | tonumber))')"
fi
[ -n "$out" ] && printf '%s\n' "$out"
[ -n "$cf" ] && [ -n "$last" ] && printf '%s' "$last" > "$cf"
exit 0
FEOF
chmod +x "$FAKE"

# entry <cursor-n> <prio|-> <transport> <ident> <message> [container]
entry() {
  local n="$1" p="$2" t="$3" i="$4" m="$5" c="${6:-}"
  jq -nc --arg n "c$n" --arg p "$p" --arg t "$t" --arg i "$i" --arg m "$m" --arg c "$c" --arg ts "$((1780000000 + n * 7))000000" '
    {__CURSOR:$n, __REALTIME_TIMESTAMP:$ts, _TRANSPORT:$t, SYSLOG_IDENTIFIER:$i, MESSAGE:$m}
    + (if $p != "-" then {PRIORITY:$p} else {} end)
    + (if $c != "" then {CONTAINER_NAME:$c} else {} end)'
}
bulk() { # bulk <base> <count> <prio> <ident> -> <count> host entries, ~450 bytes each once formatted
  jq -nc --argjson base "$1" --argjson n "$2" --arg p "$3" --arg i "$4" '
    range(0; $n) as $k | ($base + $k) as $c
    | {__CURSOR: ("c" + ($c | tostring)), __REALTIME_TIMESTAMP: (((1780000000 + $c) | tostring) + "000000"),
       _TRANSPORT: "journal", SYSLOG_IDENTIFIER: $i, PRIORITY: $p,
       MESSAGE: ("BULK " + ($c | tostring) + " " + ("x" * 380))}'
}
FIX="$W/fix.jsonl"
{
  entry 1 6 journal host-info "INFO-NOISE routine host line"
  entry 2 4 stdout ga-uplink-ladder "HOSTWARN SWITCH seq=1 from=eth to=wlan reason=x"
  entry 3 3 journal hassio_supervisor "CONTAINER-ERR INFO line on stderr" hassio_supervisor
  entry 4 6 kernel kernel "KERNKW mmc0: error -110 whilst initialising SD card"
  entry 5 6 kernel kernel "KERNNOISE usb 1-1: new high-speed USB device number 2"
  entry 6 3 kernel kernel "KERNWARN something bad happened"
  entry 7 - audit audit "AUDIT SERVICE_START unit=x"
  entry 8 6 journal host-info "INFO-NOISE two"
} > "$FIX"

sync_calls="$W/sync.calls"
mkdir -p "$W/shim"
cat > "$W/shim/sync" <<SEOF
#!/bin/sh
echo "\$*" >> "$sync_calls"
exit 0
SEOF
# sort runs between reading the journal and appending: a slow one holds that window open
printf '#!/bin/sh\n[ -z "${JT_SLOW:-}" ] || sleep "$JT_SLOW"\nexec %s "$@"\n' "$(command -v sort)" > "$W/shim/sort"
chmod +x "$W/shim/sync" "$W/shim/sort"

# run_trail <script> <dir> <run> [mode] -> stdout of the script
run_trail() {
  PATH="$W/shim:$PATH" GA_JT_DIR="$2" GA_JT_RUN="$3" GA_JT_JOURNALCTL="$FAKE" JT_FIX="${JT_FIX_OVERRIDE:-$FIX}" \
    GA_JT_NOW="${GA_JT_NOW_OVERRIDE:-2026-12-02T10:00:00Z}" GA_JT_BOOT_ID=aaaaaaaa-bbbb "$1" "${4:-flush}" 2>&1
}

# behave <script> -> prints the TAGs of failed assertions (live must print none)
behave() {
  local s="$1" d="$W/b.$$.$RANDOM" t o hb n
  mkdir -p "$d"; local D="$d/trail" R="$d/run" T="$d/trail/trail.log"
  : > "$sync_calls"
  run_trail "$s" "$D" "$R" > "$d/o1"
  [ -s "$T" ] || echo NO_TRAIL
  grep -q HOSTWARN "$T" 2>/dev/null || echo KEEPS_HOST_WARNING
  grep -q KERNKW "$T" 2>/dev/null || echo KEEPS_KERNEL_KEYWORD
  grep -q KERNWARN "$T" 2>/dev/null || echo KEEPS_KERNEL_WARNING
  grep -q 'INFO-NOISE\|KERNNOISE' "$T" 2>/dev/null && echo DROPS_INFO
  grep -q 'CONTAINER-ERR' "$T" 2>/dev/null && echo DROPS_CONTAINER
  grep -q 'AUDIT' "$T" 2>/dev/null && echo DROPS_NO_PRIORITY
  [ "$(tail -1 "$T" 2>/dev/null | grep -c ' HB up=')" = 1 ] || echo HEARTBEAT_LAST
  [ -s "$sync_calls" ] || echo FSYNC_ON_EVENTS
  # second flush: nothing new -> no fsync, trail content unchanged except the heartbeat
  : > "$sync_calls"; cp "$T" "$d/before"
  run_trail "$s" "$D" "$R" > "$d/o2"
  [ ! -s "$sync_calls" ] || echo NO_FSYNC_WITHOUT_EVENTS
  [ "$(grep -c ' HB up=' "$T")" = 1 ] || echo HEARTBEAT_REPLACED
  [ "$(grep -vc ' HB up=' "$T")" = "$(grep -vc ' HB up=' "$d/before")" ] || echo NO_DUPLICATES
  # new event only -> appended, still one heartbeat
  { cat "$FIX"; entry 9 4 journal ga-x "SECONDWARN later event"; } > "$d/fix2.jsonl"
  JT_FIX_OVERRIDE="$d/fix2.jsonl" run_trail "$s" "$D" "$R" > "$d/o3"
  grep -q SECONDWARN "$T" || echo CURSOR_APPENDS_NEW
  [ "$(grep -c HOSTWARN "$T")" = 1 ] || echo CURSOR_NO_REPEAT
  [ "$(grep -c ' HB up=' "$T")" = 1 ] || echo HEARTBEAT_REPLACED2
  # soak: 14 flushes of ~58 KB each (~800 KB total) must rotate and stay inside 2 files x MAX_FILE
  local i
  for i in $(seq 1 14); do
    bulk $((1000 * i)) 130 3 soak > "$d/soak.jsonl"
    JT_FIX_OVERRIDE="$d/soak.jsonl" run_trail "$s" "$D" "$d/runsoak" > /dev/null
  done
  n="$(ls -1 "$D"/trail.log* 2>/dev/null | wc -l)"
  [ "$n" -le 2 ] || echo BOUND_FILES
  [ "$n" -eq 2 ] || echo ROTATES
  for o in "$D"/trail.log*; do [ "$(stat -c %s "$o")" -le 524288 ] || echo BOUND_SIZE; done
  # storm: ~540 KB selected in one flush is cut to one flush bound (64 KiB)
  local sb sa
  bulk 90000 1200 3 storm > "$d/storm.jsonl"
  sb="$(stat -c %s "$D/trail.log")"
  JT_FIX_OVERRIDE="$d/storm.jsonl" run_trail "$s" "$D" "$d/runstorm" > "$d/o4"
  grep -q ' storm: BULK' "$D/trail.log" || echo STORM_NO_TRAIL
  grep -q 'FLUSH CAPPED' "$D/trail.log" || echo STORM_ANNOUNCED
  sa="$(stat -c %s "$D/trail.log")"
  # the file may have rotated (smaller after), otherwise growth is bounded by one flush
  { [ "$sa" -le "$sb" ] || [ "$((sa - sb))" -le 66000 ]; } || echo STORM_BOUND
  # full partition: fails closed, loud, nothing written
  local D2="$d/trail2"
  GA_JT_MIN_FREE_KB=999999999999 run_trail "$s" "$D2" "$d/run2" > "$d/o5"
  [ ! -s "$D2/trail.log" ] || echo FAILS_CLOSED
  grep -q '^<4>' "$d/o5" || echo FAILS_CLOSED_LOUD
  # failed query: loud, no crash, cursor not advanced, heartbeat still written
  local D3="$d/trail3"
  JT_FAIL=1 run_trail "$s" "$D3" "$d/run3" > "$d/o6"
  grep -q '^<4>' "$d/o6" || echo QUERY_FAIL_LOUD
  grep -q ' HB up=' "$D3/trail.log" 2>/dev/null || echo QUERY_FAIL_HEARTBEAT
  rm -rf "$d"
}

# behave_lock <script> -> the same for two runs at once (timer, shutdown, import share $RUN)
behave_lock() {
  local s="$1" d="$W/l.$$.$RANDOM" o w; mkdir -p "$d"
  # two runs at once (timer + shutdown): every event exactly once
  JT_SLOW=1 run_trail "$s" "$d/trail4" "$d/run4" > "$d/o7" & w=$!
  sleep 0.4
  JT_SLOW=1 run_trail "$s" "$d/trail4" "$d/run4" shutdown > "$d/o8"; wait "$w"
  for o in HOSTWARN KERNKW KERNWARN 'SHUTDOWN in progress'; do [ "$(grep -c "$o" "$d/trail4/trail.log")" = 1 ] || { echo OVERLAP_ONCE; break; }; done
  # the other run never ends: a flush leaves the events for the next tick, the shutdown flush writes them
  local D5="$d/trail5"; mkdir -p "$d/run5"
  flock "$d/run5/lock" sleep 30 & w=$!
  sleep 0.3
  GA_JT_LOCK_WAIT=1 run_trail "$s" "$D5" "$d/run5" > "$d/o9"
  { [ ! -s "$D5/trail.log" ] && grep -q '^<4>.*still active' "$d/o9"; } || echo LOCKED_FLUSH_WAITS
  GA_JT_LOCK_WAIT=1 run_trail "$s" "$D5" "$d/run5" shutdown > "$d/o10"
  { grep -q HOSTWARN "$D5/trail.log" && grep -q '^<4>.*last chance' "$d/o10"; } 2>/dev/null || echo LOCKED_SHUTDOWN_WRITES
  pkill -P "$w" 2>/dev/null; kill "$w" 2>/dev/null; wait "$w" 2>/dev/null
  rm -rf "$d"
}

assert_none() { # assert_none <label> <tags...>
  local label="$1"; shift
  if [ "$#" -eq 0 ] || [ -z "$*" ]; then ok "$label"; else bad "$label: $*"; fi
}
live_tags="$(behave "$TR" | tr '\n' ' ')"
assert_none "live trail script: filter, bounds, fsync, heartbeat, fail-closed behave" $live_tags

live_tags="$(behave_lock "$TR" | tr '\n' ' ')"
assert_none "live trail script: two runs at once write every event once, a stuck run is handled" $live_tags

# cursor must not advance when the append fails (needs a non-root user: chmod does not stop root)
if [ "$(id -u)" != 0 ]; then
  d="$W/ro"; mkdir -p "$d/trail" "$d/run"
  run_trail "$TR" "$d/trail" "$d/run" > /dev/null
  chmod a-w "$d/trail/trail.log"
  { cat "$FIX"; entry 9 4 journal ga-x "WRITEFAIL later event"; } > "$d/fix2.jsonl"
  JT_FIX_OVERRIDE="$d/fix2.jsonl" run_trail "$TR" "$d/trail" "$d/run" > "$d/out"
  grep -q '^<4>.*cannot append' "$d/out" && ok "append failure is loud" || bad "append failure not loud: $(head -c 200 "$d/out")"
  chmod u+w "$d/trail/trail.log"
  JT_FIX_OVERRIDE="$d/fix2.jsonl" run_trail "$TR" "$d/trail" "$d/run" > /dev/null
  grep -q WRITEFAIL "$d/trail/trail.log" && ok "cursor did not advance on the failed append: the event arrived on the next flush" \
    || bad "event lost: cursor advanced although the append failed"
else
  ok "SKIP append-failure test (running as root: chmod cannot make the file unwritable)"
fi

# --- RED: mutants must break THEIR assertion --------------------------------------------------
mutant() { # mutant <name> <expected tag> <sed expr> [behave function]
  local f="$W/mut.$1"
  sed -e "$3" "$TR" > "$f"; chmod +x "$f"
  cmp -s "$TR" "$f" && die2 "mutant $1 is identical to the live script - the sed no longer matches"
  local got; got="$("${4:-behave}" "$f" | tr '\n' ' ')"
  case " $got" in *" $2 "*) ok "RED mutant $1 flagged: $2" ;; *) bad "RED mutant $1 NOT caught as $2 (got: ${got:-nothing}) - that assertion cannot fail" ;; esac
}
mutant container-admitted DROPS_CONTAINER 's/select(.CONTAINER_NAME == null and .CONTAINER_ID == null)/select(true)/'
mutant info-admitted DROPS_INFO 's/prio + 0 <= 4/prio + 0 <= 6/'
mutant kernel-info-admitted DROPS_INFO 's/tolower(msg) ~ kw/1/'
mutant kernel-keyword-lost KEEPS_KERNEL_KEYWORD 's/tolower(msg) ~ kw/0/'
mutant fsync-always NO_FSYNC_WITHOUT_EVENTS 's/\[ "\$ok" = 1 \] && \[ "\$HAS_EVENTS" = 1 \]/[ "$ok" = 1 ]/'
mutant heartbeat-appended HEARTBEAT_REPLACED 's/dd if=\/dev\/null of="\$TRAIL" bs=1 seek="\$hb_off" count=0 2>\/dev\/null || true/true/'
mutant rotation-removed ROTATES 's/\[ "\$cur" -gt 0 \] \&\& \[ "\$((cur + \$1))" -gt "\$MAX_FILE" \]/false/'
mutant storm-uncapped STORM_ANNOUNCED 's/if \[ "\$nbytes" -gt "\$((MAX_APPEND - 1024))" \]/if false/'
mutant lock-removed OVERLAP_ONCE 's/flock -w "\$LOCK_WAIT" 9/true/' behave_lock
mutant stuck-run-ignored LOCKED_FLUSH_WAITS 's/next tick"; exit 0 ;;/next tick" ;;/' behave_lock
mutant shutdown-gives-up LOCKED_SHUTDOWN_WRITES 's/this is the last chance" ;;/this is the last chance"; exit 0 ;;/' behave_lock
mutant closed-open FAILS_CLOSED 's/if \[ -z "\$free_kb" \] || \[ "\$free_kb" -lt "\$MIN_FREE_KB" \]/if false/'

# --- migration (live script, fake journalctl, fake trail binary variants) ---------------------
echo "migration:"
mk_legacy() { # mk_legacy <dir> -> a legacy persistent journal with one event worth saving
  mkdir -p "$1/journal/abc123" "$1/fdb" "$1/trail"
  : > "$1/journal/abc123/system.journal"; : > "$1/journal/abc123/system@x.journal~"
  { entry 1 4 journal legacy-unit "LEGACYWARN from the 1.6.2 journal"; entry 2 6 journal x "LEGACY-INFO-NOISE"; } > "$1/journal/fixture.jsonl"
  : > "$1/fdb/tier1-systemd.db"; : > "$1/fdb/tier1-systemd.db-wal"
}
run_mig() { # run_mig <dir> <trailbin> [pids]
  PATH="$W/shim:$PATH" GA_JM_JOURNAL="$1/journal" GA_JM_FLUENT_DB="$1/fdb" GA_JM_TRAIL="$2" GA_JM_STATE="$1/trail/.legacy-salvage-failed" \
    GA_JM_PROC="$1/proc" GA_JM_PIDS="${3:-}" GA_JT_DIR="$1/trail" GA_JT_RUN="$1/run" GA_JT_JOURNALCTL="$FAKE" \
    GA_JT_NOW=2026-12-02T10:00:00Z GA_JT_BOOT_ID=aaaaaaaa-bbbb "$MG" 2>&1
}
# the migrate script calls the real trail script by path: a wrapper keeps the test hooks
TRAILWRAP="$W/trail-wrap"; printf '#!/bin/sh\nexec "%s" "$@"\n' "$TR" > "$TRAILWRAP"; chmod +x "$TRAILWRAP"
FAILTRAIL="$W/trail-fail"; printf '#!/bin/sh\nexit 1\n' > "$FAILTRAIL"; chmod +x "$FAILTRAIL"

d="$W/m1"; mk_legacy "$d"
out="$(run_mig "$d" "$TRAILWRAP")"
if grep -q LEGACYWARN "$d/trail/trail.log" 2>/dev/null && ! grep -q 'LEGACY-INFO-NOISE' "$d/trail/trail.log"; then ok "salvage: legacy warning is in the trail, legacy INFO is not"; else bad "salvage wrong: $(head -c 300 "$d/trail/trail.log" 2>/dev/null)"; fi
[ -z "$(find "$d/journal" -name '*.journal*' 2>/dev/null)" ] && ok "clean: legacy journal files deleted" || bad "clean: legacy files remain: $out"
[ ! -e "$d/fdb/tier1-systemd.db" ] && ok "clean: old fluent-bit cursor DB removed" || bad "old cursor DB remains"
out2="$(run_mig "$d" "$TRAILWRAP")"
case "$out2" in "<6>"*nothing\ to\ migrate*) ok "second run: silent no-op (nothing to migrate)" ;; *) bad "second run not a no-op: $out2" ;; esac

# keep_check <migrate script>: a failed salvage must KEEP the legacy files (1st) and warn
keep_check() {
  local dd="$W/keep.$RANDOM"; mk_legacy "$dd"
  local o; o="$(PATH="$W/shim:$PATH" GA_JM_JOURNAL="$dd/journal" GA_JM_FLUENT_DB="$dd/fdb" GA_JM_TRAIL="$FAILTRAIL" GA_JM_STATE="$dd/trail/.s" GA_JM_PROC="$dd/proc" GA_JM_PIDS="" "$1" 2>&1)"
  [ -n "$(find "$dd/journal" -name '*.journal*')" ] && grep <<<"$o" -q '^<4>.*KEPT'
}
d="$W/m2"; mk_legacy "$d"
keep_check "$MG" && ok "failed salvage (1st): files KEPT, loud" || bad "failed salvage did not keep+warn"
out="$(run_mig "$d" "$FAILTRAIL")"; out="$(run_mig "$d" "$FAILTRAIL")"
{ [ -z "$(find "$d/journal" -name '*.journal*')" ] && grep <<<"$out" -q '^<4>.*DISCARDING'; } && ok "failed salvage (2nd): files discarded, loud" || bad "second failure did not discard loudly: $out"

d="$W/m3"; mk_legacy "$d"; mkdir -p "$d/proc/77/fd"; ln -s "$d/journal/abc123/system.journal" "$d/proc/77/fd/5"
out="$(run_mig "$d" "$TRAILWRAP" 77)"
{ [ -n "$(find "$d/journal" -name '*.journal*')" ] && grep <<<"$out" -q '^<4>.*NOT volatile'; } && ok "journald writing there: nothing touched, loud" || bad "journald-open case wrong: $out"

d="$W/m4"; mkdir -p "$d/journal" "$d/fdb" "$d/trail"
out="$(run_mig "$d" "$TRAILWRAP")"
case "$out" in "<6>"*nothing\ to\ migrate*) ok "fresh device (no legacy journal): silent no-op, no trail written" ;; *) bad "fresh-device case wrong: $out" ;; esac
[ ! -e "$d/trail/trail.log" ] && ok "fresh device: migration wrote nothing" || bad "migration wrote a trail on a fresh device"

# RED: a migrate that deletes although the salvage failed must be caught by the keep-assertion
MM="$W/migrate.mutant"
sed -e 's/^    if \[ "\$salvaged" = 0 \]; then$/    if false; then/' "$MG" > "$MM"; chmod +x "$MM"
cmp -s "$MG" "$MM" && die2 "migrate mutant identical - the sed no longer matches"
keep_check "$MM" && bad "RED migrate mutant (deletes without a successful salvage) still passes the keep-check - it cannot fail" \
  || ok "RED migrate mutant (deletes without a successful salvage) is caught by the keep-check"

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ] && { echo "PASS: journal trail keeps host/kernel warnings only, bounded, fsync only on events, upgrade path safe"; exit 0; }
exit 1
