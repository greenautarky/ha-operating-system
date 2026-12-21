#!/usr/bin/env bash
# Bench test for the uplink-ladder defects F-D, F-E and F-F (Odoo #2385) on REAL NetworkManager.
# Runs on the OPERATOR'S machine; everything that must happen on time runs ON THE BENCH DEVICE
# (a script started as a systemd unit, a device-side cleanup timer), so it survives the SSH path
# dying - which it does by design: the test moves the device between uplinks.
#
#   F-D  Ethernet + Wi-Fi both dead behind one router, SIM dongle healthy: the ladder must bring the
#        dongle up (1.6.1 did; 1.6.2 build 7 kept the dead cable for ever).            --cable in
#   F-E  Ethernet profile armed (autoconnect yes) with NO cable, Wi-Fi healed after an outage: the
#        ladder must return from the dongle to the Wi-Fi (build 7: stays on the SIM).   --cable out
#   F-F  the dongle profile (`openstick-auto`) carrying the device is probed on the metered 1800 s
#        cadence, not every 600 s (SIM data).                                  measured in both runs
#
# Not run by CI. A real dongle with a SIM, a bench device and a hub port that powers the dongle are
# needed. Based on the 2026-12-19 bench run (block with an nft table, SWITCH read from the journal).
#
# Environment (nothing is defaulted: no host name, address or serial lives in this public file):
#   GA_BENCH_SSH       command that runs a shell command on the device as root, e.g. "ssh -J <hop> root@<device>"
#   GA_BENCH_HUB_SSH   same for the host that owns the dongle's hub port, e.g. "ssh <hub-host>"
#   GA_BENCH_HUB_LOC   uhubctl hub location of the dongle port (uhubctl -l <loc>); GA_BENCH_HUB_PORT its port number
#                      Power is switched with `sudo -n /usr/sbin/uhubctl -l <loc> -p <port> -a on|off` (sudo must not ask for a password)
#   GA_BENCH_CABLE     in | out   what the bench device really has: checked against the carrier, a mismatch aborts
#   GA_BENCH_EXPECT    fixed | old   which ladder is installed (default fixed): the verdicts are relative to it
#   GA_BENCH_OUT       local result directory (default ./bench-2385-out)
#   GA_BENCH_BUDGET_MIN  hard stop of the whole test (device cleanup timer), default 150
#   GA_BENCH_ETH_CON   name of the Ethernet profile (default "Wired connection 1")
#
# Usage:  bench_2385.sh run --yes | analyze [dir] | selftest | plan
#   run      the test. The dongle is powered on only for the run and off again on every exit path
#            (trap + a background off-timer on the hub host, killed by the trap; no sudo password, no systemd-run).
#   analyze  re-read a collected result directory (after a lost SSH path)
#   selftest the verdict logic against synthetic logs (no device, no hub) - run by hand before a real run
#   plan     prints what `run` would do and checks the syntax of the device-side scripts; touches nothing
#
# Rules kept: /mnt/data/tmp on the device, never /tmp (15 MB zram); no profile is deleted; every profile's
# autoconnect/priority and the Ethernet route metric are snapshotted and restored (and verified) by the cleanup;
# the dongle is on only while the test runs; the device cleanup timer is armed BEFORE the first change.
set -u

D=/mnt/data/tmp/ladder2385                       # on the device
OUT="${GA_BENCH_OUT:-./bench-2385-out}"
BUDGET="${GA_BENCH_BUDGET_MIN:-150}"
ETHCON="${GA_BENCH_ETH_CON:-Wired connection 1}"
EXPECT="${GA_BENCH_EXPECT:-fixed}"
SWITCH_WAIT_MIN=20      # block -> dongle: strikes 3 x 120 s + verification, with margin
HOLD_MIN=65             # on the dongle after the switch (F-F window; old cadence 600 s gives >= 4 probe stamps)
RETURN_WAIT_MIN=35      # heal -> return to the Wi-Fi (3 ticks in range + 600 s dwell + gap), with margin

die() { echo "bench_2385: $*" >&2; exit 2; }
pass=0; fail=0; unproven=0
P() { echo "  PASS  $1"; pass=$((pass+1)); }
F() { echo "  FAIL  $1"; fail=$((fail+1)); }
U() { echo "  UNPROVEN  $1"; unproven=$((unproven+1)); }

# ---------------------------------------------------------------- device-side scripts (written verbatim to $D)
device_env() { cat <<EOF
D=$D
ETHCON='$ETHCON'
CABLE=$CABLE
SWITCH_WAIT_MIN=$SWITCH_WAIT_MIN
HOLD_MIN=$HOLD_MIN
RETURN_WAIT_MIN=$RETURN_WAIT_MIN
EOF
}

device_common() { cat <<'EOF'
# every device-side script sources this FIRST: systemd starts them with an empty environment, so D must come from here
D=${D:-/mnt/data/tmp/ladder2385}
LADDER_BIN=${LADDER_BIN:-/usr/sbin/ga-uplink-ladder}
SYSNET=${SYSNET:-/sys/class/net}
RUNDIR=${RUNDIR:-/run}
HISTD=${HISTD:-/mnt/data/ga-uplink.d}
LOG=$D/events.log
ev() { echo "$(date +%s) $*" >> "$LOG"; }
wl_conn() { nmcli -t -f GENERAL.CONNECTION device show wlan0 2>/dev/null | cut -d: -f2-; }
subnet() { ip -4 route show dev "$1" scope link 2>/dev/null | awk 'NR==1{print $1}'; }
block_off() { nft delete table inet ga_ladder_test 2>/dev/null; }
EOF
}

device_sampler() { cat <<'EOF'
. "$(dirname "$0")/common.sh"
# one line / 20 s: the connection on wlan0 and eth0, the wlan0 path-probe stamp, the default routes, whether the block is up
while :; do
  echo "$(date +%s) wl=$(wl_conn | tr " " _) eth=$(nmcli -t -f GENERAL.CONNECTION device show eth0 2>/dev/null | cut -d: -f2- | tr " " _) pts=$(cat $RUNDIR/ga-uplink-ladder.state.paths.d/wlan0.ts 2>/dev/null) route=$(ip -4 route show default | sed -n 's/.* dev \([^ ]*\).*/\1/p' | sort -u | tr '\n' ',') block=$(nft list tables 2>/dev/null | grep -c ga_ladder_test)" >> "$D/sampler.log"
  sleep 20
done
EOF
}

