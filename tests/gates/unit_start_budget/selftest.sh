#!/usr/bin/env bash
# Proves check.py both ways on copies of the LIVE units and scripts, then runs it on this tree.
#   bash tests/gates/unit_start_budget/selftest.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../../.." && pwd)"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
U=buildroot-external/rootfs-overlay/usr/lib/systemd/system
L=buildroot-external/rootfs-overlay/usr/libexec
pass=0; fail=0
fresh() { # a copy of the live units and scripts
    rm -rf "$W/t"; mkdir -p "$W/t"
    for d in buildroot-external/rootfs-overlay buildroot-external/package buildroot-ihost/rootfs-overlay buildroot-ihost/package \
             buildroot-dsgw210/board/dusun/dsgw210/rootfs-overlay; do
        [ -d "$ROOT/$d" ] || continue
        mkdir -p "$W/t/$d"; (cd "$ROOT/$d" && find . \( -name '*.service' -o -name '*.conf' -o -name 'ga*' -o -name 'dsgw*' -o -path '*libexec*' \) -type f -exec cp --parents {} "$W/t/$d/" \;)
    done
}
mut() { # <file> <sed expression>: the mutation must change something (no dead fixture)
    cp "$W/t/$1" "$W/before"; sed -i "$2" "$W/t/$1"
    cmp -s "$W/before" "$W/t/$1" && { echo "  FAIL  dead fixture: '$2' changed nothing in $1"; fail=$((fail+1)); }
}
t() { # <name> <want rc> <regex the output must hold>
    python3 "$HERE/check.py" --root "$W/t" > "$W/out" 2>&1; local rc=$?
    if [ "$rc" = "$2" ] && grep -qE "$3" "$W/out"; then pass=$((pass+1)); echo "  ok    $1"
    else fail=$((fail+1)); echo "  FAIL  $1 (rc=$rc, want $2, /$3/)"; grep -E '^(FAIL|CANNOT)' "$W/out" | head -4 | sed 's/^/          /'; fi
}
fresh; t "MUST-PASS the live tree (baseline covers what predates the gate)" 0 ' 0 failing'
fresh; mut $U/ga-ssh-principal-label.service 's/^TimeoutStartSec=30s/TimeoutStartSec=15s/'
t "MUST-FLAG the principal label at 15 s (the state before this change)" 1 '^FAIL ga-ssh-principal-label.service: timeout 15s < waits 10s'
fresh; mut $U/ga-gm-host-release.service 's/^TimeoutStartSec=30s/TimeoutStartSec=15s/'
t "MUST-FLAG ga-gm-host-release at 15 s (the #2267 state)" 1 '^FAIL ga-gm-host-release.service: timeout 15s'
fresh; mkdir -p "$W/t/$U/ga-ssh-principal-label.service.d"; printf '[Service]\nTimeoutStartSec=12s\n' > "$W/t/$U/ga-ssh-principal-label.service.d/10.conf"
t "MUST-FLAG a drop-in that lowers the timeout" 1 '^FAIL ga-ssh-principal-label.service: timeout 12s'
fresh; mut $L/ga-ssh-principal-label 's/^log() {/sleep 40\nlog() {/'
t "MUST-FLAG a new wait in the script" 1 'ga-ssh-principal-label.service: timeout 30s < waits 50s'
fresh; mut $L/ga-ssh-principal-label 's/^log() {/while [ ! -e x ]; do\n    sleep 1\ndone\nlog() {/'
t "MUST-FLAG a new wait loop without a stated bound" 1 'ga-ssh-principal-label.service: unbounded'
mut $L/ga-ssh-principal-label 's/^log() {/# ga-start-wait: 15s fixture\nlog() {/'
t "MUST-PASS the same loop with a stated bound that fits" 0 ' 0 failing'
mut $L/ga-ssh-principal-label 's/^# ga-start-wait: 15s/# ga-start-wait: 25s/'
t "MUST-FLAG a stated bound that does not fit" 1 'timeout 30s < waits 25s'
fresh; mut $U/ga-ssh-principal-label.service '/^TimeoutStartSec=/d'
t "MUST-PASS a oneshot without a timeout (systemd: infinite)" 0 ' 0 failing'
mut $U/ga-ssh-principal-label.service 's/^Type=oneshot/Type=simple/'; mut $L/ga-ssh-principal-label 's/^log() {/sleep 500\nlog() {/'
t "MUST-PASS a long ExecStart of a simple unit (does not count against its start)" 0 ' 0 failing'
fresh; mut $U/ga-journal-trail.service 's/^TimeoutStartSec=120s/TimeoutStartSec=900s/'
t "MUST-FLAG a baseline line whose finding is gone" 1 'ga-journal-trail.service: listed in the baseline'
fresh; mut $L/ga-ssh-principal-label 's/^log() {/for i in 1 2 3 4 5 6 7 8; do\n    timeout 20 docker info \&\& break\ndone\nlog() {/'
t "MUST-FLAG a loop of timed commands without a sleep" 1 'ga-ssh-principal-label.service: unbounded: .*timeout 20 in a loop'
fresh; mut $L/ga-ssh-principal-label 's/^log() {/for i in 1 2 3; do\n    \/usr\/libexec\/ga-fixture-wait\ndone\nlog() {/'
printf '#!/bin/sh\ntimeout 20 docker info\n' > "$W/t/$L/ga-fixture-wait"
t "MUST-FLAG a waiting helper run in a loop" 1 'ga-ssh-principal-label.service: unbounded: .*ga-fixture-wait'
# a baselined unit is exempt from the finding that was baselined, from nothing else
fresh; mut $U/ga-journal-trail.service 's/^ExecStart=/ExecStartPre=\/bin\/sleep 4000\nExecStart=/'
t "MUST-FLAG a new wait in a baselined unit" 1 '^FAIL ga-journal-trail.service: the finding differs'
fresh; mut $U/ga-journal-trail.service 's/^TimeoutStartSec=120s/TimeoutStartSec=20s/'
t "MUST-FLAG a lowered timeout on a baselined unit" 1 '^FAIL ga-journal-trail.service: the finding differs'
fresh; mut buildroot-external/package/fluent-bit-config/ga-fluent-bit-env '$ a while :; do curl --max-time 30 http://x; done'
t "MUST-FLAG a new loop in a script of a unit baselined for another loop" 1 '^FAIL fluent-bit.service: the finding differs'
fresh; mut $L/ga-journal-trail '1a # an unrelated comment line'
t "MUST-PASS moved line numbers in a baselined script" 0 ' 0 failing'
fresh; mut $L/ga-data-root.sh 's/_gdr_to_cmd="timeout 10"/_gdr_to_cmd="timeout $X"/'
t "CANNOT CHECK when the resolver's timeout cannot be read" 2 'CANNOT CHECK'
fresh; find "$W/t" -name '*.service' ! -name 'ga-ssh-principal-label.service' -delete
t "CANNOT CHECK when almost no unit is found" 2 'only [0-9]+ units'
echo "$((pass+fail)) checks, $fail failed"
[ $((pass+fail)) -ge 19 ] || { echo "only $((pass+fail)) checks ran"; exit 2; }
[ "$fail" = 0 ]
