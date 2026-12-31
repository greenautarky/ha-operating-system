#!/usr/bin/env bash
# Pre-build check: verify all required container images exist in their registries.
# Run this BEFORE starting the multi-hour OS build to catch missing images early.
#
# Usage: [GA_BOARD=ihost|dsgw210] ./scripts/check-images.sh [channel file URL or local path]
#
# Checks:
#   1. All images from stable.json (supervisor, core, cli, dns, audio, multicast, observer)
#   2. All addon images from addon-images.json
#
# Requires: skopeo (for anonymous registry checks) or curl + gh auth token

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Honour an inherited REPO_ROOT, same as tests/ga_tests/run_build_tests.sh does.
# Without it this gate could only ever be run against its own checkout, so its
# verdicts were unprovable: tests/gates/lockstep_prerelease drives it over scratch
# pin files to show that OK, FAIL and PRERELEASE stay apart. Derived from the
# script location when unset, which is every real invocation.
REPO_ROOT="${REPO_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"

# THE BOARD this check is for (GA_BOARD, exported by ga_build.sh; the iHost when unset). It decides
# three things that used to be the iHost's, whatever the board (Odoo #1617: the ga_default_addon-aarch64
# image that was missing in a DSGW-210 bake was invisible here, 50 builder minutes lost):
#   the add-on pin file   scripts/lib/tree-paths.sh GA_ADDON_PINS_<board>
#   the CPU arch          BR2_PACKAGE_HASSIO_ARCH   of the board's defconfig
#   the HA machine        BR2_PACKAGE_HASSIO_MACHINE of the board's defconfig
# CHECK_ARCH / CHECK_MACHINE still override (the ga-ops pre-check passes them). A board whose defconfig
# cannot be read is an ERROR - only the iHost keeps its old defaults, and says so.
BOARD="${GA_BOARD:-ihost}"
# shellcheck source=lib/tree-paths.sh
. "$SCRIPT_DIR/lib/tree-paths.sh"
_pins_rel="$(ga_board_var ADDON_PINS "$BOARD")" || { echo "ERROR: unknown board '$BOARD' (known: $GA_BOARDS)" >&2; exit 1; }
_defconfig="${REPO_ROOT}/$(ga_board_var DEFCONFIG "$BOARD")"
# `|| true`: under pipefail an unreadable defconfig (a scratch REPO_ROOT) must reach the explicit handling below
_dc_var() { sed -n "s/^$1=\"\(.*\)\"\$/\1/p" "$_defconfig" 2>/dev/null | head -n 1 || true; }
ADDON_IMAGES_JSON="${REPO_ROOT}/${_pins_rel}"

# Architecture and machine to check
ARCH="${CHECK_ARCH:-$(_dc_var BR2_PACKAGE_HASSIO_ARCH)}"
MACHINE="${CHECK_MACHINE:-$(_dc_var BR2_PACKAGE_HASSIO_MACHINE)}"
if [ -z "$ARCH" ] || [ -z "$MACHINE" ]; then
    if [ "$BOARD" = ihost ]; then
        ARCH="${ARCH:-armv7}"; MACHINE="${MACHINE:-tinker}"
        echo "NOTE: no BR2_PACKAGE_HASSIO_ARCH/MACHINE readable at ${_defconfig} - using the iHost defaults (${ARCH}/${MACHINE})" >&2
    else
        echo "ERROR: board ${BOARD}: BR2_PACKAGE_HASSIO_ARCH/MACHINE not readable from ${_defconfig} - refusing to assume an arch" >&2
        exit 1
    fi
fi
# skopeo platform flags for that arch (the multi-arch fallback of check_image)
case "$ARCH" in
    armv7)   SKOPEO_PLATFORM="--override-arch arm --override-variant v7" ;;
    aarch64) SKOPEO_PLATFORM="--override-arch arm64" ;;
    amd64)   SKOPEO_PLATFORM="--override-arch amd64" ;;
    *)       SKOPEO_PLATFORM="--override-arch ${ARCH}" ;;
esac

# The version channel file of THIS board's line (the same source the bake reads: HASSIO_VERSION_URL of
# hassio.mk + the channel the defconfig selects). An explicit $1 wins. Not derivable: the iHost keeps
# the legacy URL (loudly), any other board is an ERROR.
LEGACY_STABLE_URL="https://raw.githubusercontent.com/greenautarky/haos-version/main/stable.json"
if [ -n "${1:-}" ]; then
    STABLE_JSON_URL="$1"
