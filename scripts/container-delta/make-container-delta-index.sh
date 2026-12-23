#!/usr/bin/env bash
# make-container-delta-index.sh — build the container-delta artefacts of one release for one board
# (WP6 W1b/c, SERVER side; the layout and the schema are the WP6 seam page, sections 2-4):
#
#   releases/<os-version>/<ga-release>/containers/<board>/
#     index.raucb        small RAUC bundle, signed with the OTA release key; compatible
#                        haos-<board>-container-index, [meta.ga-container] index_sha256/release/schema=1
#     index.json         the list of deltas, trusted only through index.raucb
#     <name>-<from>-<to>.ocidelta (+ .sha256)   one oci-delta archive per image that changed
#     status.json        status per image for people and the board table (NOT trusted, not signed)
#
#   make-container-delta-index.sh --board <dsgw210|ihost> --arch <aarch64|armv7> --os-version <v> \
#       --ga-release <BOSv...> --base-release <BOSv...> --out <root> --create-tool <ga-oci-delta-create> \
#       --apply-tool <pinned ga-oci-delta-apply of the board's arch> [--apply-runner <qemu-user command>] \
#       --key <key.pem> --cert <cert.pem> --image '<name>|<image>|<from-ref>|<to-ref>' [--image ...] \
#       [--off] [--authfile <file>] [--keep-archives <dir>] [--generator-repo R --generator-commit C --generator-run N]
#
# Status words (the same as the OS delta; last stdout line "status: <word>"):
#   built      index and deltas published                       exit 0
#   off        --off given, nothing done                        exit 0
#   no_base    no --base-release: there is nothing to diff against  exit 0
#   not_worth  every changed image has delta_bytes >= 0.9 x replaced_bytes (Q3): no delta, no index  exit 0
#   failed     anything else; only the files of THIS run are removed   exit 1
#
# HARD PUBLISH RULE: no delta is published unless THIS script has applied it with the pinned decoder (sha256 checked
# against ga-oci-delta-apply-pins.tsv for the board's arch before use) against the merged root of the base image and
# every rebuilt layer (compressed digest AND diff_id) plus the config digest equals the target (verify-container-delta-apply.sh;
# it runs as root). An image that fails gets NO delta: status.json says {status: failed, reason: verify_failed}, a loud
# "VERIFY FAILED" line goes to stderr, and the device takes the full download. --apply-runner prefixes the decoder
# (e.g. qemu-aarch64-static) when the decoder is for another architecture than the host.
# An image whose layers did not change (same diff_ids) gets no delta and no entry; status.json says "unchanged".
# An image whose delta is not worth it gets status "not_worth" in status.json and NO file; the images
# that are worth it are still published (the device falls back to the full pull for the other).
#
# Before anything is published the output is run through check-container-delta-index.sh (the
# device-side checks 1-4 against the cert given here): a generator that cannot pass its own
# checker publishes nothing. Needs: skopeo, jq, rauc, tar, sha256sum, awk, the create tool.
# Temp files: mktemp -d under $TMPDIR (never /tmp literally); the signing key is only read.
# Test hooks: GA_SKOPEO replaces skopeo; GA_CDX_CREATE_PINS / GA_CDX_APPLY_PINS replace the pin files of the create tool / the
# decoder; GA_CDX_VERIFY replaces the verify script (the generator then need not run as root).
# shellcheck disable=SC2015  # `[ tests ] || die` lines
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/sha-sidecar.sh disable=SC1091
. "$HERE/../lib/sha-sidecar.sh"
RAUC="${GA_RAUC:-rauc}"; SKOPEO="${GA_SKOPEO:-skopeo}"
SCHEMA=1
# die only reports; the EXIT trap prints "status: failed" on any non-zero exit (die may run in a $(...) subshell,
# where an echo to stdout would be captured by the caller)
WORK="" DEST="" PUBLISHED=()
cleanup() {
  local rc=$? f
  if [ "$rc" -ne 0 ]; then
    for f in "${PUBLISHED[@]+"${PUBLISHED[@]}"}"; do rm -f -- "$f"; done
    echo "status: failed"
  fi
  [ -z "$WORK" ] || rm -rf "$WORK"
}
trap cleanup EXIT
die() { echo "make-container-delta-index: $*" >&2; exit 1; }
BOARD="" ARCH="" OSV="" REL="" BASE="" OUT="" TOOL="" KEY="" CERT="" AUTH="" OFF=0 KEEP="" APPLY="" RUNNER="" IMAGES=() G_REPO="ga-ops" G_COMMIT="" G_RUN=""
while [ $# -gt 0 ]; do
  case "$1" in
    --board) BOARD="${2:-}"; shift 2 ;;   --arch) ARCH="${2:-}"; shift 2 ;;
    --os-version) OSV="${2:-}"; shift 2 ;; --ga-release) REL="${2:-}"; shift 2 ;;
    --base-release) BASE="${2:-}"; shift 2 ;; --out) OUT="${2:-}"; shift 2 ;;
    --create-tool) TOOL="${2:-}"; shift 2 ;; --key) KEY="${2:-}"; shift 2 ;; --cert) CERT="${2:-}"; shift 2 ;;
    --image) IMAGES+=("${2:-}"); shift 2 ;; --authfile) AUTH="${2:-}"; shift 2 ;; --off) OFF=1; shift ;;
    --keep-archives) KEEP="${2:-}"; shift 2 ;;
    --apply-tool) APPLY="${2:-}"; shift 2 ;; --apply-runner) RUNNER="${2:-}"; shift 2 ;;
    --generator-repo) G_REPO="${2:-}"; shift 2 ;; --generator-commit) G_COMMIT="${2:-}"; shift 2 ;; --generator-run) G_RUN="${2:-}"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
