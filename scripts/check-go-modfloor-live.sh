#!/usr/bin/env bash
# check-go-modfloor-live.sh [--list-only] [--floors FILE] OUT_DIR
#
# Runs the Go module floor hook (scripts/go-modbump.sh, strict mode) on the REAL
# sources of every Go package it is wired to, at the versions the image builds,
# BEFORE an image build does.
#
# WHY: bake 51530467491 (BOSv1.6.3-rc2, 2026-12-24) stopped 35 minutes in, in
# docker-cli 29.10.2's POST_PATCH hook: go-modfloor.sum did not pin
# golang.org/x/crypto v0.60.0/go.mod. Every pre-check was green, because nothing ran
# the hook on the real package sources; its fixtures (tests/ga_tests/build/go_toolchain/
# hook_selftest.sh) use a tiny file:// module universe.
#
# HOW: nothing is listed a second time here.
#   - the packages are the ones buildroot-external/go-modfloor.mk hooks
#     (`<PREFIX>_{PRE,POST}_PATCH_HOOKS += <PREFIX>_GA_MODBUMP`), at least
#     GA_MODFLOOR_MIN_PKGS of them (a pinned minimum, never read from that file);
#   - buildroot itself is configured with the iHost defconfig (scripts/lib/tree-paths.sh)
#     and runs `make <pkg>-patch` for each: the effective version (container-floor.mk /
#     runc-floor.mk overrides included), the download, the tarball check against the
#     tree's .hash files, the patches and the LIVE hook, exactly as in a bake;
#   - the Go is buildroot's host-go, and it must be the version
#     scripts/lib/go-toolchain.sh (ga_go_expected_version) says the image builds with.
# LIMITS: the iHost configuration only (the DSGW-210 has its own local.mk, defconfig and
# docker-engine patch copy, which this does not read); nothing is compiled, so a floor bump
# that breaks the BUILD still passes here; Go packages without a hook (tempio, for example)
# are not seen.
# FAIL when: a version cannot be read, a package is not enabled in the defconfig,
# fewer than the minimum were inspected, the hook did not run, failed, judged none of the
# floored modules or (NetBird) did not read its extra floor file, a tarball
# that has a hash file was not checked OK, or host-go is not the expected version.
# --list-only prints the hooked packages (PREFIX pkg) and checks the minimum only
# (used by the fixtures, tests/gates/go_modfloor_live/selftest.sh).
set -uo pipefail

GA_MODFLOOR_MIN_PKGS=7   # docker-cli docker-engine containerd runc telegraf netbird os-agent (2026-12-24)
# Packages whose download has no .hash file, each with the reason it is accepted. Anything
# not listed here that has no hash-check OK line in its download log is a FAIL.
declare -A NO_HASH_OK=(
  [netbird]="git download pinned to an immutable commit SHA (netbird.mk); the SHA is the content hash"
)

REPO="$(cd "$(dirname "$0")/.." && pwd)"
LIST_ONLY=0 FLOORS="$REPO/buildroot-external/go-modfloor.mk"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --list-only) LIST_ONLY=1; shift ;;
    --floors) FLOORS="$2"; shift 2 ;;
    *) break ;;
  esac
done
die() { echo "::error::go-modfloor-live: $*" >&2; exit 1; }

