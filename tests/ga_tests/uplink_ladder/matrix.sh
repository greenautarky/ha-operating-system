#!/bin/sh
# uplink ladder - SCENARIO MATRIX (Odoo #2358, Thomas 2026-12-18): the REAL ga-uplink-ladder,
# ~6 h of simulated 120 s ticks per scenario, against a stateful world (rungs with full / limited
# with 3/3 or 1/3 probes / dead / no carrier / carrier without DHCP, transitions, flaps, reboots),
# judged by invariants I0..I8. See matrix/matrix.py for the invariants, their bounds and the world.
#
#   sh tests/ga_tests/uplink_ladder/matrix.sh            CI sample (+ healthy-device golden + mutants)
#   sh tests/ga_tests/uplink_ladder/matrix.sh --full     the whole matrix (~470 scenarios, ~1 h on 14 cores)
#   GA_T_SHELL="busybox sh" ...                          run the ladder under busybox ash (the device shell)
#   MATRIX_JOBS=4                                        parallel scenarios (default: all cores)
#
# Findings the matrix proves on the current ladder are listed in matrix/known-findings.txt: the suite is
# green while they are exactly those, red on any NEW failure, and red again (STALE) once one is fixed.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
LADDER="${LADDER:-$ROOT/buildroot-external/rootfs-overlay/usr/sbin/ga-uplink-ladder}"
command -v python3 >/dev/null 2>&1 || { echo "  FAIL  python3 missing on this host (the matrix must not skip silently)"; exit 1; }
[ -r "$LADDER" ] || { echo "  FAIL  ladder not found: $LADDER"; exit 1; }
MODE=ci; [ "${1:-}" = "--full" ] && MODE=full
exec python3 "$HERE/matrix/matrix.py" --ladder "$LADDER" --shell "${GA_T_SHELL:-sh}" --jobs "${MATRIX_JOBS:-$(nproc 2>/dev/null || echo 2)}" --mode "$MODE" "$@"
