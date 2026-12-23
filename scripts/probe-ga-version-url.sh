#!/usr/bin/env bash
# probe-ga-version-url.sh — run hassio.mk's REAL install recipe into a scratch dir.
#
# Usage: scripts/probe-ga-version-url.sh <hassio.mk> <target-dir>
#
# The image carries /etc/ga-version-url (the haos-version base URL the GA
# Supervisor polls, from 2025.11.5.6). It is written by the hassio package's
# HASSIO_INSTALL_TARGET_CMDS from HASSIO_VERSION_URL. This script evaluates
# THAT recipe with GNU make — never a copy of it — against <target-dir>, so a
# check can read the file a bake would produce without running a bake.
# Consumers: scripts/check-version-url-scope.sh (lint) and
# tests/ga_tests/run_build_tests.sh (XVER-09).
#
# Exit 0 = make ran the recipe. Whether it produced a file, and what is in it,
# is the caller's question: an absent recipe runs as an empty one here.
set -uo pipefail
MK="${1:?usage: $0 <hassio.mk> <target-dir>}"
T="${2:?usage: $0 <hassio.mk> <target-dir>}"
[ -f "$MK" ] || { echo "probe-ga-version-url: hassio.mk not found: $MK" >&2; exit 2; }
command -v make >/dev/null 2>&1 || { echo "probe-ga-version-url: make not available" >&2; exit 2; }
mkdir -p "$T"
# Board + channel (Odoo #2176 B1b): /etc/ga-version-url is HASSIO_VERSION_URL plus the board's
# channel directory (board-channel-dir.sh, the rule patch 0138 calls). PROBE_BOARD / PROBE_CHANNEL
# default to the iHost on stable, which is what every caller asked before the rule existed.
# The board-channel-dir.sh lives in the GA layer of THIS tree; a hassio.mk without patch 0138
# (old trees, fixtures) does not call it and is evaluated exactly as before.
GA_LAYER="$(cd "$(dirname "$0")/.." && pwd)/buildroot-external"
PB="${PROBE_BOARD:-ihost}" PC="${PROBE_CHANNEL:-stable}"
case "$PC" in stable|beta|dev) ;; *) echo "probe-ga-version-url: unknown PROBE_CHANNEL '$PC'" >&2; exit 2 ;; esac
EXTRA=("BR2_EXTERNAL_GA_HAOS_PATH=$GA_LAYER" "BR2_PACKAGE_HASSIO_CHANNEL_$(printf '%s' "$PC" | tr '[:lower:]' '[:upper:]')=y")
case "$PB" in
  ihost) ;;
  dsgw210) EXTRA+=("BR2_EXTERNAL_DSGW210_PATH=$(cd "$(dirname "$0")/.." && pwd)/buildroot-dsgw210") ;;
  *) echo "probe-ga-version-url: unknown PROBE_BOARD '$PB'" >&2; exit 2 ;;
esac
# hassio.mk has no rules of its own and calls $(generic-package), which is
# undefined outside buildroot and expands to nothing. The channel and core
# lookups are not evaluated: BR2_PACKAGE_HASSIO_FULL_CORE is unset here.
# The channel/board context is the caller's (board-channel-dir.sh is asked inside the recipe).
make -s --no-print-directory -f "$MK" -f - TARGET_DIR="$T" "${EXTRA[@]}" 'qstrip=$(strip $(subst ",,$(1)))' ga-version-url-probe <<'EOF'
.PHONY: ga-version-url-probe
ga-version-url-probe:
	$(HASSIO_INSTALL_TARGET_CMDS)
EOF
