#!/usr/bin/env bash
# =============================================================================
# selftest.sh — every reboot call in our rootfs asks ga-bootloader-guard (Odoo #1277, ADR-0047)
# =============================================================================
# A device whose bootloader write could not be verified must not be rebooted by us (header of
# ga-bootloader-guard). The rule only holds if a NEW component cannot forget it: scripts/check-reboot-paths.sh
# lists every reboot / poweroff call in the rootfs overlays and fails on one that neither asks the guard nor is
# on its short allow-list with a reason.
#   must-pass  the live tree; a new script that reboots AFTER asking the guard; comments and quoted words
#   must-fail  a new script with `systemctl reboot`, a bare `reboot`, `shutdown -r`, a sysrq write, a python
#              subprocess reboot, a unit with FailureAction=reboot-force / SuccessAction=poweroff;
#              the guard call removed from either watchdog; a stale allow-list entry; an empty tree (exit 2)
# -----------------------------------------------------------------------------
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
CHK="$ROOT/scripts/check-reboot-paths.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok(){ pass=$((pass+1)); echo "  ok    $*"; }
bad(){ fail=$((fail+1)); echo "  FAIL  $*"; }

out="$("$CHK" 2>&1)"; rc=$?
[[ $rc -eq 0 && "$out" == *"each asks ga-bootloader-guard or is on the allow-list"* ]] && ok "live tree: $out" || bad "live tree: rc=$rc $out"

# a copy of the trees the check scans
mkcopy() {
  rm -rf "$T/r"; mkdir -p "$T/r"
  for d in buildroot-external/rootfs-overlay buildroot-ihost/rootfs-overlay buildroot-dsgw210 buildroot-ihost/board; do
    mkdir -p "$T/r/$d"; cp -a "$ROOT/$d/." "$T/r/$d/"
  done
}
OV=buildroot-external/rootfs-overlay
fixture() {  # <label> <want: pass|fail> <file rel> <content> [keep]
  mkcopy
  mkdir -p "$(dirname "$T/r/$3")"; printf '%s\n' "$4" > "$T/r/$3"
  local o r; o="$("$CHK" --root "$T/r" 2>&1)"; r=$?
  if [[ "$2" == pass ]]; then [[ $r -eq 0 ]] && ok "must-pass: $1" || bad "must-pass $1: rc=$r $o"
  else [[ $r -eq 1 && "$o" == *"$3"* ]] && ok "must-fail: $1" || bad "must-fail $1: rc=$r $(head -c 200 <<<"$o")"; fi
}
fixture "a new script that asks the guard first, then reboots" pass $OV/usr/sbin/ga-new-recover '#!/bin/sh
if r="$(/usr/libexec/ga-bootloader-guard active)"; then echo "held: $r"; exit 0; fi
systemctl reboot'
fixture "comments and quoted words are no call" pass $OV/usr/sbin/ga-new-note '#!/bin/sh
# systemctl reboot would be wrong here
echo "run reboot to switch" ; echo '"'"'systemctl reboot'"'"' is the call'
fixture "a new script with systemctl reboot" fail $OV/usr/sbin/ga-new-reboot '#!/bin/sh
systemctl reboot'
fixture "a new script with a bare reboot" fail $OV/usr/sbin/ga-new-bare '#!/bin/sh
sync; reboot -f'
fixture "shutdown -r" fail $OV/usr/sbin/ga-new-shutdown '#!/bin/sh
if x; then shutdown -r now; fi'
fixture "a sysrq write" fail $OV/usr/sbin/ga-new-sysrq '#!/bin/sh
echo b > /proc/sysrq-trigger'
fixture "a python subprocess reboot" fail $OV/usr/libexec/ga-new-py '#!/usr/bin/python3
import subprocess
subprocess.run(["systemctl", "reboot"])'
fixture "a python os.system reboot" fail $OV/usr/libexec/ga-new-py2 '#!/usr/bin/python3
import os
os.system("reboot")'
fixture "a unit with FailureAction=reboot-force" fail $OV/etc/systemd/system/ga-new.service '[Service]
ExecStart=/bin/true
FailureAction=reboot-force'
fixture "a unit with SuccessAction=poweroff" fail $OV/etc/systemd/system/ga-new2.service '[Service]
ExecStart=/bin/true
SuccessAction=poweroff'
# the guard call removed from a watchdog
for f in usr/libexec/ga-recover usr/sbin/ga-mesh-watchdog; do   # ga-wifi-watchdog asks through ga-recover since #1282
  mkcopy; sed -i 's#ga-bootloader-guard#a-guard-that-is-gone#g' "$T/r/$OV/$f"   # every mention, comments included: the check reads the name
  o="$("$CHK" --root "$T/r" 2>&1)"; r=$?
  [[ $r -eq 1 && "$o" == *"${f##*/}"* ]] && ok "must-fail: the guard call removed from ${f##*/}" || bad "$f without the guard: rc=$r $o"
done
# only the CALLS removed: function body, path tests and comments stay, so the name is still in the file
for f in usr/libexec/ga-recover usr/sbin/ga-mesh-watchdog; do
  mkcopy; sed -i 's#ga-bootloader-guard active#ga-bootloader-guard status#' "$T/r/$OV/$f"
  o="$("$CHK" --root "$T/r" 2>&1)"; r=$?
  [[ $r -eq 1 && "$o" == *"${f##*/}"* ]] && ok "must-flag: ${f##*/} with the guard CALL removed but its name kept" || bad "${f##*/} call removed, name kept: rc=$r $o"
done
# a stale allow-list entry: the listed script has no reboot call any more
mkcopy; sed -i 's#systemctl reboot#true#' "$T/r/$OV/usr/sbin/ga-rauc-install"
o="$("$CHK" --root "$T/r" 2>&1)"; r=$?
[[ $r -eq 1 && "$o" == *"allow-list names"*"ga-rauc-install"* ]] && ok "must-fail: a stale allow-list entry" || bad "stale allow entry: rc=$r $o"
# an empty tree must not pass
mkdir -p "$T/empty"; o="$("$CHK" --root "$T/empty" 2>&1)"; r=$?
[[ $r -eq 2 ]] && ok "must-fail: an empty tree is exit 2, not a pass" || bad "empty tree: rc=$r"
echo "reboot_paths: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
