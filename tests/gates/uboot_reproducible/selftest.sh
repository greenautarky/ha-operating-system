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
# dynamic = a value that follows the clock, git or the release: a pin that is not a literal number, git,
# call/eval anywhere, or `date` without `-d @<epoch>` (the TF-A string is computed FROM the pin, never from now)
verdict() {
  local f="$1" opts code odd
  code="$(grep -vE '^[[:space:]]*#' "$f")"
  grep -qE '^GA_UBOOT_(SOURCE_DATE|FIT)_EPOCH[[:space:]]*\??=[[:space:]]*[^0-9[:space:]]' <<<"$code" && { echo dynamic; return; }
  grep -qE '\$\((call|eval)|`|\bgit\b' <<<"$code" && { echo dynamic; return; }
  odd="$(grep -E '\bdate\b' <<<"$code" | grep -vE 'date -u -d @\$\(GA_UBOOT_SOURCE_DATE_EPOCH\)' || true)"; [[ -n "$odd" ]] && { echo dynamic; return; }
  odd="$(grep -E '\$\(shell' <<<"$code" | grep -vE '^GA_ATF_BUILD_TIMESTAMP = \$\(shell LC_ALL=C date -u -d @' || true)"; [[ -n "$odd" ]] && { echo dynamic; return; }
  opts="$(printf 'UBOOT_MAKE_OPTS = CROSS_COMPILE=x\ninclude %s\n$(info OPTS=$(UBOOT_MAKE_OPTS))\nall:;\n' "$f" | env -u SOURCE_DATE_EPOCH make -s -f - 2>&1 | sed -n 's/^OPTS=//p')"
  if [[ "$opts" =~ (^|[[:space:]])SOURCE_DATE_EPOCH=([0-9]+)($|[[:space:]]) && ${BASH_REMATCH[2]} -ge 1000000000 ]]; then echo "pin=${BASH_REMATCH[2]}"; else echo nopin; fi
}
# atf_verdict <mk-file> -> the BUILD_MESSAGE_TIMESTAMP TF-A gets, or "none"
atf_verdict() {
  printf 'ARM_TRUSTED_FIRMWARE_MAKE_OPTS = DEBUG=1\ninclude %s\n$(info ATF=$(ARM_TRUSTED_FIRMWARE_MAKE_OPTS))\nall:;\n' "$1" | env -u SOURCE_DATE_EPOCH make -s -f - 2>&1 | sed -n "s/^ATF=.*BUILD_MESSAGE_TIMESTAMP='\"\(.*\)\"'.*/\1/p" | head -n 1
}
v="$(verdict "$MK")"
[[ "$v" == pin=* ]] && ok "live uboot-reproducible.mk: UBOOT_MAKE_OPTS carries SOURCE_DATE_EPOCH, a plain constant ($v)" || bad "live file verdict: $v"
# TF-A's own build time (DSGW-210): expected string computed here, from the pin, with python (not from the make result)
pinv="${v#pin=}"
want_atf="$(python3 -I -c 'import sys,datetime as d; t=d.datetime.fromtimestamp(int(sys.argv[1]),d.timezone.utc); print("%02d:%02d:%02d, %s %2d %d"%(t.hour,t.minute,t.second,t.strftime("%b"),t.day,t.year))' "$pinv")"
got_atf="$(atf_verdict "$MK")"
[[ -n "$got_atf" && "$got_atf" == "$want_atf" ]] && ok "TF-A gets BUILD_MESSAGE_TIMESTAMP '$got_atf' = the pin as __TIME__, __DATE__ would print it" || bad "TF-A timestamp: got '$got_atf', want '$want_atf'"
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
amut() {  # <label> <sed-script>: the TF-A line must stop giving the pinned string
  sed -E "$2" "$MK" > "$T/m.mk"
  if cmp -s "$MK" "$T/m.mk"; then bad "mutation $1: dead"; return; fi
  [[ "$(atf_verdict "$T/m.mk")" == "$want_atf" && "$(verdict "$T/m.mk")" != dynamic ]] && bad "mutation $1 NOT caught" || ok "mutation $1: caught"
}
amut atf-line-removed '/^ARM_TRUSTED_FIRMWARE_MAKE_OPTS/d'
amut atf-from-the-clock "s/date -u -d @\\\$\\(GA_UBOOT_SOURCE_DATE_EPOCH\\) /date -u /"
amut atf-other-epoch 's/date -u -d @\$\(GA_UBOOT_SOURCE_DATE_EPOCH\)/date -u -d @1/'
mut pin-removed         '/^UBOOT_MAKE_OPTS \+= SOURCE_DATE_EPOCH/d' nopin
mut wrong-variable      's/^UBOOT_MAKE_OPTS \+= SOURCE_DATE_EPOCH=/UBOOT_MAKE_OPTS += KBUILD_BUILD_TIMESTAMP=/' nopin
mut value-not-number    's/^GA_UBOOT_SOURCE_DATE_EPOCH = .*/GA_UBOOT_SOURCE_DATE_EPOCH = soon/' dynamic
mut value-empty         's/^GA_UBOOT_SOURCE_DATE_EPOCH = .*/GA_UBOOT_SOURCE_DATE_EPOCH =/' nopin
mut value-from-date     's/^GA_UBOOT_SOURCE_DATE_EPOCH = .*/GA_UBOOT_SOURCE_DATE_EPOCH = $(shell date +%s)/' dynamic
mut value-from-git      's/^GA_UBOOT_SOURCE_DATE_EPOCH = .*/GA_UBOOT_SOURCE_DATE_EPOCH = $(shell git log -1 --format=%ct)/' dynamic
sed '/uboot-reproducible\.mk/d' "$EXT" > "$T/ext.mk"
has_include "$T/ext.mk" && bad "mutation include-removed was NOT caught" || ok "mutation include-removed -> caught"
sed 's/^include/#include/' "$EXT" > "$T/ext2.mk"
has_include "$T/ext2.mk" && bad "mutation include-commented-out was NOT caught" || ok "mutation include-commented-out -> caught"

echo "uboot_reproducible: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
