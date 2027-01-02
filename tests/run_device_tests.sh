#!/usr/bin/env bash
# =============================================================================
# run_device_tests.sh - Execute GA test suites on a remote device
# =============================================================================
# Copies test scripts to the device via SSH, executes them, returns results.
# Compatible with ga-flasher-py infrastructure (runner01-10 local, runner20 remote).
#
# Usage:
#   # Via SSH (direct IP)
#   ./tests/run_device_tests.sh --ssh root@192.168.1.100
#   ./tests/run_device_tests.sh --ssh root@192.168.1.100 --port 22222
#
#   # Via SSH (ga-flasher runner, auto-detects IP from VLAN)
#   ./tests/run_device_tests.sh --runner 1
#   ./tests/run_device_tests.sh --runner 20 --device-ip 192.168.31.123
#
#   # Via serial (tmux session, e.g. runner20)
#   ./tests/run_device_tests.sh --serial 20
#
#   # Run specific suites only
#   ./tests/run_device_tests.sh --ssh root@192.168.1.100 --suites "network ping"
#
# Environment:
#   SSH_KEY         - Path to SSH private key (optional, uses agent by default)
#   SSH_PORT        - SSH port (default: 22222, the host sshd)
#   DEVICE_IP       - Override device IP for runner mode
#   GA_TEST_REMOTE_DIR - working directory on the device
#                     (default: /mnt/data/tmp/ga_tests_run, removed after the run)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
TESTS_DIR="$SCRIPT_DIR/ga_tests"
# Where the suites are staged on the device: on the data partition, never /tmp
# (a 15 MB RAM disk there). See tests/lib/remote_dir.sh for the safety rules.
# Not /mnt/data/tmp/ga_tests: the release gate's own runner (outside this
# repository) uses that path, takes no lock and removes it without looking.
REMOTE_DIR="${GA_TEST_REMOTE_DIR:-/mnt/data/tmp/ga_tests_run}"
# shellcheck source=lib/remote_dir.sh
. "$SCRIPT_DIR/lib/remote_dir.sh"
ga_remote_dir_valid "$REMOTE_DIR" || exit 2

# Defaults
MODE=""           # ssh, runner, serial
SSH_TARGET=""     # user@host
SSH_PORT="${SSH_PORT:-22222}"
SERIAL_PORT=""
RUNNER_NUM=""
DEVICE_IP="${DEVICE_IP:-}"
SUITES=""
SSH_KEY="${SSH_KEY:-}"

# GA-flasher paths
FLASHER_DIR="${FLASHER_DIR:-${GA_REPOS_DIR:-$HOME/git}/ga-flasher-py}"
SERIAL_TMUX="$FLASHER_DIR/work/serial-tmux.sh"

usage() {
    echo "Usage: $0 [OPTIONS]"
    echo ""
    echo "Connection modes (pick one):"
    echo "  --ssh user@host      Connect via SSH directly"
    echo "  --runner N            Use ga-flasher runner N (1-13=local VLAN, 20=remote)"
    echo "  --serial N            Use serial tmux session N (via serial-tmux.sh)"
    echo ""
    echo "Options:"
    echo "  --port PORT           SSH port (default: 22222)"
    echo "  --device-ip IP        Override device IP (for runner mode)"
    echo "  --suites 'a b c'     Run only specified suites"
    echo "  --settle-timeout S   Wait up to S s for add-ons to be Up (default: 300, 0 = do not wait)"
    echo "  --no-preflight       Skip the release-match and settled checks"
    echo "  --force-unlock       Take over a run lock left behind on the device"
    echo "  --allow-release-mismatch  Run even if the tree declares a different release than the device"
    echo "  --key PATH            SSH private key path"
    echo "  -h, --help            Show this help"
    echo ""
    echo "Available suites:"
    echo "  crash_detection health telemetry environment network ping boot_timing disk_guard watchdog config_verify stress idle_perf onboarding tailscale hardware"
    echo "  crash_panic (host-side, BENCH only, needs GA_TEST_PANIC_BENCH=1: triggers kernel panic, waits for reboot, verifies detection + the pstore record)"
    echo "  unclean_reset (host-side, reboots: sysrq-b reset, then asserts crash log, UNCLEAN journal line,"
    echo "                 verdict file, journal dump, telegraf, Loki - one assertion each)"
    echo "  clean_reboot  (host-side, reboots: the must-not-flag counterpart of unclean_reset)"
    exit 1
}