else
    _vbase="$("${SCRIPT_DIR}/apply-haos-patches.sh" --cat buildroot-external/package/hassio/hassio.mk 2>/dev/null \
              | sed -n 's/^HASSIO_VERSION_URL[[:space:]]*?\?=[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)"
    if grep -q '^BR2_PACKAGE_HASSIO_CHANNEL_BETA=y' "$_defconfig" 2>/dev/null; then _chan=beta
    elif grep -q '^BR2_PACKAGE_HASSIO_CHANNEL_DEV=y' "$_defconfig" 2>/dev/null; then _chan=dev
    else _chan=stable; fi
    # + the board's channel directory (Odoo #2176 B1b; one rule, board-channel-dir.sh)
    _chdir=""
    if [ -n "$_vbase" ] && [ "$BOARD" != ihost ] && [ ! -f "${SCRIPT_DIR}/../buildroot-external/package/hassio/board-channel-dir.sh" ]; then
        echo "ERROR: board ${BOARD}: board-channel-dir.sh missing - cannot tell which channel file the bake reads" >&2; exit 1
    fi
    if [ -n "$_vbase" ] && [ -f "${SCRIPT_DIR}/../buildroot-external/package/hassio/board-channel-dir.sh" ]; then
        if ! _chdir="$(sh "${SCRIPT_DIR}/../buildroot-external/package/hassio/board-channel-dir.sh" "$BOARD" "$_chan")"; then
            echo "ERROR: board ${BOARD}: board-channel-dir.sh refuses channel ${_chan}" >&2; exit 1
        fi
        [ "$_chdir" = none ] && _chdir=""
    fi
    if [ -n "$_vbase" ] && [ -r "$_defconfig" ]; then
        STABLE_JSON_URL="${_vbase}${_chdir}${_chan}.json"
    elif [ "$BOARD" = ihost ]; then
        STABLE_JSON_URL="$LEGACY_STABLE_URL"
        echo "NOTE: could not derive the ${BOARD} channel file (hassio.mk / defconfig) - falling back to ${LEGACY_STABLE_URL}" >&2
    else
        echo "ERROR: board ${BOARD}: cannot derive its channel file from hassio.mk + ${_defconfig} - pass it as the first argument" >&2
        exit 1
    fi
fi
echo "Board: ${BOARD}  arch: ${ARCH}  machine: ${MACHINE}  pins: ${_pins_rel}  channel file: ${STABLE_JSON_URL}"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
NC='\033[0m'

fail_count=0
pass_count=0
# A host that did not answer (5xx, 429, connection) even after the retries. Not
# "missing", not "drift": nothing to publish or bump, the check could not look.
unreachable_count=0
auth_count=0
# Availability and lockstep are different failures with different fixes, so they
# are counted apart: fail_count means "the registry does not have this image",
# lockstep_count means "it exists and two files disagree about which one to use".
lockstep_count=0
# Store carries a canary while the pin holds a release. Its own counter, so
# it appears in the summary instead of vanishing between OK and FAIL — an
# outcome nobody sees is not an outcome.
prerelease_count=0

# Distinguish "image is genuinely missing" from "we are not allowed to look".
#
# Since 2026-07-29 the ga_manager packages are PRIVATE on GHCR (deliberate —
# the artifact shipped the full addon source, see ADDON-IMAGE-DELIVERY.md).
# An unauthenticated probe of a private image returns 401/403, which reads
# exactly like "missing" to a naive check. Reporting that as FAIL would make
# the build refuse to start over a healthy registry; reporting it as OK would
# be a false green — the failure mode this repo keeps getting bitten by.
# So it is its own outcome: AUTH, counted separately, exit code 2.
#
# To check private images, authenticate first:
#   skopeo login ghcr.io -u <user> -p <read:packages token>
# On ga-builder this is already covered by /root/.docker/config.json.
_is_auth_error() {
    # skopeo/registry wording varies by version; match the stable substrings.
    grep -qiE 'unauthorized|authentication required|denied|403|401' <<<"$1"
}

# Bounded retry with back-off (2026-12-27: raw.githubusercontent.com answered 503 to
# hosted runners for minutes, and this script stopped a bake on the first try).
# TRANSIENT = HTTP 5xx, 429, connection errors. Never 404 or any other answer, never a
# parse error. Same rule as ga-ops scripts/net_retry.py. GA_FETCH_DELAYS overrides the
# waits ("" = no retry); GA_FETCH_BUDGET caps the total waiting of one run (seconds).
FETCH_DELAYS="${GA_FETCH_DELAYS-10,20,40,80}"
FETCH_BUDGET="${GA_FETCH_BUDGET:-420}"
_fetch_spent=0

_is_transient_text() {
    grep -qiE '(HTTP status:?[[:space:]]*(5[0-9][0-9]|429)|returned error:[[:space:]]*(5[0-9][0-9]|429)|toomanyrequests|too many requests|service unavailable|bad gateway|gateway time-?out|connection (refused|reset|timed out)|i/o timeout|TLS handshake timeout|no such host|temporary failure in name resolution|could not resolve host|network is unreachable|unexpected EOF|context deadline exceeded)' <<<"$1"
}

# _retry_wait <attempts so far - 1> <what> <why>: sleeps and returns 0, or 1 when used up.
_retry_wait() {
    local -a d
    IFS=, read -ra d <<<"$FETCH_DELAYS"
    [ "$1" -lt "${#d[@]}" ] || return 1
    [ $((_fetch_spent + d[$1])) -le "$FETCH_BUDGET" ] || return 1
    printf 'retry %d/%d in %ss: %s: %s\n' "$(($1 + 1))" "${#d[@]}" "${d[$1]}" "$2" "$3" >&2
    _fetch_spent=$((_fetch_spent + d[$1]))
    sleep "${d[$1]}"
}

