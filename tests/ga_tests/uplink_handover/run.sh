#!/bin/sh
# run.sh - host-side orchestrator for the device half of the uplink handover tests.
#
#   run.sh plan [gate|weekly]          the scenario table and the worst-case run time (reads scenarios.tsv + limits.sh)
#   run.sh run <ssh-target> [profile]  stage the suite on the device and launch it DETACHED (needs GA_HANDOVER_RUN=1)
#   run.sh collect <ssh-target>        read the latest results from the device
#   run.sh resume <ssh-target>         launch phase 2 of S7 (after the reboot)
# The device refuses (rc 2) unless it is marked bench=1 and on the staging fleet; this script adds
# no second opinion about that - the guard that matters runs ON the device (fault.sh guard).
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/limits.sh"
SSH="${GA_HANDOVER_SSH:-ssh}"
STATE_DIR="${GA_FAULT_STATE:-/mnt/data/ga-handover}"
# Where the suite is staged: the data partition, never /tmp (a 15 MB RAM disk).
# The run is DETACHED, so nothing removes it afterwards: the next stage replaces
# it and systemd-tmpfiles ages out what is left in /mnt/data/tmp.
REMOTE_DIR="${GA_TEST_REMOTE_DIR:-/mnt/data/tmp/ga_tests_handover}"

limit_of() {   # limit expression "FAILOVER+RETURN" -> seconds
    _sum=0
    for _n in $(printf '%s' "$1" | tr '+' ' '); do
        case "$_n" in
            FAILOVER) _v=$GA_HANDOVER_FAILOVER_LIMIT_S ;; RETURN) _v=$GA_HANDOVER_RETURN_LIMIT_S ;; ETH) _v=$GA_HANDOVER_ETH_LIMIT_S ;;
            RECOVER) _v=$GA_HANDOVER_RECOVER_LIMIT_S ;; BOOT) _v=$GA_HANDOVER_BOOT_LIMIT_S ;; NOFLAP) _v=$GA_HANDOVER_NOFLAP_S ;;
            BLIP) _v=$GA_HANDOVER_BLIP_S ;; TICKS) _v=$GA_HANDOVER_SETTLE_S ;; TWO_GAPS) _v=$(( GA_HANDOVER_TWO_GAPS_S + GA_HANDOVER_FAILOVER_LIMIT_S )) ;;
            *) echo "unknown limit name '$_n' in scenarios.tsv" >&2; return 1 ;;
        esac
        _sum=$((_sum + _v))
    done
    echo "$_sum"
}
cmd_plan() {
    _p="${1:-gate}"; _tot=0; _cnt=0
    unset GA_HANDOVER_NOFLAP_S; GA_HANDOVER_PROFILE="$_p"; . "$HERE/limits.sh"
    printf '%-4s %-7s %-6s %s\n' ID PROFILE WORST-S TITLE
    while IFS='	' read -r id prof title pre act exp lim proof clean hw; do
        [ "$id" = id ] && continue
        [ "$_p" = weekly ] || [ "$prof" = gate ] || continue
        _s=$(limit_of "$lim") || return 1
        printf '%-4s %-7s %-6s %s\n' "$id" "$prof" "$_s" "$title"
        printf '     precondition: %s\n     action:       %s\n     expected:     %s (limit %s = %ss)\n     proof:        %s\n     clean-up:     %s\n     hardware:     %s\n' "$pre" "$act" "$exp" "$lim" "$_s" "$proof" "$clean" "$hw"
        _tot=$((_tot + _s)); _cnt=$((_cnt + 1))
    done < "${GA_HANDOVER_TSV:-$HERE/scenarios.tsv}"
    [ "$_cnt" -gt 0 ] || { echo "plan: no scenario selected (fail closed)" >&2; return 1; }
    echo "profile $_p: $_cnt scenarios, worst case $((_tot / 60)) min (sum of the limits; a typical run is about 60 % of it)"
}
stage_and_start() {   # <target> <profile> <only>
    [ "${GA_HANDOVER_RUN:-0}" = 1 ] || { echo "refused: set GA_HANDOVER_RUN=1 - this cuts the device off its own network" >&2; return 2; }
    _top="$(cd "$HERE/../.." && pwd)"
    # host-only helper, sourced here: `plan` also runs on a device, without tests/lib
    . "$_top/lib/remote_dir.sh"
    ga_remote_dir_valid "$REMOTE_DIR" || return 2
    _state=$($SSH "$1" "$(ga_remote_prepare_cmd "$REMOTE_DIR" "$(ga_remote_token handover)")" | sed -n 's/^GA_DIR=//p' | head -1)
    [ "$_state" = ready ] || { ga_remote_dir_explain "$_state" "$REMOTE_DIR"; return 4; }
    tar -C "$_top" --owner=0 --group=0 --numeric-owner -cf - ga_tests/uplink_handover ga_tests/uplink_handover_device ga_tests/lib \
        | $SSH "$1" "tar -C $REMOTE_DIR -xf - && chmod 700 $REMOTE_DIR" || return 1
    $SSH "$1" "GA_HANDOVER_RUN=1 GA_HANDOVER_PROFILE='$2' GA_HANDOVER_ONLY='$3' GA_HANDOVER_PROFILE_A='${GA_HANDOVER_PROFILE_A:-}' GA_HANDOVER_PROFILE_B='${GA_HANDOVER_PROFILE_B:-}' GA_HANDOVER_FM_CMD='${GA_HANDOVER_FM_CMD:-}' sh $REMOTE_DIR/ga_tests/uplink_handover_device/test.sh"
}
case "${1:-}" in
    plan) shift; cmd_plan "$@" ;;
    run) shift; stage_and_start "${1:?ssh target}" "${2:-gate}" "${GA_HANDOVER_ONLY:-.}" ;;
    resume) shift; stage_and_start "${1:?ssh target}" "${GA_HANDOVER_PROFILE:-weekly}" "S7" ;;
    collect) shift; $SSH "${1:?ssh target}" "r=\$(cat $STATE_DIR/results/latest) && echo \"== \$r ==\" && cat $STATE_DIR/results/\$r/output.txt; cat $STATE_DIR/results/\$r/timing.jsonl 2>/dev/null; sh $STATE_DIR/bin/uplink_handover/fault.sh status" ;;
    *) sed -n '2,12p' "$0"; exit 1 ;;
esac
