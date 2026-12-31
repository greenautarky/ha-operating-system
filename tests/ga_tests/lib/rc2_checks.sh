#!/bin/sh
# rc2_checks.sh - the decisions of seven device checks that were red on a CORRECT BOSv1.6.3-rc2 device
# (K31, 2026-12-11), kept as functions so lib/rc2_checks_selftest.sh can feed each one a good input
# AND the defect it exists for. POSIX sh; sourced by the suites, never executed.

# JTD-10: what `systemctl show -p LogLevelMax --value` prints for the trail service. systemd prints the
# NUMBER (notice = 5), the unit file says `notice`. Exactly notice: a cap of warning would swallow the
# script's own warning-level alarms, info/debug/unset (-1) is the routine chatter the cap exists to stop.
ck_loglevel_is_notice() { [ "$1" = notice ] || [ "$1" = 5 ]; }

# PSD-01: the kernel's own "ramoops: using 0x<size>@0x<base>" line. dmesg is a 128 KiB ring that a
# kernel message flood overwrites (IOD-06 alone writes ~4,300 lines); the journal keeps the kernel
# lines of the whole boot, so both are read. ck_kernel_log is replaced by the selftest.
ck_kernel_log() { dmesg 2>/dev/null; journalctl -k -b --no-pager -o cat 2>/dev/null; }
# Both rot with uptime (the volatile journal is capped, too), so sysfs is read first: pstore names
# its registered backend, and ramoops writes the region it probed into its module parameters only
# AFTER a successful registration (fs/pstore/ram.c). Printed in the shape of the kernel's line.
ck_ramoops_sysfs() {
  _m="${GA_SYS_MODULE:-/sys/module}"
  [ "$(cat "$_m/pstore/parameters/backend" 2>/dev/null)" = ramoops ] || return 1
  _a="$(cat "$_m/ramoops/parameters/mem_address" 2>/dev/null)"; _z="$(cat "$_m/ramoops/parameters/mem_size" 2>/dev/null)"
  case "$_a" in ''|0|*[!0-9]*) return 1 ;; esac
  case "$_z" in ''|0|*[!0-9]*) return 1 ;; esac
  printf 'ramoops: using 0x%x@0x%x (sysfs: pstore backend=ramoops)\n' "$_z" "$_a"
}
ck_ramoops_line() { ck_ramoops_sysfs || ck_kernel_log | grep -m1 'ramoops: using 0x'; }
# ck_ramoops_window_ok <line>: 1 MiB, region inside the pinned window [0x10000000, 0x38000000)
ck_ramoops_window_ok() {
  _b="$(printf '%s\n' "$1" | sed -n 's/.*using 0x\([0-9a-f]*\)@0x\([0-9a-f]*\).*/\2/p')"
  _s="$(printf '%s\n' "$1" | sed -n 's/.*using 0x\([0-9a-f]*\)@0x\([0-9a-f]*\).*/\1/p')"
  [ -n "$_b" ] && [ -n "$_s" ] && [ $((0x$_s)) -eq 1048576 ] && [ $((0x$_b)) -ge $((0x10000000)) ] && [ $((0x$_b + 0x$_s)) -le $((0x38000000)) ]
}

# CFG-40: the env-builder reads the Loki credential sidecar from ga_manager's PINNED private data dir.
# 1.6.3 pins the slug (a glob over *_ga_manager would also match another add-on and the script runs as
# root, #1249): the check demands the sidecar name, the pinned slug, the use of gm_dir for it, and NO glob.
ck_env_builder_cred() { # <script file>
  grep -qx 'CRED_NAME=ga-fleet-loki.yaml' "$1" \
    && grep -qx 'GM_SLUG=99f1cad4_ga_manager' "$1" \
    && grep -qF 'c="$(gm_dir)/$CRED_NAME"' "$1" \
    && ! grep -qE '^[^#]*\*_ga_manager' "$1"
}

# FW-61: `nft list table inet ga_mesh_audit` on stdin. Nothing in it may DROP or divert a packet, and no
# verdict at all may be OURS. netbird 0.80 writes exactly two accept rules into every table that has a
# forward chain (journal: op=nft_register_rule comm="netbird"); they are recognised by their SHAPE and
# only those two are tolerated:
#   oifname "wt0" ct state established,related counter packets N bytes M accept
#   iifname "wt0" counter packets N bytes M accept
# (an accept ends this chain only and cannot drop; any other accept, any drop/reject/queue/jump/goto/return/
# NAT word, or a chain policy other than accept is flagged). Both chain policies must be accept; an absent
# table is red (an empty text holds no verdict and would pass).
ck_audit_no_drop() {
  _t="$(cat)"
  [ "$(printf '%s\n' "$_t" | grep -c 'policy accept;')" = 2 ] || return 1
  ! printf '%s\n' "$_t" \
    | grep -Ev '^[[:space:]]*(oifname "wt0" ct state established,related|iifname "wt0") counter packets [0-9]+ bytes [0-9]+ accept[[:space:]]*$' \
    | sed -e 's/policy accept;//' -e 's/ct status ! dnat//' -e 's/ct status & dnat == 0//' \
    | grep -Eqw 'accept|drop|reject|queue|jump|goto|return|dnat|snat|redirect|masquerade|notrack'
}

# OWN-08: stdin = the journal of ga-openstick-autoconnect since the test started. An ACTIVATION of the
# connection, not systemd's "Deactivated successfully." (contains "activated").
ck_unit_log_activation() { grep -qiE 'successfully activated|(^|[^a-z])activated'; }
# stdin = NetworkManager's journal since the test started; $1 = connection name
ck_nm_activated() { grep -qF "Activation: starting connection '$1'"; }

# EWD-05: a live network probe can come back non-clean for one call on a busy device. ck_eventually <tries>
# <sleep s> <command...>: true when the command succeeds on any try. A device whose alternative is really
# dead fails every try.
ck_eventually() {
  _n="$1"; _sl="$2"; shift 2; _i=1
  while [ "$_i" -le "$_n" ]; do
    "$@" && return 0
    [ "$_i" -lt "$_n" ] && sleep "$_sl"
    _i=$((_i + 1))
  done
  return 1
}