device_cleanup() { cat <<'EOF'
# idempotent; run by the runner at the end AND by the device-side timer at the hard stop
. "$(dirname "$0")/common.sh"; . "$D/env.sh"
ev CLEANUP_START
block_off
systemctl stop ladder2385-sampler.service 2>/dev/null
# restore every profile's autoconnect + priority from the snapshot (uuid | autoconnect | priority)
bad=0
[ "$(grep -c . "$D/profiles.before" 2>/dev/null)" -ge 1 ] || { bad=1; ev "MISMATCH empty profile snapshot"; }
while IFS='|' read -r u ac pr n; do
  [ -n "$u" ] || continue
  cur_ac=$(nmcli -g connection.autoconnect connection show uuid "$u" 2>/dev/null); cur_pr=$(nmcli -g connection.autoconnect-priority connection show uuid "$u" 2>/dev/null)
  if [ "$cur_ac" != "$ac" ] || [ "$cur_pr" != "$pr" ]; then
    nmcli connection modify uuid "$u" connection.autoconnect "$ac" connection.autoconnect-priority "$pr" >/dev/null 2>&1
    ev "RESTORED profile='$n' autoconnect $cur_ac->$ac priority $cur_pr->$pr"
  fi
  [ "$(nmcli -g connection.autoconnect connection show uuid "$u" 2>/dev/null)" = "$ac" ] || bad=1
done < "$D/profiles.before"
# the Ethernet route metric: the ladder demotes it at RUNTIME only; reapply puts the profile value back
if nmcli -g GENERAL.CONNECTION device show eth0 2>/dev/null | grep -q .; then nmcli device reapply eth0 >/dev/null 2>&1; fi
[ -n "$(cat "$D/eth-metric.before" 2>/dev/null)" ] || { bad=1; ev "MISMATCH Ethernet profile '$ETHCON' not found (wrong GA_BENCH_ETH_CON?)"; }
# the ladder demotes at RUNTIME (device modify), so compare the RUNTIME route metric, not the profile with itself
sleep 3; rm_after=$(ip -4 route show default dev eth0 2>/dev/null | sed -n 's/.*metric \([0-9]*\).*/\1/p' | head -1)
[ "$rm_after" = "$(cat "$D/eth-route-metric.before" 2>/dev/null)" ] || { bad=1; ev "MISMATCH runtime eth0 route metric now='$rm_after'"; }
# the ladder records the run created (park / tried) must not outlive it
for d in "$RUNDIR/ga-uplink-parked" "$RUNDIR/ga-uplink-tried" "$HISTD/parked"; do
  for f in "$d"/*; do [ -e "$f" ] || continue
    grep -qxF "$f" "$D/ladder-state.before" 2>/dev/null || { rm -f "$f"; ev "CLEARED ladder record $f"; }
  done
done
# the device must stand on the rung it stood on, with internet, mesh and SSH working - or the run says so
ORIG=$(cat "$D/orig_wl" 2>/dev/null)
if [ -z "$ORIG" ]; then bad=1; ev "MISMATCH no original rung recorded"; else
  [ "$(wl_conn)" = "$ORIG" ] || { nmcli connection up "$ORIG" >/dev/null 2>&1; ev "ORIG_WL_UP requested '$ORIG'"; }
  i=0; until [ "$(wl_conn)" = "$ORIG" ] && [ "$(nmcli networking connectivity check 2>/dev/null)" = full ]; do
    i=$((i+1)); [ "$i" -gt 36 ] && break; sleep 5
  done
  [ "$(wl_conn)" = "$ORIG" ] && [ "$(nmcli networking connectivity 2>/dev/null)" = full ] && ev ORIG_RUNG_OK || { bad=1; ev "MISMATCH not back on '$ORIG' with full connectivity (now '$(wl_conn)')"; }
  ip -4 addr show wt0 2>/dev/null | grep -q inet && ev MESH_IF_OK || { bad=1; ev "MISMATCH mesh interface wt0 has no address"; }
  { ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null; } | grep -q ':22222 ' && ev SSH_LISTENING || { bad=1; ev "MISMATCH nothing listens on the device SSH port"; }
fi
journalctl -t ga-uplink-ladder --since "@$(cat "$D/start.ts" 2>/dev/null || echo 0)" -o short-unix --no-pager > "$D/ladder-journal.log" 2>&1
nmcli -t -f NAME,DEVICE connection show --active | grep -v -E '^(lo|wt0):' > "$D/active.after" 2>&1
if [ "$bad" = 0 ]; then ev RESTORE_OK; else ev RESTORE_MISMATCH; fi
ev CLEANUP_DONE
EOF
}

device_runner() { cat <<'EOF'
. "$(dirname "$0")/common.sh"; . "$D/env.sh"
date +%s > "$D/start.ts"; ev START cable=$CABLE
# --- snapshot (before ANY change)
# loopback and the mesh (WireGuard) profile are not ours: the mesh client recreates its UUID, a restore of it is a false MISMATCH
nmcli -t -f UUID,TYPE,NAME connection show | while IFS=: read -r u t n; do
  case "$t" in loopback|wireguard) continue ;; esac
  echo "$u|$(nmcli -g connection.autoconnect connection show uuid "$u")|$(nmcli -g connection.autoconnect-priority connection show uuid "$u")|$n"
done > "$D/profiles.before"
nmcli -g ipv4.route-metric connection show "$ETHCON" > "$D/eth-metric.before" 2>/dev/null
ip -4 route show default dev eth0 2>/dev/null | sed -n 's/.*metric \([0-9]*\).*/\1/p' | head -1 > "$D/eth-route-metric.before"
for d in "$RUNDIR/ga-uplink-parked" "$RUNDIR/ga-uplink-tried" "$HISTD/parked"; do for f in "$d"/*; do [ -e "$f" ] && echo "$f"; done; done > "$D/ladder-state.before"
ORIG_WL=$(wl_conn); printf '%s\n' "$ORIG_WL" > "$D/orig_wl"; [ -n "$ORIG_WL" ] || { ev ABORT "wlan0 has no connection at start"; sh "$D/cleanup.sh"; exit 1; }
ev ORIG_WL "$ORIG_WL"
sha256sum "$LADDER_BIN" > "$D/ladder.sha"
sh -c "$(grep -m1 '^METERED_RE=' "$LADDER_BIN"); echo \"\$METERED_RE\"" > "$D/metered_re" 2>/dev/null
# --- preconditions: abort (and clean up) rather than test the wrong thing
car=$(cat "$SYSNET/eth0/carrier" 2>/dev/null || echo 0)
if [ "$CABLE" = in ] && [ "$car" != 1 ]; then ev ABORT "cable declared in but eth0 has no carrier"; sh "$D/cleanup.sh"; exit 1; fi
if [ "$CABLE" = out ] && [ "$car" = 1 ]; then ev ABORT "cable declared out but eth0 has carrier"; sh "$D/cleanup.sh"; exit 1; fi
systemctl is-active ga-uplink-ladder.timer >/dev/null 2>&1 || { ev ABORT "ga-uplink-ladder.timer is not active"; sh "$D/cleanup.sh"; exit 1; }
systemd-run --unit=ladder2385-sampler sh "$D/sampler.sh" >/dev/null 2>&1
# --- the dongle profile must exist (ga-openstick-autoconnect creates it every 5 min once the stick is in range)
i=0; until nmcli -t -f NAME connection show | grep -qx openstick-auto; do
  i=$((i+1)); [ "$i" -gt 90 ] && { ev ABORT "no openstick-auto profile after 15 min"; sh "$D/cleanup.sh"; exit 1; }
  sleep 10
done
ev DONGLE_PROFILE_PRESENT
# --- the block: drop traffic that leaves the LAN subnet on the rung(s) under test, keep the LAN (router, DHCP, the operator's SSH) alone
WSUB=$(subnet wlan0); ESUB=$(subnet eth0)
[ "$(wl_conn)" = openstick-auto ] && { ev ABORT "the device already stands on the dongle"; sh "$D/cleanup.sh"; exit 1; }
if [ "$CABLE" = out ]; then
  nmcli connection modify "$ETHCON" connection.autoconnect yes   # F-E precondition: Ethernet ENABLED, no cable (restored by the cleanup)
  ev ETH_ARMED
  RULES="oifname \"wlan0\" ip saddr $WSUB ip daddr != $WSUB drop"
else
  RULES="oifname \"eth0\" ip saddr $ESUB ip daddr != $ESUB drop
    oifname \"wlan0\" ip saddr $WSUB ip daddr != $WSUB drop"
fi
[ -n "$WSUB" ] || { ev ABORT "no wlan0 subnet - cannot build the block"; sh "$D/cleanup.sh"; exit 1; }
[ "$CABLE" = out ] || [ -n "$ESUB" ] || { ev ABORT "no eth0 subnet"; sh "$D/cleanup.sh"; exit 1; }
nft -f - <<NFT || { ev ABORT "nft block failed"; sh "$D/cleanup.sh"; exit 1; }
table inet ga_ladder_test {
  chain out {
    type filter hook output priority -10; policy accept;
    $RULES
  }
}
NFT
nft list table inet ga_ladder_test >/dev/null 2>&1 || { ev ABORT "block table not present"; sh "$D/cleanup.sh"; exit 1; }
ev BLOCK_ON
# --- wait for the ladder to bring the dongle up
t_end=$(( $(date +%s) + SWITCH_WAIT_MIN * 60 )); sw=0
while [ "$(date +%s)" -lt "$t_end" ]; do
  [ "$(wl_conn)" = openstick-auto ] && { sw=1; break; }; sleep 15
done
if [ "$sw" = 1 ]; then
  if journalctl -t ga-uplink-ladder --since "@$(cat "$D/start.ts")" --no-pager 2>/dev/null | grep -q 'SWITCH .*to=openstick-auto'; then ev SWITCHED_TO_DONGLE; else ev SWITCH_NOT_IN_JOURNAL; sw=0; fi
else ev NO_SWITCH_TO_DONGLE; fi
if [ "$sw" = 1 ] && [ "$CABLE" = out ]; then
  # F-F window + F-E: stay on the dongle with the Wi-Fi still broken, then heal
  sleep $(( HOLD_MIN * 60 ))
fi
block_off; ev BLOCK_OFF
if [ "$sw" = 1 ]; then
  t_end=$(( $(date +%s) + RETURN_WAIT_MIN * 60 )); rt=0
  while [ "$(date +%s)" -lt "$t_end" ]; do
    [ "$(wl_conn)" = "$ORIG_WL" ] && { sleep 15; [ "$(wl_conn)" = "$ORIG_WL" ] && { rt=1; break; }; }; sleep 15
  done
  if [ "$rt" = 1 ]; then ev RETURNED_FROM_DONGLE; else ev NO_RETURN_FROM_DONGLE; fi
fi
sh "$D/cleanup.sh"
systemctl stop ladder2385-cleanup.timer 2>/dev/null
ev DONE
EOF
}

# ---------------------------------------------------------------- operator side
dev() { $GA_BENCH_SSH "$@"; }
hub() { $GA_BENCH_HUB_SSH "$@"; }
HUBPID='$HOME/.ladder2385-dongle-off.pid'       # on the hub host, expanded THERE
UHUB() { echo "sudo -n /usr/sbin/uhubctl -l $GA_BENCH_HUB_LOC -p $GA_BENCH_HUB_PORT"; }
hub_power() { hub "$(UHUB) -a $1"; }
hub_preflight() { hub "$(UHUB)" >/dev/null 2>&1; }                 # proves `sudo -n uhubctl` works on the hub host BEFORE anything is touched
# the off-timer: a plain background job on the hub host (no systemd-run, no sudo password), pid file for the trap
hub_arm() { hub "nohup setsid sh -c 'sleep $(( (BUDGET + 5) * 60 )); $(UHUB) -a off' >/dev/null 2>&1 < /dev/null & echo \$! > $HUBPID"; }
hub_disarm() { hub "[ -s $HUBPID ] && kill \$(cat $HUBPID) 2>/dev/null; rm -f $HUBPID" >/dev/null 2>&1; }
# fail-closed: preflight, then the timer, and only then power. Any failure returns non-zero WITHOUT having powered the dongle.
hub_up() { hub_preflight || { echo "bench: sudo -n uhubctl does not work on the hub host" >&2; return 1; }
  hub_arm || { echo "bench: could not arm the hub-side off-timer" >&2; return 1; }
  hub_power on || { echo "bench: dongle port power on failed" >&2; return 1; }; }
hub_down() { hub_power off >/dev/null 2>&1; hub_disarm; hub "$(UHUB)" 2>&1 | grep -i 'port' || echo "bench: WARNING dongle port state NOT confirmed - check the hub by hand" >&2; }

need_env() {
  for v in GA_BENCH_SSH GA_BENCH_HUB_SSH GA_BENCH_HUB_LOC GA_BENCH_HUB_PORT GA_BENCH_CABLE; do [ -n "${!v:-}" ] || die "$v is not set (see the header)"; done
  CABLE=$GA_BENCH_CABLE; case "$CABLE" in in|out) ;; *) die "GA_BENCH_CABLE must be in or out" ;; esac
  case "$EXPECT" in fixed|old) ;; *) die "GA_BENCH_EXPECT must be fixed or old" ;; esac
}
write_dev() {   # <name> <generator>  : stream a device-side file, no scp, no /tmp
  dev "cat > $D/$1" < <("$2")
}

# ---------------------------------------------------------------- analysis (pure: reads the collected files)
# events.log: "<epoch> EVENT ..."   sampler.log: "<epoch> wl=<conn> eth=<conn> pts=<stamp> route=.. block=N"
# ladder-journal.log: journalctl short-unix lines of the ladder
analyze() {
  dir="$1"; ev="$dir/events.log"; sm="$dir/sampler.log"; jr="$dir/ladder-journal.log"
  [ -s "$ev" ] || { echo "no events.log in $dir"; return 2; }
  cable=$(sed -n 's/^[0-9]* START cable=//p' "$ev" | head -1)
  echo "== bench 2385 result: cable=$cable expect=$EXPECT   ladder: $(cut -c1-16 "$dir/ladder.sha" 2>/dev/null) METERED_RE=$(cat "$dir/metered_re" 2>/dev/null)"
  grep -q ' ABORT ' "$ev" && { echo "  ABORTED: $(grep ' ABORT ' "$ev" | head -1)"; return 2; }
  has() { grep -q " $1" "$ev"; }
  if [ "$cable" = in ]; then
    # F-D
    if has SWITCHED_TO_DONGLE; then got=switched; elif has SWITCH_NOT_IN_JOURNAL; then got=unproven; else got=stayed; fi
    if [ "$got" = unproven ]; then U "F-D: the dongle came up without a ladder SWITCH line"
    elif [ "$EXPECT" = fixed ]; then [ "$got" = switched ] && P "F-D: Ethernet and Wi-Fi dead, the ladder brought the dongle up" || F "F-D: the device stayed on the dead cable for $SWITCH_WAIT_MIN min ($(grep -c 'no clean path' "$jr" 2>/dev/null) 'no clean path' log lines)"
    else [ "$got" = stayed ] && P "F-D reproduces on the old ladder: no switch to the dongle in $SWITCH_WAIT_MIN min" || F "F-D did NOT reproduce on the old ladder (expect=old)"; fi
    echo "  INFO  F-E and F-F are settled by the cable-OUT run (GA_BENCH_CABLE=out), not by this one"
  else
    # F-E
    if has RETURNED_FROM_DONGLE; then got=returned; elif has NO_RETURN_FROM_DONGLE; then got=stayed; else got=none; fi
    if has SWITCH_NOT_IN_JOURNAL; then U "the device stood on the dongle but the journal has no SWITCH line: not the ladder's doing"
    elif [ "$got" = none ]; then U "F-E: the device never reached the dongle (NO_SWITCH_TO_DONGLE) - nothing to return from"
    elif [ "$EXPECT" = fixed ]; then [ "$got" = returned ] && P "F-E: Ethernet armed without cable, Wi-Fi healed: the device returned from the dongle" || F "F-E: still on the dongle $RETURN_WAIT_MIN min after the Wi-Fi healed"
    else [ "$got" = stayed ] && P "F-E reproduces on the old ladder: no return in $RETURN_WAIT_MIN min" || F "F-E did NOT reproduce on the old ladder (expect=old)"; fi
    echo "  INFO  F-D is settled by the cable-IN run (GA_BENCH_CABLE=in), not by this one"
  fi
  # the ladder under test must be the one the verdicts assume: METERED_RE read from the installed script
  mre=$(cat "$dir/metered_re" 2>/dev/null)
  if [ -z "$mre" ]; then U "the installed METERED_RE could not be read: which ladder was tested is unknown"
  elif [ "$EXPECT" = fixed ]; then case "$mre" in *openstick-auto*) P "installed ladder matches the real dongle profile (METERED_RE=$mre)" ;; *) F "installed ladder does not know openstick-auto (METERED_RE=$mre): this is not the fixed ladder" ;; esac
  else case "$mre" in *openstick-auto*) F "expect=old but the installed ladder already knows openstick-auto (METERED_RE=$mre)" ;; *) P "installed ladder is the old one (METERED_RE=$mre)" ;; esac; fi
  # F-F: only stamps taken WHILE the dongle carried the device, in the longest continuous window; >= 2 stamps give an interval
  if [ "$cable" = in ]; then :
  elif [ -s "$sm" ]; then
    # shellcheck disable=SC2046
    set -- $(awk 'function fin(){ if (rs!="" && last-rs+20>best) { best=last-rs+20; bst=st } }
      $2=="wl=openstick-auto" { t=$1; if (rs=="" || t-last>60) { fin(); rs=t; st=""; delete seen } last=t
        for (i=3;i<=NF;i++) if ($i ~ /^pts=/) { v=substr($i,5); if (v!="" && v+0>=rs && !(v in seen)) { seen[v]=1; st=st " " v } } }
      END { fin(); print best+0, bst }' "$sm")
    secs=$1; shift
    n=$#
    mind=$(printf '%s\n' "$@" | sort -n | awk 'NR>1 { d=$1-p; if (m=="" || d<m) m=d } { p=$1 } END { print m+0 }')
    if [ "${secs:-0}" -lt 1800 ]; then U "F-F: the dongle carried the device for ${secs:-0}s in one continuous window (< 30 min): no cadence can be read"
    elif [ "$n" -lt 2 ]; then U "F-F: $n probe stamp(s) taken while the dongle carried the device in ${secs}s (need >= 2 for an interval)"
    elif [ "$EXPECT" = fixed ]; then [ "$mind" -ge 1500 ] && P "F-F: $n probe stamps on the dongle, shortest interval ${mind}s (metered cadence 1800 s)" || F "F-F: probes ${mind}s apart on the dongle - the 600 s cadence"
    else [ "$mind" -le 700 ] && P "F-F reproduces on the old ladder: probes ${mind}s apart on the dongle" || F "F-F did NOT reproduce on the old ladder: shortest interval ${mind}s"; fi
  else U "F-F: no sampler.log"; fi
  # the restore is part of the test
  grep -q ' RESTORE_OK' "$ev" && P "cleanup: every profile's autoconnect/priority and the Ethernet route metric are back as before" || F "cleanup: RESTORE_OK not recorded ($(grep -E ' (RESTORE_MISMATCH|CLEANUP_DONE)' "$ev" | tr '\n' ' '))"
  if [ -s "$sm" ]; then tail -1 "$sm" | grep -q 'block=0' && P "cleanup: the nft block is gone (last sample)" || F "cleanup: the last sample still shows the block"; fi
  echo "== $pass passed, $fail failed, $unproven unproven"
  [ "$fail" = 0 ] || return 1
  [ "$unproven" = 0 ] || return 3
}

selftest() {
  s="${GA_BENCH_OUT:-./bench-2385-out}/selftest"; rm -rf "$s"; mkdir -p "$s"; rc=0
  mk() {   # <name> <cable> <events...>  ; sampler: <dongle samples> <stamp step s>
    d="$s/$1"; mkdir -p "$d"; : > "$d/events.log"; : > "$d/sampler.log"; echo "1000 START cable=$2" >> "$d/events.log"; shift 2
    for e in "$@"; do echo "1100 $e" >> "$d/events.log"; done
    echo "abcdef0123456789  /usr/sbin/ga-uplink-ladder" > "$d/ladder.sha"; echo '^(GA-[0-9]+|openstick-auto)$' > "$d/metered_re"; }
  samp() { d="$s/$1"; t=1200; i=0; while [ $i -lt $2 ]; do echo "$t wl=openstick-auto eth= pts=$((1200 + (i*20/$3)*$3)) route=wlan0, block=1" >> "$d/sampler.log"; t=$((t+20)); i=$((i+1)); done
    echo "$t wl=home eth= pts=1 route=wlan0, block=0" >> "$d/sampler.log"; }
  expect() { want=$1; shift; out=$("$@" 2>&1); r=$?; [ "$r" = "$want" ] && echo "  selftest ok   (rc=$r)  $LASTN" || { echo "  selftest WRONG (rc=$r, wanted $want) $LASTN"; echo "$out" | sed 's/^/      /'; rc=1; }; }
  ok="RESTORE_OK"; cl="CLEANUP_DONE"
  # fixed ladder: metered cadence (stamp step 1800 s, 150 samples = 3000 s) + switched + returned + restored  -> green
  mk g1 out ETH_ARMED SWITCHED_TO_DONGLE RETURNED_FROM_DONGLE $ok $cl; samp g1 150 1800; LASTN="fixed ladder, F-E returned, F-F metered: must be green"; EXPECT=fixed expect 0 analyze "$s/g1"
  # build-7 ladder run with expect=fixed: no return, 600 s cadence -> RED on F-E and F-F
  mk r1 out ETH_ARMED SWITCHED_TO_DONGLE NO_RETURN_FROM_DONGLE $ok $cl; samp r1 150 600; echo '^GA-[0-9]+$' > "$s/r1/metered_re"; LASTN="build-7 ladder judged as fixed: must be red"; EXPECT=fixed expect 1 analyze "$s/r1"
  # the same data judged as expect=old -> green (the finding reproduces)
  LASTN="same data, expect=old: findings reproduce, green"; EXPECT=old expect 0 analyze "$s/r1"
  # sampler whose pts= field is unreadable / has a connection name in front: must be red, never vacuously green
  mk r5 out ETH_ARMED SWITCHED_TO_DONGLE RETURNED_FROM_DONGLE $ok $cl; samp r5 150 1800; sed -i 's/ pts=[0-9]*/ pts=/' "$s/r5/sampler.log"; LASTN="no probe stamps readable: unproven -> rc 3"; EXPECT=fixed expect 3 analyze "$s/r5"
  mk g5 out ETH_ARMED SWITCHED_TO_DONGLE RETURNED_FROM_DONGLE $ok $cl; samp g5 150 1800; sed -i 's/ eth= / eth=Wired_connection_1 /' "$s/g5/sampler.log"; LASTN="eth name in the sampler line: still green"; EXPECT=fixed expect 0 analyze "$s/g5"
  mk r6 out ETH_ARMED SWITCH_NOT_IN_JOURNAL $ok $cl; samp r6 150 1800; LASTN="dongle without ladder SWITCH line: unproven -> rc 3"; EXPECT=fixed expect 3 analyze "$s/r6"
  mk m1 out ETH_ARMED SWITCHED_TO_DONGLE RETURNED_FROM_DONGLE $ok $cl; samp m1 150 1800; echo '^GA-[0-9]+$' > "$s/m1/metered_re"; LASTN="all good but the OLD METERED_RE installed, expect=fixed: must be red"; EXPECT=fixed expect 1 analyze "$s/m1"
  mk m2 out ETH_ARMED SWITCHED_TO_DONGLE RETURNED_FROM_DONGLE $ok $cl; samp m2 150 1800; : > "$s/m2/metered_re"; LASTN="installed METERED_RE unreadable: unproven -> rc 3"; EXPECT=fixed expect 3 analyze "$s/m2"
  mk u1 out ETH_ARMED SWITCHED_TO_DONGLE RETURNED_FROM_DONGLE $ok $cl; samp u1 20 1800; LASTN="dongle carried 400 s only: F-F unproven -> rc 3"; EXPECT=fixed expect 3 analyze "$s/u1"
  mk u2 out ETH_ARMED SWITCHED_TO_DONGLE RETURNED_FROM_DONGLE $ok $cl; LASTN="no sampler.log at all: unproven -> rc 3"; EXPECT=fixed expect 3 analyze "$s/u2"
  # the stamp that existed BEFORE the dongle carried the device must not count: one real stamp in window = no interval
  mk p1 out ETH_ARMED SWITCHED_TO_DONGLE RETURNED_FROM_DONGLE $ok $cl; t=1200; i=0; while [ $i -lt 150 ]; do echo "$t wl=openstick-auto eth= pts=$([ $t -lt 3000 ] && echo 1000 || echo 3000) route=wlan0, block=1" >> "$s/p1/sampler.log"; t=$((t+20)); i=$((i+1)); done; echo "$t wl=home eth= pts=3000 route=wlan0, block=0" >> "$s/p1/sampler.log"
  LASTN="one stamp before the dongle carried + one on it: 1 counted -> unproven rc 3 (the old counter said 2 = green)"; EXPECT=fixed expect 3 analyze "$s/p1"
  # F-D
  mk g2 in SWITCHED_TO_DONGLE $ok $cl; samp g2 20 1800; LASTN="F-D fixed: switched, must be green"; EXPECT=fixed expect 0 analyze "$s/g2"
  mk r2 in NO_SWITCH_TO_DONGLE $ok $cl; samp r2 20 1800; LASTN="F-D old: stayed, must be red when fixed is expected"; EXPECT=fixed expect 1 analyze "$s/r2"
  # restore failure must fail the run; an abort is rc 2
  mk r3 out SWITCHED_TO_DONGLE RETURNED_FROM_DONGLE RESTORE_MISMATCH $cl; samp r3 150 1800; LASTN="restore mismatch: must be red"; EXPECT=fixed expect 1 analyze "$s/r3"
  mk r4 out "ABORT cable declared out but eth0 has carrier"; LASTN="abort: rc 2"; EXPECT=fixed expect 2 analyze "$s/r4"
  devtest || rc=1
  hubtest || rc=1
  return $rc
}