# Parse arguments
# Preflight defaults. Both checks exist because both failure modes were paid
# for on 2026-09-08 in one evening, and both produced confident WRONG answers
# ABOUT THE DEVICE — the most expensive kind of test output there is.
PREFLIGHT="${PREFLIGHT:-1}"
SETTLE_TIMEOUT="${SETTLE_TIMEOUT:-300}"
ALLOW_RELEASE_MISMATCH="${ALLOW_RELEASE_MISMATCH:-0}"
FORCE_UNLOCK="${FORCE_UNLOCK:-0}"
STALE_AFTER="${STALE_AFTER:-3600}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --ssh)      MODE="ssh"; SSH_TARGET="$2"; shift 2 ;;
        --runner)   MODE="runner"; RUNNER_NUM="$2"; shift 2 ;;
        --serial)   MODE="serial"; SERIAL_PORT="$2"; shift 2 ;;
        --port)     SSH_PORT="$2"; shift 2 ;;
        --device-ip) DEVICE_IP="$2"; shift 2 ;;
        --suites)   SUITES="$2"; shift 2 ;;
        --key)      SSH_KEY="$2"; shift 2 ;;
        --settle-timeout) SETTLE_TIMEOUT="$2"; shift 2 ;;
        --no-preflight)   PREFLIGHT=0; shift ;;
        --force-unlock)   FORCE_UNLOCK=1; shift ;;
        --allow-release-mismatch) ALLOW_RELEASE_MISMATCH=1; shift ;;
        -h|--help)  usage ;;
        *)          echo "Unknown option: $1"; usage ;;
    esac
done

[[ -z "$MODE" ]] && { echo "ERROR: Specify --ssh, --runner, or --serial"; usage; }

# SSH options (same as ga-flasher ssh-helper.sh)
SSH_OPTS="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o BatchMode=yes -o LogLevel=ERROR -o ServerAliveInterval=30 -o Port=$SSH_PORT"
[[ -n "$SSH_KEY" ]] && SSH_OPTS="$SSH_OPTS -i $SSH_KEY"

# --- Connection setup ---

setup_ssh() {
    echo "Mode: SSH direct ($SSH_TARGET:$SSH_PORT)"
}

setup_runner() {
    local num="$RUNNER_NUM"
    if [[ -z "$DEVICE_IP" ]]; then
        local vlan=$((100 + num))
        DEVICE_IP="192.168.${vlan}.100"
    fi
    SSH_TARGET="root@${DEVICE_IP}"
    echo "Mode: Runner $num (SSH to $SSH_TARGET:$SSH_PORT)"
}

setup_serial() {
    echo "Mode: Serial (port $SERIAL_PORT via tmux)"
    if [[ ! -x "$SERIAL_TMUX" ]]; then
        echo "ERROR: serial-tmux.sh not found at $SERIAL_TMUX"
        echo "Set FLASHER_DIR to your ga-flasher-py checkout"
        exit 1
    fi
}


# --- One run per device ------------------------------------------------------
# Two runs against the same device destroy each other's evidence, and the very
# first thing this script does to a device is replace its working directory — so a
# second run deletes the suites out from under the first one MID-RUN. On
# 2026-09-23 a device pass overlapping another lane reported 220 passed / 18
# failed where the same device alone reported 463 / 5: eighteen failures that
# were about the act of measuring, not about the device. A report whose whole
# purpose is to judge a device must not contain failures the measurement caused.
#
# The lock lives ON THE DEVICE, because the device is the shared resource. A
# lock file on this laptop would not see a run started from ga-builder, from CI,
# or from a second worktree — which is exactly how the collision happened.
# `mkdir` is the atomic part: two runners racing here cannot both win, whatever
# their timing.
# It lives in /run, not beside the suites: a reboot must clear it, and two runs
# with different GA_TEST_REMOTE_DIR values still measure the same device.
LOCK_DIR="/run/ga_tests.lock"
# TRANSITION: checkouts from before the move lock only here. Both are taken, so
# an old and a new runner still exclude each other. Drop it once they are gone.
LEGACY_LOCK_DIR="/tmp/ga_tests.lock"
LOCK_OWNER=""
DIR_TOKEN=""
DEVICE_BUSY=0

# Runs on every exit, including an interrupted one: the directory is on the
# persistent data partition now, so a reboot no longer clears a leftover.
cleanup_remote_dir() {
    [[ -n "$DIR_TOKEN" ]] || return 0
    local out rc=0
    # shellcheck disable=SC2086
    out=$(ssh $SSH_OPTS "$SSH_TARGET" "$(ga_remote_cleanup_cmd "$REMOTE_DIR" "$DIR_TOKEN")" 2>/dev/null) || rc=$?
    DIR_TOKEN=""
    if [[ "$rc" -eq 255 ]]; then   # ssh itself failed: nobody knows whether the suites have ended
        DEVICE_BUSY=1
        echo "WARNING: no answer from the device while cleaning up $REMOTE_DIR." >&2
        echo "         The directory and the run lock are left in place. Once the suites have" >&2
        echo "         ended: --force-unlock (the next run replaces the directory)." >&2
    fi
    case "$out" in
        *GA_DIR=busy*)
            DEVICE_BUSY=1
            echo "WARNING: suites from $REMOTE_DIR have not finished on the device." >&2
            echo "         The directory and the run lock are left in place. Once that run has" >&2
            echo "         ended: --force-unlock (the next run replaces the directory)." >&2 ;;
    esac
}