# fetch_url <url> [curl args...]. Sets FETCH_CODE, FETCH_BODY, FETCH_WHY.
# 0 = the host answered (any status), 1 = curl failed for a non-transient reason,
# 3 = unreachable after the retries.
fetch_url() {
    local url="$1" i=0 ex tmp
    shift
    tmp=$(mktemp)
    while :; do
        ex=0
        FETCH_CODE=$(curl -s -o "$tmp" -w '%{http_code}' --connect-timeout 15 --max-time 60 "$@" "$url" 2>/dev/null) || ex=$?
        FETCH_BODY=$(cat "$tmp")
        case "$ex:$FETCH_CODE" in
            0:429|0:5??) FETCH_WHY="HTTP ${FETCH_CODE}" ;;
            0:*)         FETCH_WHY="HTTP ${FETCH_CODE}"; rm -f "$tmp"; return 0 ;;
            5:*|6:*|7:*|16:*|18:*|28:*|35:*|52:*|55:*|56:*|92:*) FETCH_WHY="connection error (curl exit ${ex})" ;;
            *)           FETCH_WHY="curl exit ${ex}"; rm -f "$tmp"; return 1 ;;
        esac
        _retry_wait "$i" "$url" "$FETCH_WHY" || break
        i=$((i + 1))
    done
    FETCH_WHY="${FETCH_WHY}, still failing after $((i + 1)) attempt(s)"
    rm -f "$tmp"
    return 3
}

# retry_cmd <what> <command...>: run while it fails with a transient-looking message.
# Sets CMD_OUT (stdout) and CMD_ERR. Returns the command's status, or 3 when the
# failure is still transient after the retries.
retry_cmd() {
    local what="$1" i=0 rc tmp
    shift
    tmp=$(mktemp)
    while :; do
        rc=0
        CMD_OUT=$("$@" 2>"$tmp") || rc=$?
        CMD_ERR=$(cat "$tmp")
        [ "$rc" -ne 0 ] && _is_transient_text "$CMD_ERR" || break
        _retry_wait "$i" "$what" "$(tail -n 1 <<<"$CMD_ERR" | cut -c1-200)" || { rc=3; break; }
        i=$((i + 1))
    done
    rm -f "$tmp"
    return "$rc"
}

_unreachable() {  # <what> <why>
    printf "${YELLOW}UNREACHABLE${NC}  %s (%s) — existence UNVERIFIED\n" "$1" "$2"
    unreachable_count=$((unreachable_count + 1))
}

check_image() {
    local image="$1"
    local tag="$2"
    local full="${image}:${tag}"
    local err="" rc=0

    if command -v skopeo >/dev/null 2>&1; then
        if skopeo inspect --raw "docker://${full}" >/dev/null 2>&1; then
            printf "${GREEN}  OK${NC}  %s\n" "$full"
            pass_count=$((pass_count + 1))
            return 0
        fi
        # Try with arch override for multi-arch images
        retry_cmd "$full" skopeo inspect $SKOPEO_PLATFORM --raw "docker://${full}" || rc=$?
        err="$CMD_ERR"
        if [ "$rc" -eq 0 ]; then
            printf "${GREEN}  OK${NC}  %s (multi-arch)\n" "$full"
            pass_count=$((pass_count + 1))
            return 0
        fi
        if [ "$rc" -eq 3 ]; then
            _unreachable "$full" "$(tail -n 1 <<<"$err" | cut -c1-200)"
            return 1
        fi
        if _is_auth_error "$err"; then
            printf "${YELLOW}AUTH${NC}  %s (private — not authenticated, existence UNVERIFIED)\n" "$full"
            auth_count=$((auth_count + 1))
            return 1
        fi
    else
        # Fallback: use Docker Hub/GHCR API via curl
        local registry="${image%%/*}"
        local repo="${image#*/}"
        local api_url=""

        case "$registry" in
            ghcr.io)
                api_url="https://ghcr.io/v2/${repo}/manifests/${tag}"
                ;;
            *)
                # Docker Hub or other registries — skip check
                printf "${YELLOW}SKIP${NC}  %s (no skopeo, cannot check non-GHCR)\n" "$full"
                return 0
                ;;
        esac

        # GHCR's token endpoint does NOT hand out an anonymous token for a
        # private repository — it answers
        #   {"errors":[{"code":"UNAUTHORIZED","message":"authentication required"}]}
        # with no token field at all. So "private" has to be detected HERE, on
        # the token response; by the time we have an empty token there is
        # nothing left to distinguish it from a genuinely missing image.
        # (Measured 2026-07-29 against ga_manager-armv7 right after it was
        # switched to private.)
        local token_resp token
        fetch_url "https://ghcr.io/token?service=ghcr.io&scope=repository:${repo}:pull" || rc=$?
        if [ "$rc" -eq 3 ]; then
            _unreachable "$full" "registry token: ${FETCH_WHY}"
            return 1
        fi
        token_resp="$FETCH_BODY"
        if grep <<<"$token_resp" -qE '"code"[[:space:]]*:[[:space:]]*"(UNAUTHORIZED|DENIED|FORBIDDEN)"'; then
            printf "${YELLOW}AUTH${NC}  %s (private — not authenticated, existence UNVERIFIED)\n" "$full"
            auth_count=$((auth_count + 1))
            return 1
        fi
        token=$(echo "$token_resp" | python3 -c "import sys,json; print(json.load(sys.stdin).get('token',''))" 2>/dev/null || true)

        if [ -n "$token" ]; then
            local http_code
            rc=0
            fetch_url "$api_url" -H "Authorization: Bearer ${token}" -H "Accept: application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.v2+json,application/vnd.docker.distribution.manifest.list.v2+json" || rc=$?
            if [ "$rc" -eq 3 ]; then
                _unreachable "$full" "$FETCH_WHY"
                return 1
            fi
            http_code="${FETCH_CODE:-000}"
            if [ "$http_code" = "200" ]; then
                printf "${GREEN}  OK${NC}  %s\n" "$full"
                pass_count=$((pass_count + 1))
                return 0
            fi
            # The anonymous token endpoint hands out a token for private repos
            # too — it just does not grant pull. 401/403 here means "private",
            # not "gone".
            if [ "$http_code" = "401" ] || [ "$http_code" = "403" ]; then
                printf "${YELLOW}AUTH${NC}  %s (private — not authenticated, existence UNVERIFIED)\n" "$full"
                auth_count=$((auth_count + 1))
                return 1
            fi
        fi
    fi

    printf "${RED}FAIL${NC}  %s\n" "$full"
    fail_count=$((fail_count + 1))
    return 1
}