# The device-side scripts really run: under an EMPTY environment (what systemd gives them), in dash, against a fake root and fake
# nmcli / nft / date / sleep. Proves D is defined by common.sh alone, the runner reaches DONE, and the cleanup brings the original
# Wi-Fi back, clears the ladder records the run created and verifies connectivity / mesh / SSH before it says RESTORE_OK.
devtest() {
  command -v dash >/dev/null 2>&1 || { echo "  devtest FAIL: dash not installed (the device shell is busybox ash; dash is the stand-in)"; return 1; }
  local r="${GA_BENCH_OUT:-./bench-2385-out}/devtest" bin ok=0
  r=$(realpath -m "$r"); rm -rf "$r"; bin="$r/bin"; mkdir -p "$bin" "$r/d" "$r/run/ga-uplink-parked" "$r/sys/eth0" "$r/hist/parked" "$r/st"
  echo 0 > "$r/sys/eth0/carrier"; echo home-wifi > "$r/st/wl"; echo 0 > "$r/st/clock"
  printf '%s\n' "METERED_RE=\"\${GA_UPLINK_METERED_RE:-^(GA-[0-9]+|openstick-auto)\$}\"" > "$r/ladder"
  cat > "$bin/nmcli" <<'FAKE'
#!/bin/sh
S=$ST
case "$*" in
  "-t -f UUID,TYPE,NAME connection show") printf 'u0:loopback:lo\nu1:802-11-wireless:home-wifi\nu2:802-3-ethernet:Wired connection 1\nu3:802-11-wireless:openstick-auto\nu4:wireguard:wt0\n' ;;
  "-g connection.autoconnect connection show uuid u0"|"-g connection.autoconnect connection show uuid u4")   # lo / the mesh profile: answer once, then the UUID is gone (re-created)
      [ -e "$S/seen.$6" ] && exit 1; : > "$S/seen.$6"; echo no ;;
  "-g connection.autoconnect connection show uuid "*) cat "$S/ac.$6" 2>/dev/null || echo yes ;;
  "-g connection.autoconnect-priority connection show uuid "*) echo 0 ;;
  "connection modify uuid "*) echo "$6" > "$S/ac.$4" ;;
  "connection modify Wired connection 1 connection.autoconnect yes") echo yes > "$S/ac.u2.armed"; echo yes > "$S/ac.u2" ;;
  "-g ipv4.route-metric connection show Wired connection 1") echo -1 ;;
  "-t -f NAME connection show") printf 'home-wifi\nWired connection 1\nopenstick-auto\n' ;;
  "-t -f GENERAL.CONNECTION device show wlan0") echo "GENERAL.CONNECTION:$(cat "$S/wl")" ;;
  "-t -f GENERAL.CONNECTION device show eth0") echo "GENERAL.CONNECTION:" ;;
  "-g GENERAL.CONNECTION device show eth0") : ;;
  "connection up "*) echo "$3" > "$S/wl" ;;
  "networking connectivity check"|"networking connectivity") echo full ;;
  "-t -f NAME,DEVICE connection show --active") echo "$(cat "$S/wl"):wlan0" ;;
  *) : ;;
