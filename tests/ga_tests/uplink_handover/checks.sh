#!/bin/sh
# checks.sh - the "after every switch" checks (scenario 8), shared by the host
# part (world.sh) and the device part. POSIX sh.
#
# Each check returns 0 = holds, 1 = does not hold, 3 = cannot be judged (SKIP:
# never a PASS), and sets CHK_WHY. A check that inspected NOTHING returns 1: an
# empty log, an empty status or an empty name list is a broken probe, not a
# healthy device (rule 9: coverage, not exit code).
CHK_WHY=""

# DNS really works on the new path: at least CHK_DNS_MIN of the names resolve.
# $1 = resolver command (word list; receives the name as its last argument and
#      must exit 0 with a non-empty stdout when it resolves), $2.. = names.
# The K10 case of 2026-12-09: github.com resolved, relay.netbird.io did not.
chk_dns() {
    _res="$1"; shift
    [ "$#" -gt 0 ] || { CHK_WHY="no names to resolve - nothing inspected"; return 1; }
    _ok=0; _bad=""; _n=0
    for _h in "$@"; do
        _n=$((_n + 1))
        if _o=$($_res "$_h" 2>/dev/null) && [ -n "$_o" ]; then _ok=$((_ok + 1)); else _bad="$_bad $_h"; fi
    done
    [ "$_ok" -ge "${CHK_DNS_MIN:-$#}" ] && { CHK_WHY="$_ok/$_n names resolve"; return 0; }
    CHK_WHY="$_ok/$_n names resolve, failing:$_bad"; return 1
}

# The mesh really works, not merely "connected": management AND signal AND at
# least one relay or one connected peer. stdin = `netbird status --json`.
# The ladder's own mesh_connected() stops at management+signal; K10 sat 20 min
# with both up and zero relays (Odoo #2228, 2026-12-09). The relays object is
# verified on K10 (relays.total/available); peers.connected is the netbird 0.80
# schema and is the one field to confirm on the first device run.
chk_mesh_deep() {
    _j=$(cat); [ -n "$_j" ] || { CHK_WHY="empty netbird status - nothing inspected"; return 1; }
    printf '%s' "$_j" | jq -e . >/dev/null 2>&1 || { CHK_WHY="netbird status is not JSON"; return 1; }
    _m=$(printf '%s' "$_j" | jq -r '.management.connected // .management // false' 2>/dev/null)
    _s=$(printf '%s' "$_j" | jq -r '.signal.connected // .signal // false' 2>/dev/null)
    _r=$(printf '%s' "$_j" | jq -r '(.relays.available // 0)' 2>/dev/null)
    _p=$(printf '%s' "$_j" | jq -r '(.peers.connected // ([.peers.details[]? | select(.status=="Connected")] | length) // 0)' 2>/dev/null)
    case "$_r" in ''|*[!0-9]*) _r=0 ;; esac; case "$_p" in ''|*[!0-9]*) _p=0 ;; esac
    CHK_WHY="management=$_m signal=$_s relays_available=$_r peers_connected=$_p"
    [ "$_m" = true ] && [ "$_s" = true ] && { [ "$_r" -ge 1 ] || [ "$_p" -ge 1 ]; }
}

# The fleet manager sees the device. The fm is reached from the orchestrating
# host, never from here: GA_HANDOVER_FM_CMD is a command that exits 0 when the
# fm's last-seen for this device is fresh. Not set = cannot be judged = SKIP.
chk_fm_sees() {
    [ -n "${GA_HANDOVER_FM_CMD:-}" ] || { CHK_WHY="GA_HANDOVER_FM_CMD not set - the fm was not asked"; return 3; }
    if sh -c "$GA_HANDOVER_FM_CMD" >/dev/null 2>&1; then CHK_WHY="fm last-seen fresh"; return 0; fi
    CHK_WHY="fm does not see the device"; return 1
}

# The switch is in the log exactly once. $1 = file of ladder log lines of the
# window, $2 = from, $3 = to. Read the journal by TAG (-t ga-uplink-ladder), never
# by unit: -u drops lines logged from the timer's cgroup (K10, 2026-12-09).
chk_switch_once() {
    [ -s "$1" ] || { CHK_WHY="no ladder log lines in the window - nothing inspected"; return 1; }
    _n=$(grep -c "SWITCH seq=[0-9]* from=$2 to=$3 " "$1" 2>/dev/null || true)
    CHK_WHY="SWITCH $2 -> $3 logged $_n time(s)"
    [ "$_n" = 1 ]
}

# The seq numbers of the switch history never repeat (a switch written twice).
chk_seq_unique() {
    [ -s "$1" ] || { CHK_WHY="empty switch history - nothing inspected"; return 1; }
    _d=$(jq -r '.seq' "$1" 2>/dev/null | sort | uniq -d | head -1)
    CHK_WHY="duplicate seq: ${_d:-none}"
    [ -z "$_d" ]
}