prepare_remote_dir() {
    local out state
    DIR_TOKEN=$(ga_remote_token "${GA_TEST_RUN_OWNER:-$(id -un 2>/dev/null || echo unknown)}")
    # shellcheck disable=SC2086
    out=$(ssh $SSH_OPTS "$SSH_TARGET" "$(ga_remote_prepare_cmd "$REMOTE_DIR" "$DIR_TOKEN")" | tr -d '\r') || out=""
    state=$(printf '%s\n' "$out" | sed -n 's/^GA_DIR=//p' | head -1)
    [[ "$state" == "ready" ]] && return 0
    ga_remote_dir_explain "$state" "$REMOTE_DIR"
    DIR_TOKEN=""
    exit 4
}

release_device_lock() {
    [[ -n "$LOCK_OWNER" && "$DEVICE_BUSY" == "0" ]] || return 0
    # Only remove a lock that is STILL OURS. If a later run took it over as
    # stale, this one finishing must not delete the new owner's lock and let a
    # third run in behind it.
    # shellcheck disable=SC2086
    ssh $SSH_OPTS "$SSH_TARGET" \
        "for l in $LOCK_DIR $LEGACY_LOCK_DIR; do grep -qx 'owner=$LOCK_OWNER' \$l/stamp 2>/dev/null && rm -rf \$l; done" \
        2>/dev/null || true
}

