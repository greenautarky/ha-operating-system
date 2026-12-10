#!/bin/sh
# fault.sh - inject ONE network fault on a bench device, with a dead-man's revert.
#
# The handover tests cut the device off its own network. A fault that is undone by
# the process that made it is undone by nobody when the SSH session dies, the laptop
# sleeps or the device reboots. So:
#
#   * every fault is recorded (kind, what to restore, deadline, boot id) in a file on
#     /mnt/data BEFORE it is applied;
#   * a systemd timer that polls those records every 30 s is installed and STARTED
#     before the fault is applied - arming refuses to apply anything if the timer is
#     not active;
#   * the poller reverts a fault whose deadline has passed, and (unless --keep-over-reboot)
#     any fault from an earlier boot at the first poll after the boot;
#   * the revert is idempotent and verified (it re-reads the state it restored).
# Nothing here depends on the process that armed the fault. Faults act on THIS device
# only (firewall chain, NetworkManager, tc) - never on the router, the hub or a peer.
#
# Usage (as root, on the device):
#   fault.sh guard                      refuse unless this is a marked bench device on staging
#   fault.sh arm <kind> <arg> [--ttl S] [--keep-over-reboot]
#   fault.sh revert [<id>|all]          fault.sh poll        fault.sh status
# Kinds:  block-egress <iface>  every packet leaving <iface> from its own address to anywhere
#                               outside its directly connected subnet is dropped (SSH on the LAN
#                               and the dongle path, which has its own address, are untouched)
#         ap-gone <profile>     pin the profile to a BSSID that does not exist and take it down
#         slow <iface>          tc netem delay 400 ms, 5 % loss (needs tc; rc 4 = cannot, SKIP)
#
# rc: 0 ok, 1 failed, 2 REFUSED (guard), 4 cannot inject on this device (a SKIP, never a pass)
set -u

STATE_DIR="${GA_FAULT_STATE:-/mnt/data/ga-handover}"
UNIT_DIR="${GA_FAULT_UNIT_DIR:-/etc/systemd/system}"
BENCH_MARK="${GA_FAULT_BENCH_MARK:-/mnt/data/ga-bench-device}"
SVC_DEFAULT="${GA_FAULT_SVC_DEFAULT:-/etc/ga-services.conf}"
SVC_OVERRIDE="${GA_FAULT_SVC_OVERRIDE:-/mnt/data/ga-services.conf}"
SVC_LIB="${GA_FAULT_SVC_LIB:-/usr/libexec/ga-services-conf.sh}"
IPT="${GA_FAULT_IPTABLES:-iptables}"
NMCLI="${GA_FAULT_NMCLI:-nmcli}"
IP="${GA_FAULT_IP:-ip}"
TC="${GA_FAULT_TC:-tc}"
SYSTEMCTL="${GA_FAULT_SYSTEMCTL:-systemctl}"
CHAIN=GA_HANDOVER
BOGUS_BSSID="02:00:00:00:00:01"      # locally administered, belongs to nobody
TTL_DEFAULT="${GA_HANDOVER_FAULT_TTL_S:-2700}"
SELF="$STATE_DIR/bin/ga-handover-fault"
say() { echo "fault: $*" >&2; }
now() { echo "${GA_FAULT_NOW:-$(date -u +%s)}"; }
boot_id() { echo "${GA_FAULT_BOOT_ID:-$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo unknown)}"; }

# ---- the guard ----------------------------------------------------------------
# A device is a bench device only when somebody said so, on it, in a file; and it is
# only allowed on the STAGING fleet. An absent GA_FLEET_ENV means production (ga-enroll
# ENV-FE-01), so absent is a refusal, not a default.
guard() {
    [ -f "$BENCH_MARK" ] && grep -qx 'bench=1' "$BENCH_MARK" 2>/dev/null \
        || { say "REFUSED: $BENCH_MARK with the line 'bench=1' is missing - this device is not marked as a bench device"; return 2; }
    GA_FLEET_ENV=""
    if [ -r "$SVC_LIB" ]; then
        # shellcheck disable=SC1090
        . "$SVC_LIB"; ga_load_services_conf "$SVC_DEFAULT" "$SVC_OVERRIDE" >/dev/null 2>&1
    else
        [ -f "$SVC_DEFAULT" ] && . "$SVC_DEFAULT"; [ -f "$SVC_OVERRIDE" ] && . "$SVC_OVERRIDE"
    fi
    [ "${GA_FLEET_ENV:-}" = staging ] \
        || { say "REFUSED: fleet env is '${GA_FLEET_ENV:-<absent = prod>}', not 'staging' - a device that reports to the production fleet manager is never a target"; return 2; }
    return 0
}

