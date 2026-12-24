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
    buildroot-ihost/local.mk buildroot-ihost/configs/ga_ihost_full_defconfig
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

[ "$bad" = 0 ] && echo "go-modfloor-live self-test: all cases passed" || { echo "go-modfloor-live self-test: FAILED"; exit 1; }
