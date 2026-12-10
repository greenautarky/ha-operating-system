#!/usr/bin/env bash
# check-pin-parity.sh - a floor or security pin on THIS tree is never LOWER than the
# same pin on the newest release/* branch.
#
# Usage: scripts/check-pin-parity.sh [REL_DIR]
#        REL_DIR: a directory holding the release tree to compare against. Default: the
#        newest refs/remotes/origin/release/* (highest by sort -V), exported with git archive.
#
# WHY
#   A security raise that lands on a release branch (docker 29.9.3 on release/1.6.2) does not
#   reach the feature line by itself; nothing noticed that feat/1.6-haos18 still built 29.8.2.
#   The pinned MIN_* constants of the floor gates cannot see it either: they move together
#   with the floor on the same branch. This gate compares the two lines directly.
#   Deliberate differences are only ever "release lower than here" (a release hold, an older
#   marker); the direction that fails is "here lower than release".
#
# PINS COMPARED (a pin missing on either side is skipped, but at least MIN_COMPARED must be
# compared, so an extraction that stops finding them FAILS instead of passing on nothing)
#   container-floor.mk GA_CONTAINER_FLOORS entries, go-floor.mk / xz-floor.mk floor values,
#   MIN_* of the floor gates, version.yaml base_images (Core, Supervisor), the DSGW Core and
#   Supervisor pins, every add-on version in addon-images.json.
#
# Exit: 0 no pin is lower here · 1 at least one pin is lower · 2 cannot check (never a pass).
set -uo pipefail
MIN_COMPARED=20   # pinned constant, not derived from the trees

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/.." && pwd)"
rel="${1:-}"
cleanup=""
if [ -z "$rel" ]; then
  ref=$(git -C "$repo" for-each-ref --format='%(refname:strip=3)' 'refs/remotes/origin/release/*' 2>/dev/null \
        | sed 's#^release/##' | sort -V | tail -n 1)
  [ -n "$ref" ] || { echo "pin-parity: ERROR: no refs/remotes/origin/release/* (fetch them first)"; exit 2; }
  rel="$(mktemp -d)"; cleanup="$rel"; trap 'rm -rf "$cleanup"' EXIT
  git -C "$repo" archive "refs/remotes/origin/release/$ref" | tar -x -C "$rel" \
    || { echo "pin-parity: ERROR: cannot export release/$ref"; exit 2; }
  echo "pin-parity: comparing against release/$ref"
fi
[ -d "$rel" ] || { echo "pin-parity: ERROR: $rel is not a directory"; exit 2; }

# shellcheck source=lib/tree-paths.sh
. "$here/lib/tree-paths.sh"
L="$GA_LAYER_DIR"
n=0 bad=0

# pins <root> : "key value" lines
pins() {
  local r="$1" f
  f="$r/$L/container-floor.mk"
  [ -f "$f" ] && sed -n -E 's/^[[:space:]]*([A-Z_]+):([a-z0-9_-]+):([0-9][0-9A-Za-z._-]*)[[:space:]]*\\?[[:space:]]*$/floor:\2 \3/p' "$f"
  f="$r/$L/go-floor.mk";  [ -f "$f" ] && sed -n -E 's/^GA_GO_VERSION_FLOOR[[:space:]]*=[[:space:]]*([0-9.]+).*/go-floor \1/p' "$f"
  f="$r/$L/xz-floor.mk";  [ -f "$f" ] && sed -n -E 's/^GA_XZ_VERSION_FLOOR[[:space:]]*=[[:space:]]*([0-9.]+).*/xz-floor \1/p' "$f"
  for f in "$r"/scripts/check-*-floor.sh; do
    [ -f "$f" ] && sed -n -E "s/^(MIN_[A-Z_]+)=([0-9][0-9.]*).*/min:$(basename "$f"):\1 \2/p" "$f"
  done
  f="$r/version.yaml"
  [ -f "$f" ] && sed -n -E 's/^[[:space:]]+(homeassistant_core|homeassistant_supervisor):[[:space:]]*"([0-9][0-9.]*)".*/base:\1 \2/p' "$f"
  f="$r/buildroot-dsgw210/external.mk"
  [ -f "$f" ] && sed -n -E 's/^GA_HASSIO_(CORE|SUPERVISOR)_PIN[[:space:]]*=[[:space:]]*([0-9][0-9.]*).*/dsgw:\1 \2/p' "$f"
  f="$r/$L/package/hassio/addon-images.json"
  [ -f "$f" ] && jq -r '.. | objects | select(has("image") and has("version")) | "addon:\(.image) \(.version)"' "$f" 2>/dev/null
}

declare -A here_pin
while read -r k v; do [ -n "$k" ] && here_pin["$k"]="$v"; done < <(pins "$repo")
while read -r k v; do
  [ -n "$k" ] || continue
  h="${here_pin[$k]:-}"
  [ -n "$h" ] || continue
  n=$((n+1))
  if [ "$h" != "$v" ] && [ "$(printf '%s\n%s\n' "$h" "$v" | sort -V | head -n 1)" = "$h" ]; then
    echo "pin-parity: FAIL: $k is $h here, but $v on the release line"
    bad=1
  fi
done < <(pins "$rel")

if [ "$n" -lt "$MIN_COMPARED" ]; then
  echo "pin-parity: ERROR: only $n pins compared (< $MIN_COMPARED); extraction broken or wrong tree"
  exit 2
fi
if [ "$bad" = 0 ]; then echo "pin-parity: OK ($n pins compared, none lower than the release line)"; exit 0; fi
exit 1