# ---- records ------------------------------------------------------------------
rec_get() { sed -n "s/^$2=//p" "$1" | head -1; }
rec_list() { ls "$STATE_DIR/armed" 2>/dev/null; }

install_revert_timer() {
    mkdir -p "$STATE_DIR/bin" "$UNIT_DIR" 2>/dev/null || return 1
    if [ "$(readlink -f "$0" 2>/dev/null)" != "$(readlink -f "$SELF" 2>/dev/null)" ]; then
        cp "$0" "$SELF" && chmod 0700 "$SELF" || return 1
    fi
    cat > "$UNIT_DIR/ga-handover-revert.service" <<UNIT
[Unit]
Description=Revert any uplink-handover test fault that is past its deadline
[Service]
Type=oneshot
ExecStart=$SELF poll
UNIT
    cat > "$UNIT_DIR/ga-handover-revert.timer" <<UNIT
[Unit]
Description=Dead-man switch of the uplink-handover test faults
[Timer]
OnBootSec=20
OnUnitActiveSec=30
AccuracySec=1s
[Install]
WantedBy=timers.target
UNIT
    $SYSTEMCTL daemon-reload >/dev/null 2>&1
    $SYSTEMCTL enable ga-handover-revert.timer >/dev/null 2>&1
    $SYSTEMCTL start ga-handover-revert.timer >/dev/null 2>&1
    $SYSTEMCTL is-active --quiet ga-handover-revert.timer
}
remove_revert_timer_if_idle() {
    [ -z "$(rec_list)" ] || return 0
    $SYSTEMCTL disable --now ga-handover-revert.timer >/dev/null 2>&1
    rm -f "$UNIT_DIR/ga-handover-revert.timer" "$UNIT_DIR/ga-handover-revert.service"
    $SYSTEMCTL daemon-reload >/dev/null 2>&1
}

# ---- the faults: apply / undo / verify the undo -------------------------------
iface_addr()   { $IP -4 -o addr show dev "$1" 2>/dev/null | sed -n 's/.* inet \([0-9.]*\)\/.*/\1/p' | head -1; }
iface_subnet() { $IP -4 -o route show dev "$1" scope link 2>/dev/null | sed -n 's/^\([0-9./]*\) .*/\1/p' | head -1; }

apply_block_egress() {
    _src=$(iface_addr "$1"); _net=$(iface_subnet "$1")
    [ -n "$_src" ] && [ -n "$_net" ] || { say "no address/subnet on $1 - nothing to block"; return 4; }
    $IPT -N $CHAIN 2>/dev/null
    $IPT -F $CHAIN || return 1
    $IPT -A $CHAIN -s "$_src" -d "$_net" -j RETURN || return 1
    $IPT -A $CHAIN -s "$_src" -j DROP || return 1
    $IPT -C OUTPUT -j $CHAIN 2>/dev/null || $IPT -I OUTPUT 1 -j $CHAIN || return 1
}
undo_block_egress() {
    while $IPT -D OUTPUT -j $CHAIN 2>/dev/null; do :; done
    $IPT -F $CHAIN 2>/dev/null; $IPT -X $CHAIN 2>/dev/null
    $IPT -S 2>/dev/null | grep -q -- "-j $CHAIN\|-N $CHAIN" && return 1
    return 0
}
apply_ap_gone() {
    _old=$($NMCLI -g 802-11-wireless.bssid connection show "$1" 2>/dev/null | head -1)
    [ -f "$2" ] && echo "saved=$_old" >> "$2"
    $NMCLI connection modify "$1" 802-11-wireless.bssid "$BOGUS_BSSID" || return 1
    $NMCLI connection down "$1" >/dev/null 2>&1
    return 0
}
undo_ap_gone() {   # $1 profile, $2 saved bssid ('' = was unset)
    $NMCLI connection modify "$1" 802-11-wireless.bssid "$2" || return 1
    [ "$($NMCLI -g 802-11-wireless.bssid connection show "$1" 2>/dev/null | head -1)" = "$2" ]
}
apply_slow() {
    command -v "$TC" >/dev/null 2>&1 || { say "tc not on this device - cannot slow the link"; return 4; }
    $TC qdisc replace dev "$1" root netem delay 400ms loss 5% || return 1
}
undo_slow() {
    command -v "$TC" >/dev/null 2>&1 || return 0
    $TC qdisc del dev "$1" root 2>/dev/null
    ! $TC qdisc show dev "$1" 2>/dev/null | grep -q netem
}

