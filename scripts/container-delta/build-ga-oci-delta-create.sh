#!/usr/bin/env bash
# build-ga-oci-delta-create.sh — build the STATIC ga-oci-delta-create tool (WP6 container delta,
# builder side): the same pinned golang image, oci-delta commit + tree and blockwriter patch as
# the decoder, built by the SAME script (build-ga-oci-delta-apply.sh, GA_OCI_DELTA_TOOL=...),
# pinned in ga-oci-delta-create-pins.tsv for amd64 only (it runs on the build host, never on a
# device).
#
#   build-ga-oci-delta-create.sh amd64 <out-file>
#   build-ga-oci-delta-create.sh --verify amd64 <file>   # compare a file with the pin
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
case "${1:-}" in
  amd64) ;;
  --verify) [ "${2:-}" = amd64 ] || { echo "build-ga-oci-delta-create: only amd64 is pinned" >&2; exit 2; } ;;
  *) echo "usage: build-ga-oci-delta-create.sh amd64 <out-file> | --verify amd64 <file>" >&2; exit 2 ;;
esac
export GA_OCI_DELTA_TOOL=ga-oci-delta-create
exec "$HERE/build-ga-oci-delta-apply.sh" "$@"
