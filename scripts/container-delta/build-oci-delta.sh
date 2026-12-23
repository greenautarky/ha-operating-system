#!/usr/bin/env bash
# build-oci-delta.sh — build the STATIC oci-delta tool (our pinned fork: upstream
# containers/oci-delta at one commit + oci-delta-blockwriter.patch) for one architecture.
#
#   build-oci-delta.sh <amd64|aarch64|armv7> <out-file>
#   build-oci-delta.sh --verify <amd64|aarch64|armv7> <file>   # compare a file with the pin
#
#   amd64    builder                    ELF e_machine 0x3e EM_X86_64
#   aarch64  DSGW-210 (haos-dsgw210)    ELF e_machine 0xb7 EM_AARCH64
#   armv7    iHost (haos-ihost)         ELF e_machine 0x28 EM_ARM
#
# Same pattern as scripts/ota-delta/build-xdelta3.sh: the build environment is pinned
# (Go toolchain image by DIGEST, source by commit + tarball sha256, patch by sha256), the
# result is checked to be a static executable of the requested machine, and its sha256 is
# printed; the sha256 pins live in oci-delta-pins.tsv. Why a patch: with the upstream code
# the recompressed layer is not byte-identical to the registry's (containers/oci-delta#97);
# the patch writes fixed 32 KiB blocks into the gzip writer. The second patch removes the
# rootless user-namespace re-exec of main.go, which never ends in a CGO_ENABLED=0 build
# (found 2026-12-23: the unpatched static binary fork-bombs on --help, also as root).
#
# Go module downloads are verified by go.sum (-mod=readonly; GONOSUMDB and friends are
# unset). GOTOOLCHAIN=local: no toolchain is downloaded.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PINS="${GA_OCI_DELTA_PINS:-$HERE/oci-delta-pins.tsv}"
PATCH="${GA_OCI_DELTA_PATCH:-$HERE/oci-delta-blockwriter.patch}"
PATCH2="${GA_OCI_DELTA_PATCH2:-$HERE/oci-delta-no-reexec.patch}"
USAGE="usage: build-oci-delta.sh <amd64|aarch64|armv7> <out-file> | --verify <amd64|aarch64|armv7> <file>"

# ── pins ────────────────────────────────────────────────────────────────────
# Toolchain: official golang image (go1.27.5, bookworm), by digest. Measured 2026-12-23.
IMG="golang@sha256:d545147393d9f53226bb60624f0f53a6173493c9d3eb456ec800e15b9152036e"
UPSTREAM_REPO="containers/oci-delta"
COMMIT="15c02d0356635b40687523e20b5dadd34222cc83"
SRC_URL="https://codeload.github.com/$UPSTREAM_REPO/tar.gz/$COMMIT"
SRC_SHA256="689e03eef4be576611e2de05cf380f45a90e721ce91a4b9aaf94ef01ed5429d4"   # measured 2026-12-23
PATCH_SHA256="1b8a38f113ef255c0c4379dcfec3cf5919f35a2bbecb490b0538d67d3f776545"
PATCH2_SHA256="066d410c935741f92c4020a030fc8ea98c57cb46459e1c526697d2559ab8ff67"

arch_vars() {  # sets GOARCH_ GOARM_ MACHINE FILE_RE for $1, or returns 1
  case "$1" in
    amd64)   GOARCH_=amd64; GOARM_=;  MACHINE=3e00; FILE_RE='x86-64.*statically linked' ;;
    aarch64) GOARCH_=arm64; GOARM_=;  MACHINE=b700; FILE_RE='ARM aarch64.*statically linked' ;;
    armv7)   GOARCH_=arm;   GOARM_=7; MACHINE=2800; FILE_RE='ARM, EABI5.*statically linked' ;;
    *) return 1 ;;
  esac
}
sha() { sha256sum "$1" | cut -d' ' -f1; }

if [ "${1:-}" = "--verify" ]; then
  ARCH="${2:?$USAGE}"; FILE="${3:?$USAGE}"
  arch_vars "$ARCH" || { echo "build-oci-delta: unknown architecture '$ARCH' (amd64|aarch64|armv7)" >&2; exit 2; }
  [ -f "$FILE" ] || { echo "build-oci-delta: $FILE is not a file" >&2; exit 2; }
  want="$(awk -F'\t' -v a="$ARCH" '$1 == a { print $2 }' "$PINS")"
  [ -n "$want" ] || { echo "VERIFY FAILED: no pin for $ARCH in $PINS" >&2; exit 1; }
  got="$(sha "$FILE")"
  if [ "$got" != "$want" ]; then
    echo "VERIFY FAILED: $ARCH sha256 $got does not match the pin $want" >&2; exit 1
  fi
  echo "verify OK: $ARCH sha256 $got equals the pin"
  exit 0
