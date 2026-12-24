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
#       --umoci <pinned umoci, fetch-umoci.sh> --apply-tool <pinned ga-oci-delta-apply of the board's arch> [--apply-runner <qemu-user command>] \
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
# NO OVERRIDES FROM THE ENVIRONMENT: GA_CDX_VERIFY, GA_CDX_APPLY_PINS, GA_CDX_CREATE_PINS, GA_SKOPEO, GA_RAUC, GA_OCI_DELTA_PINS and
# GA_OCI_DELTA_PATCH are refused (hard error) unless GA_CDX_TEST=1. With GA_CDX_TEST=1 every override that is set is announced
# loudly and the output tree gets a TEST-ONLY marker file that check-container-delta-index.sh refuses: test runs never produce
# a publishable output. The decoder and the create tool are copied ONCE into this run's private temp dir, the sha256 of THAT
# copy is checked against the pin, and only that copy is run (no check-then-use gap). --apply-runner is one of
# qemu-aarch64-static / qemu-arm-static (matching the board), copied and its sha256 recorded in status.json (not pinned).
#
# The registry's own config blob: published next to each delta as <name>-<to>.config.json (exact bytes), signed into
# index.json as to.registry_config_digest / to.registry_config_file. A delta is published only if sha256(file) = the config
# digest the registry's manifest names, its rootfs.diff_ids = to.diff_ids, and a docker-archive built from that config plus the
# rebuilt/base layers is loaded by a THROWAWAY dockerd (own data root, own sockets, own containerd namespace, started and removed
# by this script; needs dockerd and root) and the loaded image ID equals the registry config digest. to.config_digest is the
# config blob the DECODER writes (OCI; differs from the registry's when the registry serves docker schema2).
# shellcheck disable=SC2015  # `[ tests ] || die` lines
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/sha-sidecar.sh disable=SC1091
. "$HERE/../lib/sha-sidecar.sh"
SCHEMA=1
# die only reports; the EXIT trap prints "status: failed" on any non-zero exit (die may run in a $(...) subshell,
# where an echo to stdout would be captured by the caller)
WORK="" DEST="" PUBLISHED=() DPIDS=() LPARGS=() DVERS=()
# the THROWAWAY dockerds of the load proof, one per image store (classic overlay2; Docker's containerd snapshotter): own data root,
# own sockets, own containerd namespace, own EMPTY config file (the host's /etc/docker/daemon.json is never read), no network;
# started and removed by this script, never the host's daemon
start_dockerd() {  # <classic|containerd>
  local store="$1" dd="$WORK/dockerd-$1" pid i
  command -v dockerd >/dev/null 2>&1 && command -v docker >/dev/null 2>&1 || die "the load proof needs dockerd and docker (a throwaway daemon is started for it)"
  mkdir -p "$dd"
  if [ "$store" = containerd ]; then printf '{"features":{"containerd-snapshotter":true}}\n' > "$dd/daemon.json"; else printf '{}\n' > "$dd/daemon.json"; fi
  local sd=(--storage-driver overlay2); [ "$store" = classic ] || sd=()
  dockerd --config-file "$dd/daemon.json" --data-root "$dd/data" --exec-root "$dd/exec" --host "unix://$dd/docker.sock" --pidfile "$dd/docker.pid" \
    --iptables=false --ip-forward=false --ip-masq=false --bridge=none --ipv6=false --userland-proxy=false ${sd[@]+"${sd[@]}"} \
    --containerd-namespace "ga-cdx-$$-$store" --containerd-plugins-namespace "ga-cdx-p-$$-$store" >"$dd/dockerd.log" 2>&1 &
  pid=$!; DPIDS+=("$pid")
  for i in $(seq 1 90); do
    docker -H "unix://$dd/docker.sock" info >/dev/null 2>&1 && break
    kill -0 "$pid" 2>/dev/null || { tail -5 "$dd/dockerd.log" >&2; die "the throwaway dockerd ($store) exited"; }
    [ "$i" -lt 90 ] || die "the throwaway dockerd ($store) did not come up in 90 s"
    sleep 1
  done
  [ "$(docker -H "unix://$dd/docker.sock" info -f '{{.DockerRootDir}}' 2>/dev/null)" = "$dd/data" ] || die "the throwaway dockerd ($store) did not come up with its own data root"
  DVERS+=("$store=$(docker -H "unix://$dd/docker.sock" info -f '{{.ServerVersion}}' 2>/dev/null)")
  LPARGS+=(--load-proof "$store=unix://$dd/docker.sock=$dd/data")
  echo "make-container-delta-index: throwaway dockerd up: $store store, Docker ${DVERS[-1]#*=}, data root $dd/data, config file $dd/daemon.json (empty of host settings)" >&2
  if [ "${GA_CDX_TEST_KILL_DOCKERD:-}" = 1 ]; then kill -9 "$pid" 2>/dev/null || true; echo "make-container-delta-index: !!! TEST HOOK: dockerd ($store) killed right after start !!!" >&2; fi
}
# every step is failure-tolerant (this runs in the EXIT trap under set -e): stop the daemons, kill what is left that was started
# from our private dir (a killed dockerd leaves its managed containerd behind), unmount everything under it (lazy, then verify none
# is left), then remove it
stop_dockerd() {
  local pid m n=0
  [ -n "$WORK" ] || return 0
  for pid in ${DPIDS[@]+"${DPIDS[@]}"}; do kill -TERM "$pid" 2>/dev/null || true; done
  for pid in ${DPIDS[@]+"${DPIDS[@]}"}; do wait "$pid" 2>/dev/null || true; done
  DPIDS=()
  pkill -TERM -f -- "$WORK/dockerd-" 2>/dev/null || true; sleep 1; pkill -KILL -f -- "$WORK/dockerd-" 2>/dev/null || true
  # shellcheck disable=SC2013  # mount points of our own private dir: no spaces
  for m in $(awk -v p="$WORK/" 'index($2, p) == 1 { print $2 }' /proc/mounts 2>/dev/null | sort -r); do umount -l "$m" 2>/dev/null || true; done
  n="$(awk -v p="$WORK/" 'index($2, p) == 1 { c++ } END { print c + 0 }' /proc/mounts 2>/dev/null || echo 0)"
  if [ "${n:-0}" -gt 0 ]; then
    umount -R -l "$WORK" 2>/dev/null || true
    n="$(awk -v p="$WORK/" 'index($2, p) == 1 { c++ } END { print c + 0 }' /proc/mounts 2>/dev/null || echo 0)"
  fi
  if [ "${n:-0}" -gt 0 ]; then echo "make-container-delta-index: !!! $n mount(s) under $WORK could not be unmounted; the directory is left in place !!!" >&2; return 1; fi
  return 0
}
cleanup() {
  local rc=$? f
  set +e
  if [ "$rc" -ne 0 ]; then
    for f in "${PUBLISHED[@]+"${PUBLISHED[@]}"}"; do rm -f -- "$f"; done
    echo "status: failed"
  fi
  if stop_dockerd; then [ -z "$WORK" ] || rm -rf "$WORK"; else [ "$rc" -ne 0 ] || rc=1; fi
  exit "$rc"
}
trap cleanup EXIT
die() { echo "make-container-delta-index: $*" >&2; exit 1; }
# ---- environment overrides: only in test mode, loudly, never publishable ----
TESTMODE=0; OVR=()
for v in GA_CDX_UMOCI_PINS GA_CDX_TEST_KILL_DOCKERD GA_CDX_VERIFY GA_CDX_APPLY_PINS GA_CDX_CREATE_PINS GA_SKOPEO GA_RAUC GA_OCI_DELTA_PINS GA_OCI_DELTA_PATCH; do [ -z "${!v:-}" ] || OVR+=("$v"); done
if [ "${GA_CDX_TEST:-}" = 1 ]; then
  TESTMODE=1
  echo "make-container-delta-index: !!! GA_CDX_TEST=1: TEST MODE. The output is marked TEST-ONLY and is NOT publishable. !!!" >&2
  for v in "${OVR[@]+"${OVR[@]}"}"; do echo "make-container-delta-index: !!! OVERRIDE ACTIVE: $v=${!v} !!!" >&2; done
elif [ "${#OVR[@]}" -gt 0 ]; then
  die "the override variable(s) ${OVR[*]} are set without GA_CDX_TEST=1: refused. The publish rule (apply proof, pinned tools) cannot be bypassed from the environment."
fi
RAUC="${GA_RAUC:-rauc}"; SKOPEO="${GA_SKOPEO:-skopeo}"
BOARD="" ARCH="" OSV="" REL="" BASE="" OUT="" TOOL="" KEY="" CERT="" AUTH="" OFF=0 KEEP="" STORES="" UMOCI="" APPLY="" RUNNER="" IMAGES=() G_REPO="ga-ops" G_COMMIT="" G_RUN=""
while [ $# -gt 0 ]; do
  case "$1" in
    --board) BOARD="${2:-}"; shift 2 ;;   --arch) ARCH="${2:-}"; shift 2 ;;
    --os-version) OSV="${2:-}"; shift 2 ;; --ga-release) REL="${2:-}"; shift 2 ;;
    --base-release) BASE="${2:-}"; shift 2 ;; --out) OUT="${2:-}"; shift 2 ;;
    --create-tool) TOOL="${2:-}"; shift 2 ;; --key) KEY="${2:-}"; shift 2 ;; --cert) CERT="${2:-}"; shift 2 ;;
    --image) IMAGES+=("${2:-}"); shift 2 ;; --authfile) AUTH="${2:-}"; shift 2 ;; --off) OFF=1; shift ;;
    --keep-archives) KEEP="${2:-}"; shift 2 ;;
    --umoci) UMOCI="${2:-}"; shift 2 ;; --apply-tool) APPLY="${2:-}"; shift 2 ;; --apply-runner) RUNNER="${2:-}"; shift 2 ;;
    --generator-repo) G_REPO="${2:-}"; shift 2 ;; --generator-commit) G_COMMIT="${2:-}"; shift 2 ;; --generator-run) G_RUN="${2:-}"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
