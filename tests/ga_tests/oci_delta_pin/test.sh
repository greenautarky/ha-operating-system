#!/bin/bash
# oci_delta_pin — the pinned static oci-delta build (WP6 container delta).
# Host-runnable, no docker and no network: it checks the PIN MACHINERY, not the build
# (the build itself is proven by building each arch twice, see the PR that added it).
#
#   ODP-01  the pin file parses: header, exactly amd64/aarch64/armv7, 64-hex sha256, unique
#   ODP-02  the build script refuses an unknown architecture (exit 2) and a missing arch
#   ODP-03  the patch sha256 in the script equals the patch file in the repo
#   ODP-04  the build refuses either patch if it differs by one byte (exit 3, before any docker call)
#   ODP-05  --verify: a file with the pinned sha256 passes; a wrong one fails (exit 1) and
#           names the arch; a missing pin fails; an unknown arch exits 2
#   ODP-06  the pinned toolchain image is a digest, the source is pinned by commit + sha256
#   ODP-R1  red proof: the verify mutated to always pass is caught by ODP-05 (the live script
#           is mutated in a COPY; extraction failing is a FAIL, never a skip)
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
DIR="$ROOT/scripts/container-delta"
SCRIPT="$DIR/build-oci-delta.sh"
PINS="$DIR/oci-delta-pins.tsv"
PATCHF="$DIR/oci-delta-blockwriter.patch"
PATCH2F="$DIR/oci-delta-no-reexec.patch"
pass=0; fail=0
PASS() { echo "  PASS  $1"; pass=$((pass+1)); }
FAIL() { echo "  FAIL  $1${2:+ ($2)}"; fail=$((fail+1)); }
ok() { if eval "$2"; then PASS "$1"; else FAIL "$1" "${3:-}"; fi; }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/oci-delta-pin-XXXXXX")"; [ -d "$WORK" ] || { echo "FATAL: no work dir" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT
for t in sha256sum awk file; do command -v "$t" >/dev/null || { echo "FATAL: $t missing" >&2; exit 1; }; done
[ -x "$SCRIPT" ] && [ -f "$PINS" ] && [ -f "$PATCHF" ] && [ -f "$PATCH2F" ] || { echo "FATAL: script, pins or patch missing" >&2; exit 1; }
export TMPDIR="$WORK"

# ODP-01
body="$(grep -v '^#' "$PINS" | grep -v '^$')"
archs="$(printf '%s\n' "$body" | cut -f1 | sort | tr '\n' ' ')"
ok "ODP-01 pin file holds exactly amd64 aarch64 armv7" "[ '$archs' = 'aarch64 amd64 armv7 ' ]" "got: $archs"
bad="$(printf '%s\n' "$body" | awk -F'\t' 'NF != 2 || $2 !~ /^[0-9a-f]{64}$/ { print $1 }')"
ok "ODP-01 every pin is arch<TAB>64 lowercase hex" "[ -z '$bad' ]" "bad: $bad"
ok "ODP-01 the header names the upstream commit, the patch and the measuring" \
  "grep -q '15c02d0356635b40687523e20b5dadd34222cc83' '$PINS' && grep -q '$(sha256sum "$PATCHF" | cut -d' ' -f1)' '$PINS' && grep -q '$(sha256sum "$PATCH2F" | cut -d' ' -f1)' '$PINS' && grep -q 'byte-identical' '$PINS'"

# ODP-02
"$SCRIPT" sparc "$WORK/x" >/dev/null 2>&1; rc=$?
ok "ODP-02 unknown architecture exits 2" "[ $rc -eq 2 ]" "rc=$rc"
"$SCRIPT" >/dev/null 2>&1; rc=$?
ok "ODP-02 no arguments is a usage error (non-zero)" "[ $rc -ne 0 ]" "rc=$rc"
[ ! -e "$WORK/x" ] && PASS "ODP-02 nothing was produced" || FAIL "ODP-02 nothing was produced"

# ODP-03
script_sha="$(sed -n 's/^PATCH_SHA256="\([0-9a-f]*\)".*/\1/p' "$SCRIPT")"
ok "ODP-03 PATCH_SHA256 was extracted from the script (fail, never skip)" "[ -n '$script_sha' ]"
ok "ODP-03 PATCH_SHA256 in the script equals the patch file" "[ '$script_sha' = '$(sha256sum "$PATCHF" | cut -d' ' -f1)' ]"
script_sha2="$(sed -n 's/^PATCH2_SHA256="\([0-9a-f]*\)".*/\1/p' "$SCRIPT")"
ok "ODP-03 PATCH2_SHA256 was extracted from the script (fail, never skip)" "[ -n '$script_sha2' ]"
ok "ODP-03 PATCH2_SHA256 in the script equals the second patch file" "[ '$script_sha2' = '$(sha256sum "$PATCH2F" | cut -d' ' -f1)' ]"

# ODP-04: copy the dir, change ONE byte of the patch, the build must refuse before docker
mkdir "$WORK/mut"; cp "$DIR"/* "$WORK/mut/"
printf 'X' | dd of="$WORK/mut/oci-delta-blockwriter.patch" bs=1 seek=100 count=1 conv=notrunc 2>/dev/null
out="$("$WORK/mut/build-oci-delta.sh" amd64 "$WORK/o" 2>&1)"; rc=$?
ok "ODP-04 a one-byte-different patch is refused (exit 3)" "[ $rc -eq 3 ] && [ ! -e '$WORK/o' ]" "rc=$rc"
ok "ODP-04 the refusal names the patch sha256" "echo '$out' | grep -q 'REFUSED: patch sha256'" "$out"

cp "$DIR"/* "$WORK/mut/"
printf 'X' | dd of="$WORK/mut/oci-delta-no-reexec.patch" bs=1 seek=100 count=1 conv=notrunc 2>/dev/null
"$WORK/mut/build-oci-delta.sh" armv7 "$WORK/o" >/dev/null 2>&1; rc=$?
ok "ODP-04 a one-byte-different second patch is refused (exit 3)" "[ $rc -eq 3 ] && [ ! -e '$WORK/o' ]" "rc=$rc"

# ODP-05
good="$WORK/good"; printf 'good' > "$good"; gsha="$(sha256sum "$good" | cut -d' ' -f1)"
printf '# t\naarch64\t%s\namd64\t%s\n' "$gsha" "$gsha" > "$WORK/pins-ok.tsv"
printf '# t\naarch64\t%s\namd64\t%s\n' "$(printf 'other' | sha256sum | cut -d' ' -f1)" "$gsha" > "$WORK/pins-bad.tsv"
GA_OCI_DELTA_PINS="$WORK/pins-ok.tsv" "$SCRIPT" --verify aarch64 "$good" >/dev/null 2>&1; rc=$?
ok "ODP-05 verify passes on the pinned sha256" "[ $rc -eq 0 ]" "rc=$rc"
out="$(GA_OCI_DELTA_PINS="$WORK/pins-bad.tsv" "$SCRIPT" --verify aarch64 "$good" 2>&1)"; rc=$?
ok "ODP-05 verify fails on a wrong pin and names the arch" "[ $rc -eq 1 ] && echo '$out' | grep -q 'VERIFY FAILED: aarch64'" "rc=$rc $out"
out="$(GA_OCI_DELTA_PINS="$WORK/pins-ok.tsv" "$SCRIPT" --verify armv7 "$good" 2>&1)"; rc=$?
ok "ODP-05 verify fails when the arch has no pin" "[ $rc -eq 1 ] && echo '$out' | grep -q 'no pin for armv7'" "rc=$rc"
GA_OCI_DELTA_PINS="$WORK/pins-ok.tsv" "$SCRIPT" --verify sparc "$good" >/dev/null 2>&1; rc=$?
ok "ODP-05 verify with an unknown arch exits 2" "[ $rc -eq 2 ]" "rc=$rc"

# ODP-06
ok "ODP-06 toolchain image is pinned by digest" "grep -qE '^IMG=\"golang@sha256:[0-9a-f]{64}\"' '$SCRIPT'"
ok "ODP-06 source pinned by 40-hex commit and a tarball sha256" "grep -qE '^COMMIT=\"[0-9a-f]{40}\"' '$SCRIPT' && grep -qE '^SRC_SHA256=\"[0-9a-f]{64}\"' '$SCRIPT'"
ok "ODP-06 reproducibility flags and no sumdb bypass" \
  "grep -q 'CGO_ENABLED=0' '$SCRIPT' && grep -q -- '-trimpath' '$SCRIPT' && grep -q -- '-buildvcs=false' '$SCRIPT' && grep -q -- \"-ldflags '-s -w -buildid='\" '$SCRIPT' && grep -q 'GOFLAGS=-mod=readonly' '$SCRIPT' && ! grep -qE '^export .*GONOSUMDB|GOFLAGS=.*-insecure' '$SCRIPT'"

# ODP-R1: a verify that always passes must turn ODP-05 red
sed 's/\[ "\$got" != "\$want" \]/false/' "$SCRIPT" > "$WORK/mut/build-oci-delta.sh"; chmod +x "$WORK/mut/build-oci-delta.sh"
cp "$DIR"/*.patch "$WORK/mut/"
if cmp -s "$SCRIPT" "$WORK/mut/build-oci-delta.sh"; then FAIL "ODP-R1 mutation did not change the script (extraction broke)"
else
  GA_OCI_DELTA_PINS="$WORK/pins-bad.tsv" "$WORK/mut/build-oci-delta.sh" --verify aarch64 "$good" >/dev/null 2>&1; rc=$?
  ok "ODP-R1 mutated verify accepts a wrong pin (so ODP-05 would go red)" "[ $rc -eq 0 ]" "rc=$rc"
fi

echo "oci_delta_pin: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
