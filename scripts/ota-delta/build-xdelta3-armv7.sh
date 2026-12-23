#!/usr/bin/env bash
# build-xdelta3-armv7.sh — kept name for existing callers (CI, docs): the armv7
# (iHost) decoder. The build itself is build-xdelta3.sh.
set -euo pipefail
exec "$(dirname "$0")/build-xdelta3.sh" armv7 "${1:?usage: build-xdelta3-armv7.sh <out-file>}"
