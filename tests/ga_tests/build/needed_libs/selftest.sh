#!/usr/bin/env bash
# needed_libs selftest - scripts/lib/needed-libs.sh and the LIVE ELF-01 block of run_build_tests.sh.
# Rootfs fixtures are built from REAL ELF files of the host this runs on (an ELF's NEEDED list is what is
# judged, the CPU arch does not matter to readelf): a binary with all its libraries (must pass), the same
# with one library removed (must flag, naming it), a stripped fixture (zero-byte stand-ins: SKIP), an empty
# rootfs (FAIL closed), no readelf (cannot check). Zero cases or a missing subject is a failure.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; ROOT="$(cd "$HERE/../../../.." && pwd)"
LIB="$ROOT/scripts/lib/needed-libs.sh"; RBT="$ROOT/tests/ga_tests/run_build_tests.sh"
[ -f "$LIB" ] && [ -f "$RBT" ] || { echo "FATAL: subject missing ($LIB / $RBT)"; exit 2; }
command -v readelf >/dev/null || { echo "FATAL: readelf required on the test host"; exit 2; }
# shellcheck source=../../../../scripts/lib/needed-libs.sh
. "$LIB"
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
pass=0; fail=0
ok()  { echo "  ok    $1"; pass=$((pass + 1)); }
bad() { echo "  FAIL  $1"; fail=$((fail + 1)); }

