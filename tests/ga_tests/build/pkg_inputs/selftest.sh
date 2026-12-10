#!/usr/bin/env bash
# Fixtures for scripts/lib/pkg-inputs.sh -- the rebuild trigger for packages
# whose patches / configure options WE carry (libglib2, xz, fluent-bit).
#
# WHAT THIS EXISTS FOR
#   Buildroot does not look at BR2_GLOBAL_PATCH_DIR or at <PKG>_CONF_OPTS again
#   once a package has its stamp files. On a reused output tree (the `update`
#   bake) a CVE patch or the minimal-fluent-bit switches would be silently
#   skipped and the bake would be green. ga_build.sh therefore fingerprints those
#   inputs and dircleans the package when they changed.
#
#   * It sources the LIVE scripts/lib/pkg-inputs.sh and stubs only `make` (what
#     the subject calls out to), recording the targets it was asked to build.
#     If a function stops being found, it FAILS (never skips).
#   * must-rebuild: no record; a patch added; a patch edited; a patch renamed;
#     the fluent-bit configure options changed -- each exactly the right package.
#   * must-not-rebuild: nothing changed since the record (every false positive
#     is a minutes-long needless rebuild per bake).
#   * mutant: a fingerprint that hashes names only must be caught by the
#     "patch edited" case.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$HERE/../../../.." && pwd)"
LIB="$REPO_ROOT/scripts/lib/pkg-inputs.sh"
pass=0 fail=0
_pass() { echo "  PASS  $1"; pass=$((pass+1)); }
_fail() { echo "  FAIL  $1"; fail=$((fail+1)); }

echo "=== pkg-inputs: rebuild trigger fixtures ==="
[ -f "$LIB" ] || { echo "  FAIL  PKGIN-00: live lib not found at $LIB"; exit 1; }

W="$(mktemp -d "${TMPDIR:-/tmp}/pkg-inputs.XXXXXX")"
trap 'rm -rf "$W"' EXIT

# The stub: `make` records its targets; `printvars FLUENT_BIT_CONF_OPTS` answers
# from $FB_OPTS. Defined in the shell that sources the lib, so the lib's calls hit it.
CALLS="$W/calls"
make() {
  local a
  for a in "$@"; do
    case "$a" in
      printvars) printf 'FLUENT_BIT_CONF_OPTS=%s\n' "${FB_OPTS:-}"; return 0;;
      *-dirclean) echo "${a%-dirclean}" >> "$CALLS"; return 0;;
    esac
  done
  return 0
}

load() { # load LIBFILE
  # shellcheck source=/dev/null
  . "$1"
  for f in ga_pkg_inputs_fingerprint ga_pkg_inputs_rebuild_if_changed ga_pkg_inputs_record; do
    declare -F "$f" >/dev/null || { echo "  FAIL  PKGIN-00: $f not defined by $1"; return 1; }
  done
}
load "$LIB" || exit 1
_pass "PKGIN-00: live functions found in scripts/lib/pkg-inputs.sh"

OUT="$W/out" PATCHES="$W/patches"
mkdir -p "$OUT" "$PATCHES/libglib2" "$PATCHES/xz"
echo 'patch A' > "$PATCHES/libglib2/0101-a.patch"
echo 'patch X' > "$PATCHES/xz/0101-x.patch"
export FB_OPTS='-DFLB_MINIMAL=On -DFLB_OUT_LOKI=On'

run() { : > "$CALLS"; ga_pkg_inputs_rebuild_if_changed "$OUT" "ext" "$PATCHES" >/dev/null 2>&1; echo $? > "$W/rc"; sort "$CALLS" | tr '\n' ' ' | sed 's/ $//'; }
expect() { # expect NAME "pkgs"
  local got; got="$(run)"
  if [ "$got" = "$2" ]; then _pass "$1: rebuilt [$got]"; else _fail "$1: rebuilt [$got], want [$2]"; fi
}
record() { ga_pkg_inputs_record "$OUT" "ext" "$PATCHES"; }

expect "PKGIN-01 no record in this tree (every pre-existing tree)" "fluent-bit libglib2 xz"
record
expect "PKGIN-02 nothing changed since the last good build" ""
echo 'patch B' > "$PATCHES/libglib2/0102-b.patch"
expect "PKGIN-03 a patch was added to libglib2" "libglib2"
record
echo 'patch X, edited' > "$PATCHES/xz/0101-x.patch"
expect "PKGIN-04 a patch of xz was edited (same name)" "xz"
record
mv "$PATCHES/libglib2/0102-b.patch" "$PATCHES/libglib2/0103-b.patch"
expect "PKGIN-05 a patch of libglib2 was renamed (order matters)" "libglib2"
record
FB_OPTS='-DFLB_MINIMAL=On -DFLB_OUT_LOKI=On -DFLB_IN_TAIL=On'
expect "PKGIN-06 fluent-bit configure options changed" "fluent-bit"
record
expect "PKGIN-07 recorded again, quiet" ""
# fail closed: printvars answered nothing for fluent-bit
FB_OPTS=''
: > "$CALLS"; ga_pkg_inputs_rebuild_if_changed "$OUT" "ext" "$PATCHES" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ]; then _pass "PKGIN-08 unreadable fluent-bit options: refuses (rc=$rc), does not guess"; else _fail "PKGIN-08 unreadable fluent-bit options: rc=0"; fi
FB_OPTS='-DFLB_MINIMAL=On -DFLB_OUT_LOKI=On -DFLB_IN_TAIL=On'