[[ -f "$FLOORS" ]] || die "floors file $FLOORS missing"
# PREFIX pkg-name, from the hook wiring itself. DOCKER_CLI -> docker-cli.
mapfile -t HOOKED < <(sed -n -E 's/^([A-Z0-9_]+)_(PRE|POST)_PATCH_HOOKS[[:space:]]*\+=[[:space:]]*\1_GA_MODBUMP[[:space:]]*$/\1/p' "$FLOORS" | sort -u)
if (( ${#HOOKED[@]} < GA_MODFLOOR_MIN_PKGS )); then
  die "only ${#HOOKED[@]} package(s) hooked in $(basename "$FLOORS") (${HOOKED[*]:-none}), at least $GA_MODFLOOR_MIN_PKGS expected"
fi
pkg_of() { local p="${1,,}"; echo "${p//_/-}"; }
# A package with its own extra floor file (GA_GO_MODBUMP_FLOORS_<P> = ...:<file>, NetBird):
# the modules ONLY that file names. Its log must judge at least one of them, otherwise the
# hook ran without the extra file. Read from the wiring, like the package list.
declare -A EXTRA_ONLY=()
FL_DIR="$(dirname "$FLOORS")"
base_mods="$(sed -n -E 's/^GA_GO_MODFLOOR[[:space:]]*\+?=[[:space:]]*([^[:space:]@]+)@.*/\1/p' "$FLOORS" | sort -u)"
while read -r P f; do
  [[ -f "$FL_DIR/$f" ]] || die "$P: extra floor file $f named in $(basename "$FLOORS") is missing"
  only="$(sed -n -E 's/^GA_GO_MODFLOOR[[:space:]]*\+?=[[:space:]]*([^[:space:]@]+)@.*/\1/p' "$FL_DIR/$f" | sort -u | comm -23 - <(printf '%s\n' "$base_mods"))"
  [[ -n "$only" ]] || die "$P: extra floor file $f names no module of its own"
  EXTRA_ONLY[$P]="$(paste -sd'|' <<<"$only" | sed 's/\./\\./g')"
done < <(sed -n -E 's#^GA_GO_MODBUMP_FLOORS_([A-Z0-9_]+)[[:space:]]*=.*:\$\(BR2_EXTERNAL_GA_HAOS_PATH\)/([^[:space:]:]+)[[:space:]]*$#\1 \2#p' "$FLOORS")
if (( LIST_ONLY )); then
  for P in "${HOOKED[@]}"; do echo "$P $(pkg_of "$P")${EXTRA_ONLY[$P]:+ extra-floor-only: ${EXTRA_ONLY[$P]}}"; done
  exit 0
fi

OUT="${1:?usage: $0 [--list-only] [--floors FILE] OUT_DIR}"
mkdir -p "$OUT" || die "cannot create $OUT"
OUT="$(cd "$OUT" && pwd)"
# shellcheck source=lib/tree-paths.sh
. "$REPO/scripts/lib/tree-paths.sh"
# shellcheck source=lib/go-toolchain.sh
. "$REPO/scripts/lib/go-toolchain.sh"
BR="$REPO/$GA_HAOS_DIR/buildroot"
[[ -f "$BR/Makefile" ]] || die "buildroot not checked out at $BR (git submodule update --init haos; git -C haos submodule update --init buildroot)"
BOARD_DIR="$(ga_board_var BOARD_DIR ihost)" || die "no iHost board dir in tree-paths.sh"
DEFCONFIG="$(basename "$(ga_board_var DEFCONFIG ihost)")" || die "no iHost defconfig in tree-paths.sh"
EXT="$REPO/$GA_HAOS_DIR/buildroot-external:$REPO/$BOARD_DIR:$REPO/$GA_LAYER_DIR"
GO_WANT="$(ga_go_expected_version "$BR" "$REPO/$GA_LAYER_DIR")" || die "cannot read the Go version the image builds with (ga_go_expected_version)"
# strict mode only: discover mode prints pins instead of failing
unset GA_GO_MODBUMP_DISCOVER GA_GO_MODBUMP_SUMDB BR2_EXTERNAL
export BR2_DL_DIR="${BR2_DL_DIR:-$OUT/dl}"
# HOST_GO_DEPENDENCIES_CGO= : buildroot makes host-go depend on the whole cross toolchain
# (package/go/go.mk, for cgo), about twenty minutes of gcc + glibc. Downloading, vendoring
# and the hook (`go list -m`, `go get`, `go mod vendor`) compile nothing, so the check drops
# that one dependency on the command line; the Go binary and everything the hook reads are
# unchanged. A real build keeps it.
MK=(make --no-print-directory -C "$BR" O="$OUT/build-out" BR2_EXTERNAL="$EXT" HOST_GO_DEPENDENCIES_CGO=)

echo "go-modfloor-live: board ihost ($DEFCONFIG), Go expected go$GO_WANT, ${#HOOKED[@]} hooked package(s)"
"${MK[@]}" "$DEFCONFIG" > "$OUT/defconfig.log" 2>&1 || { tail -n 30 "$OUT/defconfig.log"; die "make $DEFCONFIG failed"; }
# The image builds host-go FROM SOURCE (buildroot's default, a five-stage bootstrap, far
# longer than this whole check). Module resolution does not depend on how the compiler was
# built, only on its version, so by default the check takes buildroot's PRE-BUILT host-go of
# the same version (hash-checked like every download) and holds it to the image's version
# below. GA_MODFLOOR_HOST_GO=src keeps the source build (exactly the image's compiler).
# ccache (BR2_CCACHE, cache dir /cache/cc inside the build container) only speeds up compiling
# and is not part of what is checked; building host-ccache would cost ten minutes, and its
# cache dir does not exist outside the container.
sed -i 's/^BR2_CCACHE=y$/# BR2_CCACHE is not set/' "$OUT/build-out/.config"
if [[ "${GA_MODFLOOR_HOST_GO:-bin}" == bin ]]; then
  sed -i -e 's/^BR2_PACKAGE_HOST_GO_SRC=y$/# BR2_PACKAGE_HOST_GO_SRC is not set/' \
         -e 's/^# BR2_PACKAGE_HOST_GO_BIN is not set$/BR2_PACKAGE_HOST_GO_BIN=y/' "$OUT/build-out/.config"
  "${MK[@]}" olddefconfig >> "$OUT/defconfig.log" 2>&1 || die "make olddefconfig failed"
  grep -qx 'BR2_PACKAGE_HOST_GO_BIN=y' "$OUT/build-out/.config" || die "could not switch to the pre-built host-go"
  echo "go-modfloor-live: host-go pre-built (same version as the image's source build; GA_MODFLOOR_HOST_GO=src to build it)"
fi
"${MK[@]}" olddefconfig >> "$OUT/defconfig.log" 2>&1 || die "make olddefconfig failed"
grep -q '^BR2_CCACHE=y' "$OUT/build-out/.config" && die "could not switch ccache off"

inspected=0 failed=0 go_checked=0
declare -a ROWS=()
for P in "${HOOKED[@]}"; do
  pkg="$(pkg_of "$P")" log="$OUT/$pkg.log"
  if ! grep -qx "BR2_PACKAGE_${P}=y" "$OUT/build-out/.config"; then
    echo "::error::$pkg: hooked in go-modfloor.mk but BR2_PACKAGE_${P} is not enabled in $DEFCONFIG"
    failed=$((failed+1)); ROWS+=("$pkg | - | not enabled"); continue
  fi
  vars="$("${MK[@]}" -s printvars VARS="${P}_VERSION ${P}_SOURCE" 2>/dev/null)"
  ver="$(sed -n "s/^${P}_VERSION=//p" <<<"$vars")" src="$(sed -n "s/^${P}_SOURCE=//p" <<<"$vars")"
  if [[ -z "$ver" || -z "$src" ]]; then
    echo "::error::$pkg: cannot read ${P}_VERSION / ${P}_SOURCE from the tree"; failed=$((failed+1)); ROWS+=("$pkg | ? | version unreadable"); continue
  fi
  echo "== $pkg $ver ($src)"
  "${MK[@]}" "$pkg-patch" > "$log" 2>&1; rc=$?
  grep -E 'go-modbump:|: OK \(sha256|No hash found|ERROR' "$log" | cut -c1-240
  why=""
  if (( rc != 0 )); then
    why="make $pkg-patch failed (rc $rc)"
    grep -q 'go-modbump: FATAL' "$log" || { echo "--- last lines of $log"; tail -n 25 "$log"; }
  elif ! grep -q '^go-modbump: ' "$log"; then
    why="the hook did not run (no go-modbump line in the log)"
  elif ! grep -qE '^go-modbump: [^ ]+ [^ ]+ (-> |>= floor )' "$log"; then
    why="the hook found none of the floored modules (every one skipped) - it did not judge this package"
  elif [[ -n "${EXTRA_ONLY[$P]:-}" ]] && ! grep -qE "^go-modbump: (${EXTRA_ONLY[$P]}) " "$log"; then
    why="the hook did not read the package's extra floor file (no module only that file names: ${EXTRA_ONLY[$P]//|/, })"
  elif [[ ! -f "$OUT/build-out/build/$pkg-$ver/.stamp_patched" ]]; then
    why="no patched build dir $pkg-$ver (the version built is not the one read)"
  elif ! grep -qF "$src: OK (sha256" "$log"; then
    if [[ -n "${NO_HASH_OK[$pkg]:-}" ]]; then
      echo "::notice::$pkg: no hash file, accepted: ${NO_HASH_OK[$pkg]}"
    else
      why="tarball not checked against a .hash file of the tree"
      # What a hash file would hold (to be reviewed, never trusted from one download alone).
      tb="$(find "$BR2_DL_DIR" -name "$src" -type f 2>/dev/null | head -n 1)"
      [[ -n "$tb" ]] && echo "    sha256  $(sha256sum "$tb" | cut -d' ' -f1)  $src"
      for lf in $("${MK[@]}" -s printvars VARS="${P}_LICENSE_FILES" 2>/dev/null | sed -n "s/^${P}_LICENSE_FILES=//p"); do
        [[ -f "$OUT/build-out/build/$pkg-$ver/$lf" ]] && echo "    sha256  $(sha256sum "$OUT/build-out/build/$pkg-$ver/$lf" | cut -d' ' -f1)  $lf"
      done
    fi
  fi
  if (( ! go_checked )) && [[ -x "$OUT/build-out/host/bin/go" ]]; then
    go_checked=1
    got="$("$OUT/build-out/host/bin/go" env GOVERSION 2>/dev/null)"
    if [[ "$got" != "go$GO_WANT" ]]; then
      echo "::error::host-go is '$got', the image builds with go$GO_WANT (ga_go_expected_version)"; failed=$((failed+1))
    else echo "go-modfloor-live: host-go $got = the image's Go"; fi
  fi
  inspected=$((inspected+1))
  if [[ -n "$why" ]]; then
    echo "::error::$pkg $ver: $why"; failed=$((failed+1)); ROWS+=("$pkg | $ver | 🔴 $why")
  else ROWS+=("$pkg | $ver | 🟢 hook green"); fi
done

(( go_checked )) || { echo "::error::host-go was never installed, the Go version is unchecked"; failed=$((failed+1)); }
{
  echo "### Go module floor hook on the real packages (go$GO_WANT)"
  echo; echo "| package | version | result |"; echo "|---|---|---|"
  for r in "${ROWS[@]}"; do echo "| $r |"; done
} > "$OUT/summary.md"
cat "$OUT/summary.md"
if (( inspected < GA_MODFLOOR_MIN_PKGS )); then
  die "inspected $inspected package(s), at least $GA_MODFLOOR_MIN_PKGS expected"
fi
(( failed == 0 )) || die "$failed problem(s) in $inspected inspected package(s)"
echo "go-modfloor-live: OK, $inspected package(s) inspected, hook green on all"
