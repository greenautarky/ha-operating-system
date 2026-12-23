#!/bin/bash
# oci_delta_pin — the pinned static ga-oci-delta-apply decoder (WP6 container delta).
# Host-runnable, no docker and no network: it checks the PIN MACHINERY, not the build
# (the build itself is proven by building each arch twice, see the PR that added it).
# Every guard below is also run against a MUTANT of the live script and must go red there
# (rule 6/50); if a mutation does not change the script the test FAILS, it never skips.
#
#   ODP-01  the pin file parses: header, exactly amd64/aarch64/armv7, 64-hex sha256
#   ODP-02  the build script refuses an unknown architecture (exit 2)
#   ODP-03  the patch sha256 in the script equals the patch file
#   ODP-04  the build refuses a patch that differs by one byte (exit 3, host-side message,
#           before any docker call); the byte really changed; the check goes red when the
#           host sha check is deleted from a mutant
#   ODP-05  --verify: pinned file passes; wrong pin fails naming the arch; missing pin fails;
#           unknown arch exits 2; the same checks go red against a verify that always passes
#   ODP-06  pinned image digest, git source pinned by commit + tree, no tarball pin, and the
#           environment of the build read from the LIVE script: GOTOOLCHAIN=local,
#           GOFLAGS=-mod=readonly, CGO_ENABLED=0, no GOPROXY=direct, no GONOSUMDB /
#           GONOSUMCHECK / GOINSECURE / GOFLAGS=-insecure
#   ODP-07  the wrapper source: root-only refusal, usage exit 2, uses the library only
#           (no containers/storage import)
set -u
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
DIR="$ROOT/scripts/container-delta"
SCRIPT="$DIR/build-ga-oci-delta-apply.sh"
PINS="$DIR/ga-oci-delta-apply-pins.tsv"
PATCHF="$DIR/oci-delta-blockwriter.patch"
MAINGO="$DIR/ga-oci-delta-apply/main.go"
pass=0; fail=0
PASS() { echo "  PASS  $1"; pass=$((pass+1)); }
FAIL() { echo "  FAIL  $1${2:+ ($2)}"; fail=$((fail+1)); }
ok() { if eval "$2"; then PASS "$1"; else FAIL "$1" "${3:-}"; fi; }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/oci-delta-pin-XXXXXX")"; [ -d "$WORK" ] || { echo "FATAL: no work dir" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT
for t in sha256sum awk file cmp; do command -v "$t" >/dev/null || { echo "FATAL: $t missing" >&2; exit 1; }; done
[ -x "$SCRIPT" ] && [ -f "$PINS" ] && [ -f "$PATCHF" ] && [ -f "$MAINGO" ] || { echo "FATAL: script, pins, patch or wrapper missing" >&2; exit 1; }
export TMPDIR="$WORK"
SHA() { sha256sum "$1" | cut -d' ' -f1; }

# a mutant of the LIVE script in its own dir (with the patch next to it); mutate <name> <sed-expr>
mutate() {
  mkdir -p "$WORK/$1"; cp -r "$DIR"/. "$WORK/$1/"; sed -i "$2" "$WORK/$1/build-ga-oci-delta-apply.sh"
  if cmp -s "$SCRIPT" "$WORK/$1/build-ga-oci-delta-apply.sh"; then FAIL "mutant $1 did not change the script (extraction broke)"; return 1; fi
}

# ODP-01
body="$(grep -v '^#' "$PINS" | grep -v '^$')"
archs="$(printf '%s\n' "$body" | cut -f1 | sort | tr '\n' ' ')"
ok "ODP-01 pin file holds exactly amd64 aarch64 armv7" "[ '$archs' = 'aarch64 amd64 armv7 ' ]" "got: $archs"
bad="$(printf '%s\n' "$body" | awk -F'\t' 'NF != 2 || $2 !~ /^[0-9a-f]{64}$/ { print $1 }')"
ok "ODP-01 every pin is arch<TAB>64 lowercase hex" "[ -z '$bad' ]" "bad: $bad"
ok "ODP-01 the header names the upstream commit, the patch sha256 and the measuring" \
  "grep -q '15c02d0356635b40687523e20b5dadd34222cc83' '$PINS' && grep -q '$(SHA "$PATCHF")' '$PINS' && grep -q 'byte-identical' '$PINS'"

# ODP-02
"$SCRIPT" sparc "$WORK/x" >/dev/null 2>&1; rc=$?
ok "ODP-02 unknown architecture exits 2" "[ $rc -eq 2 ]" "rc=$rc"
"$SCRIPT" >/dev/null 2>&1; rc=$?
ok "ODP-02 no arguments is a usage error (non-zero)" "[ $rc -ne 0 ]" "rc=$rc"
ok "ODP-02 nothing was produced" "[ ! -e '$WORK/x' ]"

# ODP-03
script_sha="$(sed -n 's/^PATCH_SHA256="\([0-9a-f]*\)".*/\1/p' "$SCRIPT")"
ok "ODP-03 PATCH_SHA256 was extracted from the script (fail, never skip)" "[ -n '$script_sha' ]"
ok "ODP-03 PATCH_SHA256 in the script equals the patch file" "[ '$script_sha' = '$(SHA "$PATCHF")' ]"

# ODP-04: the guard as a function so the same assertions run against the live script (must
# pass) and against a mutant without the host sha check (must fail)
odp04() {  # <script-dir> -> 0 when the one-byte-different patch is refused host-side
  d="$1"; cp "$DIR/oci-delta-blockwriter.patch" "$d/oci-delta-blockwriter.patch"
  printf 'X' | dd of="$d/oci-delta-blockwriter.patch" bs=1 seek=100 count=1 conv=notrunc 2>/dev/null
  cmp -s "$DIR/oci-delta-blockwriter.patch" "$d/oci-delta-blockwriter.patch" && return 3   # the byte did not change
  mkdir -p "$d/stub"; printf '#!/bin/sh\necho STUB-DOCKER-REACHED\nexit 99\n' > "$d/stub/docker"; chmod +x "$d/stub/docker"
  out="$(PATH="$d/stub:$PATH" "$d/build-ga-oci-delta-apply.sh" amd64 "$d/o" 2>&1)"; rc=$?
  [ "$rc" -eq 3 ] && [ ! -e "$d/o" ] && echo "$out" | grep -q 'REFUSED: patch sha256' && ! echo "$out" | grep -q STUB-DOCKER
}
mkdir "$WORK/live"; cp -r "$DIR"/. "$WORK/live/"
odp04 "$WORK/live"; rc=$?
ok "ODP-04 a one-byte-different patch is refused (exit 3, host-side message, docker never reached)" "[ $rc -eq 0 ]" "rc=$rc"
ok "ODP-04 the mutated byte really changed the file" "! cmp -s '$DIR/oci-delta-blockwriter.patch' '$WORK/live/oci-delta-blockwriter.patch'"
if mutate m04 's/^\[ "\$got_patch" = "\$PATCH_SHA256" \].*$/true/'; then
  odp04 "$WORK/m04"; rc=$?
  ok "ODP-04 RED: with the host sha check deleted the check goes red" "[ $rc -ne 0 ]" "rc=$rc"
fi

# ODP-05
odp05() {  # <script> -> 0 when every verify assertion holds
  s="$1"
  good="$WORK/good"; printf 'good' > "$good"; gsha="$(SHA "$good")"
  printf '# t\naarch64\t%s\namd64\t%s\n' "$gsha" "$gsha" > "$WORK/pins-ok.tsv"
  printf '# t\naarch64\t%s\namd64\t%s\n' "$(printf 'other' | sha256sum | cut -d' ' -f1)" "$gsha" > "$WORK/pins-bad.tsv"
  GA_OCI_DELTA_PINS="$WORK/pins-ok.tsv" "$s" --verify aarch64 "$good" >/dev/null 2>&1 || return 1
  out="$(GA_OCI_DELTA_PINS="$WORK/pins-bad.tsv" "$s" --verify aarch64 "$good" 2>&1)"; rc=$?
  { [ "$rc" -eq 1 ] && echo "$out" | grep -q 'VERIFY FAILED: aarch64'; } || return 2
  out="$(GA_OCI_DELTA_PINS="$WORK/pins-ok.tsv" "$s" --verify armv7 "$good" 2>&1)"; rc=$?
  { [ "$rc" -eq 1 ] && echo "$out" | grep -q 'no pin for armv7'; } || return 3
  GA_OCI_DELTA_PINS="$WORK/pins-ok.tsv" "$s" --verify sparc "$good" >/dev/null 2>&1; [ $? -eq 2 ] || return 4
}
odp05 "$SCRIPT"; rc=$?
ok "ODP-05 verify: pass on the pin, fail naming the arch on a wrong pin, fail without pin, exit 2 on unknown arch" "[ $rc -eq 0 ]" "step $rc"
if mutate m05 's/\[ "\$got" != "\$want" \]/false/'; then
  odp05 "$WORK/m05/build-ga-oci-delta-apply.sh"; rc=$?
  ok "ODP-05 RED: against a verify that always passes the same checks go red" "[ $rc -ne 0 ]" "rc=$rc"
fi

# ODP-06 (all read from the LIVE script)
ok "ODP-06 toolchain image is pinned by digest" "grep -qE '^IMG=\"golang@sha256:[0-9a-f]{64}\"' '$SCRIPT'"
ok "ODP-06 source pinned by 40-hex commit and 40-hex tree, fetched with git, no tarball pin" \
  "grep -qE '^COMMIT=\"[0-9a-f]{40}\"' '$SCRIPT' && grep -qE '^TREE=\"[0-9a-f]{40}\"' '$SCRIPT' && grep -q 'fetch -q --depth 1' '$SCRIPT' && grep -q 'git rev-parse .HEAD^{tree}.' '$SCRIPT' && ! grep -qiE 'SRC_SHA256|codeload|tar.gz' '$SCRIPT'"
ok "ODP-06 GOTOOLCHAIN=local, GOFLAGS=-mod=readonly, CGO_ENABLED=0 are set" \
  "grep -q 'GOTOOLCHAIN=local' '$SCRIPT' && grep -q 'GOFLAGS=-mod=readonly' '$SCRIPT' && grep -q 'export CGO_ENABLED=0' '$SCRIPT'"
ok "ODP-06 reproducibility flags -trimpath -buildvcs=false -buildid=" \
  "grep -q -- '-trimpath' '$SCRIPT' && grep -q -- '-buildvcs=false' '$SCRIPT' && grep -q -- \"-ldflags '-s -w -buildid='\" '$SCRIPT'"
ok "ODP-06 no GOPROXY=direct/off, no GONOSUMDB/GONOSUMCHECK/GOINSECURE assignment, no -insecure" \
  "! grep -qE 'GOPROXY=(direct|off)' '$SCRIPT' && ! grep -qE 'GONOSUMDB=|GONOSUMCHECK=|GOINSECURE=|insecure' '$SCRIPT'"
ok "ODP-06 the sumdb bypass variables are unset before the build" "grep -q '^unset GONOSUMDB GONOSUMCHECK GOINSECURE' '$SCRIPT'"
if mutate m06 's/GOTOOLCHAIN=local/GOTOOLCHAIN=auto/'; then
  ok "ODP-06 RED: a script without GOTOOLCHAIN=local fails the same assertion" "! grep -q 'GOTOOLCHAIN=local' '$WORK/m06/build-ga-oci-delta-apply.sh'"
fi

# ODP-07 (the wrapper, from the live source)
ok "ODP-07 wrapper refuses euid != 0 (exit 1) and prints usage with exit 2" \
  "grep -q 'os.Geteuid() != 0' '$MAINGO' && grep -q 'os.Exit(1)' '$MAINGO' && grep -q 'os.Exit(2)' '$MAINGO' && grep -q '^// Exit codes: 0 applied, 1 refused or failed, 2 usage' '$MAINGO'"
ok "ODP-07 wrapper uses the oci-delta library only (no containers/storage, no unshare)" \
  "! grep -qE 'containers/storage|unshare' '$MAINGO' && grep -q 'VmHWM' '$MAINGO' && grep -q 'apply took' '$MAINGO'"
ok "ODP-07 the wrapper module replaces oci-delta by the patched tree built in the script" \
  "grep -q '^replace github.com/containers/oci-delta => ./oci-delta-src' '$DIR/ga-oci-delta-apply/go.mod' && grep -q 'mkdir oci-delta-src' '$SCRIPT'"

echo "oci_delta_pin: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