acquire_device_lock() {
    local me now out state owner started epoch dev_now age
    me="${GA_TEST_RUN_OWNER:-$(id -un 2>/dev/null || echo unknown)@$(hostname 2>/dev/null || echo unknown)}"
    # Local time with an explicit offset: unambiguous across machines AND readable
    # by the person who hits the refusal. A bare UTC stamp is neither.
    now="$(date '+%Y-%m-%dT%H:%M:%S%:z')"

    if [[ "$FORCE_UNLOCK" == "1" ]]; then
        echo "  --force-unlock given: removing any run lock on the device first"
        # shellcheck disable=SC2086
        ssh $SSH_OPTS "$SSH_TARGET" "rm -rf $LOCK_DIR $LEGACY_LOCK_DIR" 2>/dev/null || true
    fi

    # One round trip: try to take the lock, and report the device's own clock so
    # the age is computed against the clock that wrote the stamp. Held means
    # EITHER path is held; the younger of the two stamps is reported, so a stale
    # one never gets a live run on the other path taken over.
    # shellcheck disable=SC2086
    out=$(ssh $SSH_OPTS "$SSH_TARGET" "
        stamp() { { echo 'owner=$me'; echo 'started=$now'; echo \"epoch=\$(date +%s)\"; } > \$1/stamp; }
        if mkdir $LOCK_DIR 2>/dev/null; then
            if mkdir $LEGACY_LOCK_DIR 2>/dev/null; then
                stamp $LOCK_DIR; stamp $LEGACY_LOCK_DIR; echo state=acquired
            elif [ -d $LEGACY_LOCK_DIR ]; then
                rmdir $LOCK_DIR; echo state=held; cat $LEGACY_LOCK_DIR/stamp 2>/dev/null
            else
                stamp $LOCK_DIR; echo state=acquired; echo legacy=unavailable
            fi
        else
            echo state=held
            new=\$(sed -n 's/^epoch=//p' $LOCK_DIR/stamp 2>/dev/null)
            old=\$(sed -n 's/^epoch=//p' $LEGACY_LOCK_DIR/stamp 2>/dev/null)
            if [ \"\${old:-0}\" -gt \"\${new:-0}\" ]; then cat $LEGACY_LOCK_DIR/stamp; else cat $LOCK_DIR/stamp 2>/dev/null; fi
        fi
        echo now=\$(date +%s)" 2>/dev/null | tr -d '\r') || out=""

    state=$(printf '%s\n' "$out" | sed -n 's/^state=//p' | head -1)

    # Could not take the lock AND could not read one: say so at the level of the
    # failure and run unprotected, rather than silently pretending to be locked.
    if [[ "$state" != "acquired" && "$state" != "held" ]]; then
        echo ""
        echo "  WARNING: could not establish a run lock on the device."
        echo "           This run is NOT protected against a second run against"
        echo "           the same device. If two runs overlap, read neither report."
        echo ""
        return 0
    fi

    if [[ "$state" == "acquired" ]]; then
        LOCK_OWNER="$me"
        if grep -qx 'legacy=unavailable' <<<"$out"; then
            echo "  WARNING: could not create $LEGACY_LOCK_DIR on the device (is /tmp full?)."
            echo "           An older checkout would not see this run."
        fi
        echo "  Run lock taken ($LOCK_DIR)"
        return 0
    fi

    owner=$(printf '%s\n' "$out" | sed -n 's/^owner=//p' | head -1)
    started=$(printf '%s\n' "$out" | sed -n 's/^started=//p' | head -1)
    epoch=$(printf '%s\n' "$out" | sed -n 's/^epoch=//p' | head -1)
    dev_now=$(printf '%s\n' "$out" | sed -n 's/^now=//p' | head -1)
    age=""
    [[ "$epoch" =~ ^[0-9]+$ && "$dev_now" =~ ^[0-9]+$ ]] && age=$((dev_now - epoch))

    # A run killed on a device that then stays up leaves its lock behind, and a
    # lock nobody can clear is its own outage. Take it over past a generous
    # ceiling — three times the longest full pass — but LOUDLY: a silent
    # takeover would put the collision back exactly when two runs are slow.
    if [[ -n "$age" && "$age" -gt "$STALE_AFTER" ]]; then
        echo ""
        echo "  WARNING: taking over a run lock that is ${age}s old (ceiling ${STALE_AFTER}s)."
        echo "           It was made by : ${owner:-unknown}"
        echo "           at             : ${started:-unknown}"
        echo "           That run is presumed dead. If it is NOT, two runs are now"
        echo "           writing over each other and both reports are worthless."
        echo ""
        # shellcheck disable=SC2086
        ssh $SSH_OPTS "$SSH_TARGET" \
            "for l in $LOCK_DIR $LEGACY_LOCK_DIR; do mkdir -p \$l && { echo 'owner=$me'; echo 'started=$now'; echo \"epoch=\$(date +%s)\"; } > \$l/stamp; done" \
            2>/dev/null || true
        LOCK_OWNER="$me"
        return 0
    fi

    echo "ERROR: another test run is already using this device."
    echo "       owner   : ${owner:-unknown}"
    echo "       started : ${started:-unknown}${age:+   (${age}s ago)}"
    echo "       lock    : $SSH_TARGET:$LOCK_DIR"
    echo ""
    echo "       Not starting. This script's first act is to replace its working"
    echo "       directory on the device, which would remove the suites the"
    echo "       other run is executing — and both reports would then describe"
    echo "       the collision rather than the device."
    echo ""
    echo "       Wait for it, or if you know that run is dead:"
    echo "         $0 <same options> --force-unlock"
    echo "       A reboot also clears it — the lock lives in the device's /run."
    exit 3
}

# --- Preflight ---------------------------------------------------------------
# THIS SCRIPT SHIPS THE LOCAL tests/ TREE TO THE DEVICE, so the suites' pinned
# expectations come from THIS CHECKOUT — a third thing that drifts from both the
# device and origin. A stale tree therefore produces failures that read as device
# defects, inside a report whose entire purpose is to judge the device. On
# 2026-09-08 a checkout 7 commits behind produced three such failures (the
# declared release, and two add-on image versions) against a perfectly correct
# device. OSI-01 named both values correctly — but only after 26 suites had run.
# Say it up front instead, and refuse.
preflight_release_match() {
    local declared device_rel
    declared=$(set +u; . "$TESTS_DIR/os_integrity/expected.env" 2>/dev/null; printf '%s' "${EXPECTED_GA_RELEASE:-}")
    # shellcheck disable=SC2086
    device_rel=$(ssh $SSH_OPTS "$SSH_TARGET" 'cat /etc/ga-release 2>/dev/null' 2>/dev/null | tr -d '\r\n')
    if [[ -z "$declared" || -z "$device_rel" ]]; then
        echo "  PREFLIGHT: cannot compare releases (tree='${declared:-?}' device='${device_rel:-?}') — continuing"
        return 0
    fi
    if [[ "$declared" != "$device_rel" ]]; then
        echo "ERROR: this checkout does not describe this device."
        echo "       tree declares : $declared   (tests/ga_tests/os_integrity/expected.env)"
        echo "       device runs   : $device_rel  (/etc/ga-release)"
        echo ""
        echo "       The suites shipped from here would fail ABOUT THE DEVICE for a"
        echo "       reason that lives in this checkout. Update the tree (git pull, or"
        echo "       run from a worktree at origin/master), or pass"
        echo "       --allow-release-mismatch if the mismatch is deliberate."
        [[ "$ALLOW_RELEASE_MISMATCH" == "1" ]] || exit 2
        echo "       --allow-release-mismatch given — continuing anyway."
        return 0
    fi
    echo "  Preflight: tree and device agree on $declared"
}

# A device three minutes past a reboot is not a device under test. On 2026-09-08
# a run started at ~180 s uptime reported six failures (two containers not Up,
# mosquitto auth, influx ping, node exec, a heating write) whose single cause was
# that two add-ons started at ~240 s. Wait for the add-ons to be Up, then say so.
# Never abort on this: a device that genuinely never settles is exactly what the
# suites should be allowed to diagnose — so this warns loudly and continues.
preflight_wait_settled() {
    [[ "${SETTLE_TIMEOUT:-0}" -gt 0 ]] || return 0
    local deadline=$((SECONDS + SETTLE_TIMEOUT)) not_up="" said=0
    # NOT `--format "{{.Names}}\t{{.Status}}" | grep -v "\tUp "`. The device's
    # grep is POSIX: \t there is a literal backslash-t, not a tab, so nothing
    # ever matched and every running container was reported as not running —
    # a check that could not pass on any device. Measured 2026-09-09 on a canary
    # with all seven add-ons up: the old form returned 7, this one returns 0.
    # {{.State}} is one word (running/exited/restarting/created/paused/dead), so
    # a plain space anchor is exact and needs no tab at all.
    while [[ $SECONDS -lt $deadline ]]; do
        # shellcheck disable=SC2086
        not_up=$(ssh $SSH_OPTS "$SSH_TARGET" \
            "docker ps -a --format '{{.Names}} {{.State}}' 2>/dev/null | grep -E '^(app|addon)_' | grep -v ' running\$' | cut -d' ' -f1" \
            2>/dev/null | tr -d '\r' | tr '\n' ' ')
        [[ -z "${not_up// /}" ]] && { echo "  Preflight: all add-on containers Up"; return 0; }
        if [[ $said -eq 0 ]]; then
            echo "  Preflight: waiting up to ${SETTLE_TIMEOUT}s for add-ons to be up: ${not_up}"
            said=1
        fi
        sleep 10
    done
    echo ""
    echo "  WARNING: after ${SETTLE_TIMEOUT}s these add-on containers are still not Up:"
    echo "             ${not_up}"
    echo "           Running anyway — but read failures naming these before"
    echo "           concluding anything about the code under test."
    echo ""
}

# --- Execute via SSH ---

run_ssh() {
    echo ""
    echo "Verifying target is a GA OS iHost device..."
    # shellcheck disable=SC2086
    local device_check
    device_check=$(ssh $SSH_OPTS "$SSH_TARGET" "cat /etc/os-release 2>/dev/null" 2>/dev/null) || {
        echo "ERROR: Cannot connect to $SSH_TARGET — is the device up?"
        exit 1
    }
    if ! grep <<<"$device_check" -qi "GA_BUILD\|GA_ENV\|haos\|hassos"; then
        echo "ERROR: Target $SSH_TARGET does not look like a GA OS device."
        echo "       /etc/os-release does not contain GA_BUILD*, GA_ENV, or haos."
        echo "       Aborting to prevent running tests on the wrong machine."
        echo ""
        echo "       Got:"
        echo "$device_check" | head -5 | sed 's/^/         /'
        exit 1
    fi
    local machine
    machine=$(echo "$device_check" | grep -i "^VARIANT\|^GA_MACHINE\|^MACHINE" | head -1 || true)
    echo "  OK — ${machine:-GA OS detected}"
    echo ""

    # Before anything is read, waited for, or deleted on the device. The trap
    # comes first so a lock or directory taken here is always given back.
    trap 'cleanup_remote_dir; release_device_lock' EXIT
    acquire_device_lock

    [[ "$PREFLIGHT" == "1" ]] && preflight_release_match && preflight_wait_settled
    echo "Copying test scripts to device..."
    prepare_remote_dir

    # Copy test files using tar (one stream, no per-file round-trips)
    # Owned by root and closed to others: tar would otherwise restore this
    # host's uid, and "." carries this host's directory mode.
    (cd "$TESTS_DIR" && tar cf - --owner=0 --group=0 --numeric-owner \
            --exclude='*.md' --exclude='__pycache__' .) | \
        ssh $SSH_OPTS "$SSH_TARGET" "tar xf - -C $REMOTE_DIR && chmod 700 $REMOTE_DIR"

    echo "Running tests on device..."
    echo ""

    # Execute
    # Default to the DEVICE category, not to run_all.sh's own default of
    # SUITES_ALL. Without this the lane names mean nothing: usb_net_posture was
    # taken out of SUITES_DEVICE on 2026-09-22 because it reads the source tree,
    # and it still ran here the same evening — SUITES_ALL was what arrived. The
    # suite then failed closed, correctly, about a tree that is never shipped.
    local suite_args="--category device"
    [[ -n "$SUITES" ]] && suite_args="$SUITES"

    # run_all.sh's exit code IS the verdict (non-zero on any failure, and on a
    # run that executed zero tests). It used to end in `|| true`, so this runner
    # exited 0 on a red device run — measured: 3 failures, RC=0. Capture it,
    # still clean up, then hand it to the caller. 255 is ssh's own failure
    # (connection lost mid-run): not a verdict either, and not 0.
    local run_rc=0
    # Opt-in switches of the on-device suites, forwarded ONLY when set to exactly 1 (ssh sends
    # no environment): GA_TEST_DESTRUCTIVE (stop/kill steps; canary only, never in a soak),
    # GA_TEST_FRESH_BOOT (this is the first boot after a flash: a registry download is a FAIL),
    # GA_TEST_MINT_TOKEN (mint a console-login token for the authorized API checks).
    local fwd=""
    for v in GA_TEST_DESTRUCTIVE GA_TEST_FRESH_BOOT GA_TEST_MINT_TOKEN; do
        [[ "${!v:-}" == "1" ]] && fwd="$fwd $v=1"
    done
    [[ -n "$fwd" ]] && echo "Forwarding to the device:$fwd"
    # shellcheck disable=SC2086
    ssh $SSH_OPTS "$SSH_TARGET" "env$fwd sh $REMOTE_DIR/run_all.sh $suite_args" || run_rc=$?

    # Cleanup (the EXIT trap does it too, for a run that never gets here)
    cleanup_remote_dir

    # Run host-side destructive tests (opt-in only — must be explicitly requested)
    if grep <<<"$SUITES" -qw "crash_panic"; then
        run_crash_panic_test || { [[ "$run_rc" -eq 0 ]] && run_rc=1; }
    fi

    # Reset drills (opt-in, destructive: reboot the device). Each asserts every
    # crash-evidence mechanism on its own; see tests/host_drills/reset_drill.sh.
    # Loki (assertion f) is queried only when LOKI_QUERY_URL is set.
    local drill_rc=0
    for _mode in unclean clean; do
        _suite="${_mode}_reset"; [ "$_mode" = clean ] && _suite="clean_reboot"
        if grep <<<"$SUITES" -qw "$_suite"; then
            local _key=()
            [[ -n "$SSH_KEY" ]] && _key=(--key "$SSH_KEY")
            "$SCRIPT_DIR/host_drills/reset_drill.sh" --ssh "$SSH_TARGET" --port "$SSH_PORT" \
                "${_key[@]}" --mode "$_mode" --i-know-this-reboots-the-device || drill_rc=$?
            [[ "$drill_rc" -ne 0 && "$run_rc" -eq 0 ]] && run_rc=$drill_rc
        fi
    done

    if [[ "$run_rc" -ne 0 ]]; then
        echo ""
        echo "Device run FAILED: run_all.sh exited $run_rc — runner exits $run_rc"
        exit "$run_rc"
    fi
}

# --- Host-side: CRASH-04 kernel panic test ---
# This test must run from the host because the device crashes mid-test.

run_crash_panic_test() {
    echo ""
    echo "=== Crash Panic (host-side) ==="
    # BENCH devices only: this panics the device. Same convention as the reset drills
    # (--i-know-this-reboots-the-device): an explicit opt-in, never implied by the suite name.
    if [[ "${GA_TEST_PANIC_BENCH:-}" != "1" ]]; then
        echo "  REFUSED: crash_panic panics the device. Run it only on a BENCH device (K7, K31, K49)"
        echo "           and say so: GA_TEST_PANIC_BENCH=1 $0 ... crash_panic"
        echo '{"suite":"Crash Panic","pass":0,"fail":1,"skip":0}'
        return 1
    fi

    # Save crash_history.log line count before panic
    local before_count
    # shellcheck disable=SC2086
    before_count=$(ssh $SSH_OPTS "$SSH_TARGET" "wc -l < /mnt/data/crash_history.log 2>/dev/null || echo 0") || before_count=0

    echo "  Triggering kernel panic via sysrq..."
    # shellcheck disable=SC2086
    ssh $SSH_OPTS "$SSH_TARGET" "echo c > /proc/sysrq-trigger" 2>/dev/null &
    local ssh_pid=$!
    sleep 2
    kill $ssh_pid 2>/dev/null || true
    wait $ssh_pid 2>/dev/null || true

    # Wait for device to come back
    echo "  Waiting for reboot..."
    local attempts=0
    local max_attempts=60
    while [ $attempts -lt $max_attempts ]; do
        sleep 3
        # shellcheck disable=SC2086
        if ssh $SSH_OPTS "$SSH_TARGET" "echo OK" 2>/dev/null; then
            break
        fi
        attempts=$((attempts + 1))
    done

    if [ $attempts -ge $max_attempts ]; then
        printf "\033[0;31m  FAIL\033[0m  CRASH-04a: Device did not come back after panic (waited %ds)\n" $((max_attempts * 3))
        echo ""
        echo "--- Crash Panic: 0 passed, 1 failed, 0 skipped (1 total) ---"
        echo '{"suite":"Crash Panic","pass":0,"fail":1,"skip":0}'
        return
    fi

    local pass=0 fail=0

    # CRASH-04a: Journal shows unclean shutdown
    # shellcheck disable=SC2086
    local journal_out
    journal_out=$(ssh $SSH_OPTS "$SSH_TARGET" "journalctl -u ga-boot-check -b 0 --no-pager -q 2>/dev/null" 2>/dev/null) || journal_out=""
    if grep <<<"$journal_out" -q "UNCLEAN SHUTDOWN DETECTED"; then
        printf "\033[0;32m  PASS\033[0m  CRASH-04a: Kernel panic detected as unclean shutdown\n"
        pass=$((pass + 1))
    else
        printf "\033[0;31m  FAIL\033[0m  CRASH-04a: Kernel panic not detected in boot-check journal\n"
        fail=$((fail + 1))
    fi

    # CRASH-04b: crash_history.log has new entry
    local after_count
    # shellcheck disable=SC2086
    after_count=$(ssh $SSH_OPTS "$SSH_TARGET" "wc -l < /mnt/data/crash_history.log 2>/dev/null || echo 0") || after_count=0
    if [ "$after_count" -gt "$before_count" ]; then
        printf "\033[0;32m  PASS\033[0m  CRASH-04b: crash_history.log has new entry (%s -> %s lines)\n" "$before_count" "$after_count"
        pass=$((pass + 1))
    else
        printf "\033[0;31m  FAIL\033[0m  CRASH-04b: crash_history.log unchanged after panic (%s lines)\n" "$after_count"
        fail=$((fail + 1))
    fi

    # CRASH-04c: Previous boot logs accessible
    # shellcheck disable=SC2086
    if ssh $SSH_OPTS "$SSH_TARGET" "f=\$(ls -1 /mnt/data/journal-dump/dump-*.log.gz 2>/dev/null | tail -1); [ -n \"\$f\" ] && zcat \"\$f\" | head -1 | grep -q ." 2>/dev/null; then
        printf "\033[0;32m  PASS\033[0m  CRASH-04c: Failure-trail dump readable after panic\n"
        pass=$((pass + 1))
    else
        printf "\033[0;31m  FAIL\033[0m  CRASH-04c: No readable failure-trail dump after panic\n"
        fail=$((fail + 1))
    fi

    # CRASH-04d..g: the kernel's own evidence (pstore/ramoops, Odoo #2101). The panic record
    # must be in the archive on the data partition, pstore must be empty again, the status
    # file must say "archived" and the journal must carry the warning line.
    # shellcheck disable=SC2086
    local ps_out
    ps_out=$(ssh $SSH_OPTS "$SSH_TARGET" 'a=$(ls -1d /mnt/data/pstore/*/ 2>/dev/null | sort | tail -1); echo "ARCHIVE=$a"; echo "PANICREC=$(grep -l "sysrq triggered crash" "$a"dmesg-ramoops-* 2>/dev/null | head -1)"; echo "LEFT=$(ls /sys/fs/pstore 2>/dev/null | wc -l | tr -d " ")"; echo "STATE=$(jq -r .state /run/ga-pstore.json 2>/dev/null)"; echo "WARN=$(journalctl -b 0 -q --no-pager -u ga-pstore-collect 2>/dev/null | grep -c "PREVIOUS BOOT LEFT KERNEL EVIDENCE")"' 2>/dev/null) || ps_out=""
    for chk in "CRASH-04d|PANICREC=/mnt/data/pstore/|panic record (sysrq triggered crash) archived on the data partition" \
               "CRASH-04e|LEFT=0|pstore emptied after the collector" \
               "CRASH-04f|STATE=archived|status file says archived" \
               "CRASH-04g|WARN=1|journal carries the warning line (<4>) for the fleet log"; do
        local cid="${chk%%|*}" rest="${chk#*|}"; local pat="${rest%%|*}" desc="${rest#*|}"
        if grep <<<"$ps_out" -q "^${pat}"; then
            printf "\033[0;32m  PASS\033[0m  %s: %s\n" "$cid" "$desc"; pass=$((pass + 1))
        else
            printf "\033[0;31m  FAIL\033[0m  %s: %s\n" "$cid" "$desc"; echo "        got: $(echo "$ps_out" | tr '\n' ' ')"; fail=$((fail + 1))
        fi
    done

    # Show crash detection output
    # shellcheck disable=SC2086
    local crash_entry
    crash_entry=$(ssh $SSH_OPTS "$SSH_TARGET" "tail -1 /mnt/data/crash_history.log 2>/dev/null" 2>/dev/null) || crash_entry=""
    [ -n "$crash_entry" ] && echo "        -> $crash_entry"

    local total=$((pass + fail))
    echo ""
    echo "--- Crash Panic: ${pass} passed, ${fail} failed, 0 skipped (${total} total) ---"
    printf '{"suite":"Crash Panic","pass":%d,"fail":%d,"skip":0}\n' "$pass" "$fail"
}

# --- Execute via serial ---

run_serial() {
    local port="$SERIAL_PORT"

    # Ensure serial session is healthy
    "$SERIAL_TMUX" ensure "$port"
    sleep 1

    echo ""
    echo "Sending test commands via serial (port $port)..."
    echo "NOTE: Serial mode runs the quick test (no file transfer)"
    echo ""

    # In serial mode, we can't easily copy files. Instead, download from git or
    # use the inline quick test. For now, use the ga_quick_test.sh approach.
    # If the device has network, we could wget the scripts.

    # Check if device has network
    "$SERIAL_TMUX" send "$port" "ping -c1 -W2 1.1.1.1 >/dev/null 2>&1 && echo NET_OK || echo NET_FAIL"
    sleep 3
    local output
    output=$("$SERIAL_TMUX" capture "$port" 10)

    if grep <<<"$output" -q "NET_OK"; then
        echo "Device has network - attempting script transfer via wget..."
        # Try to get scripts from the local machine via python HTTP server
        echo "Starting temporary HTTP server for file transfer..."

        # Start HTTP server in background
        local http_port=8199
        (cd "$TESTS_DIR" && python3 -m http.server $http_port --bind 0.0.0.0 >/dev/null 2>&1) &
        local http_pid=$!
        sleep 1

        # Get host IP visible to device
        local host_ip
        host_ip=$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'src \K[^ ]+' | head -1 || echo "")

        if [[ -n "$host_ip" ]]; then
            # Same rules as over SSH: refuse a missing data partition or a
            # foreign directory instead of writing somewhere else. The token
            # file is what lets the command after the run remove only this one.
            local token
            token=$(ga_remote_token "serial")
            "$SERIAL_TMUX" send "$port" "$(ga_remote_prepare_cmd "$REMOTE_DIR" "$token")"
            sleep 2
            output=$("$SERIAL_TMUX" capture "$port" 5)
            if ! grep <<<"$output" -qx "GA_DIR=ready"; then
                ga_remote_dir_explain "$(sed -n 's/^GA_DIR=\([a-z-]*\)$/\1/p' <<<"$output" | tail -1)" "$REMOTE_DIR"
                kill $http_pid 2>/dev/null || true
                exit 4
            fi
            "$SERIAL_TMUX" send "$port" "cd $REMOTE_DIR && wget -q http://${host_ip}:${http_port}/run_all.sh -O run_all.sh && echo DL_OK || echo DL_FAIL"
            sleep 5
            output=$("$SERIAL_TMUX" capture "$port" 5)

            if grep <<<"$output" -q "DL_OK"; then
                echo "Downloaded test runner. Running tests..."
                # Download all test files
                for suite in crash_detection health telemetry environment network ping boot_timing disk_guard watchdog config_verify stress idle_perf onboarding tailscale hardware; do
                    "$SERIAL_TMUX" send "$port" "mkdir -p $REMOTE_DIR/$suite $REMOTE_DIR/lib"
                    sleep 0.5
                    "$SERIAL_TMUX" send "$port" "wget -q http://${host_ip}:${http_port}/$suite/test.sh -O $REMOTE_DIR/$suite/test.sh 2>/dev/null"
                    sleep 0.5
                done
                "$SERIAL_TMUX" send "$port" "wget -q http://${host_ip}:${http_port}/lib/test_helpers.sh -O $REMOTE_DIR/lib/test_helpers.sh"
                "$SERIAL_TMUX" send "$port" "wget -q http://${host_ip}:${http_port}/lib/ha_port.sh -O $REMOTE_DIR/lib/ha_port.sh"
                "$SERIAL_TMUX" send "$port" "wget -q http://${host_ip}:${http_port}/lib/board_pins.sh -O $REMOTE_DIR/lib/board_pins.sh"
                sleep 2

                local suite_args=""
                [[ -n "$SUITES" ]] && suite_args="$SUITES"
                "$SERIAL_TMUX" send "$port" "sh $REMOTE_DIR/run_all.sh $suite_args; cd /; $(ga_remote_cleanup_cmd "$REMOTE_DIR" "$token")"

                # Wait for completion and capture output
                echo "Waiting for tests to complete..."
                sleep 30
                "$SERIAL_TMUX" capture "$port" 200
            else
                echo "Download failed. Falling back to inline quick test."
                run_serial_inline "$port"
            fi
        else
            echo "Cannot determine host IP. Falling back to inline quick test."
            run_serial_inline "$port"
        fi

        kill $http_pid 2>/dev/null || true
    else
        echo "No network on device. Running inline quick test."
        run_serial_inline "$port"
    fi
}

# The serial fallback, honestly. It used to source a ga_quick_test.sh that has
# never existed in this repository, so this branch could only ever print "not
# found" and exit 1 — a path that looks like a capability and is not one
# (working-method rule 31: wire, prove, or delete).
#
# Deleted rather than implemented, because running 35 suites over a console is a
# different tool, and that tool exists: tests/provisioning_e2e/provision-e2e.sh
# drives a device entirely over serial via serial_run.py and is the thing to
# reach for when a device has booted but has no mesh path. Say that here instead
# of pretending.
run_serial_inline() {
    echo "ERROR: --serial cannot run the suites without a network path on the device."
    echo "       This mode ships the suites over HTTP from this host, so the device"
    echo "       needs an address and wget; serial is only used to check it is alive."
    echo ""
    echo "       For a device that boots but has no mesh path, use the serial-native"
    echo "       tool instead:  tests/provisioning_e2e/provision-e2e.sh"
    echo "       For a device that is reachable:  $0 --ssh root@<ip> --port 22222"
    exit 1
}

# --- Main ---

case "$MODE" in
    ssh)     setup_ssh; run_ssh ;;
    runner)  setup_runner; run_ssh ;;
    serial)  setup_serial; run_serial ;;
esac