esac
FAKE
  cat > "$bin/nft" <<'FAKE'
#!/bin/sh
case "$1 $2" in "-f -") cat > /dev/null; : > "$ST/blk" ;; "delete table") [ -e "$ST/blk" ] && : > "$ST/healed"; rm -f "$ST/blk" ;; "list table") [ -e "$ST/blk" ] ;; "list tables") [ -e "$ST/blk" ] && echo "table inet ga_ladder_test" ;; esac
exit 0
FAKE
  # the fake clock: every `date` call is 20 s later; `sleep` does not wait, but it is what makes the world change
  cat > "$bin/date" <<'FAKE'
#!/bin/sh
n=$(cat "$ST/clock"); n=$((n+20)); echo $n > "$ST/clock"; case "$*" in +%s) echo $((1800000000+n)) ;; *) /bin/date "$@" ;; esac
FAKE
  cat > "$bin/sleep" <<'FAKE'
#!/bin/sh
if [ -e "$ST/blk" ]; then echo openstick-auto > "$ST/wl"; : > "$ST/ladder-made-record"; echo x > "$RUNDIR/ga-uplink-parked/home-wifi"; elif [ -e "$ST/healed" ] && [ "$(cat "$ST/wl")" = openstick-auto ] && [ -n "$HEALER" ]; then echo home-wifi > "$ST/wl"; fi
exit 0
FAKE
  printf '#!/bin/sh\necho "1 ga-uplink-ladder: SWITCH seq=1 from=home-wifi to=openstick-auto reason=x"\n' > "$bin/journalctl"
  printf '#!/bin/sh\ncase "$*" in "-4 route show dev wlan0 scope link") echo "198.51.100.0/24 dev wlan0 scope link" ;; "-4 addr show wt0") echo "    inet (fake-address)/16" ;; esac\nexit 0\n' > "$bin/ip"
  printf '#!/bin/sh\necho "LISTEN 0 128 0.0.0.0:22222 0.0.0.0:*"\n' > "$bin/ss"
  printf '#!/bin/sh\nexit 0\n' > "$bin/systemctl"; cp "$bin/systemctl" "$bin/systemd-run"
  chmod +x "$bin"/*
  local saveD="$D" saveC="${CABLE:-out}"; D="$r/d"; CABLE=out
  device_common > "$D/common.sh"; device_sampler > "$D/sampler.sh"; device_cleanup > "$D/cleanup.sh"; device_runner > "$D/runner.sh"; device_env > "$D/env.sh"
  # env.sh's own D line must not be what saves the day: remove it to prove common.sh alone defines it
  sed -i '/^D=/d' "$D/env.sh"
  local E="env -i PATH=$bin:/usr/bin:/bin HEALER= ST=$r/st RUNDIR=$r/run SYSNET=$r/sys HISTD=$r/hist LADDER_BIN=$r/ladder D=$r/d"
  [ "$(env -i dash -c ". $D/common.sh; echo \$D")" = /mnt/data/tmp/ladder2385 ] && echo "  devtest ok   common.sh alone defines D for an empty environment" || { echo "  devtest FAIL common.sh does not define D"; ok=1; }
  mkdir -p "$r/hist/parked"; : > "$r/hist/parked/preexisting"
  ${E/HEALER=/HEALER=1} dash "$D/runner.sh" > "$r/runner.out" 2>&1; local rrc=$?
  for w in START ETH_ARMED BLOCK_ON SWITCHED_TO_DONGLE BLOCK_OFF RETURNED_FROM_DONGLE ORIG_RUNG_OK MESH_IF_OK SSH_LISTENING RESTORE_OK DONE; do
    grep -q " $w" "$D/events.log" 2>/dev/null || { echo "  devtest FAIL runner under env -i: no $w (rc=$rrc) $(head -2 "$r/runner.out" | tr '\n' ' ')"; ok=1; }
  done
  [ ! -e "$r/run/ga-uplink-parked/home-wifi" ] && [ -e "$r/hist/parked/preexisting" ] && echo "  devtest ok   ladder record created by the run cleared, the pre-existing one kept" || { echo "  devtest FAIL ladder records not restored correctly"; ok=1; }
  [ "$(cat "$r/st/ac.u2" 2>/dev/null)" = yes ] || true
  # cleanup alone, device left on the dongle with the block still up: it must bring the original Wi-Fi back and say so
  echo openstick-auto > "$r/st/wl"; : > "$r/st/blk"; rm -f "$r/st/healed"; : > "$D/events.log"
  $E dash "$D/cleanup.sh" > "$r/cleanup.out" 2>&1
  grep -q ' ORIG_WL_UP' "$D/events.log" && grep -q ' RESTORE_OK' "$D/events.log" && [ "$(cat "$r/st/wl")" = home-wifi ] && [ ! -e "$r/st/blk" ] && echo "  devtest ok   cleanup alone: block removed, original Wi-Fi brought back, RESTORE_OK" || { echo "  devtest FAIL cleanup alone ($(tr '\n' ' ' < "$D/events.log" | cut -c1-300))"; ok=1; }
  # a device that cannot be brought back must NOT report RESTORE_OK
  echo openstick-auto > "$r/st/wl"; : > "$D/events.log"
  sed 's|"connection up "\*) echo "\$3" > "\$S/wl" ;;|"connection up "*) : ;;|' "$bin/nmcli" > "$bin/nmcli.new" && mv "$bin/nmcli.new" "$bin/nmcli"; chmod +x "$bin/nmcli"
  $E dash "$D/cleanup.sh" > /dev/null 2>&1
  grep -q ' RESTORE_MISMATCH' "$D/events.log" && ! grep -q ' RESTORE_OK' "$D/events.log" && echo "  devtest ok   device stuck on the dongle: RESTORE_MISMATCH, never RESTORE_OK" || { echo "  devtest FAIL stuck device reported success ($(tr '\n' ' ' < "$D/events.log" | cut -c1-300))"; ok=1; }
  D="$saveD"; CABLE="$saveC"
  return $ok
}

# The hub side: fail-closed order (preflight -> off-timer -> power on), `sudo -n uhubctl` only, off + timer disarm in the trap.
hubtest() {
  local r="${GA_BENCH_OUT:-./bench-2385-out}/hubtest" ok=0 saveH="${GA_BENCH_HUB_SSH:-}"
  r=$(realpath -m "$r"); rm -rf "$r"; mkdir -p "$r"
  cat > "$r/fakehub" <<'FAKE'
#!/bin/sh
echo "$*" >> "$HUBLOG"
case "$FAIL_MODE" in
  preflight) case "$*" in *"-a "*|*nohup*|*kill*) ;; *) exit 1 ;; esac ;;
  arm) case "$*" in *nohup*) exit 1 ;; esac ;;
esac
exit 0
FAKE
  chmod +x "$r/fakehub"
  export HUBLOG="$r/log" GA_BENCH_HUB_SSH="$r/fakehub" GA_BENCH_HUB_LOC=1-1.3 GA_BENCH_HUB_PORT=4
  local BUDGET=150
  : > "$HUBLOG"; FAIL_MODE='' hub_up; local rc=$?
  [ $rc = 0 ] && [ "$(sed -n 1p "$HUBLOG")" = "sudo -n /usr/sbin/uhubctl -l 1-1.3 -p 4" ] && sed -n 2p "$HUBLOG" | grep -q 'nohup setsid sh -c .sleep 9300; sudo -n /usr/sbin/uhubctl -l 1-1.3 -p 4 -a off' \
    && [ "$(sed -n 3p "$HUBLOG")" = "sudo -n /usr/sbin/uhubctl -l 1-1.3 -p 4 -a on" ] && echo "  hubtest ok   order: sudo -n preflight, off-timer (9300 s), then power on" || { echo "  hubtest FAIL normal order: $(tr '\n' '|' < "$HUBLOG")"; ok=1; }
  grep -q 'a16\|systemd-run' "$HUBLOG" && { echo "  hubtest FAIL a16/systemd-run still used"; ok=1; }
  : > "$HUBLOG"; FAIL_MODE=arm hub_up 2>/dev/null; rc=$?
  [ $rc != 0 ] && ! grep -q ' -a on' "$HUBLOG" && echo "  hubtest ok   off-timer cannot be armed: dongle NOT powered (fail-closed)" || { echo "  hubtest FAIL powered although the timer failed"; ok=1; }
  : > "$HUBLOG"; FAIL_MODE=preflight hub_up 2>/dev/null; rc=$?
  [ $rc != 0 ] && ! grep -q 'nohup\| -a on' "$HUBLOG" && echo "  hubtest ok   sudo -n unusable: nothing armed, dongle NOT powered (fail-closed)" || { echo "  hubtest FAIL preflight failure ignored"; ok=1; }
  : > "$HUBLOG"; FAIL_MODE='' hub_down >/dev/null 2>&1
  grep -q ' -a off' "$HUBLOG" && grep -q 'kill' "$HUBLOG" && echo "  hubtest ok   trap path: power off + timer killed" || { echo "  hubtest FAIL hub_down: $(tr '\n' '|' < "$HUBLOG")"; ok=1; }
  GA_BENCH_HUB_SSH="$saveH"
  return $ok
}

collect() {
  mkdir -p "$OUT"
  for f in events.log sampler.log ladder-journal.log ladder.sha metered_re active.after; do dev "cat $D/$f" > "$OUT/$f" 2>/dev/null; done
}

case "${1:-}" in
  selftest) selftest; exit $? ;;
  analyze)  CABLE=x; analyze "${2:-$OUT}"; exit $? ;;
  plan)
    CABLE=${GA_BENCH_CABLE:-out}
    mkdir -p "$OUT/plan"
    for g in device_common device_sampler device_cleanup device_runner; do "$g" > "$OUT/plan/$g.sh"; sh -n "$OUT/plan/$g.sh" && echo "  syntax ok  $g"; done
    cat <<EOF
plan: 1 check the SSH path and the preconditions   2 write the device scripts to $D (device-side, not /tmp)
      3 arm the device cleanup timer (+${BUDGET} min) and the hub-host background off-timer (+$((BUDGET+5)) min, pid file)
      4 power the dongle port on   5 start the device runner as a systemd unit (survives SSH loss)
      6 poll every 5 min (SSH may be gone while the device stands on the dongle: tolerated)   7 collect, power the dongle OFF, analyze
EOF
    exit 0 ;;
  run) [ "${2:-}" = --yes ] || die "run needs --yes (the dongle is powered, the device's uplink is blocked on purpose)" ;;
  *) sed -n '2,45p' "$0"; exit 2 ;;
esac

need_env
mkdir -p "$OUT"
dev true || die "no SSH path to the device (certificate invalid or missing? the bench device must be reachable before the test starts)"
dev "mkdir -p $D && test -w $D" || die "cannot create $D on the device"
trap 'echo "bench: stopping the runner, device cleanup, dongle port OFF"; dev "systemctl stop ladder2385-runner.service; sh $D/cleanup.sh" >/dev/null 2>&1; hub_down' EXIT
write_dev common.sh device_common; write_dev sampler.sh device_sampler; write_dev cleanup.sh device_cleanup; write_dev runner.sh device_runner
device_env | dev "cat > $D/env.sh"
dev "rm -f $D/events.log $D/sampler.log"
# timers first: nothing is changed on the device or at the hub before the way back is armed
dev "systemd-run --on-active=${BUDGET}m --unit=ladder2385-cleanup sh $D/cleanup.sh" || die "could not arm the device cleanup timer"
hub_up || die "hub preparation failed - the dongle was not powered"
dev "systemd-run --unit=ladder2385-runner sh $D/runner.sh" || die "could not start the device runner"
echo "bench: runner started; polling every 5 min (budget ${BUDGET} min)"
end=$(( $(date +%s) + BUDGET * 60 + 120 )); done_=0
while [ "$(date +%s)" -lt "$end" ]; do
  sleep 300
  last=$(dev "tail -1 $D/events.log" 2>/dev/null) || last="(device not reachable - expected while it stands on the dongle)"
  echo "$(date +%H:%M) $last"
  case "$last" in *" DONE"*|*" ABORT"*) done_=1; break ;; esac
done
[ "$done_" = 1 ] || echo "bench: no DONE seen - the device cleanup timer ends the test at the budget; collecting what is there"
hub_down
collect
analyze "$OUT"