# ---- commands -----------------------------------------------------------------
cmd_arm() {
    guard || return $?
    kind="${1:-}"; arg="${2:-}"; [ "$#" -ge 2 ] && shift 2 || shift "$#"
    ttl="$TTL_DEFAULT"; keep=0
    while [ $# -gt 0 ]; do case "$1" in --ttl) ttl="$2"; shift 2 ;; --keep-over-reboot) keep=1; shift ;; *) say "unknown option $1"; return 1 ;; esac; done
    case "$kind" in block-egress|ap-gone|slow) ;; *) say "unknown kind '$kind'"; return 1 ;; esac
    [ -n "$arg" ] || { say "kind $kind needs its argument"; return 1; }
    case "$ttl" in ''|*[!0-9]*) say "ttl must be seconds"; return 1 ;; esac
    id="$kind.$(printf '%s' "$arg" | tr -c 'A-Za-z0-9' '_')"
    mkdir -p "$STATE_DIR/armed" || return 1; chmod 0700 "$STATE_DIR" 2>/dev/null
    rec="$STATE_DIR/armed/$id"
    [ -f "$rec" ] && { say "$id is already armed - revert it first"; return 1; }
    # 1. the record, 2. the dead-man timer, 3. ONLY THEN the fault
    printf 'kind=%s\narg=%s\ndeadline=%s\nboot=%s\nkeep=%s\nstate=armed\n' "$kind" "$arg" "$(( $(now) + ttl ))" "$(boot_id)" "$keep" > "$rec"
    if ! install_revert_timer; then
        say "REFUSED to apply: the revert timer is not active - a fault without a dead-man switch is never applied"
        rm -f "$rec"; remove_revert_timer_if_idle; return 1
    fi
    case "$kind" in
        block-egress) apply_block_egress "$arg" ;;
        ap-gone)      apply_ap_gone "$arg" "$rec" ;;
        slow)         apply_slow "$arg" ;;
    esac; _ar=$?
    if [ "$_ar" -ne 0 ]; then say "applying $id failed (rc $_ar) - reverting at once"; revert_one "$id" >/dev/null 2>&1; return "$_ar"; fi
    sed -i 's/^state=armed/state=applied/' "$rec"
    say "armed $id: reverts by itself at $(rec_get "$rec" deadline) (deadline), keep-over-reboot=$keep"
    echo "$id"
}

revert_one() {
    id="$1"; rec="$STATE_DIR/armed/$id"; [ -f "$rec" ] || return 0
    kind=$(rec_get "$rec" kind); arg=$(rec_get "$rec" arg); _rc=0
    case "$kind" in
        block-egress) undo_block_egress || _rc=1 ;;
        ap-gone)      undo_ap_gone "$arg" "$(rec_get "$rec" saved)" || _rc=1 ;;
        slow)         undo_slow "$arg" || _rc=1 ;;
    esac
    if [ "$_rc" -eq 0 ]; then rm -f "$rec"; say "reverted $id (verified)"; else say "REVERT of $id NOT verified - record kept, the next poll retries"; fi
    return "$_rc"
}
cmd_revert() {
    [ "${1:-all}" = all ] && set -- $(rec_list)
    _rc=0; for _i in "$@"; do revert_one "$_i" || _rc=1; done
    remove_revert_timer_if_idle; return "$_rc"
}
cmd_poll() {   # run by the timer: no guard here, it only ever undoes
    _n=$(now); _b=$(boot_id); _rc=0
    for _i in $(rec_list); do
        _r="$STATE_DIR/armed/$_i"
        _dl=$(rec_get "$_r" deadline); _rb=$(rec_get "$_r" boot); _k=$(rec_get "$_r" keep)
        case "$_dl" in ''|*[!0-9]*) _dl=0 ;; esac
        if [ "$_n" -ge "$_dl" ]; then say "deadline passed for $_i"; revert_one "$_i" || _rc=1
        elif [ "$_rb" != "$_b" ] && [ "$_k" != 1 ]; then say "$_i is from an earlier boot"; revert_one "$_i" || _rc=1
        fi
    done
    remove_revert_timer_if_idle; return "$_rc"
}
cmd_status() {
    for _i in $(rec_list); do echo "armed: $_i deadline=$(rec_get "$STATE_DIR/armed/$_i" deadline) keep=$(rec_get "$STATE_DIR/armed/$_i" keep)"; done
    [ -n "$(rec_list)" ] || echo "no fault armed"
    $SYSTEMCTL is-active ga-handover-revert.timer 2>/dev/null || true
}

case "${1:-}" in
    guard)  guard; exit $? ;;
    arm)    shift; cmd_arm "$@"; exit $? ;;
    revert) shift; cmd_revert "$@"; exit $? ;;
    poll)   cmd_poll; exit $? ;;
    status) cmd_status; exit 0 ;;
    *) sed -n '2,30p' "$0"; exit 1 ;;
esac
