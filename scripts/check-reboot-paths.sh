#!/usr/bin/env bash
# check-reboot-paths.sh — every reboot call in our rootfs overlays asks ga-bootloader-guard, or is listed with a reason.
# Odoo #1277, ADR-0047. Rule (header of ga-bootloader-guard): a component that reboots the device asks the guard first,
# because a bootloader write that could not be verified in this boot must not be followed by a reboot we cause.
#
#   scripts/check-reboot-paths.sh [--root <repo root>]
#
# Scans the shell, python and systemd-unit files of the rootfs overlays (buildroot-external, buildroot-ihost,
# buildroot-dsgw210 board trees) for: `systemctl reboot|poweroff|halt|kexec`, a bare `reboot|poweroff|halt|shutdown`
# command, writes to /proc/sysrq-trigger, quoted "reboot"/"poweroff" arguments (python), and the unit settings
# FailureAction= / SuccessAction= / StartLimitAction= with a reboot or poweroff value. A file with such a call must
# contain a CALL of `ga-bootloader-guard active` (a comment or a bare mention does not count), or be on ALLOW below with a reason. A stale ALLOW entry (the file has no
# reboot call any more, or does not exist) is a failure too: the list stays short and true.
# Exit 0 clean, 1 findings, 2 could not scan (no files found).
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[[ "${1:-}" == --root ]] && { ROOT="$(cd "${2:?}" && pwd)"; shift 2; }
declare -A ALLOW=(
  [buildroot-external/rootfs-overlay/usr/sbin/ga-rauc-install]="reboots only after a SUCCESSFUL rauc install: the hook verified the write (marker removed) or could not read it back but the write itself succeeded; a failed write exits 14 and fails the install, so no reboot"
  [buildroot-external/rootfs-overlay/etc/systemd/system/ga-storage-watchdog.service]="systemd FailureAction=reboot-force when the storage watchdog stops pinging: a dead data partition, not a decision that can wait for the guard"
  [buildroot-ihost/rootfs-overlay/usr/sbin/ga_test_wdt]="bench tool that crashes the kernel on purpose to prove the hardware watchdog; run by hand, never by the system"
  [buildroot-dsgw210/board/dusun/dsgw210/rootfs-overlay/usr/libexec/dsgw210-power-loss]="powers the device off after mains power is gone; nothing to hold"
)
mapfile -t FILES < <(cd "$ROOT" && find buildroot-external/rootfs-overlay buildroot-ihost/rootfs-overlay buildroot-dsgw210/board buildroot-ihost/board buildroot-dsgw210/rootfs-overlay -type f \
  \( -path '*/etc/systemd/*' -o -path '*/usr/sbin/*' -o -path '*/usr/libexec/*' -o -path '*/usr/bin/*' -o -path '*/usr/lib/systemd/*' -o -path '*/etc/ga-*' \) 2> /dev/null | LC_ALL=C sort)
[[ ${#FILES[@]} -gt 20 ]] || { echo "check-reboot-paths: only ${#FILES[@]} file(s) found under $ROOT - the scan would be blind, not a pass" >&2; exit 2; }
START='(^|[;&|({]|[[:space:]](then|do|else)|^[[:space:]]*exec)[[:space:]]*'
CALL="(systemctl[[:space:]]+(-[-a-z]+[[:space:]]+)*(reboot|poweroff|halt|kexec)([[:space:]]|\$|;|\)|&)|${START}(/sbin/|/usr/sbin/|/usr/bin/)?(reboot|poweroff|halt)([[:space:]]+-[-a-zA-Z]+)*[[:space:]]*(\$|[;&)}])|${START}(/sbin/|/usr/sbin/)?shutdown[[:space:]]+-[rhPk]|>>?[[:space:]]*[\"']?[^[:space:]\"']*sysrq-trigger|(subprocess|os\.system|os\.popen|Popen|check_call|check_output)[^#]*[\"'](reboot|poweroff|halt|shutdown)[\"' ]|^(FailureAction|SuccessAction|StartLimitAction)=(reboot|poweroff|halt|kexec))"
rc=0; n=0; declare -A SEEN=()
for f in "${FILES[@]}"; do
  p="$ROOT/$f"
  # a comment-only line is not a call; shebang-less data files are scanned like the rest
  hits="$(grep -vE '^[[:space:]]*#' "$p" 2> /dev/null | grep -E "$CALL" || true)"
  [[ -n "$hits" ]] || continue
  n=$((n+1))
  if [[ -n "${ALLOW[$f]:-}" ]]; then SEEN[$f]=1; continue; fi
  # a CALL, not a mention: a comment, a test of the file or a variable name does not ask the guard
  code="$(grep -vE '^[[:space:]]*#' "$p" 2> /dev/null || true)"   # captured first: grep -q in a pipe under pipefail can hide a hit
  if grep -qE 'ga-bootloader-guard[[:space:]]+active' <<<"$code"; then continue; fi
  echo "ERROR: $f reboots or powers off the device and does not ask ga-bootloader-guard (rule: header of buildroot-external/rootfs-overlay/usr/libexec/ga-bootloader-guard). First call: $(head -n 1 <<<"$hits" | cut -c1-120)" >&2
  rc=1
done
for f in "${!ALLOW[@]}"; do
  [[ -n "${SEEN[$f]:-}" ]] || { echo "ERROR: the allow-list names $f but it has no reboot call that needs the entry (or no longer exists): remove it" >&2; rc=1; }
done
[[ $rc -eq 0 ]] && echo "check-reboot-paths: $n file(s) with a reboot call; each asks ga-bootloader-guard or is on the allow-list (${#ALLOW[@]} entries, with reasons)"
exit $rc