for v in BOARD ARCH OSV REL OUT; do [ -n "${!v}" ] || die "--$(echo "$v" | tr '[:upper:]_' '[:lower:]-' | sed 's/^osv$/os-version/; s/^rel$/ga-release/') is required"; done
if [ "$OFF" = 1 ]; then echo "container delta is off for $BOARD $REL"; echo "status: off"; exit 0; fi
if [ -z "$BASE" ]; then echo "no base release given: nothing to diff against for $BOARD $REL"; echo "status: no_base"; exit 0; fi
[ -n "$TOOL" ] && [ -n "$KEY" ] && [ -n "$CERT" ] && [ "${#IMAGES[@]}" -gt 0 ] || die "--create-tool, --key, --cert and at least one --image are required"
[ -n "$APPLY" ] || die "--apply-tool is required: no delta is published without the apply proof"
[ -n "$UMOCI" ] && [ -f "$UMOCI" ] || die "--umoci <binary> is required (scripts/container-delta/fetch-umoci.sh): the base root of the apply proof is built by umoci"
for f in "$TOOL" "$KEY" "$CERT" "$APPLY"; do [ -f "$f" ] || die "no such file: $f"; done
for t in jq tar sha256sum awk openssl "$RAUC" "$SKOPEO"; do command -v "$t" >/dev/null 2>&1 || die "$t not found"; done
# pinned: board -> architecture and the container-arch of the registry (never read from the inputs)
case "$BOARD" in
  # STORES = the image stores the throwaway-dockerd load proof must pass on (board table, not an option). dsgw210: BOTH the classic
  # overlay2 store and Docker's containerd store (DSGWs run the containerd store); a dsgw210 run that cannot start either daemon
  # fails and publishes nothing. ihost: BOTH too (the fleet has both stores: an upgraded unit keeps overlay2, fresh flashes get the containerd snapshotter).
  dsgw210) WANT_ARCH=aarch64; GOARCH_=arm64; SKOPEO_PLAT=(--override-arch arm64); STORES="classic,containerd" ;;
  ihost)   WANT_ARCH=armv7;   GOARCH_=arm;   SKOPEO_PLAT=(--override-arch arm --override-variant v7); STORES="classic,containerd" ;;
  *) die "unknown board '$BOARD' (dsgw210|ihost)" ;;
