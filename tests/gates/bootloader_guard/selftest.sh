#!/usr/bin/env bash
# =============================================================================
# selftest.sh — ga-bootloader-guard and the reboot paths that ask it (Odoo #1277, ADR-0047)
# =============================================================================
# The RAUC hook keeps /mnt/data/ga-bootloader-unverified after exit 14. This proves what reads it:
#   ga-bootloader-guard   none / active / stale; an unreadable boot id and a marker without a
#                         boot id count as ACTIVE (nothing proves them stale); `age`
#   ga-recover            (the one place ga-wifi-watchdog and the uplink ladder reboot through, #1282) DRIVEN as a
#                         script (stub systemctl/busctl/sync, scratch state): with a marker of this boot it does not
#                         call `systemctl reboot` and writes no ledger line; without a marker and with a marker of an
#                         earlier boot it reboots once
#   ga-mesh-watchdog      driven in tests/ga_tests/mesh_watchdog (MWD-90..93)
#   ga-rauc-install       lockout and second round: tests/ga_tests/ota_resume (OTAR-D16..D18)
#   production            none of the scripts takes the marker, the boot id or the guard's path from the
#                         environment: this gate (like the others) runs COPIES with the literals replaced
#   mutations             guard call removed / does not hold / state logic inverted / boot id ignored
# Not covered by design (docs/RAUC-SLOTS.md): reboots that do not ask the guard.
# -----------------------------------------------------------------------------
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
OV="$ROOT/buildroot-external/rootfs-overlay/usr"
G="$OV/libexec/ga-bootloader-guard"
WIFI="$OV/libexec/ga-recover"; MESH="$OV/sbin/ga-mesh-watchdog"; INST="$OV/sbin/ga-rauc-install"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok(){ pass=$((pass+1)); echo "  ok    $*"; }
bad(){ fail=$((fail+1)); echo "  FAIL  $*"; }

[[ -x "$G" ]] || { echo "FATAL: $G missing or not executable - the reboot guard would be blind (and fail open)"; exit 1; }

echo "== production: no environment seams"
seams="$(grep -n 'GA_BL_\|GA_BOOTLOADER_GUARD' "$G" "$WIFI" "$MESH" "$INST" || true)"
[[ -z "$seams" ]] && ok "the guard, both watchdogs and ga-rauc-install read no GA_BL_* / GA_BOOTLOADER_GUARD_* variable" || bad "an environment seam is back: $seams"
[[ "$(grep -c '^M=/mnt/data/ga-bootloader-unverified$' "$G")" == 1 && "$(grep -c '^B=/proc/sys/kernel/random/boot_id$' "$G")" == 1 ]] && ok "the guard's marker and boot-id paths are literals (the copies below replace exactly these lines)" || bad "guard literals changed"
for f in "$WIFI" "$MESH"; do
  [[ "$(grep -c '/usr/libexec/ga-bootloader-guard active' "$f")" == 1 ]] && ok "$(basename "$f") calls /usr/libexec/ga-bootloader-guard (a literal path)" || bad "$(basename "$f") guard call is not one literal"
done

