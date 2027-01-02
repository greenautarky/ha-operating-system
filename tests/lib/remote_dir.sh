# shellcheck shell=sh
# remote_dir.sh - the working directory a HOST script uses on a device.
#
# Sourced by tests/run_device_tests.sh, tests/run_ota_test.sh and
# tests/ga_tests/uplink_handover/run.sh. The suites used to be staged in /tmp,
# which on the device is a small RAM disk (15 MB): filling it breaks the very
# health checks the run is there to judge. They go to the data partition now.
#
# The data partition is persistent and the scripts `rm -rf` their directory, and
# the path can be overridden (GA_TEST_REMOTE_DIR). So every directory made here
# carries a marker file with the creating run's token:
#   - an existing directory is replaced only if it carries a marker, also when
#     it is empty (an empty folder somebody else made is not ours to delete);
#   - it is removed at the end only if the marker still holds THIS run's token.
#
# The functions print shell text for the DEVICE; they run nothing themselves.

GA_DIR_MARKER=".ga-test-run"

# ga_remote_dir_valid <dir> - absolute, no shell metacharacters, no "..", not
# a top-level directory. Returns 1 and says why otherwise.
ga_remote_dir_valid() {
    case "$1" in
        *[!A-Za-z0-9._/-]*|*/../*|*/..|*//*|*/|*/./*|*/.) ;;
        /?*/?*) return 0 ;;
    esac
    echo "ERROR: refusing '$1' as the device working directory: it must be an absolute" >&2
    echo "       path at least two levels deep, without '..' or special characters." >&2
    return 1
}

# ga_remote_token <owner> - a marker value that is safe inside single quotes.
ga_remote_token() {
    printf '%s:%s:%s' "$(printf '%s' "$1" | tr -cd 'A-Za-z0-9@._-')" "$$" "$(date +%s)"
}

# ga_remote_prepare_cmd <dir> <token> - device script; prints exactly one of
# GA_DIR=ready | no-data-partition | foreign | busy | failed
# busy = suites of an earlier run are executing from it (a forced or stale lock, or
# a runner that takes none); deleting it would pull the files out from under them.
# ONE line and no `exit`: serial mode types it into an interactive console. The
# answers are written as re''ady etc. so that the console's echo of the command
# can never be read as the answer.
ga_remote_prepare_cmd() {
    printf "d='%s'; " "$1"
    printf 'if case $d in /mnt/data/*) ! mountpoint -q /mnt/data ;; *) false ;; esac; then echo GA_DIR=no-data-parti%s; ' "''tion"
    printf 'elif [ -h $d ] || { [ -e $d ] && [ ! -d $d ]; } || { [ -d $d ] && [ ! -f $d/%s ]; }; then echo GA_DIR=fore%s; ' "$GA_DIR_MARKER" "''ign"
    printf 'elif grep -qs "$d/[A-Za-z0-9_/-]*[.]s[h]" /proc/[0-9]*/cmdline; then echo GA_DIR=bu%s; ' "''sy"
    printf "elif rm -rf \$d && mkdir -p \"\$(dirname \$d)\" && mkdir -m 700 \$d && echo '%s' > \$d/%s; then echo GA_DIR=re%s; " "$2" "$GA_DIR_MARKER" "''ady"
    printf 'else echo GA_DIR=fai%s; fi\n' "''led"
}

# ga_remote_cleanup_cmd <dir> <token> - remove the directory if it is still ours
# and nothing runs from it. An interrupted run (^C, lost ssh session) reaches this
# while its suites may still be executing on the device; then it prints
# GA_DIR=busy and removes nothing. The [h] keeps this command's own processes
# from matching the pattern.
ga_remote_cleanup_cmd() {
    printf "d='%s'; " "$1"
    printf 'if grep -qs "$d/[A-Za-z0-9_/-]*[.]s[h]" /proc/[0-9]*/cmdline; then echo GA_DIR=bu%s; ' "''sy"
    printf "else grep -qx '%s' \$d/%s 2>/dev/null && rm -rf \$d; fi" "$2" "$GA_DIR_MARKER"
}

# ga_remote_dir_explain <state> <dir> - what a state other than "ready" means.
ga_remote_dir_explain() {
    case "$1" in
        no-data-partition)
            echo "ERROR: /mnt/data is not mounted on the device, so $2 is not usable."
            echo "       Nothing was copied and there is no fallback to /tmp. Fix the data"
            echo "       partition, or name another directory: GA_TEST_REMOTE_DIR=/path" ;;
        foreign)
            echo "ERROR: $2 exists on the device and was not created by a test run"
            echo "       (no $GA_DIR_MARKER in it). It is left untouched. Look at it, then remove"
            echo "       it by hand or name another directory: GA_TEST_REMOTE_DIR=/path" ;;
        busy)
            echo "ERROR: suites of an earlier run are executing from $2."
            echo "       Nothing was touched. Wait for that run to end, or reboot the device." ;;
        *)
            echo "ERROR: could not create $2 on the device." ;;
    esac >&2
}
