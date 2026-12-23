#!/usr/bin/env bash
# =============================================================================
# selftest.sh — U-Boot is built with a pinned SOURCE_DATE_EPOCH (Odoo #1277, ADR-0047)
# =============================================================================
# The RAUC hook writes the bootloader only when spl.img differs from the disk. That
# only helps if two builds of an unchanged bootloader are byte-identical, which needs
# U-Boot's build timestamp (version banner, FIT timestamp and hash) to be pinned.
# This gate is the CHEAP, static half; the byte comparison of two real builds takes
# a toolchain and runs on the builder: scripts/check-uboot-reproducible.sh (documented
# in docs/RAUC-SLOTS.md, "The bootloader slot"). Together they are the check; this one
# alone proves only that the pin is wired and constant.
#
# Evaluates the LIVE buildroot-external/uboot-reproducible.mk with make itself and
# reads what UBOOT_MAKE_OPTS ends up as; extraction finding no pin FAILS, never skips.
#   must-pass  UBOOT_MAKE_OPTS carries SOURCE_DATE_EPOCH=<digits>, a literal constant;
#              external.mk includes the file (so both boards get it)
#   must-flag  include removed; pin removed; value taken from `date` / `git` / the
#              environment (a release-dependent value defeats the purpose); value
#              not a plain number; a pin in a variable U-Boot does not read
# -----------------------------------------------------------------------------
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
MK="$ROOT/buildroot-external/uboot-reproducible.mk"
EXT="$ROOT/buildroot-external/external.mk"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok(){ pass=$((pass+1)); echo "  ok    $*"; }
bad(){ fail=$((fail+1)); echo "  FAIL  $*"; }

[[ -f "$MK" ]] || { echo "FATAL: $MK missing - the pin is gone"; exit 1; }

# verdict <mk-file> -> prints "pin=<value>" or "nopin" or "dynamic"
verdict() {
  local f="$1" opts
  grep -qE '\$\((shell|call|eval)|`|\bgit\b|\bdate\b' <(grep -vE '^[[:space:]]*#' "$f") && { echo dynamic; return; }
  opts="$(printf 'UBOOT_MAKE_OPTS = CROSS_COMPILE=x\ninclude %s\n$(info OPTS=$(UBOOT_MAKE_OPTS))\nall:;\n' "$f" | env -u SOURCE_DATE_EPOCH make -s -f - 2>&1 | sed -n 's/^OPTS=//p')"
  if [[ "$opts" =~ (^|[[:space:]])SOURCE_DATE_EPOCH=([0-9]+)($|[[:space:]]) && ${BASH_REMATCH[2]} -ge 1000000000 ]]; then echo "pin=${BASH_REMATCH[2]}"; else echo nopin; fi
}
v="$(verdict "$MK")"
[[ "$v" == pin=* ]] && ok "live uboot-reproducible.mk: UBOOT_MAKE_OPTS carries SOURCE_DATE_EPOCH, a plain constant ($v)" || bad "live file verdict: $v"
has_include() { grep -qE '^include \$\(BR2_EXTERNAL_GA_HAOS_PATH\)/uboot-reproducible\.mk$' "$1"; }
has_include "$EXT" && ok "external.mk (the GA layer of every board) includes it" || bad "external.mk does not include uboot-reproducible.mk"
grep -qE 'BR2_EXTERNAL_PATH="\$\{HAOS_EXT\}:\$\{BR2EXT_IHOST\}:\$\{BR2EXT_NETBIRD\}"' "$ROOT/scripts/ga_build.sh" \
  && ok "ga_build.sh puts the GA layer (BR2EXT_NETBIRD) into BR2_EXTERNAL for every board" || bad "ga_build.sh external order changed - re-check that both boards read the GA layer"

echo "== must-flag (mutations of the live file)"
mut() {  # <label> <sed-script> <want: nopin|dynamic>
  sed -E "$2" "$MK" > "$T/m.mk"
  if cmp -s "$MK" "$T/m.mk"; then bad "mutation $1: pattern not found (dead mutation)"; return; fi
  local r; r="$(verdict "$T/m.mk")"
  [[ "$r" == "$3" ]] && ok "mutation $1 -> $r" || bad "mutation $1: verdict '$r', wanted $3"
}
mut pin-removed         '/^UBOOT_MAKE_OPTS \+= SOURCE_DATE_EPOCH/d' nopin
mut wrong-variable      's/^UBOOT_MAKE_OPTS \+= SOURCE_DATE_EPOCH=/UBOOT_MAKE_OPTS += KBUILD_BUILD_TIMESTAMP=/' nopin
mut value-not-number    's/^GA_UBOOT_SOURCE_DATE_EPOCH = .*/GA_UBOOT_SOURCE_DATE_EPOCH = soon/' nopin
mut value-empty         's/^GA_UBOOT_SOURCE_DATE_EPOCH = .*/GA_UBOOT_SOURCE_DATE_EPOCH =/' nopin
mut value-from-date     's/^GA_UBOOT_SOURCE_DATE_EPOCH = .*/GA_UBOOT_SOURCE_DATE_EPOCH = $(shell date +%s)/' dynamic
mut value-from-git      's/^GA_UBOOT_SOURCE_DATE_EPOCH = .*/GA_UBOOT_SOURCE_DATE_EPOCH = $(shell git log -1 --format=%ct)/' dynamic
sed '/uboot-reproducible\.mk/d' "$EXT" > "$T/ext.mk"
has_include "$T/ext.mk" && bad "mutation include-removed was NOT caught" || ok "mutation include-removed -> caught"
sed 's/^include/#include/' "$EXT" > "$T/ext2.mk"
has_include "$T/ext2.mk" && bad "mutation include-commented-out was NOT caught" || ok "mutation include-commented-out -> caught"

echo "uboot_reproducible: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
