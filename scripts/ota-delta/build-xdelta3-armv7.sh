#!/usr/bin/env bash
# build-xdelta3-armv7.sh — build the STATIC armv7 xdelta3 decoder that ships inside
# a delta bundle (ADR-0056). Static: the device rootfs has no xdelta3, and a
# dynamic Debian binary would depend on the device's libc/liblzma versions.
#
#   build-xdelta3-armv7.sh <out-file>
#
# Runs in a pinned Debian container (cross compiler, amd64 host). The source
# tarball is pinned by sha256; the result is checked to be a static ARM
# executable and printed with its sha256 (record it next to the release).
set -euo pipefail
OUT="${1:?usage: build-xdelta3-armv7.sh <out-file>}"
IMG="debian:trixie-slim"
SRC_URL="https://deb.debian.org/debian/pool/main/x/xdelta3/xdelta3_3.0.11-dfsg.orig.tar.xz"
SRC_SHA256="${GA_XDELTA3_SRC_SHA256:-c730bf7a526eea39c1a371632c1abc980e7281bf5d1fead79d663de303498f5f}"   # measured 2026-12-02
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/build.sh" <<'IN'
set -eux
export DEBIAN_FRONTEND=noninteractive
dpkg --add-architecture armhf
apt-get update -qq
apt-get install -y -qq --no-install-recommends ca-certificates curl xz-utils make gcc-arm-linux-gnueabihf libc6-dev-armhf-cross liblzma-dev:armhf >/dev/null
cd /work
curl -fsSL -o src.tar.xz "$SRC_URL"
got="$(sha256sum src.tar.xz | cut -d' ' -f1)"
echo "source sha256: $got"
[ -n "$SRC_SHA256" ] && [ "$got" = "$SRC_SHA256" ] || { echo "REFUSED: source sha256 not pinned/does not match (GA_XDELTA3_SRC_SHA256)"; exit 3; }
mkdir s && tar -xf src.tar.xz -C s --strip-components=1
cd s
arm-linux-gnueabihf-gcc -O2 -static -o /work/xdelta3 \
  -DXD3_USE_LARGEFILE64=1 -DXD3_POSIX_RENAME=1 -DEXTERNAL_COMPRESSION=0 -DXD3_STDIO=1 -DXD3_DEBUG=0 \
  -DSECONDARY_DJW=1 -DSECONDARY_FGK=1 -DSECONDARY_LZMA=1 -DREGRESSION_TEST=0 -DSHELL_TESTS=0 -DXD3_MAIN=1 \
  -DSIZEOF_UNSIGNED_INT=4 -DSIZEOF_UNSIGNED_LONG=4 -DSIZEOF_UNSIGNED_LONG_LONG=8 -DSIZEOF_SIZE_T=4 \
  -D_FILE_OFFSET_BITS=64 xdelta3.c -llzma -lm
arm-linux-gnueabihf-strip /work/xdelta3
chown -R "$HOST_UID" /work
IN
docker run --rm -e SRC_URL="$SRC_URL" -e SRC_SHA256="$SRC_SHA256" -e HOST_UID="$(id -u):$(id -g)" -v "$WORK:/work" "$IMG" bash /work/build.sh
file "$WORK/xdelta3" | grep -q 'ARM, EABI5.*statically linked' || { echo "result is not a static ARM executable" >&2; exit 1; }
cp "$WORK/xdelta3" "$OUT"
echo "built $OUT sha256 $(sha256sum "$OUT" | cut -d' ' -f1)"