for v in BOARD ARCH OSV REL OUT; do [ -n "${!v}" ] || die "--$(echo "$v" | tr '[:upper:]_' '[:lower:]-' | sed 's/^osv$/os-version/; s/^rel$/ga-release/') is required"; done
if [ "$OFF" = 1 ]; then echo "container delta is off for $BOARD $REL"; echo "status: off"; exit 0; fi
if [ -z "$BASE" ]; then echo "no base release given: nothing to diff against for $BOARD $REL"; echo "status: no_base"; exit 0; fi
[ -n "$TOOL" ] && [ -n "$KEY" ] && [ -n "$CERT" ] && [ "${#IMAGES[@]}" -gt 0 ] || die "--create-tool, --key, --cert and at least one --image are required"
[ -n "$APPLY" ] || die "--apply-tool is required: no delta is published without the apply proof"
for f in "$TOOL" "$KEY" "$CERT" "$APPLY"; do [ -f "$f" ] || die "no such file: $f"; done
for t in jq tar sha256sum awk openssl "$RAUC" "$SKOPEO"; do command -v "$t" >/dev/null 2>&1 || die "$t not found"; done
# pinned: board -> architecture and the container-arch of the registry (never read from the inputs)
case "$BOARD" in
  dsgw210) WANT_ARCH=aarch64; GOARCH_=arm64; SKOPEO_PLAT=(--override-arch arm64) ;;
  ihost)   WANT_ARCH=armv7;   GOARCH_=arm;   SKOPEO_PLAT=(--override-arch arm --override-variant v7) ;;
  *) die "unknown board '$BOARD' (dsgw210|ihost)" ;;
esac
[ "$ARCH" = "$WANT_ARCH" ] || die "board $BOARD runs $WANT_ARCH, not $ARCH"
case "$REL" in */*|*..*) die "bad --ga-release '$REL'" ;; esac
case "$OSV" in */*|*..*) die "bad --os-version '$OSV'" ;; esac
: "${TMPDIR:?set TMPDIR to a scratch directory (never the system temp dir)}"

