#!/usr/bin/env bash
# verify-container-delta-apply.sh — PROVE a container delta: apply it with the pinned decoder against the
# merged root of the BASE image and compare every rebuilt layer with the target image (WP6 W1b/c).
#
#   verify-container-delta-apply.sh --apply <ga-oci-delta-apply> --delta <x.ocidelta> --from <base.oci-archive> \
#       --to <target.oci-archive> [--source <archive whose root is used as source-root; default --from>] [--runner "<qemu-user cmd>"] [--docker-load] [--mutate-file <path in the root>] [--mutate-large]
#
# Needs root (the decoder refuses otherwise; the base root is extracted with owners). The base layers are merged in
# order with whiteouts into a scratch dir; the decoder runs with that dir as source-root; then, per layer of the
# TARGET manifest: the rebuilt layer's compressed digest and diff_id must equal the target's, and the rebuilt blob is
# re-hashed (blob sha256 = digest, gunzip sha256 = diff_id: recomputed, not trusted). --docker-load additionally
# `docker load`s the rebuilt archive and removes only the image it loaded.
# Exit: 0 verified; 3 the decoder refused (rc 1) - a wrong source root is caught HERE; 4 the decoder said ok but a
# digest differs - caught by THIS verify; 2 usage/environment. Last line: "verify: <verdict>".
# --runner prefixes the decoder, e.g. qemu-aarch64-static for a foreign-arch static decoder (no binfmt needed).
set -uo pipefail
APPLY="" RUN="" DELTA="" FROM="" TO="" SRC="" DL=0 MUT="" MUTL=0
while [ $# -gt 0 ]; do case "$1" in
  --apply) APPLY="${2:-}"; shift 2 ;; --runner) RUN="${2:-}"; shift 2 ;; --delta) DELTA="${2:-}"; shift 2 ;; --from) FROM="${2:-}"; shift 2 ;;
  --to) TO="${2:-}"; shift 2 ;; --source) SRC="${2:-}"; shift 2 ;; --docker-load) DL=1; shift ;; --mutate-file) MUT="${2:-}"; shift 2 ;; --mutate-large) MUTL=1; shift ;;
  *) echo "verify-container-delta-apply: unknown argument $1" >&2; exit 2 ;; esac; done
SRC="${SRC:-$FROM}"
for f in "$APPLY" "$DELTA" "$FROM" "$TO" "$SRC"; do [ -f "$f" ] || { echo "verify-container-delta-apply: no such file '$f'" >&2; exit 2; }; done
[ "$(id -u)" -eq 0 ] || { echo "verify-container-delta-apply: must run as root" >&2; exit 2; }
: "${TMPDIR:?set TMPDIR to a scratch directory}"
W="$(mktemp -d "$TMPDIR/ga-vcda.XXXXXX")"; LOADED=""
trap '[ -z "$LOADED" ] || docker rmi "$LOADED" >/dev/null 2>&1; rm -rf "$W"' EXIT
tarx() { tar -xOf "$1" "$2"; }
mdig() { tarx "$1" index.json | jq -r '.manifests[0].digest'; }
manifest() { local d; d="$(mdig "$1")"; tarx "$1" "blobs/sha256/${d#sha256:}"; }
config() { local c; c="$(manifest "$1" | jq -r .config.digest)"; tarx "$1" "blobs/sha256/${c#sha256:}"; }
mkdir "$W/src" "$W/t"
# layers are gzip or zstd (GNU tar detects the compression of a file by itself; zstd needs the zstd binary)
if manifest "$SRC" | jq -e '[.layers[].mediaType] | any(test("zstd"))' >/dev/null; then
  command -v zstd >/dev/null 2>&1 || { echo "verify-container-delta-apply: the base image has zstd layers and zstd is not installed" >&2; exit 2; }
fi
for l in $(manifest "$SRC" | jq -r '.layers[].digest'); do
  tarx "$SRC" "blobs/sha256/${l#sha256:}" > "$W/layer.tgz"
  tar -tf "$W/layer.tgz" | grep -E '(^|/)\.wh\.' > "$W/wh.list" || true
  while IFS= read -r e; do
    d="$(dirname "$e")"; n="$(basename "$e")"
    if [ "$n" = ".wh..wh..opq" ]; then find "$W/src/$d" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
    else rm -rf "${W:?}/src/$d/${n#.wh.}"; fi
  done < "$W/wh.list"
  tar -xpf "$W/layer.tgz" -C "$W/src" --numeric-owner --exclude='.wh.*' --exclude='*/.wh.*'
done
rm -f "$W/layer.tgz"
if [ -n "$MUT" ]; then   # negative test: a base root with ONE file changed (the first byte overwritten)
  [ -f "$W/src/$MUT" ] || { echo "verify-container-delta-apply: --mutate-file: $MUT is not in the base root" >&2; exit 2; }
  printf 'X' | dd of="$W/src/$MUT" bs=1 count=1 conv=notrunc 2>/dev/null