esac
[ "$ARCH" = "$WANT_ARCH" ] || die "board $BOARD runs $WANT_ARCH, not $ARCH"
echo "make-container-delta-index: board $BOARD: the load proof must pass on the image store(s): $STORES" >&2
case "$REL" in */*|*..*) die "bad --ga-release '$REL'" ;; esac
case "$OSV" in */*|*..*) die "bad --os-version '$OSV'" ;; esac
: "${TMPDIR:?set TMPDIR to a scratch directory (never the system temp dir)}"

# the throwaway daemons listen on a unix socket inside the run's private dir: sun_path allows 107 bytes
[ $(( ${#TMPDIR} + 46 )) -le 100 ] || die "TMPDIR '$TMPDIR' is too long: the throwaway dockerd socket path ($(( ${#TMPDIR} + 46 )) characters) would exceed 100. Use a shorter scratch directory."
WORK="$(mktemp -d "$TMPDIR/ga-cdx.XXXXXX")"
# the tools are copied ONCE into the private temp dir; the pin is checked on THAT copy and only that copy runs
mkdir -p "$WORK/bin"; chmod 700 "$WORK" "$WORK/bin"
cp -- "$TOOL" "$WORK/bin/ga-oci-delta-create"; cp -- "$APPLY" "$WORK/bin/ga-oci-delta-apply"; chmod 755 "$WORK/bin/"*
TOOL="$WORK/bin/ga-oci-delta-create"; APPLY="$WORK/bin/ga-oci-delta-apply"
GA_OCI_DELTA_PINS="${GA_CDX_CREATE_PINS:-$HERE/ga-oci-delta-create-pins.tsv}" "$HERE/build-ga-oci-delta-create.sh" --verify amd64 "$TOOL" >&2 || die "the create tool does not match its pin"
GA_OCI_DELTA_PINS="${GA_CDX_APPLY_PINS:-$HERE/ga-oci-delta-apply-pins.tsv}" "$HERE/build-ga-oci-delta-apply.sh" --verify "$WANT_ARCH" "$APPLY" >&2 || die "the apply decoder does not match its pin for $WANT_ARCH"
DEC_SHA="$(sha256sum "$APPLY" | awk '{ print $1 }')"
RUNNER_SHA=""
if [ -n "$RUNNER" ]; then
  case "$RUNNER" in *[[:space:]]*) die "--apply-runner is one word (qemu-aarch64-static | qemu-arm-static)" ;; esac
  case "$(basename -- "$RUNNER")" in
    qemu-aarch64-static) RWANT=aarch64 ;; qemu-arm-static) RWANT=armv7 ;;
    *) die "--apply-runner must be qemu-aarch64-static or qemu-arm-static, got '$RUNNER'" ;;
  esac
  [ "$RWANT" = "$WANT_ARCH" ] || die "--apply-runner $RUNNER is for $RWANT, board $BOARD runs $WANT_ARCH"
  RP="$(command -v -- "$RUNNER")" || die "$RUNNER not found"
  cp -- "$RP" "$WORK/bin/$(basename -- "$RUNNER")"; chmod 755 "$WORK/bin/$(basename -- "$RUNNER")"
  RUNNER="$WORK/bin/$(basename -- "$RUNNER")"; RUNNER_SHA="$(sha256sum "$RUNNER" | awk '{ print $1 }')"
  echo "make-container-delta-index: apply runner $RP (copied), sha256 $RUNNER_SHA (recorded, not pinned)" >&2
