#!/usr/bin/env bash
# build-ga-oci-delta-apply.sh — build the STATIC ga-oci-delta-apply decoder (WP6 container
# [also the builder-side ga-oci-delta-create: see build-ga-oci-delta-create.sh]
# delta): a ~50-line wrapper (ga-oci-delta-apply/main.go) around the library of our pinned
# fork of containers/oci-delta (upstream commit + oci-delta-blockwriter.patch), for one arch.
#
#   build-ga-oci-delta-apply.sh <amd64|aarch64|armv7> <out-file>
#   build-ga-oci-delta-apply.sh --verify <amd64|aarch64|armv7> <file>   # compare a file with the pin
#
#   amd64    host tests only            ELF e_machine 0x3e EM_X86_64
#   aarch64  DSGW-210 (haos-dsgw210)    ELF e_machine 0xb7 EM_AARCH64
#   armv7    iHost (haos-ihost)         ELF e_machine 0x28 EM_ARM
#
# Same pattern as scripts/ota-delta/build-xdelta3.sh: the build environment is pinned
# (Go toolchain image by DIGEST, source by git commit + tree hash, patch by sha256), the
# result is checked to be a static executable of the requested machine, and its sha256 is
# printed; the pins live in ga-oci-delta-apply-pins.tsv. Why a patch: with the upstream code
# the recompressed layer is not byte-identical to the registry's (containers/oci-delta#97);
# the patch writes fixed 32 KiB blocks into the gzip writer. The wrapper uses the library
# only (no container storage, no user namespace, no re-exec); the oci-delta CLI is NOT built.
#
# Go module downloads are verified by go.sum (-mod=readonly; GONOSUMDB and friends are
# unset). GOTOOLCHAIN=local: no toolchain is downloaded.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The same pinned toolchain, source and patch build both wrappers: ga-oci-delta-apply (device
# side, default) and ga-oci-delta-create (builder side, via build-ga-oci-delta-create.sh, which
# sets GA_OCI_DELTA_TOOL). Each has its own pin file; create is pinned for amd64 only.
TOOL="${GA_OCI_DELTA_TOOL:-ga-oci-delta-apply}"
case "$TOOL" in ga-oci-delta-apply|ga-oci-delta-create) ;; *) echo "build-ga-oci-delta-apply: unknown tool '$TOOL'" >&2; exit 2 ;; esac
PINS="${GA_OCI_DELTA_PINS:-$HERE/$TOOL-pins.tsv}"
PATCH="${GA_OCI_DELTA_PATCH:-$HERE/oci-delta-blockwriter.patch}"
WRAPPER="$HERE/$TOOL"
USAGE="usage: build-ga-oci-delta-apply.sh <amd64|aarch64|armv7> <out-file> | --verify <amd64|aarch64|armv7> <file>"

# ── pins ────────────────────────────────────────────────────────────────────
# Toolchain: official golang image (go1.26.12, bookworm), by digest. Measured 2026-12-23.
# The toolchain is part of the RESULT, not only of the build: the decoder recompresses every rebuilt layer with Go's
# compress/gzip and the digest must equal the registry's. The Core layers of our registry reproduce byte for byte with
# go1.24.13, go1.25.14 and go1.26.12 and do NOT with go1.27.5 (measured 2026-12-23 on a 373 KB layer of the aarch64
# Core: 134860 bytes in the registry and with go1.24-1.26, 140585 bytes with go1.27.5). So this pin must not move to a
# Go release whose compress/flate output differs, and the apply proof (verify-container-delta-apply.sh) is run in CI.
IMG="golang@sha256:d82c8c8dab5c865232fec0667bc1d1e7796800739ec1cac0c9ba88dd744adeb0"
# Source: fetched with git at the pinned commit; commit id AND tree hash are checked
# (git objects are content-addressed; a tarball sha256 is not byte-stable).
SRC_URL="https://github.com/containers/oci-delta.git"
COMMIT="15c02d0356635b40687523e20b5dadd34222cc83"
TREE="8557bd6de3b64d72da8424ff638dda2e9c5f26c1"   # measured 2026-12-23
PATCH_SHA256="1b8a38f113ef255c0c4379dcfec3cf5919f35a2bbecb490b0538d67d3f776545"
# Smoke run: pids limit 64, the limit the 2026-12-11 device runs of this decoder used successfully.
SMOKE_PIDS=64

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
  arch_vars "$ARCH" || { echo "build-ga-oci-delta-apply: unknown architecture '$ARCH' (amd64|aarch64|armv7)" >&2; exit 2; }
  [ -f "$FILE" ] || { echo "build-ga-oci-delta-apply: $FILE is not a file" >&2; exit 2; }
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
arch_vars "$ARCH" || { echo "build-ga-oci-delta-apply: unknown architecture '$ARCH' (amd64|aarch64|armv7)" >&2; exit 2; }

# The patch is checked before anything is fetched or run.
[ -f "$PATCH" ] || { echo "REFUSED: patch file $PATCH missing" >&2; exit 3; }
got_patch="$(sha "$PATCH")"
[ "$got_patch" = "$PATCH_SHA256" ] || { echo "REFUSED: patch sha256 $got_patch does not match the pin $PATCH_SHA256" >&2; exit 3; }