BIN="$(command -v ls)"; BIN="$(readlink -f "$BIN")"
mapfile -t NEEDED < <(readelf -d "$BIN" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p')
[ "${#NEEDED[@]}" -ge 1 ] || { echo "FATAL: $BIN has no NEEDED entries - pick another host binary"; exit 2; }
# the full closure ldd resolves (libraries need libraries, and the loader itself): name -> real file
mapfile -t CLOSURE < <(ldd "$BIN" | awk '$2=="=>" && $3 ~ /^\// {print $1" "$3} $1 ~ /^\// && $2 ~ /^\(/ {n=$1; sub(/.*\//,"",n); print n" "$1}')
mk() { # mk NAME -> a rootfs with the host's ls and the whole library closure it needs (real files)
  local r="$W/$1"; mkdir -p "$r/usr/bin" "$r/usr/lib"; cp "$BIN" "$r/usr/bin/ls"
  local line; for line in "${CLOSURE[@]}"; do cp "$(readlink -f "${line#* }")" "$r/usr/lib/${line%% *}"; done
  echo "$r"
}
r=$(mk good); out="$(ga_needed_libs_scan "$r")"; rc=$?
[ "$rc" = 0 ] && grep -q '^#SCAN elf=[1-9]' <<<"$out" && ! grep -q '^MISSING' <<<"$out" && ok "must-pass: a binary with all ${#NEEDED[@]} libraries present ($(tail -1 <<<"$out"))" || bad "must-pass: rc=$rc $out"
r=$(mk gone); rm "$r/usr/lib/${NEEDED[0]}"; out="$(ga_needed_libs_scan "$r")"; rc=$?
[ "$rc" = 1 ] && grep -qxF "MISSING ${NEEDED[0]} <- /usr/bin/ls" <<<"$out" && ok "must-flag: one library removed -> rc 1, 'MISSING ${NEEDED[0]} <- /usr/bin/ls' (the dev2 shape)" || bad "must-flag: rc=$rc $out"
r=$(mk link); mv "$r/usr/lib/${NEEDED[0]}" "$r/usr/lib/real-${NEEDED[0]}"; ln -s "real-${NEEDED[0]}" "$r/usr/lib/${NEEDED[0]}"; out="$(ga_needed_libs_scan "$r")"; rc=$?
[ "$rc" = 0 ] && ok "must-pass: a library present as a symlink (the soname link) counts" || bad "must-pass symlink: rc=$rc $out"
r=$(mk sub); mkdir -p "$r/usr/lib/systemd"; mv "$r/usr/lib/${NEEDED[0]}" "$r/usr/lib/systemd/"; out="$(ga_needed_libs_scan "$r")"; rc=$?
[ "$rc" = 0 ] && ok "must-pass: a library in a subdirectory (RPATH-style, e.g. libsystemd-shared) counts" || bad "must-pass subdir: rc=$rc $out"
r=$(mk dangling); rm "$r/usr/lib/${NEEDED[0]}"; ln -s "gone-${NEEDED[0]}" "$r/usr/lib/${NEEDED[0]}"; out="$(ga_needed_libs_scan "$r")"; rc=$?
[ "$rc" = 1 ] && grep -qxF "MISSING ${NEEDED[0]} <- /usr/bin/ls" <<<"$out" && ok "must-flag: a DANGLING soname link does not count as the library" || bad "dangling: rc=$rc $out"
r=$(mk abslink); mv "$r/usr/lib/${NEEDED[0]}" "$r/usr/lib/real-${NEEDED[0]}"; ln -s "/usr/lib/real-${NEEDED[0]}" "$r/usr/lib/${NEEDED[0]}"; out="$(ga_needed_libs_scan "$r")"; rc=$?
[ "$rc" = 0 ] && ok "must-pass: an ABSOLUTE soname link is resolved inside the rootfs, not on the host" || bad "abslink: rc=$rc $out"
r=$(mk corrupt); head -c 64 "$BIN" > "$r/usr/bin/broken"; chmod +x "$r/usr/bin/broken"; out="$(ga_needed_libs_scan "$r")"; rc=$?
[ "$rc" = 1 ] && grep -q '^MISSING <unreadable ELF' <<<"$out" && ok "must-flag: a truncated ELF readelf cannot read is reported, not counted as clean" || bad "corrupt: rc=$rc $out"
r=$(mk mixed); : > "$r/usr/bin/zero"; rm "$r/usr/lib/${NEEDED[0]}"; out="$(ga_needed_libs_scan "$r")"; rc=$?
[ "$rc" = 1 ] && grep -q '^#SCAN elf=[1-9][0-9]* empty=1' <<<"$out" && ok "must-flag: real ELF next to a zero-byte file is still scanned (no SKIP escape)" || bad "mixed: rc=$rc $out"
r="$W/stripped"; mkdir -p "$r/usr/bin"; : > "$r/usr/bin/ip"; out="$(ga_needed_libs_scan "$r")"; rc=$?
grep -qx '#SCAN elf=0 empty=1' <<<"$out" && ok "stripped fixture: zero-byte executable -> elf=0 empty=1 (the caller SKIPs)" || bad "stripped: $out"
r="$W/empty"; mkdir -p "$r/etc"; echo x > "$r/etc/x"; out="$(ga_needed_libs_scan "$r")"; rc=$?
grep -qx '#SCAN elf=0 empty=0' <<<"$out" && ok "empty rootfs: elf=0 empty=0 (the caller FAILs closed)" || bad "empty: $out"
out="$(ga_needed_libs_scan "$W/good" /nonexistent/readelf)"; rc=$?
[ "$rc" = 2 ] && grep -q 'cannot check' <<<"$out" && ok "no working readelf -> rc 2, cannot check" || bad "no readelf: rc=$rc $out"
out="$(ga_needed_libs_scan "$W/does-not-exist")"; rc=$?
[ "$rc" = 2 ] && ok "no rootfs -> rc 2" || bad "no rootfs: rc=$rc"

# --- the LIVE ELF-01 block of run_build_tests.sh (extracted, never copied by hand) ----------------
blk="$(awk '/^echo "--- Shared libraries: every NEEDED library exists in the rootfs ---"/{f=1} f&&/^echo "--- Go toolchain consistency ---"/{exit} f{print}' "$RBT")"
if [ -z "$blk" ] || ! grep -q 'ga_needed_libs_scan' <<<"$blk"; then bad "ELF-01 block not found in run_build_tests.sh or it does not call ga_needed_libs_scan (extraction found nothing)"
else
  live() { # live OUTDIR -> verdict lines
    ( _pass() { echo "PASS $1"; }; _fail() { echo "FAIL $1"; }; _skip() { echo "SKIP $1 ($2)"; }
      # shellcheck disable=SC2034,SC2030,SC2031  # read by the evaluated block
      export OUT="$1" TARGET="$1/target" SRC="$ROOT"; eval "$blk" ) 2>&1 | grep -E '^(PASS|FAIL|SKIP)'
  }
  mkdir -p "$W/o1"; cp -a "$W/good" "$W/o1/target"; v="$(live "$W/o1")"
  [[ "$v" == PASS\ ELF-01:* ]] && ok "live ELF-01: complete rootfs -> PASS" || bad "live ELF-01 good: $v"
  mkdir -p "$W/o2"; cp -a "$W/gone" "$W/o2/target"; v="$(live "$W/o2")"
  [[ "$v" == FAIL\ ELF-01:*"${NEEDED[0]}"* ]] && ok "live ELF-01: a missing library -> FAIL naming it" || bad "live ELF-01 gone: $v"
  mkdir -p "$W/o3"; cp -a "$W/stripped" "$W/o3/target"; v="$(live "$W/o3")"
  [[ "$v" == SKIP\ ELF-01:*stripped\ fixture* ]] && ok "live ELF-01: stripped fixture -> SKIP with the reason" || bad "live ELF-01 stripped: $v"
  mkdir -p "$W/o5"; cp -a "$W/mixed" "$W/o5/target"; v="$(live "$W/o5")"
  [[ "$v" == FAIL\ ELF-01:* ]] && ok "live ELF-01: ELF + zero-byte file + a missing library -> FAIL, not SKIP" || bad "live ELF-01 mixed: $v"
  mkdir -p "$W/badbin" "$W/o6/host/bin"; cp -a "$W/good" "$W/o6/target"
  printf '#!/bin/sh\nexit 1\n' > "$W/badbin/readelf"; cp "$W/badbin/readelf" "$W/o6/host/bin/aarch64-linux-readelf"; chmod +x "$W/badbin/readelf" "$W/o6/host/bin/aarch64-linux-readelf"
  v="$(PATH="$W/badbin:$PATH" live "$W/o6")"
  [[ "$v" == FAIL\ ELF-01:*cannot\ check* ]] && ok "live ELF-01: no working readelf (cross and host) -> FAIL, never PASS" || bad "live ELF-01 no readelf: $v"
  mkdir -p "$W/o4"; cp -a "$W/empty" "$W/o4/target"; v="$(live "$W/o4")"
  [[ "$v" == FAIL\ ELF-01:*zero\ ELF* ]] && ok "live ELF-01: no ELF at all -> FAIL closed" || bad "live ELF-01 empty: $v"
fi
echo "needed_libs selftest: $pass passed, $fail failed"
[ $((pass + fail)) -ge 12 ] || { echo "FAIL: only $((pass + fail)) cases"; exit 1; }
[ "$fail" -eq 0 ]
