#!/usr/bin/env bash
# =============================================================================
# selftest.sh — ga-bootloader-guard and the reboot paths that ask it (Odoo #1277, ADR-0047)
# =============================================================================
# The RAUC hook keeps /mnt/data/ga-bootloader-unverified after exit 14. This proves what
# reads it (the LIVE files):
#   ga-bootloader-guard   none / active / stale; an unreadable boot id and a marker without a
#                         boot id count as ACTIVE (nothing proves them stale); `age`
#   ga-wifi-watchdog      asks the guard BEFORE it writes the reboot ledger and before
#                         `systemctl reboot` (structure; the mesh watchdog's reboot stage is
#                         driven functionally in tests/ga_tests/mesh_watchdog, MWD-90..93)
#   ga-rauc-install       refuses a new install while the marker is active and young, and does not
#                         start a second round after a failed one (tests/ga_tests/ota_resume,
#                         OTAR-D16..D18; here: structure only)
#   mutations             guard call removed / moved after the reboot / state logic inverted
# NOT covered by design (docs/RAUC-SLOTS.md): the hardware watchdog, power loss, and
# ga-storage-watchdog withholding its WATCHDOG=1 ping.
# -----------------------------------------------------------------------------
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
OV="$ROOT/buildroot-external/rootfs-overlay/usr"
G="$OV/libexec/ga-bootloader-guard"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok(){ pass=$((pass+1)); echo "  ok    $*"; }
bad(){ fail=$((fail+1)); echo "  FAIL  $*"; }

[[ -x "$G" ]] || { echo "FATAL: $G missing or not executable - the reboot guard would be blind (and fail open)"; exit 1; }
printf 'boot-A\n' > "$T/bootid"
g() { GA_BL_MARKER="$T/m" GA_BL_BOOT_ID="${BID:-$T/bootid}" sh "$G" "$@"; }
expect() {  # <label> <want state> [marker content or -ABSENT-]
  if [[ "$3" == -ABSENT- ]]; then rm -f "$T/m"; else printf '%b' "$3" > "$T/m"; fi
  local st; st="$(g state)"; g active > "$T/out" 2>&1; local rc=$?
  local want_rc=1; [[ "$2" == active ]] && want_rc=0
  [[ "$st" == "$2" && $rc -eq $want_rc ]] && ok "$1 -> $2 (active rc=$rc)" || bad "$1: state '$st' rc=$rc, wanted $2"
}
expect "no marker" none -ABSENT-
expect "marker of this boot" active 'boot_id=boot-A\nsince=100\n'
expect "marker of an earlier boot (power cut, device booted since)" stale 'boot_id=boot-OLD\nsince=100\n'
expect "marker without a boot id (cannot be proven stale)" active 'since=100\n'
expect "empty marker file" active ''
BID="$T/nope" expect "boot id unreadable (cannot be proven stale)" active 'boot_id=boot-OLD\nsince=100\n'
unset BID
printf 'boot_id=boot-A\nsince=%s\n' "$(( $(date +%s) - 120 ))" > "$T/m"
a="$(g age)"; [[ "$a" =~ ^(119|12[0-3])$ ]] && ok "age = seconds since the marker was set ($a)" || bad "age: '$a'"
reason="$(g active)"; [[ "$reason" == *"not verified"* ]] && ok "the reason names the unverified write" || bad "reason text: $reason"
rm -f "$T/m"; [[ -z "$(g age)" ]] && ok "age without a marker is empty" || bad "age without marker: $(g age)"

