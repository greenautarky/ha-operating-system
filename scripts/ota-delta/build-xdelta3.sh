#!/usr/bin/env bash
# build-xdelta3.sh — build the STATIC xdelta3 decoder that ships inside a delta
# bundle (ADR-0056), for one device architecture. Static: the device rootfs has
# no xdelta3, and a dynamic Debian binary would depend on the device's
# libc/liblzma versions.
#
#   build-xdelta3.sh <armv7|aarch64> <out-file>
#
#   armv7    iHost (haos-ihost)          ELF e_machine 0x28 EM_ARM
#   aarch64  DSGW-210 (haos-dsgw210)     ELF e_machine 0xb7 EM_AARCH64
#
# The board -> architecture mapping that decides which decoder a bundle may carry
# lives in make-delta-bundle.sh (decoder_machine); this script only builds.
# Runs in a pinned Debian container (cross compiler, amd64 host). The source
# tarball is pinned by sha256; the result is checked to be a static executable of
# the requested machine and printed with its sha256 (record it next to the release).
set -euo pipefail
ARCH="${1:?usage: build-xdelta3.sh <armv7|aarch64> <out-file>}"
OUT="${2:?usage: build-xdelta3.sh <armv7|aarch64> <out-file>}"
case "$ARCH" in
  armv7)   DEB_ARCH=armhf; TRIPLET=arm-linux-gnueabihf; LONG=4; MACHINE=2800; FILE_RE='ARM, EABI5.*statically linked' ;;
  aarch64) DEB_ARCH=arm64; TRIPLET=aarch64-linux-gnu;   LONG=8; MACHINE=b700; FILE_RE='ARM aarch64.*statically linked' ;;
  *) echo "build-xdelta3: unknown architecture '$ARCH' (armv7|aarch64)" >&2; exit 2 ;;
esac
# Build environment pinned (review of #1295): the image by digest, every package from
# one Debian snapshot - so the same commit builds the same decoder next month, and the
# sha256 pins in decoder-pins.tsv stay true. Measured 2026-12-15.
IMG="debian@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0"   # trixie-slim
SNAPSHOT="${GA_XDELTA3_SNAPSHOT:-20261214T000000Z}"
SRC_URL="https://deb.debian.org/debian/pool/main/x/xdelta3/xdelta3_3.0.11-dfsg.orig.tar.xz"
SRC_SHA256="${GA_XDELTA3_SRC_SHA256:-c730bf7a526eea39c1a371632c1abc980e7281bf5d1fead79d663de303498f5f}"   # measured 2026-12-02
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
cat > "$WORK/build.sh" <<'IN'
set -eux
export DEBIAN_FRONTEND=noninteractive
dpkg --add-architecture "$DEB_ARCH"
rm -f /etc/apt/sources.list /etc/apt/sources.list.d/*
cat > /etc/apt/sources.list.d/snapshot.sources <<SRC
Types: deb
URIs: http://snapshot.debian.org/archive/debian/$SNAPSHOT/
Suites: trixie
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
Check-Valid-Until: no
SRC
apt-get -o Acquire::Retries=5 update -qq
apt-get install -y -qq --no-install-recommends ca-certificates curl xz-utils make "gcc-$TRIPLET" "libc6-dev-$DEB_ARCH-cross" "liblzma-dev:$DEB_ARCH" >/dev/null
cd /work
curl -fsSL -o src.tar.xz "$SRC_URL"
got="$(sha256sum src.tar.xz | cut -d' ' -f1)"
echo "source sha256: $got"
[ -n "$SRC_SHA256" ] && [ "$got" = "$SRC_SHA256" ] || { echo "REFUSED: source sha256 not pinned/does not match (GA_XDELTA3_SRC_SHA256)"; exit 3; }
mkdir s && tar -xf src.tar.xz -C s --strip-components=1
cd s
"$TRIPLET-gcc" -O2 -static -o /work/xdelta3 \
  -DXD3_USE_LARGEFILE64=1 -DXD3_POSIX_RENAME=1 -DEXTERNAL_COMPRESSION=0 -DXD3_STDIO=1 -DXD3_DEBUG=0 \
  -DSECONDARY_DJW=1 -DSECONDARY_FGK=1 -DSECONDARY_LZMA=1 -DREGRESSION_TEST=0 -DSHELL_TESTS=0 -DXD3_MAIN=1 \
  -DSIZEOF_UNSIGNED_INT=4 -DSIZEOF_UNSIGNED_LONG="$LONG" -DSIZEOF_UNSIGNED_LONG_LONG=8 -DSIZEOF_SIZE_T="$LONG" \
  -D_FILE_OFFSET_BITS=64 xdelta3.c -llzma -lm
"$TRIPLET-strip" /work/xdelta3
chown -R "$HOST_UID" /work
IN
docker run --rm -e SRC_URL="$SRC_URL" -e SRC_SHA256="$SRC_SHA256" -e SNAPSHOT="$SNAPSHOT" -e DEB_ARCH="$DEB_ARCH" -e TRIPLET="$TRIPLET" -e LONG="$LONG" \
  -e HOST_UID="$(id -u):$(id -g)" -v "$WORK:/work" "$IMG" bash /work/build.sh
grep <<<"$(file "$WORK/xdelta3")" -q "$FILE_RE" || { echo "result is not a static $ARCH executable: $(file -b "$WORK/xdelta3")" >&2; exit 1; }
[ "$(od -An -tx1 -j18 -N2 "$WORK/xdelta3" | tr -d ' ')" = "$MACHINE" ] || { echo "result has the wrong ELF machine (want $MACHINE)" >&2; exit 1; }
cp "$WORK/xdelta3" "$OUT"
echo "built $OUT ($ARCH) sha256 $(sha256sum "$OUT" | cut -d' ' -f1)"