# --- Check cache directory permissions ---
CACHE_DIR="${CACHE_DIR:-/cache/dl/hassio}"
if [ -d "$CACHE_DIR" ]; then
    stale_locks=$(find "$CACHE_DIR" -name '*.lock' ! -writable 2>/dev/null | wc -l)
    if [ "$stale_locks" -gt 0 ]; then
        printf "${YELLOW}WARN${NC}  Found %d stale lock file(s) in %s (wrong owner) — removing\n" "$stale_locks" "$CACHE_DIR"
        find "$CACHE_DIR" -name '*.lock' ! -writable -delete 2>/dev/null || true
    fi
fi

# --- Fetch stable.json ---
echo "=== Pre-build Image Availability Check ==="
echo ""

if [[ "$STABLE_JSON_URL" == http* ]]; then
    echo "Fetching stable.json from: $STABLE_JSON_URL"
    rc=0
    fetch_url "$STABLE_JSON_URL" || rc=$?
    if [ "$rc" -eq 3 ]; then
        echo "UNREACHABLE: cannot fetch ${STABLE_JSON_URL} (${FETCH_WHY}). The host did not answer: nothing to publish or bump, re-run later."
        exit 2
    fi
    if [ "$rc" -ne 0 ] || [ "$FETCH_CODE" != 200 ]; then
        echo "ERROR: Cannot fetch stable.json: ${FETCH_WHY} from ${STABLE_JSON_URL}"
        exit 1
    fi
    stable_json="$FETCH_BODY"
else
    echo "Reading stable.json from: $STABLE_JSON_URL"
    stable_json=$(cat "$STABLE_JSON_URL")
fi

# --- Check system images from stable.json ---
echo ""
echo "--- System Images (from stable.json) ---"

# Supervisor
sup_image=$(echo "$stable_json" | jq -r ".images.supervisor | sub(\"{arch}\"; \"${ARCH}\") | sub(\"{machine}\"; \"${MACHINE}\")")
sup_version=$(echo "$stable_json" | jq -r '.supervisor')
check_image "$sup_image" "$sup_version" || true

# Core
core_image=$(echo "$stable_json" | jq -r ".images.core | sub(\"{arch}\"; \"${ARCH}\") | sub(\"{machine}\"; \"${MACHINE}\")")
core_version=$(echo "$stable_json" | jq -r '.core')
check_image "$core_image" "$core_version" || true

# Other system components
for component in cli dns audio multicast observer; do
    comp_image=$(echo "$stable_json" | jq -r ".images.${component} | sub(\"{arch}\"; \"${ARCH}\") | sub(\"{machine}\"; \"${MACHINE}\")")
    comp_version=$(echo "$stable_json" | jq -r ".${component}")
    check_image "$comp_image" "$comp_version" || true
done

# --- Check addon images from addon-images.json ---
if [ -f "$ADDON_IMAGES_JSON" ]; then
    echo ""
    echo "--- Addon Images (from addon-images.json) ---"

    addon_count=$(jq '.addons | length' "$ADDON_IMAGES_JSON")
    for key in $(jq -r '.addons | keys[]' "$ADDON_IMAGES_JSON"); do
        addon_image=$(jq -r ".addons.\"${key}\".image | sub(\"{arch}\"; \"${ARCH}\")" "$ADDON_IMAGES_JSON")
        addon_version=$(jq -r ".addons.\"${key}\".version" "$ADDON_IMAGES_JSON")
        check_image "$addon_image" "$addon_version" || true
    done
fi