fi
VERIFY="${GA_CDX_VERIFY:-$HERE/verify-container-delta-apply.sh}"
{ [ -x "$VERIFY" ] && { [ "$(id -u)" -eq 0 ] || [ "$TESTMODE" = 1 ]; }; } || die "the apply proof needs root (the decoder refuses otherwise) and $VERIFY"
COMMIT="$(sed -n 's/^COMMIT="\([0-9a-f]\{40\}\)".*/\1/p' "$HERE/build-ga-oci-delta-apply.sh" | head -1)"
[ -n "$COMMIT" ] || die "cannot read the pinned oci-delta commit from the build script"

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
# resolve_ref <image> <tag> -> TOPD: the digest of the manifest (or index) the tag points at, read ONCE; everything after that (the
# fetch, the manifest and the config blob) goes by <image>@<digest>, so a tag that moves mid-run cannot mix two images
resolve_ref() {
  local args=(inspect --raw "${SKOPEO_PLAT[@]}")
  [ -z "$AUTH" ] || args+=(--authfile "$AUTH")
  "$SKOPEO" "${args[@]}" "docker://$1:$2" > "$WORK/top.json" || die "cannot resolve $1:$2"
  TOPD="sha256:$(sha "$WORK/top.json")"
  echo "make-container-delta-index: $1:$2 resolved once to $TOPD; the rest of the run uses $1@$TOPD" >&2
}
fetch() {  # <image> <digest> <file>
  local args=(copy --quiet "${SKOPEO_PLAT[@]}"); [ -z "$AUTH" ] || args+=(--authfile "$AUTH")
  "$SKOPEO" "${args[@]}" "docker://$1@$2" "oci-archive:$3" || die "cannot fetch $1@$2"
}

