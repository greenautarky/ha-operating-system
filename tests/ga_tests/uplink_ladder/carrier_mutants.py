#!/usr/bin/env python3
"""Mutants of the carrier logic of ga-uplink-ladder (Odoo #2373 review): each guard is broken ONCE in a copy of the live script and the
SPEED/CARRIER checks of test.sh (GA_T_ONLY=1) must turn exactly the named check red, while the live script is green on all of them.
A mutant that no longer applies (its target text moved) FAILS: a guard test that cannot be broken is not a test (rules 6, 50, 51)."""
import os, re, subprocess, sys, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
LADDER = os.environ.get("LADDER") or os.path.abspath(os.path.join(HERE, "../../../buildroot-external/rootfs-overlay/usr/sbin/ga-uplink-ladder"))
MUT = [
    ("CARRIER_GAP_S 600 -> 0", 'CARRIER_GAP_S="${GA_LADDER_CARRIER_GAP_S:-600}"', 'CARRIER_GAP_S="${GA_LADDER_CARRIER_GAP_S:-0}"', "CARRIER-02a"),
    ("shortcut without the empty-default-route condition", 'if [ -z "$_active" ] && [ "$_strikes" -lt "$FAIL_THRESHOLD" ]; then', 'if [ "$_strikes" -lt "$FAIL_THRESHOLD" ]; then', "CARRIER-04b"),
    ("an unreadable carrier counts as lost", '[ "$(cat "$SYS_NET/$_ci2/carrier" 2>/dev/null)" = 0 ] && echo "$_cs"', '[ "$(cat "$SYS_NET/$_ci2/carrier" 2>/dev/null)" != 1 ] && echo "$_cs"', "CARRIER-04c"),
    ("tried-bar not dropped on carrier return", 'rm -f "$(score_file "$_n")" "$TRIED_DIR/$_n"\n        [ -f "$PARK_DIR/$_n" ] && echo', 'rm -f "$(score_file "$_n")"\n        [ -f "$PARK_DIR/$_n" ] && echo', "CARRIER-01b"),
    ("park cooldown not dropped on carrier return", '[ -f "$PARK_DIR/$_n" ] && echo "$NOW" > "$PARK_DIR/$_n"', ':', "CARRIER-01a"),
    ("score not dropped on carrier return", 'rm -f "$(score_file "$_n")" "$TRIED_DIR/$_n"\n        [ -f "$PARK_DIR/$_n" ] && echo', 'rm -f "$TRIED_DIR/$_n"\n        [ -f "$PARK_DIR/$_n" ] && echo', "CARRIER-01c"),
    ("no early release at all (edge ignored)", '[ "$_cp" = 0 ] && [ "$_cc" = 1 ] || return 0', 'return 0', "CARRIER-01a"),
    ("a failed trial blocks nothing", 'if [ "$NOW" -lt "$_bu" ]; then', 'if false; then', "CARRIER-03a"),
    ("the shortcut leaves the threshold behind when it found no spare", '[ "$SHORTCUT_DONE" = 1 ] && { echo "$_prestrikes" > "$STATE"; _strikes=$_prestrikes; }', ':', "CARRIER-04d"),
    ("the re-check passes are not bounded by RECHECK_MAX", '[ "$RECHECK_WANTED" = 1 ] && [ "$_pass" -lt "$RECHECK_MAX" ] || break', '[ "$RECHECK_WANTED" = 1 ] || break', "CARRIER-05"),
    ("no end-of-run look at the carrier", '[ "$SHORTCUT_DONE" = 0 ] && [ -z "$(default_dev)" ]', '[ 1 = 0 ] && [ -z "$(default_dev)" ]', "CARRIER-06"),
]


DISPATCHER = os.path.abspath(os.path.join(HERE, "../../../buildroot-external/rootfs-overlay/etc/NetworkManager/dispatcher.d/50-ga-uplink-ladder"))
# mutants of the dispatcher script: (why, old, new, expected check)
DMUT = [
    ("dispatcher: `restart` instead of `start`", 'exec ${GA_SYSTEMCTL:-systemctl} start --no-block', 'exec ${GA_SYSTEMCTL:-systemctl} restart --no-block', "SPEED-03a"),
    ("dispatcher: an unreadable carrier counts as lost", '$IFACE/carrier" 2>/dev/null)" = 0 ] || exit 0', '$IFACE/carrier" 2>/dev/null)" != 1 ] || exit 0', "SPEED-03i"),
    ("dispatcher: a corrupt debounce stamp is not sanitised", "case \"$LAST\" in ''|*[!0-9]*) LAST=0 ;; esac", ':', "SPEED-03h"),
]
MUT += [
    ("the wait is not a real sleep", 'elif [ "$PINNED" = 0 ]; then sleep "$1"; fi', 'elif [ "$PINNED" = 0 ]; then :; fi', "CARRIER-07"),
    ("an unreadable carrier overwrites a recorded 0", 'case "$_cc" in 0|1) ;; *) return 0 ;; esac', ':', "CARRIER-01g"),
    ("the tail pass runs with the re-check off", 'if [ "$RECHECK" = 1 ] && [ "$CARRIER_START" = 1 ] &&', 'if [ "$CARRIER_START" = 1 ] &&', "CARRIER-06b"),
    ("the tail pass runs although the carrier was already gone at the start", '[ "$CARRIER_START" = 1 ] && [ "$SHORTCUT_DONE" = 0 ]', '[ "$SHORTCUT_DONE" = 0 ]', "CARRIER-06a"),
    ("a profile without interface-name is not the wired one", '    [ -n "$_ci2" ] || _ci2=$ETH_IF', '    :', "CARRIER-04e"),
    ("the early release also runs while the device is online", 'if [ "$(forced_verdict)" = full ]; then', 'if false; then', "CARRIER-01f"),
]

