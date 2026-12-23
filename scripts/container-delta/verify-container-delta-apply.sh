#!/usr/bin/env bash
# verify-container-delta-apply.sh — PROVE a container delta: apply it with the pinned decoder against the
# merged root of the BASE image and compare the result with the target image (WP6 W1b/c).
#
#   verify-container-delta-apply.sh --apply <ga-oci-delta-apply> --delta <x.ocidelta> --from <base.oci-archive> \
#       --to <target.oci-archive> [--source <archive whose root is the source-root; default --from>] \
#       [--runner <qemu-aarch64-static|qemu-arm-static>] \
#       [--registry-config <file> --registry-config-digest <sha256:..> --load-proof <classic|containerd>=<unix://sock>=<data root> ...] \
#       [--mutate-file <path in the root>] [--mutate-large]
#
# Needs root (the decoder refuses otherwise; the base root is extracted with owners; GA_CDX_TEST=1 waives it for the unit
# tests with a fake decoder). The base layers are merged in order with whiteouts into a scratch dir; the decoder runs with
# that dir as source-root. Then, per layer i of the TARGET manifest:
#   - the rebuilt layer's compressed digest AND diff_id equal the target's, and the rebuilt blob is re-hashed (blob sha256 =
#     digest, decompressed sha256 = diff_id: recomputed, not trusted);
#   - a layer that is ABSENT from the decoder's output ("reused") must have its diff_id in the base image's diff_ids, the base
#     manifest's layer for that diff_id must carry the target's compressed digest, and that blob in the BASE archive must
#     hash to that digest and decompress to that diff_id. A layer that is neither rebuilt nor in the base is refused.
# The decoder's config blob is re-hashed (sha256 of the bytes = the digest the manifest names, = the target's).
# With --registry-config: the registry's exact config blob must hash to --registry-config-digest and carry the target's
# rootfs.diff_ids; a docker-archive built from THAT config plus the rebuilt/base layers is loaded into the daemon at
# each --load-proof daemon (a THROWAWAY daemon the caller started; the default sockets are refused, and its data root must be
# the one given). classic store (overlay2): the loaded image ID must equal the registry config digest. containerd image store
# (Docker's containerd snapshotter; the image ID is the manifest digest there): RootFS.Layers must equal the target's
# diff_ids and the config blob of the stored image (read back with docker save) must hash to the registry config digest.
# The image is removed afterwards. A layer path with "..", an absolute path, or one that resolves outside the work dir is
# refused BEFORE anything is deleted or extracted (whiteout handling).
# --runner: a static qemu-user binary for a foreign-arch decoder, by name (qemu-aarch64-static | qemu-arm-static), one word.
# Exit: 0 verified; 3 the decoder refused (rc 1) - a wrong source root is caught HERE; 4 the decoder said ok but a check
# failed - caught by THIS verify; 2 usage/environment. Last line: "verify: <verdict>".
# shellcheck disable=SC2015  # `[ tests ] || { msg; exit }` lines
set -uo pipefail
APPLY="" RUN="" DELTA="" FROM="" TO="" SRC="" MUT="" MUTL=0 RCFG="" RCFG_D="" LP=()
while [ $# -gt 0 ]; do case "$1" in
  --apply) APPLY="${2:-}"; shift 2 ;; --runner) RUN="${2:-}"; shift 2 ;; --delta) DELTA="${2:-}"; shift 2 ;; --from) FROM="${2:-}"; shift 2 ;;
  --to) TO="${2:-}"; shift 2 ;; --source) SRC="${2:-}"; shift 2 ;; --mutate-file) MUT="${2:-}"; shift 2 ;; --mutate-large) MUTL=1; shift ;;
  --registry-config) RCFG="${2:-}"; shift 2 ;; --registry-config-digest) RCFG_D="${2:-}"; shift 2 ;;
  --load-proof) LP+=("${2:-}"); shift 2 ;;
  *) echo "verify-container-delta-apply: unknown argument $1" >&2; exit 2 ;; esac; done