# reg_manifest <image> <digest> -> REG_MDIG = the manifest digest the REGISTRY serves for the board's platform, REG_CFGD = the config
# digest that manifest names. skopeo converts a docker schema2 manifest (and its config) to OCI when it writes an oci-archive, so
# the archive's digests are not the registry's (seen on the Core pair); layers and diff_ids are unchanged.
reg_manifest() {
  local args=(inspect --raw "${SKOPEO_PLAT[@]}") child
  [ -z "$AUTH" ] || args+=(--authfile "$AUTH")
  "$SKOPEO" "${args[@]}" "docker://$1@$2" > "$WORK/raw.json" || die "cannot read the manifest of $1@$2"
  [ "sha256:$(sha "$WORK/raw.json")" = "$2" ] || die "$1@$2: the manifest read by digest does not hash to the digest"
  if jq -e '.manifests' "$WORK/raw.json" >/dev/null 2>&1; then
    child="$(jq -r --arg g "$GOARCH_" '[.manifests[] | select(.platform.architecture == $g)][0].digest // empty' "$WORK/raw.json")"
    [ -n "$child" ] || die "$1@$2: the registry's index has no $GOARCH_ manifest"
    "$SKOPEO" "${args[@]}" "docker://$1@$child" > "$WORK/regm.json" || die "cannot read the manifest $child of $1"
    REG_MDIG="$child"; REG_REF="$1@$child"
  else cp "$WORK/raw.json" "$WORK/regm.json"; REG_MDIG="$2"; REG_REF="$1@$2"; fi
  REG_CFGD="$(jq -r '.config.digest // empty' "$WORK/regm.json")"
  [[ "$REG_MDIG" =~ ^sha256:[0-9a-f]{64}$ ]] && [[ "$REG_CFGD" =~ ^sha256:[0-9a-f]{64}$ ]] || die "$1@$2: no registry manifest/config digest"
}
# reg_config_blob <outfile>: the EXACT bytes of the registry's config blob of the manifest read last (by digest: REG_REF); its sha256
# must be the config digest that manifest names
reg_config_blob() {
  local args=(inspect --config --raw "${SKOPEO_PLAT[@]}")
  [ -z "$AUTH" ] || args+=(--authfile "$AUTH")
  "$SKOPEO" "${args[@]}" "docker://$REG_REF" > "$1" || die "cannot read the config blob of $REG_REF"
  [ "sha256:$(sha "$1")" = "$REG_CFGD" ] || die "$REG_REF: the registry's config blob hashes to sha256:$(sha "$1"), its manifest names $REG_CFGD"
}