fi

ARCH="${1:?$USAGE}"
OUT="${2:?$USAGE}"
arch_vars "$ARCH" || { echo "build-oci-delta: unknown architecture '$ARCH' (amd64|aarch64|armv7)" >&2; exit 2; }

# The patches are checked before anything is fetched or run.
for pp in "$PATCH:$PATCH_SHA256" "$PATCH2:$PATCH2_SHA256"; do
  pf="${pp%:*}"; pw="${pp##*:}"
  [ -f "$pf" ] || { echo "REFUSED: patch file $pf missing" >&2; exit 3; }
  pg="$(sha "$pf")"
  [ "$pg" = "$pw" ] || { echo "REFUSED: patch sha256 $pg of $(basename "$pf") does not match the pin $pw" >&2; exit 3; }
done

: "${TMPDIR:?set TMPDIR to a scratch directory (never /tmp directly)}"
WORK="$(mktemp -d "$TMPDIR/oci-delta-build.XXXXXX")"; trap 'rm -rf "$WORK"' EXIT
cp "$PATCH" "$WORK/blockwriter.patch"; cp "$PATCH2" "$WORK/no-reexec.patch"
cat > "$WORK/build.sh" <<'IN'
set -eu
trap 'chown -R "$HOST_UID" /work' EXIT   # the host user must be able to remove the work dir
cd /work
curl -fsSL -o src.tar.gz "$SRC_URL"
got="$(sha256sum src.tar.gz | cut -d' ' -f1)"
echo "source sha256: $got"
[ "$got" = "$SRC_SHA256" ] || { echo "REFUSED: source tarball sha256 does not match the pin"; exit 3; }
# the archive header carries the commit it was made from
tc="$(gzip -dc src.tar.gz | git get-tar-commit-id)"
[ "$tc" = "$COMMIT" ] || { echo "REFUSED: tarball commit $tc is not $COMMIT"; exit 3; }
mkdir s && tar -xzf src.tar.gz -C s --strip-components=1
cd s
for pf in ../blockwriter.patch ../no-reexec.patch; do
  git apply --check "$pf" || { echo "REFUSED: patch $pf does not apply"; exit 3; }
  git apply "$pf"
done
test -f pkg/oci-delta/blockwriter.go && grep -q 'newBlockWriter(' pkg/oci-delta/apply.go \
  && ! grep -q '^[[:space:]]*unshare\.MaybeReexec' main.go \
  || { echo "REFUSED: patches applied but their result is not in the tree"; exit 3; }
echo "patch applied"
export GOTOOLCHAIN=local GOFLAGS=-mod=readonly GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org
unset GONOSUMDB GONOSUMCHECK GOINSECURE GOPRIVATE GONOPROXY
export CGO_ENABLED=0 GOOS=linux GOARCH="$GOARCH_"
[ -z "$GOARM_" ] || export GOARM="$GOARM_"
go version
go build -trimpath -buildvcs=false -tags no_ostree -ldflags '-s -w -buildid=' -o /work/oci-delta .
IN
docker run --rm -e SRC_URL="$SRC_URL" -e SRC_SHA256="$SRC_SHA256" -e COMMIT="$COMMIT" \
  -e GOARCH_="$GOARCH_" -e GOARM_="$GOARM_" -e HOST_UID="$(id -u):$(id -g)" \
  -v "$WORK:/work" "$IMG" bash /work/build.sh
file "$WORK/oci-delta" | grep -q "$FILE_RE" || { echo "result is not a static $ARCH executable: $(file -b "$WORK/oci-delta")" >&2; exit 1; }
[ "$(od -An -tx1 -j18 -N2 "$WORK/oci-delta" | tr -d ' ')" = "$MACHINE" ] || { echo "result has the wrong ELF machine (want $MACHINE)" >&2; exit 1; }
# the amd64 binary is also RUN once (a build that links but loops would pass the checks above)
if [ "$ARCH" = amd64 ]; then
  timeout 60 docker run --rm --pids-limit 128 -v "$WORK:/work:ro" "$IMG" /work/oci-delta --help | grep -q 'applying deltas' \
    || { echo "smoke test failed: oci-delta --help" >&2; exit 1; }
  echo "smoke: oci-delta --help ok"
fi
cp "$WORK/oci-delta" "$OUT"
echo "built $OUT ($ARCH) sha256 $(sha "$OUT")"