# the create tool must be the pinned one (sha256 in ga-oci-delta-create-pins.tsv); a test may point GA_OCI_DELTA_PINS elsewhere
GA_OCI_DELTA_PINS="${GA_CDX_CREATE_PINS:-$HERE/ga-oci-delta-create-pins.tsv}" "$HERE/build-ga-oci-delta-create.sh" --verify amd64 "$TOOL" >&2 || die "the create tool does not match its pin"
GA_OCI_DELTA_PINS="${GA_CDX_APPLY_PINS:-$HERE/ga-oci-delta-apply-pins.tsv}" "$HERE/build-ga-oci-delta-apply.sh" --verify "$WANT_ARCH" "$APPLY" >&2 || die "the apply decoder does not match its pin for $WANT_ARCH"
VERIFY="${GA_CDX_VERIFY:-$HERE/verify-container-delta-apply.sh}"
{ [ -x "$VERIFY" ] && { [ "$(id -u)" -eq 0 ] || [ -n "${GA_CDX_VERIFY:-}" ]; }; } || die "the apply proof needs root (the decoder refuses otherwise) and $VERIFY"
COMMIT="$(sed -n 's/^COMMIT="\([0-9a-f]\{40\}\)".*/\1/p' "$HERE/build-ga-oci-delta-apply.sh" | head -1)"
[ -n "$COMMIT" ] || die "cannot read the pinned oci-delta commit from the build script"

WORK="$(mktemp -d "$TMPDIR/ga-cdx.XXXXXX")"
DEST="$OUT/releases/$OSV/$REL/containers/$BOARD"
sha() { sha256sum "$1" | awk '{ print $1 }'; }

# oci_info <oci-archive> -> JSON {manifest_digest, config_arch, diff_ids, layers:[{digest,size}]}
# (the manifest blob is hashed and must equal its digest; an image index is followed to the platform manifest)
oci_info() {
  local a="$1" dg blob mt
  dg="$(tar -xOf "$a" index.json | jq -r '.manifests[0].digest')"
  for _ in 1 2; do
    blob="blobs/sha256/${dg#sha256:}"
    [ "$(tar -xOf "$a" "$blob" | sha256sum | awk '{ print $1 }')" = "${dg#sha256:}" ] || die "$a: manifest blob does not hash to $dg"
    mt="$(tar -xOf "$a" "$blob" | jq -r '.mediaType // ""')"
    case "$mt" in
      *image.index*|*manifest.list*) dg="$(tar -xOf "$a" "$blob" | jq -r --arg g "$GOARCH_" '[.manifests[] | select(.platform.architecture == $g)][0].digest // empty')"
                                    [ -n "$dg" ] || die "$a: the image index has no $GOARCH_ manifest" ;;
      *) break ;;
    esac
  done
  local cfg
  cfg="$(tar -xOf "$a" "$blob" | jq -r '.config.digest')"
  jq -n --arg md "$dg" --arg cd "$cfg" --slurpfile m <(tar -xOf "$a" "$blob") --slurpfile c <(tar -xOf "$a" "blobs/sha256/${cfg#sha256:}") \
    '{manifest_digest: $md, config_digest: $cd, config_arch: $c[0].architecture, diff_ids: $c[0].rootfs.diff_ids, layers: [$m[0].layers[] | {digest, size}]}'
}
fetch() {  # <image> <ref> <file>
  local args=(copy --quiet "${SKOPEO_PLAT[@]}"); [ -z "$AUTH" ] || args+=(--authfile "$AUTH")
  "$SKOPEO" "${args[@]}" "docker://$1:$2" "oci-archive:$3" || die "cannot fetch $1:$2"
}