echo "== the reboot paths"
WIFI="$OV/sbin/ga-wifi-watchdog"; MESH="$OV/sbin/ga-mesh-watchdog"; INST="$OV/sbin/ga-rauc-install"
# order inside ga-wifi-watchdog: guard call, then the ledger write, then systemctl reboot
order_wifi() {  # <file> -> 0 when guard < ledger write < systemctl reboot (first occurrence each)
  local gl ll rl
  gl="$(grep -n 'ga-bootloader-guard} active' "$1" | head -1 | cut -d: -f1)"
  ll="$(grep -n "printf '%s\\\\n' \"\$now\" >> \"\$REBOOT_LEDGER\"" "$1" | head -1 | cut -d: -f1)"
  rl="$(grep -n '^    systemctl reboot' "$1" | head -1 | cut -d: -f1)"
  [[ -n "$gl" && -n "$ll" && -n "$rl" && "$gl" -lt "$ll" && "$ll" -lt "$rl" ]] || return 1
  held="$(grep -A1 'reboot-held-bootloader' "$1")"
  [[ "$held" == *"return 0"* ]]
}
order_wifi "$WIFI" && ok "ga-wifi-watchdog: guard < reboot ledger write < systemctl reboot" || bad "ga-wifi-watchdog does not ask the guard before it reboots"
order_mesh() {
  local gl ll
  gl="$(grep -n 'ga-bootloader-guard} active' "$1" | head -1 | cut -d: -f1)"
  ll="$(grep -n 'printf .%s\\n. "\$NOW" >> "\$REBOOT_LEDGER"' "$1" | head -1 | cut -d: -f1)"
  [[ -n "$gl" && -n "$ll" && "$gl" -lt "$ll" ]]
}
order_mesh "$MESH" && ok "ga-mesh-watchdog: guard < reboot ledger write" || bad "ga-mesh-watchdog does not ask the guard before its reboot stage"
grep -q 'GA_BOOTLOADER_GUARD_BIN:-/usr/libexec/ga-bootloader-guard' "$WIFI" "$MESH" "$INST" 2> /dev/null \
  && ok "the three callers use the shipped path /usr/libexec/ga-bootloader-guard by default" || bad "default guard path differs"
n="$(grep -c 'ga-bootloader-guard' "$INST")"; [[ "$n" -ge 1 ]] && grep -q 'bootloader_open' "$INST" && ok "ga-rauc-install asks the guard" || bad "ga-rauc-install does not ask the guard"

echo "== mutations (each must be caught)"
mut() {  # <label> <file> <sed> <check: wifi|mesh|state>
  local f="$T/mut.sh"
  sed -E "$3" "$2" > "$f"
  if cmp -s "$2" "$f"; then bad "mutation $1: pattern not found (dead)"; return; fi
  case "$4" in
    wifi) order_wifi "$f" && bad "mutation $1 NOT caught" || ok "mutation $1: caught" ;;
    mesh) order_mesh "$f" && bad "mutation $1 NOT caught" || ok "mutation $1: caught" ;;
    state) printf 'boot_id=boot-OLD\nsince=1\n' > "$T/m"
           r="$(GA_BL_MARKER="$T/m" GA_BL_BOOT_ID="$T/bootid" sh "$f" state)"
           [[ "$r" == stale ]] && bad "mutation $1 NOT caught" || ok "mutation $1: caught ($r)" ;;
    state2) printf 'boot_id=boot-OLD\nsince=1\n' > "$T/m"
            r="$(GA_BL_MARKER="$T/m" GA_BL_BOOT_ID="$T/nope" sh "$f" state)"
            [[ "$r" == active ]] && bad "mutation $1 NOT caught" || ok "mutation $1: caught ($r)" ;;
  esac
}
mut wifi-guard-removed "$WIFI" 's/ga-bootloader-guard\} active/true}/' wifi
mut wifi-guard-does-not-return "$WIFI" '/reboot-held-bootloader/{n;s/return 0/true/}' wifi
mut mesh-guard-removed "$MESH" 's/ga-bootloader-guard\} active/true}/' mesh
mut guard-stale-always-active "$G" 's/\[ "\$_mb" != "\$_cb" \]/false/' state
mut guard-compares-nothing "$G" 's/\[ -n "\$_cb" \] \&\& //' state2

echo "bootloader_guard: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