MUT += [
    ("the held-guard prints a header for every existing directory (ls instead of find)", 'find "$PARK_DIR" "$TRIED_DIR" "$SCORE_D" -type f 2>/dev/null | head -n 1', 'ls "$PARK_DIR" "$TRIED_DIR" "$SCORE_D" 2>/dev/null | head -1', "CARRIER-01h"),
    ("the 10 min gap is never armed", 'echo "$NOW" > "$CARRIER_REL" 2>/dev/null', ':', "CARRIER-01j"),
    ("the online test uses the cached verdict", 'if [ "$(forced_verdict)" = full ]; then', 'if [ "$(cached_verdict)" = full ]; then', "CARRIER-01k"),
    ("a state-file number keeps its leading zeros", 'echo "${_dv:-0}"', 'echo "$1"', "CARRIER-08"),
    ("a state-file number may be any length", '[ "${#1}" -le 10 ] || { echo 0; return; }', ':', "CARRIER-08"),
    ("trial_failed is not called when a profile is parked", '    trial_failed "$_c"\n', '', "CARRIER-09a"),
    ("trial_failed is not called when a verified switch falls back", '    trial_failed "$_cand"\n', '', "CARRIER-09b"),
    ("the clock does not move after a wait (pinned)", 'NOW=$((NOW + $1))', ':', "CARRIER-07c"),
    ("the clock is not re-read after a wait (real)", 'else NOW=$(date -u +%s); fi\n}', 'else :; fi\n}', "CARRIER-07b"),
    ("the shortcut also fires for a profile that is not wired", '    [ "$(profile_type "$_cs")" = 802-3-ethernet ] || return 0\n', '', "CARRIER-04g"),
]
DMUT += [
    ("dispatcher: a stamp keeps its leading zeros", 'LAST=${LAST#"${LAST%%[!0]*}"}; LAST=${LAST:-0}', ':', "SPEED-03j"),
    ("dispatcher: a stamp may be any length", '[ "${#LAST}" -le 10 ] || LAST=0', ':', "SPEED-03j"),
]


def run(ladder, dispatcher=None):
    env = dict(os.environ, LADDER=ladder, GA_T_ONLY="1")
    if dispatcher: env["GA_DISPATCHER"] = dispatcher
    p = subprocess.run(["sh", os.path.join(HERE, "test.sh")], env=env, capture_output=True, text=True)
    return {m.group(1) for m in re.finditer(r"^\s+FAIL\s+(\S+)", p.stdout, re.M)}, p.stdout


def main():
    src = open(LADDER).read()
    bad = 0
    head, _ = run(LADDER)
    if head: print(f"  FAIL  the live ladder is red on {sorted(head)}"); bad += 1
    else: print("  PASS  live ladder: every SPEED/CARRIER check green")
    tmp = tempfile.mkdtemp(prefix="carrier-mutants-")
    for why, old, new, expect in MUT:
        if src.count(old) != 1:
            print(f"  FAIL  mutant '{why}' does not apply ({src.count(old)} occurrences of its target)"); bad += 1; continue
        dst = os.path.join(tmp, "m.sh"); open(dst, "w").write(src.replace(old, new))
        red, _ = run(dst)
        if expect in red: print(f"  PASS  mutant '{why}': {expect} red" + (f" (also {sorted(red - {expect})})" if red - {expect} else ""))
        else: print(f"  FAIL  mutant '{why}' survives: expected {expect} red, got {sorted(red)}"); bad += 1
    dsrc = open(DISPATCHER).read()
    for why, old, new, expect in DMUT:
        if dsrc.count(old) != 1:
            print(f"  FAIL  mutant '{why}' does not apply ({dsrc.count(old)} occurrences of its target)"); bad += 1; continue
        dst = os.path.join(tmp, "d.sh"); open(dst, "w").write(dsrc.replace(old, new))
        red, _ = run(LADDER, dst)
        if expect in red: print(f"  PASS  mutant '{why}': {expect} red")
        else: print(f"  FAIL  mutant '{why}' survives: expected {expect} red, got {sorted(red)}"); bad += 1
    print(f"carrier mutants: {len(MUT) + len(DMUT)} mutants, {bad} problem(s)")
    sys.exit(1 if bad else 0)


main()
