#!/usr/bin/env bash
# Self-test for the cheap half of scripts/check-go-modfloor-live.sh (the LIVE script) and
# for the path filter of .github/workflows/go-modfloor-live.yml (the LIVE workflow).
# The expensive half (buildroot downloads seven packages and runs the hook) runs in that
# workflow; its red proof is in the PR that added it (an x/crypto pin removed -> the job
# fails naming golang.org/x/crypto).
#   ML-1 the live go-modfloor.mk: seven hooked packages, the seven named ones
#   ML-2 one hook line removed           -> rc 1, "only 6 package(s)"
#   ML-3 a hook naming another package's hook (X += Y_GA_MODBUMP) is not counted -> rc 1
#   ML-4 a commented-out hook is not counted -> rc 1
#   ML-5 the live workflow's path filter matches every input: the floors, the hook, the
#        script, the submodule, and every .mk/.hash/patch file in this repo of every
#        hooked package (read from go-modfloor.mk, not listed here)
#   ML-6 the same check over a filter without telegraf's package dir -> red, names it
#   ML-7 the workflow runs the live script and is pull_request-only with a filter
#   MG-* the script's guards through the LIVE script with a stand-in for buildroot's make
#        (fake-make): one good run, one red case per guard, the count guard via a mutant,
#        and the NO_HASH_OK exemptions pinned
#   ML-8 the filter fires on a haos submodule bump (exact gitlink path), container-floor.mk,
#        runc-floor.mk and runc-floor/: dropping or widening each entry is red and named
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
gate="$repo/scripts/check-go-modfloor-live.sh"
floors="$repo/buildroot-external/go-modfloor.mk"
wf="$repo/.github/workflows/go-modfloor-live.yml"
[ -x "$gate" ] && [ -f "$floors" ] && [ -f "$wf" ] || { echo "FAIL: gate, floors or workflow missing"; exit 1; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
bad=0
ok()  { echo "  ok    $1"; }
nok() { echo "  FAIL  $1"; bad=1; }

echo "=== go-modfloor-live: hooked packages + workflow path filter ==="
out="$("$gate" --list-only 2>&1)"; rc=$?
want="containerd docker-cli docker-engine netbird os-agent runc telegraf"
got="$(awk '{print $2}' <<<"$out" | sort | tr '\n' ' ' | sed 's/ $//')"
[ "$rc" = 0 ] && [ "$got" = "$want" ] && ok "ML-1 live floors: the seven hooked packages ($got)" || nok "ML-1 rc=$rc got '$got' :: $out"

mut() { # label sed-expr want-substring
  sed -E "$2" "$floors" > "$tmp/f.mk"
  local o r; o="$("$gate" --list-only --floors "$tmp/f.mk" 2>&1)"; r=$?
  [ "$r" = 1 ] && grep -qF -- "$3" <<<"$o" && ok "$1 (rc=$r)" || nok "$1 rc=$r :: $o"
}
mut "ML-2 os-agent hook removed -> fewer than seven, fails" '/^OS_AGENT_POST_PATCH_HOOKS/d' "only 6 package(s)"
mut "ML-3 a hook naming another package's hook is not counted" 's/^(OS_AGENT_POST_PATCH_HOOKS[[:space:]]*\+=[[:space:]]*)OS_AGENT_GA_MODBUMP/\1TELEGRAF_GA_MODBUMP/' "only 6 package(s)"
mut "ML-4 a commented-out hook is not counted" 's/^(OS_AGENT_POST_PATCH_HOOKS)/# \1/' "only 6 package(s)"

# filter_paths WORKFLOW -> the pull_request path globs, one per line
filter_paths() { sed -n '/^  pull_request:/,/^  [a-z_]*:$/{ s/^      - //p }' "$1"; }
# covered FILE GLOBS... -> 0 if a GitHub path glob matches FILE (** = anything, * = no slash)
covered() {
  local f="$1" g; shift
  for g in "$@"; do
    # shellcheck disable=SC2053  # $g is a glob on purpose
    case "$g" in
      */\*\*) [[ "$f" == "${g%/\*\*}/"* ]] && return 0 ;;
      *\**)   [[ "$f" == $g && "${f#"${g%%\**}"}" != */* ]] && return 0 ;;
      *)      [[ "$f" == "$g" ]] && return 0 ;;
    esac
  done
  return 1
}
# inputs: fixed ones + every repo file of every hooked package
inputs() {
  printf '%s\n' .github/workflows/go-modfloor-live.yml scripts/check-go-modfloor-live.sh scripts/go-modbump.sh \
    scripts/lib/go-toolchain.sh scripts/lib/tree-paths.sh buildroot-external/go-modfloor.mk \
    buildroot-external/go-modfloor.sum buildroot-external/go-modfloor-netbird.mk buildroot-external/go-floor.mk \
    buildroot-external/container-floor.mk buildroot-external/runc-floor.mk haos \
    buildroot-ihost/local.mk buildroot-ihost/configs/ga_ihost_full_defconfig \
    buildroot-external/external.mk buildroot-ihost/external.mk
  git -C "$repo" ls-files buildroot-external/patches-haos patches/haos
  local pkg
  for pkg in $(awk '{print $2}' <<<"$out"); do
    git -C "$repo" ls-files "buildroot-external/package/$pkg" "buildroot-external/patches/$pkg" \
      "buildroot-external/$pkg-floor" "buildroot-external/$pkg-floor.mk" "buildroot-ihost/patches-haos/$pkg"
  done
}
check_filter() { # workflow -> prints uncovered inputs
  local f; mapfile -t G < <(filter_paths "$1")
  (( ${#G[@]} > 5 )) || { echo "<could not read the path filter>"; return; }
  while IFS= read -r f; do covered "$f" "${G[@]}" || echo "$f"; done < <(inputs)
}
n_in="$(inputs | wc -l)"
miss="$(check_filter "$wf")"
[ -z "$miss" ] && [ "$n_in" -ge 20 ] && ok "ML-5 the live filter matches all $n_in inputs" || nok "ML-5 ($n_in inputs) not matched: $miss"
sed '/buildroot-external\/package\/telegraf\/\*\*/d' "$wf" > "$tmp/wf.yml"
miss="$(check_filter "$tmp/wf.yml")"
grep -q '^buildroot-external/package/telegraf/telegraf.hash$' <<<"$miss" && ok "ML-6 a filter without telegraf's dir is red and names telegraf.hash" || nok "ML-6 not red: '$miss'"

# ML-8: each floor input on its own - drop its filter line, the check must name what it then misses.
#  `haos` must be the exact path: a submodule bump changes the gitlink `haos`, which `haos/**` does not match.
filt_case() { # label sed-expr expected-uncovered-path
  sed -E "$2" "$wf" > "$tmp/wf.yml"
  local m; m="$(check_filter "$tmp/wf.yml")"
  grep -qx -- "$3" <<<"$m" && ok "$1" || nok "$1: '$3' not reported (got '$m')"
}
filt_case "ML-8a no 'haos' entry -> a submodule bump would not run it" '/^      - haos$/d' haos
filt_case "ML-8b 'haos/**' instead of 'haos' -> the gitlink is not matched" 's#^      - haos$#      - haos/**#' haos
filt_case "ML-8c no container-floor.mk entry" '\#^      - buildroot-external/container-floor\.mk$#d' buildroot-external/container-floor.mk
filt_case "ML-8d no runc-floor.mk entry" '\#^      - buildroot-external/runc-floor\.mk$#d' buildroot-external/runc-floor.mk
filt_case "ML-8e no runc-floor/** entry (runc patches + hash)" '\#^      - buildroot-external/runc-floor/\*\*$#d' buildroot-external/runc-floor/runc.hash

if grep -q 'scripts/check-go-modfloor-live.sh "\$RUNNER_TEMP/modfloor"' "$wf" && ! grep -qE '^  push:' "$wf" \
   && [ "$(filter_paths "$wf" | wc -l)" -gt 5 ]; then ok "ML-7 the workflow runs the live script, pull_request with a path filter, no push trigger"
else nok "ML-7 workflow wiring changed"; fi

# ── MG: the script's own guards, through the LIVE script with buildroot replaced ─────────
# tests/gates/go_modfloor_live/fake-make stands in for buildroot's make; everything else is
# the live script and the live floor files, copied into a scratch tree (the script finds
# its tree from its own path). One good run must pass; each broken input must fail with
# THAT guard's message.
R="$tmp/repo"; mkdir -p "$R/scripts/lib" "$R/buildroot-external" "$R/haos/buildroot/package/go" "$tmp/bin"
cp "$gate" "$R/scripts/"; cp "$repo/scripts/lib/tree-paths.sh" "$repo/scripts/lib/go-toolchain.sh" "$R/scripts/lib/"
cp "$floors" "$repo/buildroot-external/go-modfloor-netbird.mk" "$repo/buildroot-external/go-floor.mk" "$R/buildroot-external/"
touch "$R/haos/buildroot/Makefile"; echo "GO_VERSION = 1.27.3" > "$R/haos/buildroot/package/go/go.mk"
cp "$here/fake-make" "$tmp/bin/make"; chmod +x "$tmp/bin/make"
# The Go version a good run must report: derived from THIS fixture tree (its go.mk and the
# live go-floor.mk) with the live resolver, so a floor bump never breaks the fixture.
# shellcheck source=../../../scripts/lib/go-toolchain.sh
GOOD="$(. "$repo/scripts/lib/go-toolchain.sh"; ga_go_expected_version "$R/haos/buildroot" "$R/buildroot-external")" \
  || { echo "FAIL: cannot resolve the fixture tree's Go version"; exit 1; }
BADGO="go${GOOD}0"   # a different version string (the compare is on the whole string)
export FAKE_GOVER="go$GOOD"
mg_n=0
mg() { # label want(pass|fail) message-substring [script] [VAR=value ...]
  local label="$1" want="$2" msg="$3" script="$4" o r; shift 4; mg_n=$((mg_n+1))
  o="$(env "$@" PATH="$tmp/bin:$PATH" bash "$script" "$tmp/out.$mg_n" 2>&1)"; r=$?
  if { [ "$want" = pass ] && [ "$r" = 0 ]; } || { [ "$want" = fail ] && [ "$r" != 0 ]; }; then
    if grep -qF -- "$msg" <<<"$o"; then ok "$label (rc=$r)"; else nok "$label: rc=$r but '$msg' not in :: $(tail -n 4 <<<"$o")"; fi
  else nok "$label: rc=$r, want $want :: $(tail -n 4 <<<"$o")"; fi
}
S="$R/scripts/check-go-modfloor-live.sh"
mg "MG-0  a good run passes, 7 inspected" pass "OK, 7 package(s) inspected" "$S"
mg "MG-1  no hash-check OK line -> red" fail "docker-cli 1.0: tarball not checked against a .hash file" "$S" FAKE_NOHASH=docker-cli
mg "MG-1b another file's OK line does not count" fail "docker-cli 1.0: tarball not checked" "$S" FAKE_NOHASH=docker-cli FAKE_OTHERHASH=docker-cli
mg "MG-1c netbird without a hash line passes (written exemption)" pass "netbird: no hash file, accepted" "$S" FAKE_NOHASH=netbird
mg "MG-2  host-go of another version -> red" fail "host-go is '$BADGO', the image builds with go$GOOD" "$S" FAKE_GOVER="$BADGO"
mg "MG-2b host-go never installed -> red" fail "host-go was never installed" "$S" FAKE_NOGO=1
mg "MG-3  no patched build dir -> red" fail "runc 1.0: no patched build dir runc-1.0" "$S" FAKE_NOSTAMP=runc
mg "MG-4  the hook did not run -> red" fail "telegraf 1.0: the hook did not run" "$S" FAKE_NOHOOK=telegraf
mg "MG-4b the hook skipped every module -> red" fail "containerd 1.0: the hook found none of the floored modules" "$S" FAKE_ALLSKIP=containerd
mg "MG-4c NetBird without its extra floor file -> red" fail "netbird 1.0: the hook did not read the package's extra floor file" "$S" FAKE_NOEXTRA=netbird
mg "MG-5  make <pkg>-patch fails -> red" fail "make os-agent-patch failed (rc 2)" "$S" FAKE_FAIL=os-agent
mg "MG-6  a version that cannot be read -> red" fail "runc: cannot read RUNC_VERSION" "$S" FAKE_NOVERSION=RUNC
mg "MG-7  a hooked package not enabled -> red" fail "os-agent: hooked in go-modfloor.mk but BR2_PACKAGE_OS_AGENT is not enabled" "$S" FAKE_DISABLE=OS_AGENT
# MG-8 the final count guard on its own: a mutant whose "not enabled" branch forgets to count
# the failure; only "inspected N, at least 7" may stop it.
sed 's/^    failed=\$((failed+1)); ROWS+=("\$pkg | - | not enabled"); continue$/    ROWS+=("$pkg | - | not enabled"); continue/' "$S" > "$R/scripts/mutant-count.sh"
if cmp -s "$S" "$R/scripts/mutant-count.sh"; then nok "MG-8  mutant not made (the not-enabled branch changed shape)"
else mg "MG-8  fewer than 7 inspected, nothing else red -> the count guard fires" fail "inspected 6 package(s), at least 7 expected" "$R/scripts/mutant-count.sh" FAKE_DISABLE=OS_AGENT; fi
# MG-9 the NO_HASH_OK exemptions are pinned here: exactly netbird. A new key needs this line changed.
nohash_keys() { sed -n '/^declare -A NO_HASH_OK=(/,/^)/{ s/^  \[\([^]]*\)\]=.*/\1/p }' "$1" | sort | tr '\n' ' ' | sed 's/ $//'; }
k="$(nohash_keys "$gate")"
[ "$k" = netbird ] && ok "MG-9  NO_HASH_OK keys pinned: '$k'" || nok "MG-9  NO_HASH_OK keys are '$k', pinned: netbird"
sed 's/^declare -A NO_HASH_OK=($/&\n  [os-agent]="no reason"/' "$gate" > "$tmp/nohash-mutant.sh"
k="$(nohash_keys "$tmp/nohash-mutant.sh")"
[ "$k" = "netbird os-agent" ] && ok "MG-9b an extra exemption is seen by the pin ('$k' != netbird)" || nok "MG-9b pin did not see the extra key: '$k'"

[ "$bad" = 0 ] && echo "go-modfloor-live self-test: all cases passed" || { echo "go-modfloor-live self-test: FAILED"; exit 1; }