# reg_digest <image> <ref> -> the manifest digest the REGISTRY serves for the board's platform. skopeo converts a docker
# schema2 manifest to the OCI one when it writes an oci-archive, so the archive's manifest digest is not the registry's
# (measured on the Core fixture 2026-12-23); the index records the registry's, the layers and diff_ids are unchanged.
reg_digest() {
  local args=(inspect --raw "${SKOPEO_PLAT[@]}"); [ -z "$AUTH" ] || args+=(--authfile "$AUTH")
  "$SKOPEO" "${args[@]}" "docker://$1:$2" > "$WORK/raw.json" || die "cannot read the manifest of $1:$2"
  if jq -e '.manifests' "$WORK/raw.json" >/dev/null 2>&1; then
    jq -r --arg g "$GOARCH_" '[.manifests[] | select(.platform.architecture == $g)][0].digest // empty' "$WORK/raw.json"
  else printf 'sha256:%s\n' "$(sha "$WORK/raw.json")"; fi
}

# reg_config -> the config digest in the raw manifest read by the last reg_digest (empty for an image index)
reg_config() { jq -r '.config.digest // empty' "$WORK/raw.json"; }

ENTRIES="$WORK/entries.jsonl"; : > "$ENTRIES"; STATUS="$WORK/status.jsonl"; : > "$STATUS"
mkdir -p "$WORK/stage" "$WORK/tmp"
for spec in "${IMAGES[@]}"; do
  IFS='|' read -r NAME IMAGE FROM TO extra <<<"$spec"
  [ -n "$NAME" ] && [ -n "$IMAGE" ] && [ -n "$FROM" ] && [ -n "$TO" ] && [ -z "${extra:-}" ] || die "--image wants 'name|image|from-ref|to-ref', got '$spec'"
  case "$NAME$FROM$TO" in */*|*..*|*" "*) die "bad name or ref in '$spec'" ;; esac
  fetch "$IMAGE" "$FROM" "$WORK/$NAME.from.oci"; fetch "$IMAGE" "$TO" "$WORK/$NAME.to.oci"
  FI="$(oci_info "$WORK/$NAME.from.oci")"; TI="$(oci_info "$WORK/$NAME.to.oci")"
  RFD="$(reg_digest "$IMAGE" "$FROM")"; RTD="$(reg_digest "$IMAGE" "$TO")"; RTC="$(reg_config)"
  # the config blob is not touched by skopeo's manifest conversion: the registry's config digest must be the archive's
  [ -z "$RTC" ] || [ "$RTC" = "$(jq -r .config_digest <<<"$TI")" ] || die "$NAME: the registry's config digest $RTC is not the fetched archive's $(jq -r .config_digest <<<"$TI")"
  [[ "$RFD" =~ ^sha256:[0-9a-f]{64}$ ]] && [[ "$RTD" =~ ^sha256:[0-9a-f]{64}$ ]] || die "$NAME: no registry manifest digest for $FROM / $TO"
  for w in "$FI" "$TI"; do [ "$(jq -r .config_arch <<<"$w")" = "$GOARCH_" ] || die "$NAME: image architecture is '$(jq -r .config_arch <<<"$w")', board $BOARD needs $GOARCH_"; done
  # replaced bytes = compressed size of the target layers whose diff_id the base does not have
  REPL="$(jq -n --argjson f "$FI" --argjson t "$TI" '[range(0; $t.diff_ids | length) as $i | select(($f.diff_ids | index($t.diff_ids[$i])) == null) | $t.layers[$i].size] | add // 0')"
  if [ "$REPL" -eq 0 ]; then
    echo "$NAME: no layer changed between $FROM and $TO"; jq -nc --arg n "$NAME" '{name: $n, status: "unchanged"}' >> "$STATUS"; continue
  fi
  F="$NAME-$FROM-$TO.ocidelta"
  "$TOOL" "$WORK/$NAME.from.oci" "$WORK/$NAME.to.oci" "$WORK/stage/$F" "$WORK/tmp" >"$WORK/$NAME.create.log" 2>&1 || { tail -5 "$WORK/$NAME.create.log" >&2; die "$NAME: ga-oci-delta-create failed"; }
  [ -s "$WORK/stage/$F" ] || die "$NAME: ga-oci-delta-create produced no file"
  DELTA="$(stat -c %s "$WORK/stage/$F")"
  if [ $((DELTA * 10)) -ge $((REPL * 9)) ]; then
    echo "$NAME: delta $DELTA bytes >= 0.9 x replaced $REPL bytes: not_worth, nothing published for it"
    rm -f "$WORK/stage/$F"
    jq -nc --arg n "$NAME" --argjson d "$DELTA" --argjson r "$REPL" '{name: $n, status: "not_worth", delta_bytes: $d, replaced_bytes: $r, ratio: (($d / $r * 10000 | round) / 10000)}' >> "$STATUS"; continue
  fi
  # the hard publish rule: apply it with the pinned decoder, compare every layer and the config with the target
  vrc=0; "$VERIFY" --apply "$APPLY" ${RUNNER:+--runner "$RUNNER"} --delta "$WORK/stage/$F" --from "$WORK/$NAME.from.oci" --to "$WORK/$NAME.to.oci" >"$WORK/$NAME.verify.log" 2>&1 || vrc=$?
  if [ "$vrc" -ne 0 ]; then
    echo "make-container-delta-index: VERIFY FAILED for $NAME $FROM -> $TO (rc $vrc): NO DELTA PUBLISHED for it, devices take the full download" >&2
    tail -4 "$WORK/$NAME.verify.log" | cut -c1-300 >&2
    rm -f "$WORK/stage/$F"
    jq -nc --arg n "$NAME" --argjson rc "$vrc" '{name: $n, status: "failed", reason: "verify_failed", verify_rc: $rc}' >> "$STATUS"; continue
  fi
  echo "$NAME: apply proof ok: $(grep '^layers:' "$WORK/$NAME.verify.log"); $(grep -E '^(VmHWM|apply took)' "$WORK/$NAME.verify.log" | tr '\t\n' '  ')"
  ga_write_sha_sidecar "$WORK/stage/$F"
  jq -nc --arg n "$NAME" --arg img "$IMAGE" --arg ft "$FROM" --arg tt "$TO" --argjson f "$FI" --argjson t "$TI" \
     --arg rfd "$RFD" --arg rtd "$RTD" --arg file "$F" --arg sha "$(sha "$WORK/stage/$F")" --argjson size "$DELTA" --argjson repl "$REPL" --arg commit "$COMMIT" '
    {name: $n, image: $img,
     from: {tag: $ft, manifest_digest: $rfd, diff_ids: $f.diff_ids},
     to: {tag: $tt, manifest_digest: $rtd, config_digest: $t.config_digest, diff_ids: $t.diff_ids, compressed_digests: [$t.layers[].digest]},
     file: $file, sha256: $sha, size: $size,
     delta_bytes: $size, replaced_bytes: $repl, ratio: (($size / $repl * 10000 | round) / 10000),
     required_bytes: ((($size + $repl) * 12 + 9) / 10 | floor),
     tool: {name: "oci-delta", commit: $commit, patch: "oci-delta#97 blockwriter"}}' >> "$ENTRIES"
  jq -nc --arg n "$NAME" --argjson d "$DELTA" --argjson r "$REPL" '{name: $n, status: "built", delta_bytes: $d, replaced_bytes: $r, ratio: (($d / $r * 10000 | round) / 10000)}' >> "$STATUS"
done

if [ ! -s "$ENTRIES" ]; then
  grep -q '"reason":"verify_failed"' "$STATUS" && die "no delta passed the apply verification"
  # nothing to publish: every changed image is not_worth, or nothing changed at all (no new word: the
  # device pulls the images in full, which is what it does without an index)
  grep -q '"status":"not_worth"' "$STATUS" || echo "no layer of any image changed: nothing to publish"
  echo "status: not_worth"; exit 0
fi

# index.json, then the signed index.raucb around it
jq -n --slurpfile d "$ENTRIES" --arg board "$BOARD" --arg arch "$ARCH" --arg rel "$REL" --arg base "$BASE" --arg repo "$G_REPO" --arg commit "$G_COMMIT" --arg run "$G_RUN" \
  '{schema: 1, board: $board, arch: $arch, release: $rel, base_release: $base, deltas: $d, generator: {repo: $repo, commit: $commit, run: $run}}' > "$WORK/stage/index.json"
mkdir "$WORK/bundle"; cp "$WORK/stage/index.json" "$WORK/bundle/index.json"
# padding.bin: a verity bundle needs a squashfs larger than 4096 bytes (a manifest with no image sections is accepted by
# rauc 1.13); 8 KiB of a fixed sha256 chain, so the payload is deterministic
printf '%s' "ga-container-index-padding-v1" | openssl dgst -sha256 -binary > "$WORK/blk"; cp "$WORK/blk" "$WORK/bundle/padding.bin"
while [ "$(stat -c %s "$WORK/bundle/padding.bin")" -lt 8192 ]; do openssl dgst -sha256 -binary < "$WORK/blk" > "$WORK/blk.n"; mv "$WORK/blk.n" "$WORK/blk"; cat "$WORK/blk" >> "$WORK/bundle/padding.bin"; done
cat > "$WORK/bundle/manifest.raucm" <<MF
[update]
compatible=haos-$BOARD-container-index
version=$REL

[bundle]
format=verity

[meta.ga-container]
index_sha256=$(sha "$WORK/stage/index.json")
release=$REL
schema=$SCHEMA
MF
"$RAUC" bundle --cert="$CERT" --key="$KEY" "$WORK/bundle" "$WORK/stage/index.raucb" >"$WORK/rauc.log" 2>&1 || { tail -5 "$WORK/rauc.log" >&2; die "rauc bundle failed"; }
jq -s '.' "$STATUS" | jq --arg b "$BOARD" --arg r "$REL" '{board: $b, release: $r, images: .}' > "$WORK/stage/status.json"

# the generator must pass its own checker before it publishes anything
"$HERE/check-container-delta-index.sh" --dir "$WORK/stage" --keyring "$CERT" --board "$BOARD" --arch "$ARCH" --release "$REL" >"$WORK/check.log" 2>&1 \
  || { tail -8 "$WORK/check.log" >&2; die "the generated index fails its own checker: nothing published"; }
tail -1 "$WORK/check.log"

# publish: deltas and their sidecars first (file, then sidecar), index.json, index.raucb last; a failure removes only these files
mkdir -p "$DEST"
put() { local src="$1" name; name="$(basename "$src")"; cp "$src" "$DEST/.$name.partial"; mv -f "$DEST/.$name.partial" "$DEST/$name"; PUBLISHED+=("$DEST/$name"); }
for f in "$WORK"/stage/*.ocidelta; do put "$f"; put "$f.sha256"; done
put "$WORK/stage/status.json"; put "$WORK/stage/index.json"; put "$WORK/stage/index.raucb"
if [ -n "$KEEP" ]; then   # the fetched OCI archives, for a person who wants to re-run or apply (fixtures)
  mkdir -p "$KEEP"
  for f in "$WORK"/*.oci; do b="$(basename "$f" .oci)"; mv "$f" "$KEEP/${b%%.*}-$(case "$b" in *.from) echo from ;; *) echo to ;; esac).oci-archive.tar"; done
fi
echo "published to $DEST: $(jq -r '[.deltas[] | .name + " " + (.delta_bytes|tostring) + "/" + (.replaced_bytes|tostring)] | join(", ")' "$DEST/index.json")"
echo "status: built"