TCARGS=(); : > "$WORK/tops.jsonl"; ENTRIES="$WORK/entries.jsonl"; : > "$ENTRIES"; STATUS="$WORK/status.jsonl"; : > "$STATUS"
mkdir -p "$WORK/stage" "$WORK/scratch"
for spec in "${IMAGES[@]}"; do
  IFS='|' read -r NAME IMAGE FROM TO extra <<<"$spec"
  [ -n "$NAME" ] && [ -n "$IMAGE" ] && [ -n "$FROM" ] && [ -n "$TO" ] && [ -z "${extra:-}" ] || die "--image wants 'name|image|from-ref|to-ref', got '$spec'"
  case "$NAME$FROM$TO" in */*|*..*|*" "*) die "bad name or ref in '$spec'" ;; esac
  resolve_ref "$IMAGE" "$FROM"; FTOP="$TOPD"; resolve_ref "$IMAGE" "$TO"; TTOP="$TOPD"
  jq -nc --arg n "$NAME" --arg f "$FTOP" --arg t "$TTOP" '{name: $n, from_resolved_digest: $f, to_resolved_digest: $t}' >> "$WORK/tops.jsonl"
  fetch "$IMAGE" "$FTOP" "$WORK/$NAME.from.oci"; fetch "$IMAGE" "$TTOP" "$WORK/$NAME.to.oci"
  FI="$(oci_info "$WORK/$NAME.from.oci")"; TI="$(oci_info "$WORK/$NAME.to.oci")"
  reg_manifest "$IMAGE" "$FTOP"; RFD="$REG_MDIG"
  reg_manifest "$IMAGE" "$TTOP"; RTD="$REG_MDIG"; RCD="$REG_CFGD"
  RCF="$NAME-$TO.config.json"; reg_config_blob "$WORK/stage/$RCF"
  tar -xOf "$WORK/$NAME.to.oci" "blobs/sha256/$(jq -r '.config_digest[7:]' <<<"$TI")" > "$WORK/$NAME.decoder-config.json"
  # to.config_digest is the digest of the config blob the DECODER writes (the one in the delta = the OCI config of the archive).
  # It is NOT the registry's config digest when the registry serves a docker schema2 manifest: skopeo rewrites the config when it
  # converts (seen on the Core pair: the registry's and the archive's config digest differ). Layers and diff_ids are the registry's.
  for w in "$FI" "$TI"; do [ "$(jq -r .config_arch <<<"$w")" = "$GOARCH_" ] || die "$NAME: image architecture is '$(jq -r .config_arch <<<"$w")', board $BOARD needs $GOARCH_"; done
  # replaced bytes = compressed size of the target layers whose diff_id the base does not have
  REPL="$(jq -n --argjson f "$FI" --argjson t "$TI" '[range(0; $t.diff_ids | length) as $i | select(($f.diff_ids | index($t.diff_ids[$i])) == null) | $t.layers[$i].size] | add // 0')"
  if [ "$REPL" -eq 0 ]; then
    rm -f "$WORK/stage/$RCF"; echo "$NAME: no layer changed between $FROM and $TO"; jq -nc --arg n "$NAME" '{name: $n, status: "unchanged"}' >> "$STATUS"; continue
  fi
  F="$NAME-$FROM-$TO.ocidelta"
  "$TOOL" "$WORK/$NAME.from.oci" "$WORK/$NAME.to.oci" "$WORK/stage/$F" "$WORK/scratch" >"$WORK/$NAME.create.log" 2>&1 || { tail -5 "$WORK/$NAME.create.log" >&2; die "$NAME: ga-oci-delta-create failed"; }
  [ -s "$WORK/stage/$F" ] || die "$NAME: ga-oci-delta-create produced no file"
  DELTA="$(stat -c %s "$WORK/stage/$F")"
  if [ $((DELTA * 10)) -ge $((REPL * 9)) ]; then
    echo "$NAME: delta $DELTA bytes >= 0.9 x replaced $REPL bytes: not_worth, nothing published for it"
    rm -f "$WORK/stage/$F" "$WORK/stage/$RCF"
    jq -nc --arg n "$NAME" --argjson d "$DELTA" --argjson r "$REPL" '{name: $n, status: "not_worth", delta_bytes: $d, replaced_bytes: $r, ratio: (($d / $r * 10000 | round) / 10000)}' >> "$STATUS"; continue
  fi
  # the hard publish rule: apply it with the pinned decoder, compare every layer and the config with the target
  # (and the registry's own config blob: hash, diff_ids, and the image ID a throwaway dockerd gives the image built from it)
  if [ -z "${GA_CDX_VERIFY:-}" ]; then
    if [ "${#LPARGS[@]}" -eq 0 ]; then for st in ${STORES//,/ }; do start_dockerd "$st"; done; fi
  else LPARGS=(--load-proof "classic=unix://$WORK/none.sock=$WORK/none"); fi
  VX=(--registry-config "$WORK/stage/$RCF" --registry-config-digest "$RCD" "${LPARGS[@]}")
  [ -z "$RUNNER" ] || VX+=(--runner "$RUNNER")
  vrc=0; "$VERIFY" --apply "$APPLY" --umoci "$UMOCI" "${VX[@]}" --delta "$WORK/stage/$F" --from "$WORK/$NAME.from.oci" --to "$WORK/$NAME.to.oci" >"$WORK/$NAME.verify.log" 2>&1 || vrc=$?
  if [ "$vrc" -ne 0 ]; then
    echo "make-container-delta-index: VERIFY FAILED for $NAME $FROM -> $TO (rc $vrc): NO DELTA PUBLISHED for it, devices take the full download" >&2
    tail -4 "$WORK/$NAME.verify.log" | cut -c1-300 >&2
    rm -f "$WORK/stage/$F" "$WORK/stage/$RCF"
    jq -nc --arg n "$NAME" --argjson rc "$vrc" '{name: $n, status: "failed", reason: "verify_failed", verify_rc: $rc}' >> "$STATUS"; continue
  fi
  echo "$NAME: apply proof ok: $(grep '^layers:' "$WORK/$NAME.verify.log"); $(grep -E '^(VmHWM|apply took)' "$WORK/$NAME.verify.log" | tr '\t\n' '  ')"
  grep -E '^load proof' "$WORK/$NAME.verify.log" | sed "s/^/$NAME: /" || true
  ga_write_sha_sidecar "$WORK/stage/$F"
  jq -nc --arg n "$NAME" --arg img "$IMAGE" --arg ft "$FROM" --arg tt "$TO" --argjson f "$FI" --argjson t "$TI" \
     --arg rfd "$RFD" --arg rtd "$RTD" --arg rcd "$RCD" --arg rcf "$RCF" --arg file "$F" --arg sha "$(sha "$WORK/stage/$F")" --argjson size "$DELTA" --argjson repl "$REPL" --arg commit "$COMMIT" '
    {name: $n, image: $img,
     from: {tag: $ft, manifest_digest: $rfd, diff_ids: $f.diff_ids},
     to: {tag: $tt, manifest_digest: $rtd, config_digest: $t.config_digest, registry_config_digest: $rcd, registry_config_file: $rcf, diff_ids: $t.diff_ids, compressed_digests: [$t.layers[].digest]},
     file: $file, sha256: $sha, size: $size,
     delta_bytes: $size, replaced_bytes: $repl, ratio: (($size / $repl * 10000 | round) / 10000),
     required_bytes: ((($size + $repl) * 12 + 9) / 10 | floor),
     tool: {name: "oci-delta", commit: $commit, patch: "oci-delta#97 blockwriter"}}' >> "$ENTRIES"
  TCARGS+=(--target-config "$NAME=$WORK/$NAME.decoder-config.json")
  jq -nc --arg n "$NAME" --argjson d "$DELTA" --argjson r "$REPL" '{name: $n, status: "built", delta_bytes: $d, replaced_bytes: $r, ratio: (($d / $r * 10000 | round) / 10000)}' >> "$STATUS"
done

NFAIL="$(jq -s '[.[] | select(.status == "failed" or .status == "not_worth")] | length' "$STATUS")"; NIMG="${#IMAGES[@]}"
PARTIAL=false
if [ "$NFAIL" -gt 0 ] && [ -s "$ENTRIES" ]; then
  PARTIAL=true
  echo "make-container-delta-index: !!! PARTIAL: $NFAIL of $NIMG images WITHOUT delta: $(jq -rs '[.[] | select(.status == "failed" or .status == "not_worth") | .name + " (" + .status + (if .reason then "/" + .reason else "" end) + ")"] | join(", ")' "$STATUS") (devices take the full download for them) !!!" >&2
fi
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
jq -s '.' "$STATUS" | jq --slurpfile tops "$WORK/tops.jsonl" --arg b "$BOARD" --arg r "$REL" --arg ds "$DEC_SHA" --arg qs "$RUNNER_SHA" --arg qn "$(basename -- "${RUNNER:-none}")" \
  --argjson partial "$PARTIAL" --arg dv "${DVERS[*]:-}" \
  '{board: $b, release: $r, decoder_sha256: $ds} + (if $qs == "" then {} else {runner: {name: $qn, sha256: $qs, pinned: false}} end)
   + (if $partial then {partial: true} else {} end) + (if $dv == "" then {} else {docker: ($dv | split(" ") | map(split("=") | {(.[0]): .[1]}) | add)} end)
   + {images: (. | map(. as $i | $i + (([$tops[] | select(.name == $i.name)][0]) // {})))}' > "$WORK/stage/status.json"

# the generator must pass its own checker before it publishes anything
"$HERE/check-container-delta-index.sh" --dir "$WORK/stage" --keyring "$CERT" --board "$BOARD" --arch "$ARCH" --release "$REL" ${TCARGS[@]+"${TCARGS[@]}"} >"$WORK/check.log" 2>&1 \
  || { tail -8 "$WORK/check.log" >&2; die "the generated index fails its own checker: nothing published"; }
tail -1 "$WORK/check.log"

# publish: deltas and their sidecars first (file, then sidecar), index.json, index.raucb last; a failure removes only these files
mkdir -p "$DEST"
put() { local src="$1" name; name="$(basename "$src")"; cp "$src" "$DEST/.$name.partial"; mv -f "$DEST/.$name.partial" "$DEST/$name"; PUBLISHED+=("$DEST/$name"); }
if [ "$TESTMODE" = 1 ]; then   # first, so that even a partial output is marked: never publishable
  printf 'GA_CDX_TEST=1: produced with overrides (%s) and/or fake tools; NOT publishable\n' "${OVR[*]:-none}" > "$DEST/TEST-ONLY"; PUBLISHED+=("$DEST/TEST-ONLY")
fi
for f in "$WORK"/stage/*.ocidelta; do put "$f"; put "$f.sha256"; done
for f in "$WORK"/stage/*.config.json; do put "$f"; done
put "$WORK/stage/status.json"; put "$WORK/stage/index.json"; put "$WORK/stage/index.raucb"
if [ -n "$KEEP" ]; then   # the fetched OCI archives, for a person who wants to re-run or apply (fixtures)
  mkdir -p "$KEEP"
  for f in "$WORK"/*.oci; do b="$(basename "$f" .oci)"; mv "$f" "$KEEP/${b%%.*}-$(case "$b" in *.from) echo from ;; *) echo to ;; esac).oci-archive.tar"; done
fi
echo "published to $DEST: $(jq -r '[.deltas[] | .name + " " + (.delta_bytes|tostring) + "/" + (.replaced_bytes|tostring)] | join(", ")' "$DEST/index.json")"
echo "status: built"