SRC="${SRC:-$FROM}"
for f in "$APPLY" "$DELTA" "$FROM" "$TO" "$SRC"; do [ -f "$f" ] || { echo "verify-container-delta-apply: no such file '$f'" >&2; exit 2; }; done
{ [ "$(id -u)" -eq 0 ] || [ "${GA_CDX_TEST:-}" = 1 ]; } || { echo "verify-container-delta-apply: must run as root" >&2; exit 2; }
if [ -n "$RUN" ]; then
  case "$RUN" in *[[:space:]]*) echo "verify-container-delta-apply: --runner is one word" >&2; exit 2 ;; esac
  case "$(basename -- "$RUN")" in qemu-aarch64-static|qemu-arm-static) ;; *) echo "verify-container-delta-apply: --runner must be qemu-aarch64-static or qemu-arm-static" >&2; exit 2 ;; esac
fi
if [ -n "$RCFG" ]; then
  [ -f "$RCFG" ] && [[ "$RCFG_D" =~ ^sha256:[0-9a-f]{64}$ ]] && [ "${#LP[@]}" -gt 0 ] || { echo "verify-container-delta-apply: --registry-config needs the file, --registry-config-digest and at least one --load-proof" >&2; exit 2; }
  for lp in "${LP[@]}"; do
    IFS='=' read -r st dh dr <<<"$lp"
    case "$st" in classic|containerd) ;; *) echo "verify-container-delta-apply: --load-proof store must be classic or containerd" >&2; exit 2 ;; esac
    case "$dh" in unix:///var/run/docker.sock|unix:///run/docker.sock|unix://) echo "verify-container-delta-apply: refusing the default docker socket" >&2; exit 2 ;; unix://*) ;; *) echo "verify-container-delta-apply: --load-proof host must be a unix:// socket" >&2; exit 2 ;; esac
    [ -n "$dr" ] || { echo "verify-container-delta-apply: --load-proof needs the data root" >&2; exit 2; }
  done
fi
: "${TMPDIR:?set TMPDIR to a scratch directory}"
W="$(mktemp -d "$TMPDIR/ga-vcda.XXXXXX")"; LOADED=""
LOADED_DH=""
trap '[ -z "$LOADED" ] || docker -H "$LOADED_DH" rmi -f "$LOADED" >/dev/null 2>&1; rm -rf "$W"' EXIT
tarx() { tar -xOf "$1" "$2"; }
mdig() { tarx "$1" index.json | jq -r '.manifests[0].digest'; }
manifest() { local d; d="$(mdig "$1")"; tarx "$1" "blobs/sha256/${d#sha256:}"; }
config() { local c; c="$(manifest "$1" | jq -r .config.digest)"; tarx "$1" "blobs/sha256/${c#sha256:}"; }
sha() { sha256sum | cut -d' ' -f1; }
# unpack <archive> <blob digest> -> the decompressed tar stream on stdout (gzip, zstd or plain, by magic bytes)
unpack() {
  local m; m="$(tarx "$1" "blobs/sha256/${2#sha256:}" | head -c 4 | od -An -tx1 | tr -d ' \n')"
  case "$m" in 1f8b*) tarx "$1" "blobs/sha256/${2#sha256:}" | gunzip ;; 28b52ffd) tarx "$1" "blobs/sha256/${2#sha256:}" | zstd -dc ;; *) tarx "$1" "blobs/sha256/${2#sha256:}" ;; esac
}
mkdir "$W/src" "$W/t"
# layers are gzip or zstd (GNU tar detects the compression of a file by itself; zstd needs the zstd binary)
if manifest "$SRC" | jq -e '[.layers[].mediaType] | any(test("zstd"))' >/dev/null; then
  command -v zstd >/dev/null 2>&1 || { echo "verify-container-delta-apply: the base image has zstd layers and zstd is not installed" >&2; exit 2; }