# a guard copy with the marker and boot-id paths replaced
mkguard() {  # <marker> <bootid file> -> $T/guard
  sed -e "s#^M=.*#M=$1#" -e "s#^B=.*#B=$2#" "$G" > "$T/guard"; chmod +x "$T/guard"
}
printf 'boot-A\n' > "$T/bootid"
g() { sh "$T/guard" "$@"; }
expect() {  # <label> <want state> [marker content or -ABSENT-] [boot id file]
  mkguard "$T/m" "${4:-$T/bootid}"
  if [[ "$3" == -ABSENT- ]]; then rm -f "$T/m"; else printf '%b' "$3" > "$T/m"; fi
  local st; st="$(g state)"; g active > "$T/out" 2>&1; local rc=$?
  local want_rc=1; [[ "$2" == active ]] && want_rc=0
  [[ "$st" == "$2" && $rc -eq $want_rc ]] && ok "$1 -> $2 (active rc=$rc)" || bad "$1: state '$st' rc=$rc, wanted $2"
}
echo "== ga-bootloader-guard"
expect "no marker" none -ABSENT-
expect "marker of this boot" active 'boot_id=boot-A\nsince=100\n'
expect "marker of an earlier boot (power cut, device booted since)" stale 'boot_id=boot-OLD\nsince=100\n'
expect "marker without a boot id (cannot be proven stale)" active 'since=100\n'
expect "empty marker file" active ''
expect "boot id unreadable (cannot be proven stale)" active 'boot_id=boot-OLD\nsince=100\n' "$T/nope"
mkguard "$T/m" "$T/bootid"
printf 'boot_id=boot-A\nsince=%s\n' "$(( $(date +%s) - 120 ))" > "$T/m"
a="$(g age)"; [[ "$a" =~ ^(119|12[0-3])$ ]] && ok "age = seconds since the marker was set ($a)" || bad "age: '$a'"
reason="$(g active)"; [[ "$reason" == *"not verified"* ]] && ok "the reason names the unverified write" || bad "reason text: $reason"
rm -f "$T/m"; [[ -z "$(g age)" ]] && ok "age without a marker is empty" || bad "age without marker: $(g age)"