# --- kernel: patches from every BR2_GLOBAL_PATCH_DIR dir (the stale-kernel class) ---
# The lib resolves the dirs with the LIVE scripts/check-clean-bake.sh from OUT/.config.
for f in ga_pkg_inputs_kernel_rebuild_if_changed ga_pkg_inputs_kernel_record ga_pkg_inputs_kernel_fingerprint; do
  declare -F "$f" >/dev/null || { echo "  FAIL  PKGIN-K00: $f not defined by $LIB"; exit 1; }
done
load "$LIB" || exit 1
KOUT="$W/kout" EXT="$W/ext" BOARD="$W/ext/board-patches"
mkdir -p "$KOUT" "$EXT/patches/linux" "$BOARD/linux" "$BOARD/linux-headers/6.18.54"
echo "export BR2_EXTERNAL_T_PATH = $EXT" > "$KOUT/.br2-external.mk"
echo "BR2_GLOBAL_PATCH_DIR=\"\$(BR2_EXTERNAL_T_PATH)/patches \$(BR2_EXTERNAL_T_PATH)/board-patches\"" > "$KOUT/.config"
echo 'k0005' > "$BOARD/linux/0005-x.patch"
echo 'hash' > "$BOARD/linux/linux.hash"
echo 'hash' > "$BOARD/linux-headers/6.18.54/linux-headers.hash"
krun() { : > "$CALLS"; ga_pkg_inputs_kernel_rebuild_if_changed "$KOUT" "ext" >"$W/kout.log" 2>&1; echo $? > "$W/rc"; sort "$CALLS" | tr '\n' ' ' | sed 's/ $//'; }
kexpect() { local got; got="$(krun)"; if [ "$got" = "$2" ]; then _pass "$1: rebuilt [$got]"; else _fail "$1: rebuilt [$got], want [$2]"; fi; }
kexpect "PKGIN-K01 no record: linux AND linux-headers (it applies the kernel patches) are rebuilt" "linux linux-headers"
ga_pkg_inputs_kernel_record "$KOUT"
kexpect "PKGIN-K02 green: nothing changed since the last good build" ""
echo 'k0006' > "$BOARD/linux/0006-bq.patch"
kexpect "PKGIN-K03 RED (the incident): a board kernel patch landed after the tree was built" "linux linux-headers"
ga_pkg_inputs_kernel_record "$KOUT"
echo 'k0006 edited' > "$BOARD/linux/0006-bq.patch"
kexpect "PKGIN-K04 a kernel patch was edited (same name)" "linux linux-headers"
ga_pkg_inputs_kernel_record "$KOUT"
echo 'k' > "$EXT/patches/linux/0001-g.patch"
kexpect "PKGIN-K05 a patch in the OTHER global patch dir changed" "linux linux-headers"
ga_pkg_inputs_kernel_record "$KOUT"
echo 'h' > "$BOARD/linux-headers/6.18.54/0001-h.patch"
kexpect "PKGIN-K06 a linux-headers patch (version subdir) was added" "linux-headers"
ga_pkg_inputs_kernel_record "$KOUT"
echo 'new hash' > "$BOARD/linux/linux.hash"
kexpect "PKGIN-K07 a .hash change alone is not a patch change" ""
rm "$BOARD/linux/0005-x.patch"
kexpect "PKGIN-K08 a kernel patch was removed (the 0005 -> patches-held case of 2026-11-28)" "linux linux-headers"
ga_pkg_inputs_kernel_record "$KOUT"
rm "$KOUT/.config"
: > "$CALLS"; ga_pkg_inputs_kernel_rebuild_if_changed "$KOUT" "ext" >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$CALLS" ]; then _pass "PKGIN-K09 unreadable BR2_GLOBAL_PATCH_DIR: refuses (rc=$rc), builds nothing"; else _fail "PKGIN-K09 unreadable patch dirs: rc=$rc calls=$(cat "$CALLS")"; fi

# reachability: ga_build.sh must call the kernel check in the update, partial and kernel branches, and record after the build
GB="$REPO_ROOT/scripts/ga_build.sh"
n="$(grep -c '^  ga_pkg_inputs_kernel_rebuild_if_changed "\$OUT" "\$BR2_EXTERNAL_PATH" || exit 1$' "$GB")"
if [ "$n" -eq 3 ]; then _pass "PKGIN-K10 ga_build.sh runs the kernel check in update, partial and kernel mode"; else _fail "PKGIN-K10 ga_build.sh has $n kernel-check calls, want 3"; fi
if grep -q '^ga_pkg_inputs_kernel_record "\$OUT" || exit 1$' "$GB"; then _pass "PKGIN-K11 ga_build.sh records the kernel inputs after the build"; else _fail "PKGIN-K11 no kernel record call in ga_build.sh"; fi

# --- mutant: fingerprint by file NAMES only -----------------------------------
sed 's/\$(sha256sum < "\$_root\/\$_pkg\/\$_f" | cut -d. . -f1)/x/' "$LIB" > "$W/mutant.sh"
if cmp -s "$LIB" "$W/mutant.sh"; then
  _fail "PKGIN-M0 the mutant did not differ from the live lib (sed pattern stale) -- the test would prove nothing"
else
  load "$W/mutant.sh" || exit 1
  rm -rf "$OUT" && mkdir -p "$OUT"
  record
  echo 'patch X, edited again' > "$PATCHES/xz/0101-x.patch"
  got="$(run)"
  if [ -z "$got" ]; then _pass "PKGIN-M1 mutant (names only) misses an edited patch -- PKGIN-04 would catch it"
  else _fail "PKGIN-M1 mutant still rebuilt [$got] -- the fixtures cannot tell it from the live lib"; fi
fi

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