fi
# unsafe <path>: true if a layer path is absolute or has a ".." component (lexical; nothing is resolved here)
unsafe() { case "$1" in /*|..|../*|*/..|*/../*) return 0 ;; esac; return 1; }
# in_root <dir path>: the real directory inside $W/src that <dir path> names, with symlinks resolved CHROOT-style: an absolute
# link target is relative to $W/src, ".." at the root stays at the root, so nothing can leave $W/src (a plain `rm -rf $W/src/a/b`
# would follow an absolute symlink `a -> /usr/lib` to the HOST's /usr/lib). 40 link hops at most.
in_root() {
  local q=() lq=() cur="" part cand link hops=0
  IFS=/ read -ra q <<<"$1"
  while [ "${#q[@]}" -gt 0 ]; do
    part="${q[0]}"; q=("${q[@]:1}")
    case "$part" in ""|.) continue ;; ..) case "$cur" in */*) cur="${cur%/*}" ;; *) cur="" ;; esac; continue ;; esac
    cand="${cur:+$cur/}$part"
    if [ -L "$W/src/$cand" ]; then
      hops=$((hops + 1)); [ "$hops" -le 40 ] || { echo "verify: CHECK FAILED: too many symbolic links resolving '$1'" >&2; return 1; }
      link="$(readlink "$W/src/$cand")"
      case "$link" in /*) cur="" ;; esac
      IFS=/ read -ra lq <<<"$link"; q=("${lq[@]}" "${q[@]}")
    else cur="$cand"; fi
  done
  printf '%s\n' "$W/src${cur:+/$cur}"
}
for l in $(manifest "$SRC" | jq -r '.layers[].digest'); do
  tarx "$SRC" "blobs/sha256/${l#sha256:}" > "$W/layer.tgz"
  tar -tf "$W/layer.tgz" > "$W/names.list" || { echo "verify: CHECK FAILED: cannot list layer $l"; exit 4; }
  while IFS= read -r e; do
    if unsafe "$e"; then echo "verify: CHECK FAILED: layer $l has the unsafe path '$e' (.. or absolute): refused before anything is deleted or extracted"; exit 4; fi
  done < "$W/names.list"
  grep -E '(^|/)\.wh\.' "$W/names.list" > "$W/wh.list" || true
  while IFS= read -r e; do
    d="$(dirname "$e")"; n="$(basename "$e")"
    pd="$(in_root "$d")" || exit 4          # the parent directory, resolved inside the root
    case "$pd/" in "$W/src/"*) ;; *) echo "verify: CHECK FAILED: layer $l: the whiteout '$e' resolves outside the work dir: refused"; exit 4 ;; esac
    if [ "$n" = ".wh..wh..opq" ]; then find "$pd" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
    else rm -rf "${pd:?}/${n#.wh.}"; fi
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
if [ -n "$RUN" ]; then "$RUN" "$APPLY" "$DELTA" "$W/out.oci" "$W/t" "$W/src" > "$W/apply.out" 2> "$W/apply.err"; rc=$?
else "$APPLY" "$DELTA" "$W/out.oci" "$W/t" "$W/src" > "$W/apply.out" 2> "$W/apply.err"; rc=$?; fi
tail -3 "$W/apply.out"
if [ "$rc" -ne 0 ]; then tail -3 "$W/apply.err" | cut -c1-300; echo "verify: DECODER REFUSED (rc $rc)"; exit 3; fi
grep -q 'result: ok' "$W/apply.out" || { echo "verify: decoder rc 0 without 'result: ok'"; exit 4; }
OUT="$W/out.oci"; manifest "$TO" > "$W/tm.json"; manifest "$OUT" > "$W/rm.json"; config "$TO" > "$W/tc.json"; config "$OUT" > "$W/rc.json"
bad=0
# the decoder's config blob: re-hash the bytes, not only the digest the manifest states
tcd="$(jq -r .config.digest "$W/tm.json")"; rcd="$(jq -r .config.digest "$W/rm.json")"
[ "sha256:$(sha < "$W/rc.json")" = "$rcd" ] || { echo "config: the decoder's config blob hashes to sha256:$(sha < "$W/rc.json"), its manifest says $rcd"; bad=1; }
[ "$rcd" = "$tcd" ] || { echo "config digest differs (decoder $rcd, target $tcd)"; bad=1; }
n="$(jq '.layers | length' "$W/tm.json")"
[ "$n" = "$(jq '.layers | length' "$W/rm.json")" ] || { echo "verify: layer count differs"; exit 4; }
tarx "$FROM" "blobs/sha256/$(manifest "$FROM" | jq -r '.config.digest[7:]')" | jq -r '.rootfs.diff_ids[]' > "$W/base.diffids"
manifest "$FROM" | jq -r '.layers[].digest' > "$W/base.digests"
eq=0
for i in $(seq 0 $((n - 1))); do
  td="$(jq -r ".layers[$i].digest" "$W/tm.json")"; rd="$(jq -r ".layers[$i].digest" "$W/rm.json")"
  tdi="$(jq -r ".rootfs.diff_ids[$i]" "$W/tc.json")"; rdi="$(jq -r ".rootfs.diff_ids[$i]" "$W/rc.json")"
  if tar -tf "$OUT" "blobs/sha256/${rd#sha256:}" >/dev/null 2>&1; then
    kind=rebuilt
    h="$(tarx "$OUT" "blobs/sha256/${rd#sha256:}" | sha)"; hd="$(unpack "$OUT" "$rd" | sha)"
    { [ "$h" = "${rd#sha256:}" ] && [ "sha256:$hd" = "$rdi" ]; } || { echo "layer $i: rebuilt blob does not hash to its own digest/diff_id"; bad=1; }
  else
    kind=reused
    # absent from the decoder's output: it must be the BASE's layer for this diff_id, from the base archive, with the target's digest
    j="$(grep -nx "$tdi" "$W/base.diffids" | head -1 | cut -d: -f1)"
    if [ -z "$j" ]; then echo "layer $i: neither rebuilt nor in the base image (diff_id ${tdi:7:12} is not among the base's diff_ids)"; bad=1
    elif [ "$(sed -n "${j}p" "$W/base.digests")" != "$td" ]; then echo "layer $i: the base's layer for this diff_id has another compressed digest than the target's"; bad=1
    elif ! tar -tf "$FROM" "blobs/sha256/${td#sha256:}" >/dev/null 2>&1; then echo "layer $i: the blob is not in the base archive"; bad=1
    else
      h="$(tarx "$FROM" "blobs/sha256/${td#sha256:}" | sha)"; hd="$(unpack "$FROM" "$td" | sha)"
      { [ "$h" = "${td#sha256:}" ] && [ "sha256:$hd" = "$tdi" ]; } || { echo "layer $i: the base archive's blob does not hash to the digest/diff_id"; bad=1; }
    fi
  fi
  if [ "$td" = "$rd" ] && [ "$tdi" = "$rdi" ]; then eq=$((eq + 1)); r=equal; else r="DIFFERS (digest ${rd:7:12} vs ${td:7:12}, diff_id equal=$([ "$tdi" = "$rdi" ] && echo yes || echo no))"; bad=1; fi
  echo "layer $i $kind $r"
done
echo "layers: $eq of $n equal"
[ "$bad" -eq 0 ] || { echo "verify: CHECK FAILED"; exit 4; }

# the registry's own config blob, and real throwaway dockerds that load an image built from it
if [ -n "$RCFG" ]; then
  [ "sha256:$(sha < "$RCFG")" = "$RCFG_D" ] || { echo "registry config: the file hashes to sha256:$(sha < "$RCFG"), not $RCFG_D"; echo "verify: CHECK FAILED"; exit 4; }
  [ "$(jq -c '.rootfs.diff_ids' "$RCFG")" = "$(jq -c '.rootfs.diff_ids' "$W/tc.json")" ] || { echo "registry config: rootfs.diff_ids differ from the target's"; echo "verify: CHECK FAILED"; exit 4; }
  A="$W/dockerarchive"; mkdir "$A"; cp "$RCFG" "$A/${RCFG_D#sha256:}.json"; lay=()
  for i in $(seq 0 $((n - 1))); do
    td="$(jq -r ".layers[$i].digest" "$W/tm.json")"
    if tar -tf "$OUT" "blobs/sha256/${td#sha256:}" >/dev/null 2>&1; then unpack "$OUT" "$td" > "$A/l$i.tar"; else unpack "$FROM" "$td" > "$A/l$i.tar"; fi
    lay+=("l$i.tar")
  done
  tag="ga-vcda-proof:$$"
  jq -nc --arg c "${RCFG_D#sha256:}.json" --arg t "$tag" '[{Config: $c, RepoTags: [$t], Layers: $ARGS.positional}]' --args "${lay[@]}" > "$A/manifest.json"
  ( cd "$A" && tar -cf "$W/docker-archive.tar" manifest.json "${RCFG_D#sha256:}.json" "${lay[@]}" )
  rm -rf "$A"
  for lp in "${LP[@]}"; do
    IFS='=' read -r st DH DROOT <<<"$lp"
    got="$(docker -H "$DH" info -f '{{.DockerRootDir}}' 2>/dev/null)"
    [ "$got" = "$DROOT" ] || { echo "verify-container-delta-apply: the daemon at $DH has data root '$got', not the throwaway $DROOT: refused" >&2; exit 2; }
    drv="$(docker -H "$DH" info -f '{{.Driver}}' 2>/dev/null)"; ver="$(docker -H "$DH" info -f '{{.ServerVersion}}' 2>/dev/null)"
    if [ "$st" = classic ]; then [ "$drv" = overlay2 ] || { echo "verify-container-delta-apply: the classic-store daemon must use overlay2 (got '$drv')" >&2; exit 2; }
    else [ "$drv" = overlayfs ] || { echo "verify-container-delta-apply: the containerd-store daemon must report the overlayfs snapshotter (got '$drv')" >&2; exit 2; }; fi
    lo="$(docker -H "$DH" load -i "$W/docker-archive.tar" 2>&1)" || { echo "$lo" | tail -2; echo "verify: the throwaway dockerd ($st store, Docker $ver) refused the image built from the registry config"; exit 4; }
    LOADED="$tag"; LOADED_DH="$DH"
    if [ "$st" = classic ]; then
      id="$(docker -H "$DH" image inspect --format '{{.Id}}' "$tag" 2>/dev/null)"
      [ "$id" = "$RCFG_D" ] || { echo "registry config: the loaded image ID is $id, not the registry config digest $RCFG_D"; echo "verify: CHECK FAILED"; exit 4; }
      echo "load proof classic store (Docker $ver): loaded image ID $id == registry config digest $RCFG_D"
    else
      lyr="$(docker -H "$DH" image inspect --format '{{json .RootFS.Layers}}' "$tag" 2>/dev/null)"
      [ "$(jq -c . <<<"$lyr")" = "$(jq -c '.rootfs.diff_ids' "$W/tc.json")" ] || { echo "registry config: the containerd-store image's RootFS.Layers differ from to.diff_ids"; echo "verify: CHECK FAILED"; exit 4; }
      docker -H "$DH" save "$tag" -o "$W/c8d-save.tar" 2>/dev/null || { echo "verify: docker save failed on the containerd-store daemon"; exit 4; }
      cdg="$(tarx "$W/c8d-save.tar" index.json | jq -r '.manifests[0].digest')"
      mm="$(tarx "$W/c8d-save.tar" "blobs/sha256/${cdg#sha256:}")"
      if jq -e '.manifests' <<<"$mm" >/dev/null 2>&1; then mm="$(tarx "$W/c8d-save.tar" "blobs/sha256/$(jq -r '.manifests[0].digest[7:]' <<<"$mm")")"; fi
      scd="$(jq -r '.config.digest' <<<"$mm")"
      [ "$scd" = "$RCFG_D" ] && [ "sha256:$(tarx "$W/c8d-save.tar" "blobs/sha256/${scd#sha256:}" | sha)" = "$RCFG_D" ] || { echo "registry config: the containerd store's config blob is $scd, not the registry config digest $RCFG_D"; echo "verify: CHECK FAILED"; exit 4; }
      echo "load proof containerd store (Docker $ver): RootFS.Layers == to.diff_ids ($n layers) and config blob $scd == registry config digest $RCFG_D (image ID there is the manifest digest $(docker -H "$DH" image inspect --format '{{.Id}}' "$tag" 2>/dev/null))"
      rm -f "$W/c8d-save.tar"
    fi
    docker -H "$DH" rmi -f "$tag" >/dev/null 2>&1; LOADED=""
  done
fi
echo "verify: VERIFIED"