echo "== ga-recover, driven (the reboot of ga-wifi-watchdog and of the uplink ladder)"
# a copy of the live script with the two literals replaced (the guard, the time-server marker); every other path has its own seam
W="$T/rec"; mkdir -p "$W/bin" "$W/run" "$W/data" "$W/gm"
printf '#!/bin/sh\necho "systemctl $*" >> "%s/calls"\n' "$W" > "$W/bin/systemctl"
printf '#!/bin/sh\necho "s \\"idle\\""\n' > "$W/bin/busctl"; printf '#!/bin/sh\nexit 0\n' > "$W/bin/sync"; printf '#!/bin/sh\nexit 0\n' > "$W/bin/logger"
printf '#!/bin/sh\nexit 0\n' > "$W/wdlog"; chmod +x "$W"/bin/* "$W/wdlog"
: > "$W/timesync"
wifi_copy() {  # <script> -> $W/wd
  sed -e "s#/usr/libexec/ga-bootloader-guard#$T/guard#g" -e "s#^CLOCK_SET=.*#CLOCK_SET=$W/timesync#" "$1" > "$W/wd"
}
wifi_run() {  # <label> <marker content|-ABSENT-> <want reboots> <want ledger lines> <want exit code>
  rm -f "$W/calls" "$W/data/.ga-wifi-recover-reboots"; rm -rf "$W/run"; mkdir -p "$W/run"; : > "$W/calls"
  mkguard "$T/m" "$T/bootid"; [[ -n "${NOGUARD:-}" ]] && rm -f "$T/guard"
  if [[ "$2" == -ABSENT- ]]; then rm -f "$T/m"; else printf '%b' "$2" > "$T/m"; fi
  local out; out="$(PATH="$W/bin:$PATH" GA_RECOVER_RUN="$W/run" GA_RECOVER_DATA="$W/data" GA_RECOVER_UPTIME=/proc/uptime GA_RECOVER_LAST_ACTION="$W/run/last" \
      GA_WDLOG_BIN="$W/wdlog" GA_GM_DATA_DIR="$W/gm" GA_RECOVER_CONF="$W/none" GA_SERVICES_CONF_LIB="$OV/libexec/ga-services-conf.sh" \
      sh "$W/wd" act wifi-watchdog reboot "degraded link" 2>&1)"; local rc=$?
  local nrb nl; nrb="$(grep -c 'systemctl reboot' "$W/calls")"; nl="$([[ -f "$W/data/.ga-wifi-recover-reboots" ]] && grep -c . "$W/data/.ga-wifi-recover-reboots" || echo 0)"
  [[ $rc -eq $5 && "$nrb" == "$3" && "$nl" == "$4" ]] && ok "$1: reboots=$nrb ledger=$nl rc=$rc" || bad "$1: rc=$rc (want $5) reboots=$nrb (want $3) ledger=$nl (want $4) :: ${out: -200}"
  WIFI_OUT="$out"
}
wifi_copy "$WIFI"
wifi_run "no marker: the degraded link goes to the one reboot" -ABSENT- 1 1 0
wifi_run "marker of an EARLIER boot: the one reboot" 'boot_id=boot-OLD\nsince=1\n' 1 1 0
wifi_run "marker of THIS boot: held - no reboot, no ledger line" 'boot_id=boot-A\nsince=1\n' 0 0 3
[[ "$WIFI_OUT" == *"no automatic reboot"*"not verified"* ]] && ok "the hold says why" || bad "hold text: ${WIFI_OUT: -200}"
NOGUARD=1 wifi_run "no guard script on the system (before #1351): reboots as before" 'boot_id=boot-A\nsince=1\n' 1 1 0

echo "== mutations (each must be caught)"
mutw() {  # <label> <sed on the live ga-recover>
  sed -E "$2" "$WIFI" > "$T/wifi.m"
  if cmp -s "$WIFI" "$T/wifi.m"; then bad "mutation $1: pattern not found (dead)"; return; fi
  wifi_copy "$T/wifi.m"
  rm -f "$W/calls" "$W/data/.ga-wifi-recover-reboots"; rm -rf "$W/run"; mkdir -p "$W/run"; : > "$W/calls"
  mkguard "$T/m" "$T/bootid"; printf 'boot_id=boot-A\nsince=1\n' > "$T/m"
  PATH="$W/bin:$PATH" GA_RECOVER_RUN="$W/run" GA_RECOVER_DATA="$W/data" GA_RECOVER_UPTIME=/proc/uptime GA_RECOVER_LAST_ACTION="$W/run/last" \
      GA_WDLOG_BIN="$W/wdlog" GA_GM_DATA_DIR="$W/gm" GA_RECOVER_CONF="$W/none" GA_SERVICES_CONF_LIB="$OV/libexec/ga-services-conf.sh" \
      sh "$W/wd" act wifi-watchdog reboot "degraded link" > /dev/null 2>&1
  [[ "$(grep -c 'systemctl reboot' "$W/calls")" == 0 ]] && bad "mutation $1 NOT caught (it still holds)" || ok "mutation $1: caught (the device rebooted under an active marker)"
}
mutw guard-not-asked 's#/usr/libexec/ga-bootloader-guard active#false#'
mutw guard-result-ignored 's#guard_active \&\& #false \&\& #g'   # both looks: before the record and right before the reboot
mutg() {  # <label> <sed on the guard> <state check: stale-must-stay-stale | unreadable-must-be-active | this-boot-must-be-active>
  sed -E "$2" "$G" > "$T/guard.m"
  if cmp -s "$G" "$T/guard.m"; then bad "mutation $1: dead"; return; fi
  sed -e "s#^M=.*#M=$T/m#" -e "s#^B=.*#B=${4:-$T/bootid}#" "$T/guard.m" > "$T/guard.mm"
  case "$3" in
    thisboot) printf 'boot_id=boot-A\nsince=1\n' > "$T/m"; r="$(sh "$T/guard.mm" state)"; [[ "$r" == active ]] && bad "mutation $1 NOT caught" || ok "mutation $1: caught (this boot reads '$r')" ;;
    unreadable) printf 'boot_id=boot-OLD\nsince=1\n' > "$T/m"; r="$(sh "$T/guard.mm" state)"; [[ "$r" == active ]] && bad "mutation $1 NOT caught" || ok "mutation $1: caught (unreadable boot id reads '$r')" ;;
    stale) printf 'boot_id=boot-OLD\nsince=1\n' > "$T/m"; r="$(sh "$T/guard.mm" state)"; [[ "$r" == stale ]] && bad "mutation $1 NOT caught" || ok "mutation $1: caught (an earlier boot reads '$r')" ;;
  esac
}
mutg stale-always-active 's/\[ "\$_mb" != "\$_cb" \]/false/' stale
mutg boot-id-ignored-when-unreadable 's/\[ -n "\$_cb" \] && //' unreadable "$T/nope"
mutg stale-never-reported 's/echo stale/echo active/' stale
mutg this-boot-reads-stale 's/\[ "\$_mb" != "\$_cb" \]/true/' thisboot

echo "bootloader_guard: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