: "${TMPDIR:?set TMPDIR to a scratch directory (never /tmp directly)}"
WORK="$(mktemp -d "$TMPDIR/ga-oci-delta-build.XXXXXX")"
CNAME="ga-oci-delta-smoke-$$"
trap 'docker rm -f "$CNAME" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT
cp "$PATCH" "$WORK/blockwriter.patch"
mkdir "$WORK/w"; cp "$WRAPPER/main.go" "$WRAPPER/go.mod" "$WRAPPER/go.sum" "$WORK/w/"
cat > "$WORK/build.sh" <<'IN'
set -eu
trap 'chown -R "$HOST_UID" /work' EXIT   # the host user must be able to remove the work dir
cd /work/w
mkdir oci-delta-src && cd oci-delta-src
git init -q .
git fetch -q --depth 1 "$SRC_URL" "$COMMIT"
git checkout -q FETCH_HEAD
got="$(git rev-parse HEAD)"; gt="$(git rev-parse 'HEAD^{tree}')"
echo "source commit: $got tree: $gt"
[ "$got" = "$COMMIT" ] || { echo "REFUSED: fetched commit $got is not the pin $COMMIT"; exit 3; }
[ "$gt" = "$TREE" ] || { echo "REFUSED: fetched tree $gt is not the pin $TREE"; exit 3; }
git apply --check ../../blockwriter.patch || { echo "REFUSED: patch does not apply"; exit 3; }
git apply ../../blockwriter.patch
test -f pkg/oci-delta/blockwriter.go && grep -q 'newBlockWriter(' pkg/oci-delta/apply.go \
  || { echo "REFUSED: patch applied but its result is not in the tree"; exit 3; }
echo "patch applied"
rm -rf .git
cd ..
export GOTOOLCHAIN=local GOFLAGS=-mod=readonly GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org
unset GONOSUMDB GONOSUMCHECK GOINSECURE GOPRIVATE GONOPROXY
export CGO_ENABLED=0 GOOS=linux GOARCH="$GOARCH_"
[ -z "$GOARM_" ] || export GOARM="$GOARM_"
go version
go build -trimpath -buildvcs=false -ldflags '-s -w -buildid=' -o /work/"$TOOL" .
IN
docker run --rm -e SRC_URL="$SRC_URL" -e TREE="$TREE" -e COMMIT="$COMMIT" \
  -e TOOL="$TOOL" -e GOARCH_="$GOARCH_" -e GOARM_="$GOARM_" -e HOST_UID="$(id -u):$(id -g)" \
  -v "$WORK:/work" "$IMG" bash /work/build.sh
BIN="$WORK/$TOOL"
chmod 755 "$WORK" "$BIN"   # the non-root smoke run must be able to reach it (mktemp makes the dir 0700)
grep -q "$FILE_RE" <<<"$(file "$BIN")" || { echo "result is not a static $ARCH executable: $(file -b "$BIN")" >&2; exit 1; }
[ "$(od -An -tx1 -j18 -N2 "$BIN" | tr -d ' ')" = "$MACHINE" ] || { echo "result has the wrong ELF machine (want $MACHINE)" >&2; exit 1; }
# the amd64 binary is also RUN (host tests only build amd64; a binary that links but loops or
# ignores its guards would pass the checks above): as root with no arguments it prints the
# usage and exits 2; as a non-root user it refuses (exit 1). The container is named and
# removed in the trap, so a timeout cannot leave a stray one. The pids limit keeps a runaway
# process tree from exhausting the host (64: the limit of the 2026-12-11 device runs).
if [ "$ARCH" = amd64 ] && [ "$TOOL" = ga-oci-delta-apply ]; then
  rc=0; msg="$(timeout 60 docker run --rm --name "$CNAME" --pids-limit "$SMOKE_PIDS" -v "$WORK:/work:ro" "$IMG" /work/ga-oci-delta-apply 2>&1)" || rc=$?
  { [ "$rc" -eq 2 ] && grep <<<"$msg" -q '^usage: ga-oci-delta-apply'; } \
    || { echo "smoke test failed: as root with no arguments expected usage and exit 2 (rc=$rc): $msg" >&2; exit 1; }
  rc=0; msg="$(timeout 60 docker run --rm --name "$CNAME" --pids-limit "$SMOKE_PIDS" -u 1000 -v "$WORK:/work:ro" "$IMG" /work/ga-oci-delta-apply 2>&1)" || rc=$?
  { [ "$rc" -eq 1 ] && grep <<<"$msg" -q 'refusing to run as a non-root user'; } \
    || { echo "smoke test failed: as non-root expected a refusal and exit 1 (rc=$rc): $msg" >&2; exit 1; }
  echo "smoke: root without arguments prints usage (exit 2), non-root refuses (exit 1)"
elif [ "$ARCH" = amd64 ]; then   # ga-oci-delta-create: no root rule; usage, and a refusal on missing inputs
  rc=0; msg="$(timeout 60 docker run --rm --name "$CNAME" --pids-limit "$SMOKE_PIDS" -v "$WORK:/work:ro" "$IMG" /work/ga-oci-delta-create 2>&1)" || rc=$?
  { [ "$rc" -eq 2 ] && echo "$msg" | grep -q '^usage: ga-oci-delta-create'; } \
    || { echo "smoke test failed: with no arguments expected usage and exit 2 (rc=$rc): $msg" >&2; exit 1; }
  rc=0; msg="$(timeout 60 docker run --rm --name "$CNAME" --pids-limit "$SMOKE_PIDS" --tmpfs /t -v "$WORK:/work:ro" "$IMG" /work/ga-oci-delta-create /nonexistent.old /nonexistent.new /t/out.ocidelta /t 2>&1)" || rc=$?
  { [ "$rc" -eq 1 ] && echo "$msg" | grep -q 'ga-oci-delta-create: old image'; } \
    || { echo "smoke test failed: with a missing input expected a refusal and exit 1 (rc=$rc): $msg" >&2; exit 1; }
  echo "smoke: no arguments prints usage (exit 2), a missing input is refused (exit 1)"
fi
cp "$BIN" "$OUT"
echo "built $OUT ($ARCH) sha256 $(sha "$OUT")"