# --- vibe_addons lockstep with addon-images.json ---
#
# The OS bundle pins addon versions via addon-images.json. Provisioning
# installs from the public vibe_addons addon repo — so its config
# versions MUST match the bundle pins, or a freshly-provisioned device
# would land on whatever vibe_addons HEAD currently says (version drift).
# Match by `image:` (NOT slug — vibe_addons uses different naming, e.g.
# addon-images.json key `ga_tailscale` lives in vibe_addons/tailscale/
# with slug `ga_tailscale`; some addons use config.json, others config.yaml).
# Discipline: when bumping an addon in the bundle, bump vibe_addons/main
# in the same change set.
_read_addon_field() {
    # $1 = config file path (.yaml or .json), $2 = top-level field name
    local f="$1" field="$2"
    case "$f" in
        *.json) jq -r ".${field} // empty" "$f" 2>/dev/null ;;
        *)      awk -v F="$field" '$0 ~ "^"F":"{sub("^"F":[[:space:]]*", ""); gsub(/^"|"$/, ""); print; exit}' "$f" ;;
    esac
}

# Is this a canary tag rather than a release? Defined ONCE in scripts/lib/pin_policy.py and shared
# with check-addon-pins.py and repin-addons.py, because it has to stay the same rule:
# one of them proposes pins and the other blocks the build, so if they disagree
# the proposer offers a bump the gate then refuses.
#
# The naive "contains a dash" test is wrong here — z2m ships as `2.12.1-3`
# (upstream version plus add-on revision) and treating that as a canary would
# silently stop pinning z2m forever. Our canary tags carry LETTERS after the
# dash (`1.3.0-ga.1`); a plain numeric suffix is a release revision.
# The RELEASE tag grammar: dotted numeric version plus an optional numeric add-on revision (`2.12.1-11`).
# Letters after the dash make it a canary (_is_prerelease), so they never match. Anchored with $ on purpose.
# This was `^[0-9]+([.][0-9]+)+$`, which silently dropped every revision tag, so the drift gate never
# examined ga_zigbee2mqtt (Odoo #1616). sort -V orders `2.12.1-12` after `2.12.1-11` and after `2.12.1`.
RELEASE_TAG_RE='^[0-9]+([.][0-9]+)+(-[0-9]+)?$'
PIN_POLICY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/pin_policy.py"
[ -f "$PIN_POLICY" ] || { echo "FATAL: $PIN_POLICY missing — the pin rules have ONE definition and it is not here"; exit 2; }
_is_prerelease() { python3 "$PIN_POLICY" is-prerelease "$1"; }   # ONE rule: scripts/lib/pin_policy.py

# A pin may be AHEAD of the store when a newer image is needed on ONE board before the shared store can move
# (the store is one file for every board and moves with the release set). Declared next to the pin, like a
# hold, with the same rules (reason; YYYY-MM-DD; not past; at most 30 days ahead), because the store is what
# provisioning installs from: an undeclared pin ahead of it means a fresh device lands on another version
# than the image bakes. It excuses ONLY "pin newer than the store"; a pin BEHIND the store stays a failure.
#     "store_ahead": {"reason": "<why, who decided>", "until": "YYYY-MM-DD"}
ahead_count=0
_store_ahead_ok() {  # <key> <pinned> <store version>; sets _sa_reason / _sa_until / _sa_why. Verdict: pin_policy.py.
    _sa_reason=""; _sa_until=""; _sa_why=""
    _sa_reason=$(jq -r ".addons.\"$1\".store_ahead.reason // empty" "$ADDON_IMAGES_JSON")
    _sa_until=$(jq -r ".addons.\"$1\".store_ahead.until // empty" "$ADDON_IMAGES_JSON")
    local _rc
    _sa_why="$(GA_TODAY="${GA_TODAY:-}" python3 "$PIN_POLICY" store-ahead "$ADDON_IMAGES_JSON" "$1" "$2" "$3")"; _rc=$?
    case "$_rc" in
        0) return 0 ;;
        1) _sa_why=""; return 1 ;;
        3) return 1 ;;
        *) echo "FATAL: pin_policy.py store-ahead failed (rc=$_rc): $_sa_why"; exit 2 ;;
    esac
}