fi
if [ "$MUTL" = 1 ]; then   # negative test: every regular file over 100 KB of the base root has its first 8 bytes overwritten
  find "$W/src" -type f -size +100k -exec sh -c 'printf XXXXXXXX | dd of="$1" bs=8 count=1 conv=notrunc 2>/dev/null' sh {} \; ; echo "mutated $(find "$W/src" -type f -size +100k | wc -l) files"
fi
${RUN:+$RUN} "$APPLY" "$DELTA" "$W/out.oci" "$W/t" "$W/src" > "$W/apply.out" 2> "$W/apply.err"; rc=$?
tail -3 "$W/apply.out"
if [ "$rc" -ne 0 ]; then tail -3 "$W/apply.err" | cut -c1-300; echo "verify: DECODER REFUSED (rc $rc)"; exit 3; fi
grep -q 'result: ok' "$W/apply.out" || { echo "verify: decoder rc 0 without 'result: ok'"; exit 4; }
OUT="$W/out.oci"; manifest "$TO" > "$W/tm.json"; manifest "$OUT" > "$W/rm.json"; config "$TO" > "$W/tc.json"; config "$OUT" > "$W/rc.json"
n="$(jq '.layers | length' "$W/tm.json")"; bad=0
[ "$n" = "$(jq '.layers | length' "$W/rm.json")" ] || { echo "verify: layer count differs"; exit 4; }
eq=0
for i in $(seq 0 $((n - 1))); do
  td="$(jq -r ".layers[$i].digest" "$W/tm.json")"; rd="$(jq -r ".layers[$i].digest" "$W/rm.json")"
  tdi="$(jq -r ".rootfs.diff_ids[$i]" "$W/tc.json")"; rdi="$(jq -r ".rootfs.diff_ids[$i]" "$W/rc.json")"
  if tar -tf "$OUT" "blobs/sha256/${rd#sha256:}" >/dev/null 2>&1; then
    h="$(tarx "$OUT" "blobs/sha256/${rd#sha256:}" | sha256sum | cut -d' ' -f1)"; hd="$(tarx "$OUT" "blobs/sha256/${rd#sha256:}" | gunzip | sha256sum | cut -d' ' -f1)"
    { [ "$h" = "${rd#sha256:}" ] && [ "sha256:$hd" = "$rdi" ]; } || { echo "layer $i: rebuilt blob does not hash to its own digest/diff_id"; bad=1; }
    kind=rebuilt
  else kind=reused; fi
  if [ "$td" = "$rd" ] && [ "$tdi" = "$rdi" ]; then eq=$((eq + 1)); r=equal; else r="DIFFERS (digest ${rd:7:12} vs ${td:7:12}, diff_id equal=$([ "$tdi" = "$rdi" ] && echo yes || echo no))"; bad=1; fi
  echo "layer $i $kind $r"
done
[ "$(jq -r .config.digest "$W/tm.json")" = "$(jq -r .config.digest "$W/rm.json")" ] || { echo "config digest differs"; bad=1; }
echo "layers: $eq of $n equal"
[ "$bad" -eq 0 ] || { echo "verify: DIGEST MISMATCH"; exit 4; }
if [ "$DL" = 1 ]; then
  cfg="$(jq -r .config.digest "$W/rm.json")"
  if docker image inspect "$cfg" >/dev/null 2>&1; then echo "an image with this ID already exists here: not loading (it would be removed afterwards)"; echo "verify: VERIFIED (docker load skipped: image already present)"; exit 0; fi
  if lo="$(docker load -i "$OUT" 2>&1)"; then
    LOADED="$(echo "$lo" | sed -n 's/^Loaded image ID: //p; s/^Loaded image: //p' | tail -1)"
    echo "docker load accepted the rebuilt OCI archive ($LOADED)"
  else
    echo "docker load refused the OCI archive: $(echo "$lo" | tail -1)"
    # the OCI archive is not a docker-archive: try the transport that converts (skopeo -> docker-daemon, throwaway tag)
    command -v skopeo >/dev/null 2>&1 || { echo "verify: docker load refused and skopeo is not available"; exit 4; }
    # the decoder's archive holds only the REBUILT layers (the unchanged ones are the device's own): complete it from the
    # base archive (same digests) before the daemon sees it
    mkdir "$W/oci" && tar -xf "$OUT" -C "$W/oci" && missing=0
    for l in $(jq -r '.layers[].digest' "$W/rm.json"); do
      [ -f "$W/oci/blobs/sha256/${l#sha256:}" ] || { tarx "$FROM" "blobs/sha256/${l#sha256:}" > "$W/oci/blobs/sha256/${l#sha256:}" 2>/dev/null && missing=$((missing + 1)); }
    done
    echo "the decoder's archive lacked $missing unchanged layer blob(s); completed from the base archive"
    skopeo copy --quiet "oci:$W/oci" "docker-daemon:ga-vcda-throwaway:$$" >"$W/sk.out" 2>&1 \
      || { tail -2 "$W/sk.out"; echo "verify: the daemon refused the rebuilt image via skopeo too"; exit 4; }
    LOADED="ga-vcda-throwaway:$$"
    echo "the daemon accepted the rebuilt image through skopeo docker-daemon ($LOADED); plain docker load of the OCI archive did not"
  fi
fi
echo "verify: VERIFIED"
