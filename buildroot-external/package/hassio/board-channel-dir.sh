#!/bin/sh
# board-channel-dir.sh <board> <channel>
#
# Prints the haos-version SUBDIRECTORY (below HASSIO_VERSION_URL, line/1.6/) that a
# board reads its channel files from, or "none" for the line directory itself.
# The ONLY definition of that rule (Odoo #2176 B1b, ADR-0055 amendment 2026-12-15):
# patch 0138 (hassio.mk: what the bake reads, what /etc/ga-version-url says, so what
# the device polls), run_build_tests.sh (XVER-00/09, GVU-02), scan-cves.sh and
# check-images.sh all ask it.
#
#   ihost   any channel  ->  none       line/1.6/{stable,rc,dev}.json, unchanged
#   dsgw210 stable       ->  dsgw210/   line/1.6/dsgw210/{stable,rc}.json: the DSGW's own
#                                       rc/final files; the iHost files stay byte-identical
#   dsgw210 dev          ->  none       line/1.6/dev.json is already DSGW-only (DEV-SCOPE)
#   anything else        ->  exit 2     (unknown board, or a DSGW channel without files:
#                                       a guess here would point a device at a file
#                                       nobody maintains)
set -eu
[ "$#" -eq 2 ] || { echo "usage: $0 <board> <channel>" >&2; exit 2; }
board=$1 chan=$2
case "$board" in
  ihost)
    case "$chan" in stable|beta|dev) echo none ;; *) echo "board-channel-dir: unknown channel '$chan'" >&2; exit 2 ;; esac ;;
  dsgw210)
    case "$chan" in
      stable) echo dsgw210/ ;;
      dev)    echo none ;;
      *)      echo "board-channel-dir: dsgw210 has no '$chan' channel files (stable -> line/1.6/dsgw210/, dev -> line/1.6/dev.json)" >&2; exit 2 ;;
    esac ;;
  *) echo "board-channel-dir: unknown board '$board' (ihost, dsgw210)" >&2; exit 2 ;;
esac