if [ -f "$ADDON_IMAGES_JSON" ] && command -v git >/dev/null 2>&1; then
    echo ""
    echo "--- vibe_addons lockstep with addon-images.json ---"
    VIBE_TMP=$(mktemp -d)
    trap 'rm -rf "$VIBE_TMP"' EXIT
    VIBE_REPO_URL="${VIBE_ADDONS_REPO_URL:-https://github.com/greenautarky/vibe_addons}"
    VIBE_REPO_REF="${VIBE_ADDONS_REPO_REF:-main}"
    if ! retry_cmd "git clone ${VIBE_REPO_URL}" git clone --depth=1 --quiet --branch "$VIBE_REPO_REF" "$VIBE_REPO_URL" "$VIBE_TMP/vibe_addons"; then
        printf "${YELLOW}WARN${NC}: could not clone %s @ %s — skipping vibe_addons lockstep check (%s)\n" \
            "$VIBE_REPO_URL" "$VIBE_REPO_REF" "$(tail -n 1 <<<"$CMD_ERR" | cut -c1-200)"
    else
        for key in $(jq -r '.addons | keys[]' "$ADDON_IMAGES_JSON"); do
            expected_image=$(jq -r ".addons.\"${key}\".image" "$ADDON_IMAGES_JSON")
            expected_version=$(jq -r ".addons.\"${key}\".version" "$ADDON_IMAGES_JSON")
            # Find the vibe_addons subdir whose config `image:` field == expected_image
            found_dir=""
            found_slug=""
            for dir in "$VIBE_TMP/vibe_addons"/*/; do
                cfg=""
                for c in "$dir/config.yaml" "$dir/config.json"; do
                    [ -f "$c" ] && cfg="$c" && break
                done
                [ -z "$cfg" ] && continue
                img=$(_read_addon_field "$cfg" image)
                if [ "$img" = "$expected_image" ]; then
                    found_dir="$dir"
                    found_slug=$(_read_addon_field "$cfg" slug)
                    found_version=$(_read_addon_field "$cfg" version)
                    break
                fi
            done
            if [ -z "$found_dir" ]; then
                printf "${RED}FAIL${NC}: addon-images.json[%s] image=%s has no matching addon in vibe_addons\n" \
                    "$key" "$expected_image"
                lockstep_count=$((lockstep_count + 1))
                continue
            fi
            if [ "$found_version" = "$expected_version" ]; then
                printf "${GREEN}OK${NC}: %s (slug=%s, dir=%s) version %s — vibe_addons in lockstep\n" \
                    "$key" "$found_slug" "$(basename "$found_dir")" "$found_version"
                pass_count=$((pass_count + 1))
            elif _is_prerelease "$found_version" && ! _is_prerelease "$expected_version"; then
                # The store is on a CANARY and the pin is on a release. Not drift
                # the build may refuse, and not something to wave through either.
                #
                # Refusing would force one of two bad outcomes: bake a canary into
                # every device, or leave this gate red on every pull request until
                # a release happens — and a permanently red required check is a
                # deadlock this repo has already paid for (2026-07-30, the lint
                # path filter). Passing silently would hide a real lag.
                #
                # So it is its own outcome, loud and counted separately, exactly
                # like the AUTH case for private images above.
                printf "${YELLOW}PRERELEASE${NC}: %s — store is on canary %s, pin holds release %s. NOT a failure: baking a canary is a decision, not a lockstep repair. Pin it deliberately, or wait for the release.\n" \
                    "$key" "$found_version" "$expected_version"
                prerelease_count=$((prerelease_count + 1))
            elif _store_ahead_ok "$key" "$expected_version" "$found_version"; then
                # Declared, reasoned, expiring: the pin is AHEAD of the store on purpose.
                printf "${YELLOW}AHEAD-OF-STORE${NC}: %s pinned %s, vibe_addons/%s is %s — declared (store_ahead) until %s: %s\n" \
                    "$key" "$expected_version" "$(basename "$found_dir")" "$found_version" "$_sa_until" "$_sa_reason"
                printf "${RED}::warning::%s${NC}\n" "$(python3 "$PIN_POLICY" ahead-line "$key" "$expected_version" "$found_version")"
                ahead_count=$((ahead_count + 1))
            else
                [ -n "${_sa_why:-}" ] && printf "${RED}STORE_AHEAD INVALID${NC}: %s — %s; counted as a lockstep break\n" "$key" "$_sa_why"
                printf "${RED}FAIL${NC}: %s version mismatch — addon-images.json=%s vibe_addons/%s=%s — bump one to match\n" \
                    "$key" "$expected_version" "$(basename "$found_dir")" "$found_version"
                lockstep_count=$((lockstep_count + 1))
            fi
        done
    fi
fi

# --- source-of-truth drift (the axis the lockstep check cannot see) ---
#
# The check above compares the bake pin to the add-on store. Both can be stale
# TOGETHER and it stays green: on 2026-07-29 addon-images.json and vibe_addons
# both said ga_manager 0.100.0 while the source repo was at 0.105.0. Five
# releases — including a fleet credential-rotation fix and three security
# changes — were built, published, and undeliverable, behind a green badge.
#
# The missing edge is published -> pin, and it is asked of the REGISTRY rather
# than of the source repository. The first version of this check cloned each
# add-on's repo and read its declared version. Two things were wrong with that:
#
#   1. For mosquitto, zigbee2mqtt and tailscale the default branch is NOT the
#      source. They publish from long-lived `ga-build/**` branches, and their
#      default branch still names the UPSTREAM image version — `MQTT` master
#      says 6.4.1 while we ship 7.1.2. A repo-based check reports "pin AHEAD of
#      source", i.e. noise pointing the wrong way, which is how a check earns
#      being ignored. Fixing that needs a hand-maintained per-add-on ref, and a
#      hand-maintained constant is how this goes stale again.
#   2. It could not run where it matters most. The build executes inside a
#      container with registry credentials but no GitHub token, so every private
#      add-on came out SKIP — honest, but useless exactly at build time.
#
# The registry answers both. `skopeo list-tags` uses the same credentials the
# build already requires to pull these images, so it works in the container, it
# needs no map, and it covers every add-on rather than the one that happened to
# be listed. It also asks the question we actually care about: an image exists
# that no device can reach.
#
# Advisory by design — a canary image published for testing legitimately leads
# the pin, and failing on that would make the check noise again.
# GA_SOURCE_DRIFT_STRICT=1 turns it fatal; ga_build.sh sets that, because
# leading the pin is fine on a Tuesday afternoon and not in the build that
# becomes an image. A DELIBERATE older pin is declared in addon-images.json,
# next to the pin it explains, not switched off by an environment variable:
#     "hold": {"reason": "<why, who decided>", "until": "YYYY-MM-DD"}
# A valid hold turns DRIFT into HOLD (counted, printed, not fatal). It is
# INVALID - and the drift counts again - when the reason is empty, the date
# is malformed, already past, or more than 30 days ahead: a hold must end, or
# it becomes the permanent drift this check exists to find. The verdict is
# scripts/lib/pin_policy.py's (`hold`); GA_TODAY overrides today for selftests.
if [ -f "$ADDON_IMAGES_JSON" ] && command -v skopeo >/dev/null 2>&1; then
    echo ""
    echo "--- delivery drift (pinned vs newest tag actually published) ---"
    drift_seen=0
    drift_fatal=0
    held_count=0
    for key in $(jq -r '.addons | keys[]' "$ADDON_IMAGES_JSON"); do
        image=$(jq -r ".addons.\"${key}\".image" "$ADDON_IMAGES_JSON" | sed "s/{arch}/${ARCH}/")
        pinned=$(jq -r ".addons.\"${key}\".version // empty" "$ADDON_IMAGES_JSON")
        [ -z "$pinned" ] && continue
        # Only add-ons we publish ourselves — an upstream vendor's newest tag is
        # not something this repo is behind on.
        case "$image" in *ghcr.io/greenautarky/*) : ;; *) continue ;; esac

        # `|| newest=""` is load-bearing, not defensive noise. This script runs
        # under `set -euo pipefail`, and this pipeline fails in two ordinary
        # situations: skopeo cannot list a PRIVATE package (no registry
        # credential on a GitHub-hosted runner), and grep exits 1 when an
        # add-on has no numeric tags at all. Under pipefail either one makes
        # the assignment fail, and `set -e` then aborts the whole script — so
        # the SKIP branch three lines below, written precisely for "could not
        # list tags", was structurally unreachable.
        #
        # The effect was not a missing message. It was a required status check
        # dying mid-loop with a bare `exit 1`: every add-on after the first
        # private one went unexamined, and the log gave no reason. Found when
        # ga_manager became private and the job started failing on every PR
        # while master's last run was still green.
        retry_cmd "list-tags ${image}" skopeo list-tags "docker://${image}" || CMD_OUT=""
        newest=$(printf '%s' "$CMD_OUT" \
            | jq -r '.Tags[]?' 2>/dev/null \
            | grep -E "$RELEASE_TAG_RE" \
            | sort -V | tail -1) || newest=""

        # Anchored with $ so a PRE-RELEASE tag is not counted as the newest
        # RELEASE. Without it, publishing 1.3.2-dev makes a correct pin of
        # 1.3.0 look like drift — and because ga_build.sh runs this with
        # GA_SOURCE_DRIFT_STRICT=1, that fails the BAKE (measured: rc3 run
        # 32385233219 died in pre-flight on exactly this). The check exists to
        # find "a released image no device can reach because the pin is
        # behind"; a -dev tag is precisely what devices must NOT reach, so
        # counting it made the guard fire on the wrong event. A pre-release
        # that should ship gets a release tag. That is the point.

        if [ -z "$newest" ]; then
            # Not agreement. Say so.
            printf "${YELLOW}SKIP${NC}: %s — could not list tags for %s (not counted as agreement)\n" \
                "$key" "$image"
            continue
        fi
        if [ "$newest" = "$pinned" ]; then
            printf "${GREEN}OK${NC}: %s pinned %s == newest published\n" "$key" "$pinned"
            if [ -n "$(jq -r ".addons.\"${key}\".hold // empty" "$ADDON_IMAGES_JSON")" ]; then
                printf "${YELLOW}NOTE${NC}: %s carries a hold but is not behind — remove the hold\n" "$key"
            fi
        elif [ "$(printf '%s\n%s\n' "$pinned" "$newest" | sort -V | tail -1)" = "$pinned" ]; then
            # Pin ahead of anything published. check_image above already fails
            # if the pinned tag is missing outright, so this is the narrower
            # case of a tag that exists but sorts below the pin — worth a line,
            # not a failure.
            printf "${YELLOW}NOTE${NC}: %s pinned %s is ahead of the newest listed tag %s\n" \
                "$key" "$pinned" "$newest"
        else
            hold_reason=$(jq -r ".addons.\"${key}\".hold.reason // empty" "$ADDON_IMAGES_JSON")
            hold_until=$(jq -r ".addons.\"${key}\".hold.until // empty" "$ADDON_IMAGES_JSON")
            # The verdict is pin_policy.py's (ONE definition, also read by the bake pre-check).
            # `|| hold_rc=$?`, not `; hold_rc=$?`: this script runs under set -e, and a bare non-zero
            # assignment would end it right here with pin_policy's exit code.
            hold_rc=0
            hold_why="$(GA_TODAY="${GA_TODAY:-}" python3 "$PIN_POLICY" hold "$ADDON_IMAGES_JSON" "$key")" || hold_rc=$?
            case "$hold_rc" in
                0|3) ;;
                1) hold_why="" ;;
                *) echo "FATAL: pin_policy.py hold failed (rc=$hold_rc): $hold_why"; exit 2 ;;
            esac
            if [ "$hold_rc" != 1 ]; then
                if [ "$hold_rc" = 0 ]; then
                    held_count=$((held_count + 1))
                    printf "${YELLOW}HOLD${NC}: %s pinned %s, %s is published — held until %s: %s\n" \
                        "$key" "$pinned" "$newest" "$hold_until" "$hold_reason"
                    continue
                fi
                printf "${RED}HOLD INVALID${NC}: %s — %s; counted as drift\n" "$key" "$hold_why"
            fi
            drift_seen=$((drift_seen + 1))
            printf "${YELLOW}DRIFT${NC}: %s pinned %s but %s is published — that image is not reachable by any device until the pin follows\n" \
                "$key" "$pinned" "$newest"
            printf "        fix: bump addon-images.json AND the vibe_addons store entry to %s in one change set\n" "$newest"
        fi
    done
    if [ "$drift_seen" -gt 0 ] && [ "${GA_SOURCE_DRIFT_STRICT:-0}" = "1" ]; then
        # Deliberately NOT folded into fail_count: that counter's summary line
        # says "image(s) not found in registry", and the image here exists —
        # it is the pin that is behind. A wrong reason sends the next person
        # looking at the registry instead of at the pin.
        drift_fatal=1
    fi
fi

# --- Summary ---
echo ""
echo "=== Summary ==="
echo "Passed:       ${pass_count}"
echo "Failed:       $((fail_count + lockstep_count))  (missing from registry: ${fail_count}, out of lockstep: ${lockstep_count})"
echo "Unverified:   ${auth_count} (private, no registry credentials)"
echo "Unreachable:  ${unreachable_count} (host did not answer after the retries — nothing to publish or bump)"
echo "Pre-release:  ${prerelease_count} (store on a canary, pin on a release — deliberate, not drift)"
echo "Held:         ${held_count:-0} (pin deliberately behind the newest published image — declared hold with reason and end date)"
echo "Ahead-of-store: ${ahead_count:-0} (pin deliberately newer than the store - declared store_ahead with reason and end date)"

if [ "${drift_fatal:-0}" = "1" ]; then
    echo ""
    printf "${RED}ERROR: add-on(s) pinned behind their source repo (GA_SOURCE_DRIFT_STRICT=1).${NC}\n"
    printf "${RED}The images exist — the pin does not point at them. Bump the pin, not the registry.${NC}\n"
    exit 1
fi

if [ "$fail_count" -gt 0 ] || [ "$lockstep_count" -gt 0 ]; then
    echo ""
    # Name the cause. Until 2026-08-19 every failure in this script printed
    # "N image(s) not found in registry", including a lockstep mismatch where the
    # image demonstrably exists — the line right above it said
    # `OK ghcr.io/…/ga_manager-armv7:0.118.0`. It misdirected two separate
    # investigations in one hour, each time into checking a registry that was
    # fine. The awareness was already here: the source-drift branch below
    # deliberately avoided fail_count for exactly this reason, in a comment. The
    # counter needed splitting rather than avoiding.
    if [ "$fail_count" -gt 0 ]; then
        printf "${RED}ERROR: ${fail_count} image(s) not found in registry. Fix before building.${NC}\n"
        # The usual cause is not a broken registry but a build that never produced
        # a RELEASE tag: an add-on publish run dispatched from a FEATURE BRANCH
        # pushes only a branch/sha tag, because :latest and :<version> move on the
        # add-on repo's default branch alone. That run goes green, so the pin looks
        # publishable while the tag does not exist. Cost an hour on 2026-09-14
        # (ga_hmvapp_addon 2.3.0), found only here, one repo away from the cause.
        printf "${RED}Most likely: the version was built from a FEATURE BRANCH. Such a run${NC}\n"
        printf "${RED}pushes only a branch/sha tag — :latest and :<version> move on the${NC}\n"
        printf "${RED}add-on repo's DEFAULT branch only, and it still reports success.${NC}\n"
        printf "${RED}Merge the version bump to that default branch, then re-run.${NC}\n"
    fi
    if [ "$lockstep_count" -gt 0 ]; then
        printf "${RED}ERROR: ${lockstep_count} add-on(s) out of lockstep with the vibe_addons store.${NC}\n"
        printf "${RED}The images exist. The STORE and the bake pin disagree about the version —${NC}\n"
        printf "${RED}bump whichever is behind; the store is what a device installs from.${NC}\n"
    fi
    exit 1
elif [ "$unreachable_count" -gt 0 ]; then
    echo ""
    printf "${YELLOW}UNVERIFIED: ${unreachable_count} image(s) could not be checked — the registry did not answer.${NC}\n"
    printf "${YELLOW}This is NOT a pass. Re-run when it answers again.${NC}\n"
    exit 2
elif [ "$auth_count" -gt 0 ]; then
    echo ""
    printf "${YELLOW}UNVERIFIED: ${auth_count} private image(s) could not be checked — no credentials.${NC}\n"
    printf "${YELLOW}This is NOT a pass. The images may or may not exist.${NC}\n"
    printf "${YELLOW}Authenticate first:  skopeo login ghcr.io -u <user> -p <read:packages token>${NC}\n"
    exit 2
else
    printf "${GREEN}All images available. Safe to build.${NC}\n"
    exit 0
fi
