#!/usr/bin/env bash
# Self-test for scripts/check-pin-parity.sh (the LIVE script) over copies of the LIVE pin
# files. A "release" tree is a copy of the live files; "here" is a second copy that is then
# mutated one pin at a time.
#   must-pass: two equal trees; here HIGHER than the release (release hold / older marker);
#              a release add-on pin lower than here (deliberate ga_manager hold)
#   must-fail: docker floor, a floor gate MIN_*, go floor, Core pin, Supervisor pin, DSGW Core pin,
#              an add-on version each lower here than on the release tree
#   must-fail (rc 2): a release tree with no pins (extraction found nothing)
# Plus, when refs/remotes/origin/release/* exists (CI fetches them; PIN_PARITY_REQUIRE_LIVE=1
# makes it mandatory), the live tree against the newest release branch must pass.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
gate="$repo/scripts/check-pin-parity.sh"
[ -x "$gate" ] || { echo "FAIL: $gate not executable"; exit 1; }
# shellcheck source=../../../scripts/lib/tree-paths.sh
. "$repo/scripts/lib/tree-paths.sh"
L="$GA_LAYER_DIR"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
bad=0 n=0

mktree() { # dir : copy of the live files the gate reads (+ the gate itself, which resolves its repo from its own path)
  local d="$1"
  mkdir -p "$d/scripts/lib" "$d/$L/package/hassio" "$d/buildroot-dsgw210"
  cp "$repo/scripts/check-pin-parity.sh" "$d/scripts/"; cp "$repo/scripts/lib/tree-paths.sh" "$d/scripts/lib/"
  cp "$repo"/scripts/check-*-floor.sh "$d/scripts/"
  cp "$repo/$L"/{container-floor,go-floor,xz-floor}.mk "$d/$L/"
  cp "$repo/$L/package/hassio/addon-images.json" "$d/$L/package/hassio/"
  cp "$repo/version.yaml" "$d/"; cp "$repo/buildroot-dsgw210/external.mk" "$d/buildroot-dsgw210/"
}
case_() { # label want-rc expect-substring here rel
  local out rc; n=$((n+1))
  out="$("$4/scripts/check-pin-parity.sh" "$5" 2>&1)"; rc=$?
  if [ "$rc" = "$2" ] && grep -qF -- "$3" <<<"$out"; then echo "  ok    $1 (rc=$rc)"
  else echo "  FAIL  $1 rc=$rc want $2 '$3' :: $out"; bad=1; fi
}
fresh() { rm -rf "$tmp/h" "$tmp/r"; mktree "$tmp/h"; mktree "$tmp/r"; }
# lower <file> <sed-expr> : the mutation must change the file, else the case proves nothing
mut() { local f="$1"; cp "$f" "$f.o"; sed -i -E "$2" "$f"; if cmp -s "$f" "$f.o"; then echo "  FAIL  mutation '$2' changed nothing in $f"; bad=1; fi; rm -f "$f.o"; }

fresh;                                                       case_ "must-pass/identical" 0 "none lower" "$tmp/h" "$tmp/r"
fresh; mut "$tmp/r/$L/container-floor.mk" 's/(DOCKER_ENGINE:docker-engine:)[0-9.]+/\128.0.0/'
                                                             case_ "must-pass/release-lower-docker" 0 "none lower" "$tmp/h" "$tmp/r"
fresh; mut "$tmp/r/$L/package/hassio/addon-images.json" '0,/"version": "[0-9][^"]*"/s//"version": "0.0.1"/'
                                                             case_ "must-pass/release-hold-addon-lower" 0 "none lower" "$tmp/h" "$tmp/r"
fresh; mut "$tmp/h/$L/container-floor.mk" 's/(DOCKER_ENGINE:docker-engine:)[0-9.]+/\10.0.1/'
                                                             case_ "must-fail/docker-floor-lower" 1 "floor:docker-engine" "$tmp/h" "$tmp/r"
fresh; mut "$tmp/h/scripts/check-container-floor.sh" 's/^(MIN_DOCKER_CLI=)[0-9.]+/\10.0.1/'
                                                             case_ "must-fail/min-constant-lower" 1 "MIN_DOCKER_CLI" "$tmp/h" "$tmp/r"
fresh; mut "$tmp/h/$L/go-floor.mk" 's/^(GA_GO_VERSION_FLOOR *= *)[0-9.]+/\11.0.1/'
                                                             case_ "must-fail/go-floor-lower" 1 "go-floor" "$tmp/h" "$tmp/r"
fresh; mut "$tmp/h/version.yaml" 's/(homeassistant_core: *")[0-9.]+/\12000.1.1/'
                                                             case_ "must-fail/core-lower" 1 "base:homeassistant_core" "$tmp/h" "$tmp/r"
fresh; mut "$tmp/h/version.yaml" 's/(homeassistant_supervisor: *")[0-9.]+/\12000.1.1/'
                                                             case_ "must-fail/supervisor-lower" 1 "base:homeassistant_supervisor" "$tmp/h" "$tmp/r"
fresh; mut "$tmp/h/buildroot-dsgw210/external.mk" 's/^(GA_HASSIO_CORE_PIN *= *)[0-9.]+/\12000.1.1/'
                                                             case_ "must-fail/dsgw-core-lower" 1 "dsgw:CORE" "$tmp/h" "$tmp/r"
fresh; mut "$tmp/h/$L/package/hassio/addon-images.json" '0,/"version": "[0-9][^"]*"/s//"version": "0.0.1"/'
                                                             case_ "must-fail/addon-lower" 1 "addon:" "$tmp/h" "$tmp/r"
fresh; rm -rf "$tmp/r"/{version.yaml,buildroot-dsgw210,scripts,"$L"}; mkdir -p "$tmp/r/$L"
                                                             case_ "must-fail/extraction-finds-nothing" 2 "pins compared" "$tmp/h" "$tmp/r"

# live: this tree against the newest release branch
if grep <<<"$(git -C "$repo" for-each-ref 'refs/remotes/origin/release/*')" -q .; then
  n=$((n+1)); out="$("$gate" 2>&1)"; rc=$?
  if [ "$rc" = 0 ]; then echo "  ok    live tree vs newest release branch ($(grep -o 'release/[^ ]*' <<<"$out" | head -1))"
  else echo "  FAIL  live tree vs newest release branch rc=$rc :: $out"; bad=1; fi
elif [ "${PIN_PARITY_REQUIRE_LIVE:-0}" = 1 ]; then echo "  FAIL  no release/* ref fetched (mandatory in CI)"; bad=1
else echo "  skip  live tree (no origin/release/* ref)"; fi

echo "$n cases ran"; exit "$bad"
