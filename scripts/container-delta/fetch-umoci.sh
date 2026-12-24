#!/usr/bin/env bash
# fetch-umoci.sh <out-file> — download the pinned umoci (umoci-pins.tsv) and refuse anything whose sha256 is not the pin.
# shellcheck disable=SC2015
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${1:?usage: fetch-umoci.sh <out-file>}"
read -r arch want url < <(awk -F'\t' '$1 == "amd64" { print $1, $2, $3 }' "${GA_CDX_UMOCI_PINS:-$HERE/umoci-pins.tsv}")
[ -n "${want:-}" ] && [ -n "${url:-}" ] || { echo "fetch-umoci: no amd64 pin" >&2; exit 1; }
tmp="$(mktemp "${OUT}.XXXXXX")"; trap 'rm -f "$tmp"' EXIT
curl -fsSL --retry 3 -o "$tmp" "$url"
[ "$(sha256sum "$tmp" | cut -d' ' -f1)" = "$want" ] || { echo "fetch-umoci: sha256 of the download is not the pin ($want)" >&2; exit 1; }
chmod 755 "$tmp"; mv -f "$tmp" "$OUT"; trap - EXIT
echo "fetch-umoci: $OUT ($arch, sha256 $want)"
