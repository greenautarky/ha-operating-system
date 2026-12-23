#!/usr/bin/env bash
# mkoci.sh — build a tiny, deterministic OCI image archive (oci-archive: index.json, oci-layout,
# blobs/sha256/...) from layer directories, for the container-delta tests. No registry, no docker.
#   mkoci.sh <out.tar> <architecture: arm64|arm|amd64> <layer-dir> [<layer-dir> ...]
# GA_MKOCI_GZIP overrides the compressor (a command reading stdin, writing stdout): the committed fixtures/ pair was made with a Go
# compress/gzip default-level filter, like the registry's layers.
# A layer argument "@file.tar" is used as the layer tar as it is (crafted layers for negative tests).
# Layers are gzip-compressed tars in the order given; the config carries the diff_ids.
set -euo pipefail
OUT="${1:?usage: mkoci.sh <out.tar> <arch> <layer-dir>...}"; ARCH="${2:?arch}"; shift 2
: "${TMPDIR:?}"; W="$(mktemp -d "$TMPDIR/mkoci.XXXXXX")"; trap 'rm -rf "$W"' EXIT
mkdir -p "$W/oci/blobs/sha256"
sha() { sha256sum "$1" | cut -d' ' -f1; }
diffids=(); layers=()
for d in "$@"; do
  if [ "${d#@}" != "$d" ]; then cp "${d#@}" "$W/l.tar"   # @file: a ready-made (even hostile) layer tar
  else tar --sort=name --mtime='@0' --owner=0 --group=0 --numeric-owner -cf "$W/l.tar" -C "$d" .; fi
  did="$(sha "$W/l.tar")"; ${GA_MKOCI_GZIP:-gzip -n -9 -c} < "$W/l.tar" > "$W/l.tgz"; cd="$(sha "$W/l.tgz")"
  mv "$W/l.tgz" "$W/oci/blobs/sha256/$cd"
  diffids+=("sha256:$did"); layers+=("$cd:$(stat -c %s "$W/oci/blobs/sha256/$cd")")
done
dj="$(printf '%s\n' "${diffids[@]}" | jq -R . | jq -sc .)"
jq -nc --arg a "$ARCH" --argjson d "$dj" '{architecture: $a, os: "linux", config: {}, rootfs: {type: "layers", diff_ids: $d}}' > "$W/cfg.json"
cfg="$(sha "$W/cfg.json")"; cp "$W/cfg.json" "$W/oci/blobs/sha256/$cfg"
lj="$(for l in "${layers[@]}"; do jq -nc --arg d "sha256:${l%%:*}" --argjson s "${l##*:}" '{mediaType: "application/vnd.oci.image.layer.v1.tar+gzip", digest: $d, size: $s}'; done | jq -sc .)"
jq -nc --arg c "sha256:$cfg" --argjson cs "$(stat -c %s "$W/cfg.json")" --argjson l "$lj" \
  '{schemaVersion: 2, mediaType: "application/vnd.oci.image.manifest.v1+json", config: {mediaType: "application/vnd.oci.image.config.v1+json", digest: $c, size: $cs}, layers: $l}' > "$W/m.json"
m="$(sha "$W/m.json")"; cp "$W/m.json" "$W/oci/blobs/sha256/$m"
jq -nc --arg m "sha256:$m" --argjson s "$(stat -c %s "$W/m.json")" '{schemaVersion: 2, manifests: [{mediaType: "application/vnd.oci.image.manifest.v1+json", digest: $m, size: $s}]}' > "$W/oci/index.json"
echo '{"imageLayoutVersion":"1.0.0"}' > "$W/oci/oci-layout"
tar --sort=name --mtime='@0' --owner=0 --group=0 --numeric-owner -cf "$OUT" -C "$W/oci" index.json oci-layout blobs
